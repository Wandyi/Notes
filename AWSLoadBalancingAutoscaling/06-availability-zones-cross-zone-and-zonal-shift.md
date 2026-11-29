# Availability Zones, Cross-Zone Load Balancing, and Zonal Shift — the Unit of Failure and of Cost

Every architecture diagram for an AWS service shows three boxes labelled with Availability Zones,
and most of the decisions that make those boxes useful are never written down. Which zone does a
request *enter* through? Once inside, may it cross to another zone? When one zone is sick but not
dead, who notices, and how is traffic moved away? And when it is moved, is there room for it
elsewhere?

This doc answers those questions in order, because they are the same question asked at different
moments. An **Availability Zone** (AZ) is the unit AWS promises will fail independently, so it is
the unit you design your failure behaviour around. It is also, less obviously, a unit of *cost*:
bytes that cross from one zone to another are billed, and a load-balancing setting that looks like a
pure availability choice can be the largest line on a networking bill. The collection's fifth thesis
is the summary:

> **Zones are the unit of both failure and cost.** Cross-zone load balancing evens out load, but it
> spends money on some load balancer types and it spreads a sick zone's problems to requests that
> entered through healthy zones.

The examples use Riverbend's production account in us-east-1 — zones `use1-az1`, `use1-az2` and
`use1-az4` — its `rb-public-alb` and `rb-partner-nlb`, the `checkout-api` and `catalog-search`
fleets, and Lantern's 10 TB/hour log-ingest NLB. All numbers come from
[doc 01](01-the-running-systems-and-their-numbers.md).

## What an Availability Zone is, and why you design around it

An AWS Region is a geographic area — us-east-1 is Northern Virginia. Inside it are several
Availability Zones. Each zone is one or more data centres with its own power, cooling and network
connections, placed far enough from the others that a fire, a flood or a power failure in one is
unlikely to affect another, and close enough that the network between them is fast. AWS describes
the separation as up to about 100 km and the latency as single-digit milliseconds. Riverbend's own
measurement between its instances: about **0.15 ms** round trip inside one zone and about **1.1 ms**
between zones.

Two kinds of zonal failure matter, and they need different handling:

- **A clean zonal failure** — the zone, or a large part of it, is unreachable. Everything in it
  fails its health checks quickly. Load balancers and DNS route around it with no help from you,
  *provided* you have enough capacity in the other zones. This is rare.
- **A gray zonal failure** — something in one zone is degraded: elevated packet loss, slow storage,
  a fraction of hosts misbehaving. Most requests succeed; some are slow or fail. Health checks,
  which are tiny and infrequent, usually still pass. This is more common, and the load balancer will
  *not* route around it for you. `Z-01` is this case.

The whole design of zonal resilience comes down to two numbers you must know for every tier: what
happens to utilisation when one zone's capacity disappears, and how quickly traffic can be moved
away from a zone that is sick but still passing health checks.

## AZ names are not AZ identities

Before any of the mechanics, a trap that causes real outages in multi-account organisations.

The zone *name* `us-east-1a` is not the same physical zone in every AWS account. AWS maps names to
physical zones independently per account, so that everyone's "a" does not pile into the same
building. The **zone ID** — `use1-az1`, `use1-az2`, `use1-az4` — *is* consistent across accounts.

```bash
aws ec2 describe-availability-zones --region us-east-1 \
  --query 'AvailabilityZones[].[ZoneName,ZoneId]' --output table
# In Riverbend's prod account:        In the logistics partner's account:
#   us-east-1a   use1-az4               us-east-1a   use1-az1
#   us-east-1b   use1-az1               us-east-1b   use1-az2
#   us-east-1c   use1-az2               us-east-1c   use1-az4
```

Anything that has to *line up* zones across accounts — a PrivateLink endpoint in the partner's VPC
talking to `rb-partner-nlb`'s zonal nodes, a zonal shift, an incident report that says "us-east-1a
is having problems" — must use zone IDs. This collection uses zone IDs throughout for that reason.
`Z-04` is the incident.

## How a load balancer is laid out across zones

When you create an ALB or an NLB you enable it in a set of subnets, one per zone. AWS places load
balancer capacity — **nodes** — in each enabled zone. The load balancer's DNS name resolves to the
addresses of those nodes. A client resolves the name, picks one of the addresses (most clients pick
the first, or one at random), and connects. That choice decides which zone the request **enters**
through.

