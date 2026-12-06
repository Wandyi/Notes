# AWS Elastic Load Balancing — the Family, and How Each Member Is Built

Twelve docs have built a vendor-neutral model of load balancing: the unit of work, the two
decisions, layer-4 forwarding and layer-7 proxying, algorithms, health, connections, the
load-balancer tier's own availability, and global steering. This doc maps that model onto AWS.

"Elastic Load Balancing" is one product name for four machines built in different ways. The
**Application Load Balancer** (ALB) is doc 04's layer-7 proxy tier, run by AWS on nodes you never
see and found by your clients through DNS. The **Network Load Balancer** (NLB) is doc 03's
flow-hashing layer-4 balancer, built into AWS's network fabric behind one fixed address per
Availability Zone. The **Gateway Load Balancer** (GWLB) inserts a fleet of network appliances into
a traffic path. The **Classic Load Balancer** (CLB) is the 2009 original, kept for compatibility.

Once you know which of the primer's designs each one is, most of its behaviour stops being
surprising — and so do most migration problems:

> **Every ELB is one of the primer's designs operated by AWS: the ALB is a DNS-published proxy tier
> that scales over minutes, the NLB is a distributed flow table behind static addresses. What
> carries over from HAProxy is what those designs share with HAProxy; what does not is everything
> HAProxy let you configure on the nodes you can no longer see.**

This doc owns the **`E-`** scenarios. Docs 14 and 15 go deep on the ALB and NLB in turn; for even
more depth — LCU reservation mechanics, Auto Scaling interaction, quotas, cost — see
[`../AWSLoadBalancingAutoscaling/02-the-elb-family-and-how-each-is-built.md`](../AWSLoadBalancingAutoscaling/02-the-elb-family-and-how-each-is-built.md),
which this doc leads into. Contrasts come from **Riverbend**, that collection's marketplace
([its doc 01](../AWSLoadBalancingAutoscaling/01-the-running-systems-and-their-numbers.md)).

---

## The four members, described in the primer's terms

Start with the question doc 00 says decides almost everything: **what is the unit of work?**

| | Unit of work | Primer design | Terminates TCP? | Addresses |
|---|---|---|---|---|
| **ALB** | each HTTP request | doc 04: layer-7 proxy, two connections per request path | always | node IPs that change, found through DNS |
| **NLB** (TCP/UDP listener) | each flow | doc 03: layer-4 flow hashing with a connection table | no — passes the client's flow through | one static IP per zone, optionally your Elastic IP |
| **NLB** (TLS listener) | each flow, after TLS | doc 03 plus doc 09's termination | yes, for TLS only | same static IPs |
| **GWLB** | each flow, delivered to an appliance | doc 03's encapsulation, aimed at appliances | no | reached through endpoints in your route tables |
| **CLB** | request (HTTP mode) or connection (TCP mode) | an older doc 04 or doc 03 | depends on mode | change over time |

A few words used throughout, defined once. A **target** is anything an ELB sends work to — an EC2
instance, an IP address (usually a pod or container task), a Lambda function, or for an NLB an ALB.
A **target group** is a pool (doc 00) plus its health-check and balancing settings. A **listener** is
a port and protocol the load balancer accepts traffic on, with rules for what to do with it.

---

## How an ALB is built: a proxy tier you cannot see

When you create an ALB, AWS places **load-balancer nodes** — proxy servers that AWS operates — into
each subnet you give it, one subnet per Availability Zone. Your ALB's DNS name resolves to those
nodes' IP addresses. A client resolves the name, picks one address, and opens a TCP connection to
that node. The node terminates TCP and TLS, parses HTTP, evaluates the listener's rules, picks a
target with the target group's algorithm, and forwards the request over a separate connection it
keeps to the target.

In the primer's vocabulary: the ALB's nodes are doc 04's proxy tier; the ALB's DNS name is doc 10's
answer to "what is in front of the proxy tier?"; and the nodes' scaling is decision 3 from the AWS
collection — how much of itself the load balancer needs.

```mermaid
flowchart LR
    C["Client"] -->|"1. resolve lk-api-alb DNS name"| D["ELB DNS\nTTL 60 s"]
    D -->|"2. current node IPs"| C
    C -->|"3. TCP + TLS to one node"| N1
    subgraph AZ1["use1-az1 ALB subnet"]
        N1["ALB node"]
    end
    subgraph AZ2["use1-az2 ALB subnet"]
        N2["ALB node"]
    end
    subgraph AZ4["use1-az4 ALB subnet"]
        N3["ALB node"]
    end
    N1 -->|"4. pooled connection,\nper-request choice"| T["docs-api pods\nin all three zones"]
    N2 --> T
    N3 --> T
```

