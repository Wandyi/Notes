# Load Balancing and Autoscaling on AWS — Mechanisms, Failure Modes, Case Studies, and the Staff-Level Interview

A staff-level collection on Elastic Load Balancing and Auto Scaling: how each AWS load balancer is
actually built, how each scaling mechanism actually decides, every way the two break — alone and
together — and the procedures for getting out of each failure. It is written for an engineer
preparing to interview at a company with heavy AWS infrastructure, where "how would you make this
scale?" is a question you will be asked, and where a list of product names is not an answer.

Most material on this subject teaches the two halves separately: here is how an ALB routes, here is
how target tracking works. **Almost every interesting production incident is the two halves
interacting.** A load balancer decides, many times a second, *which* targets are eligible for
traffic. An autoscaler decides, every minute or so, *how many* targets exist. They are two control
loops running at very different speeds, and they are usually wired to the same signal — target
health. So the collection keeps returning to one idea in different forms:

> **The load balancer's health check asks "can this target serve right now?" The autoscaler's
> replacement check should ask "is this instance broken beyond repair?" These are different
> questions. Wiring them to the same endpoint is how a 40-second database failover becomes a
> half-hour outage.**

## Who this is for

Read this if two or more of these are true:

- You are preparing for a staff or principal interview at a company that runs most of its
  infrastructure on AWS, and load balancing or autoscaling is on the syllabus.
- You can configure an ALB and an Auto Scaling group, but you could not say from memory how long it
  takes your service to go from "traffic rose" to "a new instance is serving", term by term.
- You have seen intermittent 502s from an ALB that nobody could explain, and the fix involved a
  keep-alive setting.
- You have watched an Auto Scaling group terminate healthy instances during an incident, or a
  Kubernetes rollout produce errors every single time.
- You run Network Load Balancers in front of long-lived connections and are not sure what happens to
  those connections when you scale out.
- You have a known traffic event — a launch, a sale, an onsale — and need to know which layers
  scale on their own, which need to be reserved, and how far ahead.
- Your load-balancing bill went up and nobody can say which of the four LCU dimensions caused it.

**If you run one service on a handful of instances with steady traffic, stop after doc 00 and doc
05.** Put an ALB in front, keep ALB health checks shallow, use EC2 status checks for replacement,
run enough instances to survive losing one, and set a target-tracking policy on requests per
target. Everything else in this collection is the cost of *spiky* demand, *long-lived*
connections, *many* services sharing infrastructure, or a requirement to survive a *zone* failure
— and if you have none of those, you have not bought the problems.

## Start here, in this order

1. **[00-the-mental-model-two-control-loops.md](00-the-mental-model-two-control-loops.md)** — read
   this first even if you have run ALBs for years. It defines the two loops, why their speeds
   matter more than their features, the shared health signal, the vocabulary every later doc uses
   without re-explaining, and the failure-class letters.
2. **[01-the-running-systems-and-their-numbers.md](01-the-running-systems-and-their-numbers.md)** —
   the two systems every example comes from, with every anchor number derived: Riverbend's 18,000
   requests/second origin peak, its 972-LCU rule-evaluation bill, the 27-instance zone-survival
   fleet, the **12 minutes 45 seconds** default time to useful capacity; Gateline's 500,000-in-10-
   seconds onsale.
3. **[16-coupled-loops-and-metastable-failures.md](16-coupled-loops-and-metastable-failures.md)** —
   if you read only one more, read this one. It is where the two halves meet, and it is what
   interviewers are probing for when they ask a follow-up.
4. Then read in whatever order matches your gap. The docs cross-reference by scenario ID rather
   than assuming you read them in sequence.

If you have **one evening before the interview**, read 00, 01, 05, 07, 12, 16, then
[20-staff-interview-questions.md](20-staff-interview-questions.md), then skim the case studies in
[19](19-case-studies.md).

If something is **broken right now**, go straight to
[17-observability-and-triage.md](17-observability-and-triage.md) — it opens with a 5xx triage tree
keyed on the ALB's own status fields — and use
[21-golden-defaults-and-checklists.md](21-golden-defaults-and-checklists.md) for commands.

If you are **designing an edge or a scaling platform**, read 02, 06, 09, 15 and 16. Those five are
the architecture of the thing.

## Topics

### Part 1 — Foundations

