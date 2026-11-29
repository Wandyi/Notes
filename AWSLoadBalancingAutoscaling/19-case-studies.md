# Case Studies — Ten Incidents, Walked from What People Saw to What Prevents the Next One

The earlier docs describe failure scenarios one at a time: one mechanism, one way to confirm it, one
fix. Real incidents do not arrive one scenario at a time. They arrive as a symptom on a dashboard,
and behind that symptom there are usually two or three scenarios chained together — a trigger in
one class, a response in another that makes it last, and often a well-meant fix in a third that
makes it worse.

This document walks ten such incidents across the collection's systems: six at Riverbend, two at
Gateline, one at Lantern and one at Waypoint (all introduced in
[doc 01](01-the-running-systems-and-their-numbers.md)). Each one is told in the order an on-call
engineer would live it:

1. **The setting** — the numbers that matter, so you can check the arithmetic.
2. **What people saw** — the symptom, before anyone knew the cause.
3. **The timeline** — a diagram of the incident against the clock.
4. **The mechanism** — what actually happened, with a diagram of the chain.
5. **How it was confirmed** — the queries and commands that turned a guess into a diagnosis.
6. **Recovery** — what was done during the incident, including what did not work.
7. **Prevention** — what changed afterwards, and why each change addresses a specific link in the
   chain.
8. **Scenario IDs** — the catalogue entries the incident exercises, so you can read the general form.

Read them for the *chains*, not the details. In an interview, a story that says "the trigger was
`H-01`, what made it last was `F-01`, and the fix that made it worse was `E-02`" demonstrates that
you see incidents as interacting mechanisms — which is exactly what the staff-level follow-up
questions probe.

## The ten cases at a glance

