# The ELB Family — How Each Load Balancer Is Built, and How to Choose Between Them

"Elastic Load Balancing" is one product name covering four machines that are built in completely
different ways. The Application Load Balancer (ALB) is a fleet of proxy servers that AWS runs for
you and finds for your clients through DNS. The Network Load Balancer (NLB) is not a fleet of
servers at all in the usual sense — it is a function of the AWS network itself, with one fixed IP
address per Availability Zone. The Gateway Load Balancer (GWLB) is a way of inserting a fleet of
network appliances into a route table so packets pass through them without either end knowing. And
the Classic Load Balancer (CLB) is the 2009 original that most accounts still have one of, usually
because nobody has wanted to touch it.

The reason this matters in an interview — and in a design review — is that **almost every
surprising behaviour of a load balancer is a direct consequence of how it is built**. Why do an
ALB's IP addresses change? Because it is a fleet of nodes that AWS adds and replaces, and DNS is
how you find them. Why does an NLB not rebalance existing connections when you add targets?
Because it never opens a connection of its own — it routes each flow to a target once, by hash,
and leaves it there. Why can a GWLB not change your packets? Because it is designed to be
invisible. Once you can draw each one, you can predict its failure modes without memorising them.

This doc draws each of the four, then turns the drawings into a decision procedure, then covers
the cases where you should not put an ELB in the path at all. The later docs go deep: doc 03 on the
ALB, doc 04 on the NLB and GWLB. Here the aim is the map.

## The three decisions every load balancer makes

Before looking at any one product, it helps to name what a load balancer actually decides, because
the four products differ in *which of these decisions they can make and with what information*.

1. **Which target gets this piece of work?** The "piece of work" is the first big difference. An
   ALB decides per **HTTP request**. An NLB decides per **flow** — a TCP connection or a stream of
   UDP packets sharing the same addresses and ports. A GWLB decides per flow too, but it delivers
   the original packets to an appliance rather than to an application.
2. **Which targets are allowed to receive work at all?** This is health checking (doc 05), plus
   draining (doc 07): a target being removed keeps its existing work but receives no new work.
3. **How much of itself does the load balancer need?** Every ELB scales itself. *How* it scales —
   adding proxy nodes and publishing them in DNS, or growing invisibly behind a fixed address — is
   what determines its behaviour under a sudden spike.

A **target** is anything the load balancer sends work to: an EC2 instance, an IP address (usually a
Kubernetes pod or an ECS task), a Lambda function, or — for an NLB — an ALB. A **target group** is
the named set of targets plus the rules for checking their health and spreading work across them.
A **listener** is the port-and-protocol the load balancer accepts traffic on (for example HTTPS on
443), together with what to do with that traffic.

## What each one terminates

The cleanest way to tell the four apart is to ask: **when a client connects, which connection does
the client actually have, and with whom?** "Terminating" a protocol means the load balancer is the
other end of it — it completes the handshake, reads the bytes, and starts a separate conversation
with the target.

| | Terminates TCP? | Terminates TLS? | Reads HTTP? | Unit it balances | Addresses |
|---|---|---|---|---|---|
| **ALB** | Yes, always | Yes, on an HTTPS listener | Yes | Each HTTP request | Change over time, found via DNS |
| **NLB** (TCP/UDP listener) | No — passes the flow through | No | No | Each flow | One static IP per AZ, optionally your Elastic IP |
| **NLB** (TLS listener) | Yes | Yes | No | Each flow (after TLS) | Same static IPs |
| **GWLB** | No | No | No | Each flow, delivered to an appliance | Reached via endpoints in your route tables |
| **CLB** | Yes in HTTP mode, no in TCP mode | Optional | In HTTP mode | Request (HTTP mode) or connection (TCP mode) | Change over time |

Read the ALB row against the NLB row and most of the rest of this collection follows. The ALB has
read your whole request, so it can route on the path, add headers, count status codes and measure
how long your target took. The NLB has read
nothing but the packet headers, so it can do none of those things — but it adds almost no latency,
handles millions of flows, keeps your client's source IP visible to the target, and has addresses
that never change.

## How an ALB is built: a fleet of proxies found through DNS

