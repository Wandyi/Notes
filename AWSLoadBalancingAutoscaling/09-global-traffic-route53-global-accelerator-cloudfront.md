# Global Traffic — Route 53, Global Accelerator, CloudFront, and What a Regional Failover Really Costs

Everything in docs 02–08 happens inside one Region: a load balancer spreading requests across
targets in three Availability Zones. This doc is about the layer above that, which decides **which
Region a request goes to in the first place** — and, more importantly, how that decision changes when
a Region is unhealthy.

Global routing looks simple on a whiteboard: two Regions, a DNS record with a health check, an arrow
labelled "failover". In practice it raises two questions that the arrow hides, and a staff-level
interview will ask both:

1. **How long does the arrow take?** DNS-based failover moves traffic only as fast as the slowest
   cache between your health check and the client's socket. The plan usually says "90 seconds"; the
   measured answer has a tail measured in hours.
2. **What is at the other end of the arrow?** Failing over sends a Region's whole load to another
   Region that is, at that moment, sized for its own load. If the survivor cannot absorb it in time,
   failover converts one regional outage into two.

This doc derives both numbers for Riverbend, then covers the three AWS tools that move traffic
between Regions — **Route 53** (DNS), **Global Accelerator** (anycast IP addresses), and
**CloudFront** (an HTTP proxy with origin failover) — and the one distinction that decides whether
your failover works during the event you built it for: **control plane versus data plane.**

Terms used throughout:

- **Resolver** — the DNS server a client asks (an ISP's, a corporate one, `8.8.8.8`, or the VPC
  resolver). It caches answers for the record's **TTL** (time to live, in seconds).
- **Authoritative server** — Route 53's name servers, which hold your records and answer resolvers.
- **Health check** (Route 53) — a probe from Route 53's checkers in several AWS Regions against an
  endpoint, or a check derived from a CloudWatch alarm or from other health checks.
- **Alias record** — a Route 53 record that points at an AWS resource (an ALB, NLB, CloudFront
  distribution) and resolves to its current addresses. With **Evaluate Target Health**, the alias is
  considered unhealthy when the resource reports no healthy targets.
- **Anycast** — the same IP address announced from many locations; the internet's routing delivers
  each packet to the nearest one.
- **Control plane** — the APIs that change configuration (create a record, change a weight).
  **Data plane** — the machinery that serves traffic using that configuration (answer DNS queries,
  run health checks). AWS designs data planes to be far more available than control planes.

## Riverbend's global path, and the new numbers this doc needs

Riverbend runs two Regions. `us-east-1` carries US traffic and everything that writes orders;
`eu-west-1` serves EU shoppers with the 96 customer-facing services. The diagram shows the layers a
request crosses before it reaches a Region; look at where each routing decision is made.

```mermaid
flowchart LR
    U["Shopper"] --> R53A["Route 53\nshop.riverbend.com\nalias to CloudFront"]
    R53A --> CF["CloudFront edge\n(nearest of hundreds)"]
    CF -->|"GET, HEAD:\norigin group"| OG{"Origin group\nprimary use1\nsecondary euw1"}
    CF -->|"POST /api/checkout:\nsingle origin"| R53B["Route 53\norigin.shop.riverbend.com\nlatency records + health"]
    OG --> ALB1["rb-public-alb\nus-east-1"]
    OG --> ALB2["rb-public-alb-euw1\neu-west-1"]
    R53B --> ALB1
    R53B --> ALB2
    P["Partner integrations"] --> GA["Global Accelerator\n2 anycast IPs"]
    GA --> NLB1["rb-partner-nlb\nus-east-1"]
    GA --> NLB2["rb-partner-nlb-euw1\neu-west-1"]
```

Three different mechanisms choose the Region, for three kinds of traffic: CloudFront's origin group
for cacheable browsing, Route 53 latency records for the checkout API, and Global Accelerator for
partners who need fixed IP addresses. Each fails over at a different speed, which is the subject of
most of this doc.

The US numbers come from [doc 01](01-the-running-systems-and-their-numbers.md): origin peak
**18,000 req/s** at 20:00 US Eastern. This doc adds the EU side, measured the same way:

| Quantity | Value |
|---|---|
| `eu-west-1` origin peak | **5,100 req/s** at 20:00 CET (14:00 US Eastern) |
| `eu-west-1` origin load at 02:00 CET (= 20:00 US Eastern, the US peak) | **700 req/s** |
| `eu-west-1` capacity as autoscaled at 02:00 CET (game-day measurement, p99 within SLO) | **2,400 req/s** |
| `eu-west-1` capacity at configured maximums (HPA `maxReplicas`, NodePool limits, quotas) | **7,650 req/s** (5,100 × 1.5) |

