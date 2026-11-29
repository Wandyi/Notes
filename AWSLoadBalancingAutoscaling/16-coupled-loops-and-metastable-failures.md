# Coupled Loops and Metastable Failures — When the Load Balancer and the Autoscaler Make Each Other Worse

Every doc so far has examined one mechanism at a time: how an ALB decides a target is healthy, how an
Auto Scaling group replaces an instance, how target tracking decides to add capacity, how the HPA and
Karpenter add pods and nodes. Each of those mechanisms is reasonable on its own. In production they all
act on **the same fleet at the same time**, and none of them knows what the others are doing.

That is where the worst incidents in this collection come from. Not from a load balancer failing, and
not from an autoscaler failing, but from two correct mechanisms reacting to each other. The pattern
recurs often enough that it deserves its own vocabulary, and an interviewer at staff level is usually
probing for exactly this: *do you see the system as a set of components, or as a set of interacting
control loops?*

The thesis of this doc, stated once and then worked through ten times:

> **Load balancing and autoscaling are control loops that share one signal — health — and coupled loops
> oscillate or spiral.** Decide which loop may act on which signal. The load balancer's health check asks
> "can this target serve right now?"; the replacement check asks "is this instance broken beyond
> repair?"; the autoscaler asks "is *this* tier short of capacity?". They are different questions, and
> most of the failures below happen because they were wired to the same answer.

You will also see a second idea that explains why these failures last so long: **the loops that remove
capacity are fast and the loops that add it are slow.** An ALB can take a target out of rotation in 20
to 60 seconds. An ASG can terminate an instance a minute later. Getting `catalog-search` capacity back
takes 12 minutes 45 seconds by default (doc 01). Any failure that triggers removal gets the fast half of
that asymmetry immediately and pays for the slow half afterwards.

## What a control loop is, in plain terms

A **control loop** measures something, compares it with a goal, and acts to reduce the difference. A
home thermostat is one: it measures temperature (the **sensor**), compares it with the setting (the
**decision**), and turns the heating on or off (the **actuator**). Two properties of any loop matter for
everything below:

- **Dead time** is the delay between acting and seeing the effect. Turn the heating on and the room takes
minutes to warm. A loop that acts again before the effect of its last action is visible will overshoot.
- **The sign of the feedback.** In **negative feedback**, the action reduces the thing that caused it:
the room warms, so the thermostat turns the heating off. Negative feedback settles. In **positive
feedback**, the action increases the thing that caused it: a microphone picks up its own speaker,
amplifies it, and picks up the louder sound. Positive feedback grows until something saturates.

Autoscaling is designed as negative feedback: more load per instance → add instances → less load per
instance. Every scenario in this doc is a case where a second loop turns that into positive feedback.

## The five loops acting on Riverbend's fleet

Take `catalog-search` and `checkout-api` and list every automated mechanism that can change how much
capacity is serving traffic:

```mermaid
flowchart TD
    FLEET(["Serving capacity:\ncatalog-search instances,\ncheckout-api pods"])
    L1["1. LB target health\nALB health checks\nremove from or return to routing"] <--> FLEET
    L2["2. Replacement\nASG health checks, kubelet liveness\nterminate and recreate"] <--> FLEET
    L3["3. Capacity autoscaling\ntarget tracking, HPA, Karpenter\nadd or remove capacity"] <--> FLEET
    L4["4. Client retries\nbrowsers, apps, upstream services\nmultiply offered load"] <--> FLEET
    L5["5. Maintenance controllers\ninstance refresh, AZ rebalance,\nconsolidation, rollouts"] <--> FLEET
    L1 -.->|"fewer targets = more load each"| L3
    L2 -.->|"terminations look like lost capacity"| L3
    L4 -.->|"retries look like demand"| L3
    L3 -.->|"new targets are cold"| L1
```

The dotted arrows are the couplings. Each one is a path by which one loop's action becomes another
loop's input. Here is how fast each loop moves at Riverbend, separately for taking capacity away and
giving it back:

| Loop | Removes serving capacity in | Restores serving capacity in |
|---|---|---|
| ALB target health (default 30 s × 2 unhealthy, × 5 healthy) | ~60 s | ~150 s after the target recovers |
| ALB target health (Riverbend's tuned 10 s × 2) | ~20 s | ~20 s |
| ASG replacement with ELB health checks | ~1–2 min after the target turns unhealthy | 12 min 45 s (`catalog-search` default) |
| Target tracking scale-in / scale-out | ~15 min of low load to scale in | 4 min to decide + launch and warm-up |
| HPA (Riverbend behaviour) | 10 min window, then 10% per minute | ~2–3 min (doc 13) |
| Client retries | — | adds load in milliseconds |

Draw the removal and restoration of `catalog-search` capacity on one time axis and the asymmetry is
plain:

```mermaid
gantt
    title catalog-search: losing capacity vs getting it back, default settings
    dateFormat mm:ss
    axisFormat %M:%S
    section Removal
    ALB marks target unhealthy      :r1, 00:00, 60s
    ASG terminates instance         :r2, after r1, 60s
    section Restoration
    Replacement launch to running   :a1, after r2, 45s
    Boot and JVM start              :a2, after a1, 90s
    Index load and warm-up          :a3, after a2, 4m
    ALB healthy threshold 5 x 30 s  :a4, after a3, 150s
```

Two minutes to remove; nearly nine more to restore after the replacement is launched. A loop that
removes capacity on a mistaken signal is therefore never cheap, even if the mistake is corrected
quickly: the correction runs at the speed of the slow loop.

## Positive feedback and the metastable state

The term for the worst outcome comes from a 2021 paper, *Metastable Failures in Distributed Systems*
(Bronson, Aghayev, Charapko and Zhu, HotOS). A system is in a **metastable failure** when it is stuck in a
bad state that **persists after the trigger is removed**, because some feedback loop keeps it there.

The paper's sequence of states fits every scenario in this doc:

```mermaid
stateDiagram-v2
    [*] --> Stable
    Stable --> Vulnerable: load rises, headroom shrinks, efficiency looks great
    Vulnerable --> Stable: load falls
    Vulnerable --> Metastable: trigger - a slow DB, an AZ loss, a burst
    Metastable --> Metastable: sustaining loop - retries, replacement, cold capacity
    Metastable --> Recovering: strong action - shed load, freeze removal loops
    Recovering --> Stable: capacity restored, traffic re-admitted gradually
    note right of Metastable
        removing the trigger
        does not end this state
    end note
```

- **Stable**: plenty of headroom; a trigger causes a brief blip.
- **Vulnerable**: the same system running closer to its limits — usually because it is efficient. A
trigger now starts a loop.
- **Metastable**: the trigger has gone, but the loop keeps the system down. Retries keep the load high,
replacements keep capacity cold, a scaled-in fleet keeps every pod overloaded.
- **Recovering**: something breaks the loop from outside — usually reducing offered load, freezing the
loops that remove capacity, or both.

The practical meaning: **when an incident does not end after its cause is fixed, look for the loop.**
MicroservicesPOF's [doc 04](../MicroservicesPOF/04-cascading-and-metastable-failures.md) covers retry
and autoscaler loops in general (its own scenarios MicroservicesPOF `F-03` and MicroservicesPOF `F-08`,
which are different from this collection's `F-03` and `F-08`); this doc is about the loops specific to
AWS load balancers and scaling.

## The rule: who may act on which signal

Most coupled-loop failures disappear if each loop acts only on the signal that answers *its* question.
These are the signals available about a target, from the most local to the most global:

1. **Liveness** — is the process alive and able to make progress? A crashed process, a deadlock, a

   full local disk. Local and persistent: it will not fix itself.
2. **Readiness** — can this target serve a request well *right now*? Warmed up, not draining, not

   locally overloaded. Local and often temporary.
3. **Dependency health** — is a database or downstream service this target calls working? Remote, and

   shared by every target.
4. **Saturation of this tier** — CPU, in-flight requests, requests per target. Says whether *this tier*

   is short of capacity.
5. **Zonal anomaly** — is one Availability Zone worse than the others?
6. **Edge error rate and latency** — what users experience.

And these are the actors. The solid arrows are the only connections Riverbend allows; the dotted ones are
the couplings this doc's scenarios come from.

```mermaid
flowchart LR
    subgraph SIG["Signals"]
        S1["Liveness\nlocal, persistent"]
        S2["Readiness\nlocal, temporary"]
        S3["Dependency health\nremote, shared"]
        S4["Saturation of this tier"]
        S5["Zonal anomaly"]
        S6["Edge errors and latency"]
    end
    subgraph ACT["Actors"]
        A1["Replacement\nASG health, liveness probe"]
        A2["LB routing\ntarget health"]
        A3["Autoscaler\ntarget tracking, HPA"]
        A4["Shedding and degradation\nbreakers, fixed-response rules"]
        A5["Zonal shift\nARC, human"]
        A6["Humans\nincident response"]
    end
    S1 --> A1
    S2 --> A2
    S4 --> A3
    S3 --> A4
    S4 --> A4
    S5 --> A5
    S6 --> A6
    S3 -.->|"never: F-01"| A1
    S3 -.->|"never: H-01"| A2
    S6 -.->|"never: F-02, F-05"| A3
```

In words:

- **Replacement acts on liveness only.** Terminating an instance is the most expensive action any loop
can take (12 min 45 s to undo for `catalog-search`), so it is reserved for the one signal that proves
the instance cannot recover by itself. A failing dependency proves nothing about the instance.
- **LB routing acts on readiness only.** And because the ALB and NLB **fail open** when every target is
unhealthy (doc 05), a readiness check that includes a shared dependency degrades into "route to
everyone" at the moment it matters.
- **The autoscaler acts on saturation of its own tier.** Not on error rate, and not on saturation that is
really waiting on a slow dependency — `F-02` shows why.
- **Dependency failure is handled by shedding and degradation**: circuit breakers, retry budgets,
serving stale data, ALB fixed-response rules for non-essential paths. None of the three capacity
loops can fix it, and all three can make it worse.

The AWS Builders' Library article
[Implementing health checks](https://aws.amazon.com/builders-library/implementing-health-checks/)
makes the same separation and is worth reading before an interview.

## The failure catalogue

### F-01 · Health-check death spiral

**What you see.** A four-minute brownout of `catalog-db` at 20:10 turns into a 23-minute search outage.
Search requests do not even use `catalog-db` — they are served from each instance's local index. The
ASG's activity history shows all 27 instances terminated within two minutes, then repeated launches.

**Mechanism.** `catalog-search` had one health endpoint, `/health`, which checked the index was loaded
*and* ran `SELECT 1` against `catalog-db`. The ALB target group and the ASG both used it: the ALB for
routing, and the ASG through `HealthCheckType: ELB` for replacement. Follow the loop:

```mermaid
flowchart TD
    T["Trigger: report query saturates catalog-db\nresponses take 8 s"] --> H["/health SELECT 1 exceeds\nthe 5 s check timeout"]
    H --> U["All 27 targets unhealthy\nafter 2 failed checks"]
    U --> FO["ALB fails open:\nroutes to all 27 anyway\nsearch keeps working"]
    U --> R["ASG with ELB health:\nreplace all 27"]
    R --> Z["Targets deregistered:\nzero serving capacity\nALB returns 503"]
    Z --> N["27 replacements boot together"]
    N --> W["Each runs warm-up queries\nagainst catalog-db\n27 x 2,000 queries"]
    W --> T2["catalog-db saturated again"]
    T2 --> H
```

The ALB did the right thing: when every target fails its check, it fails open and routes to all of them,
because a check that fails everywhere is more likely to be wrong than every target is to be broken. The
ASG has no such rule. It took 27 "unhealthy" reports at face value and replaced the fleet. The
replacements then recreated the trigger, because their warm-up queries — 27 × 2,000 = 54,000 queries in
about two minutes — saturated the database that had just recovered.

The timeline, in minutes after 20:10:

```mermaid
gantt
    title F-01 catalog-search death spiral
    dateFormat HH:mm
    axisFormat %H:%M
    section Trigger
    catalog-db saturated by report query   :t1, 20:10, 4m
    section Load balancer
    Health checks failing, ALB fails open  :l1, 20:11, 1m
    No registered targets, 503s            :l2, 20:12, 9m
    section Auto Scaling group
    ASG terminates all 27                  :g1, 20:11, 2m
    Replacements boot and load index       :g2, 20:12, 9m
    Warm-up re-saturates catalog-db        :g3, 20:19, 12m
    section Responders
    Suspend ReplaceUnhealthy               :h1, 20:31, 1m
    Health path changed to /ready          :h2, 20:32, 3m
```

The arithmetic of the damage: the trigger lasted 4 minutes and, left alone, would have caused **no
user-visible search failure at all**, because the ALB failed open and search does not need
`catalog-db`. The replacement loop converted it into 23 minutes of failed search (20:12–20:35).

And one detail that would have made it endless: the group's health check grace period was 900 seconds,
long enough for a replacement to boot, load its index and pass a healthy check. With the console's
common 300-second value, each replacement would have been judged unhealthy before it could ever become
healthy, and replaced again (doc 11, `E-01`).

**Confirm it.**

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name catalog-search-prod \
  --max-items 60 --query 'Activities[].[StartTime,Description,Cause]' --output text \
  | grep -i "unhealthy\|ELB health"
aws elbv2 describe-target-health --target-group-arn "$TG_SEARCH" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
```

Many terminations citing "an ELB health check" within a minute or two, while the database's metrics
show the brownout, is the signature.

**Recover.** Stop the loop first, then fix the endpoint:

```bash
aws autoscaling suspend-processes --auto-scaling-group-name catalog-search-prod \
  --scaling-processes ReplaceUnhealthy AZRebalance
aws elbv2 modify-target-group --target-group-arn "$TG_SEARCH" --health-check-path /ready
```

Remember to resume the processes afterwards (`E-06` is the failure where nobody does).

**Prevent.** Three endpoints for three questions: `/live` (process alive, local disk writable — used by
the ASG, or use `HealthCheckType: EC2`), `/ready` (index loaded, not draining, local queue not full —
used by the ALB), and dependency checks as **alarms**, never as health checks. Bound how much capacity
replacement may remove at once (an instance maintenance policy with a minimum healthy percentage, or a
small automation that suspends `ReplaceUnhealthy` when more than a third of the group is unhealthy at
the same time — confirm in a game day that whichever you use actually holds). Add random jitter to
warm-up so replacements do not hit shared dependencies in step.

### F-02 · A retry storm makes the autoscaler scale the wrong tier

**What you see.** `inventory-db` develops lock contention at 19:40. Within two minutes `checkout-api`
has scaled from 41 to its maximum of 60 pods, `inventory-api` latency is worse than before the scale-out,
and new `checkout-api` pods fail with database connection errors.

**Mechanism.** `checkout-api` scales on CPU and on in-flight requests per pod (target 12, from Little's
law: 84 req/s × 0.14 s mean latency). When `inventory-api` slows from 40 ms to 900 ms, checkout requests
spend longer waiting, so in-flight requests rise without any increase in demand:

```
Normal:   in-flight per pod = 84 req/s × 0.14 s  ≈ 12
Now:      each checkout waits ~0.9 s on inventory, ~20% time out at 1.5 s and retry
          mean latency ≈ 2.2 s
          in-flight per pod = 84 × 2.2 ≈ 185

HPA:      ratio = 185 / 12 = 15.4
          desired = ceil(41 × 15.4) = 632 → clamped to maxReplicas 60
          allowed in one 15 s period: max(100%, 8 pods) → 41 + 41 → clamped to 60 at once
```

The HPA read "work in progress is up 15×" as "this tier needs 15× the capacity". But checkout pods
were not short of anything — they were waiting. Adding 19 pods added 19 more sets of callers to
`inventory-api` and 19 × 12 = 228 more connections to `orders-db`. Meanwhile, retries at two layers
multiplied the offered load on inventory:

```
Mobile app:     up to 3 attempts per checkout
checkout-api:   up to 3 attempts per inventory call
Worst case on inventory-api: 3 × 3 = 9 calls per user action
```

```mermaid
flowchart TD
    D["inventory-db lock contention"] --> S["inventory-api slow:\n40 ms to 900 ms"]
    S --> W["checkout-api requests wait\nin-flight per pod 12 to 185"]
    S --> RT["timeouts trigger retries\nat app and checkout layers"]
    W --> HPA["HPA reads 15x saturation\nscales 41 to 60 pods"]
    RT --> MORE["more concurrent calls\nto inventory-api"]
    HPA --> MORE
    HPA --> CONN["19 more pods x 12\norders-db connections"]
    MORE --> D
    CONN --> F3["orders-db connection ceiling:\nsee F-03"]
```

**Confirm it.** The autoscaled tier's own resources are idle while its in-flight count is high:

```promql
# checkout-api: in-flight up, CPU per in-flight request down
sum(http_inflight_requests{app="checkout-api"}) / sum(rate(container_cpu_usage_seconds_total{container="checkout-api"}[1m]))
# downstream latency, which is where the time went
histogram_quantile(0.99, sum by (le) (rate(http_client_request_duration_seconds_bucket{app="checkout-api",peer="inventory-api"}[1m])))
```

**Recover.** Cap the HPA where it is (`kubectl patch hpa checkout-api -n checkout --type merge -p '{"spec":{"maxReplicas":45}}'`), open the circuit breaker on inventory calls or switch checkout to its
degraded mode (reserve stock asynchronously), and turn off client retries through the feature flag.

**Prevent.** Retry budgets — retries limited to a fixed share of requests, for example 10% — and retries
at one layer only. Scale on a signal that measures this tier's own work: time spent queued *before* the
handler, or CPU, rather than total in-flight time that includes waiting on others. Tie `maxReplicas` to
the downstream budgets it can exhaust (`F-03`).

### F-03 · Scaling the stateless tier into the database connection limit

**What you see.** At an unusually high evening peak, or during `F-02`, new `checkout-api` pods never
become ready. Their logs say `FATAL: sorry, too many clients already`. Then `order-history-api` and
`refunds-api`, which share `orders-db`, start failing too, and the outage spreads beyond checkout.

**Mechanism.** Each `checkout-api` pod holds a pool of 12 connections to `orders-db`, whose
`max_connections` is 600. The HPA's `maxReplicas` of 60 was chosen for cost, not for the database:

```
Peak today                      41 pods × 12 = 492 connections
HPA maximum                     60 pods × 12 = 720 connections   > 600
Other services on orders-db     ~90 connections (order-history, refunds, reporting)
Budget actually left for checkout  600 − 90 = 510 → 510 ÷ 12 = 42.5 → 42 pods
```

```mermaid
xychart-beta
    title "checkout-api pods vs orders-db connections"
    x-axis "checkout-api pods" [12, 20, 30, 41, 42, 50, 60]
    y-axis "connections" 0 --> 800
    bar [144, 240, 360, 492, 504, 600, 720]
    line [600, 600, 600, 600, 600, 600, 600]
    line [510, 510, 510, 510, 510, 510, 510]
```

The bars are `checkout-api`'s connections at each pod count; the upper line is `max_connections`; the
lower line is what is left after the other services. The normal peak of 41 pods sits just 18 connections
below the budget. **The real** `maxReplicas` **of this service is 42, not 60**, and nobody had written that
down. Anything that pushes the HPA past 42 — 10% more traffic than forecast, the `F-02` loop, an AZ loss
that demands more pods in the survivors (`Q-01`) — ++turns a capacity response into a database outage.++
This is also why doc 15 could not simply lower `checkout-api`'s target to survive AZ loss: 62 pods
would need 744 connections.

**Confirm it.**

```sql
-- on orders-db
SELECT usename, application_name, count(*) FROM pg_stat_activity GROUP BY 1, 2 ORDER BY 3 DESC;
SHOW max_connections;
```

**Recover.** Lower `maxReplicas` to 42 immediately so the HPA stops creating pods that cannot connect,
and shed non-essential traffic until load fits.

**Prevent.** Give every database a **connection budget per client** and derive pool size and
`maxReplicas` from it: `pool per pod × maxReplicas ≤ budget`. Put RDS Proxy in front of `orders-db` so
pods share a smaller number of real connections (check for session pinning, which defeats the
multiplexing). Alarm on `DatabaseConnections` at 80% of `max_connections`.

### F-04 · Cold-start cascade — new capacity fails, is removed, and is replaced

**What you see.** During the evening ramp, target tracking adds six `catalog-search` instances. They
register, briefly serve, become unhealthy, and are replaced. The ASG keeps launching; the fleet never
grows; the existing instances carry rising load.

**Mechanism.** A new `catalog-search` JVM has loaded its index but its just-in-time compiler has not yet
optimised the hot paths, so for its first few minutes it serves about 120 req/s at acceptable latency
rather than 380. The target group uses round robin with **no slow start** (doc 03, `A-03`), so each new
instance immediately receives its full share — about 170 req/s. Its queue grows; the health check
request waits in the same queue as user requests and exceeds its 5-second timeout (doc 05, `H-04`); after
two failures the target is unhealthy; the ASG replaces it after the grace period; the replacement is
just as cold. Each turn of the loop moves the load back onto the warm instances, which raises
`ALBRequestCountPerTarget`, which makes target tracking launch more cold instances.

**Confirm it.** In the ALB access logs, new targets show a burst of high `target_processing_time`
starting at their registration time; the ASG activity history shows instances terminated within
minutes of launch with "ELB health check" as the cause.

**Recover.** Turn on slow start (round robin only) so new targets ramp from a small share; temporarily
raise the health check timeout; suspend `ReplaceUnhealthy` for the duration of the ramp.

**Prevent.** Slow start of 180 seconds on the target group; warm-up traffic before registration (a
launch lifecycle hook that runs recorded queries against the local process, doc 11); serve health
checks on a separate thread pool or port so they measure readiness, not queue length; and set the
ASG's default instance warm-up so booting instances do not distort the scaling metric (doc 12).

### F-05 · Scale-in during an incident because fast errors look like low load

**What you see.** Riverbend's payment provider has an outage from 20:05 to 20:35. When it recovers,
checkout fails *worse* than during the outage for several minutes, because `checkout-api` is down to 12
pods.

**Mechanism.** During the outage the payment circuit breaker is open, and `checkout-api` answers each
request with a fast 503 in about 3 ms. Demand has not changed — 3,400 req/s are still arriving — but
the *work* per request has nearly vanished:

```
CPU per pod        70% → 18%
HPA CPU ratio      18 / 70 = 0.257 → desired = ceil(41 × 0.257) = ceil(10.5) = 11 → clamped at min 12
In-flight per pod  12 → about 1 → also says "scale in"
Riverbend behaviour: hold for the 10-minute window (until 20:15), then remove 10% per minute
                   41 → 37 → 34 → 31 → 28 → 26 (20:20) … → 12 by about 20:30
```

At 20:35 the provider recovers and the breaker closes. Now 3,400 req/s of real work arrive at 12 pods:
283 req/s per pod against a capacity of 120 — 236%. The HPA scales back up as fast as its policy
allows, but each new pod needs about two minutes, and at 42 pods it meets the connection ceiling
(`F-03`):

```mermaid
xychart-beta
    title "checkout-api pods serving vs pods needed when payments recovers"
    x-axis ["20:00", "20:05", "20:10", "20:15", "20:20", "20:25", "20:30", "20:35", "20:37", "20:40"]
    y-axis "pods" 0 --> 50
    line [41, 41, 41, 41, 26, 16, 12, 12, 30, 42]
    line [41, 41, 41, 41, 41, 41, 41, 41, 41, 41]
```

The only thing that went right was the Karpenter disruption budget from doc 13, which blocks
underutilised-node consolidation during the evening peak: the nodes were still there, so the new pods
took two minutes rather than three.

The general principle: **scale on what was asked of the tier, not on what the tier did.** Fast errors
reduce work done while demand is unchanged, so any work-based metric (CPU, in-flight) reads an outage as
idleness.

**Confirm it.** `HTTPCode_Target_5XX_Count` high while `RequestCount` is flat and the replica count is
falling.

**Recover.** Freeze scale-in the moment an incident is declared:

```bash
kubectl patch hpa checkout-api -n checkout --type merge \
  -p '{"spec":{"behavior":{"scaleDown":{"selectPolicy":"Disabled"}}}}'
# EC2 tiers: set the target tracking policy's DisableScaleIn, or raise min to the current count
aws autoscaling update-auto-scaling-group --auto-scaling-group-name catalog-search-prod \
  --min-size "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names catalog-search-prod \
                 --query 'AutoScalingGroups[0].DesiredCapacity' --output text)"
```

**Prevent.** Add an offered-demand metric (ALB request count per pod, counting errors) as a floor that
prevents scale-in while demand is high; make "freeze scale-in" the first step of the incident runbook;
and keep the 10-minute scale-down window, which is what delayed the damage here.

### F-06 · Failover plus autoscaling plus insufficient capacity

**What you see.** `use1-az4` has a gray failure at 20:30 on a peak evening. Riverbend shifts traffic away
at 20:36. `catalog-search` is unaffected (it was sized for this, doc 15). `checkout-api` and dozens of
other HPA-scaled services degrade, and the degradation lasts over half an hour instead of the three
minutes the runbook predicted.

**Mechanism.** Three loops that each worked in a game day failed together:

1. **The zonal shift** moved a third of the traffic onto two zones — correctly.
2. **The HPAs** of every service running near 70% asked for about 50% more pods in the surviving zones —

   correctly. Across `rb-prod-use1` that is roughly the capacity of the 127 nodes in `use1-az4`, about
    2,000 vCPU, requested within a few minutes.
3. **Karpenter** tried to launch that capacity in two zones at the same moment as every other AWS

   customer whose workloads had also moved out of the impaired zone. Preferred instance pools returned
    `InsufficientInstanceCapacity` (`Q-02`); Spot pools in the surviving zones emptied; Karpenter fell
    back to On-Demand and met the vCPU quota (`Q-03`).

```mermaid
gantt
    title F-06 AZ failure at peak, capacity arriving late
    dateFormat HH:mm
    axisFormat %H:%M
    section Traffic
    use1-az4 gray failure detected           :x1, 20:30, 6m
    Zonal shift away from use1-az4           :x2, 20:36, 1m
    section Pods
    HPAs request more pods in az1 and az2    :p1, 20:36, 3m
    Pods Pending for capacity                :p2, 20:38, 26m
    section Nodes
    Karpenter ICE retries across types       :n1, 20:37, 15m
    Spot drained, On-Demand quota reached    :n2, 20:45, 12m
    Quota increase approved, nodes arrive    :n3, 20:57, 10m
```

**Confirm it.** Karpenter logs show ICE and quota errors by instance type and zone; `kubectl get pods -A --field-selector=status.phase=Pending | wc -l` peaks well after the shift; Service Quotas usage shows
On-Demand vCPU at its limit.

**Recover.** Use **priority and preemption** to choose who gets the capacity that exists: give the
revenue path (`checkout-api`, `catalog-search`, `partner-gateway`) a higher PriorityClass than
recommendations, reviews and seller reports, so the scheduler evicts low-priority pods to place
high-priority ones. That turns an all-services degradation into a non-critical-services outage. Then
shed non-essential paths at the ALB with fixed-response rules.

**Prevent.** Static stability for critical tiers (doc 15, `Q-04`); On-Demand Capacity Reservations for
the floor in each zone; On-Demand quota sized for Spot fallback; PriorityClasses decided in advance; and
zonal autoshift practice runs, whose balanced-capacity pre-checks test whether the survivors can carry
the load before a real failure does.

### F-07 · A zonal shift dilutes the scaling metric

**What you see.** After the zonal shift in `F-06`, `checkout-api`'s HPA reports average CPU at about 70%
— exactly on target — and adds nothing, while the pods actually serving traffic are overloaded.

**Mechanism.** A zonal shift stops the ALB sending traffic to targets in `use1-az4`, but those pods are
still running, still Ready and still counted by the HPA. They report almost no CPU. The HPA averages
across all pods:

```
Pods serving (az1 + az2)     27 pods × 3,400 ÷ 27 = 126 req/s each → 105% CPU
Pods idle (az4)              14 pods at about 3% CPU
Average the HPA sees         (27 × 105 + 14 × 3) ÷ 41 = (2,835 + 42) ÷ 41 = 70.2%
HPA ratio                    70.2 ÷ 70 = 1.003 → inside the 10% tolerance → do nothing
```

```mermaid
flowchart LR
    subgraph AZ12["use1-az1 and use1-az2, receiving traffic"]
        P1["27 pods at 105% CPU"]
    end
    subgraph AZ4["use1-az4, shifted away"]
        P2["14 pods at 3% CPU\nstill Ready, still counted"]
    end
    P1 --> AVG["HPA average:\n(27 x 105 + 14 x 3) / 41 = 70.2%"]
    P2 --> AVG
    AVG --> DEC["Ratio 1.003, within tolerance:\nno scale-out"]
    DEC --> TS["Topology spread would also put\none third of any new pods in az4"]
```

And if the HPA did add pods, the zone topology spread constraint would place a third of them in
`use1-az4`, where they would receive no traffic. The same dilution affects `catalog-search`:
`ALBRequestCountPerTarget` divides the request count across all registered targets, including the nine
in `use1-az4`, and the ASG keeps launching a third of any new instances there.

**Confirm it.** Compare per-zone CPU or request rates with the HPA's reported average; the ALB's
per-AZ metrics show zero requests to the shifted zone's targets.

**Recover.** During a zonal shift, scale explicitly instead of relying on the averaged metric: raise
`minReplicas` by 50%, and keep new pods out of the shifted zone (cordon its nodes or patch the NodePool's
zone requirement). For ASGs, newer EC2 Auto Scaling settings can react to an active zonal shift —
`AvailabilityZoneImpairmentPolicy`, which can stop launches and health-check replacements in the
impaired zone (⚠ **version**: late 2024; confirm the field names and behaviour in your SDK and in a game
day).

**Prevent.** Make "scale explicitly during a zonal shift" a runbook step; scale on a metric computed
from serving targets only (requests per *traffic-receiving* target, which you can build from per-AZ ALB
metrics); and include zonal shifts in game days with the autoscaler running, not paused.

### F-08 · The recovery surge — the outage ends and the returning load causes a second one

**What you see.** A twenty-minute checkout outage ends, and within a minute `checkout-api` is
overloaded again at a request rate well above any normal peak.

**Mechanism.** During the outage, demand did not disappear; it was deferred. Mobile apps queued
checkout retries, users kept reloading, and CloudFront cache entries expired without being refreshed.
When the service recovers, all of that arrives at once on a fleet that may have scaled in (`F-05`):

```
Normal peak                         3,400 req/s
Deferred retries draining           ~1,800 req/s for about 3 minutes (apps' queued attempts)
Users reloading                     ~900 req/s extra
Arriving after recovery             ≈ 6,100 req/s → 1.8× peak, onto 12–42 pods
```

**Confirm it.** `RequestCount` at the ALB jumps above its normal peak immediately after the fix, with
many requests from the same clients within seconds.

**Recover.** Re-admit traffic gradually: keep the circuit breaker in a half-open state that admits a
fraction of requests, or serve a "please try again in a minute" page for a share of traffic using an ALB
weighted forward action, and raise capacity before opening fully.

**Prevent.** Client retries with exponential back-off and jitter (so deferred attempts spread out);
CloudFront serving stale content while the origin is unhealthy; and a runbook rule that capacity is
raised *before* the fix is deployed.

### F-09 · An admission controller tuned faster than the capacity behind it

**What you see.** At a Gateline onsale, `seat-service` latency oscillates every few minutes between fine
and failing, even though the waiting room is working and ECS has scaled up.

**Mechanism.** Gateline's waiting room admits users at a fixed **250 users/s**, matched to the 180 tasks
pre-scaled for the event (doc 01). Someone made the admission rate adaptive — "admit more while ALB p99
is under 300 ms", adjusted every 5 seconds — so it is now a control loop wrapped around ECS's own scaling
loop. An admitted user stays in the purchase flow for about 3 minutes, making a request every 5 seconds,
so each admitted user per second adds 180 ÷ 5 = 36 req/s:

```
Admission 250/s   → 250 × 36  =  9,000 req/s + 5,000 baseline = 14,000 → 156 tasks at 60%: fits 180
Admission 1,000/s → 1,000 × 36 = 36,000 req/s + 5,000         = 41,000 → 41,000 ÷ 150 = 274 tasks at 100%
```

Because p99 was low in the first minute (the fleet was pre-scaled), the controller raised admission to
1,000/s within a minute. The users it admitted stay for three minutes, so when p99 finally rose the
controller's cut came far too late; ECS target tracking was still deciding; and when ECS caught up and
p99 fell, the controller raised admission again.

```mermaid
flowchart TD
    subgraph OUTER["Outer loop: admission, every 5 s"]
        A1["Measure ALB p99"] --> A2{"p99 under 300 ms?"}
        A2 -->|yes| A3["Admit more users per second"]
        A2 -->|no| A4["Admit fewer"]
    end
    subgraph INNER["Inner loop: ECS target tracking, minutes"]
        E1["CPU per task"] --> E2["Add tasks"]
    end
    A3 --> U["Admitted users stay ~3 min:\nload keeps rising after the cut"]
    U --> E1
    U --> A1
    E2 --> A1
```

This is a textbook rule from control engineering, stated plainly: when one loop sits inside another,
**the inner loop must be faster than the outer one**, and an outer loop whose actions take minutes to
show their effect (three minutes of dwell time) must not adjust every five seconds.

**Confirm it.** Plot admission rate, ALB p99 and running task count on one graph; they oscillate with
the same period, admission leading.

**Recover.** Return the waiting room to the fixed 250/s.

**Prevent.** Compute admission from **ready capacity**, not from latency: admit ≤ (ready tasks × 150 ×
0.6 − 5,000) ÷ 36, which is (180 × 90 − 5,000) ÷ 36 = 311 users/s with 180 tasks. Change it no faster
than the dwell time, and treat any latency signal as a brake only.

### F-10 · Two controllers own the same number

**What you see.** A value — replica count, desired capacity, instance count per AZ — keeps changing
back and forth with no change in load.

**Mechanism.** Two loops each believe they own one field. The common pairs at Riverbend:

- **Argo CD and the HPA** over `spec.replicas` (doc 13, `K-12`).
- **A scheduled action and target tracking** over an ASG's capacity: the scheduled action sets
`MinSize` 27 at 19:00 and `MinSize` 6 at 23:00; if someone instead schedules `DesiredCapacity`,
target tracking pulls it straight back down.
- **Several scaling policies on one ASG**: for scale-out the largest wins, but scale-in happens only
when every policy agrees, so one forgotten step policy can hold a group large all night.
- **Instance refresh and autoscaling**: a refresh replacing instances at 90% minimum healthy while
target tracking is scaling out (doc 11, `E-02`).
- **Karpenter consolidation and PodDisruptionBudgets**: a PDB that allows zero disruptions blocks
consolidation for ever, and the node never drains.

**Confirm it.** For the field that is changing, find every writer: CloudTrail `eventName` for ASG
changes (`SetDesiredCapacity`, `UpdateAutoScalingGroup`, `ExecutePolicy`), `managedFields` on
Kubernetes objects (`kubectl get deploy checkout-api -o yaml --show-managed-fields`).

**Recover.** Disable all but one writer.

**Prevent.** Every capacity number has exactly one owner, written down. Scheduled actions change
`MinSize`/`MaxSize`, never `DesiredCapacity`, when a dynamic policy is attached.

## Getting out of a metastable state

When an incident outlasts its trigger, the order of actions matters more than any single action. The
runbook Riverbend uses, and the reason for each step:

```mermaid
flowchart TD
    S["Incident outlasts its trigger"] --> F1["1. Freeze loops that REMOVE capacity\nsuspend ReplaceUnhealthy and AZRebalance,\ndisable scale-in, Karpenter budget 0"]
    F1 --> F2["2. Reduce offered load below\nremaining capacity\nshed paths, waiting room, disable retries"]
    F2 --> F3["3. Add capacity in explicit large steps\nraise min and desired,\ndo not wait for target tracking"]
    F3 --> F4["4. Fix or isolate the trigger\nkill the query, open the breaker,\nshift the zone"]
    F4 --> F5["5. Re-admit traffic gradually\nweighted rules, admission rate"]
    F5 --> F6["6. Unfreeze loops one at a time,\nremoval loops last"]
    F6 --> S2["Stable: write the loop into\nthe post-incident review"]
```

1. **Freeze removal first** because removal is fast and restoration slow: every minute a removal loop

   keeps running costs many minutes later.
2. **Reduce offered load**, because a metastable state is sustained by load the system cannot serve.

   The ALB can shed a path by itself with a fixed-response rule at a higher priority than the normal
    route:
3. **Add capacity explicitly**: raise `MinSize`/`DesiredCapacity` or `minReplicas` to the number you

   need. Target tracking will get there eventually; you do not have "eventually".
4. **Fix the trigger** only once the loop cannot re-start it — otherwise you fix it and watch it come

   back (`F-01`'s warm-up re-saturation).
5. **Re-admit gradually** to avoid `F-08`.
6. **Unfreeze in reverse order of danger**: scale-out first, then scale-in, and replacement last, after

   the health endpoints have been checked. Then confirm the suspended processes really were resumed.

## Designing so the loops cannot gang up

The scenarios share a short list of design properties. A staff-level design review should be able to
check each one for every tier behind a load balancer:

1. **One signal, one actor** — liveness to replacement, readiness to routing, own-tier saturation to the

   autoscaler, dependency health to shedding and alarms.
2. **Removal is rate-limited.** PodDisruptionBudgets, Karpenter budgets, HPA scale-down percentages,

   ASG minimum-healthy percentages. Nothing should be able to remove a third of a tier in one minute
    except an AZ failure.
3. **Fail open when the answer is "everything is broken".** The ALB already does; your replacement

   automation should too: if more than a third of a group is unhealthy at once, stop replacing and page
    a person.
4. **Hysteresis**: different thresholds and speeds up and down, and stabilisation windows long enough to

   outlast a short incident.
5. **Inner loops faster than outer loops**, and outer loops no faster than the dwell time of what they

   control.
6. **Retries bounded by a budget and at one layer.**
7. **Scale on offered demand, with work-based metrics as a supplement**, so fast errors cannot shrink the

   fleet.
8. **Every limit has a budget and an owner**: database connections, quotas, `maxReplicas`, subnet

   addresses.
9. **Test the combinations.** Game days that run one trigger at a time pass. Run the database brownout

   *with* the ASG's replacement enabled, and the AZ failure *at peak* with the autoscalers running.

## What to take away

1. The fleet is acted on by at least five loops: LB health routing, replacement, capacity autoscaling,

   client retries and maintenance controllers. Each is correct alone; the incidents come from their
    interactions.
2. Loops that remove capacity are fast (20 s to 2 minutes); loops that restore it are slow (2 to 13

   minutes). Any mistaken removal is paid for at the slow speed.
3. A metastable failure persists after its trigger is gone because a feedback loop sustains it. When an

   incident outlasts its cause, look for the loop.
4. Wire each actor to the signal that answers its question: replacement to liveness, routing to

   readiness, autoscaling to this tier's own saturation, dependency health to shedding and alarms.
5. The ALB fails open when every target is unhealthy; the ASG does not. A deep health check used for

   replacement turned a 4-minute database brownout into a 23-minute search outage (`F-01`).
6. Work-based metrics mislead in both directions: waiting looks like saturation (`F-02`) and fast errors

   look like idleness (`F-05`). Scale on offered demand as well.
7. `checkout-api`'s real ceiling is 42 pods, set by `orders-db`'s 600 connections, not the 60 in its

   HPA. Every scaling maximum should be derived from the budgets downstream of it (`F-03`).
8. A zonal shift leaves idle, Ready targets in the shifted zone, which dilute averaged metrics until the

   HPA sees 70.2% while serving pods run at 105% (`F-07`). Scale explicitly during a shift.
9. To get out: freeze removal, reduce offered load, add capacity explicitly, fix the trigger, re-admit

   gradually, then unfreeze — removal loops last.
