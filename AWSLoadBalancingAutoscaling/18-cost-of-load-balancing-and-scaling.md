# The Cost of Load Balancing and Scaling — Where the Money Goes, and Which Savings Are Really Outages

Riverbend's public ALB costs about $2,352 a month. In the same month, one Lambda function's
traffic to S3 cost $53,000 because it went through a NAT gateway, and Lantern's log ingest paid
$97,000 to move bytes from one availability zone to another. None of those three numbers appears
on a dashboard anyone watches, and the smallest of them — the load balancer — is the one people
argue about.

That pattern is the first thing to understand about cost in this part of AWS. **The load balancer
itself is rarely the expensive line.** The expensive lines are the things load balancing and
autoscaling *cause*: bytes crossing zones because of how traffic is spread, bytes through a NAT
gateway because of where a function was placed, instances held for headroom, instances held
because nobody scaled them back down, and observation — metrics, logs, inspection — multiplied
across a fleet.

The second thing to understand is that **in this area, cost decisions are availability decisions
wearing a different label.** Turning cross-zone load balancing off saves Lantern almost $100,000 a
month and creates the hot-AZ failure in `N-01`. Running `catalog-search` at 70% instead of 44%
saves $1,095 a month and turns an AZ loss into an outage. Committing a Savings Plan to the peak
feels like a discount and costs more than paying On-Demand. A staff engineer is expected to see
both sides of each of these, put a number on each side, and make the trade explicitly.

This document works through how each part of the bill is computed, derives the numbers for
Riverbend, Gateline and Lantern, and then catalogues twelve cost failures — half of them places
where money is wasted, half of them places where a saving quietly removes protection you needed.

All prices are **us-east-1 list prices at the time of writing**; check the pricing pages before
quoting them in a design review. The *arithmetic* is what you should carry into an interview,
because it does not change when the prices do.

## The four shapes of the bill

Every charge in this domain has one of four shapes, and knowing the shape tells you what lever
moves it.

```mermaid
flowchart TB
    B["Load balancing and scaling bill"] --> F["Fixed per hour\nALB-hour, NLB-hour, NAT-hour,\npublic IPv4, endpoint-hour"]
    B --> T["Per unit of traffic\nLCU and NLCU, NAT bytes processed,\ncross-AZ bytes, WAF requests"]
    B --> C["Per unit of capacity held\ninstances, Fargate tasks,\nwarm pools, reserved LCUs"]
    B --> O["Per observation\ncustom metrics, API calls,\nalarms, log storage and scans"]
    F --> FL["Lever: fewer resources —\nshare, consolidate, delete idle"]
    T --> TL["Lever: fewer bytes or fewer hops —\ncache, keep traffic in-zone,\nuse gateway endpoints"]
    C --> CL["Lever: hold less when idle,\nbuy the floor cheaply —\nscale down, commit to the floor, Spot"]
    O --> OL["Lever: lower cardinality,\nresolution only where it pays"]
```

**Fixed-per-hour** charges are paid whether or not traffic flows: every ALB costs $0.0225 an hour
($16.43 a month) to exist, every public IPv4 address costs $0.005 an hour, every NAT gateway costs
$0.045 an hour. They matter when you have many of them (`M-05`).

**Per-unit-of-traffic** charges scale with what flows through: LCUs, bytes through a NAT gateway,
bytes across an AZ boundary. They are where the big surprises live, because traffic grows without
anyone deciding anything (`M-01`, `M-02`, `M-04`, `M-09`).

**Per-unit-of-capacity** charges are for what you hold, used or not: instances, tasks, warm-pool
volumes, reserved LCUs. Headroom lives here, and so does every forgotten scheduled action (`M-03`,
`M-07`, `M-08`, `M-12`).

**Per-observation** charges are for watching: metrics, API calls, alarms, logs. Individually tiny,
they multiply by fleet size and by resolution (`M-10`, `M-11`).

## How load balancer capacity is billed

### The LCU is four meters, and you pay for the highest

An *LCU* (Load Balancer Capacity Unit) is AWS's unit of ALB work. One LCU per hour buys **any one**
of these four things:

| Dimension | One LCU per hour covers |
|---|---|
| New connections | 25 new connections per second |
| Active connections | 3,000 active connections per minute |
| Processed bytes | 1 GB per hour to EC2 instance, container or IP targets (0.4 GB for Lambda targets) |
| Rule evaluations | 1,000 rule evaluations per second, where evaluations = request rate × (rules − 10 free) |

For each hour, AWS computes the LCUs your traffic needs on each of the four dimensions separately
and bills the **largest** of the four, at $0.008 per LCU-hour. The other three dimensions are free
that hour — not discounted, free. This single rule explains most ALB cost behaviour, including why
some optimisations save almost nothing.

### Riverbend's evening peak, dimension by dimension

At the 20:00 peak, `rb-public-alb` serves 18,000 requests per second (from
[doc 01](01-the-running-systems-and-their-numbers.md)). Work out each dimension:

```
New connections:    1,150 per second ÷ 25                        =  46 LCU
Active connections: 96,000 per minute ÷ 3,000                    =  32 LCU
Processed bytes:    18,000 req/s × 14 KB = 252 MB/s
                    252 MB/s × 3,600 s = 907,200 MB = 907 GB/h   = 907 LCU
Rule evaluations:   18,000 × (64 rules − 10 free) = 972,000 per second
                    972,000 ÷ 1,000                              = 972 LCU   ← billed
```

Connections are tiny because CloudFront holds long-lived connections to the origin, so 18,000
requests per second arrive over relatively few connections. The two meters that matter are bytes
and rules, and with 64 listener rules the rule meter is the larger by about 7%.

To see the whole day, take Riverbend's hourly request curve — average 7,400 per second, trough
2,100 at 04:00, peak 18,000 at 20:00 — and compute each dimension per hour. Because both bytes and
rule evaluations are proportional to request rate, each is a constant times the request rate:

```
bytes LCU per hour = req/s × 14 KB × 3,600 ÷ 1,000,000 = req/s × 0.0504
rules LCU per hour = req/s × 54 ÷ 1,000                = req/s × 0.054
new-conn LCU       = req/s × (1,150 ÷ 18,000) ÷ 25     = req/s × 0.00256
```