Keep the last two rows in mind. They are the "other end of the arrow".

## How DNS-based routing actually moves traffic

DNS failover does not move traffic. It changes the **answer** Route 53 gives to the **next** query.
Traffic moves only when three further things happen: a resolver's cached answer expires, the client
asks again, and the client opens a new connection to the new address. The sequence below shows the
caches in order; each one can hold the old answer.

```mermaid
sequenceDiagram
    participant App as Client app (JVM)
    participant Res as Resolver
    participant R53 as Route 53 authoritative
    participant HC as Route 53 health checkers
    App->>Res: api.riverbend.com?
    Res->>R53: api.riverbend.com?
    R53-->>Res: use1 addresses, TTL 60
    Res-->>App: use1 addresses
    App->>App: Cache answer (JVM default may be far longer than 60 s)
    App->>App: Open pooled keep-alive connections to use1
    HC->>HC: use1 fails 3 checks in a row
    HC->>R53: Mark use1 unhealthy
    Note over R53: New queries now get euw1
    Note over Res: Holds use1 answer until its TTL runs out
    Note over App: Pooled connections to use1 stay open until they error or close
```

Read it bottom-up and you have the list of things that delay failover: the client's connection pool,
the client's own DNS cache, the resolver's cache, the health check's detection time, and the time
for a health status change to reach Route 53's name servers. Only the last two are under Route 53's
control.

⚠️ **DNS failover moves new connections, not existing ones.** A client holding a pooled keep-alive
connection to `us-east-1` keeps using it for as long as the server end accepts it. If the failure is
gray — the Region still accepts TCP but returns errors — those clients never re-resolve. This is the
same mechanism as `C-05` in [doc 07](07-connections-timeouts-keepalive-and-draining.md), one layer up.

## Route 53 routing policies, and which one answers which question

Route 53 offers several routing policies. Each answers a different question; most outages involving
them come from using one to answer a question it does not address.

| Policy | The question it answers | Health checks? |
|---|---|---|
| Simple | "What is the address?" | No |
| Failover | "Primary, unless it is unhealthy" | Yes — the point of it |
| Weighted | "Split traffic in these proportions" (canaries, gradual migrations) | Yes |
| Latency | "Which Region gives this resolver the lowest latency?" | Yes |
| Geolocation | "Which answer for this country or continent?" (legal, content) | Yes |
| Geoproximity | "Nearest by distance, with a bias to shift boundaries" | Yes |
| Multivalue answer | "Return up to 8 healthy addresses" (crude client-side balancing) | Yes |
| IP-based | "Which answer for this client CIDR?" (ISP-specific routing) | Yes |

```mermaid
flowchart TD
    Q1{"Must the answer depend on\nwhere the user is, for legal\nor content reasons?"} -->|yes| GEO["Geolocation\n+ a default record, see G-09"]
    Q1 -->|no| Q2{"Two or more Regions\nall serving normally?"}
    Q2 -->|"yes, nearest wins"| LAT["Latency records\nwith Evaluate Target Health"]
    Q2 -->|"yes, fixed split"| W["Weighted records"]
    Q2 -->|"no, one is standby"| FO["Failover primary/secondary"]
    LAT --> Q3{"Need traffic to move without\nwaiting for DNS caches?"}
    FO --> Q3
    W --> Q3
    Q3 -->|yes| GA["Put Global Accelerator\nor CloudFront in front"]
    Q3 -->|no| DONE["DNS alone is enough"]
```

Latency routing deserves one warning. "Latency" means the latency Route 53 has measured from AWS
Regions to the **resolver's** network, not to the user. A user in Lisbon on a corporate resolver in
Virginia is routed as if they were in Virginia. For origins behind CloudFront this mostly does not
matter, because the "client" resolving the origin name is a CloudFront edge server, which is close to
the user.

## Health checks at the global layer

Route 53 health checks run from checkers in multiple AWS Regions. Three rules decide what "unhealthy"
means:

- **Interval and threshold.** A standard check probes every **30 seconds**, a fast check every
  **10 seconds** (at extra cost). The **failure threshold** (default **3**) is how many consecutive
  failures flip the status, and the same number of successes flips it back.
