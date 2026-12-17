# Multi-Cluster Traffic: Failover and Locality

Doc 10 explained how a sidecar learns about endpoints in every cluster, and doc 11 explained how it
reaches them. Once both work, every sidecar in Copperline's mesh has a choice to make on every call:
`eta-svc` has pods in `use1-prod-a`, in `use1-prod-b` and in `euw1-prod-a`, and a caller could send
its request to any of them. This doc is about how that choice is made, and about the two ways it goes
wrong:

- **Traffic goes far when it should stay near** — paying for cross-zone and cross-region bytes,
  adding 76 ms to calls that did not need it, or sending a European customer's personal data to the
  US.
- **Traffic stays near when it should go far** — or goes far all at once — so a failing service keeps
  receiving calls, or a healthy cluster is buried under its sibling's entire load.

Two separate control loops make these decisions at Copperline. **Route 53** decides which cluster a
customer's request *enters*, on a timescale of about a minute and a half. **The mesh** decides which
cluster each *internal call* goes to, on a timescale of seconds. Most of the hard material in this doc
comes from those two loops reacting to different signals at different speeds.

---

## Why prefer local endpoints at all

Doc 01 gave the two reasons in numbers.

**Money.** At random placement over three zones, two-thirds of internal calls cross a zone boundary,
which costs Copperline about **$32,350 a month** across its three general clusters. Preferring the
caller's own zone cut that to about **$3,880**.

**Latency.** Inside a zone, a call's network cost is a fraction of a millisecond. To the other US
cluster, it adds a trip through two east-west hops (the caller's sidecar to the remote gateway, the
gateway to the pod) and a Transit Gateway. To the EU, it adds at least **76 ms** per call, and
**228 ms** if the connection is cold (doc 11).

So the default should be: **same zone first, then same cluster, then the other cluster in the same
region, and another region only if nothing nearer is healthy — and for some services, never.** The
rest of this doc is how you tell the mesh that, how it decides "healthy", and what happens when it
acts on it.

---

## How the mesh knows where an endpoint is

### Locality: region, zone, subzone

Istio describes where an endpoint lives with a **locality**: a region, a zone and an optional subzone.
It reads them from the standard Kubernetes labels on the node the pod runs on:

```
topology.kubernetes.io/region = us-east-1
topology.kubernetes.io/zone   = us-east-1c
```

and adds two mesh-specific labels:

```
topology.istio.io/cluster     = use1-prod-a        (which cluster the endpoint is in)
topology.istio.io/network     = net-use1-prod-a    (which network, from the istio-system namespace label)
```

Doc 01 named zones by their AWS **zone IDs** (such as `use1-az4`), because zone IDs are the same in
every AWS account. Node labels carry **zone names** (such as `us-east-1c`), which AWS maps to physical
zones differently per account. In Copperline's main US account, `use1-az4` is `us-east-1c`
(**introduced here**). Both US general clusters live in that account, so their zone names agree.

### ⚠️ Two clusters in the same zone look like one place

Here is the first surprise. Istio's default locality preference compares region, zone and subzone —
**not cluster**. A pod in `use1-prod-b` on a node in `us-east-1c` has *exactly* the same locality as
a pod in `use1-prod-a` on a node in `us-east-1c`. So with the default settings, a caller in
`use1-prod-a`'s `us-east-1c` treats `use1-prod-b`'s `us-east-1c` endpoints as equally local, and sends
them about half its calls — through the east-west gateway, through the Transit Gateway, at the
Transit Gateway's per-gigabyte processing charge, with an extra proxy hop on every call.

Nothing is broken. Every call succeeds. The cost appears on the bill and the extra latency appears
only in percentiles. This is why Copperline does not use the default locality order, and instead
states it explicitly with **failover priority**, below.

---

## Priorities: how Envoy actually picks a locality

### The priority ladder

Envoy does not reason about regions and zones. Istio translates locality settings into **priorities**:
every endpoint in the caller's view is given a priority number, 0 for the most preferred group, 1 for
the next, and so on. Envoy sends traffic to priority 0, and moves traffic to priority 1 only when
priority 0 is not healthy enough.

With Istio's **failover priority** setting, you choose which labels define the groups, in order. An
endpoint's priority is decided by how many of the labels, *counted from the first*, match the
caller's. Copperline's mesh-wide setting is:

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: eta-svc
  namespace: eta
spec:
  host: eta-svc.eta.svc.cluster.local
  trafficPolicy:
    loadBalancer:
      simple: LEAST_REQUEST
      localityLbSetting:
        enabled: true
        failoverPriority:
          - topology.kubernetes.io/region
          - topology.istio.io/network
          - topology.kubernetes.io/zone
    outlierDetection:
      consecutive5xxErrors: 5
      interval: 10s
      baseEjectionTime: 30s
      maxEjectionPercent: 100
