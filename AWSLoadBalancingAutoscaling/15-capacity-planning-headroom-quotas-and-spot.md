# Capacity Planning on AWS — Headroom, Static Stability, Quotas, and Spot

Autoscaling answers one question: *how do we follow demand as it moves?* Capacity planning answers a
different one: *what must already exist when something goes wrong, and what could stop us getting
more?* Teams that treat the first as an answer to the second have outages in a recognisable shape — an
Availability Zone fails, or a flash sale starts, and the autoscaler correctly decides to add capacity
that arrives twelve minutes later, or never arrives at all because EC2 had none to give.

This doc works through the capacity questions in the order you should ask them:

1. **How much can one instance actually serve?** Not a number from the instance-type page — a number

   from a load test, with the latency you are willing to accept. Everything else is multiplied by it.
2. **How much must exist before a failure?** The headroom needed to lose a whole Availability Zone and

   keep serving without launching anything. This is the idea AWS calls **static stability**.
3. **What can stop you getting more?** Insufficient EC2 capacity, service quotas, subnet address space,

   EC2 API rate limits, and Spot capacity that can be reclaimed with two minutes' notice.
4. **What does a guarantee look like?** Capacity Reservations reserve capacity. Savings Plans do not —

   they are a billing discount, and confusing the two is a common and expensive mistake.

The general queueing argument — why 85% utilisation is not "15% spare" — is in MicroservicesPOF's
[capacity doc](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md) and is only
summarised here. This doc applies it to AWS, with Riverbend's `catalog-search` and `checkout-api`
numbers from doc 01.

## Why "enough" is not a utilisation number

Model an instance as a queue. If requests arrive at rate λ and the instance can serve them at rate μ,
utilisation is ρ = λ/μ, and for a simple queue the average time in the system is the service time
multiplied by `1 / (1 − ρ)`. The multiplier grows slowly and then very fast:

```mermaid
xychart-beta
    title "Latency multiplier 1/(1 - utilisation)"
    x-axis ["10%", "30%", "50%", "60%", "70%", "80%", "90%", "95%"]
    y-axis "times the unloaded latency" 0 --> 21
    line [1.1, 1.4, 2.0, 2.5, 3.3, 5.0, 10.0, 20.0]
```

Read the curve's shape rather than its exact values: below about 70% extra load costs little extra
latency; above 80% each additional 5% of load roughly doubles it. A real multi-threaded service bends
later than this single-server model, but it does bend, and the bend is where capacity plans should
stop. Riverbend treats **70% of measured capacity** as the ceiling a service may reach *after* a
failure, which is a different statement from "run at 70%".

## Measuring what one instance can serve

"Per-instance capacity" must come from a load test on the real service, because nothing else accounts
for your code, your data and your dependencies. Riverbend's method for `catalog-search`:

1. Register one `r7g.2xlarge` instance in a dedicated load-test target group, with the production

   index and production-shaped queries (replayed from a day of access logs, not synthetic ones).
2. Step the request rate up — 100, 200, 300, 350, 380, 400, 420 req/s — and hold each step for ten

   minutes, long enough for garbage collection and caches to reach a steady state.
3. Record p99 latency at each step. The capacity is the highest rate at which p99 stays within the

   SLO, here **120 ms**.

```mermaid
xychart-beta
    title "catalog-search on one r7g.2xlarge: p99 vs offered load"
    x-axis "requests per second" [100, 200, 300, 350, 380, 400, 420]
    y-axis "p99 latency (ms)" 0 --> 450
    line [38, 45, 62, 85, 118, 190, 410]
```

The answer is **380 req/s per instance**. Two details matter as much as the number:

- **The knee is sharp.** From 380 to 420 req/s, a 10% increase in load, p99 goes from 118 ms to 410 ms.
Capacity numbers are not "roughly" anything; the last 10% is where the outage lives.
- **The number expires.** A new instance type, a JVM upgrade, a ranking-model change or a bigger index
changes it. `Q-08` is what happens when nobody re-measures.

## Surviving an Availability Zone: the N − 1 arithmetic

An **Availability Zone (AZ)** is one or more data centres with independent power, cooling and
networking, close enough to its siblings in the Region for synchronous traffic. AWS designs Regions so
AZs fail independently, and you spread instances across three of them so that losing one is survivable.
"Survivable" has a precise meaning: after losing a third of your instances, the rest must stay at or
below the 70% ceiling *without launching anything new*.

For `catalog-search` at the evening peak of **4,560 req/s**:

```
Capacity each instance may use after a failure   380 × 0.70 = 266 req/s
Instances needed in the two surviving AZs         4,560 ÷ 266 = 17.1 → 18 (9 per AZ)
Instances needed across three AZs                 18 × 3/2 = 27 (9 per AZ)

Steady-state utilisation with 27 instances        4,560 ÷ (27 × 380) = 44.4%
Utilisation after losing one AZ                    4,560 ÷ (18 × 380) = 66.7%   ✓ under 70%
```

So `catalog-search` must run at **44.4%** of measured capacity to survive losing an AZ at peak. The
general form, for a fleet spread evenly over `Z` zones with a post-failure ceiling `u`:

```
steady-state utilisation ≤ u × (Z − 1) / Z
```

| AZs used | Fraction left after losing one | Steady-state ceiling at u = 70% |
|---|---|---|
| 2 | 1/2 | 35.0% |
| 3 | 2/3 | 46.7% |
| 4 | 3/4 | 52.5% |
| 6 | 5/6 | 58.3% |

The table is the real price of zonal redundancy, and it is why moving from three AZs to four (where the
Region has them and your data layer allows it) is sometimes cheaper than it sounds: the ceiling rises
from 46.7% to 52.5%, so the fleet shrinks by about 11%.

### The scaling target *is* the headroom policy

Riverbend does not hold 27 instances all day. It sets the target tracking value to **170 requests per
target per second** (380 × 0.444 ≈ 169, rounded up; doc 12 shows why the policy must express it as
**10,200 per minute**). Because the target is the N − 1 utilisation, the fleet satisfies N − 1 at every
hour, not only at peak. Here is the utilisation `catalog-search` would reach after losing its *largest*
AZ, hour by hour:

```
hour   demand   instances = ceil(demand ÷ 170), min 6   spread    left after losing largest AZ   utilisation
00:00  1,600    10                                      4/3/3     6                              1,600 ÷ 2,280 = 70.2%
04:00    530     6 (the minimum)                        2/2/2     4                                530 ÷ 1,520 = 34.9%
08:00  1,700    10                                      4/3/3     6                              1,700 ÷ 2,280 = 74.6%
12:00  2,600    16                                      6/5/5     10                             2,600 ÷ 3,800 = 68.4%
16:00  3,000    18                                      6/6/6     12                             3,000 ÷ 4,560 = 65.8%
20:00  4,560    27                                      9/9/9     18                             4,560 ÷ 6,840 = 66.7%
22:00  3,300    20                                      7/7/6     13                             3,300 ÷ 4,940 = 66.8%
```

```mermaid
xychart-beta
    title "catalog-search: utilisation after losing the largest AZ"
    x-axis ["00:00", "04:00", "08:00", "12:00", "16:00", "20:00", "22:00"]
    y-axis "percent of measured capacity" 0 --> 100
    bar [70.2, 34.9, 74.6, 68.4, 65.8, 66.7, 66.8]
    line [70, 70, 70, 70, 70, 70, 70]
```

The 08:00 bar is above the line, and the reason is worth saying out loud in an interview: **small fleets
suffer from rounding.** Ten instances spread 4/3/3 lose 40% of capacity when the zone with four fails,
not 33%. The fix is cheap — a minimum that keeps the fleet in multiples of three at low counts, or a
slightly lower target at small fleet sizes — but only if someone has done the arithmetic.

### The contrast: `checkout-api` does not survive an AZ loss at peak

`checkout-api` scales on a 70% target (doc 13), which is a perfectly good *steady-state* target and a
bad *post-failure* one:

```
Peak                              3,400 req/s on 41 pods (14/14/13)
Lose the AZ with 14 pods          27 pods × 120 req/s = 3,240 req/s of capacity
Utilisation after the loss        3,400 ÷ 3,240 = 104.9%   ✗ over capacity
```

To survive without scaling, `checkout-api` would need 41 pods in the *surviving two* AZs, so about 62
pods in total (21/21/20), running at 3,400 ÷ (62 × 120) = **45.7%**. That costs only 21 more pods × 2
vCPU = 42 vCPU at peak. Riverbend has not done it, and the reason is the most useful lesson in this
section: **62 pods × 12 database connections = 744, and** `orders-db` **allows 600.** The capacity plan for
the stateless tier is blocked by a limit in a different tier (doc 16, `F-03`). Until RDS Proxy is in
front of `orders-db`, Riverbend has *chosen* to accept about three minutes of degraded checkout after an
AZ loss at peak, while the HPA and Karpenter add pods in the surviving zones. That choice is written in
the zonal-failure runbook with its cost, which is the difference between a decision and a discovery.

## Static stability: capacity that does not need the control plane

AWS separates every service into a **data plane** — the part that does the work, such as a running
instance serving requests or an ALB forwarding them — and a **control plane** — the part that changes
configuration, such as `RunInstances`, `CreateFleet`, or registering a target. Control planes are more
complex, change more often and are busier during large events, so they are more likely to be impaired
when you need them.