When you create an ALB, AWS places **load balancer nodes** — proxy servers that AWS operates — into
each subnet you gave it, one subnet per Availability Zone. Your ALB's DNS name (for example
`rb-public-alb-1836297251.us-east-1.elb.amazonaws.com`) resolves to the IP addresses of those
nodes. A client resolves the name, picks one of the returned addresses, and opens a TCP connection
to that node. The node terminates TCP and TLS, reads the HTTP request, evaluates the listener rules,
picks a target, and sends the request to the target over a *different* TCP connection that it
keeps open and reuses for many requests.

Look at the shape in this diagram — particularly that the client connection and the target
connection are separate, and that every node can reach targets in every zone.

```mermaid
flowchart LR
    C["Client\n(CloudFront edge)"] -->|"1. resolve name"| D["Route 53 / ELB DNS\nTTL 60 s"]
    D -->|"2. node IPs"| C
    C -->|"3. TCP + TLS"| N1
    subgraph AZ1["use1-az1 subnet /27"]
        N1["ALB node"]
        T1["pod 10.40.1.17"]
    end
    subgraph AZ2["use1-az2 subnet /27"]
        N2["ALB node"]
        T2["pod 10.40.2.44"]
    end
    subgraph AZ4["use1-az4 subnet /27"]
        N3["ALB node"]
        T3["pod 10.40.3.9"]
    end
    N1 -->|"4. pooled HTTP\nconnection"| T1
    N1 --> T2
    N1 --> T3
    N2 --> T1
    N2 --> T2
    N3 --> T3
```

Four consequences come straight out of this picture, and each is a scenario later in the
collection.

**The IP addresses change.** AWS adds nodes when traffic grows, replaces nodes when they fail, and
moves to larger nodes. Each change shows up as a different set of addresses in DNS. So you cannot
give a partner "the ALB's IP address" to put in a firewall rule (`L-01`), and a client that caches
DNS for longer than the 60-second TTL keeps talking to nodes that may be draining or gone (`C-05`
in doc 07).

**Scaling is visible to clients and takes time.** New nodes help only when clients resolve DNS
again and choose them. AWS does not publish the rate at which an ALB grows. This collection uses a
working assumption, labelled as an assumption: an ALB comfortably absorbs traffic that doubles over
several minutes; it does not absorb traffic that grows a hundredfold in ten seconds (`A-01`).

**The ALB needs free IP addresses in its subnets to scale.** Each node consumes an address. AWS
requires at least eight free addresses in each ALB subnet and recommends a `/27` or larger. If
those subnets are shared with Kubernetes pods that each take an IP, the ALB can be unable to grow
at exactly the moment it needs to — doc 03 covers this as a scenario.

**The ALB balances requests, not connections.** Because it reads each request, it can send
consecutive requests arriving on one client connection to different targets. This is why an ALB
spreads gRPC and HTTP/2 traffic evenly while an NLB does not (`L-02`).

## How an NLB is built: a function of the network with a fixed address

An NLB looks similar in the console and is nothing alike underneath. AWS builds it on an internal
system called **Hyperplane**, a distributed network-function layer that also underpins NAT gateways
and PrivateLink. For your purposes, Hyperplane means three things.

First, **each Availability Zone you enable gets one IP address, and it never changes** for the life
of the load balancer. You can bring your own Elastic IP for each zone (an **Elastic IP** is a public
IPv4 address you own in your account and can attach to resources). The NLB scales behind that
address — the address does not multiply the way ALB node addresses do.

Second, **an NLB does not open connections of its own** on a TCP or UDP listener. It looks at each
packet's headers, decides which target the packet's flow belongs to using a **flow hash** (a hash of
the protocol, source and destination IP, source and destination port, and for TCP the initial
sequence number), records that decision, and forwards every subsequent packet of that flow to the
same target. The target sees the client's real source IP address by default for instance targets.

Third, by default **traffic stays in the zone it arrived in**. The NLB's address in `use1-az1`
forwards only to healthy targets in `use1-az1` unless you turn on cross-zone load balancing — which
the NLB has *off* by default, and which costs inter-AZ data transfer when on (doc 06, `Z-03`).

