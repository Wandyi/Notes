# Serverless and Managed Scaling — Lambda, ECS, DynamoDB and Aurora, and the Ramp Rate Each One Hides

The previous three docs were about scaling things you can see: instances in an Auto Scaling group,
pods and nodes in a cluster. A large part of any AWS estate scales things you cannot see. You do
not launch Lambda execution environments, Fargate hosts, DynamoDB partitions or Aurora storage
nodes; you set a number — concurrency, task count, capacity units, replica count — and AWS does the
rest. It is easy to conclude from this that managed services "just scale", and for steady growth
they do. The trouble is that **every one of them has a ramp rate**, a limit on how fast the number
can rise, and those ramp rates are written in different places, in different units, and are almost
never on the architecture diagram.

That matters because of the collection's sixth thesis: nothing reactive follows a 100× step in ten
seconds. Gateline's onsale — **5,000 requests/second to 500,000 in 10 seconds** at a published time —
is the clearest test. Every managed service on its request path has a ramp, and the onsale is
faster than all of them. The design that survives is the one that **pre-provisions every layer
before the event and converts the remaining spike into a queue**, and to do that you have to know
each layer's ramp.

So this doc goes service by service, in the order a request meets them: Application Auto Scaling
(the shared engine underneath most of them), Lambda, the SQS-to-Lambda path, ECS and Fargate,
DynamoDB, Aurora, and API Gateway's throttles. For each it derives the number that limits how fast
capacity can arrive, and then catalogues what happens when demand arrives faster.

## Application Auto Scaling: one engine behind many services

Most AWS services that scale "a number" do it through **Application Auto Scaling**, a service that
is to them what EC2 Auto Scaling is to instance groups. You register a **scalable target** — a
resource ID plus a **scalable dimension** plus minimum and maximum — and attach the same kinds of
policy you met in [doc 12](12-scaling-policies-and-the-control-loop.md): target tracking, step,
scheduled, and (for some services, such as ECS) predictive.

The diagram shows the dimensions this doc uses. The point to take from it is that the policy
engine is shared, so the alarm delays from doc 12 apply here too — but the **actuator on the right
is different for every service**, and so is its ramp.

```mermaid
flowchart LR
    subgraph Policies["Application Auto Scaling policies"]
        TT[Target tracking]
        ST[Step]
        SC[Scheduled]
        PR["Predictive\n(ECS)"]
    end
    ENG{"Scalable target\nmin, max, current"}
    TT --> ENG
    ST --> ENG
    SC --> ENG
    PR --> ENG
    ENG --> ECS["ecs:service:DesiredCount\nGateline seat-service"]
    ENG --> DDB["dynamodb:table:WriteCapacityUnits\nprovisioned tables"]
    ENG --> AUR["rds:cluster:ReadReplicaCount\nRiverbend orders-db"]
    ENG --> LPC["lambda:function:ProvisionedConcurrency\nGateline token-mint alias"]
    ECS --> R1["Ramp: task launch and image pull,\nplus EC2 capacity if not Fargate"]
    DDB --> R2["Ramp: alarm delay,\nplus daily decrease limits"]
    AUR --> R3["Ramp: about 10 minutes\nper new reader"]
    LPC --> R4["Ramp: minutes until\nenvironments are READY"]
```

```bash
# Everything Application Auto Scaling manages in this account and Region, by service:
for ns in ecs dynamodb rds lambda; do
  aws application-autoscaling describe-scalable-targets --service-namespace $ns \
    --query 'ScalableTargets[].[ResourceId, ScalableDimension, MinCapacity, MaxCapacity]' --output table
done
```

## Lambda: concurrency is rate multiplied by duration

### The one formula

Lambda bills and limits by **concurrency**: the number of requests being processed at the same
moment, each in its own **execution environment** (an isolated runtime that handles one request at
a time). How much concurrency a workload needs follows directly from Little's law — the average
number of things in a system equals arrival rate multiplied by time spent in it:

```
concurrency = requests per second × average duration in seconds
```

Three Lambda workloads in this collection, worked:

```
Riverbend image-resize, average:   300 images/s × 1.8 s       =    540 concurrent
Riverbend image-resize, burst:   4,000 images/s × 1.8 s       =  7,200 concurrent
Gateline token-mint (admission):   250 users/s  × 0.05 s      =   12.5 concurrent
Gateline token check (the trap): 500,000 req/s  × 0.02 s      = 10,000 concurrent
```

The last line is the design Gateline rejected, and the reason is the subject of the next section.

