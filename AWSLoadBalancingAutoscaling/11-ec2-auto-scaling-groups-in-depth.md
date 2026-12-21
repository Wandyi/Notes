# EC2 Auto Scaling Groups in Depth — What the Group Actually Does With Your Instances

Most engineers meet an Auto Scaling group through its three numbers — minimum, desired, maximum —
and through the scaling policy that moves the middle one. That picture is accurate and badly
incomplete. Between "desired capacity went from 9 to 27" and "27 instances are serving traffic"
the group does a great deal of work you did not write: it ++chooses subnets, picks instance types,
runs your lifecycle hooks, registers instances with target groups, decides which instances are
unhealthy and kills them, rebalances zones behind your back++, and, when capacity comes down,
chooses which of your instances to terminate. Every one of those decisions has a default, and
several of the defaults are wrong for a service like Riverbend's `catalog-search`.

This doc takes the group apart. The scaling *policies* — the logic that decides what the desired
number should be — are the subject of [doc 12](12-scaling-policies-and-the-control-loop.md). Here
the question is narrower and more mechanical: **once desired capacity changes, what does the group
do, in what order, and where does it go wrong?**

The running example is `catalog-search`, the one Riverbend tier that does not run on Kubernetes.
It is a Java service on **r7g.2xlarge** instances (8 vCPU, 64 GiB), each of which loads a **14 GB**
search index from S3 at boot and serves **380 requests/second** at its p99 latency target of
120 ms. The group runs **6 instances at the 04:00 trough and 27 at the 20:00 peak** (the arithmetic
is in [doc 01](01-the-running-systems-and-their-numbers.md)), with a maximum of 45. It sits behind
an instance-type target group on `rb-public-alb`.

A word about terms before we start, because AWS's own names are close together:

- **Auto Scaling group (ASG)** — a named collection of EC2 instances that EC2 Auto Scaling keeps at
a target size. It is a *reconciliation loop*: it compares how many healthy instances exist with
how many should exist and acts on the difference.
- **Desired capacity** — the number the group is currently trying to reach. Scaling policies,
scheduled actions and people change it. **Minimum** and **maximum** are bounds on it.
- **Launch template** — a versioned description of what to launch: AMI, instance type (or a list),
security groups, IAM instance profile, user data, EBS volumes.
- **Activity** — one action the group took (launch, terminate, rebalance), recorded in the
activity history with a status and a cause. This history is the single most useful debugging
artefact an ASG has.

## The group is a reconciliation loop, not a script

The mental model that explains almost every ASG behaviour is this: the group does not *execute*
your scaling decision; it *converges* toward it, repeatedly, every few seconds, and it keeps
converging after you stop paying attention.

Look at the diagram below for the inputs that change desired capacity (left), the loop in the
middle, and the things the loop does to make reality match (right). Notice that health
replacement and zone rebalancing feed the same loop as your scaling policy — the group treats
"one instance is unhealthy" and "desired went up by one" as the same kind of problem.

```mermaid
flowchart LR
    subgraph Inputs["What changes the target"]
        SP["Scaling policy\n(doc 12)"]
        SA[Scheduled action]
        OP["Operator\nset-desired-capacity"]
        PR[Predictive forecast]
    end
    subgraph Loop["Reconciliation loop"]
        D{"InService + Pending\nvs desired?"}
    end
    subgraph Drift["What creates drift"]
        HC["Health check\nfails"]
        SPOT["Spot interruption\nor rebalance"]
        AZ["Zones out\nof balance"]
        RF[Instance refresh]
    end
    SP --> D
    SA --> D
    OP --> D
    PR --> D
    HC --> D
    SPOT --> D
    AZ --> D
    RF --> D
    D -->|"fewer than desired"| L["Launch\n(choose AZ, type, subnet)"]
    D -->|"more than desired"| T["Terminate\n(termination policy)"]
    D -->|"equal"| W[Wait and re-check]
    L --> D
    T --> D
    W --> D
```

Three consequences follow, and each one shows up later as a failure scenario.

**First, the group counts instances that are not serving.** An instance that is booting, sitting in
a lifecycle hook, or loading its index is counted toward desired capacity. If desired is 27 and 18
of those are stuck waiting for something, the group is satisfied and launches nothing. You will
see this in `E-05`.

**Second, the group will undo your manual fixes.** If you terminate a bad instance by hand, the
loop launches a replacement — with the same launch template that produced the bad instance. If you
detach an instance to debug it, the group launches a replacement unless you tell it to decrement
desired. The loop is always running; work *with* it (suspend processes, put instances in
Standby) rather than against it.

**Third, every input is equally authoritative.** A scheduled action that sets minimum to 27 at
19:30 and a target-tracking policy that wants 22 do not negotiate; the group takes the bound.
[Doc 12](12-scaling-policies-and-the-control-loop.md) works through how policies combine.

## The launch template, and the version you are actually launching

A launch template has numbered versions, plus two moving aliases: `$Default` (whichever
version someone marked as the default) and `$Latest` (the highest-numbered version, whatever
it contains). An ASG references a template *and* a version.

The naive setup — and the one many console walkthroughs produce — is to reference `$Latest`. It
feels convenient: create a new version with the new AMI, and the next instance the group launches
picks it up. The problem is that *anyone* who creates a version, for any reason, changes what the
production group launches next, with no review and no rollout. Riverbend found this out the hard
way (`E-04`).

The safer arrangement is to reference a **specific version number**, and change it deliberately —
through an instance refresh with automatic rollback, described below — so that "what we launch"
changes in exactly one place and only when someone means it.

```bash
# What is the group really launching right now?
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names catalog-search-prod \
  --query 'AutoScalingGroups[0].[LaunchTemplate, MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification]'

# Which version does $Latest currently resolve to, and what AMI does it carry?
aws ec2 describe-launch-template-versions \
  --launch-template-name catalog-search \
  --versions '$Latest' '$Default' \
  --query 'LaunchTemplateVersions[].[VersionNumber, LaunchTemplateData.ImageId, CreateTime]'
```