| Doc | Covers |
|-----|--------|
| [00-the-mental-model-two-control-loops.md](00-the-mental-model-two-control-loops.md) | Why each piece was invented, from one server upward; the distribution loop and the capacity loop; their speeds; time to useful capacity as a sum of terms; the shared health signal and how it couples them; dead time, gain, hysteresis and oscillation in plain words; the AWS layer stack and which layers you can pre-provision; vocabulary; the failure-class letters; seven questions to ask in an interview |
| [01-the-running-systems-and-their-numbers.md](01-the-running-systems-and-their-numbers.md) | Riverbend's AWS estate and daily curve; CloudFront-to-ALB arithmetic; the four LCU dimensions derived; `checkout-api` and the database it can overwhelm; `catalog-search`'s zone-survival sizing, scaling target and 12:45 / 5:40 timelines; EKS scale times; Lambda concurrency; the partner NLB; Gateline's waiting room, sizing and onsale schedule; Lantern and Waypoint; the assumptions most likely to be wrong |

### Part 2 — The load balancers

| Doc | Covers |
|-----|--------|
| [02-the-elb-family-and-how-each-is-built.md](02-the-elb-family-and-how-each-is-built.md) | `L-…`: Classic, Application, Network and Gateway Load Balancers and how each is physically built; what each terminates; choosing between them, and between them and VPC Lattice, API Gateway, a service mesh or client-side balancing; quotas that shape architecture; one shared ALB versus one per domain |
| [03-application-load-balancer-in-depth.md](03-application-load-balancer-in-depth.md) | `A-…`: listeners, rules and priorities, target groups and target types, the three routing algorithms and Automatic Target Weights, slow start, stickiness, HTTP/2 and gRPC, the headers it adds, every ALB-generated status code, how an ALB scales, and LCU reservation |
| [04-network-and-gateway-load-balancers.md](04-network-and-gateway-load-balancers.md) | `N-…`: flow hashing and connection-level balancing, static IPs, client IP preservation and hairpinning, TLS on an NLB, idle timeouts, security groups, cross-zone defaults and their cost, PrivateLink, failing open, UDP, and the Gateway Load Balancer for appliance fleets |
| [05-health-checks-and-what-healthy-means.md](05-health-checks-and-what-healthy-means.md) | `H-…`: the four separate health systems and the question each should ask; target states; detection-time arithmetic from the defaults; shallow versus deep checks; failing open; target-group health thresholds and DNS failover; designing the endpoint |
| [06-availability-zones-cross-zone-and-zonal-shift.md](06-availability-zones-cross-zone-and-zonal-shift.md) | `Z-…`: the zone as the unit of failure and of cost; AZ names versus AZ IDs; cross-zone behaviour per load balancer; gray zonal failure; ARC zonal shift and zonal autoshift; rebalancing; per-zone static stability |
| [07-connections-timeouts-keepalive-and-draining.md](07-connections-timeouts-keepalive-and-draining.md) | `C-…`: idle timeouts and keep-alive on both sides of the ALB and the 502 they cause when misaligned; the timeout chain from browser to database; deregistration delay and draining; long-lived connections and reconnect storms; DNS caching clients; retries at every layer |
| [08-tls-certificates-and-edge-security.md](08-tls-certificates-and-edge-security.md) | `T-…`: where TLS terminates and what that costs; ACM issuance and renewal; SNI and certificate quotas; security policies; mTLS on the ALB; WAF and Shield; protecting the origin so nobody bypasses CloudFront |
| [09-global-traffic-route53-global-accelerator-cloudfront.md](09-global-traffic-route53-global-accelerator-cloudfront.md) | `G-…`: Route 53 routing policies and health checks; DNS failover time, derived; Global Accelerator's anycast path; CloudFront in front of an ALB and its origin failover limits; active-active versus active-passive; control plane versus data plane during failover; the survivor-region capacity problem |
| [10-load-balancing-on-eks-aws-load-balancer-controller.md](10-load-balancing-on-eks-aws-load-balancer-controller.md) | `I-…`: the AWS Load Balancer Controller; IP versus instance target mode; IngressGroups and TargetGroupBinding; pod readiness gates; the pod-termination race and the ordering that fixes it; rollouts that outrun registration; VPC CNI IP consumption; EKS Auto Mode |

### Part 3 — The scaling mechanisms

