# Network Policy and Egress

The Kubernetes network model (doc 00) says every pod can reach every other pod. For a small cluster
that is convenient. For Copperline — 210 services written by 40 teams, a payments cluster inside the
scope of a card-security audit, and customer data that must stay in the EU — it is a liability. If
`promo-engine` is compromised, nothing in the network model stops it from connecting to
`card-vault`.

This doc covers the two halves of controlling where traffic may go:

- **NetworkPolicy**, the Kubernetes object that restricts which pods may talk to which. Its rules are
  short, but its semantics contain three surprises that cause most policy incidents: selecting a pod
  for the first time *changes its default* from allow to deny; the placement of a single dash in YAML
  decides whether two conditions are combined with AND or with OR; and a policy that the CNI plugin
  does not enforce is accepted by the API server and silently does nothing.
- **Egress**: how traffic leaves the cluster for the internet or a partner, through address
  translation and NAT gateways that have limits of their own — limits counted per destination, which
  is not a granularity anyone monitors until it runs out.

A third theme runs through both: **policy is written in terms of pod labels, but packets carry
addresses.** Wherever something on the path replaces the source address — an ingress gateway, a
node's source NAT, an east-west gateway between clusters — a policy written in terms of the
original pod stops matching. That is why cross-cluster traffic (`F-08`) needs a different kind of
rule.

The failure catalogue at the end, `F-01` to `F-08`, is the detailed version.

---

## What a NetworkPolicy is

A **NetworkPolicy** is a namespaced object with three parts:

1. a **pod selector** — which pods in this namespace the policy applies to;
2. **policy types** — whether it governs **ingress** (traffic arriving at those pods), **egress**
   (traffic they send), or both;
3. **rules** — lists of sources (for ingress) or destinations (for egress), each optionally with
   ports, describing traffic that is **allowed**.

Here is the policy the `inventory` team wrote to let `checkout-svc` call `inventory-svc`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-checkout
  namespace: inventory
spec:
  podSelector:
    matchLabels:
      app: inventory-svc
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: checkout
          podSelector:
            matchLabels:
              app: checkout-svc
      ports:
        - protocol: TCP
          port: 8080
```

In words: "pods labelled `app: inventory-svc` in the `inventory` namespace accept TCP 8080 from pods
labelled `app: checkout-svc` in the `checkout` namespace."

### The rule that surprises everyone: selection flips the default

Read that policy again and ask: what does it say about traffic from `catalog-svc`? Nothing. It lists
only what is allowed. So you might expect `catalog-svc`'s calls to be unaffected.

They are not. NetworkPolicy works like this:

- A pod that **no** policy selects (for a given direction) is **non-isolated**: all traffic in that
  direction is allowed. This is the default for every pod.
- The moment **any** policy selects a pod for ingress, the pod becomes **isolated for ingress**:
  only traffic that **some** policy explicitly allows is accepted. Everything else is dropped.
- Egress works the same way, independently.
- Policies are **additive**. If two policies select the same pod, the allowed set is the union of
  both. There is no "deny" rule in a NetworkPolicy, and no ordering.

So the `allow-checkout` policy does two things: it allows `checkout-svc`, and — because it is the
first policy to select `inventory-svc` — it **denies everything else**: `catalog-svc`'s calls, the
ingress gateway's traffic for the public `/v1/stock` route, and Prometheus scraping the sidecar's
metrics port. That is `F-01`, and it is the most common NetworkPolicy incident by a wide margin.

Two more consequences of the model are worth stating plainly:

- **A connection needs permission at both ends.** If `checkout` is isolated for egress and `inventory`
  is isolated for ingress, the connection works only if `checkout`'s egress policy allows it *and*
  `inventory`'s ingress policy allows it. Replies to an allowed connection are always allowed.
- **Denied traffic is usually dropped, not refused.** The client sees a **timeout**, not "connection
  refused" — so a policy problem looks like a slow or unreachable network, not like a rejection.
  Envoy reports it as `UF` (upstream connection failure) after its connect timeout. When a call that
  used to work starts timing out right after a policy change, suspect the policy first.

### What NetworkPolicy cannot express

The standard object is deliberately small. It cannot:

- **deny** specific traffic while allowing the rest (only allow-lists);
- block traffic **from the pod's own node** — Kubernetes always allows it, which is why kubelet
  health probes keep working under any policy;
- match **hostnames** such as `api.partner-maps.example` — only labels and IP ranges (`ipBlock`);
- look at **HTTP** — paths, methods, headers;
- identify a caller in **another cluster** by its labels.

Each implementation adds its own extensions to fill these gaps: Calico has cluster-wide
`GlobalNetworkPolicy` with ordered allow and deny rules; Cilium has `CiliumNetworkPolicy` with
hostname (FQDN) rules and HTTP-aware rules. SIG Network is also developing cluster-scoped policy
objects for administrators (the AdminNetworkPolicy work, being reshaped into a single cluster-wide
policy API); check its status before depending on it. And at Copperline the mesh adds a separate,
identity-based layer: Istio's **AuthorizationPolicy**, which allows or denies requests by the
caller's mTLS identity — `spiffe://copperline.internal/ns/checkout/sa/checkout-svc` — and by HTTP
method and path. The two layers complement each other: NetworkPolicy decides which packets may reach
a pod at all; AuthorizationPolicy decides which authenticated callers may make which requests. Only
the second works across clusters (`F-08`).