### The execution environment lifecycle, and where cold starts come from

A **cold start** is the time to create a new execution environment: download the code, start the
runtime, run your initialisation code outside the handler. It happens whenever Lambda needs more
environments than it has idle ones. The state diagram shows the lifecycle. Notice that the only
path into `Invoke` that avoids `Init` is reuse of an `Idle` environment — so any increase in
concurrency beyond the idle pool pays cold starts, and any *rapid* increase pays them all at once.

```mermaid
stateDiagram-v2
    state "Init (cold start)" as Init
    state "Provisioned, initialised" as Prov
    [*] --> Init : concurrency rises beyond idle pool
    [*] --> Prov : provisioned concurrency allocated ahead
    Prov --> Invoke : request arrives, no init
    Init --> Invoke : handler runs
    Invoke --> Idle : response returned, environment frozen
    Idle --> Invoke : next request reuses it
    Idle --> Shutdown : idle too long or Lambda reclaims it
    Shutdown --> [*]
```

### How fast Lambda adds concurrency

Two limits govern it, and both are easy to forget until an event:

- **Per-function scaling rate.** Since late 2023 (⚠ **version**), each function can add **1,000
execution environments every 10 seconds**, independently of other functions, until it reaches the
account limit. Unused rate is not banked: a quiet 10 seconds does not let the next 10 seconds add
2,000. (AWS describes the refill as a best-effort continuous rate, so the stepwise arithmetic below
is an approximation.)
- **Account concurrency.** All functions in a Region share one limit, **1,000 by default**, raisable
through Service Quotas to tens of thousands. Riverbend's us-east-1 limit is **10,000**.

Now apply them to Gateline's rejected design: validating the admission token in a Lambda function
on every request. Before the onsale, baseline traffic is 5,000 req/s × 0.02 s = **100** concurrent.
At 10:00:00 demand becomes 500,000 req/s, which needs 10,000. Assume the account limit has already
been raised well above 10,000 (with the default of 1,000 the function would simply stop at 1,000).
Stepping the ramp in 10-second intervals:

```
Interval     Concurrency available   Served (÷ 0.02 s)   Throttled of 500,000/s
0–10 s              100                  5,000/s             99%
10–20 s           1,100                 55,000/s             89%
20–30 s           2,100                105,000/s             79%
 …                  …                     …                   …
90–100 s          9,100                455,000/s              9%
100 s +          10,000                500,000/s              0%

Average concurrency over the first 100 s = (10 × 100 + 1,000 × (0+1+…+9)) / 10 = 4,600
Average served = 4,600 × 50 = 230,000 req/s → 270,000 req/s throttled × 100 s ≈ 27 million requests
```

The chart shows the same thing: the flat line is what the onsale needs, the rising line is what
Lambda can supply. The area between them in the first 100 seconds — roughly 54% of all requests — is
the throttling.

```mermaid
xychart-beta
    title "Gateline token check in Lambda - concurrency needed vs available"
    x-axis "seconds after 10:00:00" [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110]
    y-axis "concurrent executions" 0 --> 11000
    line [10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000]
    line [100, 1100, 2100, 3100, 4100, 5100, 6100, 7100, 8100, 9100, 10000, 10000]
```

Gateline's actual design moves the per-request check to **CloudFront Functions**, which run at the
edge with no per-function concurrency ramp to manage, and keeps Lambda only for minting tokens at
the admission rate — 12.5 concurrent, which no ramp can trouble. This is the general pattern: **put
per-request work at the layer with no ramp, and put Lambda behind the admission control, where its
rate is something you set.**

### Reserved, provisioned and maximum concurrency: three different knobs

Lambda has three concurrency settings with similar names and different jobs. Getting them confused
is the most common Lambda scaling mistake in design reviews.

- **Reserved concurrency** on a function both **guarantees** it that many environments (no other
function can take them) and **caps** it there. It is free. AWS keeps at least 100 of the account's
concurrency unreserved for everything else.
- **Provisioned concurrency** keeps that many environments **initialised in advance** on a published
version or alias. Requests up to that number never see a cold start and never wait on the scaling
ramp; requests beyond it spill over to normal on-demand scaling. It is billed for every hour it is
allocated, and allocating it takes time — minutes, not seconds — so you schedule it ahead and check
that it reports `READY`.
- **Maximum concurrency** on an **SQS event source mapping** caps how many concurrent invocations
that one queue can drive (between 2 and 1,000). It is the right way to limit a queue consumer,
because excess messages simply wait in the queue instead of being throttled and retried.