```mermaid
xychart-beta
    title "rb-public-alb LCU per hour by dimension, US Eastern hours"
    x-axis ["00", "02", "04", "06", "08", "10", "12", "14", "16", "18", "19", "20", "21", "22"]
    y-axis "LCU" 0 --> 1000
    line [292, 157, 113, 146, 270, 378, 443, 416, 421, 637, 810, 972, 832, 562]
    line [272, 146, 106, 136, 252, 353, 413, 388, 393, 595, 756, 907, 776, 524]
    line [14, 7, 5, 7, 13, 18, 21, 20, 20, 30, 38, 46, 39, 27]
```

The top line is rule evaluations, the middle is processed bytes, and the line along the bottom is
new connections. Two things to read from it. First, the rule meter is the highest in **every
hour**, so it is the one being billed all day. Second, the bytes meter shadows it closely —
always within 7% — which is about to matter.

The 24 hourly request rates in Riverbend's curve add up to 177,600 (that is 24 × the 7,400
average), so the month is:

```
LCU-hours per day   = 177,600 × 0.054                = 9,590
LCU-hours per month = 9,590 × (730 ÷ 24)             = 291,700
LCU cost            = 291,700 × $0.008               = $2,334
ALB-hours           = 730 × $0.0225                  = $16
Total               ≈ $2,350 per month
```

That matches the spec figure of ≈ $2,352 computed from the daily average, but only because the
same dimension wins in every hour. ⚠️ If different dimensions win at different times of day — for
example, new connections dominating at night when clients reconnect, and bytes dominating in the
evening — you **cannot** compute the bill from averages. Compute per hour and take each hour's
maximum, or read `ConsumedLCUs` with `Sum` per hour directly.

### The NLB's version: NLCUs

An NLB bills *NLCUs* the same way — highest dimension per hour — at $0.006 per NLCU-hour. For TCP,
one NLCU covers 800 new flows per second, 100,000 active flows per minute, or 1 GB processed per
hour (TLS and UDP have their own, lower, per-NLCU figures). For a byte-heavy workload the bytes
dimension almost always wins. Lantern ingests 10 TB an hour through its NLB:

```
10 TB/h = 10,000 GB/h → 10,000 NLCU
10,000 × $0.006 = $60 per hour → × 730 = $43,800 per month
```

That is a real number, but as the next section shows it is less than half of what the same bytes
cost in data transfer once cross-zone balancing is turned on.

### Reserved capacity is billed while it is reserved

An *LCU reservation* (⚠ **version** — available for ALB and NLB since November 2024) sets a
minimum capacity that AWS keeps provisioned for your load balancer, so a known spike does not have
to wait for the load balancer to scale (`A-01` in
[doc 03](03-application-load-balancer-in-depth.md)). You pay for the reserved LCUs for as long as
the reservation is in place, whether or not traffic uses them — check the ELB pricing page for how
reserved and consumed LCUs combine in a given hour. Gateline's onsale sizing:

```
Admitted load at the ALB = 14,000 req/s (doc 01)
Average bytes per request ≈ 8 KB (seat maps and small JSON)  ← assumption
Bytes dimension = 14,000 × 8 KB × 3,600 ÷ 1,000,000 = 403 LCU
Reserve with margin                                = 600 LCU
Reservation requested 24 h before, released 3 h after onsale = 27 h
Cost = 600 × 27 × $0.008                            = $129.60
```

$130 is trivial next to a failed onsale. The cost risk is not making the reservation; it is
**forgetting to release it** (`M-03`).

## Data transfer: who charges you for crossing a zone

Moving a byte between two availability zones in the same region costs $0.01 per GB **in each
direction** — $0.01 charged on the sending side and $0.01 on the receiving side, so **$0.02 per GB
that crosses**. Within one AZ, the same transfer over private IPs is free. Load balancing decides
which zone each byte goes to, so it decides this bill.

The rules differ by load balancer type, and the difference is the most important cost fact in this
document:

| Path | Cross-AZ data charge? |
|---|---|
| ALB node → target in another AZ (cross-zone, always on for ALB) | **No** — AWS does not charge for it |
| NLB or GWLB node → target in another AZ (cross-zone turned on) | **Yes**, $0.02 per GB crossing |
| Client → NLB node in another AZ (client resolved the regional DNS name and picked another AZ's IP) | **Yes** |
| Pod → Service → pod in another AZ, inside EKS | **Yes** |
| Anything → same-AZ target | No |

So cross-zone balancing on an ALB is free and on an NLB is metered. That asymmetry is why the ALB's
default is "on" and the NLB's default is "off" (see [doc 04](04-network-and-gateway-load-balancers.md)
and [doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)).

### Lantern's ingest path, byte by byte

Lantern's 12,000 hosts are spread evenly over three AZs, 4,000 per AZ, and each runs an agent that
streams logs to a collector fleet behind an NLB. The agents use the NLB's **zonal DNS names**
(`us-east-1a.lantern-ingest-....elb.us-east-1.amazonaws.com` and siblings) so each agent connects
to the NLB node in its own AZ. Follow the bytes:

```mermaid
flowchart LR
    subgraph AZ1["use1-az1"]
        H1["4,000 agents"] --> N1["NLB node az1"]
        C1["collectors az1"]
    end
    subgraph AZ2["use1-az2"]
        H2["4,000 agents"] --> N2["NLB node az2"]
        C2["collectors az2"]
    end
    subgraph AZ4["use1-az4"]
        H4["4,000 agents"] --> N4["NLB node az4"]
        C4["collectors az4"]
    end
    N1 -->|"1/3 stays — free"| C1
    N1 -.->|"1/3 crosses — $0.02 per GB"| C2
    N1 -.->|"1/3 crosses — $0.02 per GB"| C4
    N2 -.->|"crosses"| C1
    N2 -->|"stays"| C2
    N2 -.->|"crosses"| C4
    N4 -.->|"crosses"| C1
    N4 -.->|"crosses"| C2
    N4 -->|"stays"| C4
```

With cross-zone balancing **on**, each node spreads its flows across all collectors in all three
AZs equally, so each node keeps one third of its bytes in its own AZ and sends two thirds across:

```
Bytes per hour                          = 10 TB = 10,000 GB
Fraction crossing with cross-zone on    = 2/3
Bytes crossing per hour                 = 6,667 GB
Cost per hour                           = 6,667 × $0.02 = $133.33
Cost per month                          = $133.33 × 730 = $97,333
```

Two variants are worth deriving, because an interviewer will ask.

**If the agents used the regional DNS name instead of the zonal names,** each agent would pick one
of the three NLB node addresses at random, and two thirds of agent-to-node connections would
themselves cross a zone before the node spread them again. Expected crossings per byte become
2/3 + 2/3 = 4/3, and the bill doubles to about **$194,700 a month**.