---

## The two selector forms: AND versus OR

A `from` (or `to`) entry can contain a `namespaceSelector`, a `podSelector`, or both. Whether "both"
means AND or OR depends on whether they are **in the same list item** or **in two list items** —
which in YAML comes down to a single `-`.

**One item, both selectors — AND:** pods labelled `app: checkout-svc` *that are in* the `checkout`
namespace.

```yaml
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: checkout
          podSelector:
            matchLabels:
              app: checkout-svc
```

**Two items — OR:** *any* pod in the `checkout` namespace, **or** any pod labelled
`app: checkout-svc` in the policy's *own* namespace.

```yaml
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: checkout
        - podSelector:
            matchLabels:
              app: checkout-svc
```

The second version is easy to write by accident — most YAML editors will happily insert the dash —
and it is much more permissive than intended. Note also that a `podSelector` on its own, without a
`namespaceSelector`, always means "in the policy's own namespace". `F-02` is a real example from the
payments cluster.

---

## Who enforces the policy at Copperline

A NetworkPolicy is only text until a **policy engine** turns it into packet filters on each node.
Kubernetes accepts policies whether or not anything enforces them.

**In the three general clusters**, the AWS VPC CNI gives pods their addresses, and **Calico runs in
policy-only mode** alongside it: Calico's per-node agent (Felix) watches policies, pods and
namespaces, and writes iptables rules on each node that filter traffic to and from that node's pods
by address. Pod labels become sets of addresses; when a pod starts, Felix on *every* node that has a
policy mentioning that pod's labels updates its address sets. So, like kube-proxy (doc 04), Calico's
enforcement is a control plane converging across 150 nodes, and a brand-new pod can be blocked for a
moment until every node has learned its address.

**In `use1-pci`**, **Cilium** enforces policy with eBPF programs. Cilium assigns each distinct set of
labels a numeric **security identity**, carries that identity with the traffic, and filters by
identity rather than by address. Its flow visibility tool, **Hubble**, records the verdict for every
flow — `FORWARDED` or `DROPPED`, with the policy that decided — which is why the PCI team chose it:
the audit can see exactly what was denied and why.

Two consequences for debugging:

- Commands differ by cluster. In `use1-pci`, `hubble observe --verdict DROPPED` answers "what is
  being denied?" in seconds. In the general clusters you need Calico's flow logs or the node's
  iptables counters (doc 14).
- **Host-network pods are not subject to pod-level policies** in either engine — they use the node's
  address and namespace. A NetworkPolicy that selects a host-network pod does nothing for it
  (`F-03`).

---

## Policy and the mesh: the ports nobody remembers

A pod with an Istio sidecar receives traffic on more ports than the application's own. Before
writing ingress policy for meshed pods, list all of them:

| Port | Used by | Direction for the pod |
|---|---|---|
| application port (8080) | callers, through their sidecars | ingress |
| 15008 | HBONE tunnel traffic, if any ambient or waypoint components send to the pod | ingress |
| 15020 | merged Prometheus metrics, and the rewritten kubelet probes | ingress (from Prometheus; probes come from the node and are always allowed) |
| 15090 | Envoy's own Prometheus metrics | ingress (from Prometheus) |
| 15012 | the sidecar's connection to istiod for configuration and certificates | **egress** to `istio-system` |
| 53 | DNS | egress (see doc 05, `D-04`) |