## Where instances land: subnets, zones, and the rebalancing you did not ask for

You give the group a list of subnets, one or more per Availability Zone. When it launches, it
tries to keep the number of instances in each zone as even as possible. Riverbend's group spans
three subnets in `use1-az1`, `use1-az2` and `use1-az4`, so 27 instances means 9 per zone — which is
exactly the property the capacity plan in [doc 15](15-capacity-planning-headroom-quotas-and-spot.md)
depends on, because "survive losing one zone" assumes each zone holds a third.

Even distribution is a goal, not a guarantee. If a launch in `use1-az2` fails with
`InsufficientInstanceCapacity` (`Q-02`), the group launches in another zone instead, and now the
zones are uneven. Later, when capacity returns, a background process called **AZRebalance** notices
the imbalance and fixes it. How it fixes it matters:

- Rebalancing **launches new instances first, then terminates old ones**, so that capacity does not
dip during the move.
- To do that, it is allowed to exceed your maximum temporarily — by **10% of maximum or one
instance, whichever is greater**. For `catalog-search` with a maximum of 45, that is
`max(4.5, 1)` → up to 4 instances above maximum (the documented rule is "10% or 1"; treat the
rounding as approximate and watch the activity history).
- The instances it terminates are *warm, serving* instances; the ones it launches are *cold*. For a
service that takes over five minutes to become useful, a rebalance is a small, self-inflicted
capacity dip, which is why it appears in `E-02`.

## The instance lifecycle, state by state

An instance in an ASG moves through a fixed set of states. Knowing them is what lets you read
`describe-auto-scaling-instances` during an incident and know whether capacity is coming.

The diagram shows the main path (launch → serve → terminate) and the two detours that matter most:
lifecycle-hook waits, and the warm pool. Read the left column first: the main path. Then notice
that every arrow into `InService` passes through a `Pending` state that can be held open by a hook,
and every arrow out passes through a `Terminating` state that can be held the same way.

```mermaid
stateDiagram-v2
    state "Pending" as Pending
    state "Pending:Wait" as PendingWait
    state "Pending:Proceed" as PendingProceed
    state "InService" as InService
    state "Standby" as Standby
    state "Terminating" as Terminating
    state "Terminating:Wait" as TermWait
    state "Terminating:Proceed" as TermProceed
    state "Terminated" as Terminated
    state "Warmed:Pending" as WarmPending
    state "Warmed:Pending:Wait" as WarmPendingWait
    state "Warmed:Stopped" as WarmStopped

    [*] --> Pending : launch
    [*] --> WarmPending : launch into warm pool
    WarmPending --> WarmPendingWait : launch hook
    WarmPendingWait --> WarmStopped : hook complete, instance stopped
    WarmStopped --> Pending : scale-out takes from pool
    Pending --> PendingWait : launch hook present
    PendingWait --> PendingProceed : CONTINUE or timeout
    Pending --> InService : no hook
    PendingProceed --> InService : registered with target groups
    InService --> Standby : enter-standby
    Standby --> InService : exit-standby
    InService --> Terminating : scale-in or unhealthy
    Terminating --> TermWait : terminate hook present
    TermWait --> TermProceed : CONTINUE or timeout
    Terminating --> Terminated : no hook
    TermProceed --> Terminated
    InService --> WarmStopped : scale-in with ReuseOnScaleIn
    Terminated --> [*]
```

A few things in that picture are easy to miss.

**Target-group registration happens on entry to** `InService`**.** The group registers the instance
with every attached target group at that moment. If you have no launch hook, an instance becomes
`InService` within a minute of launch — long before `catalog-search` has loaded its index — and
the load balancer starts health-checking an application that is not running yet. That is harmless
for the load balancer (failing targets get no traffic), but it is the root of `E-01`.

`Standby` **is the debugging state.** An instance in Standby stays running, is deregistered from
target groups, and does not count as serving. If you also decrement desired capacity when you put
it there, the group will not launch a replacement. This is the correct way to take one instance
out to inspect it.

**The warm pool adds a parallel set of** `Warmed:`* **states.** The diagram shows the `Stopped` variant
Riverbend uses; the pool can also hold instances `Running` or `Hibernated`. The section on warm
pools below explains why the detour exists.

```bash
# Where is every instance right now? (LifecycleState is the column to read.)
aws autoscaling describe-auto-scaling-instances \
  --query 'AutoScalingInstances[?AutoScalingGroupName==`catalog-search-prod`].[InstanceId, AvailabilityZone, LifecycleState, HealthStatus, LaunchTemplate.Version]' \
  --output table
```

## Health checks: who decides an instance is broken

An ASG replaces instances it considers unhealthy. The question is *whose* opinion it uses, and the
answer is a setting you choose:

- **EC2 health checks (the default).** The instance is unhealthy only if EC2 says so: the instance
is stopped, terminated, or failing EC2 status checks (hardware, hypervisor, unreachable OS). This
catches dead machines and nothing else. A machine whose Java process has crashed is "healthy".
- **ELB health checks.** In addition, the instance is unhealthy if *any* target group it is
registered with reports it unhealthy. This catches a crashed application — and also a perfectly
good application that is failing a health check for a reason that has nothing to do with it
(`H-01`, and the death spiral in `F-01`).
- **EBS and VPC Lattice health checks** exist as further options, and **custom** health can be
set from your own tooling with `set-instance-health`.

The **health check grace period** is how long, after an instance enters `InService`, the group
ignores ELB (and other non-EC2) health results for it. It exists precisely because of the gap
described above: an instance is `InService` and registered before the application is ready, and
without a grace period the group would kill every new instance during boot. ⚠️ The console
proposes 300 seconds for a new group, while the API's default has historically been 0 — check
what your groups actually have, because a group created by a script may have no grace at all.