**With cross-zone off and zonal DNS names,** each node sends only to its own AZ's collectors, and
the load-balancer hop costs nothing in data transfer:

```
Crossings per byte at the LB hop = 0
Monthly cross-AZ charge          = $0       (saving $97,333)
```

The catch is the one `N-01` describes: with cross-zone off, each AZ's collectors must carry exactly
their own AZ's agents. If az4 has 30 collectors and the others 40, az4's collectors run at 4/3 of
the load of the rest. Lantern's choice is to turn cross-zone off **and** scale collectors per AZ
from each AZ's own traffic. That choice is unusually safe for log ingestion, because the agents
and their collectors fail together: if az4 is lost, its 4,000 hosts are mostly gone with it, so
there is little az4 traffic left to strand. The same choice would be dangerous for a service whose
clients survive their AZ's failure.

⚠️ The load-balancer hop is only one crossing. Lantern's collectors write to Kafka with
replication factor 3, which crosses zones again for replication — the cost model for that is in
[MessagingSystemsComparison](../MessagingSystemsComparison.md). Fixing the NLB hop and ignoring the
replication hop is fixing a third of the problem.

## NAT gateways and VPC endpoints

A *NAT gateway* lets resources in private subnets reach the internet — and, unless you say
otherwise, AWS public services such as S3, DynamoDB and ECR, whose endpoints are public addresses.
It charges $0.045 per hour **and $0.045 per GB processed**. A *VPC endpoint* gives a private path
to an AWS service instead. *Gateway endpoints* exist only for S3 and DynamoDB and are **free**;
*interface endpoints* (for ECR, CloudWatch, STS and most other services) cost $0.01 per hour per
AZ plus $0.01 per GB.

Look at the two paths a Lambda function in a private subnet can take to S3:

```mermaid
flowchart LR
    L["image-resize Lambda\nin private subnet"] --> RT{"Route table:\nS3 prefix list route?"}
    RT -->|"no — default route 0.0.0.0/0"| NAT["NAT gateway\n$0.045 per GB processed"]
    NAT --> IGW["Internet gateway"] --> S3A["S3 public endpoint"]
    RT -->|"yes — gateway endpoint"| GWE["S3 gateway endpoint\nno charge"] --> S3B["S3"]
```

The two paths deliver the same bytes to the same bucket. One of them costs $0.045 per GB. The only
difference is a route-table entry, which is why `M-04` is so common: nothing breaks when it is
missing, so nobody notices.

## The price of headroom

[Doc 01](01-the-running-systems-and-their-numbers.md) sized `catalog-search` to survive losing one
of its three AZs at peak without scaling: 27 instances at 44.4% steady utilisation instead of the
18 it would need at 70%. That insurance has a price, and you should be able to state it.

Compute the instances needed each hour under both policies. Search traffic is 25.3% of origin
traffic (4,560 of 18,000 at peak), the headroom policy targets 170 requests per second per instance,
the 70% policy targets 266 (380 × 0.70), and both have a minimum of 6:

```
Instance-hours per day, headroom policy (target 170 req/s):   286
Instance-hours per day, 70% policy     (target 266 req/s):    202
Difference                                                     84 instance-hours per day
Cost of the difference = 84 × $0.4284 (r7g.2xlarge) × 30.4 days = $1,094 per month
Headroom policy total  = 286 × $0.4284 × 30.4                  = $3,725 per month
70% policy total       = 202 × $0.4284 × 30.4                  = $2,631 per month
```

So surviving an AZ loss without waiting 12 minutes 45 seconds for new instances costs
`catalog-search` about **$1,094 a month, 42% more**. The chart shows what each utilisation target
buys at the evening peak — the bars are instances needed, the line is the utilisation each fleet
would run at after losing one AZ:

```mermaid
xychart-beta
    title "catalog-search at the 4,560 req/s peak"
    x-axis ["30%", "40%", "44%", "50%", "60%", "70%", "80%"]
    y-axis "instances, or percent after losing one AZ" 0 --> 130
    bar [40, 30, 27, 24, 20, 18, 15]
    line [45, 60, 67, 75, 90, 100, 120]
```

Read across the line. At 44% the surviving two AZs run at 67%, still on the flat part of the
utilisation–latency curve. At 60% they run at 90%, ten times the latency of an idle server by the
M/M/1 approximation in MicroservicesPOF's
[utilisation curve](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md). At 70%
they run at exactly 100%, which is an outage. The derivation for each point is
`util_after = peak ÷ (instances × 2/3 × 380)`; for 18 instances, `4,560 ÷ (12 × 380) = 100%`.

Is $1,094 a month worth it? Put the other side next to it. Riverbend takes 67 orders per second
on average. If search is down at peak and that costs even a third of orders for an hour, that is
67 × 3,600 × 1/3 ≈ 80,000 orders. At an *assumed* average basket of $58 that is $4.6 million of
gross merchandise not sold in one hour. The headroom pays for itself if it prevents one such hour
in roughly 350 years. The interesting question is never "is headroom worth it for search?" but
"which of the 240 services are search, and which are not" — `M-07`.

## Buying capacity: On-Demand, commitments, and Spot

Three ways to pay for the same instance-hour, each suited to a different layer of your usage:

- **On-Demand** — full price, no commitment. Correct for capacity you hold only some of the time:
  the evening ramp, the event.
- **Savings Plans** (and the older Reserved Instances) — a commitment to spend a fixed amount per
  hour for one or three years in exchange for a discount. ⚠️ A Savings Plan is a **billing**
  construct. It does not reserve any capacity, and it will not help when a launch fails with
  `InsufficientInstanceCapacity` (`Q-05` in
  [doc 15](15-capacity-planning-headroom-quotas-and-spot.md)). If you need capacity guaranteed in an
  AZ, that is an On-Demand Capacity Reservation, which is a different product.
- **Spot** — spare capacity at a large discount, reclaimable with a two-minute warning. Correct for
  stateless capacity that starts quickly and tolerates interruption.

Which tiers belong on Spot depends on two properties: how quickly a replacement becomes useful,
and how much an interruption costs while it is replaced.