A pod isolated for egress whose policy forgets 15012 cannot fetch its certificate when it starts; the
sidecar never becomes ready, and neither does the pod. A pod isolated for ingress whose policy
forgets Prometheus disappears from dashboards — which is how `F-07` is usually discovered, days later.

---

## Egress: how traffic leaves the cluster

When `eta-svc` in `use1-prod-b` calls `api.partner-maps.example`, the packet takes this path:

```mermaid
flowchart LR
    POD["eta-svc pod\n100.64.x.x"] -->|"1. leaves the pod"| NODE["node\n10.20.x.x"]
    NODE -->|"2. VPC CNI source NAT\nto node address"| RT["subnet route table\n0.0.0.0/0 to NAT"]
    RT -->|"3. same-zone NAT gateway"| NAT["NAT gateway\none Elastic IP"]
    NAT -->|"4. source NAT to\nthe Elastic IP"| P["api.partner-maps.example\none address, port 443"]
```

1. The packet leaves the pod with its pod address as the source.
2. The **AWS VPC CNI translates the source** to the node's primary address, because the destination
   is outside the VPC's address ranges (this is the CNI's default behaviour for such destinations).
   The pod's own address is now gone from the packet.
3. The node's subnet **route table** sends internet-bound traffic to a **NAT gateway** — by design,
   the one in the same Availability Zone. Copperline's design has one NAT gateway per zone.
4. The **NAT gateway translates the source again**, to its **Elastic IP** (a fixed public address),
   choosing a source port for the connection. The partner sees only that Elastic IP.

Two consequences follow from step 4, and they are the subject of `F-05` and `F-06`.

### A NAT gateway's ports are counted per destination

A TCP connection is identified by its **five-tuple**: protocol, source address, source port,
destination address, destination port (doc 02). After translation, every connection from one NAT
gateway to `api.partner-maps.example:443` has the *same* protocol, source address (the Elastic IP),
destination address and destination port. Only the source port differs. So the number of
simultaneous connections one NAT address can hold **to that one destination** is limited by the number
of usable source ports. AWS documents the limit as **55,000 simultaneous connections to each unique
destination** (destination address, port and protocol) per NAT address.

Copperline's normal partner traffic, from doc 01:

```
eta-svc calls to the partner, per US cluster:   2,400 per second
Mean response time:                              180 ms
Connections in flight (Little's Law):            2,400 × 0.18 s        = 432
Per NAT gateway, 3 zones:                        432 ÷ 3               = 144 of 55,000
```

At 144 out of 55,000, the limit seems irrelevant. But Little's Law makes the in-flight count
proportional to **response time**, and response time is controlled by the partner, not by you. If the
partner slows to 25 seconds per response:

```
Connections in flight:                           2,400 × 25 s          = 60,000
Per NAT gateway, 3 zones:                        60,000 ÷ 3            = 20,000 of 55,000   — still fits
Through a single NAT gateway:                    60,000                 of 55,000           — does not
```

Whether a partner slowdown becomes an outage depends on how the traffic is spread across NAT
addresses — and on whether anything bounds how long `eta-svc` waits (it should). `F-05` is the day
both went wrong in `use1-prod-b`.

### Egress addresses are part of someone else's configuration

The routing partner allow-lists Copperline's NAT Elastic IPs: three per general cluster, nine in all.
Those nine addresses are not just Copperline's configuration any more; they are entries in a
firewall Copperline does not control. Anything that changes an egress address — recreating a NAT
gateway, adding a zone, routing a cluster through a different gateway, enabling a new egress path —
breaks the partner's allow-list until the partner updates it, which takes a support ticket and days.
That is `F-06`.

### Controlling egress inside the mesh

Copperline's mesh is configured with `outboundTrafficPolicy: REGISTRY_ONLY` in `use1-pci`: a sidecar
may only call hosts the mesh knows about, so every external destination needs a `ServiceEntry` (a
mesh object declaring an external host). The payments processor's API is declared, and nothing else
is reachable. In the general clusters the policy is `ALLOW_ANY`, because 40 teams call dozens of
external services and the platform team has not yet catalogued them. For payments, Cilium adds a
hostname-based egress rule as a second layer, so that even a pod without a sidecar cannot reach
anything but the processor.

