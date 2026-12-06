# Load Balancers — A Primer, from the Packet to ALB and NLB

A collection that teaches load balancing from first principles and finishes at the level a
staff-engineer interview expects: what a load balancer actually does with a packet, a connection
and a request; how the algorithms decide; how health is detected and how long detection takes;
what happens to connections when anything changes; how the load balancer itself is kept
available; how traffic is steered across sites; and, at the end, how AWS's Application and Network
Load Balancers implement all of it — and what they hide from you.

Most material on load balancing is either a product manual ("click here to create a target group")
or a list of algorithm names. Neither helps when a backend added at 10:00 is still idle at 14:00,
when an ALB returns a trickle of `502`s that nobody can reproduce, or when adding one cache node
overloads a render fleet ten times over. Those problems are not product-specific. They come from a
small number of ideas that apply to every load balancer ever built, and this primer teaches those
ideas first and the products second.

The organising idea:

> **A load balancer makes two decisions over and over — which backends are eligible, and which
> eligible backend gets this unit of work — and the unit of work it balances (a packet, a
> connection, or a request) decides almost everything about how it behaves and how it breaks.**

## Who this is for

Read this if two or more are true:

- You have put a load balancer in front of a service, but you could not explain from memory what
  happens to an open connection when a backend is removed.
- You have heard "L4 versus L7" many times and want to know what actually differs, packet by
  packet.
- You have seen a scale-out that did not reduce load on the old backends, and suspected long-lived
  connections without being able to prove it.
- You run anything stateful behind a load balancer — a cache, sessions, a WebSocket fleet — and
  want to know what consistent hashing buys and what it does not.
- You are about to choose between an AWS Application Load Balancer and a Network Load Balancer, or
  to migrate from HAProxy, NGINX or F5 to AWS, and want to know which behaviours carry over.
- You are preparing for a system-design or infrastructure interview where "how does the load
  balancer work?" will be a follow-up question, not a box on a diagram.

**If you run one stateless HTTP service on a handful of servers, read doc 00, doc 07 and doc 14,
then stop.** Put an Application Load Balancer in front, keep the health check shallow, set the
backend's keep-alive timeout longer than the load balancer's idle timeout, and run enough
backends to survive losing one. Everything else in this primer is the cost of long-lived
connections, stateful backends, very high connection rates, running your own load-balancing tier,
or serving from more than one site — and if you have none of those, you have not bought the
problems.

## How this relates to the AWS collection

[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md) is a deep, staff-level
treatment of Elastic Load Balancing *and* Auto Scaling on AWS, and of how the two control loops
interact. **This primer is the foundation underneath it.** It is vendor-neutral for its first
twelve docs, and its three AWS docs (13–15) explain ALB and NLB in terms of the concepts built
earlier, then point to the AWS collection for depth: LCU reservation, Auto Scaling interaction,
EKS ingress, zonal shift, and the full metric reference. Read this primer first if the AWS
collection felt like it assumed things; read the AWS collection next if this primer left you
wanting the operational detail.

## Start here, in this order

1. **[00-what-a-load-balancer-is-and-why-it-is-hard.md](00-what-a-load-balancer-is-and-why-it-is-hard.md)**
   — read this first even if you have run load balancers for years. It defines the vocabulary every
   later doc uses without re-explaining, the two decisions, the unit of work, and the failure-class
   letters.
2. **[01-the-running-systems-and-their-numbers.md](01-the-running-systems-and-their-numbers.md)** —
   the company every example comes from, with every number derived in visible steps: Larkspur's
   60,000 requests per second, 250,000 connections, 420,000 desktop agents, and what its ALB and NLB
   cost per hour.
3. **[08-connections-timeouts-keepalive-and-draining.md](08-connections-timeouts-keepalive-and-draining.md)**
   — if you read only one more, read this one. Most production load-balancer incidents are
   connection-lifetime problems in disguise.
4. Then read in whatever order matches your gap. The docs cross-reference by scenario ID rather
   than assuming you read them in sequence.

If you have **one evening before an interview**, read 00, 01, 04, 05, 07, 08, then
[19-staff-interview-questions.md](19-staff-interview-questions.md).

If something is **broken right now**, go straight to
[16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md),
which opens with a triage tree, and use
[20-golden-defaults-and-checklists.md](20-golden-defaults-and-checklists.md) for settings.

If you are **choosing an AWS load balancer**, read 00, 13, 14 and 15, then the AWS collection's
doc 02.

