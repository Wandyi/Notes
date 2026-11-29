# The Running Systems — Riverbend's and Gateline's AWS Estates, and Every Number the Collection Uses

Abstract examples make load-balancing and scaling docs harder to learn from, not easier. "Suppose a
service handles N requests per second" invites the reader to nod along without checking anything.
So every number in this collection belongs to one of two concrete systems, and the numbers do not
change between docs. When doc 12 says "the scale-out alarm fires at minute 4", or doc 18 says "the
rule-evaluation dimension is what you are billed for", it is pointing back at an arithmetic step in
this document that you can check.

The two systems were chosen because they stress the loops from [doc 00](00-the-mental-model-two-control-loops.md)
in opposite ways:

- **Riverbend** is an online marketplace with a daily traffic curve, hundreds of services, and a
  mix of compute — EKS pods, one EC2 Auto Scaling group, Lambda functions, Aurora. Its demand
  changes slowly enough for autoscaling to follow. Its problems are **coupling** (the loops
  interacting) and **time to useful capacity**.
- **Gateline** is a ticketing platform whose traffic goes from 5,000 to 500,000 requests per second
  in ten seconds at a time it publishes in advance. Its demand changes faster than *any* reactive
  loop. Its problem is that **every layer must be ready before the event**, including the layers
  AWS runs.

Two smaller systems from earlier collections, Lantern and Waypoint, appear where a doc needs a
behaviour neither main system has — tens of thousands of long-lived TCP connections, or a million
WebSockets.

⚠️ Several numbers below are *measurements* (per-instance capacity, index load time, node launch
time) and several are *assumptions* (how quickly a CloudWatch datapoint becomes usable). Each is
labelled. The last section lists the assumptions most likely to be wrong for your own system, which
is the list you should re-measure before reusing any conclusion.

## Riverbend — the primary system

Riverbend is the same marketplace used in [`../Helm`](../Helm/README.md),
[`../Kafka`](../Kafka/README.md), [`../MicroservicesPOF`](../MicroservicesPOF/README.md) and
[`../DBMigrations`](../DBMigrations/README.md). This collection adds its AWS edge and scaling facts
rather than inventing a new company.

**Already established elsewhere, reused here:** 240 services in 38 namespaces; `checkout-api` at
640 requests/second normally and 3,400 at peak; 67 orders/second; `orders-db` on Aurora PostgreSQL
(`db.r6g.4xlarge`, 1 writer and 2 readers, `max_connections` 600); production clusters
`rb-prod-use1` (380 nodes, 3,100 pods) and `rb-prod-euw1` (140 nodes, running the 96
customer-facing services). Riverbend has upgraded since the Helm collection was written and now
runs **EKS 1.34**.

### The estate, drawn

```mermaid
flowchart TB
    subgraph EDGE["Global edge"]
        R53["Route 53\nshop.riverbend.com"]
        CF["CloudFront\n72% hit ratio at peak"]
    end
    subgraph USE1["us-east-1 — 3 AZs: use1-az1, use1-az2, use1-az4"]
        ALB["rb-public-alb\n64 rules, 52 target groups"]
        subgraph EKS["EKS rb-prod-use1 (1.34)"]
            CO["checkout-api pods\n12 to 60"]
            OTH["~50 other services\n(IP targets)"]
            PG["partner-gateway pods"]
        end
        ASG["catalog-search ASG\nr7g.2xlarge, 6 to 45"]
        NLB["rb-partner-nlb\nTLS 443, 3 Elastic IPs"]
        PL["PrivateLink endpoint service"]
        ODB["orders-db Aurora\n1 writer + 2 to 6 readers"]
        S3["S3 seller uploads"] --> SQS["SQS image-jobs"] --> LAM["Lambda image-resize"]
        LAM --> RP["RDS Proxy"] --> CDB["catalog-db"]
    end
    U["Shoppers"] --> R53 --> CF --> ALB
    ALB --> CO
    ALB --> OTH
    ALB --> ASG
    SELL["1,900 seller integrations"] --> NLB --> PG
    LOG["3 logistics partners"] --> PL --> NLB
    CO --> ODB
```