A design is **statically stable** when it ++*keeps working through a failure without making any control
plane calls.*++ The AWS Builders' Library article
[Static stability using Availability Zones](https://aws.amazon.com/builders-library/static-stability-using-availability-zones/)
uses exactly the arithmetic above: run enough capacity in each zone that losing one leaves enough.

Compare Riverbend's original `catalog-search` design with the current one:

```mermaid
flowchart LR
    subgraph REACT["Reactive design: 15 instances at 80 percent"]
        RA["use1-az1\n5 instances"]
        RB["use1-az2\n5 instances"]
        RC["use1-az4\n5 instances"]
        RC -->|"AZ fails"| RX["10 left = 3,800 req/s\nfor 4,560 offered: 120%"]
        RX --> RL["ASG must launch 8 more\n12 min 45 s each, during\nthe busiest control-plane hour"]
    end
    subgraph STABLE["Statically stable: 27 instances at 44 percent"]
        SA["use1-az1\n9 instances"]
        SB["use1-az2\n9 instances"]
        SC["use1-az4\n9 instances"]
        SC -->|"AZ fails"| SX["18 left = 6,840 req/s\nfor 4,560 offered: 66.7%"]
        SX --> SL["No launches needed.\nALB stops routing to az4,\nservice continues"]
    end
```

The reactive design needs eight launches (18 − 10) to recover, each taking 12 min 45 s with default
settings (doc 01), at exactly the moment every other team in the Region is also launching. The static
design needs nothing. What it costs, using the daily average search demand of 1,875 req/s (41% of peak,
the same ratio as the edge's 7,400 ÷ 18,000):

```
Reactive, target 80% of 380 = 304 req/s per in stance  → 1,875 ÷ 304 ≈ 6.2 → about 7 instances on average
Stable,   target 170 req/s per instance               → 1,875 ÷ 170 ≈ 11.0 → about 12 instances on average
Difference                                             ≈ 5 instances
Cost                                                   5 × $0.4284/h × 730 h ≈ $1,564/month
                                                       (r7g.2xlarge on-demand list price, us-east-1, at writing)
```

About $1,560 a month buys the removal of a thirteen-minute search outage during every peak-hour AZ
failure. That is the conversation to have with whoever owns the budget, with these numbers on the page.

**When static stability is not worth it:** batch and asynchronous tiers, where an AZ loss means a
longer queue rather than failed requests, and internal tools. Reserve the cost for synchronous paths
whose failure loses revenue or trust.

## When you ask EC2 for capacity and it says no

EC2 capacity is finite and is held in **capacity pools**: one instance type, in one AZ, under one
purchase option (On-Demand or Spot). When a pool is empty, `RunInstances` or `CreateFleet` fails with
`InsufficientInstanceCapacity` (ICE). It is not an error in your account; there are simply no
`r7g.2xlarge` hosts free in `use1-az4` at that moment.

How it looks:

- **EC2 Auto Scaling** records a failed launch in the group's activity history ("We currently do not
have sufficient r7g.2xlarge capacity in the Availability Zone you requested…") and retries, and it
will try other AZs in the group — which keeps capacity growing but leaves the group unbalanced until
AZ rebalancing later moves instances back.
- **Karpenter** marks that offering (type, zone, capacity type) as unavailable for a few minutes and
immediately tries the next-cheapest type the NodePool allows.

The defence is to give EC2 more pools to choose from. A pool is a combination, so the count multiplies:

```
catalog-search, one instance type:     1 type  × 3 AZs × 1 purchase option = 3 pools
catalog-search, four instance types:   4 types × 3 AZs × 1                 = 12 pools
Karpenter general NodePool:            ~60 types × 3 AZs × 2               = ~360 pools
```

⚠️ For an ASG behind an ALB, diversify **within the same capacity**. Round robin sends each target the
same number of requests, so an `r6g.2xlarge` (measured at 300 req/s) mixed with `r7g.2xlarge` (380
req/s) receives the same 170 req/s and runs at 57% instead of 45% — and after an AZ loss, 85%.
`catalog-search`'s list is `r7g.2xlarge`, `r7gd.2xlarge`, `r8g.2xlarge` (each measured, each within 5%
of 380 req/s), with a separate launch template for the x86 fallback `r7i.2xlarge`, which carries its
own AMI.

Here is the order Riverbend tries things in when ICE appears during a scale-out:

```mermaid
flowchart TD
    A["Launch fails:\nInsufficientInstanceCapacity"] --> B{"Other types of the\nsame capacity allowed?"}
    B -->|yes| C["ASG or Karpenter tries\nthe next type in that AZ"]
    B -->|no| D{"Other AZs in the group\nhave room?"}
    C --> OK["Capacity arrives"]
    D -->|yes| E["Launch there: group becomes\nunbalanced, N-1 weakens"]
    D -->|no| F{"Capacity Reservation\nheld for this tier?"}
    E --> OK
    F -->|yes| G["Launch into the ODCR"]
    F -->|no| H["Add an override instance type\nor accept degraded capacity"]
    G --> OK
    H --> I["Shed load or degrade:\ndoc 16 runbook"]
```

## Capacity guarantees versus billing discounts

AWS sells two kinds of commitment that sound alike and do opposite things.

- **On-Demand Capacity Reservations (ODCRs)** reserve capacity for a specific instance type in a
specific AZ. You pay the On-Demand rate for the reservation whether an instance uses it or not; a
running instance of that type in that AZ consumes it. This *is* a guarantee.
- **Zonal Reserved Instances** also include a capacity reservation for their type and AZ.
- **Capacity Blocks for ML** reserve GPU instances for a fixed future window.
- **Savings Plans** and **Regional Reserved Instances** are **billing constructs**. They discount usage
you were going to pay for. They reserve nothing. When `use1-az4` has no `r7g.2xlarge`, a Savings Plan
does not create one.

```mermaid
flowchart TD
    Q["Commitment you hold"] --> A{"Names an AZ and\nan instance type?"}
    A -->|yes| B["ODCR, zonal RI,\nor Capacity Block"]
    A -->|no| C["Savings Plan or\nregional RI"]
    B --> D["Capacity is held for you:\nlaunch succeeds in that pool"]
    C --> E["Price is discounted:\nlaunch can still fail with ICE"]
    D --> F["Savings Plans discount\nthe ODCR's charges too"]
```

The two combine: a Savings Plan's discount applies to ODCR charges, so a reservation you also have a
Savings Plan for costs the discounted rate.

What would a reservation cost for `catalog-search`? Reserving the full peak of 27 instances would leave,
on an average hour, about 27 − 12 = 15 reserved instances idle. Riverbend reserves **18** — the number
that must exist after an AZ loss at peak — and accepts ICE risk for the top nine:

```
Idle reservation on an average hour   18 − 12 = 6 instance-equivalents
Cost of the guarantee                 6 × $0.4284/h × 730 h ≈ $1,876/month before discounts
```

(This uses the daily average instance count, a simplification: in reality the idle count varies hour by
hour, from 12 idle at 04:00 to none from late afternoon.)

## Service quotas: the limits nobody put on the dashboard

Every AWS account has **service quotas**: per-Region ceilings on resources and API rates. Most are
adjustable on request; the request can take hours, and large increases are reviewed. The ones that
block scale-out, with where each bites at Riverbend:

- **On-Demand instance vCPUs**, counted per instance-family group. The one that matters is "Running
On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances", quota code `L-1216C47A`, counted in vCPUs
across all those families.
- **Spot vCPUs**, a separate quota for the same families.
- **Elastic IP addresses** (5 per Region by default) — relevant to `rb-partner-nlb`'s three EIPs and to
NAT gateways.
- **Network interfaces per Region**, which the VPC CNI consumes on EKS.
- **Elastic Load Balancing**: load balancers per Region, target groups per Region, targets per load
balancer, rules per ALB (100 by default — doc 02's `L-03`), certificates per ALB.
- **Lambda concurrent executions** (1,000 per Region by default; Riverbend has 10,000) — doc 14.
- **EC2 API request rates**, enforced as token buckets per API action per account per Region (`Q-09`).

Riverbend's On-Demand vCPU arithmetic for `us-east-1`:

```
rb-prod-use1 nodes                 380, averaging 16 vCPU = 6,080 vCPU
  of which On-Demand (60%)         228 nodes = 3,648 vCPU
  of which Spot (40%)              152 nodes = 2,432 vCPU (Spot quota, not On-Demand)
catalog-search at max              45 × 8 = 360 vCPU
Other On-Demand EC2                ~300 vCPU
On-Demand total at peak            3,648 + 360 + 300 = 4,308 vCPU
On-Demand quota                    5,000 vCPU → 86% used at peak
```

86% looks fine until you ask what happens if Spot disappears. Karpenter's `general` NodePool allows
both capacity types, so when Spot pools empty it launches On-Demand instead — correctly — and that
needs On-Demand quota:

```
Spot capacity that would fall back   2,432 vCPU
On-Demand needed                     4,308 + 2,432 = 6,740 vCPU
Quota                                5,000 vCPU → 1,740 vCPU short ≈ 108 nodes of 16 vCPU cannot launch
```

That is `Q-03`. Check quota usage with the Service Quotas API, and alarm on it through CloudWatch's
`AWS/Usage` namespace:

```bash
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A \
  --query 'Quota.Value'
aws cloudwatch get-metric-statistics --namespace AWS/Usage --metric-name ResourceCount \
  --dimensions Name=Service,Value=EC2 Name=Type,Value=Resource Name=Resource,Value=vCPU \
               Name=Class,Value=Standard/OnDemand \
  --start-time "$(date -u -v-1d +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
  --period 3600 --statistics Maximum
```

## Subnet address space is a capacity limit too

On EKS with the VPC CNI, every pod gets a real VPC IP address from the node's subnet, so subnet size is
a ceiling on pods and nodes. Doc 10's `I-05` explains the mechanism from the load-balancer side; here is
the capacity arithmetic that made Riverbend change its configuration.

`rb-prod-use1` has one `/19` subnet per AZ for nodes and pods: 8,192 addresses minus 5 that AWS
reserves = **8,187 usable**, so **24,561** across three AZs. With the VPC CNI defaults, each node keeps
one spare network interface (ENI) attached and fully stocked with addresses (`WARM_ENI_TARGET=1`), so
that new pods start without waiting for an address. On a 16-vCPU node type with 30 addresses per ENI:

```
Pods per node on average          3,100 ÷ 380 ≈ 8 → fits on the first ENI (29 pod addresses)
ENIs attached per node            1 in use + 1 warm = 2
Addresses held per node           2 × 30 = 60
Addresses held by the cluster     380 × 60 = 22,800
Actually used                     3,100 pods + 380 nodes = 3,480
Free in the three subnets         24,561 − 22,800 = 1,761 → room for about 29 more nodes
```

```mermaid
pie title rb-prod-use1 subnet addresses with CNI defaults
    "In use by pods and nodes" : 3480
    "Held idle as warm addresses" : 19320
    "Free" : 1761
```

Most of the address space was reserved, idle, against pods that would never start. And it gets worse
in an AZ failure: the surviving two subnets hold 16,374 addresses, already two-thirds full, while
Karpenter tries to launch replacements into them (`Q-07`). Riverbend's fix was `WARM_ENI_TARGET=0` with
`WARM_IP_TARGET=5` and `MINIMUM_IP_TARGET=10`, which cuts held addresses to about 15 per node (5,700 for
the cluster), plus **prefix delegation**, which assigns /28 blocks to ENIs and raises pods per node.

## Spot: capacity that can leave with two minutes' notice

**Spot Instances** are spare EC2 capacity sold at a large discount, which EC2 can reclaim with a
**two-minute interruption notice**. It may also send an earlier **rebalance recommendation** when an
instance's risk of interruption rises. Spot is excellent for capacity you can lose; the planning
question is *which* capacity that is.

Riverbend's rule is simple to state: **Spot only above the static-stability floor.** The floor is what
must exist after an AZ loss — 18 `catalog-search` instances at peak, the `checkout-api` pods, the
`partner-gateway` pods. Those run On-Demand. The 40% of `rb-prod-use1` that is Spot hosts stateless,
non-critical services: recommendations, reviews, seller reports, image tooling.

For an ASG, the floor is expressed directly in the mixed instances policy:

```json
"InstancesDistribution": {
  "OnDemandBaseCapacity": 18,
  "OnDemandPercentageAboveBaseCapacity": 0,
  "SpotAllocationStrategy": "price-capacity-optimized"
}
```

The first 18 instances are always On-Demand; above that, all Spot, chosen by
**price-capacity-optimized**, which prefers the pools least likely to be interrupted and then the
cheapest among them. (For `catalog-search` Riverbend in fact uses `OnDemandPercentageAboveBaseCapacity: 100` — no Spot at all — because a replacement takes 12 minutes 45 seconds; the JSON shows how a tier
with fast replacement would do it.)

**Capacity Rebalancing** makes an ASG act on rebalance recommendations: it launches a replacement
before the at-risk instance is interrupted. With a termination lifecycle hook, the old instance drains
from the ALB in time:

```mermaid
sequenceDiagram
    participant EC2 as EC2 Spot service
    participant ASG as Auto Scaling group
    participant NEW as Replacement instance
    participant OLD as At-risk instance
    participant ALB as ALB target group
    EC2->>ASG: rebalance recommendation for OLD
    ASG->>NEW: launch replacement in another pool
    NEW->>ALB: registered, health checks begin
    ALB->>ASG: NEW healthy
    ASG->>OLD: Terminating Wait, lifecycle hook
    ASG->>ALB: deregister OLD
    ALB->>OLD: draining, no new requests
    OLD->>ASG: complete-lifecycle-action
    ASG->>OLD: terminate
    EC2-->>OLD: interruption notice may still arrive, two minutes before reclaim
```

⚠️ If the interruption notice comes first (no recommendation, or the replacement is still starting),
everything after "deregister OLD" must fit inside 120 seconds. With the ALB's default deregistration
delay of 300 seconds it cannot (doc 07, `C-03`).

## Planning for the peak of peaks

Steady-state planning protects the ordinary evening. Known events — Riverbend's Black Friday, Gateline's
onsale — need every layer prepared in advance, because nothing reactive follows a 100× step in ten
seconds. MicroservicesPOF's `N-14` (planning against the wrong peak) is the general failure; the AWS
preparation for Gateline's onsale (doc 01's numbers) is a sequence with lead times:

```mermaid
timeline
    title Gateline onsale preparation, lead times
    T minus 14 days : Quota increases filed - Fargate vCPU, Lambda, DynamoDB
    T minus 7 days : Capacity Reservations if EC2 is involved
    T minus 1 day : LCU reservation requested for gl-onsale-alb
    T minus 2 hours : DynamoDB warm throughput raised on seat-inventory
    T minus 1 hour : LCU reservation verified as active
    T minus 30 minutes : seat-service minimum raised to 180 tasks
    T : Waiting room admits 250 users per second
```

Every item has a lead time longer than the event, which is the point: **the preparation is the
capacity plan**. Doc 21 turns this into a checklist.

## The failure catalogue

### Q-01 · No headroom to survive an AZ loss

**What you see.** `use1-az4` is impaired at 20:30 on a weekday. After the zonal shift (doc 06),
`checkout-api` p99 rises from about 280 ms to over 2 seconds and around 4% of checkouts fail for about
three minutes, until new pods arrive in the surviving zones. Search is unaffected.

**Mechanism.** `checkout-api` runs at 70% at peak: 41 pods, 14 of them in `use1-az4`. Losing them leaves
27 pods × 120 req/s = 3,240 req/s of capacity for 3,400 req/s of demand — 104.9%. `catalog-search`, run
at 44.4%, drops to 66.7% and does not notice. Same AZ failure, two different headroom policies, two
different outcomes. MicroservicesPOF's `N-01` is the general form.

**Confirm it.** For each service, compute utilisation after losing its largest AZ, from live data:

```bash
# pods per zone for one service
kubectl get pods -n checkout -l app=checkout-api -o json \
 | jq -r '.items[].spec.nodeName' \
 | xargs -I{} kubectl get node {} -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}' \
 | sort | uniq -c
```

Then `peak demand ÷ (pods outside the largest zone × measured capacity per pod)`. Anything above your
post-failure ceiling is exposed.

**Recover.** During the event: shed or degrade non-essential work on the affected path (Riverbend turns
off recommendation widgets on the checkout page), and let the HPA and Karpenter add pods. Raising
`minReplicas` helps only if nodes and database connections are available.

**Prevent.** Set each critical tier's target from `u × (Z − 1) / Z`, or write down that you accept
degradation and for how long. For `checkout-api` the blocker is `orders-db` connections (doc 16,
`F-03`); the plan is RDS Proxy, then a 45.7% target.

### Q-02 · InsufficientInstanceCapacity during scale-out

**What you see.** During the evening ramp, `catalog-search` lags its target for several minutes — 23
instances running against 27 wanted — and the ASG's activity history shows repeated failed launches in
`us-east-1d`. By the time it catches up, the group is spread 12/12/3 across zones.

**Mechanism.** The group allowed only `r7g.2xlarge`. That pool in `use1-az4` was empty. The ASG retried
and launched in the other two zones instead, so total capacity caught up, but now one AZ holds 3
instances and the other two hold 12 each: losing either large zone leaves 15 instances = 5,700 req/s
for 4,560 offered — 80%, above the 70% ceiling. The scale-out succeeded and the N − 1 guarantee quietly
disappeared.

**Confirm it.**

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name catalog-search-prod \
  --max-items 20 --query 'Activities[].[StartTime,StatusCode,StatusMessage]' --output text
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names catalog-search-prod \
  --query 'AutoScalingGroups[0].Instances[].AvailabilityZone' --output text | tr '\t' '\n' | sort | uniq -c
```

**Recover.** Add an equal-capacity override type to the mixed instances policy (`r7gd.2xlarge`,
`r8g.2xlarge`); the next launch in `us-east-1d` uses it, and AZ rebalancing evens the group out.

**Prevent.** Diversify across same-capacity types; hold an ODCR for the floor (18 instances); and alarm
on per-AZ imbalance (instances in the largest AZ ÷ total > 0.40 for a three-AZ group).

### Q-03 · A service quota blocks scale-out

**What you see.** During a Spot shortage, Karpenter logs `VcpuLimitExceeded` errors from EC2 for
On-Demand launches, and about a hundred pods stay Pending even though EC2 has On-Demand capacity to
give.

**Mechanism.** The arithmetic above: when 2,432 vCPU of Spot fall back to On-Demand, On-Demand demand
becomes 6,740 vCPU against a 5,000 vCPU quota. The fallback behaviour was correct and the quota had been
sized for a world where Spot always exists.

**Confirm it.** Karpenter's logs name the error; `aws service-quotas get-service-quota` gives the limit;
the `AWS/Usage` `ResourceCount` metric gives current usage.

**Recover.** Request an increase (raise a support case for urgency). Meanwhile, restrict the On-Demand
fallback to critical workloads by giving non-critical NodePools `capacity-type: spot` only, so they stay
Pending instead of consuming quota the critical tiers need.

**Prevent.** Size On-Demand quota for "all Spot gone" for every workload allowed to fall back, alarm at
80% of quota using `SERVICE_QUOTA()` metric math in CloudWatch, and review quotas before every planned
event.

### Q-04 · Recovery depends on launching capacity during the event

**What you see.** In Riverbend's original design, an AZ failure at peak caused a thirteen-minute search
outage even though the ASG behaved perfectly.

**Mechanism.** The reactive design above: 15 instances at 80%; losing five leaves 120% load; recovery
needed eight new instances at 12 min 45 s each, launched through the EC2 control plane during a regional
event. The design was not statically stable: its recovery path *was* a control-plane path.

**Confirm it.** For each critical tier ask: "If no API call succeeds for 30 minutes, does this tier
survive losing an AZ?" If the answer involves the word "scale", it is not statically stable.

**Recover.** During the event, shed load and admit traffic at the rate remaining capacity can serve.

**Prevent.** Pre-provision to N − 1 for synchronous critical paths (≈ $1,560/month for `catalog-search`)
and keep reactive scaling for demand growth only. Doc 16 explains why loops that remove capacity are
faster than the loops that add it.

### Q-05 · Savings Plans mistaken for a capacity guarantee

**What you see.** Before Black Friday, finance reports "we have committed to the capacity" — a
three-year Compute Savings Plan. On the day, `catalog-search` hits ICE in two AZs.

**Mechanism.** A Savings Plan is a pricing commitment: a dollar-per-hour spend in exchange for a
discount. It is not tied to any AZ or instance type and reserves nothing.

**Confirm it.**

```bash
aws ec2 describe-capacity-reservations \
  --filters Name=instance-type,Values=r7g.2xlarge Name=state,Values=active \
  --query 'CapacityReservations[].[AvailabilityZone,TotalInstanceCount,AvailableInstanceCount]'
```

An empty result means there is no capacity guarantee, whatever the billing console shows.

**Recover.** Create ODCRs immediately — they can be created on demand when capacity exists, and are
cancelled after the event.

**Prevent.** Use the right words in planning documents: "reserved capacity" only for ODCRs, zonal RIs
and Capacity Blocks; "committed spend" for Savings Plans. Book event ODCRs well ahead.

### Q-06 · Spot used below the floor

**What you see.** A cost initiative moves `catalog-search` to 50% Spot. Weeks later, a Spot reclaim
wave in one pool removes seven instances at peak, and search degrades for twelve minutes with every AZ
healthy.

**Mechanism.** The fleet's N − 1 headroom was spent by a Spot reclaim instead of an AZ loss. Losing seven
of 27 instances leaves 20 × 380 = 7,600 req/s — survivable at 60% — but if the reclaim coincides with
the uneven spread from `Q-02`, or happens in the same AZ that then fails, the margin is gone, and each
replacement takes 12 min 45 s.

**Confirm it.** The ASG's activity history shows `Spot instance interruption` causes; compare with the
On-Demand base.

**Recover.** Set `OnDemandPercentageAboveBaseCapacity` to 100 until the review is done.

**Prevent.** `OnDemandBaseCapacity` at least the post-failure floor, Spot only above it, and Spot only
for tiers whose replacement time is short compared with the interruption rate.

### Q-07 · Subnet addresses run out in the surviving zones

**What you see.** After an AZ loss, Karpenter launches nodes in the two surviving zones that come up
but cannot start pods: `failed to assign an IP address to container`. Pods stay in `ContainerCreating`.

**Mechanism.** With CNI defaults the cluster held 22,800 of 24,561 addresses. The two surviving subnets
held about 15,200 of their 16,374. Replacing a third of the cluster (about 127 nodes × 60 addresses =
7,620) cannot fit in the remaining ~1,170.

**Confirm it.**

```bash
aws ec2 describe-subnets --filters Name=tag:kubernetes.io/role/internal-elb,Values=1 \
  --query 'Subnets[].[AvailabilityZone,CidrBlock,AvailableIpAddressCount]' --output table
```

**Recover.** Lower warm targets on the CNI immediately (`kubectl set env daemonset aws-node -n kube-system WARM_ENI_TARGET=0 WARM_IP_TARGET=5 MINIMUM_IP_TARGET=10`) so nodes release idle addresses.

**Prevent.** Size subnets for "two zones hold everything", use warm IP targets or prefix delegation, and
consider a secondary CIDR range for pods. Alarm on `AvailableIpAddressCount` per subnet.

### Q-08 · Per-instance capacity assumed, not measured

**What you see.** After a release adding a new ranking model, `catalog-search` looks healthy at its
usual instance counts, but an AZ failure drill shows p99 at 900 ms in the surviving zones.

**Mechanism.** The new model made each query about 30% more expensive: measured capacity fell from 380
to about 290 req/s. The target stayed at 170 req/s per instance, which is now 170 ÷ 290 = 58.6% instead
of 44.4%. After losing an AZ: 4,560 ÷ (18 × 290) = 87% — past the knee.

**Confirm it.** Compare CPU per request before and after the release (CPU utilisation ÷ requests per
target), or rerun the step load test.

**Recover.** Lower the target to 290 × 0.444 ≈ 129 req/s per instance (7,740 per minute) immediately.

**Prevent.** Make the capacity test part of the release pipeline for capacity-critical services, and
store the measured capacity next to the scaling target so a reviewer can see when they disagree.

### Q-09 · EC2 API throttling during a mass scale-out

**What you see.** During a regional event, launches fail or slow down with `RequestLimitExceeded`, and
Karpenter and several ASGs report retries with back-off.

**Mechanism.** EC2 API rates are limited per account per Region, per API action, as token buckets. An
AZ event makes dozens of ASGs, Karpenter, and monitoring tools that poll `DescribeInstances` all call the
API at once. The launches compete with the describes for the same account's budget.

**Confirm it.** CloudTrail shows `errorCode: Client.RequestLimitExceeded`; group by `eventName` and
`userAgent` to see who is spending the budget.

**Recover.** Stop or slow non-essential callers — inventory scanners, dashboards that poll describes.

**Prevent.** Event-driven tooling (EventBridge) instead of polling; separate accounts per major workload,
which also separates their API budgets; and request rate increases for the actions you depend on.

### Q-10 · Planning against the average day

**What you see.** The plan held for every normal evening and failed on the one evening that mattered.

**Mechanism.** Capacity, quotas, reservations and LCU reservations were sized from the normal daily
peak. A known event has a different peak and, for Gateline, a different *shape* — a step rather than a
ramp — so every reactive mechanism is too slow at once.

**Confirm it.** Compare the plan's assumed peak with the forecast for each event on the calendar.

**Recover.** Admission control (Gateline's waiting room) converts the excess into a queue while
capacity is added.

**Prevent.** The timeline above: every lead-time item scheduled from the event date backwards, with an
owner, and verified the day before.

## What to take away

1. Capacity planning is separate from autoscaling: it decides what must already exist when something

   fails and what could stop you getting more.
2. Measure per-instance capacity with a step load test on real traffic. `catalog-search`'s 380 req/s at

   p99 120 ms is the number everything else multiplies, and it expires with each significant change.
3. To survive an AZ loss without launching anything, run at no more than `u × (Z − 1) / Z`: 46.7% for

   three AZs at a 70% ceiling. Set the scaling target to that value and the fleet satisfies N − 1 every
    hour; watch rounding in small fleets.
4. Static stability means recovery needs no control-plane calls. For `catalog-search` it costs about

   $1,560 a month and removes a thirteen-minute outage during peak-hour AZ failures.
5. Headroom in one tier can be blocked by a limit in another: `checkout-api` cannot move to a 45.7%

   target until `orders-db` connections stop capping it.
6. ICE is normal. Diversify across same-capacity instance types (round robin does not know sizes) and

   hold ODCRs for the floor.
7. ODCRs, zonal RIs and Capacity Blocks reserve capacity; Savings Plans and regional RIs only discount

   it.
8. Quotas, subnet addresses and EC2 API rates are capacity limits. Size On-Demand quota for "all Spot

   gone", and subnets for "two zones hold everything".
9. Spot belongs above the static-stability floor, and any drain must fit inside its 120-second notice.
10. For a known event, the preparation timeline is the capacity plan: quotas, reservations, LCU

    reservation, warm throughput and scheduled minimums, each with a lead time longer than the event.
