# Case Studies — Eight Incidents, Walked from the First Symptom to the Change That Prevents the Next One

The earlier docs describe failures one scenario at a time: one mechanism, one way to confirm it, one
fix. Real incidents rarely stay inside one scenario. They arrive as a symptom on a dashboard, and
behind the symptom there is usually a chain — a trigger in one class, a second mechanism that made
it last or spread, and often a well-meant recovery action that made it worse.

This doc walks eight such chains. Six happened at Larkspur — four in its data centres, two during and
after its move to AWS. One (`CS-7`) is borrowed from Gateline in
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md) because no Larkspur
incident shows its lesson as clearly, and its numbers are cited from there rather than re-derived.
Each case is told in the order an on-call engineer lives it:

1. **Context** — the numbers that matter, drawn from [doc 01](01-the-running-systems-and-their-numbers.md)
   and the docs that own each scenario, so you can check the arithmetic.
2. **Timeline** — what happened against the clock, as a diagram for most cases.
3. **Mechanism** — why it happened, derived in steps.
4. **Detection, and what misled** — how the cause was found, and the wrong turns on the way.
5. **Recovery** — what was done during the incident, including what did not work.
6. **Prevention and its cost** — what changed afterwards, link by link.
7. **Scenario IDs** — the catalogue entries the case exercises, linked to their owning docs.
8. **The lesson, stated literally** — one or two sentences, with no slogan in them.

The central observation, which the cases keep confirming:

> **The trigger and the duration of an incident usually belong to different scenarios. Fixing only
> the trigger leaves the mechanism that made it last in place, ready for the next trigger — so every
> review must name both.**

---

## The eight cases at a glance

