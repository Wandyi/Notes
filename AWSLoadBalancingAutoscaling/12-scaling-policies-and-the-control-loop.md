# Scaling Policies and the Control Loop — Deciding How Many Instances, and How Late the Answer Arrives

[Doc 11](11-ec2-auto-scaling-groups-in-depth.md) took apart what an Auto Scaling group does once
its desired capacity changes. This doc is about the part that changes it: the **scaling policy**.
It is tempting to treat a policy as configuration — pick "target tracking", type 60, move on — and
for many services that is fine. But a scaling policy is a **feedback controller**: it reads a
measurement, compares it with a goal, and moves an actuator that takes minutes to respond. Every
feedback controller ever built has the same three ways of failing: it reacts too late, it reacts
to the wrong measurement, or it over-reacts and oscillates. Scaling policies fail in exactly those
three ways, and the failures are much easier to understand once you see the loop.

So this doc does three things. It draws the loop and names its parts. It walks through the five
policy types AWS offers — simple, step, target tracking, scheduled and predictive — with the
arithmetic each one does. And it measures, term by term, how long it takes from "demand rose" to
"new capacity is serving", because that delay — **12 minutes 45 seconds** for Riverbend's
`catalog-search` by default — decides which policy you can rely on for what.

The running example is again `catalog-search`: r7g.2xlarge instances, **380 req/s** each at the
p99 target, a 14 GB index loaded at boot, **6 instances at the trough, 27 at the peak**, scaled on
the ALB metric `ALBRequestCountPerTarget` with a target of **10,200 requests per target per
minute**. [Doc 01](01-the-running-systems-and-their-numbers.md) derives all of those numbers; this
doc uses them.

## The loop, drawn

Every scaling setup has the same five parts. The vocabulary is borrowed from control engineering
because it is precise:

- **Plant** — the thing being controlled: the fleet of instances serving traffic.
- **Sensor** — the metric that measures the plant: `CPUUtilization`, `ALBRequestCountPerTarget`,
  queue backlog per instance.
- **Set point** — the value you want the sensor to read: the target value of a target-tracking
  policy, or the alarm threshold of a step policy.
- **Controller** — the logic that turns the difference between the measurement and the set point
  into an action: the scaling policy.
- **Actuator** — the thing that changes the plant: the ASG launching or terminating instances.

And two properties that decide whether the loop behaves:

- **Dead time** — the delay between the controller acting and the sensor seeing the effect. For an
  ASG this is the whole launch-to-serving path, measured below in minutes.
- **Gain** — how strongly the controller responds to a given error. High gain plus long dead time
  is the classic recipe for oscillation.

The diagram traces one trip round the loop. Start at "demand changes" and follow the arrows: the
important feature is the long path on the right, from the actuator back to the sensor. That path
is the dead time, and nothing on the controller side can shorten it.

```mermaid
flowchart LR
    DEM["Demand changes\n(more searches)"] --> PLANT["Plant: catalog-search fleet\nper-target load rises"]
    PLANT --> SENS["Sensor: ALBRequestCountPerTarget\n1-minute sum, published to CloudWatch"]
    SENS --> CTRL{"Controller: policy\nmetric vs set point 10,200"}
    CTRL -->|"over set point"| ACT["Actuator: ASG raises desired\nlaunches instances"]
    CTRL -->|"under set point\nfor 15 min"| ACTIN["Actuator: ASG lowers desired\nterminates instances"]
    ACT --> DEAD["Dead time: launch, boot,\nindex load, health checks"]
    DEAD --> PLANT
    ACTIN --> PLANT
```

## The five policy types, from simplest

### Simple scaling — one alarm, one fixed step, then wait

A **simple scaling policy** is attached to one CloudWatch alarm. When the alarm fires, it adds or
removes a fixed amount ("add 2 instances") and then waits for a **cooldown** (default 300 seconds)
before it will act again. It is the original ASG policy, and it is almost never the right choice
now: the fixed step is too small for a large spike and too large for a small one, and the cooldown
blocks further action exactly when demand is still climbing.

### Step scaling — the response grows with the size of the breach

A **step scaling policy** is also attached to an alarm, but it defines a ladder of adjustments by
how far the metric is beyond the threshold. Riverbend uses one as a fast-reaction companion to
target tracking for `catalog-search`, driven by a one-datapoint alarm on request count per target:

```bash
aws autoscaling put-scaling-policy --auto-scaling-group-name catalog-search-prod \
  --policy-name rpt-step-out --policy-type StepScaling \
  --adjustment-type PercentChangeInCapacity --min-adjustment-magnitude 2 \
  --metric-aggregation-type Average --estimated-instance-warmup 120 \
  --step-adjustments '[
     {"MetricIntervalLowerBound": 0,    "MetricIntervalUpperBound": 3000, "ScalingAdjustment": 20},
     {"MetricIntervalLowerBound": 3000, "MetricIntervalUpperBound": 6000, "ScalingAdjustment": 40},
     {"MetricIntervalLowerBound": 6000,                                  "ScalingAdjustment": 70}
   ]'
# Attached to an alarm: ALBRequestCountPerTarget > 12,000 for 1 datapoint of 60 s.
```

Read the bounds as offsets from the alarm threshold of 12,000: a reading of 13,500 is 1,500 over,
so the group grows by 20%; a reading of 19,000 is 7,000 over, so it grows by 70%. Step policies
have no cooldown; they use the instance warmup instead (explained below) so that instances still
starting are counted and not double-added.

### Target tracking — "keep this metric at this value"

A **target tracking policy** is the one most groups should use as their base. You give it a metric
and a value; it creates and manages two CloudWatch alarms and computes the adjustment itself. The
computation is proportional, and it is worth doing by hand once because it explains several
failures later.

The assumption target tracking makes is that the metric is **per-instance and inversely
proportional to capacity**: double the instances, and the per-instance metric halves. Under that
assumption, the capacity that brings the metric back to target is:

```
new_capacity = current_capacity × (current_metric / target_value)
```

Worked for `catalog-search` at the 20:00 peak, starting from 20 instances:

```
Demand                     4,560 req/s
Per target, per second     4,560 / 20 = 228 req/s
Per target, per minute     228 × 60  = 13,680   ← ALBRequestCountPerTarget is a 1-minute sum
New capacity               20 × 13,680 / 10,200 = 26.8 → 27 instances
Check                      4,560 / 27 = 169 req/s per target ≈ 170 → 10,140/min ✓
```

That is the 27 the capacity plan asked for. Two warnings are already visible. The target is in
**requests per minute**, not per second (`P-02`). And if the metric does *not* halve when capacity
doubles — latency caused by a database, or a queue's total depth — the formula keeps asking for
more, all the way to the maximum (`P-08`).

The two managed alarms are where target tracking's speed is set. You do not configure them (and
must not edit them), but you should know what they do. The sequence below shows them. Notice the
asymmetry: three one-minute datapoints to scale out, fifteen to scale in. These datapoint counts
are what AWS has used for standard-resolution metrics and what you will find if you inspect the
alarms in your own account — AWS documents that it manages the alarms but not their exact
settings, so look at yours.

```mermaid
sequenceDiagram
    participant ALB as rb-public-alb
    participant CW as CloudWatch
    participant HI as AlarmHigh (managed)
    participant LO as AlarmLow (managed)
    participant ASG as catalog-search ASG
    ALB->>CW: RequestCountPerTarget, 1-minute sums
    CW->>HI: evaluate, above 10,200 for 3 of 3 datapoints?
    HI->>ASG: ALARM, invoke target tracking policy
    ASG->>ASG: desired = 20 x 13,680 / 10,200 = 27
    Note over ASG: new instances in warmup are counted but their metrics are excluded
    CW->>LO: evaluate, below about 9,180 for 15 of 15 datapoints?
    LO->>ASG: ALARM, invoke scale-in (if not disabled)
    ASG->>ASG: desired lowered gradually, termination policy picks instances
```