```mermaid
flowchart LR
    P["Seller integration\n(allowlists 3 IPs)"] -->|"resolve name"| D["ELB DNS"]
    D -->|"3 static EIPs\n(one per AZ)"| P
    P -->|"TCP SYN to 3.218.40.11"| H1
    subgraph AZ1["use1-az1"]
        H1["NLB zonal IP 3.218.40.11\n(Hyperplane)"]
        G1["partner-gateway pod"]
        G2["partner-gateway pod"]
    end
    subgraph AZ2["use1-az2"]
        H2["NLB zonal IP 3.218.40.12"]
        G3["partner-gateway pod"]
    end
    subgraph AZ4["use1-az4"]
        H3["NLB zonal IP 3.218.40.13"]
        G4["partner-gateway pod"]
    end
    H1 -->|"flow hash"| G1
    H1 --> G2
    H2 --> G3
    H3 --> G4
```

Notice that there are no arrows across zones. That is the default, and it is the source of the most
common NLB surprise: if `use1-az1` has two targets and `use1-az4` has one, each zone still receives
roughly a third of the flows, so the single target in `use1-az4` does twice the work of each target
in `use1-az1`. Doc 04 derives this as `N-01`.

## One request through each, side by side

The difference in what "terminates" means is easiest to see as two sequence diagrams of the same
partner API call. Look for how many TCP handshakes there are, and who the target believes it is
talking to.

```mermaid
sequenceDiagram
    participant S as Seller client 198.51.100.7
    participant A as ALB node
    participant T as Target pod
    Note over S,T: Through an ALB — two separate TCP connections
    S->>A: TCP SYN, TLS handshake (cert for api.riverbend.com)
    S->>A: POST /v2/listings
    A->>A: evaluate 64 rules, pick target group, pick target
    A->>T: reuse pooled TCP connection, POST /v2/listings, X-Forwarded-For 198.51.100.7
    T-->>A: 201 Created
    A-->>S: 201 Created
    Note over S,T: Through an NLB TCP listener — one end-to-end flow
    S->>T: TCP SYN (via NLB zonal IP, source IP preserved)
    S->>T: TLS handshake terminates on the pod
    S->>T: POST /v2/listings
    T-->>S: 201 Created
```

Through the ALB, the target sees a connection from an ALB node, and learns the client's address
only from the `X-Forwarded-For` header the ALB adds. Through the NLB, the target sees the seller's
own address on the packet, because nothing in the middle rewrote it. That one difference decides a
surprising amount: whether you can use security groups to allowlist clients at the target, whether
a target can connect to itself through the load balancer (it cannot, with client IP preservation —
`N-03`), and who has to hold the TLS certificate.

## How a GWLB is built: invisible appliances in the route table

The Gateway Load Balancer solves a different problem. You have a fleet of network appliances —
firewalls, intrusion-detection systems, deep-packet-inspection boxes — and you want *all* traffic of
some kind to pass through one of them, with the fleet scaled horizontally and failed appliances
removed. Before GWLB this meant elaborate routing and one appliance per path.

A GWLB sits in an "inspection" VPC. In the VPCs whose traffic you want inspected, you create
**GWLB endpoints** (a kind of VPC endpoint) and point route-table entries at them. Packets that match
those routes go to the endpoint, through PrivateLink to the GWLB, which wraps each original packet
in **GENEVE** encapsulation (a tunnelling format on UDP port 6081) and hands it to an appliance
chosen by flow hash. The appliance inspects it and returns it; the GWLB unwraps it and sends it on
to where it was going. Neither the client nor the server knows the appliance exists.

Riverbend introduced one of these in 2025 for egress: all traffic from its EKS VPCs to the
internet passes through a fleet of six third-party firewall appliances. The diagram shows the path
for one outbound request.

```mermaid
flowchart LR
    subgraph APP["Riverbend app VPC"]
        POD["checkout-api pod"] --> RT["subnet route table\n0.0.0.0/0 to GWLB endpoint"]
        RT --> GE["GWLB endpoint"]
        GE2["return via GWLB endpoint"] --> NAT["NAT gateway"]
    end
    subgraph INSP["Inspection VPC"]
        GW["Gateway Load Balancer"]
        F1["firewall 1"]
        F2["firewall 2"]
        F3["firewalls 3-6"]
    end
    GE -->|"PrivateLink"| GW
    GW -->|"GENEVE UDP 6081"| F2
    F2 -->|"allowed, re-encapsulated"| GW
    GW --> GE2
    NAT --> NET["Internet\n(payment provider API)"]
```