Read the diagram from the top: DNS hands the client a set of node addresses spanning all three
zones, and the client's choice of address picks the entry zone. What happens *after* entry depends
on the cross-zone setting, which is the next section.

```mermaid
flowchart TD
    C["Client resolves\nrb-public-alb DNS name"] --> D["Route 53 answers with node IPs\nfrom every enabled zone\nTTL 60 s"]
    D --> N1["Node in use1-az1"]
    D --> N2["Node in use1-az2"]
    D --> N4["Node in use1-az4"]
    subgraph Z1["use1-az1"]
        N1
        T1["targets in az1"]
    end
    subgraph Z2["use1-az2"]
        N2
        T2["targets in az2"]
    end
    subgraph Z4["use1-az4"]
        N4
        T4["targets in az4"]
    end
    N1 --> T1
    N2 --> T2
    N4 --> T4
    N1 -.->|"only if cross-zone is on"| T2
    N1 -.->|"only if cross-zone is on"| T4
```

Two things follow from this layout before cross-zone even enters the picture.

**Traffic arrives per zone in proportion to how clients choose addresses, not in proportion to
capacity.** With many independent clients choosing at random, each zone receives about a third.
With a few large clients that each resolve once and hold connections for hours — CloudFront's
origin connection pools, a partner's integration server — the split can be lopsided for long
periods. `Z-09` is the extreme version.

**Withdrawing a zone's address from DNS is how load balancers move traffic away from a zone.** The
DNS failover thresholds in [doc 05](05-health-checks-and-what-healthy-means.md), the automatic
behaviour when a zone has no healthy targets, and ARC zonal shift (below) all work this way. Its
speed is bounded by DNS caching — the 60-second TTL, plus any client that caches longer (`C-05` in
[doc 07](07-connections-timeouts-keepalive-and-draining.md)).

## Cross-zone load balancing: even load against zonal isolation

**Cross-zone load balancing** decides whether a node may send a request to a target in *another*
zone. With it on, every node spreads across every healthy target in every zone. With it off, a node
only uses targets in its own zone.

The defaults differ by load balancer type, and so does the bill:

| Type | Cross-zone default | Can you change it? | Inter-AZ data charge for node → target traffic |
|---|---|---|---|
| ALB | On at the load balancer | Can be turned off per target group | **None** — AWS does not charge for it |
| NLB | Off | On at the load balancer or per target group | **Charged** at regional data-transfer rates |
| GWLB | Off | On at the load balancer or per target group | **Charged** |

### The arithmetic of turning it off

Work an example with `rb-partner-nlb`, which runs with cross-zone off. Suppose it carries 1,500
requests per second arriving evenly at its three zonal addresses, and `partner-gateway` has 10
targets — but after a node replacement in `use1-az4` only 2 of them are there, so the spread is
4 / 4 / 2.

```
Cross-zone OFF: each zone's node serves only its own zone's targets.
  Each zone receives            1,500 ÷ 3 = 500 req/s
  use1-az1 targets (4):         500 ÷ 4   = 125 req/s each
  use1-az2 targets (4):         500 ÷ 4   = 125 req/s each
  use1-az4 targets (2):         500 ÷ 2   = 250 req/s each   ← double the others

Cross-zone ON: every node spreads across all 10 targets.
  Every target:                 1,500 ÷ 10 = 150 req/s each
```

The chart shows the same thing per target. The bars are cross-zone off; the line is cross-zone on.
The two tall bars are `use1-az4`'s pair:

```mermaid
xychart-beta
    title "partner-gateway req/s per target, 4/4/2 spread"
    x-axis ["az1-a", "az1-b", "az1-c", "az1-d", "az2-a", "az2-b", "az2-c", "az2-d", "az4-a", "az4-b"]
    y-axis "requests per second" 0 --> 300
    bar [125, 125, 125, 125, 125, 125, 125, 125, 250, 250]
    line [150, 150, 150, 150, 150, 150, 150, 150, 150, 150]
```

With cross-zone off, **every zone must hold the same capacity**, or the zone with less capacity runs
hotter. An ASG or a Kubernetes topology-spread constraint that keeps the per-zone count equal is a
precondition, not a nicety. That incident on the NLB is `N-01` in
[doc 04](04-network-and-gateway-load-balancers.md); its ALB counterpart is `Z-05` below.