[Doc 05](05-health-checks-and-what-healthy-means.md) is the full treatment of health; the point
for this doc is the collection's second thesis in concrete form. The load balancer's health check
answers "should this target get requests right now?" The ASG's health check answers "should this
machine be destroyed?" Wiring both to the same endpoint, with the same thresholds, gives a
transient, load-related condition the power to destroy machines.

## Lifecycle hooks: making `InService` mean "ready"

A **lifecycle hook** pauses an instance at `Pending:Wait` (on launch) or `Terminating:Wait` (on
termination) until something tells the group to continue. The something is a call to
`complete-lifecycle-action`, usually from a script on the instance or from a Lambda function
triggered by the hook's EventBridge event.

The values that matter:

- **Heartbeat timeout** — how long the group waits for a completion (or a heartbeat that extends
the wait) before applying the default result. The default is **3,600 seconds**; the maximum for
one heartbeat period is 7,200 seconds, and the total wait is capped at 48 hours or 100 heartbeat
periods, whichever is smaller.
- **Default result** — what happens on timeout: `CONTINUE` or `ABANDON`. For a launch hook,
`ABANDON` means "terminate this instance". The default is `ABANDON`.

Riverbend uses a launch hook to fix the gap between `InService` and "able to serve". The sequence
below shows the order of events for one `catalog-search` launch. Follow the instance down the
middle: it is held at `Pending:Wait` while the index loads, and only when the local readiness
check passes does it tell the group to continue — at which point registration and health checks
begin against an application that is already up.

```mermaid
sequenceDiagram
    participant ASG as catalog-search ASG
    participant EC2 as New instance
    participant S3 as S3 index bucket
    participant TG as Target group (rb-public-alb)
    ASG->>EC2: RunInstances (launch template v42)
    ASG->>ASG: state Pending then Pending:Wait (launch hook)
    EC2->>EC2: boot, cloud-init, start JVM (about 1:30)
    EC2->>S3: download 14 GB index shard
    S3-->>EC2: index bytes (about 40 s)
    EC2->>EC2: load index, warm caches (about 3:20)
    EC2->>EC2: local check GET /ready returns 200
    EC2->>ASG: complete-lifecycle-action CONTINUE
    ASG->>ASG: state InService, grace period starts
    ASG->>TG: RegisterTargets (instance id, port 8080)
    TG->>EC2: health check every 10 s
    EC2-->>TG: 200 OK, twice
    TG->>TG: target healthy, starts receiving requests
```

Two design decisions are embedded in that sequence.

**The instance completes its own hook.** The script ends with:

```bash
#!/bin/bash
# /opt/catalog-search/bin/complete-launch-hook.sh — runs after the service unit starts
set -euo pipefail
TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
IID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)

# Wait until the application itself says it can serve (index loaded, caches warm).
for i in $(seq 1 60); do
  if curl -sf http://127.0.0.1:8080/ready >/dev/null; then
    aws autoscaling complete-lifecycle-action \
      --auto-scaling-group-name catalog-search-prod \
      --lifecycle-hook-name wait-for-index \
      --instance-id "$IID" --lifecycle-action-result CONTINUE
    exit 0
  fi
  # Tell the group we are still working, so a slow S3 day does not abandon us.
  aws autoscaling record-lifecycle-action-heartbeat \
    --auto-scaling-group-name catalog-search-prod \
    --lifecycle-hook-name wait-for-index --instance-id "$IID"
  sleep 15
done
# Never became ready: let the group discard this instance rather than serve a broken one.
aws autoscaling complete-lifecycle-action --auto-scaling-group-name catalog-search-prod \
  --lifecycle-hook-name wait-for-index --instance-id "$IID" --lifecycle-action-result ABANDON
```

**The heartbeat timeout is short (600 s), not the default hour.** If the script dies without
completing the hook, the default of 3,600 seconds would hold the instance — counted toward desired
capacity, serving nothing — for an hour. Ten minutes is about twice the worst measured ready time,
which is long enough to tolerate a slow boot and short enough that a broken launch is discarded
quickly. This is `E-05`.

A **termination hook** is the mirror image: it holds the instance at `Terminating:Wait` so you can
drain it. By the time the hook runs, the group has already started deregistering the instance
from its target groups, and the target group's deregistration delay is counting down. Riverbend's
termination hook simply waits for in-flight requests to finish and ships the last log segment;
[doc 07](07-connections-timeouts-keepalive-and-draining.md) (`C-03`) covers the drain ordering in
full.

## Warm pools: paying a little to skip the slowest part of launch

Look at where `catalog-search`'s launch time goes. Of the **≈ 10 minutes 15 seconds** between
"the alarm fired" and "the application is ready" in the default timeline from
[doc 01](01-the-running-systems-and-their-numbers.md), the largest single term is the **4 minutes**
of downloading, loading and warming the index — larger than the alarm delay, larger than boot. No
scaling-policy tuning touches it. It is the cost of making a *new* machine into a `catalog-search`
machine.

A **warm pool** is a set of instances that have already been launched and initialised, and then
parked, so that a scale-out can take one from the pool instead of starting from nothing. The pool
sits beside the group: its instances are not `InService`, do not receive traffic, and do not count
toward desired capacity.

Each pool instance can be parked in one of three states, and the choice is a cost/latency trade:

| Pool state | What you pay while parked | What a scale-out still has to do |
|---|---|---|
| `Stopped` | EBS volumes only | Start the instance, boot the OS, start the JVM, read the index from its own EBS volume, warm caches |
| `Hibernated` | EBS volumes, including the saved memory image | Resume from the memory image — fast, but limited to instance families and memory sizes that support hibernation, with an encrypted root volume large enough to hold RAM |
| `Running` | The full instance price | Nothing — but you are now paying for idle instances, which is just over-provisioning with extra steps |