| Doc | Covers |
|-----|--------|
| [11-ec2-auto-scaling-groups-in-depth.md](11-ec2-auto-scaling-groups-in-depth.md) | `E-…`: launch templates and capacity bounds; the instance lifecycle state machine; EC2 versus ELB health checks and the grace period; lifecycle hooks; warm pools; instance refresh and the instance maintenance policy; mixed instances and Spot allocation; Capacity Rebalancing; termination policies; suspended processes |
| [12-scaling-policies-and-the-control-loop.md](12-scaling-policies-and-the-control-loop.md) | `P-…`: simple, step, target tracking, scheduled and predictive scaling; the alarms target tracking creates; instance warm-up; high-resolution target tracking; choosing the metric and its units; the control-theory view of dead time and oscillation |
| [13-kubernetes-autoscaling-on-eks.md](13-kubernetes-autoscaling-on-eks.md) | `K-…`: the HPA algorithm worked through; utilisation as a percentage of requests; custom metrics and KEDA; VPA and its conflict with HPA; Cluster Autoscaler versus Karpenter; consolidation and disruption budgets; Spot interruption handling; overprovisioning; the two-layer delay |
| [14-serverless-and-managed-scaling.md](14-serverless-and-managed-scaling.md) | `S-…`: Lambda concurrency and its scaling rate; reserved and provisioned concurrency; SQS event-source scaling and maximum concurrency; ECS service auto scaling and capacity providers; DynamoDB on-demand and warm throughput; Aurora replica auto scaling |
| [15-capacity-planning-headroom-quotas-and-spot.md](15-capacity-planning-headroom-quotas-and-spot.md) | `Q-…`: utilisation and latency; surviving N − k; static stability; insufficient-capacity errors and diversification; On-Demand Capacity Reservations versus Savings Plans; service quotas; subnet IP space; Spot and which tiers may use it; load testing for per-instance capacity |

### Part 4 — Where the loops meet

| Doc | Covers |
|-----|--------|
| [16-coupled-loops-and-metastable-failures.md](16-coupled-loops-and-metastable-failures.md) | `F-…`: the health-check death spiral; retry storms that make the autoscaler scale the wrong tier; scaling into a database connection limit; cold-start cascades; scaling in during an incident; failover plus autoscaling plus insufficient capacity; which loop may act on which signal; getting out of a metastable state |
| [17-observability-and-triage.md](17-observability-and-triage.md) | `O-…`: what each ALB, NLB and ASG metric measures and where; per-AZ dimensions; ALB access-log fields and the queries that use them; the 5xx triage tree; dashboards, alarms and SLOs at the load balancer |
| [18-cost-of-load-balancing-and-scaling.md](18-cost-of-load-balancing-and-scaling.md) | `M-…`: LCU and NLCU arithmetic; the rule-evaluation dimension; cross-AZ data charges; NAT gateways versus VPC endpoints; idle load balancers; what headroom costs; Spot, Graviton and Savings Plans; the cost of high-resolution metrics and of bot traffic |

### Part 5 — Cases, questions, defaults

| Doc | Covers |
|-----|--------|
| [19-case-studies.md](19-case-studies.md) | `CS-1…CS-10`: ten incidents walked mechanism → signal → recovery → prevention, across Riverbend, Gateline, Lantern and Waypoint |
| [20-staff-interview-questions.md](20-staff-interview-questions.md) | A question bank with model answers, the follow-ups a strong answer invites, what separates a staff answer from a senior one, and two full whiteboard designs |
| [21-golden-defaults-and-checklists.md](21-golden-defaults-and-checklists.md) | Golden configurations with every setting justified; checklists for a new service, a known traffic event, zone-failure readiness and incident triage; the commands in the order you need them |

## The running systems used throughout

Every number in this collection belongs to a concrete system, and the numbers do not change between
docs. [Doc 01](01-the-running-systems-and-their-numbers.md) derives them all; this is the summary.

### Riverbend — the primary example

The online marketplace from [`../Helm`](../Helm/README.md), [`../Kafka`](../Kafka/README.md),
[`../MicroservicesPOF`](../MicroservicesPOF/README.md) and [`../DBMigrations`](../DBMigrations/README.md),
now with its AWS edge and scaling facts.

| Fact | Value | Why it matters |
|---|---|---|
| Origin traffic at `rb-public-alb` | peak 18,000 req/s, trough 2,100, average 7,400 (8.6× daily swing) | Slow enough for reactive scaling to follow; a zone failure is not |
| CloudFront | 72% hit ratio at peak; 64,300 req/s at the edge | A cache-key change can more than double origin load |
| `rb-public-alb` | 64 rules, 52 target groups; 972 LCU at peak from **rule evaluations** | You pay for the largest LCU dimension |
| `checkout-api` (EKS) | 12–60 pods, 120 req/s each; 12 DB connections per pod | 60 × 12 = 720 > `orders-db`'s 600 connections |
| `catalog-search` (EC2 ASG) | r7g.2xlarge, 380 req/s each, 14 GB index; **27 instances at 44%** to survive an AZ at peak | The non-Kubernetes tier, and the slowest to scale |
| Time to useful capacity | **12 min 45 s** default, **5 min 40 s** tuned | The biggest terms are warm-up and health checks |
| `rb-partner-nlb` | TLS, 3 Elastic IPs, 1,900 sellers + 3 PrivateLink partners with 1,200 persistent connections | Static IPs and long-lived connections |
| Lambda `image-resize` | 540 concurrent on average, 7,200 in a burst, capped at 1,000 | Concurrency = rate × duration, and where the queue goes |
| Regions | us-east-1 (AZ IDs `use1-az1`, `use1-az2`, `use1-az4`) and eu-west-1 | Zones are the unit of failure and cost |