### Why anyone turns it off anyway

If cross-zone on is more even, why does Riverbend run `rb-partner-nlb` with it off? Two reasons, and
they are both about zones being units.

**Cost**, on NLB and GWLB. With cross-zone on and targets spread evenly over three zones, two thirds
of the bytes a node forwards go to a target in another zone, and each such byte is billed. For a
small service the charge is noise; for Lantern's 10 TB/hour log ingest it is about **$97,300 a
month**, derived in `Z-03`.

**Isolation.** With cross-zone off, a request that enters through `use1-az2` stays in `use1-az2`.
That makes the zone a clean unit: if something is wrong in `use1-az2`, removing `use1-az2`'s address
from DNS removes *all* the traffic that could touch it. With cross-zone on, every zone's node sends
a third of its requests into `use1-az2`, so a gray failure there touches requests from every entry
point, and removing `use1-az2`'s node address from DNS does not, by itself, stop other nodes from
sending requests to `use1-az2`'s targets.

The diagram compares the two when `use1-az2`'s targets are degraded — look at how many arrows reach
the bad zone:

```mermaid
flowchart LR
    subgraph ON["Cross-zone ON"]
        direction TB
        a1["node az1"] --> b2["targets az2\nDEGRADED"]
        a2["node az2"] --> b2
        a4["node az4"] --> b2
        a1 --> g1["targets az1"]
        a4 --> g4["targets az4"]
    end
    subgraph OFF["Cross-zone OFF"]
        direction TB
        c1["node az1"] --> h1["targets az1"]
        c2["node az2"] --> d2["targets az2\nDEGRADED"]
        c4["node az4"] --> h4["targets az4"]
    end
```

With cross-zone on, one third of *every* zone's traffic is affected — one third of all traffic, but
spread across every entry point, so no entry zone is clean. With cross-zone off, the affected third
is exactly the traffic that entered through `use1-az2`, and removing that one zone's DNS address
fixes it. This is why AWS's zonal autoshift (below) has historically been documented as supporting
ALBs only with cross-zone *off*; manual zonal shift has since been extended to cross-zone-on ALBs by
also blocking routing to the shifted zone's targets. Check the current ARC documentation before
relying on either for a cross-zone-on ALB.

When *not* to turn cross-zone off: when your per-zone capacity cannot be kept equal (small fleets of
2–5 targets where one replacement is a 20–50% swing), or when the client population is so lopsided
that per-zone ingress is uneven. Then even load matters more than isolation, and on an ALB it costs
nothing.

## Seeing a gray zonal failure

A clean failure announces itself. A gray one has to be found, and the only reliable way to find it
is to **compare zones with each other**. Absolute thresholds fail because a 2% error rate might be
normal for one service and an emergency for another; a zone whose error rate is five times its
neighbours' is abnormal everywhere.

ALB and NLB metrics in CloudWatch carry an `AvailabilityZone` dimension. Riverbend's zone-comparison
query, as CloudWatch Metrics Insights:

```sql
SELECT SUM(HTTPCode_Target_5XX_Count)
FROM SCHEMA("AWS/ApplicationELB", AvailabilityZone, LoadBalancer)
WHERE LoadBalancer = 'app/rb-public-alb/50dc6c495c0c9188'
GROUP BY AvailabilityZone
```

and the equivalent for `TargetResponseTime` at p99. Two caveats: with cross-zone on, the
`AvailabilityZone` dimension describes the **node** that handled the request, not the target's zone,
so a sick zone's targets show up spread across all three node zones — exactly the blast-radius
diagram above. To compare *target* zones you need the target's address from the access logs (doc 17)
mapped to its subnet, or per-zone metrics emitted by the service itself.

The triage tree Riverbend's on-call uses when an error or latency alarm fires:

```mermaid
flowchart TD
    A["Error or latency alarm fires"] --> B{"Compare the three zones:\nis one zone at least 3x\nworse than the median?"}
    B -->|no| C["Not zonal: look at deploys,\ndependencies, load. Doc 17"]
    B -->|yes| D{"Is it the node zone or\nthe target zone?\naccess-log target IPs by subnet"}
    D -->|"target zone"| E{"Do the other two zones\nhave headroom for 50% more?\nsee Z-02"}
    D -->|"node zone only"| F["Suspect the LB nodes or\nclient path in that zone,\nopen an AWS support case"]
    E -->|yes| G["Start a zonal shift away\nfrom that zone ID, 2 h expiry"]
    E -->|no| H["Scale the other zones first,\nshed low-value traffic,\nthen shift"]
    G --> I["Watch errors fall over\n1 to 2 DNS TTLs, check\nlong-lived connections"]
    H --> G
```

## ARC zonal shift and zonal autoshift

**Amazon Application Recovery Controller (ARC) zonal shift** is a managed operation that moves
traffic for a supported resource away from one zone, for a time you specify, and then moves it back
automatically when the shift expires. For load balancers it works by withdrawing the zone's node
addresses from DNS — and, on a cross-zone-on ALB, by also stopping all nodes from routing to targets
in that zone. You start it with a zone **ID**, never a name:

```bash
# Enable once per load balancer (zonal shift is off by default)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$ALB_ARN" \
  --attributes Key=zonal_shift.config.enabled,Value=true

# During an incident
aws arc-zonal-shift start-zonal-shift \
  --resource-identifier "$ALB_ARN" \
  --away-from use1-az2 \
  --expires-in 2h \
  --comment "INC-4471 elevated 5xx from az2 targets"
```

The set of resource types ARC can shift has grown since launch — load balancers first, then EKS
clusters and EC2 Auto Scaling groups. Check the current supported-resource list rather than assuming.

What happens after you run the command matters more than the command itself. Follow the sequence:

```mermaid
sequenceDiagram
    participant Op as On-call engineer
    participant ARC as ARC zonal shift
    participant DNS as ALB DNS records
    participant N as ALB nodes
    participant Cl as Clients
    Op->>ARC: start-zonal-shift away-from use1-az2, expires 2 h
    ARC->>DNS: withdraw use1-az2 node IPs
    ARC->>N: stop routing to use1-az2 targets, cross-zone on
    Note over N: new requests on every node avoid az2 targets at once
    Cl->>DNS: re-resolve as cached answers expire, TTL 60 s
    DNS-->>Cl: az1 and az4 node IPs only
    Note over Cl: clients holding old az2 node IPs keep using them until they reconnect
    Note over N: az2 targets carry no new requests, the other zones carry 50 percent more each
    ARC->>DNS: at expiry, restore use1-az2 node IPs
```

Two lessons from reading it. First, the shift is fast for *new* requests but the long tail is set by
clients: anything holding a persistent connection to a `use1-az2` node keeps it until the
connection closes. For Waypoint's 900,000 WebSockets that can be hours unless the servers close
them deliberately (`C-04`). Second, the shift moves load; it does not create capacity. The other two
zones each take 50% more, and whether they can is the arithmetic of `Z-02`.

### Zonal autoshift and practice runs

**Zonal autoshift** lets AWS start the shift for you when AWS's own telemetry detects a zonal
impairment that could affect your resources. You opt in per resource, and the price of opting in is
**practice runs**: about once a week, for about 30 minutes, ARC shifts your resource away from a zone
on purpose, to prove you have the capacity to survive a real shift. You must supply an **outcome
alarm** — a CloudWatch alarm that goes into `ALARM` if your application suffers during the practice —
and may supply **blocking alarms**, **blocked dates** and **blocked windows** to stop practice runs
starting at bad times. Since mid-2025 you can also start practice runs on demand and have ARC run a
balanced-capacity check before it starts.

```mermaid
stateDiagram-v2
    [*] --> Scheduled: autoshift enabled, weekly practice
    Scheduled --> Skipped: blocking alarm in ALARM, or blocked date or window
    Scheduled --> Shifted: practice run starts, about 30 min
    Shifted --> Interrupted: outcome alarm goes to ALARM
    Shifted --> Completed: 30 min with outcome alarm OK
    Interrupted --> Restored: ARC ends the shift early
    Completed --> Restored: traffic returns to the zone
    Skipped --> Scheduled
    Restored --> Scheduled
    Scheduled --> Autoshift: AWS detects a zonal impairment
    Autoshift --> Restored: impairment over
```