Riverbend parks `catalog-search` instances `Stopped`. The trick that makes this worthwhile is
that the launch hook runs when an instance *enters the pool* too (the `Warmed:Pending:Wait` state
in the lifecycle diagram), so each pool instance downloads its index onto its own EBS volume once,
at a quiet time, and then stops. When it is later started for a scale-out, the 14 GB is already on
local disk.

The comparison below shows only the instance-side terms (the alarm delay is the same either way
and is covered in [doc 12](12-scaling-policies-and-the-control-loop.md)). Compare the length of
the two bars: the warm-pool path removes the S3 download entirely and shrinks the load step,
because the index is read from a local volume instead of being fetched and unpacked.

```mermaid
gantt
    title catalog-search, instance side only - cold launch vs Stopped warm pool
    dateFormat mm:ss
    axisFormat %M:%S
    section Cold launch
    RunInstances to running :c1, 00:00, 45s
    Boot and JVM start :c2, after c1, 90s
    S3 download, load, warm-up :c3, after c2, 4m
    section Warm pool (Stopped)
    Start stopped instance :w1, 00:00, 40s
    Boot and JVM start :w2, after w1, 90s
    Read index from EBS, warm-up :w3, after w2, 70s
```

Cold: 0:45 + 1:30 + 4:00 = **6:15**. Warm: 0:40 + 1:30 + 1:10 = **3:20**. The warm pool saves
**2 minutes 55 seconds** per scale-out on the instance side alone.

### Why not just bake the index into the AMI?