- **The 18% rule.** Route 53 considers an endpoint healthy if **more than 18%** of its checkers report
  it healthy. A network problem between one checker Region and your endpoint does not cause a
  failover; the endpoint must look unhealthy from almost everywhere.
- **Kinds of check.** An *endpoint* check makes HTTP, HTTPS, or TCP requests from the internet. A
  *CloudWatch alarm* check is healthy when an alarm is OK — useful for signals the internet cannot
  see. A *calculated* check combines other checks with a rule such as "healthy if at least 2 of 3
  children are healthy".

For a record pointing at an ALB or NLB, you usually do not need an internet-facing endpoint check at
all: an **alias record with Evaluate Target Health** inherits the load balancer's own view of its
targets. The ALB reports itself unhealthy to Route 53 when its target groups have no healthy targets,
as governed by the target group health DNS failover setting (the target group health thresholds in
[doc 05](05-health-checks-and-what-healthy-means.md)). This avoids the security-group problem in
`G-06`, but it inherits the meaning of the target health check — if that check is shallow, so is
your regional failover (`G-03`).

⚠️ **When every record in a latency or weighted set is unhealthy, Route 53 answers as if they were all
healthy.** This is deliberate: it prevents a broken health check from taking the whole name offline.
It also means a fault that makes *all* checks fail (`G-06`) silently disables failover instead of
causing an outage — which is worse, because nobody notices.

## How long DNS failover really takes

Here is the arithmetic for `origin.shop.riverbend.com` (latency records, standard health checks on
the `use1` record) and `api.riverbend.com` (partners, before Global Accelerator), step by step.

```
Detection
  first failing probe after the fault begins:    0–30 s  (one interval)
  two more consecutive failures:                  60 s    (2 × 30 s)
  → health check flips:                           60–90 s
Propagation to Route 53 name servers:             assume up to 30 s  (seconds in practice)
Resolver caches holding the old answer:           up to 60 s  (alias to ALB/NLB uses TTL 60)
                                                  ─────────
Planned worst case for well-behaved resolvers:    90 + 30 + 60 = 180 s = 3 min
```

Then measure, because the plan stops at the resolver. In a game day, Riverbend black-holed
`us-east-1`'s origin and watched where requests landed:

```mermaid
gantt
    title DNS failover, planned versus measured (minutes after fault)
    dateFormat mm:ss
    axisFormat %M:%S
    section Plan
    Detection 3 x 30 s probes :p1, 00:00, 90s
    Propagation :p2, after p1, 30s
    Resolver TTL 60 s :p3, after p2, 60s
    section Browsers via CloudFront
    Edge servers re-resolve origin, traffic moved :b1, 00:00, 200s
    section Partner API p50
    Half of partner requests moved :a1, 00:00, 220s
    section Partner API p95
    95 percent of partner requests moved :a2, 00:00, 660s
    section Partner API tail
    6 integrations moved only after restart :crit, a3, 00:00, 59m
```

Reading the bars:

- **Browser traffic moved in about 3 min 20 s**, close to plan, because the client doing DNS for the
  origin is CloudFront, whose edge servers honour TTLs and open new connections freely.
- **Half the partner traffic moved in 3 min 40 s, 95% in 11 minutes.** Partner integrations resolve
  `api.riverbend.com` themselves, and many hold connection pools that only re-resolve when a
  connection fails.
- **Six integrations did not move until they were restarted the next morning.** They ran on older
  JVMs configured to cache DNS answers indefinitely, a setting that still appears in hardened Java
  deployments.

The lesson is structural, not a tuning knob: **if fast failover matters, take DNS caching out of the
client's hands** by putting something with a fixed address in front — CloudFront for HTTP, Global
Accelerator for anything else.

## Global Accelerator: anycast IP addresses that do not move

AWS Global Accelerator gives you **two static anycast IPv4 addresses** (dual-stack accelerators add
IPv6). Clients connect to those addresses; the connection enters the AWS network at the nearest of
many edge locations and travels the AWS backbone to an **endpoint group** in a Region. Each endpoint
group contains endpoints — ALBs, NLBs, EC2 instances, or Elastic IPs.