The practice run is the most valuable part of the feature, because it turns "we survive a zone
loss" from a claim into a weekly measurement. It is also a weekly self-inflicted 33% capacity loss in
one zone, which is why the blocked windows exist — Gateline blocks every published onsale window
(`Z-07`).

## The capacity arithmetic of losing a zone

Moving traffic away from a zone is only safe if the remaining zones can carry it. Run the numbers for
Riverbend's two most important tiers at peak; they come out very differently.

```
catalog-search — sized for zone loss (doc 01, Q-01)
  27 instances, 9 per zone, 4,560 req/s, 380 req/s capacity each
  Lose one zone → 18 instances: 4,560 ÷ 18 = 253 req/s each = 253 ÷ 380 = 66.7%   ✓ survives

checkout-api — sized by an HPA target, not for zone loss
  41 pods (14 / 14 / 13), 3,400 req/s, 120 req/s capacity each, HPA target 70%
  Lose a 14-pod zone → 27 pods: 3,400 ÷ 27 = 126 req/s each = 126 ÷ 120 = 105%   ✗ saturated
```

`checkout-api` survives a zone loss only by scaling out *after* the zone is gone, and the timeline
below shows how long that takes. The HPA has to notice, then Karpenter has to launch nodes — in the
two remaining zones, which every other service is also trying to launch into at the same moment:

```mermaid
gantt
    title checkout-api after a zonal shift away from use1-az2 at peak
    dateFormat mm:ss
    axisFormat %M:%S
    section Traffic
    New requests leave az2 targets :t1, 00:00, 5s
    DNS caches expire, TTL 60 s :t2, 00:00, 60s
    section Saturation
    27 pods at 105 percent :s1, 00:00, 180s
    section Recovery
    HPA notices high utilisation :h1, 00:00, 40s
    Karpenter launches nodes in az1 and az4 :h2, after h1, 55s
    Pods start and register in ALB :h3, after h2, 85s
```

About three minutes at 105% utilisation is three minutes on the steepest part of the latency curve,
and it assumes the remaining zones have instance capacity available (`Q-02`). The general rule, which
[doc 15](15-capacity-planning-headroom-quotas-and-spot.md) derives, is that a tier that must survive
a zone loss *without* scaling must run at no more than `0.70 × 2/3 ≈ 46.7%` steady-state utilisation.
`catalog-search` runs at 44.4%; `checkout-api` at 70% does not, and that is a decision Riverbend has
made knowingly — or should have.

## Rebalancing after the zone comes back

When a zone recovers, EC2 Auto Scaling notices that its instances are unevenly spread — for example
`catalog-search` at 13 / 0 / 14 after the scale-out that compensated for the lost zone — and starts
**AZ rebalancing**: it launches instances in the under-represented zone and then terminates instances
in the over-represented ones. To avoid dropping below desired capacity while it does this, it is
allowed to exceed the group's maximum temporarily by 10% or one instance, whichever is larger.

Rebalancing is correct in the long run and dangerous in the first hour, because a recovering zone is
often still flaky, and every rebalance step terminates instances that were serving fine. `Z-06`
covers when to suspend it.

## The failure catalogue

### Z-01 · Gray failure in one AZ that health checks do not see

**What you see.** A modest, persistent rise in errors or latency — `rb-public-alb`'s target 5xx rate
goes from 0.05% to 1.4%, p99 from 180 ms to 900 ms — with every target `healthy`. No deploy, no
dependency alarm.

**Mechanism.** One zone's network was dropping about 3% of packets between instances and the EBS
volumes behind some of them. Requests that hit an affected instance sometimes stalled on disk or
retransmits. Health probes — one tiny request every 10 seconds per node — usually succeeded, and
needed three failures in a row to matter (`H-03`). With cross-zone on, every node sent a third of its
traffic into the bad zone, so the problem appeared on every entry point at once.

**Confirm it.** Group by **target** zone, not node zone. From access logs, join `target_ip` to its
subnet's zone:

```sql
SELECT s.zone_id, count(*) AS reqs,
       approx_percentile(l.target_processing_time, 0.99) AS p99_s,
       sum(CASE WHEN l.target_status_code LIKE '5%' THEN 1 ELSE 0 END) * 100.0 / count(*) AS pct_5xx
FROM alb_logs l JOIN subnet_map s ON l.target_ip_prefix = s.cidr_prefix
WHERE l.day = '2026/11/18' AND l.hour BETWEEN 19 AND 20
GROUP BY s.zone_id;
--  use1-az1   2,140,331   0.19   0.04
--  use1-az2   2,135,902   1.42   4.11    ← one zone, ~100x the error rate
--  use1-az4   2,151,770   0.18   0.05
```

**Recover.** Zonal shift away from `use1-az2` after checking the other zones' headroom (`Z-02`).
Expect new requests to recover within seconds and long-lived connections over the following minutes.

**Prevent.** Alarm on zone-to-zone *ratios* of error rate and p99, not absolute values. Enable
zonal autoshift with practice runs where your capacity allows. Emit per-zone metrics from services
themselves, labelled with the zone ID.

### Z-02 · Zonal shift with no headroom in the remaining AZs

**What you see.** You shift away from a sick zone and the service gets *worse*: latency rises in the
two healthy zones, error rates climb, and the HPA or ASG scrambles to add capacity.

**Mechanism.** The arithmetic above. `checkout-api` at 70% utilisation becomes 105% when a third of
its pods stop receiving traffic. The shift traded a partial gray failure (a third of requests
degraded) for full saturation (every request slower) for about three minutes — and longer if the
remaining zones cannot supply instances (`Q-02`).

**Confirm it.** Before shifting, compute post-shift utilisation for each tier behind the resource:
`load ÷ (capacity in the remaining zones)`. During the event, the healthy zones' `TargetResponseTime`
rising right after the shift is the signature.

**Recover.** If the sick zone was only partly degraded, ending the shift may be the better option
while you add capacity. Raise `minReplicas` or the ASG's minimum so capacity is added in parallel
rather than waiting for the autoscaler's signal.

**Prevent.** Decide per tier whether it is sized to survive a zone loss without scaling (≤ 46.7%
steady state, `Q-01`) or explicitly accepts degradation during a zone loss. Zonal autoshift practice
runs measure this weekly; an outcome alarm that fires during practice is telling you the answer.

### Z-03 · Cross-zone NLB data charges (Lantern)

**What you see.** The monthly bill's "regional data transfer" line is far larger than expected —
for Lantern, larger than the NLB itself and larger than the EC2 instances behind it.

**Mechanism.** Lantern's 12,000 agents send 10 TB/hour through an NLB to the collector fleet. Agents
connect to the NLB's **zonal DNS name** for their own zone — an NLB publishes one name per zone, of
the form `us-east-1a.<nlb-dns-name>`, using the zone *name* in the load balancer owner's account, so
Lantern's agent tooling maps each agent's zone ID to the right name — and the agent → node hop
stays in-zone. But someone turned cross-zone on to even out collector load, and with collectors
spread evenly, two thirds of the node → target bytes now cross a zone:

```
Bytes forwarded per hour              10 TB   = 10,000 GB
Fraction sent to another zone         2/3     (two of three target zones are "other")
Bytes crossing per hour               10,000 × 2/3 = 6,667 GB
Inter-AZ price                        $0.01/GB out + $0.01/GB in = $0.02/GB
Cost per hour                         6,667 × $0.02 = $133.33
Cost per month                        $133.33 × 730 h = ~$97,300
```

For comparison, the NLB's own capacity charge is 10,000 NLCU × $0.006 = $60/hour, about $43,800 a
month ([doc 18](18-cost-of-load-balancing-and-scaling.md), `M-02`).

**Confirm it.** Cost Explorer filtered to usage type `USE1-DataTransfer-Regional-Bytes`, and the
load balancer attribute:

```bash
aws elbv2 describe-load-balancer-attributes --load-balancer-arn "$NLB_ARN" \
  --query "Attributes[?Key=='load_balancing.cross_zone.enabled']"
```

**Recover.** Turn cross-zone off — but only after making per-zone collector capacity equal, or you
trade a bill for `N-01`'s hot zone.

**Prevent.** For high-byte NLBs, keep cross-zone off, use zonal DNS names for clients, and enforce
equal per-zone capacity with the ASG or topology-spread constraints. Review the regional-transfer
line monthly.

### Z-04 · AZ names differ from AZ IDs across accounts