## Topics

### Part 1 — Foundations

| Doc | Covers |
|-----|--------|
| [00-what-a-load-balancer-is-and-why-it-is-hard.md](00-what-a-load-balancer-is-and-why-it-is-hard.md) | Why each piece exists, starting from one server; the vocabulary; the two decisions (eligibility and placement); the unit of work and why it decides behaviour; L4 versus L7 in outline; where load balancers sit; six reasons load balancing is hard; the failure-class letters; seven questions to ask of any design |
| [01-the-running-systems-and-their-numbers.md](01-the-running-systems-and-their-numbers.md) | Larkspur's two front doors and every anchor number derived: requests, bytes, Little's Law, connections, TLS handshakes, Sync agents; the backends; the data-centre stack today and the AWS layout next year; ALB LCU and NLB NLCU arithmetic; zone skew; health-check timing; the assumptions most likely to be wrong |
| [02-the-network-underneath-packets-connections-and-tuples.md](02-the-network-underneath-packets-connections-and-tuples.md) | `W-…`: packets, the TCP handshake and teardown, the five-tuple, what a connection costs, NAT and connection tracking, ephemeral ports and TIME_WAIT, MTU and fragmentation, SYN floods and backlogs |

### Part 2 — How a load balancer moves traffic

| Doc | Covers |
|-----|--------|
| [03-layer-4-load-balancing-nat-dsr-and-tunnels.md](03-layer-4-load-balancing-nat-dsr-and-tunnels.md) | `F-…`: the four ways to forward a packet — destination NAT, full NAT, direct server return, encapsulation; connection tables; why a layer-4 node must agree with its peers; how Maglev- and Katran-style balancers are built; client IP visibility and the PROXY protocol |
| [04-layer-7-load-balancing-proxies-and-http.md](04-layer-7-load-balancing-proxies-and-http.md) | `P-…`: what terminating a connection means; parsing and routing HTTP; HTTP/1.1 keep-alive versus HTTP/2 multiplexing and why gRPC needs layer 7; headers the proxy adds; buffering; request smuggling; what a proxy costs |
| [05-balancing-algorithms.md](05-balancing-algorithms.md) | `B-…`: round robin and weighted round robin, random, least connections, least outstanding requests, power of two choices, latency-aware (EWMA) balancing, slow start; why many independent balancers break "least" algorithms; choosing by service-time variance |
| [06-consistent-hashing-affinity-and-stateful-backends.md](06-consistent-hashing-affinity-and-stateful-backends.md) | `K-…`: when you need the same key on the same backend; modulo hashing and the 92% that moves; ring hashing and virtual nodes; rendezvous hashing; Maglev hashing; bounded loads; sticky sessions and why to avoid them; source-IP affinity and the Halvorsen problem |
| [07-health-checking-and-outlier-detection.md](07-health-checking-and-outlier-detection.md) | `H-…`: active and passive detection; detection time in seconds and in failed requests; shallow versus deep checks; failing open and panic thresholds; outlier ejection; gray failure; the health-check death spiral; designing the endpoint |
| [08-connections-timeouts-keepalive-and-draining.md](08-connections-timeouts-keepalive-and-draining.md) | `C-…`: the timeout chain; idle-timeout alignment and the mystery `502`; connection pooling to backends; port exhaustion; draining and graceful shutdown; long-lived connections that never rebalance; maximum connection age; reconnect storms and jitter; retries and their budgets |
| [09-tls-termination-and-security-at-the-load-balancer.md](09-tls-termination-and-security-at-the-load-balancer.md) | `T-…`: terminate, pass through or re-encrypt; the handshake and what it costs in CPU; session resumption; SNI and certificate selection; certificate rotation; mTLS; the load balancer as a DDoS absorber; protecting the origin |

### Part 3 — Keeping the load balancer itself available

| Doc | Covers |
|-----|--------|
| [10-high-availability-of-the-load-balancer-tier.md](10-high-availability-of-the-load-balancer-tier.md) | `R-…`: the load balancer as a single point of failure; active-passive pairs with a floating address; active-active with ECMP; resilient hashing; the two-tier L4-plus-L7 architecture; anycast; scaling the tier; what happens to connections when a load-balancer node dies |
| [11-global-load-balancing-dns-anycast-and-gslb.md](11-global-load-balancing-dns-anycast-and-gslb.md) | `G-…`: DNS-based global load balancing; TTLs and the clients that ignore them; geographic and latency routing; anycast across sites; failover time derived; active-active versus active-passive; the surviving site's capacity |
| [12-client-side-and-service-mesh-load-balancing.md](12-client-side-and-service-mesh-load-balancing.md) | `M-…`: balancing without a box in the middle; service discovery; gRPC client-side balancing; look-aside balancing and xDS; sidecar meshes; Kubernetes Services, kube-proxy in iptables and IPVS modes, and eBPF replacements; when to choose which |