Four consequences follow directly from that drawing.

### The addresses change, and DNS is how clients find out

AWS adds nodes as load grows, replaces nodes that fail, and moves to different node sizes. Every
change shows up as a different set of addresses behind the DNS name, which carries a **60-second
TTL**. You can see the current addresses — they are network interfaces in your subnets with a
description beginning `ELB app/` — but you cannot pin them, and you cannot give a customer "the ALB's
IP address" to allowlist.

Doc 11 showed what a 60-second TTL means in practice: most clients follow it, some do not. A client
that caches an ALB node's address beyond the TTL keeps connecting to it after AWS has stopped
advertising it. AWS does not publish how long a node keeps serving after it leaves DNS; when it is
finally retired, the stale client's connections time out. That is `E-01`.

### Scaling takes minutes, so steps need capacity booked in advance

An ALB measures its own load and adds capacity. New nodes help only after clients re-resolve and pick
them, so even the publication step adds up to a TTL. AWS does not publish how fast an ALB grows. The
working assumption this primer shares with the AWS collection — labelled as an assumption — is that an
ALB absorbs traffic that doubles over several minutes and does not absorb a hundredfold step in
seconds.

Larkspur's daily curve is gentle: from the 7,500 req/s trough to the 60,000 req/s peak over many
hours. The steps that matter to Larkspur are ones it causes itself: the **cutover** from the data
centres to `lk-api-alb`, and a **regional failover** onto an idle ALB in `eu-west-1` (doc 11). Both
deliver tens of thousands of requests per second to a load balancer that was serving almost nothing a
minute earlier.

⚠ version (November 2024): you can now reserve a minimum capacity for an ALB or NLB, measured in
capacity units, instead of asking AWS support to "pre-warm" it. The reservation does not cap scaling;
it takes from under an hour to a few hours to be fulfilled, so it must be in place before the step;
and you pay for the reserved units whether you use them or not.

```bash
aws elbv2 modify-capacity-reservation \
  --load-balancer-arn "$LK_API_ALB_ARN" \
  --minimum-load-balancer-capacity CapacityUnits=700

aws elbv2 describe-capacity-reservation --load-balancer-arn "$LK_API_ALB_ARN"
# shows the requested minimum and the reservation state in each zone
```

Why 700: doc 01 derived `lk-api-alb`'s peak at **648 LCU**, bounded by processed bytes. Reserving a
little above the peak for a one-week cutover window costs, at most:

```
700 LCU × $0.008 per LCU-hour × 168 hours    ≈ $941 for the week
```

That is about half of `lk-api-alb`'s normal monthly bill of ≈ $1,657 (doc 01), a small cost for protecting
the riskiest week of the migration. That is `E-02`.

### The ALB needs free IP addresses to grow

Every node consumes an IP address in its subnet. AWS requires each ALB subnet to be at least a `/27`
and to have **at least eight free addresses** for the ALB to scale into. The arithmetic of a `/27`:

```
Addresses in a /27:                 2^(32 − 27)            = 32
Reserved by AWS in every subnet:                              5
Usable:                             32 − 5                 = 27
Required free for ALB scaling:                                8 at all times
```

If the ALB's subnets are shared with anything else that takes addresses — Kubernetes pods under the
VPC CNI, which gives every pod a VPC address and keeps spare addresses warm on each node — the ALB can
be unable to add nodes at the moment it needs them. That is `E-04`.

### It balances requests, on two connections

The ALB is a layer-7 proxy, so everything doc 04 said about proxies holds: it balances each request
independently (so one HTTP/2 connection from a gRPC SDK client is spread across every target), it adds
headers (`X-Forwarded-For`, `X-Forwarded-Proto`, `X-Amzn-Trace-Id`), and every timeout and every
error exists twice — once on the client side, once on the target side. Doc 14 covers the ALB-generated
status codes that come from the two sides disagreeing.

---

## How an NLB is built: a flow table spread through the network

An NLB looks similar in the console and is nothing alike underneath. AWS builds it on **Hyperplane**,
an internal distributed network-function platform that also underlies NAT gateways and PrivateLink.
Three properties matter.