```mermaid
flowchart LR
    P1["Partner in Ohio"] --> E1["GA edge, Ashburn\nanycast 75.2.x.x"]
    P2["Partner in Frankfurt"] --> E2["GA edge, Frankfurt\nsame anycast 75.2.x.x"]
    E1 -->|"AWS backbone"| G1["Endpoint group us-east-1\ntraffic dial 100%"]
    E2 -->|"AWS backbone"| G2["Endpoint group eu-west-1\ntraffic dial 100%"]
    G1 --> N1["rb-partner-nlb\nweight 128"]
    G2 --> N2["rb-partner-nlb-euw1\nweight 128"]
    G1 -.->|"if us-east-1 unhealthy,\nnew flows go here"| G2
```

What each control does:

- **Traffic dial** (per endpoint group, 0–100%) — the share of traffic that would normally go to this
  Region that it actually accepts; the rest goes to the next-nearest healthy group. Dialling
  `us-east-1` to 40% during a degraded event sheds 60% of its traffic to `eu-west-1` without any DNS
  change.
- **Endpoint weight** (per endpoint, 0–255) — the split between endpoints inside one group, useful
  for blue/green load balancers.
- **Client affinity** — `NONE` hashes the five-tuple (source and destination IP and port, protocol),
  so a client's separate connections can land on different endpoints; `SOURCE_IP` hashes only the
  source and destination IP, keeping one client on one endpoint.
- **Health** — for ALB and NLB endpoints, Global Accelerator uses the load balancer's own target
  health; for EC2 and Elastic IP endpoints, it runs its own checks.

Why Riverbend is moving partners onto it: today the 1,900 seller integrations allowlist the three
Elastic IPs of `rb-partner-nlb` (`L-01` in [doc 02](02-the-elb-family-and-how-each-is-built.md)), so
an EU failover would require every partner to allowlist three *more* addresses in advance — which
most never did. With Global Accelerator they allowlist **two** addresses that work for both Regions,
and failover no longer waits for anybody's DNS cache: the addresses do not change, so new connections
simply arrive at a healthy Region. The remaining delay is the endpoint health detection (the NLB's
own health checks), typically tens of seconds.

When not to use it: browser traffic that already goes through CloudFront gains nothing, and the
accelerator adds an hourly fee plus a per-GB data-transfer premium (check current pricing). It earns
its cost for non-HTTP protocols, for clients that need fixed addresses, and for API clients whose DNS
behaviour you cannot control.

## CloudFront in front: origin groups and the timeouts that decide failover speed

CloudFront can fail over between origins itself. An **origin group** has a primary and a secondary
origin; when the primary returns a status code you choose (any of 500, 502, 503, 504, 403, 404) or
the connection fails, CloudFront retries **that same request** against the secondary.

Two limits shape how you use it:

- ⚠️ **Origin failover applies only to `GET`, `HEAD`, and `OPTIONS` requests.** A `POST` to
  `/api/checkout` is never retried against the secondary (`G-05`). That is why Riverbend's
  distribution sends `/api/checkout*` to a single origin whose *DNS name* fails over instead.
- **The timeouts decide how long each request waits before failover.** The origin **connection
  timeout** defaults to 10 seconds and **connection attempts** to 3. When the primary black-holes
  (accepts no connections), every request waits:

```
Default:   3 attempts × 10 s connection timeout = 30 s per request before trying the secondary
Riverbend: 2 attempts ×  3 s connection timeout =  6 s per request
```

Thirty seconds per request, at a browser, is indistinguishable from an outage. Lowering the
connection timeout is safe for an origin in the same continent as the edge — a healthy ALB completes
a TCP handshake in tens of milliseconds — and is one of the highest-value changes on a distribution.
(The separate **origin response timeout**, default 30 s, governs how long CloudFront waits for the
first byte once connected; leave it above your slowest legitimate response.)

## Regional postures, and the capacity each one needs

"Multi-region" covers several designs that differ mainly in **how much capacity the standby Region
holds before the failure**. AWS's disaster-recovery guidance names four; the diagram shows them side
by side for Riverbend's numbers.

```mermaid
flowchart TB
    subgraph BR["Backup and restore"]
        BR1["Standby holds: data backups only\nRTO: hours"]
    end
    subgraph PL["Pilot light"]
        PL1["Standby holds: replicated data,\nno running app tier\nRTO: tens of minutes"]
    end
    subgraph WS["Warm standby"]
        WS1["Standby holds: full stack at\nreduced size, e.g. 2,400 req/s\nRTO: minutes, if it can scale"]
    end
    subgraph AA["Active-active, sized for failover"]
        AA1["Each Region holds: own peak\nplus the other's peak\neuw1 needs 18,700 req/s\nRTO: seconds to minutes"]
    end
    BR --> PL --> WS --> AA
```