The asymmetry is deliberate hysteresis: scale out quickly because under-capacity hurts users,
scale in slowly because over-capacity only costs money. The low alarm's threshold sits somewhat
below the target (the exact margin is AWS's choice), which is a second layer of hysteresis.

You can disable scale-in on a target tracking policy (`DisableScaleIn: true`) and let a separate,
more conservative mechanism handle it. Riverbend does this for `catalog-search` during the evening
window, because scaling in at 21:30 while traffic is merely dipping between the two evening peaks
cost them cold instances at 22:00 (`P-03`).

### Scheduled scaling — capacity at a time you already know

A **scheduled action** sets minimum, maximum and/or desired capacity at a time, once or on a cron
schedule. It is the right tool when you know the demand in advance: a published onsale (Gateline,
[doc 14](14-serverless-and-managed-scaling.md)), a marketing campaign, the start of the business
day. ⚠️ Give every scheduled action an explicit time zone (`--time-zone America/New_York`); the
default is UTC, and a cron written in UTC moves by an hour against local demand twice a year
(`P-09`).

### Predictive scaling — "tomorrow will look like the last two weeks"

A **predictive scaling policy** looks at up to the last **14 days** of a load metric, finds daily
and weekly patterns, and produces an **hourly forecast of capacity for the next 48 hours**,
refreshed **every 6 hours**. It needs at least **24 hours** of data to forecast, and a new policy
starts in **forecast-only** mode, where it forecasts without acting, so you can compare its
forecast with what actually happened before you let it scale. In forecast-and-scale mode it raises
capacity ahead of each forecast hour; the **scheduling buffer time** says how far ahead (Riverbend:
600 seconds, comfortably more than `catalog-search`'s tuned 5:40 time to useful capacity).

Predictive scaling never scales *in* on its own: it sets a floor, and your target tracking policy
works above it. The group's capacity at any moment is the higher of the two, which is why the pair
is the standard combination for services with a daily rhythm.

### Choosing between them

The decision tree below is the order Riverbend asks the questions in. Follow it top to bottom for
a given service: each "no" pushes you toward a more reactive mechanism, and the bottom of the tree
is the only place where reactive scaling alone is acceptable.

```mermaid
flowchart TD
    Q1{"Is the demand change\nknown in advance?\n(onsale, campaign)"} -->|yes| SCH["Scheduled action\nraise min before it,\nwith explicit time zone"]
    Q1 -->|no| Q2{"Does demand follow a\ndaily or weekly pattern?"}
    Q2 -->|yes| PRED["Predictive scaling\n(forecast-only first)\n+ target tracking above it"]
    Q2 -->|no| Q3{"Is there a per-instance metric\nthat halves when\ncapacity doubles?"}
    PRED --> Q3
    Q3 -->|yes| TT["Target tracking on it\n(request count, backlog per instance,\nCPU only if CPU-bound)"]
    Q3 -->|no| FIX["Build one with metric math\n(backlog / InService instances)\nbefore scaling on it"]
    TT --> Q4{"Can demand grow faster than\nheadroom covers during\nthe dead time?"}
    Q4 -->|yes| STEP["Add a 1-datapoint step policy\nor high-resolution tracking,\nand cut dead time (warm pool)"]
    Q4 -->|no| DONE[Target tracking alone is enough]
```

## Choosing the metric: what the sensor actually measures

The metric is the most consequential decision in the whole loop, and the default — average CPU —
is right for a minority of services. The question to ask of any candidate metric is two-part: does
it **lead** demand or **lag** it, and is it **per-instance and proportional** (so target tracking's
formula holds)?

```mermaid
quadrantChart
    title Scaling metrics by timing and proportionality
    x-axis Lags demand --> Leads demand
    y-axis Aggregate or not proportional --> Per-instance and proportional
    quadrant-1 Good target tracking signals
    quadrant-2 Usable but late
    quadrant-3 Avoid as the primary signal
    quadrant-4 Needs metric math first
    ALBRequestCountPerTarget: [0.78, 0.85]
    SQS backlog per instance: [0.85, 0.75]
    CPUUtilization: [0.4, 0.7]
    In-flight requests per instance: [0.7, 0.8]
    TargetResponseTime p99: [0.2, 0.2]
    Total queue depth: [0.8, 0.25]
    Memory utilisation: [0.15, 0.45]
```

Reading the quadrants:

- **Request count per target** leads (requests arrive before CPU rises) and is proportional (twice
  the targets, half the requests each). For a request-serving tier behind an ALB it is usually the
  best signal, which is why `catalog-search` uses it.
- **CPU** is proportional for CPU-bound work but lags and, for I/O-bound services, does not track
  load at all (`P-01`).
- **Latency** is the thing you actually care about, but it is not proportional to capacity — when
  latency comes from a downstream dependency, adding instances does nothing to it (`P-08`). Use it
  for alarms, not as a target-tracking metric.
- **Total queue depth** leads, but is aggregate: 10,000 messages does not halve when you double
  workers. Divide it by `GroupInServiceInstances` with metric math to make it per-instance.

## How long the answer takes: time to useful capacity

Now the measurement that decides what each policy can be trusted with. Define **time to useful
capacity** as the interval from "demand rose" to "the new instance is receiving its share of
requests at normal latency". For `catalog-search`, with the default configuration — target tracking
on standard one-minute metrics, a cold launch, the ALB's default health-check settings — the terms
are these (each derived in [doc 01](01-the-running-systems-and-their-numbers.md)):

```
Alarm: 3 one-minute datapoints, each usable ~1 min after its minute ends     4:00
RunInstances → instance running                                              0:45
Boot, cloud-init, JVM start                                                  1:30
Index download (14 GB) + load + warm-up (measured)                           4:00
ALB health checks: interval 30 s × healthy threshold 5, plus first alignment 2:30
                                                                            ─────
Total                                                                       12:45
```

(This assumes the health check grace period is long enough not to kill the instance first — the
trap in `E-01`.) And with Riverbend's tuning — a one-datapoint step alarm or 10-second
high-resolution target tracking, a Stopped warm pool holding the index on local EBS, and ALB
health checks at 10 seconds × 2:

```
Alarm on a 1-datapoint step policy or 10-second tracking                     2:00
Start a Stopped warm-pool instance                                           0:40
Boot, cloud-init, JVM start                                                  1:30
Read index from local EBS + warm-up                                          1:10
ALB health checks: 10 s × 2                                                  0:20
                                                                            ─────
Total                                                                        5:40
```

The Gantt chart puts the two side by side. Look at which bars shrink and which do not: the alarm
delay halves, the index term shrinks by almost three minutes, the health-check term almost
disappears — and boot time, the thing people usually try to optimise first, does not change at all.

```mermaid
gantt
    title catalog-search time to useful capacity - default 12 min 45 s vs tuned 5 min 40 s
    dateFormat mm:ss
    axisFormat %M:%S
    section Default
    Alarm 3 of 3 one-minute datapoints :d1, 00:00, 4m
    RunInstances to running :d2, after d1, 45s
    Boot and JVM start :d3, after d2, 90s
    S3 index download, load, warm-up :d4, after d3, 4m
    ALB health checks 30 s x 5 :d5, after d4, 150s
    section Tuned
    Alarm 1 datapoint or 10 s tracking :t1, 00:00, 2m
    Start Stopped warm-pool instance :t2, after t1, 40s
    Boot and JVM start :t3, after t2, 90s
    Index from local EBS, warm-up :t4, after t3, 70s
    ALB health checks 10 s x 2 :t5, after t4, 20s
```

This is the collection's fourth thesis with numbers attached: **the biggest terms are the alarm
delay, the application's warm-up, and the health-check threshold — not instance launch.** Instance
launch (0:45) is the smallest term in the default column, and it is where people spend their
optimisation effort because it is the term with "launch" in its name.

### What the delay means: ramps versus steps

Whether 12:45 is acceptable depends on how fast demand can grow during it. The rule is simple: the
headroom you are carrying must cover the demand that arrives during the dead time.

```
headroom needed ≥ demand growth rate × time to useful capacity
```

**The evening ramp is fine even at 12:45.** Search traffic climbs from about 2,300 req/s at 18:00
to 4,560 at 20:00:

```
Ramp rate:            (4,560 − 2,300) / 120 min = 18.8 req/s per minute
Growth during 12:45:  18.8 × 12.75 ≈ 240 req/s
Headroom at 44% utilisation on 27 instances: 27 × 380 × (1 − 0.444) ≈ 5,700 req/s
```

240 req/s of growth against thousands of headroom: reactive target tracking follows this ramp
comfortably, and the default configuration would do.

**A step is different.** At 14:00 Riverbend's marketing team sends a push notification to
3.1 million app users, and search demand jumps from 2,500 to 4,300 req/s within a minute. At
14:00 the group is tracking 2,500 req/s:

```
Desired before the step:  ceil(2,500 / 170) = 15 instances → capacity 15 × 380 = 5,700 req/s
After the step:           4,300 / 5,700 = 75% utilisation, on the knee of the latency curve
Target tracking asks for: 15 × (4,300/15 × 60) / 10,200 = 15 × 17,200 / 10,200 = 25.3 → 26
```

The question is how long the fleet sits at 75%. The chart shows capacity (instances) after the
step under each configuration: the demand line jumps at minute 1, the tuned line catches it at
minute 6, the default line at minute 13.

```mermaid
xychart-beta
    title "Push notification at 14:00 - instances serving vs instances needed"
    x-axis "minutes after the step" [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]
    y-axis "instances" 0 --> 30
    line [15, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26]
    line [15, 15, 15, 15, 15, 15, 26, 26, 26, 26, 26, 26, 26, 26, 26]
    line [15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 26, 26]
```

(The top line is instances needed; the middle line is the tuned configuration; the bottom line is
the default.) Seven extra minutes at 75% utilisation is roughly seven extra minutes at a p99 two to
three times the target. The real fix is not in the policy at all: the push notification is
*scheduled*, so the marketing tool calls a scheduled action that raises minimum capacity 15 minutes
before the send. Reactive scaling is for demand nobody announced.

## Instance warmup: stopping the loop from counting instances twice

Between launch and full speed, a new instance distorts the loop in two ways. Its metrics are
unrepresentative — a JVM that has just started reports odd CPU, and an instance just registered
receives few requests — and it has not yet absorbed any load, so the per-instance metric stays
high and the policy wants to add *more* instances.

**Instance warmup** handles both. While an instance is within its warmup period, the group
**excludes its metrics** from the aggregated metric the policy evaluates, and **counts it toward
current capacity** when computing the next adjustment, so a second alarm evaluation does not add
the same capacity again. You can set warmup per policy (`EstimatedInstanceWarmup`) or once for the
group as **default instance warmup**, which AWS recommends setting explicitly. Riverbend's
`catalog-search` uses 120 seconds: the launch hook already holds instances until the index is
loaded, so warmup only has to cover JIT compilation and cache-filling under real traffic.
Forgetting it is `P-07`.

## High-resolution target tracking: shrinking the first bar

The first bar in the Gantt chart — four minutes of alarm delay — is a consequence of one-minute
metrics and three-datapoint alarms. Since **November 2024** (⚠ **version**), EC2 Auto Scaling target
tracking can use **high-resolution metrics with periods as short as 10 seconds**, and target
tracking also adapts its behaviour to the application's observed usage pattern. The metric must be
a per-instance average you publish yourself (or build with metric math) at sub-minute resolution,
through a `CustomizedMetricSpecification`:

```json
{
  "TargetValue": 170,
  "CustomizedMetricSpecification": {
    "Metrics": [{
      "Id": "rps",
      "MetricStat": {
        "Metric": {"Namespace": "Riverbend/CatalogSearch", "MetricName": "RequestsPerSecond",
                   "Dimensions": [{"Name": "AutoScalingGroupName", "Value": "catalog-search-prod"}]},
        "Stat": "Average", "Period": 10
      },
      "ReturnData": true
    }]
  }
}
```

Note the target here is **170 per second**, because Riverbend's own metric is per second — the
unit belongs to the metric, which is the whole of `P-02`.

The cost is CloudWatch's, not Auto Scaling's. A rough us-east-1 estimate for publishing one
per-instance metric every 10 seconds with the CloudWatch agent:

```
PutMetricData calls per instance per month:  6 per minute × 60 × 24 × 30 = 259,200
At $0.01 per 1,000 requests:                 259,200 / 1,000 × $0.01   ≈ $2.59 per instance-month
Average 15 instances:                                                    ≈ $39 per month
Plus one custom metric per dimension combination and high-resolution alarms
```

Small for one group; AWS's own guidance warns it grows quickly with many groups and many metrics.
Riverbend uses high resolution for `catalog-search` and two other latency-critical groups only.

## Predictive scaling, worked through a day

The chart below shows `catalog-search`'s instances needed for each hour of a weekday (bars), and
the predictive policy's forecast floor (line). The forecast is hourly: for each hour, the policy
sets capacity to the forecast for that hour, applied 600 seconds early. Notice the evening: the
19:00 and 20:00 bars jump by 7 and 6 instances, and the forecast line is already there when each
hour begins — reactive tracking only has to cover the error in the forecast, not the whole ramp.

```mermaid
xychart-beta
    title "catalog-search weekday - instances needed (bars) and predictive floor (line)"
    x-axis "hour (US Eastern)" [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 19, 20, 21, 22, 23]
    y-axis "instances" 0 --> 30
    bar [10, 6, 6, 6, 13, 16, 18, 15, 15, 14, 21, 27, 25, 18, 13]
    line [10, 6, 6, 7, 13, 16, 18, 15, 15, 15, 21, 27, 25, 18, 13]
```

The bars come from dividing each hour's peak demand by 170 req/s per instance, with the minimum of
6 applied — for example 19:00 is `3,500 / 170 = 20.6 → 21` and 20:00 is `4,560 / 170 = 26.8 → 27`.

Three settings change how a predictive policy behaves at the edges:

- **Max capacity breach behaviour.** `HonorMaxCapacity` (default) caps the forecast at the group's
  maximum; `IncreaseMaxCapacity` lets the forecast raise the maximum by a buffer you set. Riverbend
  honours the maximum, because a forecast that silently raises the ceiling is a cost incident with
  no human in it.
- **Scheduling buffer time.** How early capacity is applied before each hour. It should exceed time
  to useful capacity; Riverbend uses 600 s against a measured 5:40.
- **Mode.** Run forecast-only for at least a week, and compare forecast to actual with
  `get-predictive-scaling-forecast`, before switching to forecast-and-scale.

Predictive scaling has no knowledge of the calendar beyond the patterns in its 14 days. It does
not know that Friday 27 November 2026 is Black Friday, and it will learn from an outage exactly as
it learns from a normal day (`P-05`). Known events belong in scheduled actions.

## Why loops oscillate, and the settings that stop it

**Oscillation** is the loop swinging back and forth around its set point instead of settling. It
appears when the controller acts again before the effect of its last action is visible — when the
time between actions is shorter than the dead time — and it gets worse as gain rises.

The chart is a real Riverbend sawtooth from the week a well-meaning change shortened
`catalog-search`'s scale-in. Each scale-in removes warm instances; demand has not changed, so the
remaining instances run hotter; the scale-out alarm fires; cold instances arrive five to thirteen
minutes later; utilisation drops; scale-in fires again. Every trough in the line is a latency spike.

```mermaid
xychart-beta
    title "Oscillation - catalog-search desired capacity with aggressive scale-in"
    x-axis "minutes" [0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60]
    y-axis "instances" 0 --> 30
    line [22, 22, 16, 16, 16, 23, 23, 17, 17, 17, 23, 23, 17]
```

The settings that prevent it are all forms of asymmetry and patience:

- **Fast out, slow in.** Keep target tracking's slow scale-in; if you add a step scale-in policy,
  make its alarm at least 15 minutes long and its step small.
- **Instance warmup** set, so the loop does not double-count capacity that is still starting.
- **Scale-in disabled during known volatile windows** (Riverbend: 19:00–22:30), with a scheduled
  action that re-enables it.
- **A floor from predictive or scheduled scaling**, so reactive scale-in cannot go below what the
  next hour needs.

## The failure catalogue

### P-01 · Scaling on CPU for an I/O-bound service

**What you see.** p99 latency rises through the evening while the group stays at its minimum. CPU
never crosses the target.

**Mechanism.** `catalog-search`'s predecessor service, `catalog-api`, spent most of each request
waiting on `catalog-db`. At peak its threads were all blocked on database calls at 25% CPU, so a
CPU target of 60% never fired. The bottleneck was concurrency, and CPU does not measure
concurrency. MicroservicesPOF's `N-02`
([capacity doc](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md)) tabulates which
signal fits which service shape.

**Confirm it.** Plot CPU, request count per target and p99 together. If request count and latency
rise while CPU is flat, CPU is the wrong sensor.

**Recover.** Raise desired capacity by hand to the level request count implies.

**Prevent.** Track `ALBRequestCountPerTarget` (or in-flight requests per instance) at a target
derived from a load test; keep CPU only as a second target-tracking policy for the CPU-bound case.

### P-02 · Target value in the wrong units

**What you see.** Either the group scales straight to its maximum and stays there, or it never
scales out at all.

**Mechanism.** The predefined metric `ALBRequestCountPerTarget` is the **sum over one minute**.
An engineer who measured "170 req/s per instance" entered `TargetValue: 170`. Target tracking
computed `20 × 13,680 / 170 = 1,609` and capped it at the maximum of 45. The group ran at 45
instances instead of an average of about 15 for a week:

```
Extra instances:  45 − 15 = 30
Cost:             30 × $0.4284 × 730 h ≈ $9,382 per month
```

The reverse mistake — a custom per-second metric with a per-minute target of 10,200 — means the
metric can never reach the target and the group never scales out.

**Confirm it.** `describe-policies` shows the target value; compare it with the metric's actual
values in CloudWatch for the same statistic and period.

**Recover.** Correct the target; the managed alarms are recreated.

**Prevent.** Write the unit next to every target in code (`target_value = 170 * 60  # per target
per minute`), and alarm on `GroupDesiredCapacity == GroupMaxSize` (`P-06`).

### P-03 · Scale-in too aggressive → oscillation

**What you see.** The sawtooth in the chart above, with a latency spike at each trough and a
steady stream of launch and terminate activities.

**Mechanism.** A step scale-in policy on a 3-minute low-CPU alarm, added "to save money", removed
instances faster than replacements could arrive. With dead time of 5:40 to 12:45, any scale-in
that reacts in under about 15 minutes is acting on stale information.

**Confirm it.** Count launch/terminate pairs per hour in the activity history; plot desired
capacity at one-minute resolution.

**Recover.** Disable the aggressive policy; temporarily set `DisableScaleIn` on the target
tracking policy.

**Prevent.** Leave scale-in to target tracking's slow alarm; give any extra scale-in alarm at least
15 datapoints; never let the time between scale actions be shorter than the dead time.

### P-04 · Missing metric → INSUFFICIENT_DATA → no scaling

**What you see.** The evening ramp arrives and nothing scales. The managed alarms show
`INSUFFICIENT_DATA`, not `OK` or `ALARM`.

**Mechanism.** The metric stopped arriving. Two Riverbend causes: the CloudWatch agent on a new AMI
was not configured to publish the high-resolution custom metric; and, separately, Terraform
replaced the target group (a renamed resource), which changed its ARN — the predefined
`ALBRequestCountPerTarget` policy's `ResourceLabel`
(`app/rb-public-alb/<id>/targetgroup/catalog-search/<id>`) still pointed at the old target group,
which had no traffic. A target tracking policy treats missing data as "do nothing", in both
directions.

**Confirm it.** `aws cloudwatch describe-alarms --alarm-name-prefix TargetTracking-catalog-search`
shows the state; `get-metric-statistics` for the labelled target group returns no datapoints.

**Recover.** Raise desired capacity by hand; fix the label or the publisher.

**Prevent.** Alarm on the managed alarms being in `INSUFFICIENT_DATA` for more than 5 minutes.
Derive `ResourceLabel` from the target group resource in the same Terraform module, so replacing
one updates the other.

### P-05 · Predictive scaling learned from an outage or a holiday

**What you see.** A week after an outage, the forecast for the outage hour is low and the evening
ramp catches the group under-provisioned; or, the week after a holiday sale, the group runs
far above need every evening.

**Mechanism.** Predictive scaling forecasts from the last 14 days of the load metric without
knowing *why* load was what it was. A Tuesday 20:00 outage, when traffic fell to 1,200 req/s
because the app was down, is a data point saying "Tuesdays at 20:00 are quiet". A Black Friday at
three times normal traffic says the opposite about Fridays.

**Confirm it.** `aws autoscaling get-predictive-scaling-forecast` for the next 48 hours, compared
against the same hours last week in CloudWatch.

**Recover.** Switch the policy to forecast-only until the anomalous days age out of the window, and
cover the gap with scheduled actions.

**Prevent.** For known events, use scheduled actions and put the predictive policy into
forecast-only for the event week and the week after. After an outage, review the forecast as part
of the incident follow-up.

### P-06 · Max capacity reached silently

**What you see.** Latency rises, the scaling alarm is in `ALARM`, and nothing happens. There is no
error anywhere.

**Mechanism.** Desired capacity is already at the group's maximum. Scaling policies cannot exceed
it, and reaching it is not an error, so nothing reports it. `catalog-search`'s maximum of 45 is
deliberately well above its peak of 27; the case Riverbend hit was a newer group whose maximum had
been copied from a template.

**Confirm it.** `GroupDesiredCapacity` equal to `GroupMaxSize` in the ASG's CloudWatch metrics
(enable group metrics collection — they are not on by default).

**Recover.** Raise the maximum, after checking that the thing you are scaling is the bottleneck
(`F-02`).

**Prevent.** Alarm when desired ≥ 90% of maximum for 10 minutes (`O-04`). Review maxima quarterly
against measured peaks.

### P-07 · Instance warmup not set → the loop double-counts

**What you see.** Every scale-out overshoots: the policy asks for 27, then 34, then settles back
toward 27 over the next half hour, paying for cold instances that were never needed.

**Mechanism.** Without warmup, the second and third evaluations after a scale-out still see the
old high per-instance metric (the new instances are not yet serving), and they do not count the
instances already launching. Each evaluation adds capacity for the same demand.

**Confirm it.** Activity history shows several scale-outs a minute or two apart for one demand
change; `describe-auto-scaling-groups` shows no `DefaultInstanceWarmup`.

**Recover.** Set default instance warmup to the measured time from `InService` to full speed.

**Prevent.** Make default instance warmup a required field in the ASG module.

### P-08 · A metric that does not fall when capacity rises → runaway scale-out

**What you see.** The group climbs to its maximum during an incident, and latency does not improve.

**Mechanism.** Target tracking's formula assumes doubling capacity halves the metric. Two metrics
that violate this: **p99 latency**, when it is caused by `catalog-db` (more instances send more
queries to the same slow database, making it worse); and **total SQS backlog** for a worker group
(the backlog is a property of the queue, not of each worker). In both cases the formula keeps
asking for more.

**Confirm it.** The metric does not move after capacity doubles.

**Recover.** Pin desired capacity and fix the real bottleneck.

**Prevent.** Never target-track on latency. For queues, divide backlog by in-service instances with
metric math and target an acceptable backlog per instance (worked in
[doc 14](14-serverless-and-managed-scaling.md)).

### P-09 · Scheduled action in UTC drifts by an hour at a daylight-saving change

**What you see.** In March, the evening pre-scale happens an hour late and the 19:00 ramp starts on
too few instances; in November, it happens an hour early and costs an hour of extra instances.

**Mechanism.** The action was written in winter as `0 0 * * *` in UTC, meaning 19:00 Eastern
Standard Time (UTC−5). After the switch to Eastern Daylight Time (UTC−4), 00:00 UTC is 20:00 local —
after the ramp has begun.

**Confirm it.** `describe-scheduled-actions` shows `TimeZone` empty or `UTC`.

**Recover.** Set desired capacity by hand for the evening; fix the action.

**Prevent.** Always set `--time-zone America/New_York` (an IANA name) on scheduled actions that track
local demand.

### P-10 · Two policies disagree and the group flaps

**What you see.** Desired capacity moves up and down by two every few minutes all afternoon, with
no change in traffic.

**Mechanism.** A step scaling policy on low CPU (scale in by 2 when CPU < 30% for 5 minutes) was
added alongside target tracking on request count. `catalog-search` is I/O-heavy enough that CPU sits
near 28% at the request-count target. The step policy removes 2 instances; request count per target
rises above target; target tracking adds 2 back; CPU drops again. When several policies are attached,
the group scales out if any policy calls for it, so the two never converge.

**Confirm it.** Alternating activities whose causes name different policies.

**Recover.** Delete or disable the step scale-in policy.

**Prevent.** One metric owns scale-in. If you attach several target tracking policies, scale-in
happens only when all of them agree, which is the safe behaviour — so add scale-out signals as
target tracking policies rather than as independent step policies.

## What to take away

1. A scaling policy is a feedback controller with a long dead time. It fails the way every
   controller fails: late, on the wrong measurement, or by oscillating.
2. Target tracking computes `capacity × metric / target`. It only works if the metric is
   per-instance and halves when capacity doubles — request count per target and backlog per
   instance qualify; latency and total queue depth do not.
3. Write the unit next to every target. `ALBRequestCountPerTarget` is per minute; your custom
   metric may not be.
4. Time to useful capacity for `catalog-search` is 12:45 by default and 5:40 tuned. The large terms
   are the alarm delay, the application's warm-up and the health-check threshold; instance launch is
   the smallest term.
5. Reactive scaling is adequate when `growth rate × time to useful capacity` fits in your headroom —
   true for Riverbend's evening ramp, false for a push notification. Steps that anyone announces
   belong in scheduled actions, with an explicit time zone.
6. Use predictive scaling for daily rhythm, run it forecast-only first, and remember it learns from
   outages and holidays as readily as from normal days.
7. Set instance warmup, scale out fast, scale in slowly, and never let scale actions come faster than
   the dead time.
8. Alarm on the states that produce silence: managed alarms in `INSUFFICIENT_DATA`, desired equal to
   maximum, and suspended processes ([doc 11](11-ec2-auto-scaling-groups-in-depth.md), `E-06`).