```

For a caller in `use1-prod-a`, zone `us-east-1c`, the three labels produce four priorities:

| Priority | Labels that match, from the first | Which endpoints |
|---|---|---|
| 0 | region, network, zone | `use1-prod-a`, `us-east-1c` |
| 1 | region, network | `use1-prod-a`, the other two zones |
| 2 | region | `use1-prod-b`, any zone |
| 3 | none | `euw1-prod-a` |

The order of the labels is the whole design. If `network` came before `region`, both "other US
cluster" and "EU" would match zero labels and share priority 2, and a US caller that lost its own
cluster's endpoints would send a third of its traffic across the Atlantic.

```mermaid
flowchart TD
    C["Caller in use1-prod-a,\nus-east-1c"] --> P0["Priority 0:\nsame cluster, same zone"]
    P0 -->|"not healthy enough"| P1["Priority 1:\nsame cluster, other zones"]
    P1 -->|"not healthy enough"| P2["Priority 2:\nuse1-prod-b,\nthrough its east-west gateway"]
    P2 -->|"not healthy enough"| P3["Priority 3:\neuw1-prod-a,\n76 ms away"]
```

### "Healthy enough": the overprovisioning factor

Envoy does not wait for priority 0 to be completely dead before using priority 1. It uses a rule with
a constant called the **overprovisioning factor**, which defaults to **1.4** (140%). The share of
traffic a priority keeps is:

```
share kept at priority 0  =  min(100%, healthy fraction of priority 0 × 1.4)
```

The remainder spills to priority 1 (and from there, by the same rule, onward). Work it through for
`eta-svc`'s priority-0 endpoints:

```
All healthy:            min(100%, 100% × 1.4) = 100%    nothing spills
80% healthy:            min(100%,  80% × 1.4) = 100%    nothing spills
71.4% healthy:          71.4% × 1.4           = 100%    the threshold
50% healthy:            50% × 1.4             =  70%    30% spills to priority 1
20% healthy:            20% × 1.4             =  28%    72% spills
0% healthy:                                       0%    everything spills
```

The factor exists so that losing a few endpoints does not immediately send traffic far away: the
survivors are assumed to have about 40% headroom. Notice the consequence: **while at least about 71%
of the local endpoints are healthy, the remaining ones take 100% of local traffic.** If they do not
actually have 40% headroom, they are overloaded before any traffic moves.

### What "healthy" means here — and why outlier detection is required

Envoy's notion of a healthy endpoint, in an Istio mesh, comes from two sources: Kubernetes readiness
(an endpoint that is not ready is not in the list at all) and **outlier detection** — the passive
health checking in which each sidecar counts errors from each endpoint and temporarily **ejects** an
endpoint that returns too many in a row.

Istio applies locality load balancing **only when outlier detection is configured** for the
destination. Without an `outlierDetection` block, Istio does not set up the priority ladder at all,
and every endpoint in the mesh is treated alike. Two consequences, both catalogued below:

- With no outlier detection, there is **no locality preference**: traffic is spread across all clusters
  in proportion to endpoint counts. Doc 11 computed what that cost for `catalog-read` (`X-07`): 62.5%
  of its calls from `use1-prod-a` left the cluster.
- With no outlier detection, there is also **no failover**: a local endpoint that returns errors on
  every call is never ejected, so it keeps receiving its share. (`R-01`)

And a third, subtler one. ⚠️ Istio's documented default for `maxEjectionPercent` is **10%** (verify for
your version). Envoy will never eject more than that share of an endpoint group. Apply it to a total
failure of `eta-svc` in `use1-prod-a`:

```
Endpoints that can be ejected, at most:            10%
Healthy fraction Envoy sees, at least:             90%
Share kept locally:                 min(100%, 90% × 1.4)  = 100%
```

With the default, **a total local failure never moves a single call** to the other cluster. Every call
still goes to local endpoints that are all failing. This is why Copperline's DestinationRule above sets
`maxEjectionPercent: 100`. It is the most common reason a carefully designed multi-cluster failover
does nothing on the day it is needed.

### How long ejection takes, and how many errors it costs

Doc 01 gave Copperline's outlier settings: **5 consecutive errors** eject an endpoint, and the
detector's periodic sweep runs every **10 seconds** (consecutive-error ejection happens as soon as the
fifth error is seen; the sweep governs the bookkeeping, including when ejected endpoints return).
Ejection lasts the **base ejection time**, 30 seconds, multiplied by the number of times that endpoint
has been ejected.

The important word is *each*. Every caller's sidecar runs its own detector, and must see five errors
*itself*. Take `eta-svc` (**introduced here**): **60 pods** per US cluster, called **6,000 times per
second** by about **300 caller pods**.

```
Calls per eta-svc pod:                    6,000 ÷ 60                     = 100 /s
Calls from one caller to one eta pod:     100 ÷ 300                      ≈ 0.33 /s
Time for one caller to see 5 errors:      5 ÷ 0.33                       ≈ 15 s
Errors before every caller has ejected
  one bad pod:                            300 callers × 5                = 1,500 errors