Riverbend's `eu-west-1` is **active-active for EU traffic and a warm standby for US traffic**, and
that combination is where the trouble lives. At the US peak it is 02:00 in Europe, so the EU Region
has scaled itself down to its night-time size:

```
Failover demand on euw1 at 20:00 US Eastern:   18,000 (US) + 700 (EU) = 18,700 req/s
euw1 capacity right now (autoscaled, 02:00 CET):                       2,400 req/s
  → overload factor:                           18,700 / 2,400 = 7.8×
euw1 capacity at its configured maximums:                              7,650 req/s
  → even fully scaled:                         18,700 / 7,650 = 2.4× over the ceiling
  → share of demand servable at the ceiling:   7,650 / 18,700 = 41%
```

Two separate problems are hiding there. One is **time**: going from 2,400 to 7,650 req/s requires the
HPA to add pods and Karpenter to add nodes, measured at about 6 minutes in Riverbend's game day
(`K-01` in [doc 13](13-kubernetes-autoscaling-on-eks.md) explains the two-layer delay). The other is a
**ceiling**: the maximums, NodePool limits, and EC2 vCPU quotas in `eu-west-1` were sized for EU
traffic, so even with unlimited time the Region serves 41% of the failover demand. Each of those is a
choice somebody made for cost reasons; the failover plan has to be written knowing them.

Riverbend's written failover contract, after the game day:

1. Browse and search fail over; checkout depends on `orders-db` in `us-east-1` and fails over only
   when the database does (a separate, slower runbook with its own decision).
2. On failover, the first runbook step is to **raise `euw1` minimums** to the failover size, not to
   move traffic.
3. Traffic moves in steps with shedding: send what the survivor can serve, and serve the remainder a
   static "busy" page from CloudFront rather than letting it collapse the survivor.
4. `eu-west-1` vCPU quotas and NodePool limits are raised in advance to the full failover size —
   quotas cost nothing until used.

This is the regional version of `Q-01` and `Q-04` in
[doc 15](15-capacity-planning-headroom-quotas-and-spot.md): headroom for the failure you claim to
survive, and recovery that does not depend on capacity arriving during the event.

## Control plane versus data plane: failing over with tools that still work

A failover plan is a sequence of actions taken *during* a regional event. Every action uses some AWS
API, and the question to ask about each one is: **is this API part of the thing that is failing?**

Route 53's **data plane** — answering DNS queries and running health checks — is globally distributed
and designed to keep working through a Region's failure. Its **control plane** — the API that creates
and changes records, `ChangeResourceRecordSets` — is hosted in `us-east-1`. So a runbook step that
says "change the weighted record to send 0% to `us-east-1`" depends on `us-east-1` during a
`us-east-1` event (`G-04`).

The robust pattern is to arrange, **before the event**, for failover to require only data-plane
actions:

- **Health-check-driven failover** — the health check flips the answer; no API call needed.
- **ARC routing controls** (Amazon Application Recovery Controller) — on/off switches hosted on a
  cluster of five regional endpoints. Each routing control is attached to a Route 53 health check, and
  your records reference those health checks. Flipping a switch is a data-plane call that works
  through any of the five endpoints, so it survives the loss of any single Region. A cluster has an
  hourly cost (on the order of $1,800 a month — check current pricing), which is the price of a
  failover lever you can trust.

```mermaid
sequenceDiagram
    participant Eng as On-call engineer
    participant CP as Route 53 API (control plane, us-east-1)
    participant ARC as ARC cluster endpoint (eu-west-1)
    participant DP as Route 53 DNS (data plane)
    Note over Eng,DP: us-east-1 is impaired
    Eng->>CP: ChangeResourceRecordSets (set use1 weight 0)
    CP-->>Eng: Throttled, errors, or slow — failover stalls
    Eng->>ARC: UpdateRoutingControlState use1-origin = Off
    ARC-->>Eng: Accepted
    ARC->>DP: Health check tied to use1-origin now unhealthy
    DP-->>DP: New queries answered with euw1
```

The same question applies to everything else in the runbook. During Riverbend's incident, the
engineers' single sign-on and the deployment pipeline were both hosted in `us-east-1`, so the people
who needed to act could not log in. A failover plan needs break-glass access that does not depend on
the failing Region, tested as part of every game day.