Where a partner insists on a small, stable set of source addresses, an **Istio egress gateway** — a
dedicated proxy fleet that all traffic to that partner is routed through — gives one place to attach
dedicated NAT addresses and one place to observe the traffic. It is more moving parts; use it when the
partner's allow-list, or an audit, requires it.

---

## Policy across clusters: where labels stop meaning anything

When `checkout-svc` in `euw1-prod-a` calls `payments-api` in `use1-pci`, follow the source address:

```mermaid
flowchart LR
    CK["checkout-svc pod\neuw1-prod-a\n100.64.20.15"] -->|"source NAT by VPC CNI\nto node 10.30.x.x"| TGW["Transit Gateways"]
    TGW --> NLB["internal NLB\nuse1-pci :15443"]
    NLB --> EW["istio-eastwestgateway\nuse1-pci"]
    EW -->|"new connection\nsource = gateway pod"| PAY["payments-api pod\nuse1-pci"]
```

By the time the packet reaches `payments-api`, its source is an **east-west gateway pod in
`use1-pci`**. Nothing in the packet says "checkout" — the label exists only in `euw1-prod-a`'s API
server, and the pod address `100.64.20.15` could belong to any of four clusters. A NetworkPolicy in
`use1-pci` that allows "pods labelled `app: checkout-svc`" matches nothing that ever arrives.

The only thing that still identifies the caller is **inside the TLS connection**: the sidecar in
`euw1-prod-a` presented a certificate for `spiffe://copperline.internal/ns/checkout/sa/checkout-svc`,
and the east-west gateway passed that TLS session through unopened (doc 11). So cross-cluster policy
has to be written in two layers:

- **NetworkPolicy, by address and gateway:** in `use1-pci`, allow `payments-api` to receive from the
  east-west gateway pods; allow the east-west gateway to receive on 15443 from the three general
  clusters' node ranges (`10.10.0.0/16`, `10.20.0.0/16`, `10.30.0.0/16`). In the general clusters,
  allow `checkout`'s egress to `use1-pci`'s east-west load balancer, by address range and port
  15443 — because a pod selector cannot describe a pod in another cluster.
- **AuthorizationPolicy, by identity:** in `use1-pci`, allow requests to `payments-api` only from the
  principal `copperline.internal/ns/checkout/sa/checkout-svc`, for `POST /v1/authorize` and the
  related paths. This is where "only checkout may authorize payments" is actually enforced.

`F-08` is what happens when the first layer is written as if the clusters were one.

---

## The policy and egress failure catalogue

### F-01 · The first policy flips a pod to default-deny

**What you see.** Minutes after a team applies a NetworkPolicy that *allows* one caller, other callers
of the same pods start timing out. In Copperline's case, the `inventory` team's `allow-checkout`
policy went out in `use1-prod-b`; `catalog-svc`'s calls to `inventory-svc` started failing with Envoy
`UF` errors after a 10-second connect timeout, the public `/v1/stock` route returned 503 through the
ingress gateway, and `inventory-svc` vanished from the metrics dashboards. `checkout-svc`, the one
caller the policy mentioned, was fine.

**Mechanism.** The policy was the first to select `inventory-svc` for ingress, so it changed the pods
from "allow everything" to "allow only what some policy lists". It listed only `checkout-svc`. Calico
dropped every other caller's packets, which the callers saw as timeouts.

**Confirm it.** List every policy that selects the pod, and find out which traffic is being dropped:

```bash
kubectl --context use1-prod-b -n inventory get networkpolicy
kubectl --context use1-prod-b -n inventory describe networkpolicy allow-checkout
```

Then test from a caller that should fail and one that should succeed, by IP and port, to take DNS and
the mesh out of the picture (doc 14 has the debug-pod commands). The failing caller timing out, and
Calico's flow logs showing `deny` for that source, confirm it.

**Recover.** Add allow rules for the legitimate callers that the policy now blocks (the gateway,
Prometheus, the other services), rather than deleting the policy — deleting it removes the protection
the team wanted.

**Prevent.** Make **namespace-wide baseline policies** part of the platform's namespace template —
allow DNS, allow the ingress gateway, allow Prometheus, allow istiod — applied before any team writes
service-specific rules. Then a team's first policy is never the one that flips the default. Before
applying a new policy, list the pod's current callers from mesh telemetry (who has called this
service in the last seven days?) and check that each one is covered.