```mermaid
quadrantChart
    title Spot suitability by tier
    x-axis Fast to useful --> Slow to useful
    y-axis Interruption cheap --> Interruption costly
    quadrant-1 Avoid Spot
    quadrant-2 Spot with care
    quadrant-3 Spot by default
    quadrant-4 Spot only with warm pool
    checkout-api pods: [0.25, 0.7]
    image-resize workers: [0.15, 0.15]
    general web pods: [0.2, 0.3]
    catalog-search: [0.85, 0.6]
    partner-gateway: [0.3, 0.8]
    orders-db: [0.95, 0.95]
```

`catalog-search` takes 12 minutes 45 seconds to become useful from cold, so every Spot interruption
is 12 minutes of reduced capacity — it stays On-Demand. Riverbend's 40% Spot share in
`rb-prod-use1` is all general stateless pods that are useful in about two minutes.

**Graviton** is the other large lever and does not trade availability at all: r7g.2xlarge at
$0.4284 an hour against r7i.2xlarge at $0.5292 is 19% cheaper for the same 8 vCPUs and 64 GiB,
provided the software runs on arm64.

## The cost of an event, and of forgetting it

Gateline's onsale is the clearest example of capacity cost with a beginning and an end. Read the
timeline as a list of things that must each be undone.

```mermaid
gantt
    title Gateline onsale day — capacity held around the 10:00 onsale
    dateFormat HH:mm
    axisFormat %H:%M
    section Load balancer
    LCU reservation 600 verified in place :r1, 09:00, 3h
    Cancel LCU reservation                :milestone, c1, 12:00, 0m
    section seat-service
    Scheduled min 180 tasks               :s1, 09:30, 150m
    Scale back to baseline 56 tasks       :milestone, s2, 12:00, 0m
    section DynamoDB
    Warm throughput raised                :d1, 09:00, 4h
    Warm throughput lowered               :milestone, d2, 13:00, 0m
```

The reservation was requested about 24 hours earlier — the chart starts at the T−1 hour check that
it is in place — so it is held for about 27 hours in total. Every block on the chart ends with a
milestone, and each milestone is a separate action somebody, or some automation, has to take.
`M-03` is what happens when one of them is not taken.

## The cost of watching

Observation has a per-unit price that is easy to ignore until it is multiplied by a fleet. The
prices that matter here (us-east-1 list, at writing):

```
Custom metric          $0.30 per metric-month for the first 10,000, $0.10 for the next 240,000
PutMetricData          $0.01 per 1,000 API requests
Standard alarm         $0.10 per alarm metric per month
High-resolution alarm  $0.30 per alarm metric per month
S3 Standard            $0.023 per GB-month
Athena                 $5 per TB scanned
AWS WAF                $0.60 per million requests inspected, plus $5 per web ACL and $1 per rule per month
```

High-resolution (10-second) target tracking is a real improvement for `catalog-search` — it removes
two minutes from the scale-out timeline in doc 01 — and costs a few dollars for one group. The same
resolution applied to every pod in the fleet costs thousands (`M-10`). Decide resolution per scaling
group, by asking whether the reaction-time term is the one that matters for that group.

## Seeing the bill by cause

Cost Explorer groups the bill by *usage type*, an AWS code naming what was metered. The ones in
this document contain these strings (the region prefix varies — us-east-1 often has none, other
regions use a prefix such as `EUW1-`):

- `LoadBalancerUsage` and `LCUUsage` — ALB hours and LCUs.
- `NatGateway-Hours` and `NatGateway-Bytes` — NAT gateway existence and processing.
- `DataTransfer-Regional-Bytes` — bytes crossing AZs in a region.
- `PublicIPv4:InUseAddress` — public IPv4 addresses.

```bash
aws ce get-cost-and-usage \
  --time-period Start=2026-11-01,End=2026-11-23 \
  --granularity DAILY \
  --metrics UnblendedCost UsageQuantity \
  --group-by Type=DIMENSION,Key=USAGE_TYPE \
  --filter '{"Dimensions":{"Key":"SERVICE","Values":["Amazon Elastic Compute Cloud - Compute","EC2 - Other","Amazon Elastic Load Balancing"]}}'
```

To find **which resource** generated cross-AZ or NAT bytes, query the Cost and Usage Report (CUR
2.0, delivered to S3 by Data Exports) with Athena:

```sql
SELECT line_item_resource_id,
       line_item_usage_type,
       round(sum(line_item_usage_amount), 0)    AS gb,
       round(sum(line_item_unblended_cost), 2)  AS usd
FROM cur2
WHERE billing_period = '2026-11'
  AND (line_item_usage_type LIKE '%NatGateway-Bytes%'
       OR line_item_usage_type LIKE '%DataTransfer-Regional-Bytes%')
GROUP BY 1, 2
ORDER BY usd DESC
LIMIT 20;
```

For NAT bytes the resource is the NAT gateway, not the workload behind it. To attribute NAT traffic
to a workload, enable VPC Flow Logs on the NAT gateway's network interface and group by source
address — which is how `M-04` below was found.

## A decision procedure for a cost proposal

Every cost proposal in this area — "turn cross-zone off", "lower the minimum", "move to Spot",
"drop the access logs" — should be walked through the same questions before anyone approves it.
The point of the tree is that most of the branches end at "what protection does this remove?"

```mermaid
flowchart TD
    P["Cost proposal"] --> Q1{"Which shape of charge does it reduce?"}
    Q1 -->|"per traffic"| Q2{"Does it change where traffic goes?"}
    Q2 -->|"yes — zonal routing, cross-zone off"| R2["Check per-AZ balance N-01\nand AZ-failure behaviour Z-02"]
    Q2 -->|"no — caching, endpoints, fewer rules"| OK1["Usually safe.\nCheck which LCU dimension\nbecomes the max next, M-01"]
    Q1 -->|"per capacity held"| Q3{"Is the capacity headroom for a failure?"}
    Q3 -->|"yes"| R3["Compute utilisation after N minus k, Q-01.\nState the outage it reintroduces"]
    Q3 -->|"no — idle, forgotten, oversized"| OK2["Safe — automate the scale-down\nso it cannot recur, M-03"]
    Q1 -->|"commitment or Spot"| Q4{"Does the tier tolerate interruption\nand start fast?"}
    Q4 -->|"no"| R4["On-Demand, with Savings Plan\nsized to the floor, M-08"]
    Q4 -->|"yes"| OK3["Spot, diversified across\ninstance types and AZs"]
    Q1 -->|"per observation"| Q5{"Would an incident need this data?"}
    Q5 -->|"yes"| R5["Keep it, reduce cardinality\nor resolution instead, M-10 M-11"]
    Q5 -->|"no"| OK4["Remove it"]
```

## The failure catalogue