```bash
# Data-plane routing control change: try each of the cluster's regional endpoints until one answers.
aws route53-recovery-cluster update-routing-control-state \
  --routing-control-arn arn:aws:route53-recovery-control::412398765432:controlpanel/4d1c.../routingcontrol/use1-origin \
  --routing-control-state Off \
  --region eu-west-1 \
  --endpoint-url https://host-dzk8xv.eu-west-1.example.route53-recovery-cluster.amazonaws.com/v1
```

(The endpoint URL above is a placeholder shape; `aws route53-recovery-control-config
describe-cluster` returns your cluster's real five endpoints. Keep them in the runbook, offline.)

## The failure catalogue

### G-01 · DNS failover slower than the plan assumed

**What you see.** The health check flips within 90 seconds and Route 53 starts answering with the
survivor, but errors continue for many minutes, concentrated in particular clients. Request counts in
the survivor rise in a long curve rather than a step.

**Mechanism.** The plan counted detection, propagation, and TTL — about 3 minutes. It did not count
client DNS caches, connection pools that never re-resolve, or resolvers that extend TTLs. In
Riverbend's measurement, 95% of partner traffic took 11 minutes and six integrations needed a
restart.

**Confirm it.** Compare the health-check flip time (Route 53 health-check `HealthCheckStatus` metric)
with the per-source arrival time in the survivor's access logs. The clients still hitting the old
Region after TTL expiry are the ones with their own caches or pooled connections.

**Recover.** If the old Region still accepts TCP, make it actively refuse or close connections (for
example, an ALB listener rule returning 503 with `Connection: close`) so pooled clients reconnect and
re-resolve. For clients that never re-resolve, there is no server-side fix; contact them.

**Prevent.** Measure failover end to end in game days and publish the measured number, not the
planned one. Put CloudFront or Global Accelerator in front of traffic whose clients you do not
control. Publish client guidance (cap JVM DNS caching with `networkaddress.cache.ttl`, cap connection
lifetime).

### G-02 · Regional failover sends load to a Region that cannot scale in time

**What you see.** Failover "works" — traffic arrives in the survivor — and within minutes the
survivor's p99 latency climbs, its own health checks start failing, and both Regions are now
degraded. If the survivor's health checks fail fully, Route 53's all-unhealthy rule starts sending
traffic back to the broken primary.

**Mechanism.** The arithmetic in the postures section: 18,700 req/s of demand arriving at a Region
that can serve 2,400 now and 7,650 at its ceiling. The overloaded survivor's health endpoint starves
(`H-04` in [doc 05](05-health-checks-and-what-healthy-means.md)), which looks to Route 53 like a second
failure. The chart shows demand against capacity in the first twelve minutes, unshed.

```mermaid
xychart-beta
    title "eu-west-1 after an unshed US failover (req/s)"
    x-axis "minutes after failover" [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
    y-axis "requests per second" 0 --> 20000
    line [700, 18700, 18700, 18700, 18700, 18700, 18700, 18700, 18700, 18700, 18700, 18700, 18700]
    line [2400, 2400, 2600, 3400, 4500, 5800, 7000, 7650, 7650, 7650, 7650, 7650, 7650]
```

The upper line is demand; the lower is servable capacity. The gap never closes — at best 41% of
demand is servable — and for the first six minutes it is far worse.

**Confirm it.** In the survivor: HPA desired replicas pinned at `maxReplicas`, Karpenter NodePool at
its limit or pods `Pending` with `InsufficientInstanceCapacity` or quota errors, and
`HTTPCode_ELB_5XX_Count` rising on the survivor's ALB.

**Recover.** Shed deliberately rather than letting the survivor collapse: Global Accelerator traffic
dials or weighted records to send only what the survivor can serve, a static degraded page from
CloudFront for the rest, and raise the survivor's minimums immediately. If the primary is recovering,
consider failing back partially rather than waiting.

**Prevent.** Write the failover capacity contract (which traffic, how much, how fast). Raise survivor
quotas and limits to failover size in advance. Make "raise survivor minimums" the first runbook step.
Rehearse with a realistic load, at the time of day when the survivor is smallest. This is the
regional instance of `F-06` in [doc 16](16-coupled-loops-and-metastable-failures.md).

### G-03 · The health check passes while the Region is degraded

**What you see.** Checkout in `us-east-1` returns errors for 100% of requests; browsing partly works;
Route 53 reports the Region healthy and nothing fails over.

**Mechanism.** The Route 53 check probes `/healthz`, which returns 200 from a handler that checks
nothing — the same shallow-check problem as `H-03` in [doc 05](05-health-checks-and-what-healthy-means.md),
at regional scale. The opposite fix — a deep check that fails when `orders-db` fails — has its own
danger: a fault shared by both Regions (a bad deploy rolled to both, a shared dependency) makes both
checks fail, and failover moves traffic to an equally broken Region, or the all-unhealthy rule kicks
in.

**Confirm it.** Compare the health check's status with SLO metrics (target 5xx ratio, checkout success
rate) for the same window.