**What you see.** A PrivateLink connection from a logistics partner has higher latency and a slice of
traffic crossing zones that nobody can explain — or, during an incident, Riverbend shifts away from
"us-east-1a" because the partner reported problems there, and the partner's problem continues.

**Mechanism.** The partner's `us-east-1a` is `use1-az1`; Riverbend's `us-east-1a` is `use1-az4`. The
partner's endpoint subnets and Riverbend's NLB zones were chosen by *name*, so one of the partner's
endpoint zones had no matching NLB zone, and the incident communication pointed both teams at
different buildings.

**Confirm it.** Run `describe-availability-zones` in both accounts and compare the ID columns
(see the command at the top of this doc).

**Recover.** Communicate in zone IDs immediately; shift away from the ID the partner reports.

**Prevent.** Use zone IDs in every runbook, alarm name, dashboard and cross-account design. When
creating an endpoint service, publish the zone IDs it supports.

### Z-05 · Cross-zone turned off on an ALB target group without per-zone capacity balance

**What you see.** After a scale-out, one zone's `catalog-search` instances run at 80% while the
others idle near 45%, and p99 in that zone breaches the SLO.

**Mechanism.** The search team turned cross-zone off on their target group to get the isolation
benefits above. Then a scale-out hit insufficient capacity for `r7g.2xlarge` in `use1-az4` (`Q-02`),
leaving the group at 13 / 13 / 7. With cross-zone off, each zone still received about a third of the
4,560 req/s — 1,520 per zone — so `use1-az4`'s 7 instances carried `1,520 ÷ 7 = 217` req/s each
against `1,520 ÷ 13 = 117` in the other zones.

**Confirm it.** Per-target request counts by zone (`RequestCountPerTarget` with the `AvailabilityZone`
dimension, or access logs), and the ASG's per-zone instance counts.

**Recover.** Turn cross-zone back on for the target group (`load_balancing.cross_zone.enabled` set to
`true`) — on an ALB it costs nothing — while capacity is uneven.

**Prevent.** Only turn cross-zone off when per-zone capacity is guaranteed to be equal, which means
diversified instance types so one zone's shortage of one type does not unbalance the group
([doc 11](11-ec2-auto-scaling-groups-in-depth.md)).

### Z-06 · Rebalancing churn after a zone recovers

**What you see.** An hour after a zonal event ends, the ASG activity history shows a stream of
`Launching a new EC2 instance ... to rebalance` and `Terminating EC2 instance ... to rebalance`
entries, and short error spikes accompany each termination. Some newly launched instances in the
recovering zone fail their health checks.

**Mechanism.** AZ rebalancing does exactly what it should — even out the zones — at the worst time:
the recovering zone is still partially impaired, so new instances there fail, are replaced, and
rebalancing tries again, while terminations in healthy zones remove instances that were serving.

**Confirm it.**

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name rb-catalog-search \
  --max-items 30 --query 'Activities[].[StartTime,StatusCode,Description]' --output table
```

**Recover.** Suspend rebalancing until the zone has been stable for a while — and write the resume
step into the incident checklist, because forgetting it is `E-06`:

```bash
aws autoscaling suspend-processes --auto-scaling-group-name rb-catalog-search \
  --scaling-processes AZRebalance
# later, after the zone has been stable for an hour:
aws autoscaling resume-processes --auto-scaling-group-name rb-catalog-search \
  --scaling-processes AZRebalance