**One static address per zone.** Each Availability Zone you enable gets one IP address that does not
change for the life of the load balancer. For an internet-facing NLB you can attach your own
**Elastic IP** (a public IPv4 address you own in your account) to each zone. The NLB's capacity grows
behind those addresses rather than by publishing more of them. This is what makes it the only ELB
that customers can allowlist directly — which is why `lk-sync-nlb` exists, with three Elastic IPs for
the 420,000 Sync agents' corporate firewalls (doc 01).

**Per-flow hashing, with no connection of its own.** On a TCP or UDP listener the NLB does not open
connections. For each new flow it picks a target using a hash over the flow's fields — protocol,
source and destination addresses and ports, and for TCP the initial sequence number — records the
choice, and forwards every later packet of that flow to the same target. That is doc 03's design: a
connection table plus a hash, with the table spread across Hyperplane's nodes so that any of them can
forward any packet of the flow. AWS does not publish what happens to flows when Hyperplane hardware
fails; design as doc 03 recommends, assuming that a rare reset is possible (`F-03` in
[doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md)).

**Zonal by default.** Each zone's address forwards only to targets in that zone unless you turn on
cross-zone load balancing, which is **off by default** for NLB. Doc 01's pilot measured 46% of Sync
agents arriving at `use1-az1`, putting 17,564 connections on each `sync-gw` instance there against a
ceiling of 20,000 — the zone skew doc 15 works through as `N-01`.

```mermaid
flowchart LR
    A["Sync agent\n(allowlists 3 IPs)"] -->|"resolve sync.larkspur.example"| D["DNS: 3 Elastic IPs"]
    A -->|"TLS to 3.211.70.21"| H1
    subgraph Z1["use1-az1"]
        H1["lk-sync-nlb zonal IP\n(Hyperplane flow table)"]
        G1["sync-gw x 11"]
    end
    subgraph Z2["use1-az2"]
        H2["lk-sync-nlb zonal IP"]
        G2["sync-gw x 11"]
    end
    subgraph Z4["use1-az4"]
        H3["lk-sync-nlb zonal IP"]
        G3["sync-gw x 11"]
    end
    H1 -->|"flow hash,\nsame zone only"| G1
    H2 --> G2
    H3 --> G3
```