### M-01 · Paying for the maximum LCU dimension (rule evaluations)

**What you see.** A cost review flags `rb-public-alb`'s LCU charge, and someone notices the 64
listener rules. A two-week project consolidates them to 26 rules. The next month's LCU charge falls
by $158 — about 7%.

**Mechanism.** You pay for the largest of four dimensions each hour, and the second-largest was
only 7% behind. Cutting rules from 64 to 26 changes the rule meter from `req/s × 0.054` to
`req/s × (26 − 10) ÷ 1,000 = req/s × 0.016`, far below the bytes meter at `req/s × 0.0504`. Bytes
becomes the maximum, and the bill falls only by the gap between the two:

```
Before: rules win — 291,700 LCU-h × $0.008                         = $2,334
After:  bytes win — 177,600 × 0.0504 × (730 ÷ 24) = 272,300 LCU-h × $0.008 = $2,178
Saving                                                               = $156 ≈ $158 with rounding
```

The rule consolidation was correct and nearly worthless, because optimising the winning dimension
only pays until it stops winning.

**Confirm it.** Compute all four dimensions per hour from CloudWatch: `NewConnectionCount`,
`ActiveConnectionCount`, `ProcessedBytes` and `RuleEvaluations` are all published for the ALB, and
`ConsumedLCUs` shows what was billed. Plot the four, converted to LCU, on one chart — the same
chart as above — before choosing which one to attack.

**Recover.** Nothing to recover; the change was harmless.

**Prevent.** Before optimising an LCU dimension, find the **second-highest** one and compute the
saving as the gap. The lever that moves **all** dimensions at once is fewer origin requests.
Raising CloudFront's cache hit ratio from 72% to 80% does that:

```
Edge average      = 7,400 ÷ (1 − 0.72) = 26,430 req/s
Origin at 80% hit = 26,430 × 0.20      = 5,286 req/s
Rules LCU/month   = 5,286 × 0.054 × 730 = 208,400 LCU-h → $1,667 + $16 = $1,683
Saving                                  ≈ $670 per month on the ALB alone
```

— and the same 28.6% fewer origin requests also reduce `catalog-search` and every other origin
service's instance count, which is worth far more than the ALB saving.

### M-02 · NLB cross-zone inter-AZ charges (Lantern)

**What you see.** Lantern's monthly bill shows about $97,000 under `DataTransfer-Regional-Bytes`,
more than twice the NLB's own $43,800. The line appeared the month an engineer turned on cross-zone
load balancing to fix uneven collector load.

**Mechanism.** On an NLB, cross-zone balancing sends two thirds of bytes to another AZ, and NLB
cross-zone traffic is billed at $0.02 per GB crossing: 6,667 GB per hour × $0.02 × 730 = $97,333 a
month (derived in full above). The engineer's fix for `N-01` — uneven load because one AZ had fewer
collectors — worked, and turned a capacity imbalance into a recurring charge larger than the
collectors themselves.

**Confirm it.** Query CUR for `DataTransfer-Regional-Bytes` grouped by day and look for the step on
the date cross-zone was enabled. Check the attribute:

```bash
aws elbv2 describe-load-balancer-attributes \
  --load-balancer-arn arn:aws:elasticloadbalancing:us-east-1:552210983345:loadbalancer/net/lantern-ingest/41c7d2e0b9a3f816 \
  --query "Attributes[?Key=='load_balancing.cross_zone.enabled']"
```

**Recover.** Turn cross-zone off, and fix the imbalance it was masking: scale collectors **per AZ**
from each AZ's own `ProcessedBytes`, so each AZ carries its own agents.

**Prevent.** Make "cross-zone on an NLB" a reviewed change with a cost estimate attached: bytes per
hour × 2/3 × $0.02 × 730. Have agents use zonal DNS names so the client hop stays in-zone too —
otherwise the charge doubles. And remember that cross-zone off is only safe when per-AZ capacity is
managed per AZ (`N-01`, `Z-02`).

### M-03 · Scheduled minimum left high after an event

**What you see.** Three weeks after an onsale, Gateline's finance team asks why `seat-service`
costs three times what it did the month before. The service has been running 180 tasks continuously
since the onsale, and the LCU reservation is still in place.

**Mechanism.** The onsale runbook had a scheduled action to raise the minimum to 180 tasks at
T−30 minutes. The matching action to lower it was in a separate change that was never merged.
Target tracking cannot scale below the minimum, so 180 tasks became the new floor. Price it, with
Fargate at $0.04048 per vCPU-hour and $0.004445 per GB-hour:

```
One task (1 vCPU, 2 GB)    = $0.04048 + 2 × $0.004445 = $0.04937 per hour
180 tasks for a month      = 180 × $0.04937 × 730     = $6,487
Baseline need              = 5,000 req/s ÷ (150 × 0.60) = 55.6 → 56 tasks
56 tasks for a month       = 56 × $0.04937 × 730      = $2,018
Wasted                                                = $4,469 per month
```

The LCU reservation was left too. At baseline Gateline's ALB consumes about 144 LCU per hour
(5,000 req/s × 8 KB × 3,600 ÷ 10⁶), but a 600-LCU reservation is held regardless — roughly
600 × 730 × $0.008 = $3,504 a month for capacity sized for a 14,000-request-per-second onsale.

**Confirm it.**

```bash
aws application-autoscaling describe-scheduled-actions --service-namespace ecs \
  --resource-id service/gl-prod/seat-service
aws application-autoscaling describe-scalable-targets --service-namespace ecs \
  --resource-ids service/gl-prod/seat-service \
  --query 'ScalableTargets[].[MinCapacity,MaxCapacity]'
aws elbv2 describe-capacity-reservation \
  --load-balancer-arn arn:aws:elasticloadbalancing:us-east-1:730145528801:loadbalancer/app/gl-onsale-alb/5d2e9c41a7b03f68
```

**Recover.** Lower the minimum and release the reservation:

```bash
aws application-autoscaling register-scalable-target --service-namespace ecs \
  --scalable-dimension ecs:service:DesiredCount \
  --resource-id service/gl-prod/seat-service --min-capacity 56 --max-capacity 400
aws elbv2 modify-capacity-reservation \
  --load-balancer-arn arn:aws:elasticloadbalancing:us-east-1:730145528801:loadbalancer/app/gl-onsale-alb/5d2e9c41a7b03f68 \
  --reset-capacity-reservation
```