```

**Prevent.** Make "suspend `AZRebalance` during a zonal event, resume after an hour of stability"
part of the zonal-incident runbook.

### Z-07 · A practice run, or an autoshift, at the worst possible moment

**What you see.** At 10:00:00 on an onsale day, as Gateline's traffic steps from 5,000 to 500,000 QPS
at the edge, one zone's `seat-service` tasks stop receiving traffic. The other two zones absorb 50%
more just as admitted load reaches 14,000 req/s at `gl-onsale-alb`.

**Mechanism.** Gateline had enabled zonal autoshift, and the weekly practice run was scheduled into
the onsale window. Nothing was wrong with the zone; the practice deliberately removed a third of
`seat-service`'s capacity. Sized at 180 tasks for the event, the remaining 120 had to carry 14,000
req/s — 117 req/s each against 150 capacity, 78% — survivable, but with no margin for anything else.

**Confirm it.** ARC's practice-run history for the resource; a zonal shift with type
`PRACTICE` in `list-zonal-shifts`.

**Recover.** End the practice run (cancel the zonal shift); it is designed to be cancellable.

**Prevent.** Put every published onsale window into **blocked windows** or **blocked dates**, and wire
a blocking alarm on "event mode" so practice cannot start while it is on. Treat practice runs as
part of the event calendar.

### Z-08 · Cross-zone chatter spreads one zone's latency to every request

**What you see.** A gray failure in one zone (`Z-01`) degrades requests that entered through
*healthy* zones and never touched the bad zone's load balancer targets — and the inter-AZ data
transfer line is high even though the NLB has cross-zone off.

**Mechanism.** Behind the load balancer, services call each other through Kubernetes Services, which
by default spread calls across endpoints in every zone. A request that enters `use1-az1` and fans out
to five internal services crosses into `use1-az2` on two of those calls on average, so a slow zone
slows almost every request, and each crossing is billed.

**Confirm it.** Service-mesh or client-side metrics that show the destination zone of internal calls;
the regional data-transfer line in Cost Explorer.

**Recover.** Zonal shift helps only for traffic the load balancer controls; for internal calls,
temporarily scale the sick zone's pods to zero or cordon its nodes.

**Prevent.** Prefer in-zone endpoints for internal calls — in Kubernetes, `spec.trafficDistribution:
PreferClose` on the Service (beta since 1.31, generally available in 1.33) — while keeping enough
replicas per zone that "prefer close" does not overload a small zone.

### Z-09 · Clients that hard-code one zonal IP defeat zonal failover

**What you see.** `partner-gateway`'s targets in `use1-az2` are degraded, and Riverbend shifts
`rb-partner-nlb` away from that zone. Most seller integrations recover within a minute, but about 140
of the 1,900 sellers keep failing for the whole incident.

**Mechanism.** Those sellers had configured their HTTP client — or a hosts file, or a firewall rule
that only permits one destination — with one of Riverbend's three Elastic IPs instead of the DNS name.
Withdrawing `use1-az2`'s address from DNS moved every client that follows DNS; it could not move
clients that never ask DNS. They kept connecting to the `use1-az2` node, and with cross-zone off that
node forwards only to the degraded `use1-az2` targets. Zonal failover works through DNS, so any client
that bypasses DNS is outside its reach.

**Confirm it.** NLB flow logs or VPC Flow Logs showing source addresses still arriving at the
shifted zone's node after two DNS TTLs; match them against the seller directory.

**Recover.** If the `use1-az2` node itself is fine and only its targets are sick, temporarily turn
cross-zone on for the target group, so that node can forward the pinned clients to healthy targets in
the other zones — accepting the inter-AZ charge for the duration. Then contact the pinned sellers.

**Prevent.** Publish all three Elastic IPs and require partners to allowlist all of them and connect
by DNS name; say so in the integration guide and check it in onboarding. This is the cost of static
IPs, which [doc 02](02-the-elb-family-and-how-each-is-built.md) introduces as `L-01`.

## What to take away

1. **A zone is the unit of failure you design around and a unit of cost you pay for.** Know, for
   every tier, its utilisation after losing a zone and how traffic is moved away from a sick zone.
2. **Use zone IDs (`use1-az2`), never zone names**, in anything shared across accounts or written
   in a runbook. Names map differently per account.
3. **Clients choose the entry zone; cross-zone decides the exit zone.** Turning cross-zone off makes
   zones clean units for isolation and removes NLB inter-AZ charges — but only works if every zone
   has the same capacity.
4. **On an ALB, cross-zone is free; on an NLB or GWLB it is billed.** For Lantern's 10 TB/hour that
   is about $97,300 a month, more than the load balancer itself.
5. **Gray zonal failures are found by comparing zones with each other**, grouped by the *target*
   zone. Health checks will usually not see them.
6. **Zonal shift moves traffic; it does not create capacity.** At 70% utilisation a zone loss means
   105%. Sizing to survive without scaling means about 46.7% steady state.
7. **Practice runs turn "we survive a zone loss" into a weekly measurement** — and are a weekly
   capacity reduction, so block them around known events.
8. **After the zone recovers, slow down.** Suspend AZ rebalancing until the zone is stable, and put
   the resume step in the runbook.