```

So one dead `eta-svc` pod costs about 1,500 failed calls, over about 15 seconds, before the whole
cluster stops sending to it — and with Istio's default retry policy (2 retries on connection failures
and 503s), most of those are retried onto a healthy pod and never seen by a user. Passive detection is
fast per endpoint but *distributed*: its cost scales with the number of callers. Doc 08 (`M-08`) covers
the opposite failure, where outlier detection ejects too much.

---

## When a whole cluster's share must move

There are two different failovers, and it helps not to confuse them.

- **Per-service failover inside the mesh.** `eta-svc` breaks in `use1-prod-a`; its callers in
  `use1-prod-a` keep running and send `eta-svc` calls to `use1-prod-b` through the east-west gateway.
  Only `eta-svc`'s traffic moves. Seconds.
- **Whole-cluster failover at the front door.** `use1-prod-a` is unusable; Route 53 stops sending
  customers there, and `use1-prod-b` receives all US traffic. Everything moves. About a minute and a
  half.

### What the surviving cluster can absorb, from doc 01

Each US cluster's pods target 60% CPU at 13,500 requests per second. When all 27,000 arrive at
`use1-prod-b`:

```
Instant capacity:     13,500 ÷ 0.60                                   = 22,500 requests/s
Share served:         22,500 ÷ 27,000                                 ≈ 83%
Excess:               27,000 − 22,500                                 = 4,500 requests/s
Time to double:       60 s HPA + 90 s nodes + 60 s start + 20 s ALB   ≈ 230 s
```

For about four minutes, roughly one request in six cannot be served at normal latency. That is the
*best case*. Three things make it worse, and each has its own scenario.

### The addresses run out before the capacity arrives

Doc 01 derived that doubling `use1-prod-b` from 150 to 300 nodes, with 45% of nodes placed in one zone,
leaves **33 nodes with no pod addresses** (`P-01`, in doc 03). What does that do to capacity? Of the
150 new nodes, 33 are unusable:

```
Share of new nodes that cannot start pods:   33 ÷ 150                  = 22%
```

In aggregate this is survivable: the remaining 267 nodes could carry the full load at about
`60% × 300 ÷ 267 ≈ 67%` CPU. The damage is **uneven and confusing**. The 33 broken nodes report
`Ready`, so the scheduler keeps placing pods on them; about 22% of all new pods — more for some services
by chance, fewer for others — sit in `ContainerCreating`. A service whose new replicas mostly landed on
those nodes does not scale at all, and its HPA keeps asking for more replicas, some of which land on
the same nodes. During an incident, with dashboards showing "300 nodes, all Ready", this is very hard
to see. Case study `CS-1` walks through it.

### Retries turn the excess into a storm

Now add retries. Istio's default retry policy gives every call **up to 2 retries** (3 attempts in all)
on connection failures and 503 responses. During the four minutes, the 4,500 excess requests per second
fail — and each is retried:

```
Excess requests:                                   4,500 /s
Attempts for each, with 2 retries:                 × 3
Attempts aimed at the excess:                      13,500 /s
Total offered to use1-prod-b:   22,500 + 13,500    = 36,000 attempts/s
Against capacity:               36,000 ÷ 22,500    = 160%
```

The retries do not create capacity; they consume it. At 160% offered load, *more* requests fail, which
produces *more* retries. And this is one layer: each edge request fans out to 6.5 internal calls (doc
01), and if three layers of the call graph each retry three times, one failing call at the bottom can
become `3 × 3 × 3 = 27` attempts. This is how a four-minute capacity shortfall becomes a self-sustaining
overload that continues after autoscaling has added the capacity. Scenario `R-05`, and the general
treatment in [`../../MicroservicesPOF`](../../MicroservicesPOF/README.md) (its feedback-loop class).

The tools that bound it:

- **Retry only at one layer** — normally the caller nearest the failure — and set `attempts: 0` on the
  others' routes.
- **Cap outstanding retries.** The DestinationRule's `connectionPool.http.maxRetries` limits how many
  retries one sidecar may have in flight to a destination at once; Istio's default is effectively
  unlimited. A per-sidecar cap of a handful turns a storm into a trickle. (Envoy also supports retry
  *budgets* — retries capped as a percentage of active requests; check whether your Istio version
  exposes them directly or only through an `EnvoyFilter`.)
- **Shed load at the front door** instead of letting every layer retry: the ingress gateway's local rate
  limit set near the cluster's instant capacity rejects the excess once, cheaply, rather than letting
  it fail three times deep inside the call graph.

### The east-west gateways carry per-service failover

Per-service failover pushes a service's whole cross-cluster load through the remote cluster's east-west
gateway. If `eta-svc` fails in `use1-prod-a`, all 6,000 calls per second from `use1-prod-a`'s callers
arrive at `use1-prod-b`'s four gateway pods:

```
Bytes through use1-prod-b's east-west gateway:   6,000 × 4 KB          = 24 MB/s
Per gateway pod:                                  24 ÷ 4                = 6 MB/s
```

That is easy for Envoy. But the gateway pods are sized for the payments flow, they run on general
nodes, and if *several* services fail over at once — which is what a partial cluster failure looks
like — the gateways carry a substantial share of a whole cluster's internal traffic. Copperline gives
each east-west gateway an HPA on CPU with a minimum of four replicas and a pod disruption budget, and
runs failover game days that fail over several services together, not one.

---

## Front-door failover and mesh failover are two loops

### The two loops, side by side

| | Route 53 (front door) | Istio (each internal call) |
|---|---|---|
| Decides | which cluster a customer request enters | which cluster's endpoint each internal call uses |
| Signal | a health check against one URL per cluster | errors seen by each caller's sidecar |
| Detection | 3 failures × 10 s = **30 s** | 5 consecutive errors, about **15 s** per caller for `eta-svc` |
| Takes effect | as resolvers' cached answers expire, up to the **60 s** TTL | immediately on the next call |
| Moves | all of a cluster's customer traffic | one service's calls |
| Returns traffic | after 3 successful checks, all at once | after the ejection time, per endpoint |

They are independent: neither knows what the other is doing. That is fine when they agree. It goes
wrong in two ways.

### When the two loops disagree

**The mesh has already failed over, and the front door has not noticed.** `checkout-svc` breaks in
`use1-prod-a`. Within seconds, `use1-prod-a`'s ingress gateway and callers send checkout calls to
`use1-prod-b` through the east-west gateway. Route 53's health check (which tests a lightweight
`/healthz` endpoint) still passes, so 50% of customers keep entering through `use1-prod-a` and crossing
to `use1-prod-b` for checkout. That is the mesh doing its job, and it may be the right outcome. But it
means `use1-prod-b`'s `checkout-svc` now serves all US checkouts *plus* the extra hop, and nobody has
decided whether that is intended.

**The front door fails over on a signal that the mesh would have handled.** Copperline's first version
of the Route 53 health check called a `/healthz/deep` endpoint that checked `checkout-svc`,
`payments-api` and `catalog-read` *in the local cluster only*. When `catalog-read` alone failed in
`use1-prod-a`, the mesh failed over `catalog-read` calls within seconds — and the deep check, which
bypassed the mesh's failover, reported the whole cluster unhealthy. Route 53 then moved *all* US traffic
to `use1-prod-b`, which had to absorb 27,000 requests per second (83% instantly, four minutes to the
rest) because of one service that the mesh had already handled. That is `R-06`.

### One owner per decision

The way out is to give each loop a question only it can answer:

- **The front-door health check answers: "can a request entering this cluster be served, using the same
  routing real requests use?"** It should call through the ingress gateway to a synthetic endpoint that
  exercises the critical path *with* mesh failover active. If the mesh can serve it from the other
  cluster, the front door stays.
- **The mesh answers: "which endpoint should this call use?"** per service, per call.
- **People answer: "should we drain this cluster?"** — for gray failure, where neither automatic signal
  is reliable (`R-07`), using the weighted records' weights.

Also know one more Route 53 behaviour before relying on it: if **every** record in a weighted set is
unhealthy, Route 53 treats them all as healthy and returns them all. A health check that fails in both
US clusters at once (because it depends on something shared, such as `use1-pci`) moves no traffic at
all — which is better than sending everyone nowhere, but means the check told you nothing.

---

## Coming back: failback

Failback is a failover in reverse, and it is usually done with less care, because the incident feels
over.

**In the mesh,** an ejected endpoint returns after its ejection time — 30 seconds the first time, 60
the second, 90 the third — whether or not it is ready for its share. If a service in `use1-prod-a` was
scaled down while its traffic was elsewhere, its few remaining pods receive a whole cluster's calls
when they return, fail, are ejected again for longer, and return again: traffic oscillates.

**At the front door,** Route 53 marks a recovered cluster healthy after 3 successful checks (30
seconds) and returns its full 50% at once. Consider what the autoscalers did meanwhile. A Kubernetes
HPA scales down after a **stabilisation window of 300 seconds** by default. If `use1-prod-a`'s outage
lasted longer than five minutes, its HPAs have shrunk to their minimum replica counts. Then:

```
Traffic returning at once:              13,500 requests/s
Capacity at minimum replicas:           Copperline's minimums are about 25% of peak replicas
                                        (introduced here)
                                        → about 13,500 × 25% ÷ 0.60 ≈ 5,600 requests/s instantly