### F-02 · `namespaceSelector` and `podSelector`: AND versus OR

**What you see.** Either a policy allows far more than intended — found by an audit, a penetration
test or a scanner, never by an error — or it allows far less, and the intended caller is blocked. The
policy *looks* correct when read quickly.

**Mechanism.** In `use1-pci`, the policy protecting `ledger-svc` was meant to allow "pods labelled
`app: payments-api` in the `payments` namespace". It was written with the two selectors as separate
list items:

```yaml
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: payments
        - podSelector:
            matchLabels:
              app: payments-api
```

That means "any pod in `payments`" **or** "pods labelled `app: payments-api` in the `ledger`
namespace". Every pod in the `payments` namespace — including a batch job that imports processor
reports from a file share — could reach the ledger directly. The PCI audit found it.

**Confirm it.** Read the policy as the engine reads it. In Cilium clusters, ask Cilium what it
computed:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium policy get -o json \
  | jq '.[] | select(.labels[]? | contains("ledger"))'
```

Then test from a pod that should be denied — here, the import job's pod — and see it succeed.

**Recover.** Merge the two selectors into a single list item (AND) and apply. Verify with the same
negative test.

**Prevent.** Policy unit tests in the pipeline: for each policy, a short list of "must allow" and
"must deny" source and destination pairs, checked by a policy simulator before merge. Negative tests
matter most, because an over-permissive policy never produces an error on its own.

### F-03 · Policies that are silently not enforced

**What you see.** Nothing — which is the problem. Policies exist, `kubectl` shows them, reviews
approved them, and traffic they should block flows freely. Usually discovered by a penetration test or
by a deliberate negative test.

**Mechanism.** Kubernetes stores NetworkPolicies whether or not anything enforces them. Copperline
found three ways to end up unenforced:

1. **No engine.** `euw1-prod-a` was rebuilt in early 2026 from an infrastructure template that
   installed the VPC CNI without its policy agent and did not install Calico. Every policy migrated
   to the new cluster was inert for five weeks.
2. **Host-network pods.** Policies selecting a host-network pod (a node agent) have no effect on it.
3. **Features the engine does not support** in the installed version — a port range (`endPort`) on
   an older engine, or an `ipBlock` meant to match pod addresses, whose behaviour for pod traffic is
   left to the implementation.

**Confirm it.** Run a deliberate negative test: a probe pod in a namespace with a default-deny ingress
policy, and a client that must be blocked:

```bash
kubectl --context euw1-prod-a -n policy-canary run deny-probe --rm -it --restart=Never \
  --image=nicolaka/netshoot -- nc -vz -w 3 canary-target.policy-canary 8080
```

A successful connection proves nothing is enforcing. Then check for the engine itself:

```bash
kubectl --context euw1-prod-a -n kube-system get ds calico-node
kubectl --context euw1-prod-a -n kube-system get ds aws-node -o yaml | grep -i network-policy
```

**Recover.** Install or enable the engine. ⚠️ Do it in a quiet period and expect breakage: policies
that were inert for weeks were never tested, and the moment they are enforced, every mistake in them
becomes an outage (`F-01`, `D-04`). Review them first.

**Prevent.** A **policy canary** in every cluster: a permanent pair of pods, one of which must be
denied, tested every minute, with an alert when the denied connection succeeds. It costs two tiny
pods and catches all three causes.

### F-04 · Policy cannot see the real source behind a proxy or NAT

**What you see.** A policy meant to restrict *which clients* reach a service either blocks everyone or
allows everyone. Copperline's `admin-api` — an internal tool for operations staff — had an ingress
policy with an `ipBlock` allowing only the office network, `198.51.100.0/24`. Every request was
denied, including from the office.

**Mechanism.** Requests reach `admin-api` through the ALB and the ingress gateway (doc 06). Each is a
separate connection, so the packet arriving at `admin-api` comes from a **gateway pod's address**,
never from the office network. The office address exists only in the `X-Forwarded-For` header, which
NetworkPolicy cannot read. The same thing happens wherever a node or NAT gateway translates the
source: the policy sees the translator.

**Confirm it.** Look at what source address actually arrives at the pod — in the general clusters with
the sidecar's view of the peer:

```bash
kubectl --context use1-prod-a -n ops-tools exec deploy/admin-api -c istio-proxy -- \
  ss -tn state established '( sport = :8080 )'