**Prevent.** Every "raise" action is created together with its "lower" action, in the same change,
by the same automation — never as two runbook steps. Add an alarm for "minimum above the baseline
value for more than 24 hours", and tag every reservation with an expiry date that a daily job
checks.

### M-04 · NAT gateway processing for traffic that should use VPC endpoints

**What you see.** `NatGateway-Bytes` in us-east-1 jumps from about $1,200 a month to $54,000 a month.
The jump starts on the day `image-resize` was moved into the VPC — a reliability fix, so it could
reach `catalog-db` through RDS Proxy (`S-02` in [doc 14](14-serverless-and-managed-scaling.md)).

**Mechanism.** Outside a VPC, a Lambda function reaches S3 over AWS's own network and no NAT is
involved. Inside a private subnet, its S3 traffic follows the subnet's route table, and the only
route to S3's public addresses was the default route through the NAT gateway. Every image read and
written now paid $0.045 per GB:

```
Per image: 1.2 MB original read + 0.3 MB of resized outputs written = 1.5 MB  ← assumption
Average rate: 300 images/s × 1.5 MB = 450 MB/s
Per month: 450 MB/s × 2,628,000 s = 1,182,600 GB
NAT processing: 1,182,600 GB × $0.045 = $53,217 per month
```

`catalog-search` had the same problem on a smaller scale: each launch downloads the 14 GB index from
S3, and the daily ramp from 6 to 27 instances is 21 launches × 14 GB = 294 GB a day, about $400 a
month through NAT.

**Confirm it.** VPC Flow Logs on the NAT gateway's interface, grouped by source address, show the
Lambda's subnet range as the top talker, with S3's prefix-list addresses as the destination. Check
the route tables of the Lambda's subnets for a route whose target is a `vpce-` gateway endpoint:

```bash
aws ec2 describe-route-tables \
  --filters Name=association.subnet-id,Values=subnet-0c41e7a2b95d38f10 \
  --query 'RouteTables[].Routes[].[DestinationPrefixListId,GatewayId,NatGatewayId]' --output table
```

**Recover.** Create the S3 gateway endpoint and associate it with every private route table. It
costs nothing, takes effect for new connections immediately, and needs no application change:

```bash
aws ec2 create-vpc-endpoint --vpc-id vpc-0a7e3c19d42b58f61 \
  --vpc-endpoint-type Gateway --service-name com.amazonaws.us-east-1.s3 \
  --route-table-ids rtb-04d1a9e7c3b2f5806 rtb-09b3c5e1f7a2d4068 rtb-0e6f2a8c4d1b7a935
```

**Prevent.** Make S3 and DynamoDB gateway endpoints part of the VPC baseline, so no subnet ever
exists without them, and add interface endpoints for ECR (`ecr.api`, `ecr.dkr`) where node
scale-outs pull images heavily. Alarm on `NatGateway-Bytes` daily cost against a trailing average:
a 10× step in a day is never organic.

### M-05 · A load balancer per preview environment

**What you see.** Riverbend's pull-request preview environments — one per open pull request, 140 at
the moment — each create their own internet-facing ALB through an Ingress. The previews receive a
few requests a day each. Together they cost more than `rb-public-alb`.

**Mechanism.** Fixed-per-hour charges multiply by count. Each internet-facing ALB costs its hourly
fee plus at least one public IPv4 address per AZ (public IPv4 addresses have been charged at $0.005
per hour since February 2024):

```
ALB-hours             = $0.0225 × 730       = $16.43
3 public IPv4         = 3 × $0.005 × 730    = $10.95
Per preview ALB       ≈ $27.38 per month, before any LCU
140 previews          = 140 × $27.38        = $3,833 per month
```

**Confirm it.**

```bash
aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?starts_with(LoadBalancerName, 'k8s-preview')].[LoadBalancerName,Scheme,CreatedTime]" \
  --output table | wc -l
```

**Recover.** Put all previews behind one shared, **internal** ALB using an AWS Load Balancer
Controller *IngressGroup* (`alb.ingress.kubernetes.io/group.name: rb-preview`), with host rules such
as `pr-4821.preview.riverbend.dev`, reachable over the corporate VPN. That is one ALB-hour and no
public IPv4.

**Prevent.** Watch the rules quota: 140 host rules exceed the default of 100 rules per ALB, so either
request a quota increase, shard into two groups, or route a wildcard host to an in-cluster router.
The shared ALB is a blast radius (`L-03` in [doc 02](02-the-elb-family-and-how-each-is-built.md),
`I-04` in [doc 10](10-load-balancing-on-eks-aws-load-balancer-controller.md)) — acceptable for
previews, where an hour of breakage costs little, and the reason production services do not share
the same way.

### M-06 · Paying to serve an attack, and paying to block it

**What you see.** For two weeks, a scraper sends 6,000 requests per second of search queries with
randomised parameters for about nine hours a day. Every request misses the CloudFront cache.
`catalog-search` hits its maximum every evening (`O-04` in
[doc 17](17-observability-and-triage.md)) and customers see slow search.

**Mechanism.** Uncacheable attack traffic is billed at every layer it reaches:

```
Rules LCU:         6,000 × 0.054                       = 324 LCU → $2.59 per hour
catalog-search:    6,000 ÷ 170 = 35.3 → 36 instances × $0.4284 = $15.42 per hour
Per attack-hour                                         ≈ $18.01
Two weeks × 9 hours = 126 hours × $18.01                ≈ $2,269
```

The direct cost is modest; the real cost is that the attack consumed the headroom and the maximum,
so organic customers were served by a saturated fleet. The defence has a per-request price too. AWS
WAF charges about $0.60 per million requests inspected, so where you attach it changes the bill by
the cache hit ratio:

```
WAF on CloudFront (every edge request): 26,430 req/s × 2,628,000 s = 69.5 billion/month × $0.60/M = $41,700
WAF on the ALB (origin requests only):   7,400 req/s × 2,628,000 s = 19.4 billion/month × $0.60/M = $11,670
```

**Confirm it.** Athena over access logs, grouped by `client_ip` is useless behind CloudFront (every
client is CloudFront); group by user agent, by the query-string shape, or — better — enable the
CloudFront log fields that include the viewer address and group by that.

**Recover.** A rate-based WAF rule keyed on the forwarded client address (`T-04` in
[doc 08](08-tls-certificates-and-edge-security.md) explains why keying on the wrong address blocks
everyone), scoped to `/api/search*`.