The decision tree is how to pick. Follow the question you are actually trying to answer: "protect
something downstream", "protect this function from others", or "remove latency".

```mermaid
flowchart TD
    Q{"What problem are you solving?"} -->|"a downstream system\ncannot take more load"| D1{"Is the function\nfed by SQS?"}
    D1 -->|yes| MC["Event source maximum concurrency\n(messages wait in queue)"]
    D1 -->|"no, synchronous"| RC1["Reserved concurrency as a cap\n(callers see 429 throttles,\nthey must back off)"]
    Q -->|"other functions might\nstarve this one"| RC2["Reserved concurrency\nas a guarantee"]
    Q -->|"cold starts or the scaling\nramp hurt a known peak"| PC["Provisioned concurrency\non an alias, scheduled ahead,\nverify READY"]
    Q -->|"demand is 100x in seconds"| EDGE["Move per-request work to a\nlayer with no ramp, and admit\ntraffic at a rate you choose"]
```

```bash
# Gateline: provisioned concurrency for the token-mint alias, raised 20 minutes before onsale.
aws application-autoscaling register-scalable-target --service-namespace lambda \
  --resource-id function:gl-token-mint:live \
  --scalable-dimension lambda:function:ProvisionedConcurrency --min-capacity 0 --max-capacity 100
aws application-autoscaling put-scheduled-action --service-namespace lambda \
  --resource-id function:gl-token-mint:live \
  --scalable-dimension lambda:function:ProvisionedConcurrency \
  --scheduled-action-name onsale-2026-12-05 --schedule 'at(2026-12-05T09:40:00)' \
  --timezone America/New_York --scalable-target-action MinCapacity=50,MaxCapacity=100
# Verify before T−10 min:
aws lambda get-provisioned-concurrency-config --function-name gl-token-mint --qualifier live \
  --query '[Status, AllocatedProvisionedConcurrentExecutions]'
```

Fifty provisioned environments for a measured need of 12.5 is four times the requirement; for a
function this small that margin costs a few dollars and removes any question about cold starts at
10:00:00.

## SQS to Lambda: the queue as a shock absorber

Riverbend's `image-resize` is the opposite of Gateline's onsale. Its bursts — a large seller
bulk-uploading 1.2 million images over 5 minutes, **4,000 images/s** — are unannounced and do not
need to be processed instantly. The design goal is not "keep up" but "never hurt anything else while
catching up". The queue makes that possible.

When Lambda reads from SQS through an **event source mapping** (ESM — the managed poller that reads
batches from the queue and invokes your function), the poller scales on its own ramp: in the default
mode it adds up to **300 concurrent invocations per minute** while messages remain, up to a default
ceiling of **1,250** for that mapping. A **provisioned mode** for the mapping scales faster and
higher, at extra cost. And **maximum concurrency** caps it at a number you choose.

Riverbend sets maximum concurrency to **1,000**, because each invocation writes image metadata to
`catalog-db`. The flow below shows each limit where it applies. Read it left to right and notice that
the only unbounded box is the queue — every other box has a cap, and the queue is where the
difference between arrival rate and processing rate is allowed to accumulate.

```mermaid
flowchart LR
    S3["S3 uploads\nburst 4,000/s"] --> Q[("SQS image-resize\nbacklog absorbs the gap")]
    Q --> ESM["Event source mapping\n+300 concurrency per minute\nmaximum concurrency 1,000"]
    ESM --> L["Lambda image-resize\n1.8 s per image\nreserved concurrency 1,000"]
    L --> PX["RDS Proxy\nmultiplexes onto\nat most 40% of max_connections"]
    PX --> DB[("catalog-db\nmax_connections 1,500")]
    L -->|"failed batch items"| Q
    Q -->|"after 5 receives"| DLQ[("image-resize-dlq")]
```

The arithmetic of a burst, with the cap in place:

```
Processing rate at the cap:    1,000 / 1.8 s = 556 images/s
Ramp from average to the cap:  (1,000 − 540) / 300 per minute ≈ 1.5 minutes
During the 5-minute burst:     arrived 4,000 × 300 s = 1,200,000
                               processed ≈ 556 × 300 s = 166,800
                               queued ≈ 1,033,200 (≈ 1.03 million)
After the burst:               normal 300/s keeps arriving, so backlog shrinks at 556 − 300 = 256/s
Drain time:                    1,033,200 / 256 ≈ 4,036 s ≈ 67 minutes
```