```

Peer addresses in the gateway's pod range, not the office range, confirm it.

**Recover.** Allow the ingress gateway pods in the NetworkPolicy, and move the client-address check to
a layer that can see it.

**Prevent.** Enforce client-address restrictions where the address is still visible: at the ALB (a
security group or AWS WAF rule on the listener), or in the gateway with an Istio AuthorizationPolicy
using `remoteIpBlocks`, which reads the client address that Envoy derived from `X-Forwarded-For` with
the correct trusted-hop count (doc 06, `N-05`). Keep NetworkPolicy for "which pods may connect", and
never use it for "which humans may connect".

### F-05 · NAT gateway port exhaustion to one destination

**What you see.** Calls from `use1-prod-b` to the routing partner start failing with connection
timeouts or "connection reset" at a steady fraction, while the same calls from `use1-prod-a` work.
CloudWatch shows `ErrorPortAllocation` greater than zero on one NAT gateway, and its
`ActiveConnectionCount` flat at a ceiling. The partner's status page says "degraded performance"
— slow, not down.

**Mechanism.** Two independent conditions met.

The first was a partner slowdown. Responses went from 180 ms to about 25 seconds. `eta-svc`'s HTTP
client had a 30-second timeout — the library's default — so it waited, and kept opening new
connections for new calls:

```
Connections in flight per US cluster:   2,400 per second × 25 s      = 60,000
```

The second was a route table. Months earlier, a cost-saving change had pointed all three of
`use1-prod-b`'s private subnets at the NAT gateway in `use1-az1`, to delete two NAT gateways. Nobody
noticed, because at 432 connections nothing is near any limit. Now all 60,000 connections went to
one destination through one Elastic IP:

```
Limit per NAT address per destination:                              55,000
Connections the NAT can hold:                                       55,000
New connections per second it can sustain at 25 s each:  55,000 ÷ 25 s   = 2,200 per second
Arriving:                                                                   2,400 per second
Failing:                                                  2,400 − 2,200   = 200 per second   (8.3%)
```

And failures were not the end of it: `eta-svc` retried failed calls, raising the arrival rate and
the failure rate together. In `use1-prod-a`, with three NAT gateways at 20,000 each, the same
partner slowdown produced slow responses but no failures. The route table also cost money every day:
traffic from two zones crossed a zone boundary to reach `use1-az1`'s NAT gateway, at doc 01's $0.02
per GB.

**Confirm it.** NAT gateway metrics, then the route tables:

```bash
aws cloudwatch get-metric-statistics --namespace AWS/NATGateway --metric-name ErrorPortAllocation \
  --dimensions Name=NatGatewayId,Value="$USE1B_AZ1_NAT" --statistics Sum --period 60 \
  --start-time "$(date -u -v-30M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
aws ec2 describe-route-tables --filters Name=vpc-id,Values="$USE1B_VPC" \
  --query 'RouteTables[].[RouteTableId,Routes[?DestinationCidrBlock==`0.0.0.0/0`].NatGatewayId]'
```

A non-zero `ErrorPortAllocation`, all default routes pointing at one NAT gateway, and a partner
latency increase in `eta-svc`'s client metrics confirm it.

**Recover.** Bound the in-flight connections first, because that works immediately and in every
cluster: lower `eta-svc`'s client timeout to 2 seconds and cap its connection pool — at 2 seconds,
in-flight connections cannot exceed `2,400 × 2 = 4,800`. Serve a cached or approximate ETA when the
partner is slow. Then restore one NAT gateway per zone (or add Elastic IPs to the existing NAT
gateway — AWS allows secondary addresses on a NAT gateway, each adding 55,000 connections per
destination; check the current per-gateway limit).

**Prevent.** Every client of an external service has a timeout derived from that service's normal
latency (a few times its 99th percentile, not the library default), a bounded pool, and a circuit
breaker. Alert on `ErrorPortAllocation > 0` and on `ActiveConnectionCount` per NAT gateway. Check route
tables against the intended design in the infrastructure pipeline, per cluster — the route table was a
difference between `use1-prod-a` and `use1-prod-b` that nobody had recorded (doc 16, `O-01`).

### F-06 · Egress addresses change and a partner allow-list breaks

**What you see.** About a third of `eta-svc`'s calls from `euw1-prod-a` fail with HTTP 403 from the
partner, starting at a precise moment, while calls from the US clusters work. The failing calls all
come from pods in one zone.

**Mechanism.** An infrastructure change in `euw1-prod-a` replaced the NAT gateway in zone c (a
property change that the infrastructure tool could only apply by destroying and recreating the
gateway). The Elastic IP was created and destroyed together with it, so the new gateway came up with a
new address. The partner's allow-list still held the old one. Every connection from zone c's pods now
arrived from an address the partner rejected.

**Confirm it.** Compare the cluster's current egress addresses with the partner's allow-list, and
check what address a pod in the failing zone actually appears from:

```bash
aws ec2 describe-nat-gateways --filter Name=vpc-id,Values="$EUW1_VPC" \
  --query 'NatGateways[].[SubnetId,NatGatewayAddresses[0].PublicIp,CreateTime]'