Read it from the top. Shoppers reach CloudFront through Route 53; CloudFront serves 72% of requests
from cache at peak and forwards the rest to one internet-facing Application Load Balancer,
`rb-public-alb`. That ALB has 64 routing rules sending traffic to 52 target groups: 51 of them
contain Kubernetes pods registered by IP address (doc 10 explains how), and one contains the EC2
instances of `catalog-search`, the one large service that does not run on Kubernetes. Sellers'
integrations reach a separate Network Load Balancer, `rb-partner-nlb`, through fixed IP addresses
they have allowlisted, and three logistics partners reach the same NLB privately through AWS
PrivateLink. Image processing runs on Lambda, fed by a queue.

One detail in the region label is deliberate. Riverbend's production account names its zones
`us-east-1a/b/c`, but those names are **shuffled per AWS account**; the stable identifiers are the
**AZ IDs** `use1-az1`, `use1-az2` and `use1-az4`. Anything that has to line up across accounts —
PrivateLink endpoints, partner connectivity, zonal capacity reservations — must use AZ IDs. This is
`Z-04` in [doc 06](06-availability-zones-cross-zone-and-zonal-shift.md).

### The traffic curve at the origin

Everything that scales at Riverbend follows one daily curve: requests per second arriving at
`rb-public-alb`, in US Eastern time.

```mermaid
xychart-beta
    title "rb-public-alb origin requests per second by hour (US Eastern)"
    x-axis [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23]
    y-axis "requests/second" 0 --> 20000
    bar [5200, 3900, 2900, 2300, 2100, 2400, 3300, 4600, 5900, 6400, 7000, 7500, 8100, 7900, 7600, 7400, 7700, 8700, 11600, 15200, 18000, 14900, 10200, 6800]
```

Three numbers come from this chart and are used everywhere:

```
Peak (20:00–21:00)        18,000 req/s
Trough (04:00–05:00)       2,100 req/s
Daily average              sum of the 24 hourly values ÷ 24
                         = 177,600 ÷ 24 = 7,400 req/s

Peak-to-trough ratio       18,000 ÷ 2,100 = 8.6×
Peak-to-average ratio      18,000 ÷ 7,400 = 2.4×
Evening ramp               11,600 (18:00) → 18,000 (20:00), +6,400 req/s over 2 hours
                         ≈ 53 req/s added per minute
```

The last line is the one that matters for autoscaling. An increase of about 53 requests/second per
minute is **slow** compared with every scaling loop at Riverbend: `catalog-search`, the slowest,
can add capacity within 13 minutes, and in 13 minutes the evening ramp adds about 690 requests per
second across the whole site. Reactive scaling can follow this curve. It cannot follow a zone
failure, which removes a third of capacity in seconds, and that difference drives the headroom
calculations below.

### The edge: CloudFront to ALB

CloudFront answers most requests from cache. At peak, 72% of edge requests are cache hits, so the
ALB sees only the misses:

```
Edge requests at peak  =  origin requests ÷ (1 − hit ratio)
                       =  18,000 ÷ (1 − 0.72)
                       =  18,000 ÷ 0.28
                       ≈  64,300 req/s
```

Two consequences recur in later docs. First, **CloudFront is the reason the ALB's connection
counts are low**: CloudFront keeps a pool of long-lived connections to the origin and sends many
requests down each one, so 18,000 requests/second arrive over far fewer connections than 18,000
browsers would open. Second, a drop in the cache hit ratio is an origin traffic spike: if a bad
deploy changes cache keys and the hit ratio falls from 72% to 40%, origin traffic rises from 18,000
to 64,300 × 0.60 = 38,600 requests/second — more than double — with no change in user behaviour.
MicroservicesPOF's `E-06` covers how cache-key changes collapse a hit ratio; doc 15 here treats it
as a capacity event.

### The ALB's capacity units, derived

AWS bills an ALB per hour plus per **LCU** (Load Balancer Capacity Unit). An LCU is measured on
four dimensions, and each hour you pay for whichever dimension is largest. One LCU is:

- 25 new connections per second, or
- 3,000 active connections per minute, or
- 1 GB per hour of processed bytes (for EC2 instance, container and IP targets), or
- 1,000 rule evaluations per second, where rule evaluations = request rate × (number of rules − 10
  free rules).

Riverbend's peak hour, dimension by dimension:

```
New connections       1,150 new connections/s (mostly CloudFront refreshing its pool)
                      1,150 ÷ 25                                  =    46 LCU

Active connections    96,000 active connections in the minute
                      96,000 ÷ 3,000                              =    32 LCU

Processed bytes       18,000 req/s × 14 KB per request (request + response)
                      = 252,000 KB/s = 252 MB/s
                      × 3,600 s = 907,200 MB = 907 GB per hour     =   907 LCU

Rule evaluations      18,000 req/s × (64 rules − 10 free)
                      = 18,000 × 54 = 972,000 evaluations/s
                      ÷ 1,000                                      =   972 LCU   ← billed
```

```mermaid
xychart-beta
    title "rb-public-alb LCU by dimension at peak — you pay for the largest"
    x-axis ["New connections", "Active connections", "Processed bytes", "Rule evaluations"]
    y-axis "LCU" 0 --> 1000
    bar [46, 32, 907, 972]
```

The surprise for most engineers is the fourth bar. Riverbend pays for **rule evaluations**, not
traffic, because the ALB has 64 rules. Over an average hour (7,400 requests/second), the same
arithmetic gives processed bytes of 7,400 × 14 KB × 3,600 = 373 GB → 373 LCU and rule evaluations of
7,400 × 54 ÷ 1,000 = 400 LCU, so the monthly bill is roughly:

```
LCU-hours          400 LCU × 730 hours × $0.008 per LCU-hour   = $2,336
ALB-hours          730 hours × $0.0225                          = $   16
                                                                  ──────
                                                                 ≈ $2,352 per month
```

(This treats every hour as the average hour, which is a simplification — billing is per hour, on
that hour's largest dimension — but it is close enough for a design decision.)

Now the lesson doc 18 builds on. Suppose a team consolidates the rules from 64 to 26. Rule
evaluations fall to 7,400 × 16 ÷ 1,000 = 118 LCU, and processed bytes, at 373, becomes the largest
dimension. The bill becomes 373 × 730 × $0.008 + $16 ≈ **$2,194** — a saving of only about $158 a
month, because the next-largest dimension was close behind. **Optimising a dimension pays only
until it stops being the largest.** That is `M-01`.

### `checkout-api` on EKS, and the database it can overwhelm

`checkout-api` runs as Kubernetes pods registered directly in an ALB target group by IP address.

```
Pod size                     2 vCPU, 4 GiB memory (requests)
Measured capacity            120 req/s per pod at the p99 300 ms SLO (load test)
HPA target                   70% of that  → 0.70 × 120 = 84 req/s per pod
Pods at peak                 3,400 ÷ 84 = 40.5 → 41 pods
Pods at baseline             640 ÷ 84 = 7.6 → 8 pods
minReplicas                  12  (4 per AZ, so losing an AZ at baseline still leaves 8)
maxReplicas                  60
```

Each pod holds a database connection pool of 12 connections to `orders-db`:

```
At peak         41 pods × 12 = 492 connections   (writer max_connections = 600)  ✓
At maxReplicas  60 pods × 12 = 720 connections   > 600                           ✗
```

So the autoscaler is configured to be *able* to scale `checkout-api` past the point where the
database refuses connections. Nothing goes wrong on a normal day; it goes wrong on the day a slow
dependency makes every request take longer, CPU per pod looks high, the HPA heads for 60, and new
pods fail at startup because they cannot get database connections. That is `F-03` in
[doc 16](16-coupled-loops-and-metastable-failures.md), and the fix is a rule worth stating now:
**`maxReplicas × pool size` must fit inside the database's connection limit, with room for
everything else that connects** — or a proxy must sit in between.

```mermaid
xychart-beta
    title "checkout-api: connections to orders-db as the HPA scales"
    x-axis "pods" [12, 20, 30, 41, 50, 60]
    y-axis "connections" 0 --> 800
    bar [144, 240, 360, 492, 600, 720]
    line [600, 600, 600, 600, 600, 600]
```

The line is the writer's `max_connections`. Every bar at or above it is a pod count the HPA is
allowed to reach and the database cannot serve.

### `catalog-search` on an EC2 Auto Scaling group

`catalog-search` is Riverbend's one large service outside Kubernetes. It is a Java application that
loads a **14 GB** search index from S3 when it starts, and it runs on **r7g.2xlarge** instances
(8 vCPU, 64 GiB) in an Auto Scaling group registered with an instance-type target group on
`rb-public-alb`.

```
Measured capacity            380 req/s per instance at p99 ≤ 120 ms (load test)
Search traffic               peak 4,560 req/s, trough 530 req/s (the same 8.6× curve)
```

#### How many instances, if the design must survive losing an AZ at peak

The requirement Riverbend chose: *at the evening peak, losing any one of the three AZs must leave
enough instances in the other two to stay at or below 70% utilisation, without waiting for
scaling.* Derive it:

```
Instances needed if only two AZs remain, at 70%:
    4,560 ÷ (380 × 0.70) = 4,560 ÷ 266 = 17.1 instances

Those 17.1 must be two-thirds of the fleet (two of three AZs):
    17.1 × 3/2 = 25.7 → round up to a multiple of 3 → 27 instances (9 per AZ)

Steady-state utilisation at peak with 27 instances:
    4,560 ÷ (27 × 380) = 4,560 ÷ 10,260 = 44.4%
```

That 44% is the real price of surviving a zone failure, and it matches the general rule doc 15
derives (steady state ≤ 0.70 × 2/3 = 46.7%). Engineers who set CPU targets of 70% "for efficiency"
have quietly decided that a zone failure at peak is an outage.

```mermaid
flowchart LR
    subgraph NORMAL["Normal peak — 27 instances"]
        A1["use1-az1\n9 instances\n169 req/s each"]
        A2["use1-az2\n9 instances\n169 req/s each"]
        A4["use1-az4\n9 instances\n169 req/s each"]
    end
    subgraph LOST["use1-az2 lost — 18 instances"]
        B1["use1-az1\n9 instances\n253 req/s each"]
        B4["use1-az4\n9 instances\n253 req/s each"]
    end
    NORMAL -->|"zone failure:\n4,560 req/s now over 18"| LOST
```

After the zone loss each surviving instance serves 4,560 ÷ 18 = 253 requests/second, which is
253 ÷ 380 = 67% of its measured capacity — under the 70% line, so latency stays on the flat part of
the curve while the Auto Scaling group replaces the lost capacity in the surviving zones.

The group's limits follow: **min 6** (2 per AZ, enough for the 530 requests/second trough even
after a zone loss: 530 ÷ 4 = 133 per instance), **max 45**.