Sixty-seven minutes for thumbnails to appear is a product decision Riverbend made on purpose: the
seller's listings go live with a placeholder image, and `catalog-db` never sees more than the proxy's
pool. The alternative — no cap — would have driven concurrency toward 7,200 and is `S-02`.

Two settings that make this path safe, both easy to miss:

- **Visibility timeout at least six times the function timeout.** A message is hidden from other
consumers while being processed; if processing (including retries inside a batch) outlasts the
visibility timeout, the message reappears and is processed twice. AWS recommends six times the
function timeout for SQS event sources.
- **Partial batch responses** (`ReportBatchItemFailures`), so that one bad image in a batch of ten
returns only that message to the queue rather than all ten.

## ECS and Fargate: tasks, and the capacity underneath them

**ECS service auto scaling** uses Application Auto Scaling on the service's desired task count, with
predefined metrics for average CPU, average memory and `ALBRequestCountPerTarget`. Gateline's
`seat-service` tracks request count per target: each 1 vCPU / 2 GB Fargate task serves **150 req/s**
measured, the target is 60% of that, 90 req/s, so the target value is `90 × 60 = 5,400` requests per
target per minute.

ECS publishes service CPU and memory at 60-second resolution by default and can be configured for
20-second resolution to scale faster; the alarm arithmetic from doc 12 otherwise applies unchanged.
What differs is the actuator.

**On Fargate**, there are no instances to scale: each task gets its own isolated compute. A task
still has to be placed, have its image pulled, start, and pass its health checks — typically tens of
seconds, dominated by image size — and ECS and Fargate apply launch-rate quotas per Region and per
service. Check the current values in Service Quotas before relying on a service going from 20 to 180
tasks in a minute.

**On EC2-backed ECS**, tasks need instances with room, and that capacity comes from an Auto Scaling
group attached as a **capacity provider** with **managed scaling**. ECS computes a metric called
`CapacityProviderReservation`:

```
CapacityProviderReservation = (instances needed for all tasks, including those waiting) / (instances running) × 100
```

and target-tracks it against a **target capacity** you choose. A target of 100 means "no spare
instances": every new task waits for a new instance. A target of 80 means "keep about 20% spare", so
new tasks usually place immediately. The flow below is what happens when a service scales out on
EC2-backed capacity. Follow the loop on the right: it is a second control loop, with the full
instance launch time from [doc 11](11-ec2-auto-scaling-groups-in-depth.md) as its dead time, sitting
inside the first.

```mermaid
flowchart TD
    A["Service auto scaling\nraises desired tasks 60 to 90"] --> B{"Room on existing\ninstances?"}
    B -->|yes| P["Tasks placed,\nimage pull, start, health check"]
    B -->|no| W["30 tasks PROVISIONING\n(waiting for capacity)"]
    W --> M["CapacityProviderReservation\nrises above target"]
    M --> G["Managed scaling raises\nASG desired capacity"]
    G --> I["Instances launch, boot,\nregister with the cluster"]
    I --> P
    P --> S["Tasks registered with\ntarget group, serving"]
```

Gateline chose Fargate for `seat-service` precisely to remove that inner loop for the onsale; the
cost of the choice is a higher per-vCPU price on every ordinary day.

### Pre-scaling for the onsale

Reactive ECS scaling from 5,000 req/s of baseline to the onsale's 14,000 req/s at the ALB would take
several minutes it does not have. So Gateline schedules it, along with every other layer. Derive the
task count first:

```
ALB load during onsale:      9,000 req/s from admitted users + 5,000 baseline = 14,000 req/s
At 100% of task capacity:    14,000 / 150 = 93.3 → 94 tasks
At the 60% target:           14,000 / 90  = 155.6 → 156 tasks
Scheduled minimum:           180 tasks (156 plus margin for a lost AZ's share during placement)
```

The Gantt chart is Gateline's pre-scaling plan for an onsale at 10:00, from T−65 minutes. Each bar
starts when that layer must be *in place*, not when it is requested — the LCU reservation, for
instance, is requested at least a day ahead ([doc 03](03-application-load-balancer-in-depth.md),
`A-01`) and only *verified* here. Read down the left: every layer on the request path has a bar, and
the latest one is still ten minutes before the onsale.