| Case | Where | What people saw | Trigger | What made it last or spread | Scenario IDs |
|---|---|---|---|---|---|
| [CS-1](#cs-1--the-cache-node-that-took-down-rendering) | Both data centres, `preview-cache` | Thumbnails and exports failing for 48 minutes | A 13th cache node with modulo hashing | `render-svc` cannot refill a cache 9.7× faster than it can render; round robin wasted what capacity there was | `K-01` `K-02` `B-01` |
| [CS-2](#cs-2--the-502s-nobody-could-reproduce-during-the-migration) | AWS, `lk-api-alb` | A trickle of `502`s for three weeks | Backend keep-alive 5 s under a 60 s ALB idle timeout | Looking in the backend's logs, and load tests that run hot | `C-01` `A-01` `O-07` |
| [CS-3](#cs-3--the-database-failover-that-became-a-25-minute-outage) | AWS, `lk-api-alb` → `docs-api` | Error rate swinging between 20% and 90% for 25 minutes | A 40-second database failover | A deep health check, fail-open ending at the first healthy target, a restart | `H-01` `H-02` `A-04` `O-08` |
| [CS-4](#cs-4--the-sync-fleet-that-never-balanced) | AWS pilot, `lk-sync-nlb` | Heartbeat latency, then a reconnect storm | Zone skew pushing `use1-az1` past the ceiling | Connections that never rebalance; a restart to "fix" it | `N-01` `C-02` `N-02` `C-03` |
| [CS-5](#cs-5--port-exhaustion-on-monday-morning) | Both data centres, `search-svc` | 6% of searches failing every Monday morning | Search at 1.5× its weekday peak | One connection per request to one VIP | `W-01` `C-08` |
| [CS-6](#cs-6--the-l4-node-reboot-that-reset-31000-connections) | `dc-west`, L4 tier | 31,000 connections reset at once | A kernel-patch reboot at peak | No shared or consistent L4 state; a return that would rehash again | `F-03` `R-03` `R-07` |
| [CS-7](#cs-7--gatelines-onsale-and-a-load-balancer-that-could-not-scale-fast-enough) | Gateline (borrowed) | 70% of connections failing for six minutes | 5,000 → 500,000 req/s in 10 s | Every layer reactive, including the ALB | `E-02` |
| [CS-8](#cs-8--the-dns-failover-that-did-not) | `dc-east` → `dc-west` | Errors after "failover complete", then the survivor failing | `dc-east` loses its uplinks | Clients ignoring the TTL; a survivor sized for 60% | `G-01` `G-02` `G-07` `O-05` |

```mermaid
flowchart LR
    subgraph TRIG["Where the trigger was"]
        T1["A change we made\nCS-1, CS-6"]
        T2["A connection setting\nCS-2, CS-5"]
        T3["A dependency\nCS-3"]
        T4["Client placement\nCS-4"]
        T5["A traffic step\nCS-7"]
        T6["A site failure\nCS-8"]
    end
    subgraph DUR["What made it last or spread"]
        D1["Capacity behind the LB\ncannot absorb the shift\nCS-1, CS-8"]
        D2["The signal people read\ncannot see it\nCS-2, CS-5"]
        D3["Eligibility acted on\nthe wrong signal\nCS-3"]
        D4["Connections do not move,\nrecovery adds a storm\nCS-4, CS-6"]
        D5["Nothing pre-provisioned\nCS-7"]
    end
    T1 --> D1
    T1 --> D4
    T2 --> D2
    T3 --> D3
    T4 --> D4
    T5 --> D5
    T6 --> D1
```

Read across the diagram: the left column is mostly changes and events, the right column mostly
properties of the design — capacity, signals, connection lifetime. That is why a review that stops
at "the trigger was the cache change" produces an action item ("do not add cache nodes at peak") that
prevents one repetition and leaves the design that turned a cache change into a 48-minute outage
untouched.

## The cases

### CS-1 · The cache node that took down rendering

**Where:** both data centres, `preview-svc` → `preview-cache` → `render-svc`.
**When:** a Tuesday, 14:52 UTC — eight minutes before the daily peak.
**Scenario IDs:** `K-01`, `K-02`, `B-01` in [doc 06](06-consistent-hashing-affinity-and-stateful-backends.md)
and [doc 05](05-balancing-algorithms.md).

#### Context

In the data centres each site runs its own copy of the preview path. Doc 11 introduces the per-site
render fleet — 27 `render-svc` instances, half of the 54 doc 01 sizes for AWS, with a maximum of
576 ÷ 2 = 288 renders per second — and each site has its own 12-node `preview-cache`. At the peak,
per site and in total:

```
                                   per site                    both sites
Preview lookups                    6,000 ÷ 2 = 3,000 /s        6,000 /s
Misses → render-svc at 94% hits    3,000 × 0.06 = 180 /s       360 /s
render-svc capacity                288 /s                      576 /s     (62% busy at peak)
```

`preview-cache` memory had reached 85% in both sites, and one capacity ticket added a 13th node to
each site's cache in the same change, with the client configuration pushed to every `preview-svc`
pod in both sites at once. The client
library inside `preview-svc` chose a node with `hash(key) mod N` — the library's default, which
nobody had looked at since the cache had never changed size. `render-svc` sat behind HAProxy with
`balance roundrobin` and no per-server connection limit, so each instance kept its own local queue.

Assume, for the refill arithmetic below, that the hot set of thumbnails which delivers the 94% hit
ratio is about **1.2 million keys per site** (introduced here).

#### Timeline

```mermaid
gantt
    title CS-1 — both sites, Tuesday, times in UTC
    dateFormat HH:mm
    axisFormat %H:%M
    section Trigger
    Node 13 added, N becomes 13             :milestone, m1, 14:52, 0m
    Hit ratio falls from 94% to about 7%     :t1, 14:52, 26m
    section render-svc
    Queues grow, renders pass 10 s timeout   :crit, r1, 14:53, 25m
    Exports from docs-api fail too           :crit, r2, 14:56, 22m
    Restart of 9 render-svc instances        :milestone, m2, 15:09, 0m
    section Response
    Investigating render-svc as the cause    :i1, 14:58, 18m
    Cache change rolled back, N back to 12   :milestone, m3, 15:18, 0m
    Hit ratio recovering to 94%              :r3, 15:18, 22m
    Previews normal                          :milestone, m4, 15:40, 0m
```

#### Mechanism

**Step 1 — modulo hashing moved almost every key (`K-01`).** With `hash mod 12`, a key stays on its
node after the change only if `hash mod 13` happens to give the same answer, which is true for about
one key in thirteen. Doc 06 derives this for the whole system, and since the change reached both
sites at once, the whole-system numbers are the incident's numbers:

```
Keys that stay on the same node     ≈ 1/13                   = 7.7%
Keys that move                                                 92.3%
Effective hit ratio right after     0.94 × 0.077             ≈ 7.2%
Misses → render-svc, both sites     6,000 × (1 − 0.072)      ≈ 5,570 /s
Against capacity, both sites        5,570 ÷ 576              ≈ 9.7×
Per site                            ≈ 2,784 /s against 288   ≈ 9.7×
```

**Step 2 — the cache could not refill quickly, because refilling *is* rendering.** A moved key comes
back into the cache only when `render-svc` renders it. At most 288 renders per second complete:

```
Keys to re-render                   1.2 million × 0.923      ≈ 1.11 million
At the full render rate             1.11 million ÷ 288 /s    ≈ 3,850 s   ≈ 64 minutes
```

And 64 minutes is the optimistic bound, because of step 3.

**Step 3 — round robin wasted part of the capacity that existed.** `render-svc`'s work is heavy-tailed
(median 0.8 s, mean 1.5 s, p99 6.5 s). Round robin gave every instance the same *number* of renders,
so instances that drew a run of 400-page scanned contracts built long local queues while others
drained theirs (`B-01`). `preview-svc` gave up after 10 seconds (its timeout, introduced here), but
`render-svc` had no way to know, and kept rendering thumbnails nobody was waiting for. Every
abandoned render consumed slots that could have refilled the cache.

**Step 4 — the spread.** `docs-api`'s exports use the same `render-svc` pool. Exports began failing at
14:56, so the incident looked like "rendering is broken", not "the cache is broken".

#### Detection, and what misled

The first alert was `render-svc` latency, and the first twenty minutes went to `render-svc`: its CPU
was at 100%, its queues were long, and it was the service returning errors. It looked like the
cause. Two things misled:

- **The cache's own dashboard looked healthy.** Every node was up, memory was fine, and the request
  rate was normal. The cache was answering every lookup correctly — with "not found". The hit-ratio
  panel existed but was not on the on-call dashboard.
- **The capacity change was filed as low risk.** "Add a node to a cache" sounded like adding
  capacity, which is usually safe.

An engineer finally lined up the `render-svc` request rate (from 180 to 2,700 per second at 14:52)
with the change log, and the hit-ratio graph made the rest obvious.

#### Recovery

1. ⚠️ **What did not work:** at 15:09 nine `render-svc` instances were restarted because their
   queues were longest. That threw away about 9 × 16 = 144 renders in progress, some of them minutes
   in, and the restarted instances came back to the same queue.
2. **What did:** at 15:18 the cache client configuration was rolled back to 12 nodes. This worked
   better than anyone expected, and the reason is worth knowing: the 12 original nodes still held most
   of their original keys. During the 26 minutes at 13 nodes, new entries had been written to their
   new positions, and some old entries had been evicted to make room (memory was at 85%), but most of
   the hot set was still where `mod 12` expected it. The hit ratio returned to about 80% within a
   minute and to 94% over the following 20 minutes as the evicted keys were re-rendered.

#### Prevention and its cost

- **Consistent hashing in the cache client** (a ring with virtual nodes, doc 06). Adding a 13th node
  now moves about 7.7% of keys instead of 92.3%. Cost: a library change and a one-time full remap at
  the switch-over, done at the 04:00 trough.
- **Membership changes at the trough, and only at the trough.** Five weeks later a second node was
  added — this time with consistent hashing, but at 15:00 by someone who had not read the review.
  The consistent-hashing arithmetic for one site:

  ```
  Hit ratio after                0.94 × (1 − 0.077)        ≈ 86.8%
  Misses → render-svc            3,000 × 0.132             ≈ 396 /s
  Against capacity               396 ÷ 288                 ≈ 1.4×   (K-02)
  Both sites                     792 /s against 576        ≈ 1.4×   (doc 01)
  Keys to re-render              1.2 million × 0.077       ≈ 92,000
  Time at 288 /s                 92,000 ÷ 288              ≈ 320 s  ≈ 5.3 minutes
  ```

  Five minutes of slow thumbnails instead of 48 of failures — better, and still an incident. At the
  trough the same change is harmless: lookups fall to `3,000 ÷ 8 = 375` per second, misses after the
  change to `375 × 0.132 ≈ 50` per second, far below 288. The rule is now enforced by the change
  pipeline. Cost: capacity changes wait up to a day.
- **Least outstanding requests for `render-svc`.** Doc 05 derives why it fixes the heavy-tail
  problem; on AWS this is `lk-render-int-alb`'s algorithm (doc 14's `A-05`). Cost: none worth
  mentioning on a single balancer; doc 05's `B-03` explains the caveat with many balancers.
- **Cancellation and a fallback.** `preview-svc` now sends a cancel when it gives up, and serves a
  placeholder image for a page whose render takes longer than 3 seconds, so a cache flush degrades
  thumbnails instead of failing them. Cost: users occasionally see a placeholder.
- **The hit ratio on the on-call dashboard, with an alert on a drop.** Cost: one panel.

**The lesson, stated literally:** a cache that sits in front of a slower service is part of that
service's capacity, so any change that moves keys removes capacity from the slower service in
proportion to the keys moved — and consistent hashing reduces that proportion from 92.3% to 7.7%
without making it zero.

---

### CS-2 · The 502s nobody could reproduce during the migration

**Where:** AWS, `lk-api-alb` → `docs-api` pods.
**When:** three weeks in May–June 2026, during the weighted-DNS phase of the migration.
**Scenario IDs:** `C-01` in [doc 08](08-connections-timeouts-keepalive-and-draining.md), `A-01` in
[doc 14](14-aws-application-load-balancer.md), `O-07` in [doc 16](16-failure-modes-and-the-operations-playbook.md).

#### Context

Larkspur moved API traffic to `lk-api-alb` with weighted DNS records in steps (doc 13). For the three
weeks of this case, **25%** of API traffic went to AWS. `docs-api` is a Node.js service; Node's HTTP
server closes idle keep-alive connections after **5 seconds** by default. `lk-api-alb`'s idle timeout
was the default **60 seconds**.

In the data centres this mismatch had existed for years without consequence: HAProxy used
`option httpclose` to `docs-api` — one connection per request — so no connection was ever reused and
there was nothing to race (doc 08). The ALB pools connections to targets. The first load balancer
ever to reuse a connection to `docs-api` was `lk-api-alb`.

#### Timeline of one failure

The incident has no interesting clock — it was a steady trickle for three weeks — so the diagram
shows one occurrence of the race instead:

```mermaid
sequenceDiagram
    participant C as Browser
    participant A as lk-api-alb node
    participant D as docs-api pod
    Note over A,D: pooled connection X, idle since its last request
    D->>D: X idle for 5.000 s — Node closes it
    D->>A: FIN on connection X
    C->>A: GET /v1/documents/8812
    A->>D: request written to X before the FIN is processed
    D->>A: RST — socket already closed
    A->>C: 502 Bad Gateway, target_status_code is a dash
    Note over D: nothing logged — from the pod's view no request arrived
```

#### Mechanism

Doc 08 derives the rate. A request is unlucky when it is written to a pooled connection in the
millisecond-wide window after the backend closed it, and the worst case is a connection used about
once per keep-alive period:

```
Worst-case 502 probability per request   ≈ w ÷ (e × T) = 0.001 ÷ (2.718 × 5) ≈ 7.4 × 10⁻⁵
```

Apply it to the AWS share of `docs-api` traffic at the 04:00 trough:

```
API traffic at trough                    7,500 req/s
AWS share                                × 25%                   = 1,875 req/s
docs-api share (70%)                     × 0.70                  ≈ 1,310 req/s
Upper bound on 502s                      1,310 × 7.4 × 10⁻⁵      ≈ 0.097 /s ≈ 350 per hour
```

The measured rate was about **210 per hour at night and about 30 per hour at the 15:00 peak**
(introduced here) — below the bound, as doc 08 predicts, because only part of the traffic rides on
connections in the worst regime. The inverted shape — more errors at lower traffic — is the
signature. At peak every pooled connection carries several requests a second and never sits idle for
5 seconds; at night the ALB spreads a tenth of the traffic over a pool that grew during the day.

#### Detection, and what misled

Three weeks is a long time for a known class of bug, and every one of the wrong turns is instructive:

1. **The backend's logs showed nothing**, so the `docs-api` team concluded the ALB was faulty — which
   is `O-07` exactly: the error was generated by the load balancer and caused by the backend.
2. **Load tests in staging never reproduced it.** A load test keeps every connection busy, which is
   precisely the regime where the race cannot happen.
3. **An AWS support case was opened**, and the team spent days collecting packet captures from the
   wrong side.
4. **Someone raised the ALB idle timeout to 120 seconds.** It changed nothing, because the pod closes
   at 5 seconds regardless of how long the ALB is willing to wait. (Had anyone *lowered* it below
   5 seconds, the `502`s would have stopped — and every browser connection would have been closed
   after 5 idle seconds, multiplying new connections and TLS handshakes. Doc 14 warns against it.)

What found it was a graph. An SRE plotted `HTTPCode_ELB_502_Count` divided by `RequestCount`, by hour,
over a week. The ratio peaked every night at 04:00 and bottomed every day at 15:00. An error rate
that rises when traffic falls is a timer, not a capacity problem; the access-log signature (`502`,
target status `-`, `target_processing_time = -1`, spread thinly over every pod) confirmed it.

#### Recovery

One line in `docs-api`, rolled out the same afternoon:

```javascript
server.keepAliveTimeout = 65_000;   // longer than lk-api-alb's 60 s idle timeout
server.headersTimeout   = 66_000;   // must exceed keepAliveTimeout
```

The nightly `502`s went to zero that night. The ALB idle timeout was put back to 60 seconds.

#### Prevention and its cost

- **A platform rule, checked in the service template:** on every hop, the side that accepted the
  connection keeps it idle longer than the side that opened it. For anything behind an ALB with the
  default idle timeout, target keep-alive of 65 seconds or more. Cost: idle connections held a little
  longer on the targets — negligible.
- **A migration checklist item** for every HAProxy directive that hid a behaviour ([doc 20](20-golden-defaults-and-checklists.md)):
  `httpclose` hid keep-alive settings; `option redispatch` with `retries` hid shutdown ordering
  (`O-01`). Doc 13 collects these as `E-06`.
- **The load-balancer-generated error series on the backend team's dashboard**, and the service SLO
  measured at the ALB. Cost: the SLO is worse than the team's own numbers suggested — accurately.

**The lesson, stated literally:** a proxy is two connections, and a backend timer that never mattered
behind a load balancer that did not reuse connections becomes a source of errors the moment a load
balancer that does reuse them is put in front — errors that appear only in the load balancer's
metrics and peak when traffic is lowest.

---

### CS-3 · The database failover that became a 25-minute outage

**Where:** AWS, `lk-api-alb` → `docs-api` → `docs-db`.
**When:** a Thursday, 10:14 UTC, three weeks after the API cutover to AWS.
**Scenario IDs:** `H-01`, `H-02` in [doc 07](07-health-checking-and-outlier-detection.md); `A-04` in
[doc 14](14-aws-application-load-balancer.md); `O-08` in
[doc 16](16-failure-modes-and-the-operations-playbook.md).

#### Context

`docs-api` ran 120 pods behind `lk-api-alb`, 350 requests per second each at peak, 42,000 in total
(doc 01). Every pod writes to one `docs-db` writer, with automated failover to a replica measured at
about **40 seconds** — the figure doc 00 uses.

The target group used Larkspur's tuned health check: every 10 seconds, a 5-second timeout, 2 failures
to remove a target, 3 successes to admit it (doc 01). The check's path, `/health`, had been made
"deeper" a year earlier, in the data centres: it ran `SELECT 1` against the `docs-db` writer through
the pod's connection pool and returned `503` on failure. Nobody revisited it during the migration.

Two ALB behaviours matter, and doc 14 explains both. The ALB **fails open only at zero**: with the
default `minimum_healthy_targets.count` of 1, it routes only to healthy targets as long as at least
one is healthy, and routes to all targets only when none is. And `docs-api`'s target group had no slow
start. (In the data centres the same check would have been worse in a different way: HAProxy does not
fail open at all, so every request would have received a `503` — doc 07's `H-07`.)

#### Timeline

```mermaid
gantt
    title CS-3 — times in UTC
    dateFormat HH:mm:ss
    axisFormat %H:%M
    section docs-db
    Writer fails, replica promoted         :d1, 10:14:00, 40s
    section lk-api-alb
    Pods drop out, last few crushed        :crit, a1, 10:14:00, 20s
    Zero healthy, fail open to all         :a2, 10:14:20, 50s
    One pod readmitted, carries everything :crit, a3, 10:15:10, 20s
    Fail open, readmit, crush, repeat      :crit, a4, 10:15:30, 15m
    section Response
    Restart of every docs-api pod          :milestone, m1, 10:22:00, 0s
    Minimum healthy 50 percent, shallow path :milestone, m2, 10:31:00, 0s
    Load spreads over 120 pods             :r1, 10:31:00, 8m
    Normal                                 :milestone, m3, 10:39:00, 0s
```

#### Mechanism

Doc 07 derives this sequence step by step; this section follows it with the incident's clock.

**Step 1 — a shared dependency failed every check (`H-01`).** At 10:14:00 the `docs-db` writer failed.
Every pod's `/health` asked the same database the same question, so every probe began failing. A
health check that asks about a shared dependency is not a per-backend signal; it is the dependency's
status, copied 120 times.

**Step 2 — the survivors were crushed on the way down.** The ALB's nodes probe independently and out
of phase, so pods did not all drop out at the same instant; they left over roughly one interval. The
shrinking set still marked healthy received everything:

```
When 12 of 120 pods are still marked healthy:
  load on each                    42,000 ÷ 12                 = 3,500 req/s
  against a pod's rating          3,500 ÷ 350                 = 10×
```

Those last pods' probes now timed out on overload rather than on the database. By about 10:14:20 every
target was unhealthy, and the ALB failed open — routing to all 120 pods. That part of the design
worked: requests that did not need the writer succeeded.

**Step 3 — recovery oscillated (`H-02`).** `docs-db` was back at 10:14:40. Probes began passing, but
each pod needed 3 consecutive passes, 30 seconds, to be admitted, and the passes did not line up
across pods. Whichever pod collected its third pass first became the *only* healthy target — and at
that moment the ALB stopped failing open and sent it everything:

```
First pod readmitted              42,000 req/s on one pod     = 120× its rating
```

That pod's event loop backed up within a second; its next two probes timed out; it was removed; the
target group was at zero healthy again; the ALB failed open; the next pod to collect three passes got
everything. Each crushed pod also stayed slow for a while after removal, draining the backlog it had
been handed, which kept its own probes failing and slowed the fleet's return. The fleet oscillated
between "fail open" and "one or a few pods carry the world" for as long as nobody changed the rule
that ended fail-open at the first healthy target.

**Step 4 — the recovery action that reset the clock (`O-08`).** At 10:22, with the database "fine" and
the healthy-host count bouncing between 0 and a handful, someone restarted every `docs-api` pod. All
120 came back cold, all 120 reconnected their database pools at the same moment, and all 120 had to
collect three passes from scratch. The oscillation started again from the beginning.

#### Detection, and what misled

- **Kubernetes showed every pod Ready.** Its readiness probe was a local `/livez`, so from the
  orchestrator's point of view nothing was wrong. "Healthy" said whose check decided it, and nobody
  asked whose.
- **The database alarm cleared at 10:14:40.** For the next quarter of an hour the database was
  declared "not the cause", because it was up.
- **The error rate looked like flapping, not like an outage.** During fail-open phases requests
  mostly succeeded; during "one pod" phases almost all failed. Averaged per minute, the error rate
  swung between 20% and 90%, which read as instability in the ALB rather than as a rule being hit
  over and over.

The signal that told the story was `HealthyHostCount` at one-minute resolution together with
per-target request counts from the access logs: the healthy count oscillating between 0 and a few
instead of climbing, and each newly healthy target's request count spiking to tens of thousands per
second the moment it was admitted. `describe-target-health` showed the reasons shifting from
`Target.ResponseCodeMismatch` (the database) to `Target.Timeout` (overload) — the trigger had ended
and the spiral had replaced it.

#### Recovery

At 10:31 two changes were made, both doc 07's and doc 14's recommendations:

```bash
# fail open until at least half the targets are healthy, not only at zero
aws elbv2 modify-target-group-attributes --target-group-arn "$DOCS_TG_ARN" --attributes \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50

# stop asking about the database in the check
aws elbv2 modify-target-group --target-group-arn "$DOCS_TG_ARN" --health-check-path /healthz/live
```

With the threshold at 50%, any time fewer than 60 pods were healthy the ALB routed to all 120, so each
received `42,000 ÷ 120 = 350` requests per second — its rating, not 120 times it. Probes stopped timing
out, pods collected their passes, and the healthy count climbed past 60 without anyone being crushed.
The service was normal by 10:39: twenty-five minutes for a 40-second database failover.

#### Prevention and its cost

- **A shallow health check.** `/healthz/ready` now answers "this process can serve a request": it is
  started, its local caches are loaded, it is not shutting down. It never calls the database; database
  status is a metric with its own alert. Cost: a pod whose own database connectivity breaks (and
  nobody else's) is no longer caught by the active check, so per-pod faults rely on request errors
  and on alerts rather than on the ALB removing the pod.
- **Minimum healthy 50%** on every target group, so fail-open is a percentage rather than "zero"
  (doc 14). Cost: in a genuine partial failure — doc 14's example of a bad release on 70 of 120 pods —
  the ALB sends a share of traffic to broken targets (`A-04`), which is better than crushing the
  survivors and losing everything.
- **Slow start on `docs-api`'s target group**, which uses round robin, so a readmitted pod ramps up
  instead of taking a full share (`A-07`). Cost: a returning pod takes the slow-start window to carry
  its share.
- **Database pool reconnection with jitter and a cap**, so 120 pods do not reconnect in the same
  second. Cost: a pod takes a few seconds longer to reach full pool size.
- **A migration checklist line** for every health endpoint: what it calls, and whether anything it
  calls is shared ([doc 20](20-golden-defaults-and-checklists.md)). Cost: an hour per service.
- **A runbook line:** if every target fails health checks at once, the cause is shared — raise the
  fail-open threshold and switch to a shallow path; do not restart. Cost: none.

**The lesson, stated literally:** a health check that tests a shared dependency turns that
dependency's 40-second failure into the removal of every backend, and a load balancer that stops
failing open at the first healthy target hands that target the whole fleet's load during recovery —
so the check must ask only what removing the backend would fix, and fail-open must end at a
percentage, not at one.

---

### CS-4 · The Sync fleet that never balanced

**Where:** AWS pilot, `lk-sync-nlb` → `sync-gw` → `auth-svc`.
**When:** a Monday in July 2026, 07:30–10:30 UTC.
**Scenario IDs:** `N-01`, `N-02` in [doc 15](15-aws-network-load-balancer.md); `C-02`, `C-03` in
[doc 08](08-connections-timeouts-keepalive-and-draining.md).

#### Context

Before the fleet reached its designed size, `sync-gw` ran **27 instances**, 9 per zone, behind
`lk-sync-nlb` with cross-zone load balancing **off** (the NLB default). The pilot had all 420,000
agents. Doc 01's measured zone skew — 46% / 31% / 23% — came from corporate resolvers and clients
that always try the first address. Each `sync-gw` instance is rated at 20,000 connections; above
about 22,000 the 99th-percentile heartbeat acknowledgement crosses one second.

#### Timeline

```mermaid
gantt
    title CS-4 — Monday, times in UTC
    dateFormat HH:mm
    axisFormat %H:%M
    section Load
    use1-az1 at 21,467 per instance, over ceiling :crit, l1, 07:00, 45m
    Scale-out 27 to 33                            :milestone, m1, 07:45, 0m
    Old az1 instances drift down slowly           :l2, 07:45, 135m
    section Storm
    Restart of sync-gw-az1-03                     :milestone, m2, 10:00, 0m
    19,800 reconnects, auth-svc overloaded        :crit, s1, 10:00, 11m
    auth-svc sheds with retry-later               :s2, 10:11, 19m
    section Fix
    Cross-zone on, deliberate shedding            :f1, 10:30, 40m
```

#### Mechanism

**Step 1 — zone skew put one zone over the ceiling (`N-01`).** With cross-zone off, the NLB node in
each zone sends only to targets in its own zone, so each zone's load is set by which address clients
chose, not by how many targets it has:

```
Agents in use1-az1                420,000 × 0.46               = 193,200
Per instance, 9 in the zone       193,200 ÷ 9                  ≈ 21,467   — above the 20,000 rating
```

Heartbeat latency in `use1-az1` climbed through the morning ramp.

**Step 2 — the scale-out was right and did almost nothing (`C-02`, `N-02`).** At 07:45 the team added
two instances per zone, reaching the designed 33. The zone's target fell to `193,200 ÷ 11 ≈ 17,564`,
but nothing moved existing connections. Doc 08 derives the relaxation: each old instance in
`use1-az1` decays toward 17,564 as `e^(−t/4h)`, so

```
At t = 2.25 h (10:00)             17,564 + 3,903 × e^(−0.5625) ≈ 17,564 + 3,903 × 0.570 ≈ 19,800
New az1 instances at 10:00        17,564 × (1 − 0.570)         ≈ 7,550
```

Two and a quarter hours after the scale-out, the nine original instances in `use1-az1` were at 99% of
their rating, and the two new ones were at 38%.

**Step 3 — the restart (`C-03`).** At 10:00 an engineer, seeing old instances hot and new ones idle,
restarted the hottest one to "rebalance" it:

```
Agents disconnected at once       19,800
Reconnecting within about 2 s     19,800 ÷ 2                   ≈ 9,900 /s
auth-svc load during the burst    4,029 + 9,900                ≈ 13,900 /s
auth-svc capacity (doc 08)        ≈ 6,150 /s                    → 2.3×
```

Token checks queued and timed out; agents treated the timeouts as failed connections and retried,
which kept `auth-svc` above capacity for eleven minutes after the restart — a metastable state
(`O-06`) entered by a deliberate action. And the reconnects that succeeded did not go to the idle new
instances preferentially. Because reconnecting agents resolved the same zone's address, and the NLB
spreads new flows evenly within the zone, about a tenth of them landed on each of the other ten
`use1-az1` instances:

```
Added to each other az1 instance  19,800 ÷ 10                  ≈ 1,980
Old az1 instances after           19,800 + 1,980               ≈ 21,780   — above the rating again
```

The restart made the eight other old instances in the zone *worse* and the restarted instance, when it
came back, nearly empty.

#### Detection, and what misled

- **The NLB's metrics looked fine** throughout: healthy hosts, normal flow counts at the fleet level.
  The skew was only visible per zone (`ActiveFlowCount_TLS` with the `AvailabilityZone` dimension)
  and per instance (`sync-gw`'s own connection-count metric).
- **"We scaled out" was taken as "it is fixed".** Nobody had been told that, for this fleet, capacity
  added at 07:45 arrives over the afternoon.
- **The storm looked like an `auth-svc` problem.** `auth-svc`'s team was paged for latency and began
  scaling it before anyone connected the spike to the restart a second earlier.

#### Recovery

1. `auth-svc` was switched to fast rejection — "retry later" with a delay hint — instead of queueing,
   which let agents back off rather than time out and retry. The storm subsided by 10:30.
2. Cross-zone load balancing was turned on for the `sync-gw` target group. New flows spread across all
   33 instances immediately; existing flows stayed where they were.
3. The old instances were told to shed connections deliberately at 2 per second each, which doc 08
   shows clears the excess in about half an hour while adding only 18 reconnects per second to
   `auth-svc`.

#### Prevention and its cost

- **Cross-zone on** for `sync-gw`, accepted at about **$2,210 per month** in inter-AZ charges, more than
  twice the NLB itself (doc 15, `N-08`). Cost: that charge, until the skew is removed at the source.
- **Address shuffling in the agent**, so each laptop picks one of the three addresses at random. This
  removes the "first address" half of the skew. Cost: an agent release and the months it takes the
  installed base to upgrade.
- **Maximum connection age of 6 hours ± 20%** on `sync-gw`, which bounds rebalancing at 7.2 hours for
  about 19 extra reconnects per second (doc 08). Cost: those reconnects.
- **Reconnect jitter sized for the worst event** — 0–30 seconds for an instance loss (424 per second
  instead of 6,364), longer spreads for fleet-wide events — and a locally verifiable session token, so
  that reconnects do not need `auth-svc` at all. Cost: agents take longer to reconnect after an outage.
- **A runbook rule:** never restart a hot long-lived instance to rebalance it; shed at a rate. Cost:
  none.
- **Scale earlier.** For a fleet whose connections live four hours, the scaling trigger must fire
  hours before the ceiling. Cost: some idle capacity.

**The lesson, stated literally:** a load balancer places only new connections, so for a fleet whose
connections live for hours a scale-out takes hours to relieve the old instances, and restarting the
hot instances to hurry it along converts an imbalance into a reconnect storm on whatever every
reconnect depends on.

---

### CS-5 · Port exhaustion on Monday morning

**Where:** both data centres, every HAProxy node → the `search-svc` VIP.
**When:** Monday mornings, January–February 2025, 09:00–10:00 UTC.
**Scenario IDs:** `W-01` in [doc 02](02-the-network-underneath-packets-connections-and-tuples.md),
`C-08` in [doc 08](08-connections-timeouts-keepalive-and-draining.md).

#### Context

HAProxy reached `search-svc` through a single layer-4 virtual IP (`10.40.0.20:8080`) rather than
addressing its 40 pods directly, and it used `option httpclose` — one new TCP connection per request —
because an old backend had once leaked memory on long connections. Doc 02 derives the port arithmetic
this creates:

```
search-svc traffic per data centre      8,000 ÷ 2                  = 4,000 req/s
Per HAProxy node                        4,000 ÷ 12                 ≈ 333 new connections/s
                                        all to one destination IP and port
Ephemeral ports (default range)         32768–60999                = 28,232
TIME_WAIT                                                            60 s
Ceiling per destination                 28,232 ÷ 60                ≈ 470 /s
Normal use                              333 ÷ 470                  ≈ 71%
```

At 71% the nodes worked and nobody looked. `docs-api` was safe from the same problem, as doc 02 notes,
because its 1,750 requests per second per node were spread over 120 pod addresses — about 15 new
connections per second per destination.

#### Timeline

```mermaid
gantt
    title CS-5 — a typical Monday, times in UTC
    dateFormat HH:mm
    axisFormat %H:%M
    section Traffic
    Search climbs toward 1.5x weekday peak     :t1, 08:40, 20m
    Above 470 new connections per s per node   :crit, t2, 09:00, 55m
    section Effect
    About 6% of searches fail on every node    :crit, e1, 09:01, 54m
    Back below the ceiling                     :milestone, m1, 09:55, 0m
```

#### Mechanism

On Monday mornings search runs about **1.5 times** its weekday peak as users catch up on the
weekend's documents (doc 02 introduces this):

```
Monday peak per HAProxy node            333 × 1.5                  ≈ 500 new connections/s
Ports needed                            500 × 60 s                 = 30,000   > 28,232 available
Connections that can succeed            ≈ 470 /s
Failing                                 500 − 470                  ≈ 30 /s per node
Share of search requests failing        30 ÷ 500                   = 6%
```

Every HAProxy node failed about 6% of its searches, all at once, for about an hour, while
`search-svc` itself was healthy and idle. When the kernel has no free port for a destination,
`connect()` fails immediately; HAProxy logs a "no free ports" connect error and answers `503` with
termination state `SC`.

#### Detection, and what misled

This one recurred for **six Mondays** before it was diagnosed:

- **`search-svc` showed nothing wrong**, and in fact showed *lower* load during the window — the failed
  requests never reached it.
- **It cleared on its own** by 10:00 every week, before anyone had finished investigating, and the
  weekly review filed it as "search flakiness, Monday load".
- **HAProxy's CPU and memory were normal.** The exhausted resource was in the kernel, and nobody's
  dashboard showed ephemeral ports.

The diagnosis came from an engineer who ran, during the window, the two commands doc 02 gives:

```bash
ss -tan state time-wait dst 10.40.0.20:8080 | wc -l      # 28,1xx — the whole range
sysctl net.ipv4.ip_local_port_range                       # 32768  60999
```

#### Recovery

The sixth Monday, during the window: `net.ipv4.tcp_tw_reuse = 1` on every HAProxy node (it lets the
kernel reuse a TIME_WAIT port for a new outgoing connection when TCP timestamps make it safe, and
takes effect immediately), then a wider port range:

```bash
sysctl -w net.ipv4.tcp_tw_reuse=1
sysctl -w net.ipv4.ip_local_port_range="1024 65535"      # after checking no local listener uses those ports
```

Errors stopped within a minute. ⚠️ Two things were tried first and did nothing: lowering
`tcp_fin_timeout` (which does not affect TIME_WAIT) and restarting HAProxy (the TIME_WAIT sockets
belong to the kernel and survive the restart).

#### Prevention and its cost

- **Connection reuse to backends** — `option httpclose` removed, `http-reuse safe` (HAProxy's default)
  in place. HAProxy now opens a handful of new connections to `search-svc` per second instead of 333.
  ⚠️ Before turning it on, every backend's keep-alive timeout was checked against HAProxy's, because
  pooling creates the race in `CS-2` (`C-01`). `search-svc` (Go, idle timeout set to 90 s) was safe.
  Cost: idle connections held on `search-svc`, and keep-alive alignment work per backend.
- **Address pods, not a VIP.** HAProxy now resolves `search-svc`'s pod addresses from service
  discovery, which divides any remaining per-destination connection rate by the pod count. Cost: a
  service-discovery integration in HAProxy.
- **An alert on TIME_WAIT sockets per destination above 50% of the range.** Cost: one exporter.
- **Kernel settings in the base image**, documented in [doc 20](20-golden-defaults-and-checklists.md).

**The lesson, stated literally:** a proxy that opens one connection per request to a single
destination address is limited by its ephemeral port range divided by the TIME_WAIT period — about 470
connections per second by default — and that limit fails silently in the kernel, on every proxy node
at once, while the backend reports nothing wrong.

---

### CS-6 · The L4 node reboot that reset 31,000 connections

**Where:** `dc-west`, edge routers → L4 tier → HAProxy.
**When:** a Wednesday in November 2025, 15:10 UTC.
**Scenario IDs:** `F-03` in [doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md); `R-03` and
`R-07` in [doc 10](10-high-availability-of-the-load-balancer-tier.md).

#### Context

Each data centre has four L4 nodes behind two edge routers using ECMP, and twelve HAProxy nodes
behind them (doc 01). Each L4 node tracks about **31,250 flows** at peak — 125,000 per site ÷ 4.

At the time of this case the two sites' L4 tiers had drifted apart (`R-07`), in opposite directions:

| | `dc-east` | `dc-west` |
|---|---|---|
| L4 scheduler | IPVS Maglev hashing (`-s mh`), `sloppy_tcp = 1` — every node computes the same HAProxy node for a flow | IPVS weighted least-connection (`wlc`), `sloppy_tcp = 0` — each node chooses on its own and accepts flows only on a SYN |
| Router ECMP | plain `hash mod N` | resilient hashing enabled |

Doc 03 explains why the `dc-west` configuration is fragile: a flow survives moving to a different L4
node only if that node can pick the same HAProxy node, and with independent least-connection
scheduling it cannot. Doc 10 explains why the `dc-east` configuration is fragile in a different way:
plain ECMP moves far more flows than the one node's share.

A kernel patch for the L4 nodes was scheduled. The change ticket for `l4-west-2` said, in full:
"Reboot. Traffic fails over to the other three nodes via ECMP."

#### Timeline

```mermaid
sequenceDiagram
    participant E as Engineer
    participant R as dc-west routers
    participant N2 as l4-west-2
    participant NS as l4-west-1, 3, 4
    participant H as HAProxy nodes
    participant C as Clients
    E->>N2: reboot at 15:10
    N2--xR: BGP session drops, route withdrawn
    R->>NS: resilient ECMP moves only l4-west-2 flows, 31,250 of them
    C->>NS: next packet of each moved flow, an ACK or data
    NS->>NS: no table entry and not a SYN — sloppy_tcp 0, packet not scheduled
    NS-->>C: RST from the local stack
    Note over C,H: about 31,000 connections reset within seconds
    C->>NS: reconnect with SYN, about 31,000 new connections
    NS->>H: new flows placed, TLS handshakes surge on HAProxy
    E->>E: 15:16 node back up, held out of rotation until 04:00
```

#### Mechanism

**Step 1 — the node's flows had to move, and nowhere they moved could carry them (`F-03`).** When
`l4-west-2`'s route was withdrawn, the routers' resilient hashing reassigned only its buckets — so
exactly its 31,250 flows moved to the three survivors, and none of the survivors' own flows moved.
Each moved flow's next packet was a mid-connection ACK or data segment, not a SYN. With
`sloppy_tcp = 0` (IPVS's default), the survivors would not create an entry for it, the packet fell
through to the local network stack, and the client received a reset:

```
Flows on l4-west-2 at 15:10              125,000 ÷ 4                 = 31,250
Survivable with sloppy_tcp = 0           0
Reset                                                                  ≈ 31,000
```

Turning `sloppy_tcp` on alone would not have saved them. Doc 03 derives that with independent
least-connection scheduling a moved flow lands on its original HAProxy node only one time in twelve,
so about `31,250 × 11/12 ≈ 28,600` would still have reset. What saves moved flows is every L4 node
computing the same answer — Maglev hashing over the same HAProxy list — which `dc-east` had and
`dc-west` did not.

**Step 2 — the reset was a surge on HAProxy.** About 31,000 clients reconnected within seconds,
spread over twelve HAProxy nodes:

```
Reconnects per HAProxy node              31,000 ÷ 12                 ≈ 2,600
Against normal new connections           ≈ 217 /s per node (doc 01)
```

Browsers that resumed their TLS sessions were cheap; the rest needed full handshakes, and Sync
agents connected to `dc-west` reconnected through `auth-svc`.

**Step 3 — the return would have done it again (`R-03`).** At 15:16 `l4-west-2` was back and ready to
announce its route. The on-call engineer stopped it, and the arithmetic says why. Even resilient
hashing must hand a returning next hop its share of the buckets, so about a quarter of all flows
would move *onto* `l4-west-2`, whose connection table was empty:

```
Flows that would move to the returning node     125,000 × 1/4        ≈ 31,250 at peak
At the 04:00 trough (7,500 ÷ 60,000 = 1/8)      31,250 ÷ 8           ≈ 3,900
```

The node rejoined at 04:00 the next morning, resetting about 3,900 connections instead of 31,000.

**Step 4 — the review found the same reboot would have been three times worse in `dc-east`.**
`dc-east`'s routers used plain `hash mod N`. Doc 10 derives that four next hops becoming three moves
75% of flows — 93,750, of which 62,500 come off healthy nodes. `dc-east`'s Maglev scheduling would
have saved most of them, because every L4 node computes the same HAProxy node; but any flow placed
before the HAProxy list last changed would still have reset, and a `dc-east` reboot during an
HAProxy change would have been much larger than this one.

#### Detection, and what misled

Detection was immediate — the reset spike lined up to the second with the BGP session dropping, and
the engineer was watching. What misled was the plan, not the diagnosis: "traffic fails over to the
other three nodes" was true of *new* traffic and false of every connection already open. The ticket
was approved because ECMP failover is real; nobody asked what happens to a connection's state when
its packets start arriving at a different machine.

#### Recovery

Nothing recovers a reset connection; clients reconnect. The useful actions were protecting the
reconnect path (HAProxy had headroom; `auth-svc` absorbed the Sync share because `dc-west` carried
only part of the fleet) and the decision in step 3 not to bring the node straight back at peak — which
doc 10's `R-03` now states as a rule.

#### Prevention and its cost

- **Maglev hashing with `sloppy_tcp = 1` in `dc-west`**, matching `dc-east`, so a flow that moves
  between L4 nodes lands on the same HAProxy node. Cost: a scheduler change, done one node at a time
  at the trough.
- **Connection-table synchronisation** (IPVS's sync daemon) between L4 nodes in each site, to cover
  flows placed before the HAProxy list last changed (`F-04`). Cost: sync traffic, and state that lags
  under heavy churn — it narrows the gap rather than closing it.
- **Resilient hashing on `dc-east`'s routers**, so a node failure moves 31,250 flows instead of 93,750
  (doc 10). Cost: a router configuration change and a test.
- **A planned-maintenance procedure for L4 nodes:** withdraw the route at the trough, wait for the
  flow count on the node to fall, reboot, and rejoin at the trough. Cost: L4 maintenance only happens
  at night.
- **Configuration drift checks between sites** — the two L4 tiers had diverged for months without
  anyone noticing (`R-07`). Cost: a weekly automated diff of scheduler settings, sysctls and router
  ECMP mode.

**The lesson, stated literally:** an L4 node's connection table is state that dies with the node, so
every flow that starts arriving at a different node resets unless every node can compute the same
backend for it — and resilient router hashing limits how many flows move but cannot make the number
zero, including when the node comes back.

---

### CS-7 · Gateline's onsale, and a load balancer that could not scale fast enough

**Where:** Gateline, the ticketing platform in
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md).
**When:** Friday 14 March 2025, onsale at 10:00 US Eastern.
**Scenario IDs:** `E-02` in [doc 13](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md).
The full case, with every derivation, is `CS-7` in
[`../AWSLoadBalancingAutoscaling/19-case-studies.md`](../AWSLoadBalancingAutoscaling/19-case-studies.md);
Gateline's architecture and numbers are derived in that collection's
[doc 01](../AWSLoadBalancingAutoscaling/01-the-running-systems-and-their-numbers.md). This section
cites them and draws the load-balancing lesson; it does not re-derive them.

#### Context

Gateline normally serves about **5,000 requests per second**. When a large event goes on sale at a
published time, traffic steps to about **500,000 requests per second within 10 seconds**. For its
first big onsale Gateline used the design that works for a daily curve: CloudFront in front of an ALB,
an autoscaled service behind it, no waiting room, no capacity reservation. The AWS collection derives
the new-connection demand at the ALB — about 400,000 browsers each opening about two TLS connections
in the first ten seconds, roughly 80,000 new connections per second, which at 25 new connections per
LCU is about 3,200 LCU for that dimension alone — against an ALB that had been sized by AWS for
5,000 requests per second a minute earlier.

For contrast with Larkspur: Larkspur's daily rise from 7,500 to 60,000 requests per second takes
hours, and its peak new-connection rate is 5,200 per second (doc 01) — a curve an ALB's own scaling
follows comfortably. Gateline's step is a hundredfold in ten seconds.

#### Timeline

```mermaid
gantt
    title CS-7 — Gateline onsale, minutes after 10.00 US Eastern
    dateFormat mm:ss
    axisFormat %M:%S
    section Traffic
    5,000 to 500,000 req per s in 10 s        :milestone, m1, 00:00, 0s
    Connection timeouts and ALB-generated 503 :crit, t1, 00:00, 6m
    Retries add load                          :crit, t2, 00:30, 11m
    section Capacity
    ALB grows on its own over minutes         :c1, 00:00, 6m
    Service CPU alarm, tasks launching        :c2, 03:00, 9m
    section Response
    Sale paused, static page at CloudFront    :milestone, m2, 12:00, 0s
```

#### Mechanism

Every layer was reactive, and every reactive layer was slower than the step. The part that belongs
in this primer is the load balancer's: an ALB is a fleet of nodes that AWS adds as load grows, and it
grows over minutes, not seconds (`E-02`; doc 13 explains how ALB nodes scale). For about six minutes
around 70% of connection attempts timed out or received a `503` generated by the ALB itself — not by
the service, which was mostly not receiving the traffic at all. The failed browsers retried, so demand
*rose* while capacity grew. The autoscaled service behind the ALB did not matter for those minutes:
its CPU metric could not see load that the load balancer in front of it was refusing.

#### Detection, and what misled

The misleading signal is the one doc 16 calls `O-07` and `O-05`: the service's dashboards showed
modest load and few errors during the worst minutes. The ALB's `HTTPCode_ELB_5XX_Count` and
`RejectedConnectionCount`, and access-log lines with no target chosen, showed where requests were
dying.

#### Recovery

There was no in-event recovery that saved the onsale. Pausing the sale at 10:12 and serving a static
"you are in line" page from CloudFront — the one layer built to absorb that many requests — let
everything behind it catch up. That improvised page was the first version of Gateline's waiting room.

#### Prevention and its cost

The design that followed, as the AWS collection derives it:

- **A waiting room at the edge** that admits **250 users per second**, which turns 500,000 requests
  per second at the edge into about **14,000 requests per second at the ALB** — a load that can be
  prepared for. Cost: users wait in a queue, by design.
- **An LCU capacity reservation** on the ALB, requested at least a day ahead and confirmed active
  before the onsale. ⚠ version (November 2024): reservations replaced asking AWS support to pre-warm.
  Cost: reserved LCUs are billed whether used or not.
- **Scheduled scaling** of the service to its onsale size before the first admitted user arrives.

#### What Larkspur took from it

Larkspur has no onsales, but it has one step it causes itself: the **cutover** from the data centres.
Moving all 60,000 requests per second to a fresh `lk-api-alb` in one DNS change would ask it to go
from almost nothing to 648 LCU in about one TTL — `E-02` in Larkspur's own words (doc 13). So the
cutover used weighted DNS in increments — 1%, 5%, 25%, 50%, 100% over days — and a **700 LCU**
reservation (the 648 peak plus about 8%) for the week of the switch, removed afterwards (doc 14).
Doc 13 puts that week's reservation at about $941.

**The lesson, stated literally:** a managed load balancer scales itself over minutes, so a traffic
step that arrives in seconds — an onsale, a cutover, a failover — fails at the load balancer no matter
how large it may eventually grow; steps you know about must be turned into ramps or met with capacity
reserved in advance.

---

### CS-8 · The DNS failover that did not

**Where:** `dc-east` → `dc-west`, the DNS-based global load balancer (GSLB).
**When:** a Tuesday in April 2026, 15:00 UTC — the daily peak.
**Scenario IDs:** `G-01`, `G-02`, `G-07` in [doc 11](11-global-load-balancing-dns-anycast-and-gslb.md);
`O-05` in [doc 16](16-failure-modes-and-the-operations-playbook.md).

#### Context

The two data centres run active-active: the GSLB sends each client to the nearer site, so each
carries about 30,000 requests per second at peak (doc 01). The GSLB probes each site every
**10 seconds**, marks a site down after **3** consecutive failures, and answers with a **30-second
TTL** (doc 11). Each site's backends and HAProxy tier were provisioned for **36,000 requests per
second** — 60% of the global peak, 20% headroom over its normal half (doc 11).

The failover plan assumed every client honours the TTL: 30 seconds to detect, 30 seconds for answers
to expire, then all traffic at `dc-west`.

#### Timeline

```mermaid
gantt
    title CS-8 — Tuesday, minutes after 15.00 UTC
    dateFormat mm:ss
    axisFormat %M:%S
    section dc-east
    Both uplinks lost, VIPs unreachable        :crit, e1, 00:00, 40m
    GSLB detects, 3 probes x 10 s              :e2, 00:00, 30s
    95% of its traffic has moved               :milestone, m1, 04:00, 0s
    2% still arriving at the dead site         :crit, e3, 04:00, 36m
    section dc-west
    Load climbs toward 60,000 req per s        :w1, 00:30, 2m
    Overloaded, 1.67x, goodput falling         :crit, w2, 01:30, 13m
    Integrations shed with 429                 :w3, 14:30, 25m
    section Response
    Failover declared complete                 :milestone, m2, 01:30, 0s
    Override console unreachable               :crit, r1, 02:00, 9m
```

#### Mechanism

**Step 1 — detection and the TTL worked as designed, for most clients.** At 15:00 both of `dc-east`'s
upstream links went down (a fibre cut on one, a misconfigured backup on the other). The GSLB's probes
failed for 30 seconds and it began answering with `dc-west`'s address.

**Step 2 — a long tail of clients did not move (`G-01`).** The incident's own measurements were
incomplete — `dc-east`'s edge-router flow counters were inside the failed site — so the review used
the follow-up drill, which black-holed `dc-east` the same way and reproduced the incident's shape
closely. Doc 11 presents that curve: the share of `dc-east`'s traffic still arriving at `dc-east` was
45% at 60 seconds, 25% at 90, 12% at 150, 5% at four minutes, 3% at ten minutes, and **2% at thirty
minutes**. The tail is resolvers with minimum-TTL overrides, integrations holding pooled connections,
and JVM services caching DNS answers for the life of the process. Doc 11 turns the curve into failed
requests:

```
Failed requests in the first 30 minutes      ≈ 3.76 million
  of which the first 4 minutes                ≈ 2.43 million
  of which the tail, 4 to 30 minutes          ≈ 1.33 million
What the plan assumed for the whole failover  ≈ 1.35 million
Still failing at 30 minutes                   30,000 × 0.02     = 600 req/s
```

The tail alone did as much damage as the entire planned failover, because it lasted 26 minutes
instead of 30 seconds. Among the stuck clients was a large integration customer's JVM fleet, which
kept sending to `dc-east`'s address until the customer restarted it at 15:40.

**Step 3 — the survivor was asked for 167% of what it could do (`G-02`, `O-05`).** Everything that did
move arrived at a site provisioned for 60% of the peak:

```
Demand on dc-west (once most traffic moved)   ≈ 60,000 req/s
dc-west capacity                               36,000 req/s
Overload                                       60,000 ÷ 36,000           = 1.67×

Per dc-west HAProxy node (doc 11)              normal        after
  requests                                     2,500 /s      5,000 /s
  concurrent connections                       10,400        20,800
  full TLS handshakes                          87 /s         ≈ 225 /s during the surge
```

The handshake line came from displaced clients: `dc-west` could not resume TLS sessions issued by
`dc-east` because the two sites did not share session-ticket keys, so most of them needed full
handshakes at the moment the nodes were already overloaded on requests. Queues grew, latency passed
client timeouts, clients retried (`C-07`), and goodput — requests that succeeded inside their deadline
— fell well below 36,000. For about thirteen minutes, one site's failure was becoming two.

**Step 4 — the lever was inside the failed site (`G-07`).** The planned response to an overloaded
survivor was to shed integration traffic, and the GSLB override to pin traffic to `dc-west` was made
on the GSLB's configuration master — which lived in `dc-east`. For nine minutes the team could not
reach the console that the runbook told them to use.

#### Detection, and what misled

- **The GSLB's dashboard said the failover was complete at 15:01:30.** It showed 100% of answers
  pointing at `dc-west`. That number measures what DNS *answered*, not where clients *went*, and the
  incident channel declared the failover done on the strength of it.
- **`dc-east`'s logs showed nothing**, because nothing could reach `dc-east` to be logged. The stuck
  clients were invisible from the inside; they appeared as support tickets and as the integration
  customer's own escalation.
- **`dc-west`'s falling request rate looked like recovery.** It was goodput collapsing under
  overload: CPU at 100%, request rate *down*, because timeouts and retries were replacing completed
  requests.

#### Recovery

1. Once the console problem was worked around (the override was applied directly on the `dc-west`
   GSLB appliance), HAProxy in `dc-west` was switched to reject integration credentials with
   `429 Too Many Requests` and a `Retry-After` header — the shedding doc 11 recommends — keeping the
   37,200 interactive requests per second and deferring the 22,800 from integrations, which retry with
   backoff. Goodput recovered within two minutes.
2. The largest stuck customers were contacted directly; a restart of their integration fleets moved
   them.
3. ⚠️ A suggestion to fail traffic back to `dc-east` "to relieve `dc-west`" was rejected:
   `dc-east` was still unreachable, and failing back to a broken site makes two broken sites take
   turns.
4. When `dc-east` returned at 15:40, failback was done with weighted records starting at about 4%
   (doc 11's `G-06`), because its caches had gone cold.

#### Prevention and its cost

- **Size each site for the load that cannot be deferred, and build the deferral.** Doc 11 derives the
  cheapest survivable option: each site sized for 37,200 requests per second — all interactive traffic
  — with integrations deferred by `429` during a site failure. Cost: about 3% more capacity than the
  36,000 per site Larkspur had, plus the admission-control logic, tested under real overload.
- **Shared TLS session-ticket keys across sites**, so displaced clients can resume. Cost: key
  distribution and rotation across two sites (doc 09).
- **A failover control plane outside both sites**, or at least reachable from either, verified in a
  drill with `dc-east` unreachable. Cost: a third location for the GSLB master.
- **For clients that ignore TTLs:** a fixed address in front of anything whose clients you do not
  control (anycast or a global proxy), a maximum connection age so pooled clients re-resolve, and
  published client guidance on JVM DNS caching. Cost: an extra service and hop, and the reconnects
  that connection age causes.
- **Failover success measured where clients arrive**, not where DNS points: traffic at the surviving
  site's edge, and traffic still arriving at the failed site's edge measured from outside it. Cost:
  edge flow monitoring that does not live inside the site it measures.

**The lesson, stated literally:** a DNS failover changes the answer to the next query, not the
behaviour of clients that already have an answer, so a few percent of traffic keeps going to the
failed site for as long as those clients run — and everything that does move lands on a survivor that
must have been sized, in advance, for the load you chose not to defer.

---

## What to take away

1. **Every incident has a trigger and a duration, and they come from different scenarios.** The cache
   change triggered `CS-1`; `render-svc`'s inability to refill the cache made it last. A review must
   name both, and the duration mechanism is usually the more valuable fix.
2. **A cache in front of a slower service is part of that service's capacity.** Modulo hashing moved
   92.3% of `preview-cache`'s keys and asked `render-svc` for 9.7× its capacity; consistent hashing at
   peak still asked for 1.4×. Change cache membership at the trough.
3. **Behaviours hidden by one load balancer appear under the next.** `httpclose` hid a 5-second
   keep-alive for years; `redispatch` hid shutdown ordering. A migration must list every directive and
   what it was hiding.
4. **A health check must ask only what removing the backend would fix.** Asking about a shared
   database turned a 40-second failover into a 25-minute outage, because fail-open ended the moment
   one target was healthy and that target received all 42,000 requests per second — 120 times its
   rating. Fail-open must end at a percentage.
5. **For long-lived connections, capacity added now arrives hours later.** After a 27 → 33 scale-out,
   the oldest `sync-gw` instances still held 19,800 connections two and a quarter hours later, and a
   restart to hurry them turned 19,800 agents into 9,900 token checks per second against an
   `auth-svc` built for about 6,150.
6. **Kernel limits fail silently and fleet-wide.** One connection per request to one VIP capped every
   HAProxy node at about 470 new connections per second, and six Mondays passed before anyone looked
   at ephemeral ports.
7. **Connection state dies with the machine holding it.** A planned L4 reboot reset 31,000
   connections because the survivors could not compute where those flows belonged, and bringing the
   node back at peak would have reset another 31,000.
8. **A managed load balancer cannot follow a step.** Gateline's 100× in ten seconds failed at the ALB
   itself; Larkspur's own cutover became a ramp over days with 700 LCU reserved.
9. **DNS failover moves answers, not clients.** Two percent of `dc-east`'s traffic was still arriving
   after thirty minutes, and the survivor, sized for 60% of the peak, needed a shedding plan whose
   control console was in the failed site.
10. **Most of these incidents had a moment where the dashboard said "fine".** The cache was up, the
    backend logged nothing, the NLB's fleet totals were normal, `search-svc` was idle, the GSLB said
    100% moved. Look at the view that would show the problem — per node, per zone, per destination,
    at the client's edge — not the view that is easiest to read.

Next: [19-staff-interview-questions.md](19-staff-interview-questions.md), which turns these mechanisms
into the questions and follow-ups a staff-level interview asks.
