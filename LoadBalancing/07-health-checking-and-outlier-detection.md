# Health Checking and Outlier Detection

Docs 05 and 06 were about the second of a load balancer's two decisions: which eligible backend
gets this unit of work. This doc is about the first: **which backends are eligible at all.** A load
balancer that picks perfectly among its backends is still useless if one of them is dead and it
keeps sending it a share of the traffic — and it is worse than useless if it decides that every
backend is dead when none of them is.

The tools are **health checks** — probes the load balancer sends on a schedule — and **outlier
detection**, which watches real responses and removes backends that fail them. Both are simple to
switch on. What makes this doc long is that each has a price measured in failed requests, each can
be fooled, and the load balancer acts on what they say with complete confidence. A health check
that asks the wrong question can turn a 40-second database failover into an outage of every
backend at once, and a recovery that readmits backends one at a time can turn that outage into
twenty-five minutes.

> **Detection is a budget. Active checks bound how *long* a dead backend receives traffic; passive
> detection bounds how *many* requests it ruins. And a load balancer amplifies whatever its health
> signal says — so a check must fail only for problems that removing *this one* backend would fix.**

This doc owns the `H-` scenarios, `H-01` to `H-09`, catalogued at the end. The numbers come from
[doc 01](01-the-running-systems-and-their-numbers.md); the AWS-specific behaviour is summarised here
and covered in depth in [doc 14](14-aws-application-load-balancer.md) and
[`../AWSLoadBalancingAutoscaling/05-health-checks-and-what-healthy-means.md`](../AWSLoadBalancingAutoscaling/05-health-checks-and-what-healthy-means.md).

---

## Liveness, readiness, and load-balancer eligibility are three different questions

"Is this backend healthy?" sounds like one question. In a modern deployment at least three
different systems ask it, each means something different by it, and each takes a different action
on the answer. Doc 00 warned that "healthy" must always say whose check decided it; this is why.

| Question | Asked by | Action on "no" | What it should check |
|---|---|---|---|
| **Liveness**: is this process stuck beyond recovery? | the orchestrator (Kubernetes `livenessProbe`) | restart the container | only that the process can run code and answer — nothing external |
| **Readiness**: should this pod receive traffic right now? | the orchestrator (`readinessProbe`), feeding Service endpoints | remove the pod from endpoints; do not restart | warm-up complete, not shutting down, local resources usable |
| **Load-balancer eligibility**: should *this load balancer* send it new work? | each load-balancer node's own probe, plus passive detection | stop sending new work; keep checking | usually the readiness endpoint, plus what real responses reveal |

The actions differ in cost by orders of magnitude, so mixing them up is expensive. ⚠️ The classic
mistake is a **deep liveness probe** — one that queries the database. During a 40-second database
failover every pod's liveness probe fails, Kubernetes restarts every pod, and the service returns
from the failover to a fleet of cold processes that all start, open connection pools and fill
caches at the same moment. A liveness probe should fail only when restarting the process would
help, which is almost never the case for a dependency problem.

On AWS there is a fourth system — EC2 and Auto Scaling health, which replaces instances — and the
AWS collection's doc 05 walks through how all four can disagree about the same target at the same
moment. For the rest of this doc, "health check" means the load balancer's eligibility decision.

---

## Active health checks: probing on a schedule

An **active health check** is a request the load balancer sends to each backend on a timer — a TCP
connection attempt, or more usefully an HTTP `GET /healthz/ready` — and judges by the answer. Four
settings define it, and every product has all four under different names:

- **Interval**: time between probes to one backend from one load-balancer node (HAProxy `inter`,
  Envoy `interval`, ALB `HealthCheckIntervalSeconds`).
- **Timeout**: how long a probe waits before counting as failed.
- **Unhealthy threshold** (HAProxy `fall`): consecutive failures before the backend is removed.
- **Healthy threshold** (HAProxy `rise`): consecutive successes before it is readmitted.

### Detection time, in seconds and in failed requests

How long does a dead backend keep receiving traffic? It depends on *how* it died. If the process
crashed, the probe fails immediately with "connection refused". If the process hung, the probe
waits for the full timeout before failing. And the failure happens at a random point between two
probes, so on average the first failing probe comes half an interval after the failure.

Work it for doc 01's tuned ALB settings — interval 10 s, timeout 5 s, unhealthy threshold 2:

```
Crash (probe refused at once):
  wait for the first probe after the crash:   0 to 10 s, average 5 s
  then one more interval for the 2nd failure:  10 s
  removal:   average 5 + 10 = 15 s,  worst case 10 + 10 = 20 s

Hang (each probe waits the 5 s timeout):
  removal:   average 15 + 5 = 20 s,  worst case 20 + 5 = 25 s
```

Doc 01 uses the round figure of 20 seconds, and the damage follows from it. Each `docs-api` pod
receives 350 requests per second, and every one sent to a dead pod fails (or waits and then fails):

```
Larkspur tuned ALB, 20 s:           350 req/s × 20 s            = 7,000 failed requests
ALB defaults (30 s × 2), 60 s:      350 req/s × 60 s            = 21,000 failed requests
  (a hang adds the 5 s timeout:     350 × 65 s                  = 22,750)
HAProxy, inter 2s fall 3, 6 s:      350 req/s × 6 s             = 2,100 failed requests
HAProxy adding fastinter 500ms:     first failure ≤ 2 s, then 2 more at 0.5 s
                                    worst case 2 + 0.5 + 0.5 = 3 s → 350 × 3 = 1,050
```