```mermaid
gantt
    title Gateline onsale pre-scaling plan, onsale at 10:00
    dateFormat HH:mm
    axisFormat %H:%M
    section Edge and LB
    Verify ALB LCU reservation active :v1, 08:55, 75m
    Waiting room page cached at CloudFront :v2, 09:15, 55m
    section Data
    DynamoDB warm throughput raised to 20,000 writes/s :d1, 09:00, 70m
    section Compute
    ECS seat-service min 180 tasks :c1, 09:30, 40m
    Lambda token-mint provisioned concurrency 50 :c2, 09:40, 30m
    section Go or no-go
    Check every layer, then open admission :g1, 09:50, 10m
    Onsale opens :milestone, m1, 10:00, 0m
```

What all of this costs is worth stating, because "pre-scaling is expensive" is the usual objection:

```
Fargate price (us-east-1, approx.): $0.04048 per vCPU-hour + $0.004445 per GB-hour
One 1 vCPU / 2 GB task-hour:        $0.04048 + 2 × $0.004445 = $0.0494
180 tasks for the 2-hour window:    360 task-hours × $0.0494 ≈ $17.78
```

Under eighteen dollars of compute to protect an onsale of 100,000 seats. The expensive part of
pre-scaling is the coordination, not the capacity.

## DynamoDB: on-demand is not unlimited, it is "twice what you did before"

**On-demand capacity mode** charges per request and has no capacity to configure, which leads people
to treat it as infinitely elastic. It is not. An on-demand table can instantly serve traffic up to its
**warm throughput** — the throughput it is prepared to handle immediately — and beyond that it scales,
but throttles while it does. The rules, as AWS documents them:

- A table absorbs up to **double its previous peak** instantly; throttling can occur if you exceed
double the previous peak **within 30 minutes**. A sustained new level becomes the new previous peak.
- A new on-demand table starts with warm throughput of **4,000 writes/s and 12,000 reads/s**.
- Since **November 2024** (⚠ **version**), you can **pre-warm** a table by raising its warm
throughput ahead of a known event. Raising it is charged.

Gateline's `seat-inventory` table sees a sustained normal peak of **600 writes/s**. The onsale's
*logical* write rate is modest:

```
Users in the purchase flow:        45,000 (250 admitted per second × 180 s)
Writes per user (holds, releases, the order): about 7 over 3 minutes
Logical writes:                    45,000 × 7 / 180 s = 1,750 writes/s
```

But many users click the same best seats at the same moment, and a conditional write that fails
because someone else claimed the seat first still consumes write capacity — and the client retries on
the next seat. During the last onsale that contention multiplied 1,750 logical writes into a measured
**18,000 write requests/s** in the first minutes, 30 times the normal peak. The chart compares what
the table could serve instantly with what the onsale asked for.

```mermaid
xychart-beta
    title "seat-inventory writes per second - ceilings vs onsale demand"
    x-axis ["normal peak", "2x normal peak", "warm default", "onsale demand", "pre-warmed"]
    y-axis "writes per second" 0 --> 21000
    bar [600, 1200, 4000, 18000, 20000]
```

Without pre-warming, the ceiling is the table's warm throughput of 4,000 writes/s (the higher of its
initial value and double its previous peak), so roughly `18,000 − 4,000 = 14,000` writes/s would be
throttled while DynamoDB scaled — at exactly the moment every user is clicking a seat. With warm
throughput raised to 20,000 writes/s an hour before, the table serves the burst immediately.

```bash
aws dynamodb update-table --table-name seat-inventory \
  --warm-throughput WriteUnitsPerSecond=20000,ReadUnitsPerSecond=40000
aws dynamodb describe-table --table-name seat-inventory --query 'Table.WarmThroughput'
```

Warm throughput is a table-level property, and it does nothing for the other limit: a **single
partition** serves at most **1,000 write units and 3,000 read units per second**, so a single hot item
— a counter for "seats left in Floor A" updated by every hold — throttles at 1,000 writes/s however
warm the table is (`S-09`).

**Provisioned capacity mode** with auto scaling is the other option: Application Auto Scaling
target-tracks consumed capacity as a percentage of provisioned (70% is the common target). It reacts
on the alarm timescale from doc 12 — minutes — and DynamoDB limits how many times per day you can
*decrease* provisioned capacity, so an aggressive scale-in can leave you paying for capacity until the
next allowed decrease. Provisioned mode is cheaper for steady, predictable traffic and worse for
spikes.

## Aurora: replicas take minutes, and connections do not move

Riverbend's `orders-db` (Aurora PostgreSQL, one writer and two readers) has **Aurora replica auto
scaling**: Application Auto Scaling on `rds:cluster:ReadReplicaCount`, minimum 2, maximum 6, target
60% average reader CPU. It works, on its own timescale: Riverbend measures **about 10 minutes** from
the policy deciding to add a reader to that reader accepting connections. That rules it out as a
response to anything faster than a slow daily ramp (`S-05`).