```

`use1-prod-a` can serve about 40% of what returns to it. Its health check fails within 30 seconds,
Route 53 moves the traffic away again, `use1-prod-a`'s HPAs (which saw the spike) scale up, the check
passes, the traffic returns — the cluster flaps between failed and healthy every minute or two. That is
`R-03`.

The fixes are procedural more than technical: **fail back by hand, gradually**, by moving the
weighted records' weights from 0/100 to 10/90, 25/75 and 50/50 a few minutes apart, after pre-scaling
the recovering cluster; and **raise HPA minimums for the duration of an incident** so the drained
cluster does not shrink in the first place.

---

## Data residency: where traffic must never go

### The rule, and why the mesh cannot see it

Doc 01 stated Copperline's rule: services that process **personal data** must never serve an EU
request from the US; **stateless services with no personal data** (`eta-svc`'s travel-time model,
`catalog-read`'s product listings) may.

The mesh has no idea which services process personal data. Because Copperline's clusters follow
**namespace sameness** (doc 09) — `address-svc` in namespace `accounts` is the same service in every
cluster — `euw1-prod-a`'s istiod knows about `address-svc`'s US endpoints exactly as it knows about
`eta-svc`'s. Every mechanism in this doc that moves traffic between clusters therefore applies to
personal-data services too, unless something stops it:

- With no outlier detection, there is no locality preference, and an EU caller sends `address-svc`
  calls to all clusters in proportion to endpoint counts:

  ```
  EU share of endpoints:     6,400 ÷ (9,600 + 9,600 + 6,400)            = 25%
  Calls sent to the US:      100% − 25%                                  = 75%
  ```

  Three-quarters of the EU's address lookups processed in the US, on every request, with no error.
- With outlier detection and the failover priority above, `address-svc` stays in the EU *until* the EU
  endpoints are unhealthy — and then fails over to the US, exactly as designed for `eta-svc`.

Either way nothing fails; the system is simply operating outside the law. That is `R-04`.

### Making it impossible rather than unlikely

Copperline enforces residency in the EU cluster's control plane, where the decision is made:

```yaml
# euw1-prod-a's Istio mesh configuration (each primary has its own)
meshConfig:
  serviceSettings:
    - settings:
        clusterLocal: true
      hosts:
        - "*.accounts.svc.cluster.local"
        - "*.orders.svc.cluster.local"
        - "*.tracking.svc.cluster.local"
        - "*.customer-support.svc.cluster.local"