The thing to take from the GWLB picture is that it is **in the data path of everything routed
through it**. A GWLB problem is not "one service is slow"; it is "every egress connection from every
service is affected". Doc 04 covers what happens to existing flows when an appliance dies, which
is the scenario that matters most.

## The Classic Load Balancer, and why it is still around

The CLB predates target groups. It registers EC2 instances directly, has one set of health checks
for everything behind it, supports only one certificate per listener (no SNI — **Server Name
Indication**, the TLS extension that lets one listener serve several certificates by hostname), and
cannot route on host or path. In HTTP mode it behaves like an older ALB; in TCP mode it behaves like
a slower NLB with changing addresses.

You meet CLBs in interviews in two ways: "we still have some, what would you do?" and as the origin
of folk wisdom ("pre-warming", "surge queue") that people wrongly apply to ALBs. The CLB had a
`SurgeQueueLength` metric — a queue of up to 1,024 requests waiting for a free backend connection —
and returned 503 when it overflowed. ALBs have no surge queue. Migrating is usually straightforward
(AWS provides a migration wizard that copies listeners and instances to a new ALB or NLB); the work
is in changing every DNS record and client that points at the old name, and in the fact that the
new load balancer's health checks are per target group rather than global.

## Choosing: a decision procedure you can run in a design review

The decision is mostly forced by three questions: **does anything need to read HTTP, does anything
need fixed IP addresses, and is this traffic an appliance should see?** Walk the tree top to bottom
and stop at the first answer that fits.

```mermaid
flowchart TD
    S["New traffic path"] --> Q1{"Transparent inspection\nby appliances?"}
    Q1 -->|yes| GWLB["Gateway Load Balancer"]
    Q1 -->|no| Q2{"Only east-west between\nyour own services?"}
    Q2 -->|yes| Q2b{"Need a central\nproxy at all?"}
    Q2b -->|"no: client-side LB,\nmesh or Lattice"| NOLB["No ELB — see L-04"]
    Q2b -->|yes| Q3
    Q2 -->|no| Q3{"Protocol is HTTP\n1.1, 2 or gRPC?"}
    Q3 -->|"no: raw TCP, UDP, TLS"| NLB["Network Load Balancer"]
    Q3 -->|yes| Q4{"Need request routing,\nWAF, auth, L7 metrics?"}
    Q4 -->|"no, and need\nextreme connection rates"| NLB
    Q4 -->|yes| Q5{"Need static IPs or\nPrivateLink exposure?"}
    Q5 -->|no| ALB["Application Load Balancer"]
    Q5 -->|"yes"| COMBO["ALB behind NLB\nor Global Accelerator — see L-01"]
```

The tree hides one judgement call: the "need request routing, WAF, auth, L7 metrics?" box. For a
public HTTP API the answer is nearly always yes. Even if you do not route on path today, you want
per-request status codes and latency from the load balancer (doc 17), and you want somewhere to
attach AWS WAF (doc 08). Choosing an NLB for HTTP "because it is faster" saves well under a
millisecond and costs you every request-level signal (`L-06`).

The same choices plotted on two axes make a useful whiteboard picture. The horizontal axis is how
much the load balancer understands about the traffic; the vertical axis is how stable its addresses
are. The options in the upper right give you both — at the price of two components.

```mermaid
quadrantChart
    title Understanding of traffic vs address stability
    x-axis Packets and flows --> Full HTTP requests
    y-axis Addresses change --> Addresses fixed
    quadrant-1 Both, at the cost of two hops
    quadrant-2 Fixed but blind
    quadrant-3 Legacy
    quadrant-4 Smart but moving
    NLB: [0.25, 0.88]
    GWLB: [0.08, 0.72]
    CLB TCP mode: [0.22, 0.2]
    CLB HTTP mode: [0.62, 0.18]
    ALB: [0.88, 0.22]
    ALB behind Global Accelerator: [0.85, 0.85]
    ALB as NLB target: [0.78, 0.76]
    API Gateway: [0.95, 0.35]
```

## Riverbend's choices, worked through

Applying the procedure to Riverbend's four traffic paths shows that "which load balancer" is a
per-path decision, not a company standard.