`fastinter` is HAProxy's answer to the obvious trade-off: probe slowly while everything is fine
(cheap) and quickly once a probe has failed (fast). Tightening the interval everywhere has two
costs, both covered later in this doc: more probe load on backends (`H-06`), and more false
removals when a backend is briefly slow (`H-05`).

Read the four lines together and notice how slowly the number falls. Going from 60 s to 20 s saves
14,000 requests; going from 6 s to 3 s saves 1,050. Active checks are a budget measured in
*seconds*, and seconds at 350 requests per second are always thousands of requests. Getting below
that needs a different mechanism.

### Admission time, and why admitted is not warm

The healthy threshold sets how long a *new* or *recovered* backend waits before receiving traffic:

```
ALB defaults:        5 successes × 30 s                         = 150 s
Larkspur tuned:      3 successes × 10 s                         = 30 s
HAProxy rise 3, inter 2s:  3 × 2 s                              = 6 s
```

Slow admission costs capacity when you need it most. During a scale-out triggered by a traffic
ramp, every new `docs-api` pod sits idle for 150 seconds under ALB defaults. Fast admission costs
something else: the probe proves the process answers `GET /healthz/ready`, not that its caches are
full or its JIT has warmed. A pod admitted in 6 seconds and given a full round-robin share is doc
05's `B-05`. The probe side of that problem is `H-09`: a readiness endpoint that reports ready
before the backend is warm. The fix is on both sides — readiness that waits for warm-up, and slow
start that ramps the share after admission.

---

## Passive detection: learning from real traffic

**Passive detection** (also **outlier detection**) watches the responses to real requests and
removes a backend that returns too many errors. It needs no probes; the traffic itself is the
probe. Two implementations you will meet:

- **HAProxy**: `observe layer7` on a server makes HAProxy count HTTP responses as health signals;
  after `error-limit` consecutive errors (10 by default), it takes the `on-error` action. With
  `on-error mark-down`, the server is marked down at once and must then pass its active checks
  (`rise`) to return. `observe layer4` does the same for connection failures.
- **Envoy**: `outlier_detection` on a cluster. `consecutive_5xx` (default 5) ejects a host as soon
  as that many consecutive `5xx` responses arrive; `success_rate_*` and `failure_percentage_*`
  compare hosts against each other every `interval`. An ejected host stays out for
  `base_ejection_time` (default 30 s) multiplied by the number of times it has been ejected, capped
  by `max_ejection_time`, then is returned automatically. `max_ejection_percent` (default 10%)
  limits how much of the cluster can be ejected at once.

How fast is it? A dead pod fails every request it receives, so the time to collect *k* consecutive
errors is *k* divided by the pod's request rate:

```
One detector seeing all of a pod's 350 req/s:
  Envoy consecutive_5xx = 5:      5 ÷ 350 /s     ≈ 14 ms      →  5 failed requests
  HAProxy error-limit 10:        10 ÷ 350 /s     ≈ 29 ms      → 10 failed requests
```

About 30 milliseconds and 10 requests, against 7,000: that comparison is the reason passive
detection exists: **active checks bound how long; passive detection bounds how many.**

There is one refinement, and it is the figure doc 01 quotes. Passive detection, like the "least" algorithms in doc 05,
runs separately on every balancer and sees only that balancer's traffic. In each data centre 12
HAProxy nodes balance over 60 `docs-api` pods, so each node sends a given pod a twelfth of its
requests, and each node must collect its own 10 errors:

```
requests per second one HAProxy node sends one pod:   350 ÷ 12     ≈ 29 /s
time for that node to see 10 errors:                  10 ÷ 29 /s   ≈ 343 ms
failed requests before every node has ejected it:     12 × 10      = 120
```

120 instead of 10 — still about 58 times better than the 7,000 of a 20-second active check, but
worth knowing when you compare designs: the more balancers share a backend, the more requests
passive detection spends.

```mermaid
sequenceDiagram
    participant LB as HAProxy node
    participant P as docs-api-017
    Note over P: process hangs at t = 0
    LB->>P: real request 1 — error
    LB->>P: real request 2 — error
    Note over LB,P: ... 10 consecutive errors in about 343 ms
    LB->>LB: observe layer7 — mark down
    Note over LB: passive removal at about 0.34 s
    LB->>P: active probe — fails
    LB->>P: active probe — fails
    Note over LB,P: an active-only design would remove it here, after 2 to 6 s
    LB->>P: active probes keep running while it is down
    P-->>LB: three passes in a row (rise 3)
    Note over LB: readmitted only by the active check
```

The diagram shows why you want both. Passive detection has two blind spots that only active checks
cover:

1. **It cannot see a backend that receives no traffic.** A new backend, or one whose only traffic
   comes at night, has nothing to observe.
2. **It cannot readmit.** Once a backend is out it receives no real requests, so there is nothing to
   learn from. HAProxy waits for active checks to pass; Envoy returns the host after its ejection
   time and ejects it again (for longer) if it is still failing.

So the standard design is **passive for fast removal, active for admission and for idle backends**.

---

## Shallow versus deep checks, and the shared-dependency trap

A **shallow** health check asks "is this process up and able to answer?" — the endpoint returns
`200` if the HTTP server is running. A **deep** check asks "can this backend do real work?" — the
endpoint queries the database, calls a downstream service, perhaps renders a test page. Deep checks
are attractive: they catch a backend whose database connection pool is broken, which a shallow
check would miss.

They have a property that becomes catastrophic at the worst moment. Larkspur's `docs-api` pods all
use the same documents database (`docs-db`, introduced here). A failover of that database takes
about 40 seconds (the figure doc 00 uses). Follow a deep check through it, starting with the
data-centre stack, where HAProxy fails *closed*:

```
t = 0 s     docs-db primary fails, failover begins
            every docs-api pod's /healthz/ready queries docs-db → fails
t ≈ 3–6 s   every HAProxy node marks every docs-api pod down (inter 2s, fall 3)
            HAProxy: no server available → 503 for every docs-api request
t = 40 s    docs-db failover completes
t ≈ 46 s    probes pass 3 times in a row (rise 3) → pods return
outage:     about 40 s of total failure for docs-api
```

Without health checks, those 40 seconds would have been a partial failure: requests that needed
`docs-db` would have failed, but requests served from `docs-api`'s caches or from other stores
would have succeeded. The deep check converted a dependency failure into a total one, because it
made the load balancer believe that every backend had failed *individually*. That is `H-01`, and
the general rule follows from it:

> **A health check should fail only for a problem that removing this one backend would fix.** If
> every backend shares the dependency, removing backends cannot help, so the dependency does not
> belong in the check.

What does belong: things local to the backend — the process is up, warm-up has finished, it is not
shutting down, its own disk or local sockets work. Dependency failures are better surfaced through
real responses (passive detection sees a pod whose *own* connection pool is broken, because only
that pod's requests fail) and through dashboards and alerts, which tell a human about `docs-db`
without telling the load balancer to remove everything.

On AWS the same failover takes a different and worse path, because the ALB fails *open* — the next
two sections derive it.

---

## What happens when every backend looks unhealthy

When the health signal says "every backend is down", a load balancer has two options. **Fail
closed**: believe the signal and return errors for everything. **Fail open**: distrust the signal
and send traffic to all backends anyway, on the theory that every backend failing at once is more
likely a broken check than a broken fleet. Products differ, and the difference decides `H-07`:

- **HAProxy fails closed.** With every server down and no `backup` servers, it answers
  `503 Service Unavailable` with "No server is available to handle this request." You can add
  `backup` servers, which receive traffic only when all regular servers are down.
- **Envoy has a panic threshold.** `healthy_panic_threshold` (default 50%) says: if fewer than this
  percentage of hosts are healthy, ignore health entirely and balance across all hosts. Ejected
  hosts count as unhealthy for this calculation.
- **The AWS ALB fails open** when *no* targets in a target group are healthy, routing to all of them.
  Since 2022 a target-group attribute (`target_group_health.unhealthy_state_routing.minimum_healthy_targets.count`
  or `.percentage`) lets you fail open earlier, below a count or percentage you choose; the default
  count is 1, so classic behaviour is "fail open only at zero". A separate DNS failover threshold
  withdraws a whole zone's ALB addresses. The AWS collection's doc 05 draws both decision trees.

```mermaid
flowchart TD
    S["Every docs-api backend\nfails its health check"] --> H{"Which load balancer?"}
    H -->|"HAProxy"| HC["Fail closed:\n503 for every request\n(unless backup servers)"]
    H -->|"Envoy"| EN{"Healthy below\npanic threshold\n(default 50%)?"}
    EN -->|"yes"| EP["Panic: balance across\nall hosts, ignore health"]
    EN -->|"no"| EH["Route only to\nthe healthy ones"]
    H -->|"AWS ALB"| AL{"Healthy count below\nrouting failover threshold\n(default: count 1)?"}
    AL -->|"yes, so zero healthy"| AO["Fail open:\nroute to all targets"]
    AL -->|"no, one or more healthy"| AH["Route only to the healthy\nfew, however few"]
```

### Where the panic threshold should be, derived

The panic threshold is not a matter of taste; it falls out of the fleet's headroom. A `docs-api`
pod runs at 65% CPU at 350 requests per second. Assume CPU grows linearly with requests (introduced
here):

```
pod capacity at 100% CPU:        350 ÷ 0.65                     ≈ 538 req/s
survivors needed for 42,000:     42,000 ÷ 538                   = 78 pods
as a fraction of 120:            78 ÷ 120                       = 65%
```

Below 65% healthy, the survivors cannot carry the load. That fraction is simply the fleet's
utilisation. With Envoy's default 50%, the fleet passes through 64%, 60%, 55% healthy — each step
pushing the survivors further past 100% — before panic mode engages. The default arrives after the
point of no return.

So set the threshold above 65%? Consider a real failure: on AWS, losing one of three zones leaves
two thirds of the pods, 67% healthy. A threshold of 70% would put the fleet into panic during a
zone loss and send a third of all requests to pods that are actually gone. The threshold has to sit
**between** two fractions:

```
lower bound: the healthy fraction below which survivors saturate   = utilisation = 65%
upper bound: the healthy fraction after the largest real failure    = 2 of 3 zones ≈ 67%
```

For `docs-api` the window is two percentage points wide, which is the threshold telling you
something: at a 65% CPU target the fleet cannot both survive a zone loss and resist a spiral. With
a 55% target the lower bound drops to 55%, and a threshold of 60% fits with room on both sides —
at the cost of more pods:

```
per-pod rate at 55% CPU:          538 × 0.55                    ≈ 296 req/s
pods needed:                      42,000 ÷ 296                  ≈ 142
```

---

## The health-check death spiral

The panic threshold matters because of a feedback loop doc 00 introduced: **decision 1 acting on a
signal produced by decision 2.** The basic loop is this. One pod is overloaded; its health endpoint
answers slowly; the probe times out; the pod is removed; its traffic moves to the others; they
become overloaded; their probes time out; they are removed. The loop runs until nothing is left —
or until a panic threshold or fail-open rule breaks it.

```mermaid
flowchart LR
    A["Some backends slow\n(overload or shared\ndependency)"] --> B["Their health checks\nfail or time out"]
    B --> C["Load balancer\nremoves them"]
    C --> D["Their traffic moves\nto the survivors"]
    D --> E["Survivors exceed\ncapacity"]
    E --> B
    C -.->|"broken only by"| F["Panic threshold or\nfail-open rule\nmax ejection percent\nchecks that ignore load"]
```

Now run the `docs-db` failover through `lk-api-alb`, which fails open only at zero healthy. The
ALB's nodes probe independently and out of phase, so pods do not disappear all at once; they drop
out over roughly one interval. In that window the shrinking set of still-healthy pods receives
everything:

```
when 12 of 120 pods are still marked healthy:
  load on each:          42,000 ÷ 12                            = 3,500 req/s
  against its rating:    3,500 ÷ 350                            = 10×   (6.5× its 538 capacity)
```

Those pods were fine a moment ago; now they are crushed, and their probes time out on overload
rather than on `docs-db`. Eventually all 120 are unhealthy and the ALB fails open — the good part
of its design. The bad part comes at recovery. `docs-db` returns at 40 s, probes start passing, and
pods need 3 consecutive passes, 30 seconds, to be readmitted. Whichever pod reaches 3 passes first
is the only healthy target, so the ALB stops failing open and sends it **everything**:

```
first pod readmitted:   42,000 req/s on one pod                  = 120× its rating
```

It fails its next probes within seconds and is removed; the ALB is back at zero healthy and fails
open; the next pod to collect 3 passes gets everything; and so on. The fleet oscillates between
"fail open" and "one pod carries the world" far longer than the database was down. Case study
`CS-3` in [doc 18](18-case-studies.md) is this sequence, turning a 40-second failover into a
25-minute outage. It is `H-02`.

```mermaid
sequenceDiagram
    participant DB as docs-db
    participant ALB as lk-api-alb nodes
    participant Pods as docs-api, 120 pods
    DB->>DB: failover starts at t = 0
    ALB->>Pods: deep probes fail everywhere
    Note over ALB,Pods: pods drop out over about 10 s — the last healthy few take all 42,000 req/s
    ALB->>Pods: zero healthy at about 20 s — fail open to all
    DB->>DB: failover done at t = 40 s
    Pods-->>ALB: probes pass, but each pod needs 3 in a row
    ALB->>Pods: first pod healthy at about 70 s — it alone gets 42,000 req/s
    Pods-->>ALB: that pod times out and is removed again
    Note over ALB,Pods: fail open, crush the first readmitted pod, repeat
```

Four changes break the loop, and you want all of them:

1. **Checks that do not fail for shared dependencies** — the `H-01` rule removes the trigger.
2. **A fail-open threshold that is a percentage, not "zero".** On the ALB, set the routing failover
   threshold to a percentage (for example 50%), so it keeps failing open until enough targets are
   healthy to carry the load. Envoy's panic threshold does this inherently.
3. **Checks that do not fail under load.** The health endpoint must answer quickly even when the
   pod is busy. Overload should be handled by **load shedding** — the pod refusing excess real
   requests with `503` — rather than by readiness failing, because readiness failure removes the pod
   and gives its load to others who are equally busy.
4. **A cap on ejection** for passive detection, derived next.

### Outlier ejection must be capped

Passive detection can drive the same spiral: if a shared problem makes every pod return `5xx`,
consecutive-error ejection removes them one after another. Envoy's `max_ejection_percent` caps how
much of the cluster can be ejected at once, and the cap must be below the fleet's spare capacity:

```
spare capacity:   1 − 0.65                                     = 35% of the fleet
eject 10% (Envoy default), 12 pods:   42,000 ÷ 108 ≈ 389 req/s → 72% CPU   fine
eject 20%, 24 pods:                   42,000 ÷ 96  ≈ 438 req/s → 81% CPU   tolerable
eject 50%, 60 pods:                   42,000 ÷ 60  = 700 req/s → 130% CPU  overload
```

⚠️ Raising `max_ejection_percent` to 100% "so that every bad host can be removed" is the
configuration behind `H-08`. A ceiling of 10–20% for `docs-api` lets outlier detection remove the
genuinely broken few while a fleet-wide problem stays visible as errors instead of becoming an
overload. (Recent Envoy versions allow at least one ejection even when the percentage rounds to
zero, which matters for small clusters — check your version.)

---

## Gray failure: the check passes, real traffic fails

A **gray failure** is a backend that is broken for real work and healthy according to its checks.
It is the opposite of `H-01` and just as common. Some shapes it takes:

- The health endpoint runs on a lightweight path while the main request handlers are deadlocked or
  their worker pool is exhausted.
- One downstream that only some routes need is broken for this pod — `docs-api-017` cannot reach
  `search-svc`, so `/v1/documents/search` fails while `/healthz/ready` passes.
- The health check targets a different port (an admin port) from the traffic port, and the traffic
  listener is broken.
- The pod answers successfully but ten times slower than its peers — CPU throttling, a noisy
  neighbour, a degraded disk.

Active checks cannot see any of these, by construction. The tools that can all look at real
traffic: passive detection on errors (`consecutive_5xx`, `observe layer7`); comparisons between
hosts (Envoy's success-rate outlier detection, which ejects a host whose success rate is far below
the cluster's); latency-aware balancing such as peak EWMA (doc 05), which steers away from a slow
pod without ejecting it; and on AWS, weighted random with anomaly mitigation, which lowers the
weight of a target with anomalous errors. Gray failure is `H-04`, and doc 05's `B-06` is what
happens when a gray-failing pod also fails *fast* under least outstanding requests.

---

## Flapping: a backend that bounces in and out

A backend **flaps** when it moves between healthy and unhealthy repeatedly. The usual cause is a
probe timeout close to the health endpoint's normal response time under load. Suppose `docs-api`
pods run under a Kubernetes CPU limit, and during bursts the kernel throttles them so that
`/healthz/ready` sometimes takes 1.2 s (introduced here). With a 1 s probe timeout, `fall 3` and
`rise 3` at a 2 s interval, three slow answers in a row remove the pod; six seconds of fast answers
bring it back:

```
each removal:      350 req/s shifted to 59 other pods          ≈ 6 extra req/s each
each readmission:  pod returns to a full share at once (unless slow start), in a burst
a few flaps a minute across a fleet of 60:  a constant churn of removals, cold returns and
                                            redistributed connections
```

The load shift is small; the churn is the problem. Each removal drains in-flight requests and
breaks keep-alive connections, each return lands a full share on the pod, and dashboards fill with
health events that hide the real ones. Flapping is `H-05`. The fixes are all forms of
**hysteresis** — making it harder to change state than to keep it:

- A probe timeout comfortably above the health endpoint's 99.9th percentile under load, not its
  median.
- A healthy threshold higher than the unhealthy threshold, so returning takes longer than leaving.
- Exponential back-off for repeat offenders — Envoy multiplies the ejection time by the number of
  ejections, so a host that keeps failing stays out longer each time.
- Fixing the cause: CPU limits that throttle a latency-sensitive service are a problem in their own
  right.

---

## How much load health checks put on backends

Every load-balancer node probes every backend it can route to, independently. The probe rate a
backend sees is therefore the number of probing nodes divided by the interval — not the interval
alone. Work it for the data-centre stack, at HAProxy's 2-second interval:

```
one site:        12 HAProxy nodes × 60 pods ÷ 2 s            = 360 probes/s
per pod:         12 ÷ 2 s                                    = 6 probes/s
both sites:      24 nodes × 60 pods each ÷ 2 s               = 720 probes/s

if every node probed every pod in both sites (one pool spanning sites):
                 24 nodes × 120 pods ÷ 2 s                   = 1,440 probes/s
per pod:         24 ÷ 2 s                                    = 12 probes/s → 12 ÷ 350 ≈ 3.4% of real load
```

For a shallow check, 3.4% is affordable. For a deep check that runs one query on `docs-db`, the
same arithmetic is 1,440 queries per second on the shared database — from health checks alone, all
asking the same question, all failing together when the answer changes.

On AWS the node count is hidden, but it is not small. The AWS collection observed 12 node addresses
for Riverbend's ALB at peak; if `lk-api-alb` has a similar number (an assumption, since AWS does not
publish node counts):

```
per target at a 10 s interval:   12 ÷ 10 s                   = 1.2 probes/s
120 docs-api targets:            120 × 1.2                   = 144 probes/s
```

The number that grows quickly is the service-mesh case, where every *client* sidecar health-checks
every backend. If each of 120 `docs-api` pods' sidecars actively checked all 40 `search-svc` pods
every 2 seconds:

```
probes:          120 sidecars × 40 pods ÷ 2 s                = 2,400 probes/s
per search-svc pod:   120 ÷ 2 s                              = 60 probes/s
against its 200 req/s of real traffic:   60 ÷ 200            = 30% overhead
```

That is `H-06` for load-balancer nodes and `M-08` in
[doc 12](12-client-side-and-service-mesh-load-balancing.md) for meshes. The fixes: keep checks
shallow and cheap; lengthen intervals and rely on passive detection for speed; in meshes, let a
central component (the control plane, or Kubernetes readiness) do active checking and have clients
use passive detection only.

---

## Designing the health endpoint

Pulling the rules together, a backend should expose two endpoints:

- **`/healthz/live`** for the orchestrator's liveness probe: returns `200` if the process can run a
  handler at all. No dependencies, no locks, nothing that can fail while the process is fine.
- **`/healthz/ready`** for readiness and load-balancer eligibility: returns `503` while warming up,
  while shutting down, or when a resource *local to this pod* has failed; `200` otherwise.

What `/healthz/ready` must **not** do:

- **Query shared dependencies** — `docs-db`, `search-svc`, `preview-cache`. Every pod shares them,
  so a failure removes every pod at once (`H-01`). Report their status in the response body for
  humans, never in the status code.
- **Fail because the pod is busy.** That converts overload into removal, and removal into more
  overload (`H-02`). Shed excess real requests instead.
- **Do expensive work.** It runs `N nodes ÷ interval` times per second (`H-06`).
- **Take long.** Answer in milliseconds, with a hard internal timeout below the probe timeout.

The endpoint is also the hook for clean shutdowns. On `SIGTERM`, the pod should fail readiness
first, keep serving while every load balancer notices (the slowest balancer's unhealthy threshold
× interval, plus margin), and only then stop accepting connections and drain. Doc 08 derives the
timing as `C-05`; the sketch below includes the hook.

A minimal Go implementation:

```go
package health

import (
	"context"
	"encoding/json"
	"net/http"
	"sync/atomic"
	"time"
)

// State is shared by the handlers, the warm-up routine and the shutdown hook.
type State struct {
	warm     atomic.Bool // set once caches are primed and connection pools are open
	draining atomic.Bool // set on SIGTERM, before the server stops accepting
	// LocalCheck tests resources only this pod owns (scratch disk, a local socket).
	// It must never touch shared dependencies such as docs-db.
	LocalCheck func(ctx context.Context) error
	lastDB     atomic.Value // string; informational only, never affects the status code
}

func (s *State) MarkWarm() { s.warm.Store(true) }

// Live answers "should the orchestrator restart this process?" If this runs, the answer is no.
func (s *State) Live(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusOK)
}

// Ready answers "should load balancers send this pod new requests?"
func (s *State) Ready(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 200*time.Millisecond)
	defer cancel()

	status, reason := http.StatusOK, "ok"
	switch {
	case s.draining.Load():
		status, reason = http.StatusServiceUnavailable, "draining"
	case !s.warm.Load():
		status, reason = http.StatusServiceUnavailable, "warming"
	case s.LocalCheck != nil && s.LocalCheck(ctx) != nil:
		status, reason = http.StatusServiceUnavailable, "local resource failed"
	}
	db, _ := s.lastDB.Load().(string)
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"status": reason, "docs_db": db})
}

// WatchDB records docs-db reachability for dashboards. It deliberately does not
// affect readiness: every pod shares docs-db, so failing on it removes every pod (H-01).
func (s *State) WatchDB(ctx context.Context, ping func(context.Context) error) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			pctx, cancel := context.WithTimeout(ctx, time.Second)
			if err := ping(pctx); err != nil {
				s.lastDB.Store("unreachable: " + err.Error())
			} else {
				s.lastDB.Store("ok")
			}
			cancel()
		}
	}
}

// Shutdown fails readiness first, keeps serving until every load balancer has
// noticed, then stops accepting and drains in-flight requests (doc 08, C-05).
func (s *State) Shutdown(srv *http.Server, notice, drain time.Duration) error {
	s.draining.Store(true)
	time.Sleep(notice) // at least fall × interval of the slowest balancer, plus margin
	ctx, cancel := context.WithTimeout(context.Background(), drain)
	defer cancel()
	return srv.Shutdown(ctx)
}
```

Wire it with `mux.HandleFunc("/healthz/live", st.Live)` and
`mux.HandleFunc("/healthz/ready", st.Ready)`, call `st.MarkWarm()` when warm-up finishes, and call
`st.Shutdown(srv, 10*time.Second, 30*time.Second)` from the `SIGTERM` handler (10 s covers HAProxy's
`fall 3` × 2 s plus margin; doc 08 sizes the drain).

One tension remains, and it is worth stating honestly. Serving `/healthz/ready` from the same HTTP
server as real traffic means a dead listener fails the check — good — but a busy server may answer
it slowly, which risks `H-05` and `H-02`. Serving it from a separate lightweight path keeps it fast
under load but hides a deadlocked request path — `H-04`. The usual resolution is the first option
with a generous probe timeout, and passive detection to catch what the probe cannot.

---

## Configuration

**HAProxy** (3.x) — active checks against the readiness endpoint, `fastinter` for quick
confirmation, passive detection on real responses, slow start on return:

```haproxy
backend docs_api
    balance roundrobin
    option httpchk
    http-check send meth GET uri /healthz/ready ver HTTP/1.1 hdr Host docs-api.internal
    http-check expect status 200
    timeout check 1s
    # probe every 2 s; every 0.5 s once a probe fails; every 5 s while down
    # 3 failures to remove, 3 passes to return, 60 s weight ramp on return
    # 10 consecutive bad real responses mark the server down immediately
    default-server check inter 2s fastinter 500ms downinter 5s fall 3 rise 3 slowstart 60s observe layer7 error-limit 10 on-error mark-down
    server docs-api-001 10.20.1.11:8080
    server docs-api-002 10.20.1.12:8080
    # HAProxy fails closed: with every server down it returns 503. A backup server
    # (receives traffic only when all others are down) is the only built-in alternative.
```

**Envoy** — active checks with jitter, consecutive-error ejection capped at 20%, and a panic
threshold derived from headroom (60% assumes the 55% CPU target derived above; at 65% CPU no value
is safe):

```yaml
- name: docs_api
  lb_policy: ROUND_ROBIN
  common_lb_config:
    healthy_panic_threshold: { value: 60.0 }   # default 50; derive yours from utilisation
  health_checks:
  - timeout: 1s
    interval: 2s
    interval_jitter: 500ms                    # spread probes so nodes do not synchronise
    unhealthy_threshold: 3
    healthy_threshold: 3
    http_health_check:
      path: /healthz/ready
  outlier_detection:
    consecutive_5xx: 5                        # eject after 5 consecutive 5xx (default 5)
    consecutive_gateway_failure: 3            # 502/503/504 and connection failures
    enforcing_consecutive_gateway_failure: 100  # off (0) by default; turn it on explicitly
    interval: 5s                              # sweep for success-rate checks and returns
    base_ejection_time: 30s                   # × number of ejections, capped below
    max_ejection_time: 300s
    max_ejection_percent: 20                  # default 10; never above spare capacity (H-08)
```

**AWS ALB and NLB** — health-check settings, the routing and DNS failover thresholds, and the
reason codes are in [doc 14](14-aws-application-load-balancer.md) and
[doc 15](15-aws-network-load-balancer.md), with the full treatment in
[`../AWSLoadBalancingAutoscaling/05-health-checks-and-what-healthy-means.md`](../AWSLoadBalancingAutoscaling/05-health-checks-and-what-healthy-means.md).
The two settings this doc's arithmetic argues for:

```bash
aws elbv2 modify-target-group --target-group-arn "$DOCS_TG_ARN" \
  --health-check-path /healthz/ready --health-check-interval-seconds 10 \
  --health-check-timeout-seconds 5 --unhealthy-threshold-count 2 --healthy-threshold-count 3
aws elbv2 modify-target-group-attributes --target-group-arn "$DOCS_TG_ARN" --attributes \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50
```

---

## The health-checking failure catalogue

| Class | Scenarios |
|---|---|
| **The check asks the wrong question** | `H-01`, `H-04`, `H-09` |
| **The check is right but the reaction is wrong** | `H-02`, `H-07`, `H-08` |
| **The check's own costs** | `H-03`, `H-05`, `H-06` |

### H-01 · Deep check on a shared dependency fails every backend together

**What you see.** A dependency blip — a `docs-db` failover — followed within seconds by every
backend of a service marked unhealthy at once, all with the same reason. On HAProxy, `503` "No
server is available" for every request; on the ALB, `UnHealthyHostCount` equal to the target count.

**Mechanism.** Every pod's readiness endpoint queries the shared database, so a 40-second failover
fails every probe. The load balancer removes every backend, converting a partial failure (only
requests needing `docs-db` should fail) into a total one.

**Confirm it.** All backends going unhealthy within one or two intervals of each other, with the
same failure reason (`Target.ResponseCodeMismatch` on the ALB; `L7STS` in HAProxy's check status),
coinciding with a dependency event. Read the health endpoint's code for calls to shared systems.

**Recover.** ⚠️ Do not restart pods; they are fine. If the dependency is back, wait for the healthy
threshold. If it is not, switch the health check to a shallow path
(`aws elbv2 modify-target-group --health-check-path /healthz/live`, or the HAProxy `uri`) so the
fleet serves what it can.

**Prevent.** Readiness checks that test only local state; dependency status reported in the body
and on dashboards. Cost: a pod whose *own* dependency connection is broken passes the check — cover
that with passive detection.

### H-02 · Health-check death spiral

**What you see.** Backends removed one after another under load; the survivors' latency climbs;
then everything is unhealthy. On recovery, backends return one at a time and each is immediately
crushed and removed again. An outage that lasts many times longer than its trigger.

**Mechanism.** Removal moves load to survivors, which then fail their checks. With ALB defaults the
last healthy dozen pods carry 3,500 requests per second each (10× their rating), and the first pod
readmitted carries all 42,000 (120×), because fail-open ends the moment one target is healthy.

**Confirm it.** Healthy-host count oscillating rather than recovering monotonically; per-target
request count spiking on whichever target just became healthy; health-check failures with
`Target.Timeout` rather than a status mismatch.

**Recover.** ⚠️ Adding a few backends at a time does not help — each is crushed in turn. Force the
whole fleet back at once: on the ALB set the routing failover threshold to a high percentage (fail
open until most are healthy), on HAProxy temporarily disable checks on the pool
(`disable health docs_api/docs-api-001` for each server on the runtime API) and re-enable once
load has spread. Shed load at the edge while it settles.

**Prevent.** Shallow, load-insensitive checks; load shedding instead of readiness failure under
overload; fail-open thresholds expressed as percentages; capped ejection. Cost: during a genuine
multi-backend failure, some traffic reaches broken backends.

### H-03 · Detection too slow

**What you see.** A backend crash or hang followed by a burst of errors for a fixed number of
seconds, ending abruptly when the health check removes it. Error counts in the thousands for a
single backend failure.

**Mechanism.** Active checks alone bound detection to (threshold × interval) plus a timeout: 7,000
failed requests at Larkspur's tuned 20 s, 21,000 at ALB defaults' 60 s, against 5–10 (one detector)
or about 120 (12 detectors) with passive detection.

**Confirm it.** Errors for one backend from the failure time until the load balancer marks it down;
the gap equals threshold × interval. The ALB `describe-target-health` reason history and HAProxy's
log line for the server going `DOWN` give the removal time.

**Recover.** Nothing to do for the incident that has happened; it ends by itself.

**Prevent.** Passive detection for fast removal (HAProxy `observe layer7`, Envoy
`outlier_detection`; on the ALB, weighted random with anomaly mitigation); `fastinter` for quicker
confirmation; retries of idempotent requests to another backend (doc 08 bounds them). Cost: passive
detection must be capped (`H-08`).

### H-04 · Gray failure: the check passes, real traffic fails

**What you see.** One backend with a high error rate or high latency on real requests, while its
health check passes and the load balancer keeps sending it a full share.

**Mechanism.** The check exercises a path that still works — a lightweight handler, a different
port, a route that does not need the broken downstream — while real requests fail or crawl.

**Confirm it.** Per-backend error rate and latency from the load balancer's access logs, compared
with that backend's health status. A backend with the worst error rate and a passing check is the
signature.

**Recover.** Remove it by hand (HAProxy `set server docs_api/docs-api-017 state maint`; deregister
on the ALB; delete the pod).

**Prevent.** Passive and comparative outlier detection on real traffic; latency-aware balancing for
slow-but-successful backends; health checks served by the same server and port as real traffic.

### H-05 · Flapping

**What you see.** The same backends repeatedly going unhealthy and healthy within minutes; a stream
of health events; brief error and latency blips at each transition.

**Mechanism.** A probe timeout close to the health endpoint's response time under load — 1.2 s
answers against a 1 s timeout during CPU throttling — so a burst removes the pod and calm returns
it. Each transition drains connections and lands a full share on return.

**Confirm it.** Count state transitions per backend per hour; correlate with health-endpoint latency
and CPU throttling (`container_cpu_cfs_throttled_periods_total` in Kubernetes).

**Recover.** Raise the probe timeout and healthy threshold on the pool now.

**Prevent.** Timeouts above the endpoint's p99.9 under load; healthy threshold above unhealthy
threshold; ejection back-off; remove the throttling. Cost: slightly slower detection of a real hang.

### H-06 · Health checks from many load-balancer nodes overload backends

**What you see.** Backends spending measurable CPU, connections or database queries on health
checks; a shared database's query rate with a constant floor that does not follow traffic.

**Mechanism.** Probe rate is nodes ÷ interval per backend: 1,440 probes per second across `docs-api`
if all 24 HAProxy nodes probe all 120 pods every 2 s, and 2,400 per second (30% overhead) if 120
mesh sidecars probe 40 `search-svc` pods. A deep check multiplies each probe into database work.

**Confirm it.** Count requests to the health path per backend per second in backend access logs, and
divide by the interval to infer how many probers there are.

**Recover.** Lengthen the interval on the noisiest prober; make the check shallower.

**Prevent.** Shallow checks; fewer active probers (central checking, passive at the edges); jitter
so probes do not synchronise.

### H-07 · Fail-closed returns 503 to everyone

**What you see.** Every request to a service answered with `503` by the load balancer itself
("No server is available to handle this request" from HAProxy), while backends, if you reach them
directly, are serving.

**Mechanism.** Every backend is marked down — usually by `H-01` — and the load balancer believes it.
HAProxy has no panic mode; without `backup` servers it fails closed.

**Confirm it.** The `503`s carry the load balancer's own error page and appear in its logs with no
backend server named (HAProxy logs `<NOSRV>`); backend logs show no traffic.

**Recover.** Switch the check to a shallow path, or disable checks on the pool via the runtime API
until the cause is fixed.

**Prevent.** Fix the check (`H-01`); where available, use a panic threshold (Envoy) or percentage
fail-open (ALB). Cost: fail-open sends traffic to genuinely broken backends during a genuine
fleet-wide failure — usually still better than a guaranteed total outage.

### H-08 · Outlier detection ejects too many

**What you see.** After a shared problem makes many backends return errors, a large fraction of the
pool is ejected at once, and the survivors collapse under the redirected load.

**Mechanism.** Consecutive-error ejection cannot tell "this host is broken" from "everyone is
broken". With `max_ejection_percent` at 50%, `docs-api`'s survivors would receive 700 requests per
second each — 130% of capacity.

**Confirm it.** Envoy's `outlier_detection.ejections_active` gauge for the cluster against the host
count; ejections clustered in time across many hosts.

**Recover.** Lower `max_ejection_percent` (a config push) so ejected hosts return; if the shared
cause persists, they will error, but they will also absorb load.

**Prevent.** `max_ejection_percent` below spare capacity — 10–20% for `docs-api`; success-rate
detection that compares hosts with each other, which does not fire when all degrade together.

### H-09 · New backend admitted before it is warm

**What you see.** Latency and error spikes on newly started backends in their first minute, during
every deploy and scale-out; sometimes new backends fail checks and flap.

**Mechanism.** Readiness reported "ready" when the process started listening, before caches,
connection pools and JIT were warm, so the load balancer admitted it (6 s with HAProxy `rise 3`) and
gave it a full share. Doc 05's `B-05` derives the overload: 81 requests per second queued on a cold
`docs-api` pod.

**Confirm it.** Per-backend latency aligned on start time; the readiness endpoint's code path —
does anything set "warm"?

**Recover.** Slow the rollout; lower new backends' weight.

**Prevent.** Readiness that reports ready only after warm-up (`MarkWarm()` in the sketch above,
after priming caches and opening pools); a Kubernetes `startupProbe` for slow starters; slow start
on the load balancer. Cost: new capacity takes longer to arrive.

---

## What to take away

1. Liveness, readiness and load-balancer eligibility are three questions with three different
   actions. A liveness probe that checks a dependency restarts every pod during that dependency's
   outage.
2. Active-check detection time is threshold × interval plus a timeout, and at 350 requests per second
   it costs thousands of requests: 7,000 at Larkspur's tuned 20 s, 21,000 at ALB defaults.
3. Passive detection removes a dead backend after a handful of failed requests — about 30 ms at
   350 requests per second for one detector — but each balancer detects separately (120 failed
   requests across 12 HAProxy nodes), and it can neither see idle backends nor readmit. Use passive
   for removal and active for admission.
4. A health check should fail only for a problem that removing this one backend would fix. A deep
   check on a shared database fails every backend at once.
5. When everything looks unhealthy, HAProxy fails closed, Envoy panics below a threshold, and the ALB
   fails open at zero. The right panic threshold lies between the fleet's utilisation and the
   healthy fraction after its largest planned failure; if that window is empty, the fleet lacks
   headroom.
6. The death spiral is removal feeding overload feeding removal. With fail-open only at zero, the
   last healthy pods and then the first readmitted pod receive the whole load — 120 times a pod's
   rating for `docs-api` — so express fail-open thresholds as percentages.
7. Cap outlier ejection below spare capacity: 10–20% for `docs-api`, never 100%.
8. Gray failures pass every active check. Only signals from real traffic — errors, success-rate
   comparisons, latency — find them.
9. Health-check load is nodes ÷ interval per backend; it is small for shallow checks and becomes real
   for deep checks and for meshes where every client probes every backend.
10. The readiness endpoint is also the shutdown hook: fail it first, keep serving until every
    balancer has noticed, then drain.

Next: [08-connections-timeouts-keepalive-and-draining.md](08-connections-timeouts-keepalive-and-draining.md),
which covers what happens to connections when a backend leaves — and why most load-balancer
incidents are connection-lifetime problems in disguise.