| Case | System | What people saw | Trigger | What made it last | Scenario IDs |
|---|---|---|---|---|---|
| [CS-1](#cs-1--a-38-second-database-failover-becomes-a-31-minute-search-outage) | Riverbend `catalog-search` | Search failing for half an hour | A database failover (`H-01`) | The ASG terminating instances (`F-01`, `E-01`) | `H-01` `F-01` `E-01` `H-04` `A-03` `H-02` |
| [CS-2](#cs-2--three-weeks-of-unexplained-502s-from-a-rewritten-service) | Riverbend `recommendations-api` | A trickle of 502s nobody could find | Keep-alive mismatch (`C-01`) | Looking in the wrong logs (`O-01`) | `C-01` `O-01` `C-07` |
| [CS-3](#cs-3--every-checkout-api-deploy-fails-about-a-hundred-orders) | Riverbend `checkout-api` | Failed orders on every deploy | Pod exits before deregistration (`I-01`) | Nothing — it recurred on every deploy | `I-01` `I-02` `C-03` `C-06` |
| [CS-4](#cs-4--the-autoscaler-that-broke-its-own-database) | Riverbend `checkout-api` + `orders-db` | Checkout and order processing failing | A slow payment provider | Scaling into the DB connection limit (`F-03`) | `F-03` `F-02` `P-01` `K-08` |
| [CS-5](#cs-5--a-gray-zone-a-zonal-shift-and-an-hpa-that-saw-nothing-wrong) | Riverbend, `use1-az4` | Errors, then worse errors after the fix | Gray zonal failure (`Z-01`) | No headroom, and an HPA averaging idle pods (`Z-02`, `Q-01`) | `Z-01` `Z-02` `Q-01` `H-03` `F-03` `K-06` |
| [CS-6](#cs-6--the-rollback-that-made-the-incident-worse) | Riverbend `catalog-search` | Slow search, then slower search | A bad launch template version | The rollback itself (`E-02`, `F-04`) | `E-02` `F-04` `A-03` `E-01` `E-04` |
| [CS-7](#cs-7--gatelines-first-big-onsale-on-the-obvious-design) | Gateline | Onsale failing for 12 minutes | A 100× step | Nothing reactive can follow it (`A-01`) | `A-01` `P-01` `Q-04` `C-02` |
| [CS-8](#cs-8--gatelines-second-onsale-the-bottleneck-moves-down-the-stack) | Gateline | Waiting room throttled, then seat holds failed | Lambda scaling ramp (`S-01`) | DynamoDB beyond 2× previous peak (`S-04`) | `S-01` `S-04` `S-03` `P-09` |
| [CS-9](#cs-9--lantern-scales-out-and-nothing-moves-then-the-fix-costs-97000-a-month) | Lantern ingest NLB | New collectors idle, old ones overloaded; then a large bill | Long-lived connections (`N-04`) | Cross-zone as the fix (`Z-03`, `M-02`) | `N-04` `N-01` `Z-03` `M-02` |
| [CS-10](#cs-10--waypoints-deploy-disconnects-90000-drivers-at-once) | Waypoint WebSockets | Drivers "reconnecting" during every deploy | Closing many connections at once (`C-04`) | Clients retrying in lockstep | `C-04` `C-03` `F-02` |

The diagram below groups the ten by where the trigger came from and where the duration came from.
Notice how few cases stay inside one loop.

```mermaid
flowchart LR
    subgraph TRIG["Where the trigger was"]
        T1["A dependency\nCS-1, CS-4"]
        T2["A connection setting\nCS-2, CS-3"]
        T3["A zone\nCS-5"]
        T4["A change we made\nCS-6"]
        T5["A known traffic step\nCS-7, CS-8"]
        T6["Connection lifetime\nCS-9, CS-10"]
    end
    subgraph DUR["What made it last or grow"]
        D1["Capacity loop acted on\nthe wrong signal\nCS-1, CS-4, CS-6"]
        D2["Not visible in the\nlogs people read\nCS-2"]
        D3["No headroom, scaler blind\nCS-5"]
        D4["Nothing pre-provisioned\nCS-7, CS-8"]
        D5["Clients and connections\ndo not redistribute\nCS-9, CS-10"]
        D6["Recurring by design\nCS-3"]
    end
    T1 --> D1
    T4 --> D1
    T2 --> D2
    T2 --> D6
    T3 --> D3
    T5 --> D4
    T6 --> D5
```

The left column is mostly the distribution loop or the outside world; the right column is mostly
the capacity loop, the coupling between loops, or the clients. That is the pattern
[doc 00](00-the-mental-model-two-control-loops.md) predicted: **triggers and durations belong to
different classes**, so the fix for "why did it start" and the fix for "why did it last" are
different pieces of work, and an incident review that produces only the first will see the same
duration again.

---

## CS-1 · A 38-second database failover becomes a 31-minute search outage

**System:** Riverbend `catalog-search` (EC2 Auto Scaling group behind `rb-public-alb`).
**Date:** Thursday 15 October 2026, 20:14 US Eastern (00:14 UTC on 16 October).
**Scenario IDs:** `H-01`, `F-01`, `E-01`, `H-04`, `A-03`, `H-02`.

### The setting

At 20:14 Riverbend was at its evening peak. `catalog-search` was running **27 instances** serving
**4,560 requests/second** — 169 per instance, 44% of each instance's measured 380 — exactly the
zone-survival sizing doc 01 derives.

Three settings matter, and all three were defaults or near-defaults at the time:

- The target group's health check called `GET /health` every **30 seconds** with a **5-second**
  timeout; **2** consecutive failures made a target unhealthy and **5** consecutive passes made it
  healthy again.
- The Auto Scaling group used **`HealthCheckType: ELB`** with a 300-second grace period — meaning
  "if the load balancer says an instance is unhealthy, terminate it and launch a replacement".
- Three weeks earlier, a team adding live price overlays had made `/health` "deeper": it now ran
  `SELECT 1` against `catalog-db`, the Aurora cluster holding prices, with a 2-second timeout, and
  returned 503 if that failed. `catalog-search` reads `catalog-db` only from a background refresh
  every 30 seconds; **no search request needs it**.

### What people saw

At 20:15 the `catalog-search` target group's `UnHealthyHostCount` went from 0 to 27. Search kept
working. At 20:17 search p99 began to climb, and by 20:22 about 63% of search requests were failing
or timing out. The `catalog-db` alarm had fired and cleared at 20:15 — a 38-second writer failover —
so at first nobody connected the two.

### The timeline

The chart is in minutes after 20:14:00. The red bar is the period when search was failing.

```mermaid
gantt
    title CS-1 — minutes after 20:14:00 US Eastern
    dateFormat mm:ss
    axisFormat %M:%S
    section Trigger
    catalog-db writer failover            :t1, 00:00, 38s
    /health fails (stale pool, 95 s)      :t2, 00:00, 95s
    section Load balancer
    All 27 targets unhealthy, fail open   :l1, 00:40, 4m
    section Auto Scaling group
    ASG terminates 21 of 27               :a1, 01:00, 6m
    6 survivors overloaded, /health times out :crit, a2, 03:00, 18m
    21 replacements booting and warming   :a3, 01:00, 15m
    Suspend ReplaceUnhealthy, type EC2    :milestone, m1, 17:00, 0s
    section Recovery
    Replacements admitted and serving     :r1, 15:00, 10m
    Search p99 back to normal             :milestone, m2, 32:00, 0s
```

### The mechanism

The failover itself lasted 38 seconds. `/health` failed for longer — 95 seconds — because the
application's connection pool held connections to the old writer and took two validation cycles to
discard them. With two failures 30 seconds apart needed, every target was unhealthy by about 20:15.

From that point the two loops behaved completely differently, which is the whole lesson of the case:

```mermaid
flowchart TD
    A["catalog-db failover, 38 s"] --> B["/health runs SELECT 1 on catalog-db\nfails on all 27 instances"]
    B --> C{"Who reads the\nhealth result?"}
    C -->|"ALB target health"| D["All targets unhealthy\nALB fails open,\nkeeps routing to all 27"]
    D --> E["Search keeps working,\nit never needed catalog-db"]
    C -->|"ASG, HealthCheckType ELB"| F["21 instances terminated\nand replaced"]
    F --> G["6 survivors take 4,560 req/s\n760 each, 2x capacity"]
    G --> H["/health times out under load\n(5 s timeout)"]
    H --> I["Survivors marked unhealthy\nASG replaces 4 more"]
    I --> G
    F --> J["Replacements need ~12 min 45 s\nto be useful"]
    J --> K["Cold replacements get a full share\nno slow start, some fail health"]
    K --> I
```

Follow the two branches from the decision. The load balancer's reaction — fail open, keep routing —
was harmless, and in fact correct: search did not need the database. The Auto Scaling group's
reaction was to treat a shared, external, 38-second problem as 27 separate broken machines, and
destroy them. That turned a problem the system would have absorbed into a capacity outage.

Once 21 instances were gone, the arithmetic took over:

```
Survivors                     6 instances
Load                          4,560 req/s ÷ 6 = 760 req/s each
Measured capacity             380 req/s each → 200% utilisation
Effect                        queues grow without bound; /health (5 s timeout) starts timing out
Result                        survivors fail health checks for a *new* reason (H-04),
                              and the ASG replaces them too
```

The replacements did not help quickly. Each needed the 12 minutes 45 seconds doc 01 derives — and
when they did come into service, they came in cold, without slow start (`A-03`), receiving a full
1/27 share while their JIT compiler and caches were still warming. Two of them failed health checks
in their first minutes and were replaced in turn. This is a **death spiral** (`F-01`): the
mechanism that was meant to restore capacity kept removing it.

### How it was confirmed

The Auto Scaling group's activity history said exactly why each instance was terminated:

```bash
aws autoscaling describe-scaling-activities \
  --auto-scaling-group-name catalog-search-prod --max-items 40 \
  --query 'Activities[].[StartTime,StatusCode,Cause]' --output text \
  | grep -i 'health check' | head
# 2026-10-16T00:15:41Z  Successful  At 2026-10-16T00:15:38Z an instance was taken out of service
#   in response to an ELB system health check failure. ...
```

`UnHealthyHostCount` by minute showed all 27 unhealthy at once — a shared cause, not 27 failures:

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name UnHealthyHostCount \
  --dimensions Name=TargetGroup,Value=targetgroup/catalog-search/6d0ecf831eec9f09 \
               Name=LoadBalancer,Value=app/rb-public-alb/50dc6c495c0c9188 \
  --start-time 2026-10-16T00:10:00Z --end-time 2026-10-16T00:50:00Z \
  --period 60 --statistics Maximum --output text
```

And the access logs proved the load balancer had kept serving while every target was "unhealthy" —
requests to every target address continued, with normal latency, until the terminations began:

```sql
SELECT date_trunc('minute', from_iso8601_timestamp(time)) AS minute,
       count(DISTINCT target_ip)                          AS targets_receiving,
       count(*)                                           AS requests,
       approx_percentile(target_processing_time, 0.99)    AS p99_s
FROM alb_access_logs
WHERE day = '2026/10/16'
  AND target_group_arn LIKE '%targetgroup/catalog-search/%'
  AND from_iso8601_timestamp(time) BETWEEN timestamp '2026-10-16 00:12:00 UTC'
                                       AND timestamp '2026-10-16 00:40:00 UTC'
  AND target_processing_time >= 0
GROUP BY 1 ORDER BY 1;
-- 00:15  27 targets  ~273,000 requests  p99 0.11 s   ← all "unhealthy", all serving fine
-- 00:21   6 targets  ~ 95,000 requests  p99 4.80 s   ← after the terminations
```

### Recovery

What worked, in order:

1. **Stop the capacity loop from destroying capacity.** At 20:31 the on-call engineer suspended
   replacement and switched the group to EC2 status checks, so a failed `/health` could no longer
   terminate anything:

   ```bash
   aws autoscaling suspend-processes --auto-scaling-group-name catalog-search-prod \
     --scaling-processes ReplaceUnhealthy
   aws autoscaling update-auto-scaling-group --auto-scaling-group-name catalog-search-prod \
     --health-check-type EC2
   ```

2. **Add capacity in parallel rather than waiting for the policy.** Desired capacity was raised to
   36, so the next batch was already launching while the first batch warmed up.
3. **Wait for the warm-up.** There was no faster path: the index load is the largest term in time
   to useful capacity. Search p99 returned to normal at 20:46.

What did not work: restarting the application on the six survivors, which removed their warm caches
and made them slower for three minutes.

⚠️ After the incident, `ReplaceUnhealthy` had to be **resumed**. Suspended processes do not resume
on their own (`E-06`), and a group that silently never replaces a genuinely dead instance is its own
incident waiting to happen.

### Prevention

Each change targets one link in the chain:

- **Split the health questions** (`H-05`). The ALB now calls `/health/ready`: process up, index
  loaded, not shutting down — nothing external. Dependency status became a metric with its own
  alarm. The ASG went back to `HealthCheckType: ELB` only after `/health/ready` could no longer fail
  for a shared external reason; Riverbend's rule is now *"a check that can trigger termination may
  only fail for faults that termination fixes"*.
- **Stop mass replacement automatically.** An EventBridge rule on health-check terminations invokes
  a small Lambda function: if more than 30% of a group is replaced within five minutes, it
  suspends `ReplaceUnhealthy` and pages a human. Many instances failing at once means a shared
  cause, and replacing instances never fixes a shared cause.
- **Enable slow start** on the target group (120 seconds), so cold instances ramp up instead of
  receiving a full share (`A-03`).
- **Tune the thresholds** to interval 10 seconds and healthy threshold 2, taking 2 minutes 10
  seconds out of every replacement's time to useful capacity (`H-02`).

**The lesson:** the trigger lasted 38 seconds and the outage lasted 31 minutes — about fifty times
longer — and all of the difference came from one setting that let the distribution loop's
reversible decision drive the capacity loop's irreversible one.

---

## CS-2 · Three weeks of unexplained 502s from a rewritten service

**System:** Riverbend `recommendations-api` (EKS pods, IP targets on `rb-public-alb`).
**Date:** first noticed 2 September 2026; diagnosed 23 September 2026.
**Scenario IDs:** `C-01`, `O-01`, `C-07`.

### The setting

`recommendations-api` serves the "you might also like" panel: about **2,300 requests/second** at
peak and **270** overnight. In August it was rewritten from Java to Node.js. The ALB's idle timeout
was the default **60 seconds**. Node.js's HTTP server closes idle keep-alive connections after
**5 seconds** by default (`server.keepAliveTimeout`), and the rewrite did not change it.

### What people saw

A low, steady rate of HTTP 502 responses on that one target group — about **0.02% at peak**,
rising to about **0.3% overnight**. No deploys correlated with it, every target was healthy, and
the application's own error logs were empty. The panel degraded gracefully, so users mostly saw a
missing widget, but over a day it added up:

```
Average request rate     about 2,300 × (7,400 ÷ 18,000) ≈ 945 req/s  (same daily shape as the site)
Requests per day         945 × 86,400 ≈ 81.6 million
Blended 502 rate         ≈ 0.08% (low at peak, high overnight)
502s per day             81.6M × 0.0008 ≈ 65,000
```

### The timeline

```mermaid
gantt
    title CS-2 — from first 502 to fix
    dateFormat YYYY-MM-DD
    axisFormat %d %b
    section Symptom
    Low steady 502 rate on one target group  :crit, s1, 2026-09-02, 21d
    section Investigation
    Searching application logs, finding nothing :i1, 2026-09-02, 12d
    ALB idle timeout raised to 120 s, rate rises :i2, 2026-09-14, 5d
    Access-log query by target and timing       :i3, 2026-09-19, 3d
    section Fix
    keepAliveTimeout 65 s, headersTimeout 66 s  :milestone, f1, 2026-09-23, 0d
```

### The mechanism

The ALB keeps connections to each target open and reuses them for later requests — that reuse is
what keeps per-request cost low. The ALB will reuse a connection that has been idle for up to 60
seconds. The Node.js server closes any connection idle for 5 seconds. So for every connection that
sits idle between 5 and 60 seconds there is a race:

```mermaid
sequenceDiagram
    participant A as ALB node
    participant P as recommendations-api pod
    Note over A,P: connection idle for 5.0 s
    P->>A: FIN — server closes idle connection at its 5 s keep-alive timeout
    A->>P: GET /api/recommendations (sent before the FIN arrived)
    P-->>A: RST — the socket is already closing
    A-->>A: no response headers, target_processing_time = -1
    Note over A: ALB returns 502 to CloudFront — the app never saw the request
```

Two details explain the odd pattern of symptoms:

- **The rate rises at night** because idle connections are more common when traffic is low. At peak
  almost no connection sits idle for 5 seconds; at 04:00 many do.
- **The application logs are empty** because the application never received the request. The
  failure is entirely between the ALB and the kernel's socket.

The "fix" attempted on 14 September — raising the ALB idle timeout to 120 seconds on the theory
that "timeouts cause 502s" — made it worse: the race window became 5 to 120 seconds instead of 5
to 60, and the overnight rate rose to about 0.5%. Raising the outer timeout when the inner one is
the problem widens the gap that causes the race (`C-07` is the general form of this mistake).

### How it was confirmed

The breakthrough was reading the ALB's own fields instead of the application's logs. The ALB
records whether *it* generated the status or the target did (`O-01`):

```sql
SELECT elb_status_code, target_status_code,
       CASE WHEN target_processing_time = -1 THEN 'no response' ELSE 'responded' END AS timing,
       count(*) AS n
FROM alb_access_logs
WHERE day = '2026/09/19'
  AND target_group_arn LIKE '%targetgroup/recommendations-api/%'
  AND elb_status_code >= 500
GROUP BY 1, 2, 3 ORDER BY n DESC;
-- 502   -   no response   48,311     ← ALB-generated, target never answered
```

Then the hour-by-hour rate showed the inverse relationship with traffic, and a packet capture on one
pod showed the FIN-then-request ordering directly:

```bash
kubectl debug -n recommendations pod/recommendations-api-7d9f5c6b8-x2kqp -it \
  --image=nicolaka/netshoot -- tcpdump -nn -i eth0 'tcp port 8080 and (tcp[tcpflags] & (tcp-fin|tcp-rst) != 0)'
```

### Recovery and prevention

The fix is one line in the server, plus a second one Node.js requires:

```javascript
server.keepAliveTimeout = 65_000;  // longer than the ALB's 60 s idle timeout
server.headersTimeout   = 66_000;  // must exceed keepAliveTimeout in Node.js
```

The ALB idle timeout went back to 60 seconds. The 502 rate went to zero the same hour.

The lasting changes were about *finding* this class quickly, not just fixing this instance:

- Riverbend's service base images (Node.js, Go, Python, Java) now set the server keep-alive timeout
  to 65 seconds by default, and a conformance test in CI fails any service whose server closes idle
  connections in under 61 seconds.
- The standard 5xx dashboard splits `HTTPCode_ELB_5XX_Count` from `HTTPCode_Target_5XX_Count` per
  target group, so "the ALB generated this" is visible without a log query.

**The lesson:** a failure that the application cannot see will never be found in the application's
logs. Three weeks went into the wrong logs; the diagnosis took one query once someone read the
load balancer's own record of what happened.

---

## CS-3 · Every `checkout-api` deploy fails about a hundred orders

**System:** Riverbend `checkout-api` (EKS, IP targets, AWS Load Balancer Controller).
**Date:** recurring from spring 2026; fixed August 2026.
**Scenario IDs:** `I-01`, `I-02`, `C-03`, `C-06`.

### The setting

`checkout-api` runs **41 pods** at peak, each receiving 3,400 ÷ 41 ≈ **83 requests/second**. About
2% of its requests are order submissions (67 orders/second out of 3,400). It deployed with a
standard rolling update, `maxSurge: 25%`, `maxUnavailable: 0`, and the Go server called
`http.Server.Shutdown` as soon as it received `SIGTERM`. The target group had the default
deregistration delay of 300 seconds and no pod readiness gates.

### What people saw

A spike of 502s and a handful of 504s on `checkout-api` during every rollout, every time. At peak
a deploy cost roughly 5,000 failed requests, about 100 of them order submissions. The team had
started deploying only at night, which reduced the damage and also meant fixes shipped a day late.

### The timeline

```mermaid
gantt
    title CS-3 — one batch of a rolling update, seconds after the pod is told to stop
    dateFormat mm:ss
    axisFormat %M:%S
    section Kubernetes
    Pod deleted, endpoints updated, SIGTERM sent   :k1, 00:00, 1s
    Go server stops accepting connections          :crit, k2, 00:01, 1s
    section Load Balancer Controller
    Sees endpoint change, calls DeregisterTargets  :c1, 00:01, 3s
    section ALB nodes
    Still sending new requests to the pod          :crit, a1, 00:00, 6s
    Target draining, no new requests               :a2, 00:06, 5m
```

The two red bars overlap: from about second 1 to second 6 the ALB is still sending requests to a
pod that has already stopped listening.

### The mechanism

When Kubernetes deletes a pod, several things start *at the same moment* and finish in no
guaranteed order. The kubelet sends `SIGTERM` to the container; the endpoints controller removes
the pod from the Service's endpoints; the AWS Load Balancer Controller notices that change and calls
the ELB API to deregister the pod's IP; and then each ALB node has to learn of the deregistration
before it stops choosing that target. The application, meanwhile, had decided that `SIGTERM` meant
"stop now".

```mermaid
sequenceDiagram
    participant K as Kubernetes
    participant P as checkout-api pod
    participant C as LB Controller
    participant A as ALB node
    K->>P: SIGTERM
    K->>C: endpoints changed (watch event)
    P->>P: Shutdown() closes the listener at t=1 s
    A->>P: POST /api/orders (t=2 s)
    P-->>A: connection refused
    A-->>A: 502 to the client
    C->>A: DeregisterTargets (t=3–4 s)
    Note over A: nodes stop picking the target over the next few seconds
    A->>P: no new requests after about t=6 s
```

Work out the cost of one deploy at peak:

```
Window in which the ALB still routes to a stopped pod   ~1.5 s on average (0–5 s observed)
Requests per pod per second                             ~83
Requests lost per pod                                   83 × 1.5 ≈ 125
Pods replaced per deploy                                41
Requests lost per deploy                                41 × 125 ≈ 5,100
Of which order submissions (2%)                         ≈ 100
```

A second, smaller failure appeared once someone raised `maxSurge` to 100% to make a night deploy
faster: Kubernetes marked the new pods Ready as soon as their readiness probe passed, but the ALB
had not finished health-checking them (they were still in the `initial` state), so for about 40
seconds most of the target group was either `initial` or `draining`, and the ALB returned 503s
(`I-02`).

### How it was confirmed

The access logs, bucketed by second around a deploy, showed the 502s arriving only at targets that
had just been deleted:

```sql
SELECT date_trunc('second', from_iso8601_timestamp(time)) AS second,
       target_ip, elb_status_code, count(*) AS n
FROM alb_access_logs
WHERE day = '2026/07/28'
  AND target_group_arn LIKE '%targetgroup/checkout-api/%'
  AND elb_status_code IN (502, 503, 504)
GROUP BY 1, 2, 3 ORDER BY 1;
```

Matching those target IPs against `kubectl get events -n checkout --field-selector reason=Killing`
and the controller's log lines (`"deregistering targets"`) showed the two-to-four-second gap between
`SIGTERM` and deregistration on every pod.

### Recovery and prevention

The fix is an *ordering*, and every piece of it is needed:

```yaml
# Namespace label: the controller injects readiness gates into new pods
#   kubectl label namespace checkout elbv2.k8s.aws/pod-readiness-gate-inject=enabled
spec:
  terminationGracePeriodSeconds: 45          # > preStop (15) + drain (≤ 25)
  containers:
    - name: checkout-api
      lifecycle:
        preStop:
          sleep:
            seconds: 15                      # native sleep action, Kubernetes 1.30+
---
# Target group attribute, set through the Ingress annotation
alb.ingress.kubernetes.io/target-group-attributes: deregistration_delay.timeout_seconds=30
```

```mermaid
sequenceDiagram
    participant K as Kubernetes
    participant P as checkout-api pod
    participant C as LB Controller
    participant A as ALB
    K->>P: preStop sleep 15 s (process keeps serving)
    K->>C: endpoints changed
    C->>A: DeregisterTargets (t=3 s)
    A->>A: stop new requests by about t=6 s, drain existing
    Note over P: t=15 s preStop ends, SIGTERM delivered
    P->>P: Shutdown() waits for in-flight requests (up to 25 s)
    P-->>K: exits cleanly before the 45 s grace period
```

- The **`preStop` sleep** keeps the process serving for 15 seconds after deletion, which covers the
  deregistration-propagation window with room to spare (`I-01`).
- **Graceful shutdown** after `SIGTERM` finishes in-flight requests instead of dropping them
  (`C-03`).
- **`terminationGracePeriodSeconds` of 45** is longer than the sleep plus the drain, so the kubelet
  never kills the process mid-request.
- **Pod readiness gates** keep a new pod out of "Ready" until the ALB itself reports it healthy, so
  a rollout cannot outrun registration (`I-02`).
- **Deregistration delay of 30 seconds** instead of 300: `checkout-api` requests finish in well under
  a second, so five minutes of draining only slowed every deploy and every scale-in (`C-06`).

Deploy-time errors went to zero, and Riverbend went back to deploying `checkout-api` during the day.

**The lesson:** the error was not in any one component. Each did exactly what it was designed to
do; the defect was that nothing enforced the order in which they did it.

---

## CS-4 · The autoscaler that broke its own database

**System:** Riverbend `checkout-api` and `orders-db`.
**Date:** Friday 28 November 2025 (Black Friday), 19:40 US Eastern.
**Scenario IDs:** `F-03`, `F-02`, `P-01`, `K-08`.

### The setting

From doc 01: `checkout-api` scales between 12 and **60** pods; each pod opens a pool of **12**
connections to `orders-db`, whose writer allows **600**. Four other services hold writer connections
too: `orders-worker` (30), `order-history-api` (24), `reporting-sync` (20) and `refunds-api` (16) —
about 90 in all, the figure doc 16 uses for `F-03`.

The HPA scaled on in-flight requests per pod (target 40), with CPU at 80% as a backstop.

### What people saw

At 19:40 checkout latency rose from 280 ms to over 1.1 seconds. Within six minutes the HPA had
taken `checkout-api` from 41 to 60 pods, and checkout got *worse*, not better: 18 of the new pods
were in `CrashLoopBackOff`, and at 19:52 `orders-worker` — a different service — began failing to
process orders because it could not reconnect to the database after a routine restart.

### The timeline

```mermaid
gantt
    title CS-4 — Black Friday, US Eastern
    dateFormat HH:mm
    axisFormat %H:%M
    section Trigger
    Payment provider latency 180 ms to 1.6 s   :crit, t1, 19:40, 38m
    section Capacity loop
    HPA scales 41 to 60 on in-flight requests  :h1, 19:41, 6m
    Pods 43 to 60 fail to get DB connections   :crit, h2, 19:45, 30m
    section Collateral
    orders-worker cannot reconnect             :crit, o1, 19:52, 22m
    section Recovery
    maxReplicas cut to 42, PSP timeout lowered :milestone, r1, 20:08, 0m
    Order backlog drained                      :r2, 20:14, 25m
```

### The mechanism

The payment provider slowed down. By Little's law — the number of requests in progress equals the
arrival rate times the time each takes — in-flight requests per pod rose in proportion:

```
Before   83 req/s per pod × 0.30 s = 25 in flight   (target 40: no action)
After    83 req/s per pod × 1.10 s = 91 in flight
HPA      desired = ceil(41 × 91 ÷ 40) = ceil(93.3) = 94 → capped at maxReplicas 60
```

That was the first mistake: the HPA was measuring a symptom of a *downstream* bottleneck and adding
capacity to a tier that was not short of it (`F-02`, and `P-01` in its general form — scaling on a
signal that is not your own bottleneck). Sixty pods calling a slow payment provider are not faster
than forty-one; they are more concurrent calls to a provider that was already struggling, and its
429 responses triggered retries that kept latency high.

The second mistake was latent in the configuration from the day `maxReplicas` was set:

```
Writer max_connections                         600
Four other services                           −  90
Available for checkout-api                     510
Pods that fit                                  510 ÷ 12 = 42.5 → 42
Pods the HPA was allowed to run                60
Pods that could not get a connection           60 − 42 = 18
```

```mermaid
flowchart TD
    A["Payment provider slows\n180 ms to 1.6 s"] --> B["checkout-api requests take longer\nin-flight per pod 25 to 91"]
    B --> C["HPA: desired 94, capped at 60"]
    C --> D["19 new pods each open\n12 DB connections"]
    D --> E{"Total writer connections\nvs 600 limit"}
    E -->|"pods 1 to 42 fit"| F["Serve normally"]
    E -->|"pods 43 to 60"| G["Pool init fails,\nCrashLoopBackOff"]
    G --> H["Restarting pods retry\nconnections in a loop"]
    E -->|"limit reached"| I["orders-worker restart\ncannot reconnect"]
    I --> J["Orders stop being processed"]
    C --> K["More concurrent calls to the\nslow provider, more 429s, retries"]
    K --> B
```

The loop on the right — more pods, more calls, more retries, more latency, more pods — is the
retry-storm coupling. The branch at the bottom is the one that hurt most: by consuming every
remaining connection, `checkout-api`'s autoscaler took down a service it had nothing to do with.

### How it was confirmed

```sql
-- On the writer: who holds the connections?
SELECT usename, application_name, state, count(*)
FROM pg_stat_activity
GROUP BY 1, 2, 3 ORDER BY 4 DESC;
--  checkout_app  checkout-api   idle     532
--  checkout_app  checkout-api   active     8
--  orders_app    orders-worker  —          0   ← its 30 were released by the restart and taken
--                                                 by crash-looping checkout pods: 510 + 30 = 540
```

```bash
kubectl get hpa checkout-api -n checkout
# NAME           REFERENCE                 TARGETS   MINPODS   MAXPODS   REPLICAS
# checkout-api   Deployment/checkout-api   91/40     12        60        60
kubectl logs -n checkout deploy/checkout-api --since=10m | grep -c 'too many clients already'
```

`DatabaseConnections` on the writer in CloudWatch sat flat at its ceiling from 19:46 onwards — a
flat line at a limit is the signature of exhaustion, not of load.

### Recovery

1. **Cap the autoscaler at what the database can serve.** `maxReplicas` was patched to 42 at 20:08 —
   the 510 connections left after the other services' 90, at 12 per pod — and the 18 crash-looping
   pods were removed. That freed the connections `orders-worker` needed.
2. **Bound the slow dependency.** The payment-provider client timeout was cut from 10 seconds to 2,
   with at most one retry, which reduced in-flight requests and stopped the retry amplification.
3. **Drain the order backlog** once `orders-worker` reconnected, which took 25 minutes.

### Prevention

- **`maxReplicas` is derived, not chosen.** Riverbend's platform now computes it per service from
  the database connection budget: `floor((max_connections − reserved − other clients) ÷ pool size)`.
  The HPA's real limit is the smallest of its own `maxReplicas`, the node capacity, and every
  downstream budget (`K-08`).
- **RDS Proxy in front of `orders-db`** for `checkout-api`, so pod count and database connections
  are no longer the same number. (Proxy has its own trade-offs — transactions and session state
  can pin connections — and those were reviewed before the change.)
- **Alarm on connections, not just CPU:** `DatabaseConnections > 80%` of the limit pages the on-call
  engineer for `orders-db`, whoever is consuming them.
- **Scale on the service's own bottleneck.** The HPA now scales `checkout-api` on its arrival rate
  — requests per second per pod, which does not rise when a dependency slows down — with CPU as a
  backstop, and treats rising in-flight requests at a flat arrival rate as a downstream problem to
  alert on, not to scale on (`P-01`, `F-02`).

**The lesson:** an autoscaler with a `maxReplicas` larger than its downstream can serve is a
configuration that is permitted to cause an outage, and it will do so on the busiest day of the
year, because that is the day the slow dependency appears.

---

## CS-5 · A gray zone, a zonal shift, and an HPA that saw nothing wrong

**System:** Riverbend `rb-public-alb`, `checkout-api`, `catalog-search`; zone `use1-az4`.
**Date:** Wednesday 18 November 2026, 20:22 US Eastern (01:22 UTC on 19 November).
**Scenario IDs:** `Z-01`, `Z-02`, `Q-01`, `H-03`, `F-03`, `K-06`.

### The setting

At peak `checkout-api` ran **41 pods** spread evenly by a topology spread constraint
(`maxSkew: 1`, `whenUnsatisfiable: DoNotSchedule`): 14 in `use1-az1`, 14 in `use1-az2`, 13 in
`use1-az4`. Its HPA target is 70% — the "efficient" sizing. `catalog-search` ran 27 instances, 9
per zone, at 44% — the zone-survival sizing. `rb-public-alb` has cross-zone load balancing on, and
zonal shift had been enabled on it months earlier.

[`Q-01`](15-capacity-planning-headroom-quotas-and-spot.md) in doc 15 describes the outcome when a
zone's pods *disappear*. This incident is the less obvious version, where they stay.

### What people saw

At 20:22 the target 5xx rate on `rb-public-alb` rose from 0.05% to 1.4% and p99 from 180 ms to 900
ms. Every target was healthy. At 20:41, a few minutes after the zonal shift that was meant to fix
it, checkout got much worse: p99 above 2 seconds and about 4% of checkouts failing.

### The timeline

```mermaid
gantt
    title CS-5 — 18 November 2026, US Eastern
    dateFormat HH:mm
    axisFormat %H:%M
    section Zone
    Packet loss in use1-az4, checks pass       :crit, z1, 20:22, 46m
    section Response
    Per-zone access-log query finds use1-az4   :r1, 20:30, 10m
    Zonal shift away from use1-az4             :milestone, m1, 20:41, 0m
    section checkout-api
    27 active pods at 105%, HPA sees 83 avg    :crit, c1, 20:41, 14m
    minReplicas raised to 56                   :milestone, m2, 20:55, 0m
    New pods 51 to 56 cannot get DB connections :c2, 20:57, 13m
    section End
    AWS reports zone recovered                 :milestone, m3, 21:08, 0m
    Shift ended after per-zone check           :milestone, m4, 21:25, 0m
```

### The mechanism

**Stage 1 — a gray failure the health checks could not see (`Z-01`, `H-03`).** The network in
`use1-az4` was dropping about 3% of packets between instances and the EBS volumes behind some of
them. Real requests that hit an affected target sometimes stalled. Health probes — one tiny request
every 10 seconds from each ALB node, needing several failures in a row — almost always passed. With
cross-zone balancing on, every ALB node sent a third of its traffic to targets in `use1-az4`, so the
problem showed up on every entry point at once.

**Stage 2 — the shift, and a tier without headroom (`Z-02`, `Q-01`).** At 20:41 the on-call
engineer started a zonal shift. On an ALB with cross-zone on, that stops traffic to targets in the
shifted-away zone and removes that zone's IP addresses from DNS. Each tier now ran on two zones:

```
catalog-search   18 instances × 380 = 6,840 req/s capacity for 4,560 → 66.7%   fine
checkout-api     27 pods × 120 = 3,240 req/s capacity for 3,400       → 104.9% saturated
```

**Stage 3 — the HPA could not see the saturation.** This is the part nobody expected. The 13 pods
in `use1-az4` were still running and still passing their Kubernetes readiness probes; they were
simply receiving no traffic. The HPA averages its metric over all Ready pods:

```
Active pods (az1, az2)     27 pods, 3,400 ÷ 27 = 126 req/s each   (150% of the 84 target)
Idle pods (az4)            13 pods (one had been evicted earlier),  ~0 req/s each
HPA's view                 3,400 ÷ 40 Ready pods ≈ 85 req/s average
HPA decision               desired = ceil(40 × 85 ÷ 84) = ceil(40.5) = 41 → effectively no change
```

The idle pods in the drained zone pulled the average down to the target, so the autoscaler
concluded that everything was fine while two thirds of the fleet ran at 150% of target.

```mermaid
flowchart TD
    A["Gray failure in use1-az4\nhealth checks still pass"] --> B["Zonal shift away from use1-az4"]
    B --> C["ALB sends nothing to az4 targets"]
    C --> D["27 pods in az1 and az2\nat 126 req/s, 105% of capacity"]
    C --> E["13 pods in az4\nReady, idle, ~0 req/s"]
    D --> F["HPA averages over all Ready pods"]
    E --> F
    F --> G["Average about 85 vs target 84\nno scale-out"]
    G --> H["Saturation persists"]
    H --> I["On-call raises minReplicas to 56"]
    I --> J["Topology spread forces even zones\nso a third of new pods land in az4, idle"]
    I --> K["56 pods x 12 connections = 672\nwriter limit 600"]
    K --> L["Newest pods cannot connect"]
```

**Stage 4 — the manual fix hit two more couplings.** Raising `minReplicas` to 56 produced 15 new
pods, but the topology spread constraint required an even distribution across zones, so five of
them were placed in `use1-az4`, where they received no traffic (`K-06`). The ten that landed in the
healthy zones helped — 37 active pods at 92 req/s each brought latency down — but 56 pods × 12
connections = 672, more than the writer's 600, and the last pods to start could not open their pools
(`F-03`, the same coupling as CS-4).

### How it was confirmed

The per-zone query (from doc 06 and doc 17) found the zone:

```sql
SELECT CASE WHEN contains('10.40.0.0/19',  CAST(target_ip AS IPADDRESS)) THEN 'use1-az1'
            WHEN contains('10.40.32.0/19', CAST(target_ip AS IPADDRESS)) THEN 'use1-az2'
            WHEN contains('10.40.64.0/19', CAST(target_ip AS IPADDRESS)) THEN 'use1-az4'
       END AS az,
       count(*) AS requests,
       approx_percentile(target_processing_time, 0.99) AS p99_s,
       sum(CASE WHEN target_status_code LIKE '5%' THEN 1 ELSE 0 END) * 100.0 / count(*) AS pct_5xx
FROM alb_access_logs
WHERE day = '2026/11/19'
  AND from_iso8601_timestamp(time) >= timestamp '2026-11-19 01:20:00 UTC'
  AND target_processing_time >= 0 AND target_ip <> '-'
GROUP BY 1 ORDER BY p99_s DESC;
-- use1-az4   p99 2.9 s   4.1% 5xx
-- use1-az1   p99 0.19 s  0.04%
-- use1-az2   p99 0.18 s  0.05%
```

The HPA's blindness was confirmed by comparing its view with per-pod load:

```bash
kubectl get hpa checkout-api -n checkout -o jsonpath='{.status.currentMetrics[0].pods.current.averageValue}'
# 85
# Per-zone pod counts against the ALB's per-AZ request counts showed the split directly:
kubectl get pods -n checkout -l app=checkout-api \
  -o custom-columns=NODE:.spec.nodeName --no-headers \
  | xargs -I{} kubectl get node {} -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}' \
  | sort | uniq -c
```

### Recovery

- **The shift itself was right**, and it was started with an expiry so it could not be forgotten:

  ```bash
  aws arc-zonal-shift start-zonal-shift \
    --resource-identifier arn:aws:elasticloadbalancing:us-east-1:418272790011:loadbalancer/app/rb-public-alb/50dc6c495c0c9188 \
    --away-from use1-az4 --expires-in 2h \
    --comment "INC-4471 gray failure in use1-az4"
  ```

- **`minReplicas` was set to 50, not 56**, once the connection arithmetic was done: 50 × 12 = 600
  was still too many with other clients, so `orders-worker` was briefly scaled down to make room
  — an uncomfortable trade made deliberately.
- **The shift was ended at 21:25**, 17 minutes after AWS reported recovery, only after the per-zone
  query showed `use1-az4`'s error rate back at baseline.

### Prevention

- **`checkout-api` is now sized for zone loss during the evening peak.** A scheduled action raises
  `minReplicas` to 62 from 18:30 to 22:30, which keeps two zones' worth of pods under 70% if the
  third is shifted away: `3,400 ÷ (0.70 × 120) = 41` active pods needed in two zones → `41 × 3/2 =
  61.5 → 62`. The database budget was rebuilt around RDS Proxy first, so 62 pods no longer means
  744 writer connections.
- **The zonal-shift runbook includes the HPA problem.** During a shift, the HPA's average includes
  idle pods, so the runbook sets `minReplicas` explicitly from the active-pod arithmetic instead of
  trusting the autoscaler.
- **Zonal autoshift practice runs** were enabled for `rb-public-alb` with an outcome alarm on
  `checkout-api` p99. The first practice run reproduced the saturation on a quiet afternoon, which
  is when you want to find it.

**The lesson:** a zonal shift moves load; it does not create capacity. Before you shift, you must
know each tier's utilisation on the remaining zones — and you must know that autoscalers averaging
over pods in the drained zone will not tell you.

---

## CS-6 · The rollback that made the incident worse

**System:** Riverbend `catalog-search` (EC2 Auto Scaling group).
**Date:** Tuesday 9 June 2026, from 20:04 US Eastern (00:04 UTC on 10 June).
**Scenario IDs:** `E-02`, `F-04`, `A-03`, `E-01`, `E-04`.

### The setting

In the afternoon, launch template version **v44** of `catalog-search` was rolled out with an
instance refresh. It reduced the JVM heap from 40 GB to 28 GB to make room for a new off-heap cache.
At the day's low traffic, nothing looked wrong. The group still used the refresh preferences of the
time: `MinHealthyPercentage` **90**, no maximum healthy percentage, `InstanceWarmup` **300**
seconds, automatic rollback **on**, with the alarm `catalog-search-p99-latency` (threshold 250 ms)
as the rollback trigger. Slow start was not enabled on the target group, and the ASG used ELB
health checks with a 300-second grace period.

### What people saw

As the evening ramp arrived, garbage-collection pauses grew with allocation rate. By 20:04 search p99
was **340 ms** (normally about 110 ms) and the latency alarm fired. That was the original incident:
search slower, but working. What followed made it considerably worse, and the worst of it — p99
around **900 ms** with a steady trickle of failed searches — lasted until 21:40.

### The timeline

```mermaid
gantt
    title CS-6 — 9 June 2026, US Eastern
    dateFormat HH:mm
    axisFormat %H:%M
    section Original problem
    v44 GC pauses at peak, p99 340 ms          :o1, 20:00, 100m
    section Rollback attempt 1
    Refresh to v43, alarm-gated rollback on    :r1, 20:12, 7m
    Alarm re-fires, refresh rolls back to v44  :crit, r2, 20:19, 25m
    section Rollback attempt 2
    Refresh to v43, 2 at a time, no alarms     :r3, 20:34, 46m
    Cold v43 instances fail health, replaced   :crit, r4, 20:47, 33m
    section Recovery
    Cancel refresh, desired 36, slow start     :milestone, m1, 21:20, 0m
    p99 back to 130 ms                         :milestone, m2, 21:40, 0m
    Refresh to v43 off-peak, 100 and 110 pct   :f1, 23:30, 90m
```

### The mechanism

**Attempt 1 — a rollback gated on an alarm that was already failing.** At 20:12, the latency alarm
briefly returned to `OK` (it was flapping around its threshold), and the on-call engineer started an
instance refresh back to v43 with the team's standard preferences. The refresh replaced its first
two instances. At 20:19 the latency alarm went back into `ALARM` — because of the original v44
problem, which the refresh had not yet had any chance to improve — and the refresh treated that as
*its own* failure and **automatically rolled back to v44**. The two v43 instances, still loading
their index, were replaced with fresh v44 instances. Net effect: four cold launches and two
instances' worth of capacity missing for about 25 minutes, for no change at all.

**Attempt 2 — a refresh that removed warm capacity at peak.** At 20:34 the refresh was restarted
without the alarm. With a minimum healthy percentage of 90%:

```
Instances that must stay healthy    27 × 0.90 = 24.3 → 25
Replaced at a time                  27 − 25 = 2
Time per batch                      ~12 min 45 s to useful + 300 s warmup ≈ 18 min
Batches for 27 instances            27 ÷ 2 = 13.5 → 14
Duration of the refresh             14 × 18 min ≈ 4 hours 12 minutes — the whole evening peak
```

**The cold-start cascade (`F-04`).** Each new v43 instance came into service with no slow start,
so the round-robin target group immediately gave it a full share — about 4,560 ÷ 27 ≈ 169 requests
per second — while its JIT compiler and caches were still cold. For its first few minutes a cold
instance could serve perhaps 120 requests per second, so its queue grew, its `/health` (5-second
timeout) began timing out, and the ALB marked it unhealthy. Because the grace period had started at
*launch*, it had already expired by the time the instance began serving, so the ASG replaced the
instance — with another cold one (`E-01`).

```mermaid
stateDiagram-v2
    [*] --> Launched: refresh launches v43
    Launched --> Warming: boot, JVM, index load (about 10 min)
    Warming --> InServiceCold: ALB admits after health checks
    InServiceCold --> Overloaded: full 1/27 share at once, no slow start
    Overloaded --> Unhealthy: /health times out twice
    Unhealthy --> Terminated: ASG HealthCheckType ELB, grace already expired
    Terminated --> Launched: replacement launched, cycle repeats
    InServiceCold --> InServiceWarm: survives first 3 min
    InServiceWarm --> [*]
```

Read the loop on the left: Launched → Warming → InServiceCold → Overloaded → Unhealthy →
Terminated → Launched. About a third of the v43 instances went around it at least once. The refresh
could not make progress, and the fleet spent the evening one or two warm instances short with a
rotating set of cold ones serving slow responses.

The cruel part is that the original problem — GC pauses from a smaller heap at peak allocation
rates — had a cheap mitigation that needed no new instances to be warm: **more instances**, which
lowers the allocation rate per instance.

### How it was confirmed

```bash
# The refresh history shows attempt 1's automatic rollback and its cause
aws autoscaling describe-instance-refreshes --auto-scaling-group-name catalog-search-prod \
  --query 'InstanceRefreshes[].[StartTime,Status,StatusReason,PercentageComplete]' --output text
# 2026-06-10T00:12:07Z  RollbackSuccessful  ... alarm catalog-search-p99-latency in ALARM ...
# 2026-06-10T00:34:40Z  Cancelled           ...

# The activity history shows instances launched by the refresh being terminated for health
aws autoscaling describe-scaling-activities --auto-scaling-group-name catalog-search-prod \
  --max-items 60 --query 'Activities[].[StartTime,Cause]' --output text | grep -c 'health check failure'
```

The access logs showed the cold-instance effect directly — new targets had a far higher p99 in
their first minutes than the warm fleet:

```sql
SELECT target_ip,
       min(from_iso8601_timestamp(time))                   AS first_request,
       approx_percentile(target_processing_time, 0.99)     AS p99_s,
       count(*)                                            AS requests
FROM alb_access_logs
WHERE day = '2026/06/10'
  AND target_group_arn LIKE '%targetgroup/catalog-search/%'
  AND target_processing_time >= 0
GROUP BY target_ip ORDER BY first_request DESC LIMIT 12;
```

### Recovery

At 21:20 the incident commander changed the approach from "roll back the code" to "mitigate with
capacity, then roll back off-peak":

```bash
aws autoscaling cancel-instance-refresh --auto-scaling-group-name catalog-search-prod
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_ARN" \
  --attributes Key=slow_start.duration_seconds,Value=180
aws autoscaling set-desired-capacity --auto-scaling-group-name catalog-search-prod \
  --desired-capacity 36
```

Nine more instances lowered each instance's load from 169 to about 4,560 ÷ 34 ≈ 134 requests per
second (34 serving while two were still warming), which brought GC pauses under control on the v44
instances; slow start let the new ones ramp up over three minutes instead of failing. p99 was back to
130 ms at 21:40. The v43 refresh ran at 23:30, at low traffic.

### Prevention

- **No instance refreshes at peak.** A pipeline check refuses to start a refresh between 18:00 and
  22:00 Eastern (`E-02`; doc 11 describes the current preferences).
- **Launch before terminating.** Refreshes now use `MinHealthyPercentage: 100` with
  `MaxHealthyPercentage: 110`, so capacity never dips below desired while replacing.
- **Rollback alarms must be able to tell the refresh's effect apart from the original problem.**
  The rule now is: never gate a corrective refresh on the alarm that describes the incident it is
  correcting. Gate it on new-instance health and on 5xx from new targets.
- **Slow start is on** for `catalog-search` (it uses round robin, so slow start is available — it is
  not with least outstanding requests or weighted random) (`A-03`).
- **The heap change itself** was caught by a new pre-production soak test at peak allocation rates,
  because a change that only fails under peak load passes every daytime check (`E-04` is the general
  form of a bad launch template version that every scale-out inherits).

**The lesson:** a rollback is a deployment, with all of a deployment's risks, performed at the worst
possible time. During an incident, first ask whether capacity mitigates the problem; roll back the
code when the fleet can afford to be cold.

---

## CS-7 · Gateline's first big onsale on the obvious design

**System:** Gateline (before the waiting room).
**Date:** Friday 14 March 2025, onsale at 10:00 US Eastern.
**Scenario IDs:** `A-01`, `P-01`, `Q-04`, `C-02`.

### The setting

For its first very large event, Gateline used the design that works for a daily curve: CloudFront
in front of `gl-onsale-alb`, `seat-service` on ECS Fargate behind it with target tracking on CPU at
60% (minimum 56 tasks, maximum 400), and DynamoDB on-demand. There was no waiting room, no LCU
reservation, and no scheduled scaling. The onsale time had been published two weeks earlier.

### What people saw

At 10:00:00, traffic went from about 5,000 to about 500,000 requests per second within ten seconds.
For the first six minutes, around 70% of connection attempts either timed out or received a 503
from the load balancer. Seat-selection pages that did load took 8–20 seconds. Gateline paused the
sale at 10:12. The event sold out much later than planned, and a disproportionate share of early
tickets went to automated clients, which retry harder than people do.

### The timeline

```mermaid
timeline
    title CS-7 — 14 March 2025, minutes after the 10.00 onsale
    T-1 min : 5,000 req/s, ALB sized for baseline, 56 tasks
    T+0 : 500,000 req/s within 10 s
        : 80,000 new TLS connections per second
    T+1 min : connection timeouts and ELB 503s
            : retries add load
    T+3 min : CPU target-tracking alarm fires
            : tasks start launching
    T+6 min : ALB has grown, task count 190
    T+12 min : sale paused, static holding page at CloudFront
```

### The mechanism

Every layer was reactive, and every reactive layer was slower than the step:

```
New connections needed at the ALB      ~400,000 browsers × 2 TLS connections ÷ 10 s = 80,000/s
LCU for new connections alone          80,000 ÷ 25 = 3,200 LCU
ALB capacity at 09:59                  sized by AWS for ~5,000 req/s, a small fraction of that
ALB scale-up rate                      not published by AWS; observed here: minutes, not seconds
seat-service needed                    500,000 req/s ÷ 150 per task = 3,333 tasks at 100%
seat-service available at T+0          56 tasks; maximum allowed 400
```

```mermaid
flowchart TD
    A["500,000 req/s in 10 s"] --> B["ALB sized for 5,000 req/s"]
    B --> C["Connection timeouts and ELB 503s"]
    C --> D["Browsers and bots retry"]
    D --> A
    B --> E["Requests that get through\nhit 56 tasks"]
    E --> F["CPU alarm after about 3 min\n1-minute metrics, 3 datapoints"]
    F --> G["Tasks launch, about 1 min each"]
    G --> H["Max 400 tasks\nstill under 15% of demand"]
    E --> I["Slow responses past client timeouts"]
    I --> D
```

Two loops in the diagram feed back to the top. Failed connections retry, so demand *rose* while
capacity grew. And the slow responses that did get through exceeded clients' own timeouts, so the
work was wasted and retried as well (`C-02` is the server-side form of this).

The structural mistake was planning to *scale into* a known event (`Q-04`): every layer's recovery
depended on adding capacity during the very minutes when the event's value was concentrated. And the
metric was wrong for the shape — CPU on a fleet that is not yet receiving the load because the load
balancer in front of it is refusing connections says nothing useful (`P-01`).

### How it was confirmed

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name HTTPCode_ELB_5XX_Count \
  --dimensions Name=LoadBalancer,Value=app/gl-onsale-alb/9f1e0c3a7b2d4e65 \
  --start-time 2025-03-14T13:55:00Z --end-time 2025-03-14T14:20:00Z \
  --period 60 --statistics Sum --output text
# Same command with RejectedConnectionCount, NewConnectionCount and ConsumedLCUs
```

ECS showed the task count's slow climb (`RunningTaskCount` in Container Insights), and the ALB's
access logs showed the 503s with no target chosen (`target:port` of `-`), which is how you know the
load balancer — not the service — generated them.

### Recovery

There was no in-event recovery that preserved the onsale. Pausing at 10:12 and serving a static
"you are in line" page from CloudFront (a cached object at the edge, which CloudFront could serve at
that rate) let the ALB and the tasks catch up. That improvised page was the first version of the
waiting room.

### Prevention

This incident produced Gateline's design in doc 01, layer by layer:

- **A waiting room at the edge** turns 500,000 requests per second into an admission rate Gateline
  chooses (250 users per second → about 14,000 requests per second at the ALB). This is the one
  change that makes the rest feasible.
- **An LCU reservation** on `gl-onsale-alb`, requested at least a day ahead and confirmed active by
  T−1 hour (`A-01`):

  ```bash
  aws elbv2 modify-capacity-reservation --load-balancer-arn "$LB_ARN" \
    --minimum-load-balancer-capacity CapacityUnits=1200
  aws elbv2 describe-capacity-reservation --load-balancer-arn "$LB_ARN"
  ```

- **Scheduled scaling** for `seat-service` to 180 tasks at T−30 minutes, so the fleet is warm before
  the first admitted user arrives.
- **Every other layer prepared explicitly** — DynamoDB warm throughput, Lambda concurrency, quotas
  — which CS-8 shows is harder than it sounds.

**The lesson:** nothing reactive follows a 100× step in ten seconds, including the parts AWS runs.
A known step function is a scheduling problem, and the engineering is in the schedule.

---

## CS-8 · Gateline's second onsale: the bottleneck moves down the stack

**System:** Gateline (first waiting-room design).
**Date:** Friday 20 June 2025, onsale at 10:00 US Eastern.
**Scenario IDs:** `S-01`, `S-04`, `S-03`, `P-09`.

### The setting

Three months later, Gateline had a waiting room, an LCU reservation on the ALB, and a scheduled
action for `seat-service`. But the first waiting-room design validated the admission token in a
**Lambda function on every request** — CloudFront forwarded every `/event/*` request, uncached, to a
function URL that checked the token and either returned the waiting page or proxied the request
onward. The account's Lambda concurrency quota had been raised to 12,000. The seat-hold logic wrote
a heartbeat to DynamoDB `seat-inventory` every 2.5 seconds for each user holding seats. The table's
highest sustained write rate, from ordinary weeks, was about 6,000 writes per second.

### What people saw

For the first minute and a half, about half of all requests — including users who were merely
waiting — received errors. When that cleared, a second wave began: users who had been admitted and
had picked seats got "could not hold your seats, please try again" for about 14 minutes.

### The timeline

```mermaid
gantt
    title CS-8 — 20 June 2025, minutes after the 10.00 onsale
    dateFormat mm:ss
    axisFormat %M:%S
    section Edge validation
    Lambda ramps 1,000 per 10 s toward 10,000  :crit, l1, 00:00, 100s
    section Seat holds
    Writes jump to 18,000 per second           :d0, 01:40, 1s
    DynamoDB throttles beyond 2x previous peak :crit, d1, 01:40, 14m
    section Recovery
    Heartbeat interval raised to 10 s          :milestone, m1, 09:00, 0s
    Throttling stops                           :milestone, m2, 15:40, 0s
```

### The mechanism

**First bottleneck — the Lambda scaling ramp (`S-01`).** Doc 01 derives it:

```
Requests needing validation       500,000 req/s
Validation time                   ~20 ms
Concurrency needed                500,000 × 0.020 = 10,000
Per-function scaling              +1,000 execution environments every 10 seconds
Time to reach 10,000              100 seconds
```

During the ramp, the share of requests that could be served rose from 10% to 100% in steps of 10%,
so on average:

```
Average share served in the first 100 s   (10% + 20% + … + 100%) ÷ 10 = 55%
Throttled in the first 100 s              500,000 × 100 s × 45% ≈ 22.5 million requests
```

Throttled users retried, which raised demand above 500,000 per second and lengthened the ramp's
effect. The function also consumed most of the account's concurrency during the onsale, which
throttled an unrelated payment-callback function sharing the account (`S-03`).

**Second bottleneck — DynamoDB beyond twice its previous peak (`S-04`).** Once validation caught
up, admitted users reached `seat-service`, and seat-hold heartbeats began:

```
Users holding seats at once      ~45,000
Heartbeat every 2.5 s            45,000 ÷ 2.5 = 18,000 writes/s
Table's previous sustained peak  ~6,000 writes/s
On-demand absorbs instantly      up to 2 × previous peak = 12,000 writes/s
Excess                           18,000 − 12,000 = 6,000 writes/s throttled until DynamoDB adapted
```

```mermaid
flowchart LR
    U["500,000 req/s"] --> CF["CloudFront"]
    CF --> L["Lambda token check\nramps 1,000 per 10 s"]
    L -->|"first 100 s: 45% throttled"| X1["Errors to waiting users"]
    L -->|"after 100 s"| S["seat-service\n180 tasks, ready"]
    S --> D["DynamoDB seat-inventory\nprevious peak 6,000 writes/s"]
    D -->|"above 12,000 writes/s"| X2["Seat holds throttled\nfor about 14 min"]
```

Fixing the first bottleneck did not end the incident; it *released* the load onto the second. This
is common when a system has never run at the target rate end to end: each layer's limit only becomes
visible when the layer above it stops protecting it.

A near miss completed the picture: the scheduled action that raised `seat-service` to 180 tasks had
been written in UTC with a fixed offset during winter, and would have fired an hour late after the
daylight-saving change. Someone noticed it in the pre-onsale check (`P-09`).

### How it was confirmed

```bash
aws cloudwatch get-metric-statistics --namespace AWS/Lambda --metric-name Throttles \
  --dimensions Name=FunctionName,Value=gate-validate \
  --start-time 2025-06-20T13:58:00Z --end-time 2025-06-20T14:05:00Z \
  --period 10 --statistics Sum --output text
# ConcurrentExecutions with the same dimensions shows the staircase: 1,000, 2,000, ... 10,000

aws cloudwatch get-metric-statistics --namespace AWS/DynamoDB --metric-name WriteThrottleEvents \
  --dimensions Name=TableName,Value=seat-inventory \
  --start-time 2025-06-20T14:00:00Z --end-time 2025-06-20T14:20:00Z \
  --period 60 --statistics Sum --output text
```

### Recovery

The Lambda ramp could not be shortened mid-event; it ended on its own at about T+100 seconds. For
DynamoDB, the on-call engineer raised the seat-hold heartbeat interval from 2.5 to 10 seconds with a
feature flag at T+9 minutes, cutting writes to 45,000 ÷ 10 = 4,500 per second, which was below the
throttling level; throttling stopped as the change reached every task.

### Prevention

- **Token validation moved to CloudFront Functions**, which run at the edge without a
  per-function concurrency ramp of this kind. Lambda now only mints tokens, at about 250 per second
  and 13 concurrent executions.
- **Warm throughput set the day before.** `seat-inventory` is pre-warmed above the expected onsale
  rate (pre-warming is charged; leaving it in place is not, but the charge for raising it recurs
  per event):

  ```bash
  aws dynamodb update-table --table-name seat-inventory \
    --warm-throughput ReadUnitsPerSecond=60000,WriteUnitsPerSecond=25000
  ```

- **Heartbeats every 10 seconds** permanently — the hold logic tolerated it, and it cut the write
  rate by three quarters.
- **Separate accounts for unrelated functions**, or reserved concurrency for the critical ones, so
  one event's function cannot consume the account's concurrency (`S-03`).
- **Scheduled actions carry a time zone** (`--timezone "America/New_York"`) rather than a UTC
  offset, and the onsale checklist confirms each one's next run time.
- **A full-rate rehearsal** against a staging copy of the stack, a week before every large onsale,
  because the only way to find the layer that has never seen the rate is to send it the rate.

**The lesson:** when a system has never run at its target rate end to end, expect its limits to
appear one at a time, each hidden behind the one above it. Preparation means checking every layer,
including the ones nobody thinks of as "scaling".

---

## CS-9 · Lantern scales out and nothing moves; then the fix costs $97,000 a month

**System:** Lantern log ingest (NLB `lantern-ingest`, collector fleet).
**Date:** April 2026.
**Scenario IDs:** `N-04`, `N-01`, `Z-03`, `M-02`.

### The setting

Lantern ingests **10 TB per hour** from **12,000 agents** — 4,000 in each of three zones. Each agent
holds one long-lived TCP connection to the collector fleet through an NLB. Cross-zone balancing was
**off**, the NLB default, and each agent connected to its own zone's NLB address. The fleet had 24
collectors, 8 per zone, each carrying about 10,000 ÷ 24 ≈ 417 GB per hour at about 70% CPU. A new
tenant was due to add about 20% more volume.

### What people saw

The platform team scaled the collectors from 24 to 36 ahead of the new tenant. Six hours later the
12 new collectors were still nearly idle and the original 24 were at 92% CPU and starting to apply
backpressure; agents were buffering to local disk. Separately, per-zone load was uneven: the
scale-out had landed 14 collectors in one zone, 10 in another and 12 in the third.

### The timeline

```mermaid
gantt
    title CS-9 — April 2026
    dateFormat YYYY-MM-DD
    axisFormat %d %b
    section Scale-out
    24 to 36 collectors, new ones idle           :crit, s1, 2026-04-06, 2d
    section The fix
    Cross-zone turned on, load evens out          :f1, 2026-04-08, 37d
    section Cost
    Inter-AZ data charges accrue                  :crit, c1, 2026-04-08, 37d
    Bill review finds the new line                :milestone, b1, 2026-05-15, 0d
    section Real fix
    Agent connection max age, per-zone scaling, cross-zone off :r1, 2026-05-15, 7d
```

### The mechanism

**Scaling did nothing (`N-04`).** An NLB balances *connections*, not requests or bytes: it picks a
target once, when a connection opens, using a hash of the connection's addresses and ports, and
every byte on that connection goes to that target until the connection closes. Lantern's agents
connect once and stay connected for days. So after the scale-out, the 12,000 existing connections
stayed exactly where they were, and new collectors received only the trickle of connections from
agents that happened to restart.

**One zone hot (`N-01`).** With cross-zone off, each NLB node sends only to targets in its own zone.
Each zone carried its own 4,000 agents, but the zones now had different numbers of collectors, so the
load per collector differed by zone even after the connections eventually spread out:

```
Zone with 10 collectors     4,000 agents ÷ 10 = 400 agents per collector
Zone with 12 collectors     4,000 ÷ 12 ≈ 333
Zone with 14 collectors     4,000 ÷ 14 ≈ 286
Hottest vs coolest          400 ÷ 286 = 1.4× the load
```

**The fix that became a cost (`Z-03`, `M-02`).** An engineer turned cross-zone balancing on, which
evened the per-collector load across zones. It also meant that, with collectors spread across three
zones, about two thirds of all bytes now went to a collector in a different zone from the NLB node
that received them, and on an NLB that traffic is charged:

```
Bytes per hour            10,000 GB
Crossing a zone           × 2/3 = 6,667 GB per hour
Price                     $0.01 out + $0.01 in = $0.02 per GB
Per hour                  6,667 × $0.02 = $133.33
Per month                 $133.33 × 730 ≈ $97,300
For comparison            the NLB's own NLCU charge: 10,000 × $0.006 × 730 ≈ $43,800
```

```mermaid
flowchart TB
    subgraph AZ1["use1-az1 — 4,000 agents"]
        N1["NLB node"]
        C1["14 collectors"]
    end
    subgraph AZ2["use1-az2 — 4,000 agents"]
        N2["NLB node"]
        C2["10 collectors"]
    end
    subgraph AZ4["use1-az4 — 4,000 agents"]
        N4["NLB node"]
        C4["12 collectors"]
    end
    N1 -->|"cross-zone off:\nsame zone only"| C1
    N2 --> C2
    N4 --> C4
    N1 -.->|"cross-zone on:\n2/3 of bytes cross a zone\n$0.02 per GB"| C2
    N1 -.-> C4
    N2 -.-> C1
    N4 -.-> C1
```

The solid arrows are the free, in-zone paths; the dashed arrows appeared when cross-zone was turned
on, and each of them is billed per gigabyte. The fix traded a 1.4× load imbalance — a capacity
problem worth perhaps two collectors — for a recurring charge larger than the load balancer itself.

### How it was confirmed

Connection counts on each collector showed the new ones nearly empty:

```bash
# on each collector, established connections on the ingest port
ss -Htn state established '( sport = :6514 )' | wc -l
# original collectors: ~500 each; new collectors: 3 to 11 each
```

The cost appeared in the Cost and Usage data as a daily step on the day cross-zone was enabled:

```bash
aws ce get-cost-and-usage --time-period Start=2026-04-01,End=2026-05-15 --granularity DAILY \
  --metrics UnblendedCost \
  --filter '{"Dimensions":{"Key":"USAGE_TYPE","Values":["USE1-DataTransfer-Regional-Bytes"]}}'
```

### Recovery and prevention

The real fix addressed connection lifetime and per-zone capacity, after which cross-zone could be
turned off again:

- **Agents reconnect on a schedule.** Each agent closes and reopens its connection every 30
  minutes, with ±5 minutes of random jitter so they do not all reconnect together. After any
  scale-out, connections redistribute within about 30 minutes. The cost is trivial: 12,000 ÷ 1,800
  seconds ≈ 7 new connections per second.
- **Collectors scale per zone**, from each zone's own bytes processed, so every zone carries its own
  agents on its own collectors.
- **Cross-zone off again**, removing the $97,300 a month.
- **A cost alarm** on `DataTransfer-Regional-Bytes` per account, because this charge appears weeks
  after the change that causes it.

**The lesson:** L4 load balancing distributes connections, so scaling a fleet behind it changes
nothing until connections end. And before turning on cross-zone balancing on an NLB, multiply your
bytes per hour by two thirds and by two cents.

---

## CS-10 · Waypoint's deploy disconnects 90,000 drivers at once

**System:** Waypoint `ws-gateway` (WebSockets through ALBs) and `session-service`.
**Date:** February 2026, during a weekday evening deploy.
**Scenario IDs:** `C-04`, `C-03`, `F-02`.

### The setting

Waypoint's driver and rider apps hold about **900,000 WebSocket connections** through its ALBs, to
**300 `ws-gateway` pods** — about 3,000 connections each. Every new connection is authenticated by
`session-service`, which validates a token and loads the user's session; it normally handles about
**1,500 validations per second** with capacity for about **8,000**. `ws-gateway` deployed in batches
of 10% of pods, and on shutdown each pod closed all its connections immediately. The apps
reconnected **one second** after a disconnect and retried every second on failure.

### What people saw

During the deploy, `NewConnectionCount` on the ALB spiked with each batch, `session-service` latency
went from 20 ms to several seconds, and a growing share of drivers saw "reconnecting…" for one to
four minutes. Some drivers missed trip offers. Each batch was worse than the one before.

### The timeline

```mermaid
gantt
    title CS-10 — one deploy, minutes after the first batch
    dateFormat mm:ss
    axisFormat %M:%S
    section ws-gateway deploy
    Batch 1, 30 pods close 90,000 connections   :crit, b1, 00:00, 5s
    Batch 2 starts on readiness                 :crit, b2, 02:00, 5s
    Batch 3                                     :crit, b3, 04:00, 5s
    Rollout paused                              :milestone, p1, 05:30, 0s
    section session-service
    Reconnect burst, validations far over capacity :crit, s1, 00:01, 8m
    HPA adds pods, about 2 min to help          :s2, 00:30, 3m
    section Recovery
    Retry-after with jitter enabled at the gateway :milestone, r1, 07:00, 0s
    Reconnections settle                        :milestone, r2, 10:00, 0s
```

### The mechanism

A WebSocket is one long HTTP request. The ALB balances it exactly once, when it opens; after that,
every message goes to the same pod for as long as the connection lives. So a pod shutting down is
not "a few in-flight requests to drain" — it is 3,000 users who must reconnect, and a batch of 30 pods
is 90,000 users at once.

```
Connections closed per batch       30 pods × 3,000 = 90,000
Apps reconnect after               1 s, all at about the same moment
Validations requested              90,000 in roughly 2–3 seconds ≈ 30,000–45,000 per second
session-service capacity           ~8,000 per second
Shortfall                          most reconnects time out, and the apps retry every second
```

```mermaid
flowchart TD
    A["Batch of 30 pods stops\ncloses 90,000 connections at once"] --> B["90,000 apps reconnect\nafter exactly 1 s"]
    B --> C["ALB: 30,000+ new TLS\nconnections per second"]
    B --> D["session-service:\n30,000-45,000 validations/s\ncapacity 8,000/s"]
    D --> E["Validations time out"]
    E --> F["Apps retry every 1 s,\nno backoff, no jitter"]
    F --> D
    D --> G["HPA scales session-service\nhelps after about 2 min"]
    H["Rollout continues:\nnew pods pass readiness"] --> A
```

Two loops kept the incident going. The retry loop on the right kept `session-service` saturated
even after the first burst passed, because apps that failed retried at the same one-second cadence
as everyone else — a retry storm, with the autoscaler adding capacity to a service whose demand was
being manufactured by retries (`F-02`). And the rollout loop on the left kept adding new bursts,
because the new `ws-gateway` pods passed their readiness checks within seconds; nothing in the
rollout waited for the *previous* batch's users to finish reconnecting.

For the ALB, the burst was also expensive: tens of thousands of new TLS connections per second
against a load balancer whose capacity had grown to suit 900,000 *existing* connections
(300 LCU of active connections), not a sudden flood of new ones.

### How it was confirmed

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name NewConnectionCount \
  --dimensions Name=LoadBalancer,Value=app/wp-ws-alb-use1/3b7e2a9c41f05d86 \
  --start-time 2026-02-10T01:00:00Z --end-time 2026-02-10T01:20:00Z \
  --period 60 --statistics Sum --output text
```

The spikes aligned to the second with the rollout's batches (`kubectl rollout history` and the
Deployment's events), and `session-service`'s own metrics showed the retry pattern: validation
attempts per unique user rising from 1 to 4–6 during the incident.

### Recovery

1. **Pause the rollout** (`kubectl rollout pause deploy/ws-gateway -n realtime`) to stop new bursts.
2. **Tell clients when to come back.** `ws-gateway` had a feature flag to answer reconnects during
   overload with a "retry after N seconds" message, N random between 5 and 60. Turning it on spread
   the remaining reconnects over about a minute.
3. **Raise `session-service` capacity** manually before resuming the rollout an hour later, in
   smaller batches.

### Prevention

- **Servers drain deliberately.** On shutdown, a `ws-gateway` pod now closes its connections
  gradually across its 120-second drain window — about 3,000 ÷ 120 = 25 per second per pod — each
  with a close message telling the app to reconnect, so the load balancer sends it to another pod.
  For a 30-pod batch that is 750 reconnects per second instead of 90,000 at once (`C-03`, `C-04`).
- **Clients reconnect with jitter and backoff**: a random delay of 0–30 seconds on the first attempt,
  doubling after each failure. This shipped in an app release, which took weeks to reach most
  drivers — the server-side drain was what protected the meantime.
- **Rollouts are paced by reconnection, not readiness**: smaller batches, `minReadySeconds`, and a
  pause between batches long enough for the previous batch's users to settle.
- **`session-service` is sized for reconnect bursts**, with a cache of recently validated tokens so
  a reconnect within a few minutes is cheap.

**The lesson:** for long-lived connections, every scale-in and every deploy is a mass reconnection
event. The capacity that matters is the capacity to absorb reconnects, and the only safe way to
provide it is to make the reconnects arrive spread out.

---

## What the ten cases have in common

Lay the ten side by side and four patterns repeat.

```mermaid
flowchart TD
    P1["1. The capacity loop acted on a signal\nmeant for the distribution loop\nCS-1, CS-6"] --> L["Most of the duration"]
    P2["2. An autoscaler with no knowledge of\na downstream limit\nCS-4, CS-5, CS-8"] --> L
    P3["3. Connections that do not move\nwhen the fleet changes\nCS-9, CS-10"] --> L
    P4["4. A step or a shift larger than\nany reactive loop\nCS-5, CS-7"] --> L
    L --> F["Fix the coupling,\nnot only the trigger"]
```

1. **The capacity loop acted on a signal meant for the distribution loop.** In CS-1 a health check
   meant to steer traffic triggered terminations; in CS-6 a latency alarm meant to describe the
   incident triggered an automatic rollback. In both, a reversible signal drove an irreversible
   action.
2. **Autoscalers did not know about the limits beneath them.** `maxReplicas` above the database's
   connection budget (CS-4, CS-5), an HPA averaging over pods that received no traffic (CS-5), a
   table that could only double instantly (CS-8). Each autoscaler worked exactly as configured.
3. **Connections did not move when the fleet changed.** Scaling out did nothing for Lantern until
   connections ended (CS-9); scaling in or deploying created a reconnect storm for Waypoint (CS-10).
4. **The event was larger than any reactive loop.** A 100× onsale (CS-7) and a third of capacity
   removed by a zonal shift (CS-5) both needed capacity that existed beforehand.

## What to take away

1. Incidents are chains: a trigger, something that makes it last, and often a fix that makes it
   worse. Name each link by scenario ID, and prevent each link separately.
2. **A check that can trigger termination must only fail for faults that termination fixes.** CS-1
   turned a 38-second failover into a 31-minute outage because it did not.
3. Read the load balancer's own record first. `elb_status_code`, `target_status_code` and the
   timing fields diagnosed CS-2 in one query after three weeks of reading application logs.
4. Graceful shutdown on Kubernetes is an *ordering* — `preStop` sleep, deregistration, drain,
   `SIGTERM`, grace period — and every piece is needed (CS-3).
5. `maxReplicas` must be derived from every downstream budget. An autoscaler allowed to exceed its
   database's connections will do so on the busiest day (CS-4).
6. A zonal shift moves load; it does not create capacity. Know each tier's utilisation on two zones,
   and expect autoscalers to average over the drained zone's idle pods (CS-5).
7. During an incident, mitigate with capacity before rolling back code, and never gate a corrective
   rollout on the alarm that describes the incident (CS-6).
8. For a known step function, every layer — load balancer, tasks, functions, tables — is prepared on
   a schedule, and a full-rate rehearsal finds the layer nobody thought of (CS-7, CS-8).
9. Long-lived connections must be made to end — on a schedule, with jitter, and gradually on
   shutdown — or scaling and deploying will not do what you expect (CS-9, CS-10).
10. Before turning on NLB cross-zone balancing, multiply bytes per hour by two thirds and by $0.02 per
    gigabyte (CS-9).