| Path | Traffic | Forced by | Choice |
|---|---|---|---|
| Storefront and mobile API | 18,000 req/s HTTP at origin peak, behind CloudFront | Path routing to 52 target groups, WAF, per-request metrics | `rb-public-alb` (ALB, internet-facing) |
| Seller and partner API | HTTPS from 1,900 seller integrations that allowlist IPs | Static IPs | `rb-partner-nlb` (NLB, TLS listener, 3 Elastic IPs) |
| Logistics partners | 1,200 pooled connections, 1,500 req/s, from 3 partners' VPCs | Private connectivity without VPC peering | PrivateLink endpoint service on `rb-partner-nlb` |
| Egress inspection | All outbound internet traffic from EKS VPCs | Transparent appliances | GWLB with 6 firewalls |
| Service-to-service inside EKS | Thousands of calls/s between 240 services | Nothing requires a central proxy | Kubernetes Services, no ELB (`L-04`) |

Two details deserve comment. The partner NLB terminates TLS itself rather than passing it through,
because Riverbend wanted one place to manage the certificate (in ACM) and to enforce a TLS security
policy, while still offering fixed IPs. And the partner path loses request-level visibility at the
load balancer as a result — Riverbend compensates with metrics from `partner-gateway` itself.

## When not to use an ELB at all

An ELB is a central proxy or flow router that every request passes through. That is the right
shape when clients are outside your control — browsers, mobile apps, partners — and you need one
stable entry point. It is often the wrong shape *inside* your system, where both ends are yours.

The alternatives, and what each one changes:

- **Kubernetes Services and kube-proxy** — the default for pod-to-pod traffic inside one cluster.
  Balancing happens on the calling node; no extra hop, no hourly charge, no LCU. It balances
  connections, not requests, so it has the NLB's long-lived-connection problem.
- **Client-side load balancing** — the caller holds the list of healthy instances (from DNS, AWS
  Cloud Map, or an xDS control plane) and picks one per request. gRPC supports this natively. No
  middle hop at all, request-level balancing, but every client library must implement it well.