**Prevent.** Decide where inspection lives by comparing the two prices with the cost of attack
traffic reaching the origin. At Riverbend's volume there is a third option worth pricing: AWS Shield
Advanced costs $3,000 a month on a one-year commitment and, under its current terms, includes AWS
WAF charges for the resources it protects as well as cost protection for scaling during a DDoS
event — at 69.5 billion requests a month it is cheaper than WAF on its own. Check the current Shield
Advanced terms before relying on that comparison.

### M-07 · Headroom bought uniformly instead of where failure hurts

**What you see.** Riverbend's platform team applies the `catalog-search` sizing rule — survive one
AZ loss at peak below 70% — to all 240 services as a default HPA target of 46%. The compute bill for
`rb-prod-use1` rises by about a fifth, and a reviews service that nobody would notice degrading for
an hour is sized like checkout.

**Mechanism.** Headroom is insurance, and its value depends on what an outage of that service costs.
The rule "every service survives an AZ loss without degrading" prices all failures equally. A rough,
assumption-labelled estimate of what the uniform rule costs: if `rb-prod-use1`'s 380 nodes cost about
$90,500 a month at On-Demand-equivalent prices (380 × an assumed $0.3264 per m7g.2xlarge-hour × 730),
and 60% of services could instead run at a 65% target and *degrade* during an AZ loss (shed
non-essential work, serve stale results), those services need 1 − 46/65 = 29% less capacity, which
is 0.60 × 29% ≈ 17.5% of the fleet — about $15,800 a month.

**Confirm it.** For each service, compute its utilisation after losing one AZ at its current target
(`target × 1.5`) and write next to it what happens to the business if that service runs slow for an
hour. Most fleets have a handful of services where the answer is "orders stop" and many where it is
"a widget loads late".

**Recover.** Tier the services: tier 1 (checkout, search, payments, partner API) at the N−1 target;
tier 2 at a higher target with load shedding designed and tested; tier 3 allowed to degrade.

**Prevent.** Make the tier a required field in the service template, and derive the HPA or ASG
target from it, so headroom is a decision recorded per service rather than a global default
(`Q-01` in [doc 15](15-capacity-planning-headroom-quotas-and-spot.md)).

### M-08 · Savings Plan commitment sized to the peak

**What you see.** A team buys a one-year Savings Plan covering `catalog-search`'s 27 peak instances
"so the whole fleet is discounted". The next quarter's bill for the group is **higher** than it was
On-Demand.

**Mechanism.** A Savings Plan charges the committed amount every hour whether you use it or not.
`catalog-search` needs 27 instances for about one hour a day and 6 for seven hours a night. Using
the hourly instance counts from the headroom section (286 instance-hours a day) and an *assumed* 30%
discount:

```
All On-Demand:       286 h × $0.4284                                = $122.52 per day
Commit to the peak:  27 × 24 h × $0.4284 × 0.70                     = $194.33 per day  (+59%)
Commit to the floor: 6 × 24 h × $0.4284 × 0.70 = $43.18
                     + overflow (286 − 144) h × $0.4284 = $60.83     = $104.01 per day  (−15%)
```

```mermaid
xychart-beta
    title "catalog-search instances needed each hour, against two commitment levels"
    x-axis ["00", "02", "04", "06", "08", "10", "12", "14", "16", "18", "19", "20", "21", "22"]
    y-axis "instances" 0 --> 30
    bar [9, 6, 6, 6, 8, 11, 13, 12, 12, 18, 23, 27, 23, 16]
    line [27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27]
    line [6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6, 6]
```

Everything between the bars and the upper line is paid for and unused. The rule that falls out: a
committed instance-hour is worth buying only if it is used in at least `(1 − discount)` of hours —
70% of hours here. For `catalog-search` that level is 8 instances (used in 17 of 24 hours); level 9
is used in only 16 hours. Committing to 8 instead of 6 changes the daily cost by under a dollar, so
"commit to the floor" is the whole lesson.

**Confirm it.** Savings Plans utilisation reports in Cost Explorer show the unused commitment
directly; anything below about 95% utilisation means the commitment is above the floor.

**Recover.** Commitments cannot be cancelled. Grow other usage into it — move other always-on
workloads onto the covered spend — and let it expire.

**Prevent.** Size commitments at the **fleet** level against the fleet's floor, which is much
smoother than any one service's curve, and treat any commitment proposal that covers a peak as a
mistake until proven otherwise.

### M-09 · Cross-AZ east-west traffic inside the cluster

**What you see.** `DataTransfer-Regional-Bytes` for the `rb-prod-use1` node interfaces grows with
traffic, and nobody can attribute it to a service.

**Mechanism.** A Kubernetes `Service` spreads connections to endpoints in every AZ, so a pod calling
another service sends about two thirds of its calls to another AZ when endpoints are spread evenly —
and pod-to-pod traffic across AZs is billed at $0.02 per GB crossing, unlike the ALB-to-target hop.
For `checkout-api` alone, with an *assumed* average of 1,500 requests per second between its 640
baseline and 3,400 peak, six downstream calls per request, and 8 KB per call:

```
Bytes per checkout request = 6 × 8 KB = 48 KB
Bytes per second           = 1,500 × 48 KB = 72 MB/s
Crossing fraction          = 2/3 → 48 MB/s
Per month                  = 48 MB/s × 2,628,000 s = 126,144 GB × $0.02 = $2,523
```

That is one service out of 240.

**Confirm it.** VPC Flow Logs with the `az-id` field, joined to pod IP allocations, attribute bytes
to source and destination services; open-source tools that do this join are common. CUR shows the
total.