kubectl --context euw1-prod-a -n eta run egress-check --rm -it --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"topology.kubernetes.io/zone":"eu-west-1c"}}}' \
  --image=nicolaka/netshoot -- curl -s https://checkip.amazonaws.com
```

**Recover.** If the old Elastic IP still exists in the account (released addresses can sometimes be
recovered, but not reliably), reattach it. Otherwise ask the partner to add the new address, and
meanwhile route zone c's internet traffic through another zone's NAT gateway — accepting the
cross-zone cost and the reduced port headroom of `F-05` for the duration.

**Prevent.** Manage Elastic IPs as separate, protected resources that outlive the NAT gateways they
are attached to, so recreating a gateway reattaches the same address. Keep the list of egress
addresses that partners rely on in one place, with an automated check that each one is still attached
to a NAT gateway. For partners with strict allow-lists, route through an egress gateway with its own
small set of addresses.

### F-07 · Policy blocks probes, metrics scraping or webhooks

**What you see.** The broadest version is dramatic: after the platform team applies a default-deny
ingress policy to `istio-system` in `use1-prod-a`, **no new pod can be created** in any namespace with
sidecar injection. Deployments stall; events show
`failed calling webhook "namespace.sidecar-injector.istio.io": ... context deadline exceeded`. The
quieter version: a service's dashboards go blank while it keeps working, because Prometheus can no
longer scrape it.

**Mechanism.** Some traffic to pods comes from places nobody thinks of as callers:

- **Admission webhooks.** When a pod is created, the Kubernetes API server calls istiod's injection
  webhook on port 15017 to add the sidecar. On EKS, the managed API server reaches webhooks through
  network interfaces placed in the cluster's node subnets — so the calls arrive from `10.10.x.x`
  addresses that are neither pods nor nodes. The default-deny policy blocked them. Istio's injection
  webhook fails closed (if it cannot be reached, pod creation is rejected), so a policy in one
  namespace stopped pod creation across the cluster.
- **Metrics scraping** from Prometheus in the `monitoring` namespace, to ports 15020 and 15090.
- **Probes**, by contrast, come from the kubelet on the pod's own node, which NetworkPolicy always
  allows — so probes keep passing while everything else is blocked, and the pod looks healthy.

**Confirm it.** For webhooks, the API server's error names the webhook; check whether a policy selects
the webhook's pods:

```bash
kubectl --context use1-prod-a get events -A --field-selector reason=FailedCreate | head
kubectl --context use1-prod-a -n istio-system get networkpolicy
kubectl --context use1-prod-a get mutatingwebhookconfiguration istio-sidecar-injector \
  -o jsonpath='{.webhooks[0].failurePolicy}{"\n"}'