**Recover.** Fail over manually with the routing control if the problem is clearly regional.

**Prevent.** Base regional health on a **CloudWatch alarm health check** over an SLO signal
(for example, checkout error ratio above 20% for 3 minutes), combined in a **calculated** check with
an ARC routing control so a human can override. Automate failover only when the signal is
*comparative* — `us-east-1` bad **and** `eu-west-1` good — and keep full regional evacuation a human
decision with pre-staged automation.

### G-04 · Failover depends on a control plane that is part of the failure

**What you see.** During a `us-east-1` event, the runbook step "update the weighted record" fails
with errors or timeouts. Engineers cannot sign in. The failover that the plan said takes 5 minutes
takes 47.

**Mechanism.** `ChangeResourceRecordSets` is a control-plane API hosted in `us-east-1`; so, in
Riverbend's setup, were single sign-on and the deployment pipeline. Every action in the plan depended
on the Region being failed away from.

**Confirm it.** For each runbook step, write down the API it calls and the Region hosting that API.
Any step that lands in the failing Region is a dependency loop.

**Recover.** Use whatever data-plane lever exists: health-check-driven failover (make the primary's
health check fail, for example by failing a CloudWatch alarm the check watches), or Global Accelerator
traffic dials, whose data plane does not depend on one Region.

**Prevent.** ARC routing controls for every failover decision, five endpoint URLs in the offline
runbook, break-glass credentials that do not depend on the failing Region, and a game day that
simulates the control plane being unavailable.

### G-05 · CloudFront origin failover does not cover the requests that matter

**What you see.** During a primary-origin outage, browsing works from the secondary but every checkout
`POST` fails with 502 or 504.

**Mechanism.** Origin groups fail over only `GET`, `HEAD`, and `OPTIONS` requests. Riverbend's first
design routed `/api/checkout*` through the same origin group.

**Confirm it.** CloudFront logs show `POST` requests ending in 5xx with the primary origin, and no
attempt against the secondary.

**Recover.** Point the checkout cache behaviour at an origin whose DNS name fails over
(`origin.shop.riverbend.com`, latency records with health), accepting DNS-speed failover for writes.

**Prevent.** Design write paths' failover separately from read paths' — writes usually need a
database decision anyway (they cannot simply land in a Region whose database is a read replica).

### G-06 · Locking the origin to CloudFront blinds the Route 53 health checkers

**What you see.** Shortly after a security-group change on `rb-public-alb`, Route 53 marks
`us-east-1` unhealthy and moves US origin traffic to `eu-west-1`, at 16:00 CET when Europe is near its
own peak. `eu-west-1` overloads. Rolling back the security group fixes everything after 14 minutes.

**Mechanism.** Fixing `T-03` in [doc 08](08-tls-certificates-and-edge-security.md), Riverbend replaced
`0.0.0.0/0` with the CloudFront managed prefix list — first in `us-east-1`, as a staged rollout.
Route 53's endpoint health checks come from Route 53's checker addresses, not CloudFront's, so they
started failing; after three failures the `use1` latency record went unhealthy and US traffic moved.
Had both Regions been changed at once, both checks would have failed, Route 53 would have treated all
records as healthy, and failover protection would have silently disappeared.

**Confirm it.** Health-check failure reason shows connection timeouts; the change history shows the
security-group edit two minutes earlier.

**Recover.** Roll back the security group, or add the Route 53 health-checker ranges.

**Prevent.** Prefer **alias records with Evaluate Target Health** for ALB and NLB origins — they need no
internet-facing probes. If you need endpoint checks, allow the `ROUTE53_HEALTHCHECKS` ranges from
AWS's published `ip-ranges.json` for the health-check port only. Treat security-group changes on a
health-checked endpoint as changes to failover routing.

### G-07 · Failback flaps, and traffic oscillates between Regions