#### The scaling target, and the unit trap

Riverbend scales `catalog-search` on the ALB metric `ALBRequestCountPerTarget`, not CPU, because
request count rises *before* CPU does and is directly what the capacity measurement is in. The
target value comes from the utilisation above:

```
Target per instance        380 × 0.444 ≈ 169 → 170 req/s
ALBRequestCountPerTarget   is a count per target per minute (a Sum over 60 s)
Target value to configure  170 × 60 = 10,200 requests per target per minute
```

Configure 170 instead of 10,200 and the policy thinks every instance is 60 times over target and
scales straight to the maximum. That is `P-02` in [doc 12](12-scaling-policies-and-the-control-loop.md).

#### Time to useful capacity — the default configuration

This is the derivation doc 00 previewed and docs 05, 11 and 12 take apart. Traffic rises at minute
0. The policy is target tracking on 1-minute metrics; the ALB health check uses its defaults.

```
Step                                                    Duration   Clock
Alarm collects 3 one-minute datapoints, each usable
  about 1 minute after its minute ends (ASSUMPTION)       4:00      4:00
RunInstances → instance running (measured)                0:45      4:45
Boot, cloud-init, agent, JVM start (measured)             1:30      6:15
Download 14 GB index, load it, warm caches (measured)     4:00     10:15
ALB health checks: interval 30 s, healthy threshold 5.
  The first check lands up to 30 s after the app is
  ready, then 4 more 30 s intervals                      ~2:30     12:45
                                                                  ─────
Time to useful capacity                                          ≈ 12 min 45 s
```

```mermaid
gantt
    title catalog-search default — 12 min 45 s to the first new instance serving
    dateFormat mm:ss
    axisFormat %M:%S
    section Detect
    Alarm, 3 one-minute datapoints     :d1, 00:00, 4m
    section Launch
    RunInstances to running            :l1, after d1, 45s
    Boot and JVM start                 :l2, after l1, 90s
    section Warm up
    Index download, load, cache warm   :w1, after l2, 4m
    section Admit
    ALB health checks, 5 passes        :a1, after w1, 150s
```

#### Time to useful capacity — tuned

Riverbend's tuned configuration changes three things. Doc 11 covers warm pools and doc 12 covers
high-resolution target tracking; this is the arithmetic.