### Gateline — the step function

The ticketing platform from [`../MicroservicesPOF`](../MicroservicesPOF/README.md): **5,000 →
500,000 requests/second in 10 seconds** at a published time, 100,000 seats. A CloudFront waiting
room admits **250 users/second**, so `gl-onsale-alb` sees about **14,000 requests/second**; behind
it, 180 ECS Fargate tasks are scheduled in at T−30 minutes, the ALB has an LCU reservation, and the
DynamoDB table's warm throughput is set the day before.

### Supporting systems

| System | Shape | What it demonstrates here |
|---|---|---|
| **Lantern** | Log platform: 10 TB/h from 12,000 hosts through an NLB | Long-lived TCP connections that never rebalance; a cross-zone setting that costs ~$97,000 a month |
| **Waypoint** | Ride-hailing: ~900,000 persistent WebSockets through ALBs | Reconnect storms on scale-in and deploy |

## The theses the collection is built on

1. **A load balancer is a distributed system you do not operate.** It has its own scaling rate, its
   own health model and its own failure modes; you design around its published behaviours and
   reserve its capacity for known events.
2. **Load balancing and autoscaling are two control loops sharing one signal.** Decide which loop
   may act on which signal.
3. **Autoscaling tracks demand; headroom survives failure.** Capacity takes minutes to arrive;
   failures arrive in seconds.
4. **Time to useful capacity is a sum of terms, and the biggest term is rarely the one people
   tune.**
5. **Zones are the unit of both failure and cost.**
6. **Nothing reactive follows a 100× step in 10 seconds.** Pre-provision every layer and convert the
   spike into a queue.
7. **L4 balances connections, L7 balances requests** — and long-lived connections defeat both
   balancing and scaling until you make them end.

## Conventions used across docs

- **Versions and dates.** AWS behaviour described as of late 2026. Where a behaviour arrived
  recently enough that older material contradicts it, the doc marks it ⚠ **version** with the
  month and year — for example LCU reservation (November 2024), configurable NLB TCP idle timeout
  (September 2024), high-resolution target tracking (November 2024), Lambda's per-function scaling
  rate (late 2023). EKS examples assume Kubernetes 1.34 and Karpenter 1.x. Prices are us-east-1 on
  demand and are there to make trade-offs concrete; check current pricing before quoting one.
- **Scenario IDs.** Failure scenarios have stable IDs and are cited by ID across docs. The letter
  identifies the owning doc: **L** load-balancer choice, **A** ALB, **N** NLB/GWLB, **H** health
  checks, **Z** zones, **C** connections, **T** TLS/security, **G** global traffic, **I** ingress on
  EKS, **E** EC2 Auto Scaling groups, **P** policies, **K** Kubernetes autoscaling, **S** serverless
  and managed, **Q** capacity and quotas, **F** coupled loops, **O** observability, **M** money.
  Case studies are `CS-n`. ⚠️ Letters from other collections mean different things — MicroservicesPOF's
  `N-03` is a capacity scenario, not an NLB one — so cross-collection citations always name the
  collection.
- **Scenario shape.** Every scenario has the same five parts: *What you see*, *Mechanism*,
  *Confirm it*, *Recover*, *Prevent*. Mid-incident you want the first and third; in a design review
  you want the second and fifth.
- ⚠️ marks a foot-gun that regularly catches experienced engineers — a default that is wrong for
  most people, or a behaviour that contradicts a reasonable assumption.
- **Words used precisely.** A *target* is what receives traffic; a *node* is one of the machines AWS
  runs to implement your load balancer. *Healthy* always says whose health check decided it.
  *Scaling* always says which loop — the load balancer's own capacity, the number of targets, or
  the nodes under the targets.
- **Commands** assume AWS CLI v2 with credentials for the account in question, `kubectl` pointed at
  the cluster, and `$TG_ARN`, `$LB_ARN` and `$ASG` set where used. Destructive commands are marked,
  and the read-only way to see what they would do comes first.
- **Derivations are shown.** Where a doc states a number — 972 LCU, 27 instances, 12 minutes 45
  seconds — the arithmetic that produced it is on the page with its assumptions named, because a
  number you cannot re-derive is a number you cannot defend in an interview.