Two more facts complete the picture. The NLB **scales transparently**: there are no node addresses to
publish, so growth needs no client action — though a sudden step can still exceed what is provisioned
behind the addresses, which is why capacity reservation applies to NLBs too. And on a **TLS listener**
the NLB terminates TLS itself (Larkspur's choice for Sync, doc 15), which turns it into a
connection-terminating balancer for that listener while still balancing per flow, not per request.

---

## The Gateway Load Balancer and the Classic Load Balancer, briefly

**GWLB** solves a different problem: putting a horizontally scaled fleet of network appliances —
firewalls, intrusion detection — in the path of traffic without either end knowing. Route-table
entries in the protected VPCs send traffic to **GWLB endpoints**; the GWLB wraps each original packet
in **GENEVE** encapsulation (a tunnelling format carried on UDP port 6081), hands it to an appliance
chosen by flow hash, and unwraps what the appliance returns. It is doc 03's encapsulation applied to
appliances instead of servers. Riverbend runs one for egress inspection with six firewalls. Larkspur
has no current need for one.

**CLB** predates target groups: it registers instances directly, has one health check for everything
behind it, cannot route on host or path, and lacks most modern features. Its folk wisdom —
"pre-warming", "surge queue" — still gets misapplied to ALBs, which have no surge queue. Do not create
new ones; migrate old ones (AWS provides a migration tool) by building the replacement alongside and
moving DNS with weighted records.

---

## Mapping the primer onto ALB and NLB

This is the table to keep open during a migration. Each row is a concept from docs 02–10, and what the
ALB and NLB do about it. The prose after the table expands the rows that cause incidents.

| Primer concept (doc) | ALB | NLB |
|---|---|---|
| Unit of work (00) | HTTP request | flow (TCP connection or UDP stream) |
| Balancing algorithm (05) | round robin (default), least outstanding requests, weighted random | flow hash; no choice of algorithm |
| Consistent hashing on a key (06) | none — stickiness by cookie only | none — optional source-IP stickiness |
| Active health checks (07) | HTTP/HTTPS per target group; default every 30 s, 2 failures to remove, 5 successes to admit | TCP, HTTP or HTTPS per target group |
| Passive detection (07) | none; Automatic Target Weights' anomaly mitigation is the nearest equivalent | none |
| Fail open when all unhealthy (07) | yes | yes |
| Slow start (05) | yes, 30–900 s, off by default | no |
| Connection state (03, 04) | two connections: client to node, node to target, pooled | one flow table entry; target sees the client's flow |
| Draining (08) | deregistration delay, default 300 s | deregistration delay, default 300 s; optional termination of open connections when it ends |
| Idle timeout (08) | one connection idle timeout, default 60 s, both sides | 350 s for TCP by default ⚠ version (September 2024): configurable on TCP listeners |
| Cross-zone balancing (10) | on; can be turned off per target group ⚠ version (November 2022) | off by default; per load balancer or per target group |
| TLS termination (09) | HTTPS listener, SNI, multiple certificates; mTLS ⚠ version (November 2023) | TLS listener, SNI; or pass TCP through to the target |
| Client IP at the target (03, 04) | `X-Forwarded-For` header only | preserved on the packet by default for instance targets; for IP targets it depends on protocol and setting — check; or PROXY protocol v2 |
| Retries (08) | not configurable | not applicable |
| Addresses (10) | change over time; DNS with 60 s TTL | one static IP per zone; Elastic IPs optional |
| Scaling (00, reason 3) | adds nodes over minutes; needs free subnet IPs | grows behind fixed addresses |
| Request-level metrics (17) | status codes, target response time, per-target-group | flows, bytes, resets — no HTTP |

Three rows deserve explanation.

**Health and passive detection.** Both ELBs decide eligibility with active checks only. That is the
largest behavioural difference from Larkspur's HAProxy, which also marks a backend down after a run of
real request errors and removes a dead backend in about a third of a second, with about 120 failed
requests across its 12 nodes (doc 01, doc 07). With active checks
alone, removal takes up to 20 seconds with Larkspur's tuned settings:

```
One docs-api pod dies at peak, 350 req/s per pod (doc 01):
  HAProxy with passive detection:   350 × 0.03 s       ≈ 10 failed requests
  ALB, tuned active checks:         350 × 20 s         = 7,000 failed requests
  ALB, default active checks:       350 × 60 s         = 21,000 failed requests
```

⚠ version (November 2023): the ALB's **Automatic Target Weights** feature, used with the
`weighted_random` algorithm and its optional **anomaly mitigation**, detects targets whose error rates
are anomalous compared with the rest of the target group and reduces the traffic sent to them. It is
not ejection after a run of errors: it reduces weight rather than removing the target, AWS does not
publish how quickly it reacts, and at launch it could not be combined with slow start — check current
compatibility. Treat it as a way to soften gray failures (`H-04`), not as a replacement for the
30-millisecond removal HAProxy gave you.

**Draining.** The ALB's deregistration delay is doc 08's draining: a deregistered target receives no
new requests and keeps in-flight ones until they finish or the delay expires. On an NLB, a deregistered
target receives no new flows, but existing flows — four-hour Sync connections — continue until they end
or the delay expires; with the optional connection-termination setting, the NLB closes them when it
expires. Either way, an NLB does not "drain" long-lived connections gracefully on its own; the
application must close them (doc 15's `N-06`).

**Timeouts.** HAProxy has a separate timeout for connecting to a backend, for a client sending its
request, for an idle client, for an idle server, for the queue, and for tunnels. The ALB exposes one
connection idle timeout (default 60 seconds), applied to both sides, plus a client keep-alive
duration. Anything Larkspur expressed with HAProxy's finer timeouts has to be expressed in the targets
or not at all (`E-06`).

---

## Choosing between them, and when to choose neither

The choice is forced by three questions: does anything need to read HTTP, does anything need fixed IP
addresses, and should an appliance see the traffic? Walk the tree top to bottom and stop at the first
answer that fits.

```mermaid
flowchart TD
    S["New traffic path"] --> Q0{"Clients are your\nown services?"}
    Q0 -->|yes| MESH["Usually no ELB:\nKubernetes Service, gRPC client,\nmesh or VPC Lattice (doc 12)"]
    Q0 -->|no| Q1{"Appliances must\ninspect it transparently?"}
    Q1 -->|yes| GW["Gateway Load Balancer"]
    Q1 -->|no| Q2{"HTTP, HTTP/2\nor gRPC?"}
    Q2 -->|"no: raw TCP, UDP,\ncustom TLS protocol"| NLB["Network Load Balancer"]
    Q2 -->|yes| Q3{"Clients need\nfixed IPs?"}
    Q3 -->|no| ALB["Application Load Balancer"]
    Q3 -->|yes| COMBO["ALB behind Global Accelerator,\nor ALB as an NLB target"]
    ALB --> Q4{"Need API keys, usage plans,\nper-client throttling?"}
    Q4 -->|yes| APIGW["Consider API Gateway\nin front or instead"]
```

Larkspur's three load balancers, run through the tree:

- **`lk-api-alb`** — clients are browsers and integrations, the protocol is HTTP/1.1, HTTP/2 and gRPC,
  and nobody needs fixed IPs: an ALB. It routes 18 path rules to four services and balances each request.
- **`lk-sync-nlb`** — the protocol is a custom framed protocol over TLS and customers allowlist fixed IPs:
  an NLB with Elastic IPs and a TLS listener.
- **`lk-render-int-alb`** — internal, but `render-svc`'s heavy-tailed service times need a central view of
  outstanding requests (doc 12's counterexample): an internal ALB with least outstanding requests.

Riverbend's paths differ in instructive ways. Its public ALB sits **behind CloudFront**, which keeps
long-lived pooled connections to the origin, so it sees about 1,150 new connections per second at an
18,000 req/s peak, where Larkspur's browser-facing ALB sees 5,200 at 60,000 req/s. And Riverbend's
**64 listener rules** make rule evaluations its largest billing dimension — 972 LCU at peak — while
Larkspur's 18 rules leave processed bytes on top at 648 LCU (doc 01). Riverbend's partner path mirrors
Sync's: an NLB with three Elastic IPs that 1,900 seller integrations allowlist.

### When neither ALB nor NLB is the right tool

- **API Gateway**, when the real need is API management — keys, usage plans, request validation,
  per-client throttling — rather than spreading load. It can front an ALB or NLB privately.
- **VPC Lattice**, for service-to-service traffic across many VPCs and accounts, with authentication
  policies and request routing, without running proxies yourself.
- **CloudFront**, in front of an ALB for anything cacheable and for edge TLS termination, origin
  failover and connection pooling to the origin. It is why Riverbend's ALB connection counts are low.
- **Global Accelerator**, for static anycast addresses in front of an ALB or NLB and fast regional
  failover without DNS caching (doc 11).
- **A Kubernetes Service, gRPC client-side balancing or a mesh**, when both ends are your own code
  (doc 12). An internal ALB between two of your own pods adds a hop, a cost line and a second opinion
  about health.

---

## What changes when Larkspur's HAProxy stack moves to AWS

Larkspur's data-centre stack — routers, ECMP, four layer-4 nodes per site, twelve HAProxy nodes,
direct server return — becomes `lk-api-alb` and `lk-sync-nlb`. Most of what the stack did carries over:
TLS termination, path routing, active health checks, draining, round robin and least outstanding
requests, slow start. The list below is what does **not**, and each item needs a decision before
cutover rather than an incident after it. Together they are `E-06`.

```mermaid
flowchart LR
    subgraph DC["dc-east today"]
        R["routers + ECMP"] --> L4["4 L4 nodes\nconsistent hash,\nDSR"]
        L4 --> HA["12 HAProxy nodes\npassive detection, retries,\nfine timeouts, maxconn queues,\nstats socket"]
    end
    subgraph AWS["us-east-1 next year"]
        ALB["lk-api-alb\nactive checks only,\nno retries, one idle timeout,\nno per-target queue,\nCloudWatch + access logs"]
    end
    HA -.->|"behaviours that\ndo not carry over"| ALB
```

1. **No passive outlier detection.** HAProxy removed a dead `docs-api` pod in about a third of a second
   (≈ 120 failed requests across 12 nodes); the ALB needs up to 20 s (7,000). Mitigations: tune the active check (Larkspur's 10 s × 2),
   use Automatic Target Weights with anomaly mitigation where its trade-offs fit, and — most
   effective — make clients retry idempotent requests once, because the ALB will not.
2. **No proxy retries.** HAProxy's `retry-on` and `option redispatch` re-sent a failed request to a
   different backend. The ALB does not retry. Retries move to clients or SDKs (with budgets — `C-07` in
   [doc 08](08-connections-timeouts-keepalive-and-draining.md)) or into a mesh behind the ALB.
3. **Fewer, coarser timeouts.** One idle timeout replaces HAProxy's separate connect, client, server,
   queue and keep-alive timeouts. Set the targets' keep-alive timeout above the ALB's idle timeout
   (`C-01`, and `A-01` in [doc 14](14-aws-application-load-balancer.md)) and enforce request deadlines in
   the application.
4. **No per-backend connection limits or queues.** HAProxy's `maxconn` per server, with requests queued
   at the proxy when every backend was full, protected `render-svc` from overload. The ALB has no
   per-target concurrency limit; least outstanding requests helps, but admission control moves into the
   service.
5. **No hashing on a request key.** HAProxy could balance by a hash of a header or URI. The ALB offers
   stickiness by cookie only, and the NLB only flow hashing or source-IP stickiness. Anything that needs
   key affinity, like `preview-cache`, must do it client-side (doc 06).
6. **No direct server return.** Responses flow back through the load balancer. For Larkspur this is fine —
   1.44 Gbit/s at peak (doc 01) — but it means the ALB's processed-bytes dimension counts responses, which
   is why bytes dominate its bill.
7. **You cannot see the nodes.** No stats socket, no per-node connection counts, no shell on a proxy. You
   see the ALB's metrics and access logs, aggregated per load balancer, target group and zone. Doc 17 lists
   what replaces the HAProxy stats page.
8. **Addresses and scaling are AWS's.** The ALB's addresses change (`E-01`), its scaling rate is unpublished
   (`E-02`), and its subnets must keep free addresses (`E-04`). None of these existed when Larkspur owned
   twelve fixed HAProxy nodes.
9. **PROXY protocol and client IP differ by type.** The ALB always gives targets `X-Forwarded-For` and never
   sends PROXY protocol; the NLB can preserve the client IP on the packet or send PROXY protocol v2. Code
   that read the client address from the socket behind HAProxy's layer-4 mode must change.

---

## The quotas that shape design

ELB quotas exist per Region (how many load balancers, target groups) and per load balancer (targets,
listener rules, certificates, listeners, target groups per ALB). Most are adjustable through Service
Quotas, some are not, and the values change over time — confirm yours rather than trusting any printed
table:

```bash
aws service-quotas list-service-quotas --service-code elasticloadbalancing \
  --query 'Quotas[].{name:QuotaName,value:Value,adjustable:Adjustable}' --output table
```

(The AWS collection's [doc 02](../AWSLoadBalancingAutoscaling/02-the-elb-family-and-how-each-is-built.md)
lists the defaults at its time of writing.)

Quotas become design inputs when they scale with something you do not control. For `lk-api-alb` the one
to watch is **targets per load balancer**, because every pod is an IP target and registrations in several
target groups count separately. Suppose (introduced here) `preview-svc` runs 30 pods and `auth-svc` 20 at
peak:

```
docs-api 120 + search-svc 60 (after doc 12's scale-out) + preview-svc 30 + auth-svc 20  = 230 targets
During a blue/green deploy, each pod registered in two target groups:      230 × 2       = 460
```

Comfortable today — but the count grows with every service added to the shared ALB and with every
autoscaler maximum, and when it hits the quota, new pods cannot be registered and scale-out silently
stops at the load balancer. The other quotas that bind in practice are **listener rules** (a shared ALB
accumulates them; Riverbend has 64), and **certificates per load balancer** (if Larkspur ever lets
customers bring their own domains, 9,000 customers will not fit on one ALB's certificate list). That is
`E-05`.

---

## The ELB family failure catalogue

### E-01 · Clients cache ALB node IPs past the TTL

**What you see.** One integration customer — not the others — reports connection timeouts to
`api.larkspur.example` starting hours after nothing changed on Larkspur's side. Their traffic in the
ALB's access logs drops to a fraction of normal. Other clients are fine.

**Mechanism.** The ALB's addresses change as AWS scales and replaces nodes; DNS advertises the new set
with a 60-second TTL. A client that caches the old answer — a JVM with DNS caching set to forever, a
hard-coded IP in a configuration file, a corporate resolver with a long minimum TTL — keeps connecting to
a node AWS has removed from DNS. When AWS retires that node, the client's new connections time out. If
Halvorsen's integration, at 6,000 req/s, cached three node addresses and one was retired, about a third
of its new connections would fail.

**Confirm it.** Compare the addresses the client connects to (their firewall or client logs) with what
DNS returns now:

```bash
dig +short lk-api-alb-1428731905.us-east-1.elb.amazonaws.com
aws ec2 describe-network-interfaces \
  --filters Name=description,Values='ELB app/lk-api-alb/*' \
  --query 'NetworkInterfaces[].Association.PublicIp'
```

An address in the client's list that is in neither output is a stale cache.

**Recover.** Have the client restart or flush its DNS cache. Give them current addresses only as a
stopgap; they will change again.

**Prevent.** Publish client guidance: honour TTLs, re-resolve on connection failure, never hard-code
addresses. For clients that cannot comply or must allowlist, put static addresses in front — Global
Accelerator, or an NLB with the ALB as its target. Cost: an extra service and hop.

### E-02 · A traffic step faster than the ELB scales

**What you see.** At a cutover or failover — not during normal growth — the ALB returns `5xx` errors it
generated itself (`HTTPCode_ELB_5XX_Count` rising while `HTTPCode_Target_5XX_Count` stays flat), clients
see connection timeouts, and targets are underused. After several minutes it recovers on its own.

**Mechanism.** The ALB grows over minutes; a DNS cutover or regional failover moves tens of thousands of
requests per second onto it in about one TTL. Moving Larkspur's 60,000 req/s from the data centres to a
fresh `lk-api-alb` in one step asks it to go from almost nothing to 648 LCU faster than it is designed to
grow. Gateline's onsale (CS-7 in [doc 18](18-case-studies.md)) is the extreme case.

**Confirm it.** ALB-generated errors and rejected connections against the moment of the step, with
targets healthy and below capacity:

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name RejectedConnectionCount --dimensions Name=LoadBalancer,Value=app/lk-api-alb/50dc6c495c0c9188 \
  --start-time 2026-12-01T14:50:00Z --end-time 2026-12-01T15:20:00Z --period 60 --statistics Sum
```

**Recover.** Shift traffic back (lower the new weight) if you can; otherwise shed at the clients or edge
and let it grow. Request a capacity reservation — it will not arrive in minutes, but it shortens the
recovery if the step recurs.

**Prevent.** Never deliver a step to an ELB: move traffic with weighted DNS in increments (1%, 5%, 25%,
50%, 100% over days for a cutover), and put a capacity reservation in place before any step you cause.
For a regional standby, decide in advance whether to hold a reservation permanently (≈ $3,784 a month for
648 LCU — doc 11) or to shed during the first minutes.

### E-03 · The wrong load-balancer type for the traffic

**What you see.** Two common versions. An HTTP or gRPC API behind an NLB: a few targets carry most of the
load after a scale-out, and outages produce no status-code alarms because the NLB has no status codes. Or
an allowlisted or long-lived TCP service behind an ALB: customers' firewalls start blocking connections
after the ALB's addresses change.

**Mechanism.** The type decides the unit of work and the addresses. An NLB balances flows, so a gRPC SDK
client's single HTTP/2 connection lands on one target (`P-01` in
[doc 04](04-layer-7-load-balancing-proxies-and-http.md)), and it never parses HTTP. An ALB balances
requests well but its addresses move, which breaks allowlists — Sync's 420,000 agents could never run
behind one.

**Confirm it.** For the NLB case, per-target connection counts that track target age and an absence of
HTTP metrics; for the ALB case, customer firewall logs showing blocked destination IPs that were once the
ALB's.

**Recover.** For the NLB case, cap server-side connection age so flows re-spread. For the ALB case, give
customers current addresses as a stopgap.

**Prevent.** Run the decision tree above per traffic path. When you need both HTTP awareness and fixed
addresses, combine: ALB behind Global Accelerator, or ALB as an NLB target. Cost: two layers, two health
models (the AWS collection's `L-08`).

### E-04 · Subnet too small for the ALB to scale

**What you see.** During a traffic increase, an ALB stops keeping up and generates errors while targets
idle; the AWS console or API may report it cannot scale for lack of addresses. It happens only at high
load, and only for load balancers placed in busy subnets.

**Mechanism.** Each ALB node needs an address in its subnet, and AWS requires eight free per subnet.
Suppose (introduced here) `lk-render-int-alb` was placed in the EKS pod subnets, a `/24` per zone with 251
usable addresses. At peak, pods and the spare addresses the VPC CNI keeps warm on each node use about 246
of them in one zone, leaving 5 — fewer than eight. The ALB can no longer add nodes in that zone.

**Confirm it.**

```bash
aws ec2 describe-subnets --subnet-ids subnet-0c1e5a2f9d3b47e10 subnet-07b2d94e6a1c38f52 \
  --query 'Subnets[].{id:SubnetId,az:AvailabilityZoneId,free:AvailableIpAddressCount}'
# a single-digit free count in any ALB subnet is the finding
```

**Recover.** Free addresses in the subnet (reduce the CNI's warm pool, move pods), or add a new, larger
subnet in that zone and attach it to the load balancer.

**Prevent.** Give load balancers dedicated subnets, sized well above the minimum — a `/26` or larger per
zone is a comfortable choice — that nothing else draws from, and alarm on free addresses. Cost: a little
address space.

### E-05 · A quota stops scaling or a launch

**What you see.** New pods start but never receive ALB traffic; the controller or your automation logs
errors about too many targets. Or a team cannot add a listener rule or certificate. Nothing else is
wrong.

**Mechanism.** Per-load-balancer quotas on targets, rules and certificates, and per-Region quotas on load
balancers and target groups. `lk-api-alb` uses 230 targets at peak and 460 during a blue/green deploy —
far from trouble today, but every service and every autoscaler maximum added to a shared ALB moves it
closer, and when registration fails, scale-out stops at the load balancer.

**Confirm it.** The error from `RegisterTargets` or `CreateRule` names the quota; compare current usage
with Service Quotas.

**Recover.** Request an increase for adjustable quotas; for a launch blocked by rules, temporarily
consolidate rules.

**Prevent.** Compute quota usage at maximum scale — every target group at its autoscaler maximum, doubled
for blue/green — and keep it well under the quota; split shared load balancers by domain before they
approach any per-load-balancer limit. Cost: more load balancers, each with an hourly charge.

### E-06 · HAProxy or F5 behaviours that do not carry over

**What you see.** After migrating, failure modes that never appeared on the old stack: thousands of
errors when one pod dies where there used to be a handful; `render-svc` overloaded where HAProxy used to
queue; timeouts at different points; no way to answer "what is node 7 doing?".

**Mechanism.** The ALB and NLB implement the primer's designs without the knobs HAProxy exposed: no
passive detection (7,000 failed requests per dead pod instead of about 10), no retries, one idle timeout
instead of several, no per-backend connection limits or queues, no key hashing, no direct server return,
and no access to nodes. The section above lists all nine.

**Confirm it.** Before cutover, write down every HAProxy directive in use and its AWS equivalent or
replacement; anything with no entry is this scenario waiting to happen. After cutover, compare per-pod
failure counts on pod death with the HAProxy era.

**Recover.** Apply the specific mitigation for whichever behaviour bit: client retries for lost passive
detection, admission control in the service for lost queues, keep-alive alignment for timeouts.

**Prevent.** Treat the migration as a behaviour change, not a configuration translation. Decide for each
item where its function moves — into clients, into the service, into a mesh behind the ALB — and test
pod death, overload and deploys on AWS before moving traffic. Cost: engineering work in services that
used to rely on the proxy.

---

## What to take away

1. **Each ELB is one of the primer's designs, operated by AWS.** The ALB is doc 04's proxy tier published
   through DNS; the NLB is doc 03's flow table behind static addresses; the GWLB is encapsulation aimed at
   appliances; the CLB is legacy.
2. **ALB addresses change and are found through a 60-second TTL.** Never hand them out, and expect clients
   that cache past the TTL to fail when AWS retires a node.
3. **An ALB scales over minutes, so you must never deliver it a step.** Ramp traffic with weighted DNS, and
   reserve capacity before any step you cause — about $941 to cover Larkspur's cutover week.
4. **An ALB needs free addresses in its subnets** — at least eight per subnet in a `/27` or larger. Give load
   balancers dedicated subnets.
5. **An NLB has one static address per zone and balances flows by hash.** That makes it the only ELB
   customers can allowlist, and it keeps the long-lived-connection and zone-skew problems of any layer-4
   balancer.
6. **Neither ELB has passive outlier detection.** One dead `docs-api` pod costs about 10 failed requests
   behind HAProxy and 7,000 behind a tuned ALB; Automatic Target Weights softens gray failures but is not
   a replacement.
7. **Migrating from HAProxy loses retries, fine-grained timeouts, per-backend queues, key hashing, direct
   server return and visibility of nodes.** Decide where each function moves before cutover.
8. **Choose per traffic path by three questions** — does anything read HTTP, does anything need fixed
   addresses, should an appliance see it — and consider API Gateway, VPC Lattice, CloudFront, Global
   Accelerator or no ELB at all when those questions point elsewhere.
9. **Quotas on targets, rules and certificates are design inputs.** Compute usage at maximum scale, doubled
   for blue/green, and split shared load balancers before they approach a limit.

Next: [14-aws-application-load-balancer.md](14-aws-application-load-balancer.md), which takes the ALB apart
listener by listener — rules, algorithms, health checks, timeouts and every status code it generates
itself.