There is a second, quieter problem, and it is the collection's seventh thesis appearing in a database:
the **reader endpoint** balances *connections*, not queries. It is a DNS name that resolves to the
readers in rotation, so a new reader receives only the connections that are opened *after* it joins.
Application connection pools that hold connections for hours keep sending every query to the old
readers. The sequence shows it.

```mermaid
sequenceDiagram
    participant APP as checkout-api pods (pools)
    participant DNS as Reader endpoint DNS
    participant R1 as reader-1 (busy)
    participant R2 as reader-2 (busy)
    participant R3 as reader-3 (new)
    Note over R1,R2: CPU above 60%, auto scaling adds reader-3 (about 10 min)
    R3->>DNS: joins reader endpoint rotation
    APP->>R1: queries on existing pooled connections
    APP->>R2: queries on existing pooled connections
    Note over R3: idle, existing pools never re-resolve DNS
    APP->>DNS: new connection only when a pool grows or recycles
    DNS-->>APP: reader-3 address
    APP->>R3: first queries, minutes or hours later
```

The fixes are on the client side: a maximum connection lifetime in the pool (Riverbend uses 10
minutes, so load redistributes within one lifetime of a new reader joining), or a **proxy layer that
balances per query.**

## API Gateway: a throttle you did not set

If a request path goes through **Amazon API Gateway**, it meets an account-level throttle before any
of your scaling: by default **10,000 requests per second** steady-state per Region per account, with a
**burst of 5,000** — a token bucket, where the bucket holds 5,000 tokens and refills at 10,000 per
second. Requests over the limit get HTTP 429. Per-stage, per-method and usage-plan limits can be
lower. For Gateline, 500,000 req/s through API Gateway would have been throttled to 10,000 regardless
of what sat behind it, which is one more reason the onsale's per-request work runs at CloudFront
(`S-10`).

## The failure catalogue

### S-01 · Lambda burst ramp throttles a step spike

**What you see.** At the moment of a step in traffic, a synchronously invoked function returns
`TooManyRequestsException` (HTTP 429 to callers) for one to two minutes, then recovers on its own.
`Throttles` spikes while `ConcurrentExecutions` climbs in a straight line.

**Mechanism.** The per-function scaling rate of 1,000 environments per 10 seconds. For Gateline's
rejected token-check design, the ramp from 100 to 10,000 took about 100 seconds and throttled about
27 million requests (derived above). The account limit, if not raised, caps the ramp lower still.

**Confirm it.** `ConcurrentExecutions` rising by about 1,000 per 10 seconds while `Throttles` is
non-zero; account-level `ClaimedAccountConcurrency` near the limit if the account cap is involved.

**Recover.** The ramp completes by itself; callers that retry with backoff recover. Do not add
retries without backoff — they add load to the throttled function.

**Prevent.** For a known step: provisioned concurrency sized to the peak, allocated and `READY`
before the event. For a 100× step: move per-request work to a layer without a ramp (CloudFront
Functions, the ALB itself) and put Lambda behind admission control.

### S-02 · Lambda scales and exhausts the database's connections

**What you see.** A burst of S3 uploads is followed within a minute or two by errors from every
service that uses `catalog-db`: `FATAL: remaining connection slots are reserved`. The image-resize
function's own errors are a small part of the total.

**Mechanism.** Before Riverbend added the cap and RDS Proxy, every `image-resize` execution
environment opened its own database connection. The burst needed 7,200 concurrent environments;
`catalog-db`'s `max_connections` is 1,500. Lambda scaled exactly as designed and the database ran out
of connections for everyone. This is the serverless version of `F-03`: a stateless tier scaling into a
stateful tier's fixed limit.

**Confirm it.** `DatabaseConnections` on the Aurora cluster at its maximum, coinciding with
`ConcurrentExecutions` for the function.

**Recover.** Set the function's reserved concurrency low (for example 200) immediately; it takes
effect within seconds and stops new environments.

**Prevent.** Cap concurrency where the queue can absorb the difference (SQS maximum concurrency, as
above). Put ***RDS Proxy between Lambda and the database*** with `MaxConnectionsPercent` set so the proxy's
pool cannot exceed what the database can spare. Derive the cap from the downstream limit, not from
the function's needs.

### S-03 · One function consumes the account's concurrency

**What you see.** Functions that have nothing to do with the incident start throttling: Riverbend's
`order-confirmation-email` and `payment-webhook-receiver` return 429s during an image burst.