- **A service mesh** (Istio, Linkerd, or AWS App Mesh's successors) — a sidecar or node proxy per
  workload does request-level balancing, retries and mTLS. Powerful; operationally heavy.
- **Amazon VPC Lattice** — an AWS-managed application networking layer for service-to-service
  traffic across VPCs and accounts, with auth policies, without you running proxies. It is the
  AWS-native answer to "we want ALB-like routing between services in forty accounts".
- **Amazon API Gateway** — when the real need is API management (keys, usage plans, request
  validation, per-client throttling) rather than load balancing.

The test is simple: **if both ends of the path are code you deploy, ask what the central proxy is
buying you that a smarter client would not.** If the answer is "nothing we use", the ELB is adding
a hop, a cost line and a failure domain.

```mermaid
flowchart TB
    subgraph BAD["East-west through an internal ALB"]
        A1["checkout-api pod"] -->|"leaves node,\ncrosses AZ"| IALB["internal ALB\n(LCU + hourly)"]
        IALB -->|"crosses AZ again"| B1["pricing-api pod"]
    end
    subgraph GOOD["East-west, no central proxy"]
        A2["checkout-api pod"] -->|"kube-proxy or\nclient-side pick"| B2["pricing-api pod\n(same AZ preferred)"]
    end
```

## The quotas that shape architecture

ELB quotas are mostly adjustable, but they are not free to raise and some are hard. The ones that
change designs are below; treat the numbers as the defaults at the time of writing and confirm
yours in the Service Quotas console (`aws service-quotas list-service-quotas --service-code
elasticloadbalancing`).

| Quota (default) | Value | Why it shapes design |
|---|---|---|
| Rules per ALB, excluding default rules | 100 | A shared ALB for many teams fills this. Riverbend is at 64 |
| Target groups per ALB | 100 | One per service on a shared ALB. Riverbend uses 52 |
| Targets per ALB | 1,000 | IP-target pods count individually. A large EKS fleet behind one ALB hits this |
| Certificates per ALB, excluding default | 25 | One per hostname without wildcards |
| Listeners per load balancer | 50 | Rarely binding |
| Load balancers per Region | 50 (ALB), 50 (NLB) | Per-environment and per-team ALBs add up |
| Conditions per rule / values per condition | 5 | Forces rule splitting, which costs rule evaluations (doc 18) |

The interesting one for staff-level design is **targets per ALB**. `checkout-api` alone scales to 60
pods, each an IP target. If ten services on one ALB each reach their max replicas at the same time,
the shared ALB runs out of target slots and new pods cannot be registered — scale-out silently
stops at the load balancer. The fix is the same as for rules: split by domain.

## One shared ALB or one per domain

Riverbend started, like most companies, with one public ALB and has grown into the trade-off. A
shared ALB is cheaper in fixed cost (one hourly charge of about $16 a month instead of many) and
simpler to front with CloudFront. But everything attached to it shares its rules quota, its target
quota, its scaling, its listener configuration and its blast radius.

```mermaid
flowchart LR
    subgraph SHARED["One shared ALB"]
        CF1["CloudFront"] --> ALB1["rb-public-alb\n64 rules, 52 TGs"]
        ALB1 --> S1["storefront"]
        ALB1 --> S2["checkout"]
        ALB1 --> S3["search"]
        ALB1 --> S4["49 more services"]
    end
    subgraph SPLIT["One ALB per domain"]
        CF2["CloudFront\npath behaviours"] --> AL1["alb-storefront"]
        CF2 --> AL2["alb-checkout"]
        CF2 --> AL3["alb-search"]
        AL1 --> X1["storefront"]
        AL2 --> X2["checkout"]
        AL3 --> X3["search"]
    end
```

The arithmetic of splitting is better than people expect. The fixed cost is $0.0225 an hour, about
$16 a month per ALB, so five domain ALBs cost $66 a month more than one. Meanwhile the LCU bill
usually *falls*, because each smaller ALB evaluates fewer rules per request: the rule-evaluation
dimension is request rate × (rules − 10), and splitting 64 rules into five ALBs of about 13 rules
each takes that dimension from 972 LCU at peak to under 100 (doc 18, `M-01`). The cost of splitting
is in operations: more listeners to keep consistent, more certificates, more dashboards.

## The failure catalogue

### L-01 · Static IPs needed for partner allowlists but ALB IPs change

**What you see.** A partner reports that calls to your API started failing overnight with
connection timeouts. Nothing in your deploy history changed. Their firewall log shows outbound
connections to an IP address that is no longer one of your ALB's addresses.

**Mechanism.** Someone resolved the ALB's DNS name months ago, gave the partner the three addresses
it returned, and the partner allowlisted those in an egress firewall. ALB node addresses change
whenever AWS scales, replaces or rebalances nodes. On the night in question the ALB scaled for a
traffic increase and later scaled in; the old nodes were removed and their addresses released.

**Confirm it.** Compare what the partner has with what DNS returns now:

```bash
dig +short rb-public-alb-1836297251.us-east-1.elb.amazonaws.com
# 44.207.91.12
# 3.221.18.240
# 52.70.133.5      ← none of these match the partner's list
```

ALB node addresses also appear as network interfaces with description `ELB app/rb-public-alb/…`
in `aws ec2 describe-network-interfaces`, and you can watch them change over days.

**Recover.** Give the partner the current addresses as a stopgap only — they will change again.

**Prevent.** If anyone needs fixed addresses, put something with fixed addresses in front:

- **An NLB with Elastic IPs, with the ALB registered as its target** (target type `alb`). The
  partner sees three addresses that never change; your ALB still does the HTTP work. Cost: a second
  hop and a second bill. Health checks from the NLB to the ALB check only that the ALB answers,
  not that your service is healthy (`L-08`).
- **AWS Global Accelerator in front of the ALB**: two static anycast IPs, global, with fast
  failover between Regions (doc 09).
- Or, as Riverbend did for sellers, **an NLB doing the TLS termination directly** if you do not need
  request routing on that path.

### L-02 · gRPC and long-lived streams behind an NLB pin load per connection

**What you see.** After scaling `inventory-rpc` from 6 to 12 pods, the old 6 are still at 85% CPU
and the new 6 sit near idle. Request latency does not improve.

**Mechanism.** gRPC clients open one HTTP/2 connection and send every request on it, for hours.
An NLB balanced those connections once, when they were opened, to the 6 pods that existed then.
Adding targets changes where *new* flows go; it never moves an existing flow. With 40 calling pods
each holding one connection, the 6 original pods hold all 40 connections and the new 6 hold none.

**Confirm it.** On the targets, count established connections per pod — they will be uneven in a way
that matches pod age:

```bash
kubectl -n inventory exec inventory-rpc-7c9f-abcde -- ss -tn state established '( sport = :8443 )' | wc -l
```

**Recover.** Restart the client pods (or the old server pods) so connections are re-established
across all 12. This is a reconnect storm in miniature; do it gradually.

**Prevent.** Use a layer that balances *requests*: an ALB with a gRPC target group (doc 03), a
mesh, or client-side balancing. If you must stay on an NLB, cap connection lifetime on the server
(gRPC `MAX_CONNECTION_AGE`, for example 5 minutes with a grace period) so connections end and
re-balance continuously. Doc 04 (`N-04`) and doc 07 (`C-04`) cover the general long-lived-connection
problem.

### L-03 · One shared ALB becomes a cross-team blast radius and hits the rules quota

**What you see.** A team trying to launch a new service cannot add a listener rule: `TooManyRules`.
Separately, last month an engineer on one team changed a rule priority and broke routing for three
other teams' services.

**Mechanism.** The shared ALB has accumulated rules from every team that ever needed a path. Rules
are evaluated in priority order and the first match wins, so rules interact: a broad rule at a lower
priority number captures traffic meant for a narrower rule below it (`A-04`). And the 100-rule
quota applies to the whole load balancer, not per team.

**Confirm it.**

```bash
aws elbv2 describe-rules --listener-arn "$LISTENER_ARN" \
  --query 'length(Rules[?!IsDefault])'
# 64
```

**Recover.** Raise the quota if a launch is blocked — it is adjustable — but treat that as buying
time.

**Prevent.** Split by domain (storefront, checkout, search, accounts), route between them at
CloudFront with path-based cache behaviours, and give each domain's owning team its ALB. Inside each
ALB, require a naming and priority convention (for example, priority bands of 100 per team) and
review rule changes with a `describe-rules` diff in the pull request.

### L-04 · A load balancer used where service discovery would do

**What you see.** `checkout-api` calls `pricing-api` through an internal ALB. p50 latency of the call
is 4 ms of which about 1.5 ms is the extra hop; the internal ALB has a few hundred dollars a month of
LCU charges; and in a recent incident the internal ALB's health checks marked `pricing-api`
unhealthy while Kubernetes considered it fine, so two health systems disagreed (`H-05`).

**Mechanism.** The internal ALB was added years ago when services ran on EC2 and needed a stable
name. Now both ends are pods in the same cluster. The ALB adds a hop that often crosses an AZ boundary
twice (caller → ALB node in another zone → target in a third zone), a separate health model, and a
dependency on the ALB's own scaling.

**Confirm it.** Look at where calls go: ALB access logs show `client:port` as pod IPs from inside
the cluster. Any internal ALB whose clients are all your own pods is a candidate.

**Recover.** Nothing urgent; this is a design debt, not an outage.

**Prevent.** For east-west calls inside a cluster use a Kubernetes Service (with topology-aware
routing to prefer the same zone); across clusters or accounts consider VPC Lattice or a mesh. Keep
internal ALBs for cases with a genuine L7 need — for example path routing across many backends, or
callers that cannot do service discovery.

### L-05 · The scheme cannot be changed after creation

**What you see.** You need to make an internal ALB internet-facing (or the reverse) and discover
there is no setting to change it. Terraform plans a destroy-and-create.

**Mechanism.** An ELB's **scheme** — `internet-facing` (nodes get public addresses, DNS resolves
publicly) or `internal` (private addresses only) — is fixed at creation. Changing it means a new load
balancer with a new DNS name, new addresses and new everything that references it.