**What you see.** After the primary partly recovers, its health check toggles. Every couple of
minutes, the US load swings between Regions; each swing causes a burst of errors as caches are cold
and connections are re-established.

**Mechanism.** Route 53 uses the same threshold in both directions — three successes to go healthy,
three failures to go unhealthy — and has no hold-down period. A primary that passes checks while
unloaded and fails them once 18,000 req/s arrive will oscillate. The state diagram shows the loop and
the fix.

```mermaid
stateDiagram-v2
    [*] --> Primary
    Primary --> Failover: 3 failed checks
    Failover --> Primary: 3 passed checks (default, no hold-down)
    Failover --> HoldDown: with routing control, auto failback disabled
    HoldDown --> Soak: human confirms primary fixed
    Soak --> Primary: shift 10, 25, 50, 100 percent over 30 minutes
    Soak --> HoldDown: errors rise at any step
```

**Confirm it.** The health check's status history shows repeated transitions; the survivor's request
count is a square wave.

**Recover.** Pin traffic to the survivor (routing control Off for the primary) until the primary is
confirmed healthy under load.

**Prevent.** Make failback a human decision through a routing control, and fail back gradually with
weighted records or Global Accelerator traffic dials, watching error rates at each step.

### G-08 · A drill leaves a traffic dial or a weight at zero

**What you see.** A real failure of `us-east-1` months after a game day, and partner traffic does not
fail over at all.

**Mechanism.** The game day dialled the `eu-west-1` endpoint group to 0% to test something and nobody
restored it. A traffic dial at 0% removes that group from receiving traffic, including on failover
(verify the exact behaviour in current documentation for your configuration). Weighted records left at
zero create the same class of latent fault.

**Confirm it.**

```bash
aws globalaccelerator list-endpoint-groups --region us-west-2 \
  --listener-arn "$LISTENER_ARN" \
  --query 'EndpointGroups[].{Region:EndpointGroupRegion,Dial:TrafficDialPercentage}'
```

(The Global Accelerator API is served from `us-west-2`.)

**Recover.** Restore the dial.

**Prevent.** A daily check that compares every dial and weight against its declared value in code,
alarming on drift. Drills end with an explicit restore step that someone else verifies.

### G-09 · Geolocation routing with no default record returns no answer

**What you see.** Partners in Singapore and Brazil report that `api.riverbend.com` "does not resolve".
US and EU partners are fine.

**Mechanism.** Riverbend set geolocation records for Europe and North America only. Route 53 returns
no address (an empty answer) for queries from locations matching no record, unless a **default**
location record exists.

**Confirm it.**

```bash
dig +short api.riverbend.com @8.8.8.8 +subnet=103.4.96.0/24   # Singapore client subnet
# Empty output = no matching geolocation record and no default
```

**Recover.** Add a default-location record.

**Prevent.** Every geolocation record set gets a default; add it to the infrastructure module so it
cannot be forgotten.

## What to take away

1. **DNS failover changes the answer to the next query; it does not move traffic.** Traffic moves when
   resolver caches expire, clients re-resolve, and clients open new connections. Riverbend's planned
   3 minutes was 11 minutes for 95% of partner traffic and a next-day restart for the tail.
2. **If failover speed matters, take DNS caching away from the client** — CloudFront for HTTP, Global
   Accelerator for anything that needs fixed addresses or non-HTTP protocols.
3. **CloudFront origin failover covers only `GET`, `HEAD`, and `OPTIONS`, and its default timeouts make
   every request wait 30 seconds** before trying the secondary. Lower the connection timeout and design
   write-path failover separately.
4. **The survivor is sized for its own traffic at that hour.** Riverbend's EU Region can serve 2,400
   req/s now and 7,650 at its ceiling against 18,700 of failover demand. Write the capacity contract,
   raise quotas ahead, raise minimums first, and shed the rest deliberately.
5. **Fail over with data-plane actions.** Route 53's record API lives in `us-east-1`; ARC routing
   controls and health-check-driven failover do not depend on any single Region. Check every runbook
   step for the Region its API lives in.
6. **When all records are unhealthy, Route 53 treats them all as healthy** — so a fault that breaks
   every health check silently disables failover. Prefer alias records with Evaluate Target Health for
   load-balancer origins, and treat security-group changes on health-checked endpoints as routing
   changes.
7. **Automate detection; keep full regional evacuation and failback human decisions** unless the
   signal is comparative (this Region bad and that Region good) — symmetric thresholds with no
   hold-down make automatic failback oscillate.