**Mechanism.** ++Account concurrency is shared by every function in the Region++. Before reserved
concurrency was set, `image-resize` climbing toward 7,200 consumed most of the 10,000 account limit,
and the payment webhook — which needs only about 40 concurrent, but needs them always — found nothing
left at its own small peak.

**Confirm it.** Throttles on several unrelated functions at the same time, while one function's
`ConcurrentExecutions` dominates the account total.

**Recover.** Reserved concurrency on the greedy function, applied immediately.

**Prevent.** Reserve concurrency for critical functions (guarantee) and cap bulk functions (limit).
Riverbend reserves 200 for `payment-webhook-receiver` and caps `image-resize` at 1,000. Alarm on
account `ClaimedAccountConcurrency` above 80% of the limit.

### S-04 · DynamoDB on-demand throttles beyond 2× previous peak

**What you see.** In the first minutes of an onsale, `WriteThrottleEvents` on `seat-inventory` spikes
and seat holds fail, though the table is on-demand and "cannot run out of capacity".

**Mechanism.** On-demand serves instantly up to its warm throughput — for this table 4,000 writes/s,
the higher of the initial value and double the previous sustained peak of 600 — and throttles beyond
that while it scales. The onsale asked for 18,000 writes/s, so about 14,000 per second were throttled
during the scale-up.

**Confirm it.** `describe-table --query Table.WarmThroughput` before the event shows the ceiling;
`WriteThrottleEvents` and `ConsumedWriteCapacityUnits` during it show the gap.

**Recover.** DynamoDB scales on its own within minutes; clients with exponential backoff and jitter
recover. The onsale's first minutes are not recoverable.

**Prevent.** Raise warm throughput to above the expected peak at least an hour before a known event.
Measure write amplification from contention (failed conditional writes) in a load test; it is what
turned 1,750 logical holds per second into 18,000 write requests.

### S-05 · Aurora replica auto scaling is too slow for a spike

**What you see.** Reader CPU on `orders-db` hits 95% during a flash sale; auto scaling adds a reader;
the reader starts serving about 10 minutes later, after the sale's peak has passed.

**Mechanism.** Creating an Aurora replica means provisioning an instance and attaching it to the
cluster volume, which Riverbend measures at about 10 minutes. And even once it joins, pooled
connections do not move to it (the sequence above).

**Confirm it.** The scaling activity timestamps (`describe-scaling-activities --service-namespace rds`) against the reader's first non-zero `DatabaseConnections`.

**Recover.** Shed read load: serve product pages from cache with longer TTLs, disable non-essential
read paths.

**Prevent.** Treat replica auto scaling as a tool for slow daily ramps. For events, add readers by
scheduled action an hour ahead. **Set a maximum connection lifetime in application pools so new readers
receive load within minute**s. For read spikes measured in seconds, cache in front of the database.

### S-06 · SQS maximum concurrency above reserved concurrency → throttled messages and retries

**What you see.** Messages from `image-resize` land in the dead-letter queue during a burst even
though the function code never failed. Lambda metrics show throttles for an SQS-triggered function.

**Mechanism.** The event source mapping's maximum concurrency was set to 1,000 while the function's
reserved concurrency was 600. The poller invoked up to 1,000 at once; Lambda throttled the excess;
throttled batches went back to the queue and counted as receives; after five receives (the redrive
policy) they moved to the DLQ. AWS's guidance is that reserved concurrency must be at least the total
maximum concurrency of all SQS sources on the function.

**Confirm it.** `Throttles` on the function together with `ApproximateNumberOfMessagesVisible` on the
DLQ rising; compare the mapping's `ScalingConfig.MaximumConcurrency` with the function's reserved
concurrency.

**Recover.** Raise reserved concurrency to match (or lower maximum concurrency); redrive the DLQ.

**Prevent.** Set both in the same module from one variable. Alarm on any message reaching the DLQ.

### S-07 · Provisioned concurrency that never takes effect

**What you see.** Cold starts and throttles at a scheduled event, although provisioned concurrency
"was configured".

**Mechanism.** Two Gateline near-misses. In the first, provisioned concurrency was attached to
version 41 while the API invoked alias `live`, which pointed to version 42 after a late deploy — the
42 environments were on-demand. In the second, the scheduled action fired at 09:58, and allocation
was still `IN_PROGRESS` at 10:00.

**Confirm it.** `get-provisioned-concurrency-config` for the exact qualifier the caller invokes;
`ProvisionedConcurrencySpilloverInvocations` above zero during the event.