```

For scraping, Prometheus's targets page shows the target down with a timeout, while the pod is ready.

**Recover.** Allow ingress to istiod on 15017 from the cluster's node subnets (the control plane's
interfaces live there), and to the metrics ports from the `monitoring` namespace. ⚠️ Do not respond
to stalled pod creation by changing the webhook's failure policy to "ignore": pods would then be
created **without sidecars**, and in a mesh with strict mTLS they would be unable to talk to anything.

**Prevent.** The baseline namespace policies (`F-01`) include monitoring and, for namespaces hosting
webhooks, the control plane's address ranges. Any policy change to `istio-system`, `kube-system` or
other platform namespaces goes through a test cluster with a pod-creation smoke test first.

### F-08 · Cross-cluster traffic does not match pod-selector policies

**What you see.** After the PCI team tightened NetworkPolicy in `use1-pci` to "only `checkout-svc`
may reach `payments-api`", every payment authorization from all three general clusters failed. Calls
from inside `use1-pci` still worked. On the callers' side, the sidecars logged `UF` with connect
timeouts to the remote gateway. Separately, a week later, `euw1-prod-a`'s `checkout` namespace got an
egress policy allowing "pods in namespace `payments`", and EU checkouts broke the same way.

**Mechanism.** Both policies described the flow in terms of labels of pods in another cluster.

- **In `use1-pci`:** the policy allowed ingress to `payments-api` from pods labelled
  `app: checkout-svc` in namespace `checkout`. No such pod exists in `use1-pci`. Cross-cluster
  requests arrive from the **east-west gateway pods** in `istio-system`, which the policy did not
  allow, so Cilium dropped them.
- **In `euw1-prod-a`:** the egress policy allowed traffic to pods in the `payments` namespace — of
  `euw1-prod-a`, where `payments-api` does not run. The sidecar's actual connection goes to
  `use1-pci`'s internal NLB address on port 15443, after the VPC CNI has translated the source to the
  node's address. Calico saw a packet to a `10.40.x.x` address that no rule allowed.

**Confirm it.** In `use1-pci`, Hubble shows the drops and their source identity:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -- \
  hubble observe --namespace payments --verdict DROPPED --last 50
```

Drops whose source is the `istio-eastwestgateway` identity confirm the first half. In the general
clusters, find where the sidecar is really connecting:

```bash
kubectl --context euw1-prod-a -n checkout exec deploy/checkout-svc -c istio-proxy -- \
  ss -tn state syn-sent '( dport = :15443 )'
```

Connections stuck in `SYN-SENT` to `10.40.x.x:15443` confirm the second.

**Recover.** In `use1-pci`, allow `payments-api` to receive from the east-west gateway pods, and the
gateway to receive on 15443 from the general clusters' node ranges. In the general clusters, allow
`checkout`'s egress to `use1-pci`'s east-west load balancer by address range and port. Then put the
real restriction where it can be enforced: an AuthorizationPolicy on `payments-api` allowing only the
principal `copperline.internal/ns/checkout/sa/checkout-svc`.

**Prevent.** A written rule for the platform: **cross-cluster flows are allowed at the network layer
by gateway and address range, and restricted at the identity layer by principal.** Keep the
east-west gateway allowances in the platform's baseline policies, so application teams never write
them. Add each cross-cluster flow to the policy test suite with a positive test that runs from every
calling cluster — the failure in `euw1-prod-a` would have been caught by a test that ran from there
and not only from `use1-prod-a`. Doc 11 covers the gateways these rules refer to.

---

## What to take away

1. **NetworkPolicies are allow-lists, and the first one to select a pod turns everything else off.**
   Ship baseline allows (DNS, gateway, Prometheus, istiod) with every namespace, so that a team's
   first policy never flips the default.
2. **Denied traffic times out; it does not refuse.** A call that starts timing out right after a
   policy change is a policy problem until proven otherwise.
3. **One dash changes AND to OR.** Policies need negative tests, because an over-permissive policy
   never produces an error.
4. **Kubernetes accepts policies whether or not anything enforces them.** A canary pair that must be
   denied, tested every minute, is the only reliable proof of enforcement.
5. **Policy is written in labels, but packets carry addresses.** Wherever a gateway or NAT replaces
   the source, label-based policy stops matching. Restrict *which clients* where the client address
   is still visible, and *which services* by mTLS identity.
6. **NAT limits are per destination, and in-flight connections scale with the partner's latency.**
   Copperline's 432 connections became 60,000 when the partner slowed to 25 seconds; a 2-second
   client timeout caps them at 4,800 regardless of the partner.
7. **Egress addresses belong to your partners' configuration too.** Protect them from being
   recreated, and know which partners depend on which ones.
8. **Across clusters, allow by gateway and address at the network layer, and restrict by principal at
   the identity layer.**

Next: [08-service-mesh-mtls-and-l7-traffic.md](08-service-mesh-mtls-and-l7-traffic.md), which opens
up the sidecar that has appeared in every path so far: what it intercepts, how it is configured, and
how to read its errors.