```

A **cluster-local** host is never routed outside the cluster: `euw1-prod-a`'s sidecars receive only
the local endpoints for it. If they are all down, calls fail — which is the correct outcome under the
rule. The list is maintained by the data-protection team as part of the service catalogue, not by each
service's owners.

Two further points, because residency is a place where defence in depth matters:

- **You cannot enforce it at the destination by identity.** All four clusters share the trust domain
  `copperline.internal`, so `checkout-svc` in the EU and `checkout-svc` in the US present the same
  SPIFFE identity, `spiffe://copperline.internal/ns/checkout/sa/checkout-svc`. A US AuthorizationPolicy
  cannot tell them apart. Separate trust domains per region would allow it, at the cost of more complex
  trust configuration (doc 09, `T-02`).
- **You can detect violations from telemetry.** Istio's standard request metrics carry
  `source_cluster` and `destination_cluster` labels. A query for any request with
  `source_cluster="euw1-prod-a"`, a destination cluster in the US, and a destination service in a
  personal-data namespace should always return zero; Copperline alerts on it.

---

## Locality can overload a zone

Locality preference reacts to **health**, not to **load**. That is the source of a failure that looks
like the opposite of everything above: traffic staying local when it would be better spread.

Doc 01 recorded that Karpenter placed **45%** of new nodes in one zone during a game day. Suppose the
callers of `eta-svc` follow that skew (they run on those nodes), while `eta-svc`'s own pods are spread
evenly by a topology spread constraint:

```
Callers in us-east-1c:                45% of eta-svc's calls
eta-svc pods in us-east-1c:           33.3% of eta-svc's pods
Load on each eta-svc pod there:       45% ÷ 33.3%                      ≈ 1.35× the average
CPU at that load, from a 60% target:  60% × 1.35                       ≈ 81%
```

The pods in that zone run at about 81% CPU while those in the other zones run at about 49%
(`60% × 27.5% ÷ 33.3%`). Nothing is unhealthy, so nothing spills. The HPA sees an average near 60% and
does not scale. Latency in `us-east-1c` rises; a little more load and the pods there start failing,
get ejected, and *then* traffic spills — to the other zones, all at once.

Options, with their costs:

- **Spread callers and callees the same way** — the same topology spread constraints for both, so local
  capacity matches local demand. Cost: less freedom for the node autoscaler.
- **Weighted locality distribution** — Istio's `localityLbSetting.distribute` can send, say, 80% of a
  zone's calls locally and 20% to the other zones, which smooths skew at the price of 20% cross-zone
  bytes. Cost: money, roughly a fifth of what locality saved.