**Recover.** Nothing in time for the event; afterwards, fix the qualifier.

**Prevent.** Attach provisioned concurrency to the alias callers use, never to a version number.
Schedule it at least 20 minutes ahead and make `Status = READY` a go/no-go check.

### S-08 · ECS scale-out waits on EC2 capacity

**What you see.** `seat-service` (in a staging rehearsal on EC2-backed ECS) shows 30 tasks in
`PROVISIONING` for several minutes after a scale-out; the service's desired count is right and its
running count lags.

**Mechanism.** The capacity provider's target capacity was 100%, meaning "no spare instances". Every
new task waited for the inner loop — managed scaling raising the ASG, instances launching, booting and
registering — whose dead time is the full instance path from doc 11.

**Confirm it.** `CapacityProviderReservation` above 100 in CloudWatch; tasks with
`lastStatus = PROVISIONING`.

**Recover.** Raise the ASG's desired capacity directly.

**Prevent.** A target capacity below 100 (Riverbend's ECS clusters use 80) so a scale-out normally
places on spare instances; Fargate for event-driven services where the inner loop is unaffordable;
scheduled minimums for known events.

### S-09 · DynamoDB hot partition — scaling the table does not fix a hot key

**What you see.** Throttling on `seat-inventory` with consumed capacity far below the table's
throughput; CloudWatch Contributor Insights shows one partition key taking most writes.

**Mechanism.** An early design kept a `remaining` counter per section (`pk = EVENT#8812#SECTION#FLOOR-A`)
and decremented it on every hold. A single item lives in one partition, and one partition serves at
most 1,000 write units per second. Floor A was the most popular section, so its counter took about
6,000 write attempts per second at the onsale's start — six times what any amount of table capacity
could give one key.

**Confirm it.** Contributor Insights for DynamoDB (most-throttled keys); throttles with
`ConsumedWriteCapacityUnits` well below warm throughput.

**Recover.** Nothing quick; reduce contention by slowing admission to that section.

**Prevent.** Model per-seat items (one item per seat, conditional write to claim it) so writes spread
across many keys; derive section availability from a periodically aggregated view, not a hot counter.

### S-10 · API Gateway's account throttle returns 429s during an event

**What you see.** Clients receive HTTP 429 from API Gateway at about 10,000 req/s while every backend
metric is calm.

**Mechanism.** The account-level default of 10,000 requests per second with a 5,000 burst applies to
the Region before any backend sees traffic. Gateline's partner API (resellers polling for inventory)
went through API Gateway, and partners' polling during an onsale exceeded it.

**Confirm it.** `4XXError` on the API with `Count` flat near 10,000 per second; no backend errors.

**Recover.** Request a quota increase (not instant); tell partners to back off.

**Prevent.** Per-partner usage plans with limits well below the account limit, so one partner's
polling cannot consume it; a quota increase requested weeks before a planned event; for very high
rates, keep per-request work at CloudFront.

## What to take away

1. Managed services scale a number you set, and every number has a ramp rate: Lambda adds 1,000

   environments per function per 10 seconds, SQS event sources add 300 per minute, DynamoDB on-demand
     serves instantly only up to its warm throughput, Aurora readers take about 10 minutes, API Gateway
     throttles at 10,000 req/s by default. Know each one on your request path.
2. Lambda concurrency is `rate × duration`. Gateline's per-request token check needed 10,000

   concurrent and would have throttled about 27 million requests in the first 100 seconds; minting
     tokens at the admission rate needs 12.5.
3. Put per-request work at a layer with no ramp and put ramped services behind admission control,

   where their rate is something you choose.
4. Reserved concurrency guarantees and caps; provisioned concurrency pre-initialises on an alias and

   must be `READY` before the event; SQS maximum concurrency limits a consumer by leaving messages in
     the queue. They solve different problems.
5. A queue converts an unscalable burst into delay. Cap the consumer from the downstream limit —

   Riverbend's 1,000 cap protects `catalog-db` and costs a 67-minute drain after a bulk upload, by
     choice.
6. Stateless serverless tiers scale into stateful limits: database connections, hot partitions,

   account concurrency shared with critical functions. Derive caps from the thing being protected.
7. For a known event, pre-provision every layer with a scheduled action and verify each one before

   opening the doors. Gateline's 180 Fargate tasks for two hours cost under twenty dollars.
8. Load balancing at the connection level reappears inside managed services: Aurora's reader endpoint

   balances connections, so pooled clients need a maximum connection lifetime for new readers to help.