### Part 4 — On AWS

| Doc | Covers |
|-----|--------|
| [13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md) | `E-…`: the primer's concepts mapped onto Classic, Application, Network and Gateway Load Balancers; how ALB nodes and NLB's Hyperplane are built; DNS names, IP addresses and how each scales; choosing between them; what migrating from HAProxy or F5 changes |
| [14-aws-application-load-balancer.md](14-aws-application-load-balancer.md) | `A-…`: listeners, rules and target groups; the three routing algorithms; health checks and failing open; stickiness; timeouts and keep-alive; HTTP/2 and gRPC; the headers it adds; every status code the ALB itself generates; LCU arithmetic for `lk-api-alb` |
| [15-aws-network-load-balancer.md](15-aws-network-load-balancer.md) | `N-…`: flow hashing; static and Elastic IPs; client IP preservation and the PROXY protocol; TLS listeners; idle timeout; cross-zone balancing and the zone-skew problem; security groups; PrivateLink; NLCU arithmetic for `lk-sync-nlb`; NLB in front of ALB |

### Part 5 — Operating, practising, deciding

| Doc | Covers |
|-----|--------|
| [16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md) | `O-…`: the cross-cutting incidents; a triage tree from "users see errors" to the owning scenario; recovery actions that make things worse; runbooks; game days |
| [17-observability-of-load-balancers.md](17-observability-of-load-balancers.md) | The metrics that matter at each layer; which metrics mislead during which failure; per-backend and per-zone views; access logs and the fields that answer questions; alerts and SLOs at the load balancer |
| [18-case-studies.md](18-case-studies.md) | `CS-1…CS-8`: incidents walked mechanism → signal → recovery → prevention, across Larkspur's data centres, its AWS migration, and the systems borrowed from other collections |
| [19-staff-interview-questions.md](19-staff-interview-questions.md) | Questions with model answers, the follow-ups a strong answer invites, what separates a staff answer from a senior one, and whiteboard walk-throughs |
| [20-golden-defaults-and-checklists.md](20-golden-defaults-and-checklists.md) | Golden settings with every value justified, for HAProxy/Envoy, ALB and NLB; checklists for a new service, a migration, a long-lived-connection fleet, and incident triage; the numbers worth remembering |

## The running system used throughout

Every number in this primer belongs to one concrete company, and the numbers do not change between
docs. [Doc 01](01-the-running-systems-and-their-numbers.md) derives them all; this is the summary.

**Larkspur** is a business-to-business document-workflow product — contracts, approvals,
signatures — with 9,000 customer organisations and 2.1 million active users. It is migrating from
two self-operated data centres to AWS, so every concept appears twice: once where every moving part
is visible, and once where AWS hides the moving parts.

| Fact | Value | Why it matters |
|---|---|---|
| `api.larkspur.example` | peak **60,000 req/s** (37,200 interactive + 22,800 integrations), trough 7,500, average 26,000 | the short-request front door |
| Halvorsen | one customer, **6,000 req/s from 3 source IPs** | why source-IP hashing is dangerous |
| Bytes and concurrency | 3.0 KB per request → 180 MB/s; **2,700 in flight**; **250,000 connections**; 5,200 new/s; 2,080 full TLS handshakes/s | requests and connections are different limits |
| `sync.larkspur.example` | **420,000 desktop agents**, one TLS connection each, ~4-hour lifetime, customers allowlist fixed IPs | the long-lived front door, and why it needs an NLB |
| `docs-api` | **120 pods × 350 req/s**, 22 ms mean | detection damage: 350 × 20 s = **7,000 failed requests** |
| `render-svc` | **54 instances × 16 slots**, mean 1.5 s, p99 6.5 s, max **576 renders/s** | heavy tails defeat round robin |
| `preview-cache` | **12 nodes**, 94% hits | adding a node: modulo moves 92.3% of keys, consistent hashing 7.7% — and still overloads `render-svc` |
| `sync-gw` | **33 instances**, 11 per zone, ceiling 20,000 connections | zone-survival sizing, and why even new-connection spreading is not even load |
| Data centres today | per site: 2 routers → ECMP → 4 L4 nodes → 12 HAProxy nodes, direct server return | the self-operated stack |
| AWS next year | `lk-api-alb` (**648 LCU** at peak, bytes-bound), `lk-sync-nlb` (**227 NLCU**, TLS listener, 3 Elastic IPs), `lk-render-int-alb` (least outstanding requests) | the managed stack |