It is the obvious alternative, and it does not work as well as it looks. An EBS volume created
from a snapshot (which is what an AMI's volumes are) is *lazily loaded*: blocks are fetched from
the snapshot in S3 the first time they are read. A freshly launched instance reading 14 GB from a
volume restored from an AMI pays roughly the S3 cost anyway, just hidden inside disk reads. The
fix for that is **Fast Snapshot Restore**, which is billed per snapshot per Availability Zone per
hour — at $0.75 per hour in us-east-1, three zones is `3 × $0.75 × 730 = $1,642.50` per month, for
one index version. A warm pool instance's volume, by contrast, was written by the instance itself
and is fully initialised.

### What the warm pool costs Riverbend

The pool is sized with two settings: a **minimum pool size** and a **maximum prepared capacity**
(desired capacity plus pool, combined). Riverbend sets minimum pool size **9** — one zone's worth
at peak, so an AZ evacuation can be backfilled from the pool — and maximum prepared capacity
**36**. The pool size is then `36 − desired`:

```
At the 04:00 trough:  desired 6  → pool = max(36 − 6, 9)  = 30 stopped instances
At the 20:00 peak:    desired 27 → pool = max(36 − 27, 9) = 9 stopped instances
```

Each stopped instance carries a 30 GB root volume and a 20 GB gp3 index volume provisioned at
1,000 MB/s (the extra throughput is what makes the 14 GB read take about 14 seconds instead of
`14,000 MB ÷ 125 MB/s = 112 s` at the gp3 baseline). At us-east-1 prices:

```
Storage:     (30 + 20) GB × $0.08/GB-month              = $4.00 per instance-month
Throughput:  (1,000 − 125) MB/s × $0.040/MB/s-month     = $35.00 per instance-month
Per parked instance                                      = $39.00 per month
Worst case, 30 parked all month: 30 × $39                = $1,170 per month
```

⚠️ Provisioned gp3 throughput is billed whether the instance is running or stopped, so the
throughput line is most of the cost. For comparison, one r7g.2xlarge running all month on demand
is about `$0.4284 × 730 = $313`. The whole worst-case pool costs less than four running instances,
and it removes nearly three minutes from every scale-out.

### When not to use a warm pool

If your instances become useful in under a minute — **a stateless Go service with a small binary,
for example** — a warm pool saves very little and adds a second place where stale configuration can
live (`E-08`). At the time of writing, AWS also does not support warm pools on groups that use a
mixed instances policy or launch Spot Instances; check the current documentation if that matters
to you, because it is the kind of restriction that gets lifted. Riverbend's `catalog-search` is
single-type, On-Demand, slow to warm, and on the critical path — the exact profile warm pools were
built for.

## Instance refresh: replacing the fleet without losing it

An **instance refresh** replaces every instance in the group with one built from the current
launch template version, in batches, while the group keeps serving. It is how you roll out a new
AMI or a new instance type to an ASG.

The settings that shape it:

- **Minimum healthy percentage** (default 90%) — the share of desired capacity that must stay
healthy during the refresh. It sets how many instances can be out at once.
- **Maximum healthy percentage** — available when you configure an **instance maintenance policy**
(introduced in late 2023). A value above 100% lets the group *launch replacements before
terminating* the old instances, so capacity never dips below desired.
- **Instance warmup** — how long after a new instance is healthy before the refresh counts it and
moves on.
- **Checkpoints** — pause after a percentage of instances are replaced, so you can watch metrics
before continuing.
- **Skip matching** — do not replace instances already on the target configuration (useful when
restarting a failed refresh).
- **Automatic rollback**, optionally triggered by **CloudWatch alarms** — if the refresh fails, or
a named alarm goes into `ALARM` during it, the group rolls back to the previous launch template
version.

The flow below is Riverbend's refresh for `catalog-search`. Follow the two exits from the
"alarm in ALARM?" decision: one continues to the next batch, the other rolls the whole group back
to the previous template version — which is why pinning a specific version (rather than `$Latest`)
matters: there must be a "previous" to return to.

```mermaid
flowchart TD
    S["start-instance-refresh\nv42 to v43"] --> B["Launch batch of replacements\n(max healthy 110%)"]
    B --> H{"New instances pass\nlaunch hook + ELB health?"}
    H -->|no| RB["Auto rollback\nto v42"]
    H -->|yes| WU["Instance warmup\n120 s"]
    WU --> AL{"Alarm catalog-search-p99\nor 5xx in ALARM?"}
    AL -->|yes| RB
    AL -->|no| TO["Terminate matching\nnumber of old instances"]
    TO --> CP{"Checkpoint reached?\n(20%, 50%)"}
    CP -->|yes| PA["Pause 15 min,\nwatch dashboards"]
    PA --> MORE
    CP -->|no| MORE{"Old instances\nremaining?"}
    MORE -->|yes| B
    MORE -->|no| DONE[Refresh successful]
    RB --> RBD["Group back on v42,\nnew instances replaced"]
```

The command Riverbend runs, with each preference justified:

```bash
aws autoscaling start-instance-refresh \
  --auto-scaling-group-name catalog-search-prod \
  --desired-configuration '{"LaunchTemplate":{"LaunchTemplateName":"catalog-search","Version":"43"}}' \
  --preferences '{
     "MinHealthyPercentage": 100,
     "MaxHealthyPercentage": 110,
     "InstanceWarmup": 120,
     "CheckpointPercentages": [20, 50, 100],
     "CheckpointDelay": 900,
     "SkipMatching": true,
     "AutoRollback": true,
     "AlarmSpecification": {"Alarms": ["catalog-search-p99-latency", "catalog-search-target-5xx"]}
   }'
```

`MinHealthyPercentage 100` with `MaxHealthyPercentage 110` means "never go below desired; you may
go up to 10% above it while replacing". At 27 instances that is batches of `floor(27 × 0.10) = 2`
new instances at a time; at the trough of 6 instances, 10% is 0.6, and the group still moves one
at a time. Riverbend also refuses to start refreshes between 18:00 and 22:00 Eastern, enforced by
a pipeline check, because a refresh that starts at 17:50 is still running at the peak (`E-02`).

## Mixed instances and Spot: choosing what to launch

`catalog-search` launches one instance type, On-Demand. Many groups should not. A **mixed
instances policy** lets one group launch from a list of instance types, as a blend of On-Demand
and Spot, using an **allocation strategy** to choose among them.

The vocabulary, because it is dense:

- **Spot Instance** — spare EC2 capacity sold at a discount, which EC2 can reclaim with a
**two-minute interruption notice**.
- **Capacity pool** — one instance type in one Availability Zone. Spot supply and interruptions are
per pool, so `c7g.4xlarge` in `use1-az2` can be scarce while `c7g.4xlarge` in `use1-az1` is
plentiful.
- **On-Demand base capacity** — the first *N* units that are always On-Demand.
- **On-Demand percentage above base** — the split for everything beyond the base.
- **Spot allocation strategy** — how the group picks pools for Spot: `price-capacity-optimized`
(recommended: pools with deep capacity, then lowest price among those), `capacity-optimized`
(deepest pools only), or `lowest-price` (cheapest *N* pools, where *N* is
`SpotInstancePools`).
- **Capacity Rebalancing** — when EC2 signals that a Spot instance is at elevated risk of
interruption (a **rebalance recommendation**, which often arrives before the two-minute
notice), the group proactively launches a replacement and then terminates the at-risk instance.
- **Instance weights** — how many "capacity units" each type counts as, so that one
`c7g.8xlarge` can count as two `c7g.4xlarge`.

Riverbend's Spot user among ASGs is `catalog-indexer`, the nightly batch group that builds the
14 GB index `catalog-search` loads. It is interruptible by design — a build that loses a worker
re-queues that worker's partition — and it runs 40 workers from 01:00 to 03:00. The decision path
below is how the group fills those 40 slots. Follow it from the top: the base is filled
On-Demand first, then the remainder is split, and only then does the allocation strategy choose
pools.

```mermaid
flowchart TD
    D["Desired 40 capacity units"] --> BASE["On-Demand base: 4 units\nalways On-Demand"]
    BASE --> REST["Remaining 36 units"]
    REST --> SPLIT{"On-Demand % above base = 0"}
    SPLIT --> SPOT["36 units Spot"]
    SPOT --> STRAT{"Allocation strategy"}
    STRAT -->|"price-capacity-optimized"| PCO["Pick pools with deep capacity,\nthen lowest price,\nacross 8 types x 3 AZs = 24 pools"]
    STRAT -->|"lowest-price, 2 pools"| LP["2 cheapest pools only\n(all eggs in two baskets)"]
    PCO --> SPREAD["Workers spread over many pools,\ninterruptions arrive one or two at a time"]
    LP --> HERD["Workers concentrated,\none pool reclaim takes half the fleet (E-03)"]
```

The difference between the two leaves is the subject of `E-03`. Spot interruptions are correlated
*within* a pool and largely uncorrelated *between* pools, so the number of pools you spread across
is the number that controls how much of the fleet a single reclaim takes.

## Scale-in: which instance dies

When desired capacity drops, the group must choose instances to terminate. It uses a **termination
policy**, and the default is a sequence of tie-breakers:

```mermaid
flowchart TD
    S["Desired drops 27 to 26"] --> P{"Any instance protected\nfrom scale-in?"}
    P -->|"exclude protected"| Z["Pick the AZ with the most\nunprotected instances"]
    Z --> A{"Mixed instances?\nAlign to allocation strategy"}
    A --> O["Prefer instances on the\noldest launch template version"]
    O --> B["Prefer instances closest\nto the next billing hour"]
    B --> R["Random among the rest"]
    R --> T["Terminate (runs terminate hook,\nderegisters from target groups)"]
```

You can replace the default with a list — `OldestInstance`, `NewestInstance`,
`OldestLaunchTemplate`, `AllocationStrategy`, `ClosestToNextInstanceHour` — or with a **custom
termination policy** backed by a Lambda function that returns the instance IDs to terminate. And
you can exempt instances entirely with **scale-in protection**, per instance or as a default for
new instances.

The first rule — balance zones — is usually the right one, because it preserves the "a third per
zone" property your capacity plan depends on. Scale-in protection is the tool people reach for
when a particular instance must not die (it is running a long job, it is the one being debugged),
and it is also how groups end up unable to scale in at all (`E-07`).

## Suspending processes: the emergency brake

An ASG is a set of background processes, and you can suspend each one independently:

| Process | What suspending it stops |
|---|---|
| `Launch` | No new instances (including replacements) |
| `Terminate` | No terminations (scale-in, unhealthy replacement) |
| `HealthCheck` | Health status is no longer updated |
| `ReplaceUnhealthy` | Unhealthy instances are marked but not replaced |
| `AZRebalance` | No cross-zone rebalancing |
| `AlarmNotification` | Scaling policies driven by alarms are ignored |
| `ScheduledActions` | Scheduled actions are ignored |
| `AddToLoadBalancer` | New instances are not registered with target groups |
| `InstanceRefresh` | Instance refreshes pause |

During an incident, suspending `ReplaceUnhealthy` (and often `AZRebalance`) is the single most
useful action an operator can take with an ASG: it stops the group from destroying instances that
are failing health checks for a reason outside themselves, which is how the death spiral in
`F-01` is broken. The danger is that suspensions persist silently until someone resumes them
(`E-06`).

```bash
# During an incident: stop the group from destroying instances that fail a deep health check.
aws autoscaling suspend-processes --auto-scaling-group-name catalog-search-prod \
  --scaling-processes ReplaceUnhealthy AZRebalance

# And afterwards — put this in the incident checklist, not in someone's memory.
aws autoscaling resume-processes --auto-scaling-group-name catalog-search-prod \
  --scaling-processes ReplaceUnhealthy AZRebalance
```

## The failure catalogue

### E-01 · ELB health check plus short grace period → launch/terminate loop

**What you see.** During a scale-out, the group's activity history fills with pairs of entries:
"Launching a new EC2 instance" followed about five minutes later by "Terminating EC2 instance …
because an ELB system health check failure". Desired capacity is 27, `GroupInServiceInstances`
oscillates, and `HealthyHostCount` on the target group never rises.

**Mechanism.** Before Riverbend added the launch hook, the group had ELB health checks with a
300-second grace period. Trace one instance:

```
t = 0:00   instance launched
t = 0:45   running → InService (no hook) → registered with target group
           grace period starts now; ALB health checks begin (they fail: no app yet)
t = 2:15   JVM up; index download and load begin
t = 5:45   grace period ends at 0:45 + 5:00
           ALB has seen 2 consecutive failures long ago → target is unhealthy
           ASG reads ELB health → instance unhealthy → terminate, launch replacement
t = 6:15   (the app would have been ready now: 0:45 + 1:30 + 4:00)
```

The instance is killed **30 seconds** before it would have become ready. Its replacement follows  
the same path. On a normal day boot is a little faster and the race i s won; on a day when S3 is  
slow or the index has grown, every new instance loses it, and the group never adds capacity.

**Confirm it.**

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name catalog-search-prod \
  --max-items 20 --query 'Activities[].[StartTime, StatusCode, Description, Cause]' --output table
# Look for "ELB system health check failure" in Cause, on instances < 10 minutes old.
```

**Recover.** Raise the grace period immediately (`update-auto-scaling-group --health-check-grace-period 600`), which lets the in-flight launches finish. If the group is
already deep in the loop, suspend `ReplaceUnhealthy` for the duration.

**Prevent.** Make `InService` mean "ready" with a launch lifecycle hook completed by the
application's own readiness check, as shown above. The grace period then only has to cover the
short window between registration and the first passing ALB check (a few health-check intervals),
and it stops being a race against boot time. Measure p99 ready time and alarm when it exceeds
70% of the hook's heartbeat timeout.

### E-02 · Instance refresh or AZ rebalance removes capacity at peak

**What you see.** p99 latency on `catalog-search` climbs at 20:10 with no traffic anomaly.
`GroupInServiceInstances` is below desired, and the activity history shows an instance refresh
in progress.

**Mechanism.** A refresh was started at 19:40 with `MinHealthyPercentage` lowered to 50% "to make
it go faster". At 27 desired, 50% healthy allows 13 instances out at once. Capacity left at peak:

```
27 − 13 = 14 instances × 380 req/s = 5,320 req/s capacity
Peak demand 4,560 req/s → 4,560 / 5,320 = 86% utilisation
```

86% is past the knee of the latency curve ([doc 15](15-capacity-planning-headroom-quotas-and-spot.md),
MicroservicesPOF's `N-01` in
[its capacity doc](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md)), and each replacement takes over six minutes to become useful. An AZ
rebalance after a zone recovers produces a milder version of the same thing: warm instances
terminated, cold ones launched, during whatever hour the zone happened to come back.

**Confirm it.** `aws autoscaling describe-instance-refreshes --auto-scaling-group-name catalog-search-prod` shows the running refresh and its preferences; the activity history shows
rebalance activities with cause "an instance was launched to aid in balancing the group's zones".

**Recover.** `cancel-instance-refresh` stops further batches; instances already replaced stay
replaced. Raise desired capacity temporarily to cover the gap.

**Prevent.** Use `MinHealthyPercentage 100` with `MaxHealthyPercentage` above 100 so replacement
is launch-before-terminate. Refuse refreshes in the peak window in the pipeline. Consider
suspending `AZRebalance` during the daily peak window with a scheduled automation, resuming it
after, so rebalancing happens at 03:00 rather than 20:00.

### E-03 · Spot interruptions concentrated in one capacity pool

**What you see.** `catalog-indexer` loses 20 of its 40 workers within two minutes at 01:40. The
nightly index build misses its 03:00 deadline, and `catalog-search` warm-pool instances load
yesterday's index.

**Mechanism.** The group used `lowest-price` with `SpotInstancePools: 2`, so all 36 Spot units
were in the two cheapest pools — say `c7g.4xlarge` in `use1-az1` and `use1-az4`. Spot reclaims
are correlated within a pool: when EC2 needs `c7g.4xlarge` capacity back in `use1-az1`, it takes
many instances at once. Half the fleet was in that pool.

**Confirm it.** EventBridge `EC2 Spot Instance Interruption Warning` events, grouped by instance
type and AZ, show the cluster. `describe-auto-scaling-groups` shows the allocation strategy and
pool count.

**Recover.** The group replaces interrupted capacity automatically if any pool has capacity;
re-run the failed partitions.

**Prevent.** `price-capacity-optimized` across at least 8 instance types (attribute-based instance
type selection makes this easy: "**4–8 vCPU Graviton, ≥ 16 GiB**, current generation"), all three
zones — 24 pools. Enable Capacity Rebalancing so replacements start on the rebalance
recommendation. Keep an On-Demand base sized for the work that must finish (Riverbend's 4 units
are enough to finish a build late rather than not at all). [Doc 15](15-capacity-planning-headroom-quotas-and-spot.md)
covers which tiers should never be on Spot.

### E-04 · Bad launch template version → every scale-out launches broken instances

**What you see.** Instances launched in the last hour fail their launch hook and are abandoned;
older instances are fine. Scale-out during the evening ramp adds nothing.

**Mechanism.** The group referenced `$Latest`. An engineer testing a new JDK created launch
template version 44 with a test AMI, intending to try it on a staging group. Production's next
launch used version 44. Because the hook timed out with `ABANDON`, each broken instance was
replaced by another broken one — the group was healthy by its own definition and was launching
garbage on a loop.

**Confirm it.** The `LaunchTemplate.Version` column in `describe-auto-scaling-instances` differs
between old and new instances; `describe-launch-template-versions --versions '$Latest'` shows who
created it and when.

**Recover.** Point the group at the last known-good version number; terminate the bad instances
(the group replaces them with good ones).

**Prevent.** Reference explicit version numbers. Change them only via instance refresh with
`AutoRollback` and an alarm specification. Restrict `ec2:CreateLaunchTemplateVersion` on
production templates to the deployment role.

### E-05 · Lifecycle hook stuck holds instances in Pending:Wait

**What you see.** Desired capacity is 27, `GroupInServiceInstances` is 9, `GroupPendingInstances`
is 18, and nothing changes for many minutes. The scaling policy has done its job; the group is not
launching anything more.

**Mechanism.** The launch hook script failed before calling `complete-lifecycle-action` — in the
real incident, an IAM policy change removed `autoscaling:CompleteLifecycleAction` from the instance
role. Each instance sat in `Pending:Wait` until the heartbeat timeout. Pending instances count
toward desired, so the group saw 27 instances and was satisfied. With the default 3,600-second
timeout, the 18 instances would have been abandoned after an hour, and 18 more would have been
launched into the same trap.

**Confirm it.**

```bash
aws autoscaling describe-auto-scaling-instances \
  --query 'AutoScalingInstances[?LifecycleState==`Pending:Wait`].[InstanceId, LaunchTemplate.Version]'
# On one instance: journalctl -u catalog-search-launch-hook  (look for AccessDenied)
```

**Recover.** Fix the cause, then complete the hook for the waiting instances yourself:
`complete-lifecycle-action --lifecycle-action-result CONTINUE --instance-id …` for each one whose
application is actually ready.

**Prevent.** Short heartbeat timeouts (Riverbend: 600 s, with heartbeats from the script while it
works). An alarm on `GroupPendingInstances > 0` for longer than the p99 ready time. A synthetic
launch in staging after every IAM change to the instance role.

### E-06 · Processes left suspended after an incident

**What you see.** Three weeks after an incident, an instance fails EC2 status checks during the
night and is not replaced. Or, worse: at the evening ramp, the target-tracking alarm goes to
`ALARM` and desired capacity does not move.

**Mechanism.** During the incident, an operator suspended `ReplaceUnhealthy` and
`AlarmNotification` — correctly — to stop the group fighting them. The incident ended; the
suspensions did not. Nothing about a suspended process is visible on a normal dashboard, and the
group still looks healthy.

**Confirm it.**

```bash
aws autoscaling describe-auto-scaling-groups \
  --query 'AutoScalingGroups[?length(SuspendedProcesses) > `0`].[AutoScalingGroupName, SuspendedProcesses[].ProcessName]'
```

**Recover.** `resume-processes`.

**Prevent.** Make "resume all suspended processes" a mandatory line in the incident-close
checklist ([doc 21](21-golden-defaults-and-checklists.md)). Run the query above as a scheduled
Config rule or a Lambda that alarms on any production group with a suspension older than
24 hours.

### E-07 · Scale-in protection left on stops scale-in and stalls instance refresh

**What you see.** After the evening peak, `catalog-search` stays at 27 instances all night.
The next morning's instance refresh reports it cannot proceed.

**Mechanism.** Someone set `NewInstancesProtectedFromScaleIn` on the group during a debugging
session, so every instance launched since then is protected. Scale-in cannot terminate protected
instances, and instance refresh will not replace them either. At 27 instances overnight instead of
6, the cost is `21 × $0.4284 × 8 h ≈ $72` per night — small, but the stalled refresh means the
fleet is also not getting patched.

**Confirm it.** `describe-auto-scaling-instances --query 'AutoScalingInstances[?ProtectedFromScaleIn==\`true]'`.

**Recover.** `set-instance-protection --no-protected-from-scale-in` for the affected instances and
clear the group default.

**Prevent.** Prefer `Standby` for debugging one instance. Alarm when the count of protected
instances in a production group exceeds zero for more than a day.

### E-08 · Warm pool instances carry a stale configuration

**What you see.** After a scale-out, a few instances serve results from yesterday's index, or
from an older application configuration. They are always instances that came from the warm pool.

**Mechanism.** Pool instances were initialised when they entered the pool, possibly days ago.
They carry whatever index, configuration file and application version existed then. Updating the
launch template does not touch them — only an instance refresh (which replaces pool instances
too) or pool recycling does.

**Confirm it.** Compare the index build ID reported by `/ready` on recently started instances with
the current one; check `LaunchTemplate.Version` on `Warmed:*` instances with
`describe-warm-pool`.

**Recover.** Terminate the stale serving instances; recycle the pool by temporarily setting its
minimum to 0 and maximum prepared capacity to desired, then restoring.

**Prevent.** Have the application refresh its index on start if the local copy is older than the
latest build (Riverbend: if older than 26 hours, download the delta before reporting ready).
Run an instance refresh — which covers pool instances — whenever the template changes, and
recycle the pool nightly after the index build completes.

### E-09 · Launch failures retried silently

**What you see.** Desired capacity rises; nothing launches. There is no alarm.

**Mechanism.** Every launch fails before an instance exists, so no instance-level signal fires.
Causes seen at Riverbend: the AMI in the template was deregistered by a cleanup job; the KMS key
used for EBS encryption had its key policy changed so the Auto Scaling service-linked role could
no longer use it; the instance profile was deleted and recreated with a new ARN. The group keeps
retrying with backoff, recording a failed activity each time.

**Confirm it.** `describe-scaling-activities` shows `StatusCode: Failed` with messages such as
`Client.InvalidKMSKey.InvalidState` or `The image id '[ami-…]' does not exist`.

**Recover.** Fix the reference and point the group at a template version that launches.

**Prevent.** Alarm on failed scaling activities (EventBridge emits `EC2 Instance Launch Unsuccessful` for Auto Scaling) and on `GroupDesiredCapacity − GroupInServiceInstances > 0` for
longer than the expected ready time (`O-04`). Protect AMIs referenced by any launch template
version that a production group uses.

### E-10 · Instance weights do not match real capacity

**What you see.** A mixed-instance group reports the desired number of capacity units, but the
fleet's real throughput is lower than planned, and target tracking adds more and more units.

**Mechanism.** Weights describe "capacity units per instance type" and the group trusts them
completely. Riverbend's `report-render` group weighted `m7g.4xlarge` as 2 and `m7g.2xlarge` as 1,
on vCPU count. But the workload is memory-bandwidth bound and the 4xlarge delivered only 1.6× the
throughput. When the allocation strategy preferred the 4xlarge (it was cheaper per unit), the
fleet had about `1.6 / 2 = 80%` of the throughput it believed it had.

**Confirm it.** Requests per instance, grouped by instance type, from your own metrics or ALB
access logs joined with instance metadata.

**Recover.** Correct the weights to measured throughput ratios.

**Prevent.** Derive weights from a load test per type, not from vCPU or memory ratios.

### E-11 · Lifecycle hook scripts that assume first boot break under warm pools

**What you see.** Instances that come out of the warm pool hang at `Pending:Wait` or re-download
the full index, adding minutes to every scale-out — the warm pool appears to do nothing.

**Mechanism.** With a warm pool, the launch hook fires **twice** for the same instance: once when
it enters the pool (`Warmed:Pending:Wait`) and once when it leaves the pool for service
(`Pending:Wait`). A script written for one-shot launches either repeats the full initialisation on
the second firing, or — if it uses a marker file written only on first boot — skips the step that
completes the hook and waits until timeout.

**Confirm it.** The instance metadata item `autoscaling/target-lifecycle-state` tells the script
which transition it is in (`Warmed:Stopped` versus `InService`); log it at the start of the hook
script and compare with the hook timings.

**Recover.** Complete the hook manually for instances whose application is ready.

**Prevent.** Branch on the target lifecycle state: when entering the pool, download and stop;
when entering service, verify freshness (`E-08`), start and complete. Test both paths in staging
with a pool of one.

## What to take away

1. An ASG is a reconciliation loop that converges on desired capacity continuously. It counts

   instances that are booting or waiting in hooks, it undoes manual fixes, and every input —
     policy, schedule, operator, health replacement — is equally authoritative.
2. Pin launch template versions by number and change them only through an instance refresh with

   automatic rollback. `$Latest` means anyone who creates a version is deploying to production.
3. Target-group registration happens when an instance enters `InService`. Without a launch hook,

   that is long before a slow-starting application is ready, which is what makes short grace
     periods destroy new capacity (`E-01`). A hook completed by the application's own readiness
     check makes `InService` mean "ready".
4. Keep lifecycle-hook heartbeat timeouts short (about twice the worst measured ready time) and

   send heartbeats while working; the 3,600-second default hides a stuck launch for an hour.
5. A warm pool removes the slowest term in a slow-starting service's launch. For `catalog-search`

   it saves 2 minutes 55 seconds per scale-out for at most about $1,170 a month — less than four
     running instances. It is not worth it for services that start in under a minute.
6. Use the instance maintenance policy (`MinHealthyPercentage 100`, `MaxHealthyPercentage` > 100)

   so refreshes and replacements launch before they terminate, and keep refreshes out of the peak
     window.
7. For Spot, the number of capacity pools you spread across controls how much of the fleet one

   reclaim takes. `price-capacity-optimized` across many types and all zones, with Capacity
     Rebalancing and an On-Demand base for work that must finish.
8. Suspending `ReplaceUnhealthy` is the most useful emergency action an ASG offers — and

   suspensions persist silently. Put "resume processes" in the incident-close checklist and alarm
     on suspensions older than a day.
9. The activity history is the ASG's truth. Failed launches, health replacements and rebalances

   all appear there and almost nowhere else; alarm on the gap between desired and in-service
     capacity, not only on the instances themselves.