**Confirm it.** `aws elbv2 describe-load-balancers --names rb-orders-internal --query
'LoadBalancers[0].Scheme'`.

**Recover.** Create the new load balancer alongside, register the same target groups (a target
group can be attached to more than one load balancer), shift DNS with weighted records, then
delete the old one.

**Prevent.** Decide scheme deliberately at creation, and never put a load balancer's DNS name
directly into clients — always a Route 53 record you own (`api.riverbend.com` as an alias), so a
replacement is a record change.

### L-06 · An NLB in front of HTTP services hides every request-level signal

**What you see.** An HTTP service behind an NLB has an outage in which 30% of requests return 500.
The NLB dashboard shows healthy targets, steady flow counts and zero resets. Nothing alerts until
customers complain.

**Mechanism.** The NLB never parsed HTTP, so it has no status codes, no per-request latency and no
request count. A target returning 500 for every request looks identical, at L4, to a target
returning 200. Its health check, if TCP, only proves the port accepts connections (`N-08` in doc 04).

**Confirm it.** Compare the NLB's CloudWatch metric list (flows, bytes, resets) with the ALB's
(`HTTPCode_Target_5XX_Count`, `TargetResponseTime`). The HTTP-level ones simply do not exist.

**Recover.** Use application metrics and logs for triage.