```
Step                                                    Duration   Clock
High-resolution (10 s) target tracking, or a step
  policy whose alarm needs 1 datapoint                    2:00      2:00
Start an instance from the Stopped warm pool —
  the index is already on its EBS volume                  0:40      2:40
Boot, cloud-init, JVM start                               1:30      4:10
Load index from local EBS, warm caches (measured)         1:10      5:20
ALB health checks: interval 10 s, healthy threshold 2     0:20      5:40
                                                                  ─────
Time to useful capacity                                          ≈ 5 min 40 s
```

```mermaid
gantt
    title catalog-search tuned — 5 min 40 s
    dateFormat mm:ss
    axisFormat %M:%S
    section Detect
    10 s metrics or 1-datapoint alarm  :d1, 00:00, 2m
    section Launch
    Start from Stopped warm pool       :l1, after d1, 40s
    Boot and JVM start                 :l2, after l1, 90s
    section Warm up
    Index from local EBS, cache warm   :w1, after l2, 70s
    section Admit
    ALB health checks, 2 passes x 10 s :a1, after w1, 20s
```

Compare the two charts bar by bar: the biggest saving (2 min 50 s) came from not downloading the
index, the second-biggest (2 min 10 s) from the health-check settings, and the third (2 min) from
noticing sooner. Instance launch itself barely changed. For the *daily* peak, Riverbend adds
**predictive scaling**, which launches capacity ahead of the forecast curve so the evening ramp
never waits on any of this; reactive target tracking covers only the difference between the
forecast and reality.

### `checkout-api` scale-out time on EKS

Kubernetes pods are faster because most of the slow work — booting an operating system, fetching
a large index — does not exist for them.

```
Pod on an existing node:
  HPA notices (15 s sync, metric window)                 0:30–0:45
  Scheduler places the pod                               ~0:05
  Image already cached on node                            0:00
  Application start (measured)                            0:25
  AWS Load Balancer Controller registers the pod IP      ~0:15
  ALB health checks, interval 10 s × healthy threshold 2  0:20
                                                        ──────
                                                        ≈ 2 min

Pod needing a new node:
  + Karpenter launch to node Ready (measured)             0:55
                                                        ──────
                                                        ≈ 3 min
```

```mermaid
gantt
    title checkout-api new pod — node available vs new node needed
    dateFormat mm:ss
    axisFormat %M:%S
    section Node available
    HPA notices           :a1, 00:00, 45s
    Schedule              :a2, after a1, 5s
    App start             :a3, after a2, 25s
    LB Controller registers :a4, after a3, 15s
    ALB health 2 x 10 s   :a5, after a4, 20s
    section New node needed
    HPA notices           :b1, 00:00, 45s
    Karpenter node to Ready :b2, after b1, 55s
    Schedule and start    :b3, after b2, 30s
    LB Controller registers :b4, after b3, 15s
    ALB health 2 x 10 s   :b5, after b4, 20s
```

Doc 13 explains each bar, and `K-01` is what happens when a team assumes the top bar and gets the
bottom one.

### Karpenter and Spot

`rb-prod-use1` uses Karpenter 1.x with two NodePools: `general` (Graviton `c7g`, `m7g`, `r7g`
families plus some `amd64` capacity, on-demand and Spot) and `system` (on-demand only, for cluster
add-ons). **40%** of the cluster's nodes are Spot instances, and only stateless workloads may
schedule onto them. Doc 13 and doc 15 use this split.

### Lambda `image-resize`

Sellers upload product photos to S3; each upload puts a message on the `image-jobs` SQS queue; a
Lambda function, `image-resize`, consumes the queue and writes thumbnail metadata to `catalog-db`
through RDS Proxy.

The one formula every Lambda capacity discussion needs is **concurrency = arrival rate × duration**:
if requests arrive at 300 per second and each takes 1.8 seconds, then at any instant about
300 × 1.8 = 540 are in progress.

```
Average      300 images/s × 1.8 s (at 2,048 MB)  =   540 concurrent executions
Bulk burst   4,000 images/s × 1.8 s              = 7,200 concurrent executions
Account concurrency quota (us-east-1, raised)    = 10,000
SQS event source maximum concurrency (set)       = 1,000
```