- **Least-request balancing** (already in Copperline's rule) helps *within* a priority but does not
  move traffic between priorities.

Doc 04's `S-06` is the same problem for Kubernetes' own topology-aware routing.

---

## When not to fail over per service

Per-service, cross-cluster failover is powerful and expensive in attention. You probably should not
build it if:

- **Your clusters do not share a network you trust.** Failover through east-west gateways inherits every
  scenario in doc 11.
- **Your services are not stateless.** Failing over a service that writes to a regional database does
  not move the database; the remote copy of the service writes to *its* region's database, and now you
  have a data problem.
- **You have not rehearsed it at peak.** The numbers that matter — 83% capacity, 33 nodes short, 160%
  offered load — appear only under failover at peak, and a design that has never met them will meet
  them during an outage.

Front-door failover alone (DNS between self-contained clusters) is simpler, and for many systems it is
enough.

---

## The multi-cluster routing failure catalogue

### R-01 · Locality failover never triggers

**What you see.** A service fails completely in one cluster — every call returns 503 — and the callers
in that cluster keep sending to it. The service is healthy in the other US cluster, failover was
"configured", and nothing moves. Error rates for the calling services in the affected cluster stay high
until someone intervenes by hand.

**Mechanism.** One of three gaps. (1) The DestinationRule has no `outlierDetection` block, so Istio sets
up no priorities at all — there is nothing to fail over *between*. (2) Outlier detection exists but
`maxEjectionPercent` is at its default of 10%: Envoy ejects at most a tenth of the endpoints, sees at
least 90% healthy, and keeps `min(100%, 90% × 1.4) = 100%` of traffic local. (3) The failures are not
the kind outlier detection counts: the service returns `200` with an error body, or the calls time out
on the caller's side in a way the configured detector does not count.

**Confirm it.** Look at the caller's view of the destination's endpoints and their priorities:

```bash
istioctl --context use1-prod-a proxy-config endpoints catalog-web-6f7d9c8b5-p4kx2 -n catalog \
  --cluster "outbound|8080||eta-svc.eta.svc.cluster.local" -o json \
  | jq -r '.[].hostStatuses[] | [.address.socketAddress.address, .priority // 0,
           .healthStatus.edsHealthStatus, (.healthStatus.failedOutlierCheck // false)] | @tsv'
kubectl --context use1-prod-a -n eta get destinationrule eta-svc -o yaml
```

All endpoints at priority 0 means no locality priorities (gap 1). Local endpoints at priority 0 with only
a few marked `failedOutlierCheck` while the service is failing everywhere locally means the ejection cap
(gap 2). Sidecar stats `outlier_detection.ejections_overflow` counting up confirm ejections refused
because of the cap.

**Recover.** Apply a DestinationRule with outlier detection, an explicit `failoverPriority`, and
`maxEjectionPercent: 100`. The change takes effect within seconds of istiod's push. If the service
returns errors as `200`s, fail over by hand instead (a temporary DestinationRule that routes the subset
to the other cluster, or scaling the local deployment to zero so its endpoints disappear).

**Prevent.** Make a default DestinationRule with outlier detection and `maxEjectionPercent: 100` part of
every service's chart, and lint for it in CI. Test per-service failover in a game day by making one
service in one cluster return 503s.

### R-02 · Failover sends all the load to a cluster sized for half

**What you see.** Minutes after a cluster fails over, the surviving cluster's latency climbs and its error
rate rises, even though it was healthy a moment ago and nothing in it changed. Autoscaling is visibly
working — HPAs raising replicas, nodes launching — but the cluster is not catching up, or catches up
much more slowly than the game-day estimate.

**Mechanism.** Each US cluster runs at 60% CPU on half the load, so it can absorb 22,500 of 27,000
requests per second immediately and needs about 230 seconds of autoscaling for the rest. Any delay in
that chain extends the shortfall: node launches slowed by capacity shortages, images pulled from a
throttled registry, and — at Copperline — one zone's pod subnet running out of prefixes, leaving 33 new
nodes that are `Ready` but cannot start pods (`P-01`).

**Confirm it.** Compare offered load with instant capacity, then follow the autoscaling chain to the
slowest step:

```bash
kubectl --context use1-prod-b get hpa -A --sort-by=.status.currentReplicas | tail -20
kubectl --context use1-prod-b get pods -A --field-selector=status.phase=Pending -o wide | wc -l
kubectl --context use1-prod-b get pods -A -o wide | grep ContainerCreating \
  | awk '{print $8}' | sort | uniq -c | sort -rn | head
kubectl --context use1-prod-b get events -A --field-selector reason=FailedCreatePodSandBox | tail
```

Many `ContainerCreating` pods concentrated on a few dozen nodes, with sandbox errors mentioning IP
assignment, point to address exhaustion; check the zone's free prefixes as `P-01` describes.

**Recover.** Shed load at the front door (the ingress gateway's rate limit) rather than letting the
shortfall turn into retries. For address exhaustion, cordon the nodes that cannot get prefixes so the
scheduler stops sending pods to them, and constrain the node autoscaler to the zones with free prefixes.

**Prevent.** Size for failover explicitly: either run each cluster with enough headroom to absorb its
sibling's load immediately, or accept the shortfall and design load shedding for it. Size pod subnets
for the *failover* node count with a zone skew, not the normal count. Rehearse whole-cluster failover at
peak at least twice a year.

### R-03 · Failback flaps between clusters

**What you see.** After an incident, traffic is returned to the recovered cluster and the incident appears
to restart: errors rise in the recovered cluster, traffic moves away again, then back, every minute or
two. Route 53 health-check status for the recovered cluster alternates between healthy and unhealthy.
In the mesh, the same pattern on a single service: endpoints ejected, returned, ejected again for
longer.

**Mechanism.** Traffic returns all at once to a cluster that is not ready for it. Route 53 returns the
full 50% after 30 seconds of passing checks; HPAs in the recovered cluster have scaled down to their
minimums during an outage longer than their 300-second stabilisation window, so it can serve only about
40% of what returns. It fails its health check, traffic leaves, its HPAs react to the spike, it passes
again, traffic returns. The mesh version is the same with endpoints and ejection times.

**Confirm it.** Lay the Route 53 health-check history against the recovered cluster's replica counts:

```bash
aws route53 get-health-check-status --health-check-id "$USE1_PROD_A_HC" \
  --query 'HealthCheckObservations[].StatusReport.[CheckedTime,Status]' --output text | sort | tail
kubectl --context use1-prod-a get hpa -A -o custom-columns=\
NS:.metadata.namespace,NAME:.metadata.name,CUR:.status.currentReplicas,MIN:.spec.minReplicas | head -30
```

Replica counts at their minimums when traffic returned, and alternating health status, confirm it.

**Recover.** Take the decision away from the automatic loop: set the recovered cluster's weighted record
to 0, pre-scale it (raise HPA minimums to the replica counts the surviving cluster is running at), then
raise its weight in steps — 10, 25, 50 — a few minutes apart, watching error rate and latency at each.

**Prevent.** Write failback into the runbook as a manual, stepped procedure. During any incident that
drains a cluster, raise its HPA minimums so it does not shrink. In the mesh, keep ejection times growing
with repeated ejections (the default) so a flapping endpoint is held out longer each time.

### R-04 · Failover violates data residency

**What you see.** Usually nothing — no errors, no latency alert. It is found by an audit, a data-protection
review, or the residency alert: EU requests to personal-data services processed in a US cluster. Sometimes
it is noticed as a slight latency increase on an EU service that "should" be local.

**Mechanism.** Because of namespace sameness, the EU cluster's control plane knows about the US endpoints of
every personal-data service. Without outlier detection, EU callers spread calls over all clusters by
endpoint count — 75% to the US. With outlier detection and a failover priority, calls go to the US whenever
the EU endpoints are unhealthy. Nothing in the mesh knows that some services must never leave the region.

**Confirm it.** Query the request metrics for cross-region calls to personal-data namespaces:

```promql
sum by (destination_service_namespace, destination_cluster) (
  rate(istio_requests_total{
    reporter="source",
    source_cluster="euw1-prod-a",
    destination_cluster=~"use1-.*",
    destination_service_namespace=~"accounts|orders|tracking|customer-support"
  }[5m]))
```

Any non-zero result is a violation. Then look at the EU caller's endpoints for that service with
`istioctl --context euw1-prod-a proxy-config endpoints …`: US gateway addresses in the list mean the
service is not cluster-local.

**Recover.** Add the namespaces to `euw1-prod-a`'s cluster-local `serviceSettings` and confirm, with
`proxy-config endpoints`, that EU sidecars now list only EU endpoints. Report the violation through the
data-protection process; recovery of the network is the easy half.

**Prevent.** Make the cluster-local list part of the EU cluster's mesh configuration, owned by the
data-protection team and generated from the service catalogue's data classification. Alert continuously
on the query above. Treat any new personal-data namespace as needing an entry before its first deploy.

### R-05 · A retry storm across clusters during a partial failure

**What you see.** A partial failure — one cluster's capacity short, or one service degraded — turns into a
much larger outage than its cause. Request volume at the surviving cluster's services rises well above the
customer request rate; error rates stay high even after autoscaling has caught up; dashboards show internal
call rates two or three times their normal ratio to edge traffic.

**Mechanism.** Retries consume the capacity they are trying to reach. With 2 retries per call, 4,500 excess
requests per second become 13,500 attempts, offering 36,000 attempts per second to a cluster that can serve
22,500 — 160%. More failures produce more retries, and multiple retrying layers multiply: three layers of
three attempts make 27 attempts per failing leaf call. Cross-cluster calls add a further multiplier when a
caller retries locally, then fails over, then retries remotely.

**Confirm it.** Compare the retry rate with the request rate, per service, in the surviving cluster:

```promql
sum by (cluster_name) (rate(envoy_cluster_upstream_rq_retry{cluster_name=~"outbound.*"}[1m]))
/
sum by (cluster_name) (rate(envoy_cluster_upstream_rq_total{cluster_name=~"outbound.*"}[1m]))
```

(Exact metric and label names depend on which Envoy statistics your mesh exports; doc 15 lists
Copperline's.) Retry ratios far above a few percent, at several layers at once, confirm a storm.

**Recover.** Stop the multiplication first: reduce retries to zero on all but one layer (a VirtualService
change, effective in seconds), and shed load at the front door. Then let autoscaling catch up. Do not
restart services to "clear" the storm — new pods start with cold caches and empty connection pools,
which makes each request more expensive.

**Prevent.** One retrying layer per call path; caps on outstanding retries (`maxRetries`) or retry budgets;
a front-door rate limit sized to the cluster's instant capacity; and failover game days that measure the
retry ratio, not just the error rate.

### R-06 · DNS-level and mesh-level failover disagree

**What you see.** A failure in one service causes a whole-cluster failover at the front door that nobody
expected, moving all customer traffic to the other cluster; or the opposite, a cluster that is clearly
failing for customers stays in DNS because its health check passes while the mesh is quietly sending its
internal calls elsewhere.

**Mechanism.** Route 53 and the mesh make independent decisions from different signals. A front-door health
check that tests local dependencies *without* mesh failover reports the cluster unhealthy for a failure the
mesh had already absorbed; Route 53 then moves all traffic. A health check that tests too little (a static
`/healthz`) reports healthy while the mesh routes most of the cluster's work through the other cluster's
east-west gateway.

**Confirm it.** Lay the two timelines side by side: Route 53 health-check status changes, and the per-cluster
request metrics with `source_cluster` and `destination_cluster` labels. A Route 53 transition that follows a
single service's failure, which the mesh had already moved, is the first variant. A steady, large flow from
`use1-prod-a` to `use1-prod-b` through the east-west gateway while Route 53 still sends half of the
customers to `use1-prod-a` is the second.

**Recover.** If the front door failed over unnecessarily, return traffic gradually (`R-03`'s procedure) once the
service's mesh failover is confirmed working. If the front door is not failing over when it should, drain the
cluster by hand with the weighted record.

**Prevent.** Make the front-door health check call through the ingress gateway along the real request path,
with mesh failover active, so it answers "can a request entering here be served?" and nothing narrower.
Decide and document which loop owns which decision.

### R-07 · Gray failure of a whole cluster

**What you see.** One cluster's customer-facing error rate or latency is clearly worse than its sibling's — say
8% of requests failing in `use1-prod-a` against 0.1% in `use1-prod-b` — but every health check passes, no
endpoint is ejected, Route 53 keeps sending 50% of US traffic there, and the mesh keeps preferring local
endpoints.

**Mechanism.** **Gray failure** is a partial failure that the system's own health signals do not see. Both
automatic loops look for concentrated failure: Route 53 for a failing health-check URL, outlier detection for
consecutive errors from one endpoint. A failure spread thinly across many endpoints — one zone's nodes with a
full conntrack table (`L-01`), a broken east-west gateway pod affecting a quarter of cross-cluster connections,
a bad node image on a fifth of the nodes — rarely produces five errors in a row from one endpoint. With 8% of
calls failing independently, the chance that five consecutive calls to an endpoint all fail is:

```
0.08 ^ 5                                                              ≈ 0.0000033
```

At about 9.75 calls per second per endpoint (`87,750 ÷ 9,000`), a given endpoint sees a run of five failures
roughly once every `1 ÷ (9.75 × 0.0000033) ≈ 31,000` seconds — about eight and a half hours, and that is
counting all callers together; any single caller, which is what outlier detection counts per, sees it far
less often. In practice, nothing is ever ejected.

**Confirm it.** Compare the clusters with each other rather than against thresholds: the same service's error
rate and latency in `use1-prod-a` and `use1-prod-b`, side by side. A large, steady difference with passing
health checks is gray failure. Then bisect inside the bad cluster by zone, node and pod (doc 13) to find the
fraction's fingerprint.

**Recover.** Drain the cluster by hand: set its weighted record to 0 (after confirming the other cluster can
absorb the load, `R-02`), and, if internal calls from other clusters reach it, temporarily mark its endpoints
lower priority. Then debug it without customer traffic on it.

**Prevent.** Alert on *differences* between sibling clusters (doc 15), not only on absolute thresholds, and
give the on-call engineer the authority and the runbook to drain a cluster on that signal alone.

---

## What to take away

1. **Prefer near, explicitly.** Same zone, then same cluster, then the other cluster in the region, then
   another region — stated with `failoverPriority` in that label order, because Istio's default locality
   compares zones, not clusters, and treats two clusters in the same zone as one place.
2. **Locality and failover exist only with outlier detection, and failover needs `maxEjectionPercent: 100`.**
   With the 10% default, a total local failure never moves a call: `90% × 1.4` is still 100%.
3. **Envoy spills by health, not by load.** A priority keeps `healthy fraction × 1.4` of its traffic, so
   local survivors take everything until fewer than about 71% are healthy — and a zone with more callers
   than callees runs hot without anything spilling.
4. **The surviving cluster serves 83% instantly and the rest after about four minutes** — longer if addresses
   run out, and much worse if retries turn 4,500 excess requests per second into 13,500. Retry at one
   layer, cap retries, and shed load at the front door.
5. **Front-door and mesh failover are two loops** with different signals and speeds. Make the front-door
   check test the real request path with mesh failover active, and give gray failure to people.
6. **Fail back by hand, in steps, after pre-scaling.** All-at-once failback to a scaled-down cluster flaps.
7. **Residency is a routing constraint the mesh cannot infer.** Make personal-data services cluster-local in
   the EU control plane, and alert on any EU-to-US request to them.

Next: [13-the-debugging-method-hop-by-hop.md](13-the-debugging-method-hop-by-hop.md), which turns everything
in the primer so far into a method for finding the broken hop in a failing flow.