For contrast, the AWS docs borrow **Riverbend** (an online marketplace whose ALB bill is dominated
by rule evaluations, not bytes) and **Gateline** (a ticketing platform that steps from 5,000 to
500,000 requests per second in 10 seconds) from
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md).

## The theses the primer is built on

1. **A load balancer makes two decisions** — eligibility and placement — on two timescales. Know
   which one is wrong before you change anything.
2. **Layer 4 balances connections; layer 7 balances requests.** Long-lived connections defeat both
   until you make the connections end.
3. **A proxy is two connections, not one.** Every timeout, pool and error exists twice, and the two
   sides must be configured to agree.
4. **A load balancer spreads capacity; it never creates it** — and it amplifies whatever its health
   signal says, with complete confidence.
5. **Detection is a budget.** Active checks bound how *long* a dead backend receives traffic;
   passive detection bounds how *many* requests it ruins.
6. **Hashing is for state.** Avoid state where you can; where you cannot, use consistent hashing and
   still expect it to move load.
7. **The load balancer must itself be load-balanced**, and every layer of that recursion — ECMP,
   floating addresses, DNS, anycast — has failure modes of its own.
8. **On AWS, the load balancer is a distributed system you do not operate.** It has its own nodes,
   its own scaling rate and its own DNS behaviour; you design around what it publishes.

## Conventions used across docs

- **Scenario IDs.** Failure scenarios have stable IDs, cited by ID across docs. The letter names the
  owning doc: **W** the wire (02), **F** layer-4 forwarding (03), **P** layer-7 proxying (04),
  **B** balancing algorithms (05), **K** keys, hashing and affinity (06), **H** health (07),
  **C** connections and timeouts (08), **T** TLS and security (09), **R** redundancy of the
  load-balancer tier (10), **G** global (11), **M** mesh, client-side and Kubernetes (12), **E** the
  ELB family (13), **A** ALB (14), **N** NLB (15), **O** operations (16). Case studies are `CS-n`.
  ⚠️ The AWS collection reuses some letters with different meanings, so citations across
  collections always name the collection.
- **Scenario shape.** Every scenario has the same five parts: **What you see**, **Mechanism**,
  **Confirm it**, **Recover**, **Prevent**. Mid-incident you want the first and third; in a design
  review you want the second and fifth.
- **Every doc ends with a numbered "What to take away."** If you are revisiting a doc, read that
  first.
- **Numbers are derived in visible steps.** Where a doc says 7,000 failed requests or 792 renders
  per second, the arithmetic is on the page, with its assumptions named — because a number you
  cannot re-derive is a number you cannot defend.
- ⚠️ marks a foot-gun: a default that is wrong for most people, a behaviour that contradicts a
  reasonable assumption, or a recovery step that makes an incident worse.
- **Versions and dates.** Product behaviour is described as of late 2026: HAProxy 3.x, Envoy 1.3x,
  NGINX 1.27+, Linux 6.x, Kubernetes 1.34, and AWS as documented at that time. AWS prices are
  us-east-1 on-demand and exist to make trade-offs concrete; check current pricing before quoting
  one.
- **Words used precisely.** A *backend* receives traffic; a *node* is one of the machines that
  implements the load balancer. *Healthy* always says whose check decided it.

## Related collections in this repo

- [`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md) — the deep AWS
  treatment this primer leads into: ELB internals, Auto Scaling, the coupled control loops, cost and
  triage.
- [`../MicroservicesPOF`](../MicroservicesPOF/README.md) — retry amplification, metastable
  failures, bulkheads and cells, which load balancers both cause and contain.
- [`../LogCollector`](../LogCollector/README.md) — doc 05 there is a worked example of the fan-in
  connection problems (imbalance, reconnect storms) this primer generalises in doc 08.
- [`../grpcConcepts`](../grpcConcepts/00-README-index.md) — the HTTP/2 and gRPC material doc 04
  and doc 12 assume.
- [`../Observability`](../Observability/README.md) — RED, USE, SLOs and alerting, applied to load
  balancers in doc 17.