**Recover.** For high-volume, latency-tolerant-of-imbalance paths, prefer same-zone endpoints with
`spec.trafficDistribution: PreferClose` on the `Service` (generally available in recent Kubernetes
releases; Riverbend's EKS 1.34 supports it).

**Prevent.** Zone-local routing has the same weakness as an NLB with cross-zone off: if one AZ has
fewer endpoints than its share of callers, those endpoints run hot (`N-01`). Use it together with
zone-balanced replicas — topology spread constraints with `whenUnsatisfiable: DoNotSchedule` — and
only on paths where the bytes justify it.

### M-10 · High-resolution metrics multiplied across a fleet

**What you see.** After `catalog-search`'s scale-out time drops by two minutes with 10-second target
tracking, the platform team proposes 10-second per-pod CloudWatch metrics for all services. The
estimate comes back at almost $12,000 a month.

**Mechanism.** Per-unit observation costs multiply by count and frequency. For 3,100 pods each
publishing five metrics with a pod dimension every 10 seconds:

```
Metrics           = 3,100 × 5 = 15,500
Metric charge     = 10,000 × $0.30 + 5,500 × $0.10            = $3,550 per month
PutMetricData     = 3,100 pods × 6 calls/min × 60 × 730       = 814.7 million calls
                    × $0.01 per 1,000                         = $8,147 per month
High-res alarms   = 240 services × 2 × $0.30                  = $144 per month
Total                                                          ≈ $11,840 per month
```

The pod dimension is the expensive choice: HPA does not need per-pod CloudWatch metrics at all — it
reads from the Kubernetes metrics pipeline (metrics-server, or Prometheus through an adapter) — and
the EC2 groups that do use CloudWatch target tracking need one aggregated metric per group.

**Confirm it.** `aws cloudwatch list-metrics --namespace Riverbend/Pods | jq '.Metrics | length'`
and the `CW:MetricMonitorUsage` and `CW:Requests` usage types in Cost Explorer.

**Recover.** Publish per-service aggregates, batched into few `PutMetricData` calls, and keep
high-resolution only where a CloudWatch alarm drives scaling.

**Prevent.** Decide resolution per scaling group by asking which term of the time-to-useful-capacity
sum it shrinks (doc 01). For `catalog-search`, 10 seconds removes two minutes of a 5 minute 40
second path. For a pod that becomes useful in two minutes and is scaled by HPA, it removes nothing.

### M-11 · Turning off access logs to save money

**What you see.** A cost-reduction list includes "disable ALB access logs on `rb-public-alb` — 450 GB
a day". It is approved. Two months later, `O-08` happens and nobody can say which service failed.

**Mechanism.** The number on the list was the uncompressed size, and the decision ignored what the
logs are for. Work out what they actually cost:

```
Lines per day   = 7,400 req/s × 86,400 = 639 million
Raw size        = 639 M × ~750 bytes   ≈ 480 GB/day
Stored (gzip, ≈10:1)                   ≈ 48 GB/day
90-day retention                       ≈ 4.3 TB × $0.023 = $99 per month
Athena: 50 incident queries a month each scanning one day = 50 × 48 GB = 2.4 TB × $5 = $12
Total                                  ≈ $111 per month
```

$111 a month buys the only per-request record of which target group, which target, which rule and
which trace ID every request had. ELB-generated errors cannot be attributed to a service any other
way.

**Confirm it.** `aws s3 ls s3://rb-prod-alb-logs-use1/ --recursive --summarize | tail -2` for the
stored size, and the bucket's lifecycle configuration for retention.

**Recover.** Re-enable logging; the gap cannot be recovered.

**Prevent.** Keep the logs and cut their cost instead: a lifecycle rule that moves objects older than
30 days to S3 Standard-IA and expires them at 90, and partition projection (shown in doc 17) so
queries scan one day rather than the whole bucket.

### M-12 · A Running warm pool where Stopped would do

**What you see.** `catalog-search` has a warm pool of 9 instances in the `Running` state, added after
an incident to make scale-out fast. It costs as much as nine in-service instances and the evening
ramp is handled by predictive scaling anyway.

**Mechanism.** A *warm pool* is a set of pre-initialised instances an ASG keeps outside service. The
pool's state decides both its cost and which terms of the scale-out timeline it removes:

```
Running pool:  9 × $0.4284 × 730                       = $2,815 per month
               removes launch, boot, JVM start, index load → alarm 2:00 + attach + health 0:20 ≈ 2:30
Stopped pool:  EBS only — 9 × (30 GB root + 20 GB index) = 450 GB × $0.08 = $36 per month
               removes launch-from-AMI and the S3 index download → 5:40 (doc 01)
```

So the Running pool buys about three minutes — from 5 minutes 40 seconds down to about 2 minutes 30
seconds — for about $2,779 a month. For an unpredictable spike that may be worth it. For a daily
peak that predictive scaling already pre-provisions, it buys nothing.

**Confirm it.**

```bash
aws autoscaling describe-warm-pool --auto-scaling-group-name rb-catalog-search-prod \
  --query 'WarmPoolConfiguration.[PoolState,MinSize,MaxGroupPreparedCapacity]'
```

**Recover.** Switch the pool to `Stopped` (`aws autoscaling put-warm-pool --pool-state Stopped ...`).
If the instance type supports hibernation and the memory-resident index is the dominant term,
`Hibernated` is a middle option worth measuring.

**Prevent.** Choose the pool state by naming the term of the timeline you need removed and pricing
it per minute saved. Here that is $2,779 ÷ 3.2 minutes ≈ $870 per month per minute — then compare
that with what three minutes of slower scale-out costs during the kind of spike the pool exists for.

## What to take away

1. **The load balancer is rarely the expensive line.** Riverbend's ALB is about $2,350 a month; the
   cross-AZ, NAT, headroom and observation costs it causes are each larger. Look at what traffic
   distribution and scaling *cause*, not only at what they charge.
2. **You pay for the largest LCU dimension each hour.** Optimising the winning dimension saves only
   the gap to the next one. Reducing origin requests — better caching — moves all dimensions at once.
3. **ALB cross-zone is free; NLB and GWLB cross-zone cost $0.02 per GB crossing.** For Lantern that
   is $97,000 a month, doubled if clients use the regional DNS name. Turning cross-zone off is only
   safe when per-AZ capacity is managed per AZ.
4. **A missing gateway endpoint is a silent $45 per TB.** S3 and DynamoDB gateway endpoints are free
   and belong in every VPC baseline; a reliability fix that moves a function into a VPC can create a
   five-figure NAT bill overnight.
5. **Headroom has a price you can state.** For `catalog-search`, surviving an AZ loss without
   scaling costs about $1,094 a month (+42%). Compare it with the cost of the outage it prevents, and
   buy it per service tier rather than uniformly.
6. **Commit to the floor, never the peak.** A commitment is worth buying only for capacity used in
   at least `(1 − discount)` of hours. A Savings Plan is billing, not capacity.
7. **Every capacity increase for an event needs its decrease, created in the same change.** The
   forgotten scale-down and the forgotten reservation are the most common waste in this area.
8. **Observation cost scales with cardinality and resolution.** Pay for 10-second metrics only where
   the reaction-time term matters, and never drop the access logs to save about $100 a month.
9. **Every cost proposal in this area removes something.** Before approving it, name the failure it
   reintroduces — `N-01`, `Q-01`, `Z-02`, `O-08` — and put a number on both sides.