**Prevent.** Put HTTP traffic behind an ALB unless a specific requirement forces an NLB, and when one
does (static IPs, PrivateLink, extreme connection rates), make the service emit its own request
metrics and use an HTTP health check on the NLB target group, not TCP.

### L-07 · Staying on the Classic Load Balancer

**What you see.** A legacy service on a CLB needs a second hostname with its own certificate, or
host-based routing, or HTTP/2 to the backend, and the CLB cannot do it. Engineers propose a second
CLB per hostname.

**Mechanism.** The CLB lacks SNI, target groups, rules and modern protocol support. Every workaround
adds load balancers and DNS records. Its metrics also differ (`SurgeQueueLength`,
`SpilloverCount`), so runbooks written for it do not transfer.

**Confirm it.** `aws elb describe-load-balancers` (note: `elb`, not `elbv2`) lists CLBs.

**Recover.** Use the console migration wizard to create an equivalent ALB or NLB, register the same
instances, compare behaviour in parallel, and shift a Route 53 weighted record gradually.

**Prevent.** Have a standing rule that no new CLBs are created (an SCP or a policy check in CI can
deny `elasticloadbalancing:CreateLoadBalancer` on the classic API).

### L-08 · Chaining load balancers doubles the health semantics

**What you see.** You put an NLB in front of an ALB for static IPs (`L-01`). During an incident the
ALB's targets are all unhealthy and it is failing open, returning 502s — but the NLB still considers
its one target (the ALB) healthy and sends everything to it.

**Mechanism.** The NLB's health check against an ALB target checks the ALB's listener, not your
service. Two layers each have their own idea of healthy, their own timeouts, and their own failure
modes. The outer layer cannot see through the inner one.

**Confirm it.** `aws elbv2 describe-target-health` on the NLB's target group shows the ALB as
`healthy` while the ALB's own target groups show `unhealthy`.

**Recover.** Treat the inner ALB's health as the truth during triage.

**Prevent.** Prefer one layer when you can (Global Accelerator in front of the ALB keeps the ALB's
own health signal in charge, and Global Accelerator can route on ALB endpoint health). If you chain,
set the NLB health check path to something on the ALB that reflects backend health — for example a
listener rule that forwards `/healthz` to your real service — and document which layer owns failover.

## What to take away

1. The four ELB products are built differently, and their behaviours follow from the build: the ALB
   is a DNS-published fleet of proxies, the NLB is a network function with one fixed IP per zone,
   the GWLB is a route-table insertion for appliances, and the CLB is legacy.
2. Ask "which connection does the client actually have, and with whom?" The ALB always terminates
   TCP and opens its own pooled connections to targets; an NLB TCP listener passes the client's
   flow through unchanged.
3. ALB addresses change and its scaling is visible to clients through DNS; never hand out ALB IPs,
   and never assume it absorbs a hundredfold step in seconds.
4. An ALB balances requests; an NLB balances flows. Long-lived connections (gRPC, WebSocket, pooled
   partner connections) only spread evenly if a layer balances per request or connections are made
   to end.
5. Choose per traffic path, driven by three questions: does anything need to read HTTP, does anything
   need fixed IPs, should an appliance see the traffic. Riverbend uses an ALB, an NLB, PrivateLink,
   a GWLB and no ELB at all on its five paths.
6. Inside your own system, a central load balancer is often a hop you do not need; Kubernetes
   Services, client-side balancing, a mesh or VPC Lattice usually serve east-west traffic better.
7. Quotas — rules, target groups and particularly targets per ALB — are architecture inputs. A
   shared ALB couples every team's scaling and changes; splitting by domain usually costs a little
   in fixed charges and saves on rule evaluations.