Riverbend deliberately caps the function at 1,000 concurrent executions with the event source's
**maximum concurrency** setting, because 7,200 concurrent writers would overwhelm `catalog-db` even
through RDS Proxy (`S-02`). The price of the cap is a backlog:

```
Throughput at the cap    1,000 ÷ 1.8 s = 556 images/s
A bulk upload            1.2 million images over 5 minutes = 4,000 images/s
Processed during it      556 × 300 s = 166,800
Left in the queue        1,200,000 − 166,800 ≈ 1.03 million
Normal uploads continue at 300/s, so the backlog shrinks at 556 − 300 = 256 images/s
Time to drain            1,033,200 ÷ 256 ≈ 4,036 s ≈ 67 minutes
```

A seller's thumbnails appear about an hour late during a bulk upload. Riverbend decided that was
acceptable; protecting `catalog-db` was not negotiable. Doc 14 uses this as its example of
choosing where the queue goes.

### The partner API behind a Network Load Balancer

`rb-partner-nlb` terminates TLS on port 443 behind **three Elastic IP addresses**, one per AZ.
**1,900 seller integrations** have those three addresses in firewall allowlists, which is why this
traffic cannot go through the public ALB, whose addresses change as it scales (`L-01`). Three
logistics partners reach the same targets privately through a **PrivateLink endpoint service**,
each holding a pool of **400 persistent connections** — 1,200 in total — that carry about **1,500
requests/second**. The targets are `partner-gateway` pods registered by IP.

Those 1,200 long-lived connections are why this NLB appears in so many failure scenarios: a TLS
listener on an NLB closes connections that are idle for 350 seconds and that timeout cannot be
changed (`N-02`), and connections opened before a scale-out stay on the old pods afterwards
(`N-04`).

### Aurora `orders-db` readers

Aurora replica auto scaling keeps between **2 and 6** readers at a 60% CPU target. A new reader
takes about **10 minutes** (measured) to become available, which makes it the slowest scaling
loop at Riverbend after `catalog-search`'s untuned path. It is useful for the evening ramp and
useless for a spike (`S-05`).

## Gateline — the step function

Gateline sells tickets. It appears in [`../MicroservicesPOF`](../MicroservicesPOF/README.md) as the
system with "a 100× step function on a schedule", and this collection adds its AWS architecture.

**Reused:** about **5,000 requests/second** normally, **500,000 requests/second within 10 seconds**
of an onsale opening, and **100,000 seats** for the largest events. The onsale time is published
days in advance.

### Why the obvious design fails

The obvious design is the one Riverbend uses: CloudFront in front of an ALB in front of an
autoscaled service. Work out what the ALB would face if every browser went straight through:

```
People arriving in the first minute       ~1.5 million
Each browser refreshes about every 3 s     → 1,500,000 ÷ 3 ≈ 500,000 req/s
Browsers arriving in the first 10 s        ~400,000, each opening ~2 TLS connections
New connections per second                 400,000 × 2 ÷ 10 = 80,000 per second
LCU for new connections alone              80,000 ÷ 25 = 3,200 LCU
```

An ALB that was serving 5,000 requests/second a minute earlier is sized for a small fraction of
that. AWS scales ALBs on its own, but over minutes, not seconds, and the browsers that cannot
connect retry — so the load gets *worse* while the ALB grows. That is `A-01` in
[doc 03](03-application-load-balancer-in-depth.md). The autoscaled service behind it does not
matter; the requests never reach it.

### The design that works: a waiting room in front of a pre-provisioned path

```mermaid
flowchart LR
    B["1.5M browsers"] --> CF["CloudFront"]
    CF -->|"no admission token"| WR["Waiting room page\n(cached at the edge)"]
    CF -->|"token valid\n(CloudFront Function)"| ALB["gl-onsale-alb\nLCU reservation in place"]
    WR -->|"poll for turn"| ADM["Admission: 250 users/s\ntoken minted by Lambda"]
    ADM -->|"token"| B
    ALB --> ECS["seat-service on ECS Fargate\n180 tasks from T-30 min"]
    ECS --> DDB["DynamoDB seat-inventory\nwarm throughput pre-set"]
```

The waiting room converts a spike that nothing can scale for into a queue that drains at a rate
Gateline chooses. Only users holding an admission token reach the ALB; everyone else gets a page
CloudFront serves from cache, which is the one layer in the stack built to absorb that many
requests. The admission rate is set from what the purchase path can handle:

```
Admission rate                   250 users/s
Time each admitted user spends   ~3 minutes (180 s) choosing seats and paying
Users in the purchase flow       250 × 180 = 45,000 at once
Requests per user                one every ~5 s → 45,000 ÷ 5 = 9,000 req/s
Plus normal traffic              + 5,000 req/s
At the ALB                       ≈ 14,000 req/s
```

So the ALB sees 14,000 requests/second instead of 500,000 — a load it can be prepared for.

### Sizing the pre-provisioned path

```
seat-service task           1 vCPU, 2 GB on Fargate, 150 req/s measured
Tasks at 100%               14,000 ÷ 150 = 93.3 → 94
Tasks at a 60% target       14,000 ÷ (150 × 0.60) = 14,000 ÷ 90 = 155.6 → 156
Scheduled action            minimum raised to 180 tasks at T−30 min (156 plus margin)
```

And every layer that AWS scales on its own gets prepared explicitly:

- **The ALB** — an LCU reservation is requested at least a day before the onsale and confirmed in
  place by T−1 hour. AWS fulfils reservations first come, first served, depending on capacity in
  each zone; most complete within an hour but some take a few hours, so "the morning of" is too
  late.
- **DynamoDB `seat-inventory`** — on-demand tables absorb up to double their previous peak
  instantly. Onsale write rates are roughly 30 times normal, so Gateline sets the table's **warm
  throughput** ahead of time (doc 14, `S-04`).
- **The token-minting Lambda** — at 250 tokens per second and about 50 ms each, concurrency is
  250 × 0.05 ≈ 13. It needs no preparation, and that is the point of the next paragraph.

### The design trap Gateline fell into first

Gateline's first waiting-room design validated the admission token in a Lambda function on *every*
request, rather than in a CloudFront Function. At onsale:

```
Requests needing validation      500,000 req/s
Validation time                  ~20 ms
Concurrency needed               500,000 × 0.020 = 10,000 concurrent executions
Per-function scaling rate        1,000 new execution environments every 10 seconds
Time to reach 10,000             10,000 ÷ 1,000 × 10 s = 100 s (even with the account quota raised)
```

For the first 100 seconds of the onsale — the only 100 seconds that matter — most requests were
throttled. CloudFront Functions run at the edge with no per-function ramp of that kind, which is
why the working design uses them for validation and keeps Lambda for the low-rate minting step.
That is `S-01` in [doc 14](14-serverless-and-managed-scaling.md).

```mermaid
xychart-beta
    title "Gateline trap design: Lambda concurrency available vs needed in the first 2 minutes"
    x-axis "seconds after onsale" [0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]
    y-axis "concurrent executions" 0 --> 11000
    line [1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000, 10000, 10000, 10000, 10000]
    line [10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000, 10000]
```

The flat line is what the onsale needed from the first second; the rising line is what the
function could have. The area between them is throttled requests, and the user retries made the
gap worse.

### The onsale, as a schedule

Gateline's runbook is a timeline, because for a step function the engineering *is* the schedule.

```mermaid
gantt
    title Gateline onsale preparation (T = onsale time)
    dateFormat HH:mm
    axisFormat %H:%M
    section Day before
    Request ALB LCU reservation          :r1, 00:00, 60m
    Set DynamoDB warm throughput         :r2, 01:00, 30m
    section Onsale day
    Confirm reservation active, T-1h     :c1, 08:00, 15m
    Scheduled action, 180 tasks, T-30m   :c2, 08:30, 30m
    Waiting room opens, T-15m            :c3, 08:45, 15m
    Onsale and admission at 250 users/s  :crit, c4, 09:00, 60m
    section After
    Scale back, release reservation      :a1, 10:00, 30m
```

(The clock is illustrative — an onsale at 09:00 — and the "day before" section is drawn on the
same axis only to show order.)

The last bar is not an afterthought. A reservation or a raised minimum left in place after the
event is pure cost (`M-03`).

## The supporting systems

These come from earlier collections and appear only where a doc needs their particular shape.

### Lantern — tens of thousands of long-lived TCP connections

Lantern is the log platform from [`../LogCollector`](../LogCollector/README.md): **10 TB per hour**
from **12,000 hosts** running 140,000 containers. Each host's agent holds a long-lived TCP
connection to the ingest tier through an NLB. Two numbers matter here:

```
NLB processed bytes      10 TB/h = 10,000 GB/h → 10,000 NLCU (1 GB/h each)
                         10,000 × $0.006 per NLCU-hour = $60/h × 730 h ≈ $43,800/month

Cross-zone turned on     with 3 AZs, about 2/3 of bytes go to a target in another AZ
                         10,000 × 2/3 ≈ 6,667 GB/h cross an AZ boundary
                         × $0.02 per GB ($0.01 out + $0.01 in) = $133/h
                         × 730 h ≈ $97,300/month
```

Turning on cross-zone load balancing to fix an imbalance more than tripled the cost of the load
balancing tier. That is `Z-03` and `M-02`. And because each agent connects once and stays connected,
scaling out the ingest tier does nothing until connections are made to end (`N-04`).

### Waypoint — a million WebSockets

Waypoint is the ride-hailing system from [`../MicroservicesPOF`](../MicroservicesPOF/README.md):
750,000 GPS writes per second and 260,000 active trips. Its driver and rider apps hold about
**900,000 persistent WebSocket connections** through ALBs.

```
ALB active-connection LCU     900,000 ÷ 3,000 = 300 LCU just to hold the connections open
```

A WebSocket is one long HTTP request, so request-level balancing happens exactly once, at connect
time. Scale-in or a deploy closes tens of thousands of connections at once, and every app
reconnects within seconds of the others (`C-04`).

## Assumptions most likely to be wrong for your system

Every conclusion above rests on these. If you reuse a conclusion, re-measure the assumption first.

| Assumption | Value used | Why it might be wrong | What changes if it is |
|---|---|---|---|
| A 1-minute CloudWatch datapoint is usable ~1 minute after its minute ends | ~1 min | Ingestion delay varies; high-resolution metrics behave differently | The 4:00 detection term in the 12:45 timeline |
| Per-instance capacity of `catalog-search` | 380 req/s | Measured by one load test with one query mix | Every instance count and the 10,200 target value |
| Index load and warm-up | 4:00 cold, 1:10 from EBS | Index grows every month | The biggest term in time-to-capacity |
| Average bytes per request at the ALB | 14 KB | Image-heavy pages or API changes move it | Which LCU dimension is billed |
| ALB scaling rate | Not published by AWS | It is AWS's system | Whether an unreserved ALB survives your spike |
| Karpenter launch to node Ready | 55 s | Instance type availability, AMI size, zone | The two-layer delay on EKS |
| CloudFront hit ratio at peak | 72% | A cache-key change can halve it | Origin load can more than double |

The fifth row deserves emphasis because it is the one people forget: you cannot measure an ALB's
scaling rate in advance in any way that predicts a real spike, and AWS does not promise one. For a
known event, that uncertainty is the whole argument for an LCU reservation.

## What to take away

1. **Riverbend** has a daily curve (2,100 → 18,000 requests/second at the origin, 8.6×) that grows
   by about 53 requests/second per minute in the evening — slow enough for reactive scaling to
   follow. Its problems are coupling and time to useful capacity.
2. **Gateline** goes from 5,000 to 500,000 requests/second in 10 seconds. No reactive loop on AWS
   follows that; a waiting room turns it into 14,000 requests/second at the ALB, and every layer is
   prepared before the onsale.
3. Riverbend's ALB is billed for **rule evaluations** (972 LCU at peak, from 64 rules), not bytes —
   and cutting rules saves little because bytes are close behind. You pay for the largest dimension.
4. Surviving one AZ at peak forces `catalog-search` to **27 instances at 44% utilisation**. A 70%
   target means a zone failure at peak is an outage.
5. `catalog-search` takes **12 minutes 45 seconds** to add useful capacity by default and **5
   minutes 40 seconds** tuned; the savings come from the index load and health checks, not from
   launching faster.
6. `checkout-api`'s `maxReplicas` of 60 × 12 connections = 720 exceeds `orders-db`'s 600 — an
   autoscaler permitted to break its own database.
7. Concurrency = rate × duration: Riverbend's `image-resize` would need 7,200 concurrent executions
   in a burst and is deliberately capped at 1,000, trading a 67-minute backlog for database safety.
8. Long-lived connections — 1,200 partner connections on an NLB, 12,000 Lantern agents, 900,000
   Waypoint WebSockets — defeat both balancing and scaling until something makes them end.
