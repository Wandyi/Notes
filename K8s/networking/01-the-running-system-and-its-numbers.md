# The Running System and Its Numbers

Every later doc in this primer leans on a small set of numbers: how many requests per second reach
a cluster, how many pods and nodes it runs, how many pod addresses a subnet holds, how many DNS
queries one application lookup turns into, what cross-zone traffic costs per month, and how much
load a cluster must absorb when its sibling fails. This doc derives every one of them, in small
visible steps, from one concrete company. When doc 03 says "recall the 510 prefixes per zone", it
means an arithmetic step on this page, and you should be able to come back here and redo it with
your own figures.

The reason for a running system is simple. "Pods sometimes cannot get an IP address" teaches you
nothing. "During failover `use1-prod-b` doubles from 150 to 300 nodes, 45% of the new nodes land in
one zone, each node reserves 80 addresses, and that zone's subnet holds 510 prefixes of 16 — so
the 103rd node in that zone starts with no addresses at all" tells you exactly where to look, what
to monitor, and what to change.

---

## Copperline — the company every example comes from

**Copperline** is a quick-commerce company: customers order groceries and pharmacy items in an app,
and a courier delivers them from one of Copperline's **640 small warehouses** ("dark stores") within
about 20 minutes. It operates in the United States (470 dark stores) and in the European Union
(170 dark stores), with about **6.8 million monthly active customers**.

Copperline is a good teacher for multi-cluster Kubernetes networking because it has, for real
business reasons, every kind of cross-cluster traffic:

1. **Two identical clusters in one region**, splitting US traffic, so that a bad upgrade or a broken
   control plane takes out half of the US instead of all of it. Traffic between them is normally
   zero and suddenly enormous during failover.
2. **A separate region for the EU**, because European customers' personal data must be stored and
   processed in the EU (data residency under GDPR). Some traffic may cross regions; some must never.
3. **A separate, locked-down cluster for payments**, because everything that touches card payments
   falls under the PCI DSS security standard, and the fewer machines in scope, the cheaper and
   safer the audit. Every order in every region calls into it.

Copperline runs about **210 microservices** written by about 40 teams, on Amazon EKS (Kubernetes
1.34), with an Istio service mesh across all clusters.

---

## The four clusters

| Cluster | Region | What it runs | Node network (VPC) | Pod network | Peak nodes | Peak pods |
|---|---|---|---|---|---|---|
| `use1-prod-a` | us-east-1 | all 210 services, half of US traffic | `10.10.0.0/16` | `100.64.0.0/16` | 150 | 9,600 |
| `use1-prod-b` | us-east-1 | all 210 services, the other half | `10.20.0.0/16` | `100.64.0.0/16` | 150 | 9,600 |
| `euw1-prod-a` | eu-west-1 | all 210 services, all EU traffic | `10.30.0.0/16` | `100.64.0.0/16` | 100 | 6,400 |
| `use1-pci` | us-east-1 | `payments-api`, `card-vault`, `ledger-svc`, `risk-score` | `10.40.0.0/16` | `100.64.0.0/16` | 24 | 900 |

Read the last two network columns carefully, because doc 09 is built on them:

- **Node addresses are unique per cluster.** Each cluster's VPC has its own `/16` from the `10.x`
  range, so a node in `use1-prod-a` (`10.10.x.x`) can be routed to from a node in `use1-pci`
  (`10.40.x.x`).
- **Pod addresses are the same range in every cluster.** All four use `100.64.0.0/16` — a range
  reserved for carrier-grade NAT that is never routed on the internet — as a *secondary* VPC range
  dedicated to pods. Copperline chose this so that pod addresses would never run short and never
  have to be coordinated between teams that build clusters. The cost is that a pod address means
  nothing outside its own cluster: `100.64.37.12` exists in all four. Pods in different clusters
  therefore cannot talk to each other directly; they go through **east-west gateways**, which sit
  on node addresses. Doc 09 explains the trade-off; doc 11 explains the gateways.

### The dataplane in each cluster

| | `use1-prod-a`, `use1-prod-b`, `euw1-prod-a` | `use1-pci` |
|---|---|---|
| CNI plugin | AWS VPC CNI, prefix delegation, custom networking (pods on `100.64` subnets) | Cilium in ENI mode |
| Service translation | kube-proxy, iptables mode | Cilium eBPF (kube-proxy replaced) |
| NetworkPolicy | Calico, policy-only mode | Cilium |
| Flow visibility | VPC Flow Logs, Calico flow logs | Hubble |
| Node type | `m6i.4xlarge`: 16 vCPU, 64 GiB | `m6i.2xlarge`: 8 vCPU, 32 GiB |
| Max pods per node | 110 | 58 |

The payments cluster is newer and was built with Cilium because the security team wanted
identity-based policy and per-flow logs (Hubble) for the PCI audit. The other three were built
earlier and have not been migrated. So Copperline runs **two different dataplanes**, and a
debugging command that works in one cluster often does not exist in the other — a theme in doc 14.

### The mesh

All four clusters run **Istio 1.28** as one mesh, in the configuration Istio calls
**multi-primary, multi-network**:

- **Multi-primary**: each cluster has its own control plane (`istiod`, three replicas, one per
  zone). Each istiod watches its own cluster's API server *and* the API servers of the other three,
  using credentials stored as "remote secrets". So every istiod knows about every endpoint in the
  mesh.
- **Multi-network**: Istio is told that the four clusters are on four different networks
  (`net-use1-prod-a`, `net-use1-prod-b`, `net-euw1-prod-a`, `net-use1-pci`), because pod
  addresses overlap. When a sidecar sends a request to an endpoint on another network, it sends it
  to that network's **east-west gateway** instead of to the pod address.
- **One trust domain**, `copperline.internal`. A single offline **root certificate authority** (in
  AWS Private CA) signs one **intermediate CA** per cluster; each istiod uses its intermediate to
  sign workload certificates that last **24 hours**. Because all four chain to the same root, a
  sidecar in any cluster accepts a certificate from any other. Doc 11 covers what happens when
  this chain is rotated.
- **Sidecars**, not ambient mode. Every application pod has an Envoy sidecar.
- **DNS proxying is on**: the sidecar answers DNS queries for mesh service names itself, so a
  name like `payments-api.payments.svc.cluster.local` resolves in `euw1-prod-a` even though no
  Service of that name exists there. Doc 10 explains why, and what breaks for pods without a
  sidecar.

### How the clusters are connected

```mermaid
flowchart LR
    subgraph USE1["us-east-1"]
        A["use1-prod-a\nnodes 10.10/16"]
        B["use1-prod-b\nnodes 10.20/16"]
        P["use1-pci\nnodes 10.40/16"]
        TGW1["Transit Gateway\nus-east-1"]
        A --- TGW1
        B --- TGW1
        P --- TGW1
    end
    subgraph EUW1["eu-west-1"]
        E["euw1-prod-a\nnodes 10.30/16"]
        TGW2["Transit Gateway\neu-west-1"]
        E --- TGW2
    end
    TGW1 ===|"inter-region peering\n76 ms round trip"| TGW2
```

Each VPC attaches to its region's **Transit Gateway** (an AWS-managed router that connects VPCs);
the two Transit Gateways are peered across regions. Route tables carry only the `10.x` node ranges
between VPCs — the `100.64` pod range is never routed between them, because it would be ambiguous.

Each cluster exposes its **east-west gateway** (`istio-eastwestgateway`, four pods in each general
cluster and three in `use1-pci`) through an **internal Network Load Balancer** on port **15443**,
the port Istio uses for cross-network mesh traffic. A sidecar in `euw1-prod-a` that wants to reach
`payments-api` connects, through the Transit Gateways, to the NLB in front of `use1-pci`'s
east-west gateway.

---

## The front door: how customer traffic arrives

### Request rates, built from their sources

Customer traffic arrives at `api.copperline.example`. At the US evening peak (23:00 UTC, 18:00 on
the US east coast):

```
Customer app:   1,080,000 active sessions × 0.02 requests/s each  = 21,600 requests/s
Courier app:       26,000 couriers on shift × 0.15 requests/s     =  3,900 requests/s
Store tablets:      3,000 tablets × 0.5 requests/s                =  1,500 requests/s
                                                                     ──────
US peak                                                              27,000 requests/s
```

A courier's app is far chattier per person than a customer's because it reports location and
polls for new jobs every few seconds. Hold on to that 3,900 requests per second — it drives
`eta-svc`'s calls to an external routing partner, which matters in doc 07.

The EU peak (18:00 UTC) is **9,000 requests/s**, built the same way from a smaller population.
Because the two peaks are five hours apart, **no cluster sees both peaks at once**, and capacity
is planned per region.

### How traffic is steered to a cluster

```mermaid
flowchart TB
    C["Customer, courier\nand store apps"] --> R53["Route 53:\napi.copperline.example"]
    R53 -->|"geolocation: EU countries"| EALB["euw1-prod-a ALB"]
    R53 -->|"default: everyone else"| W["weighted record set"]
    W -->|"50%"| AALB["use1-prod-a ALB"]
    W -->|"50%"| BALB["use1-prod-b ALB"]
    AALB --> AGW["istio-ingressgateway\n24 pods"]
    BALB --> BGW["istio-ingressgateway\n24 pods"]
    EALB --> EGW["istio-ingressgateway\n16 pods"]
    AGW --> ASVC["services in use1-prod-a"]
    BGW --> BSVC["services in use1-prod-b"]
    EGW --> ESVC["services in euw1-prod-a"]
```

- **Route 53 geolocation routing** sends requests from EU countries to `euw1-prod-a`. This is the
  first line of data residency: an EU customer's request starts in the EU. (Geolocation, not
  latency-based routing, because a customer in Lisbon might be closer to a US region on some days,
  and that must not matter.)
- Everyone else gets a **weighted** record set that splits **50/50** between the two US clusters'
  load balancers. Each record has a **Route 53 health check** every **10 seconds** that needs
  **3 failures** to mark it unhealthy, and the records have a **60-second TTL**.
- Each cluster has an **internet-facing Application Load Balancer**, created by the AWS Load
  Balancer Controller, with **IP targets** — the ALB sends traffic straight to the
  `istio-ingressgateway` pods' addresses, not to nodes. (This works because the `100.64` pod range
  is a secondary range of the cluster's own VPC, so the ALB, inside the same VPC, can route to it.
  Nothing outside that VPC can.)
- The **Istio ingress gateway** (24 pods in each US cluster, 16 in EU) routes by host and path to
  the services.

So at the US peak, each US cluster's front door receives:

```
Per US cluster:   27,000 requests/s × 50%                          = 13,500 requests/s
EU cluster:                                                           9,000 requests/s
```

### Inside the cluster: the fan-out

One request at the front door is not one request inside. Copperline's tracing shows that each
edge request causes on average **6.5 internal service-to-service calls** (a "load the store page"
request calls catalog, pricing, inventory, promotions, recommendations and ETA; a "place order"
request calls more). So:

```
Internal calls per US cluster:   13,500 × 6.5                       = 87,750 calls/s
Internal calls in EU:             9,000 × 6.5                       = 58,500 calls/s
```

Every one of those 87,750 calls per second passes through two Envoy sidecars (the caller's and the
callee's), one set of kube-proxy rules, and usually one node-to-node network hop.

**How many are in flight at once?** Little's Law says that the average number of things inside a
system equals the rate at which they arrive times how long each stays. The mean internal call takes
**12 ms** from the caller's sidecar to the response:

```
Internal calls in flight, per US cluster:   87,750/s × 0.012 s      ≈ 1,053 calls
```

About a thousand calls are in the air at any moment. That number matters when something slows
down: if the mean call time doubles to 24 ms, in-flight calls double to about 2,100, and every
connection pool and concurrency limit sized for a thousand is suddenly half as big as it needs to
be.

---

## Pods, nodes and addresses

### How big each general cluster is

At the US peak, each US cluster runs about **9,600 pods** that need a pod address (application pods
plus the few system pods that are not on the host network). They run on **150 `m6i.4xlarge`
nodes**:

```
Pods per node, average:   9,600 ÷ 150                                = 64 pods
```

The configured maximum is 110 pods per node, so the scheduler is not the limit — CPU and memory
requests are. Of the 9,600 pods, about **9,000** are ready endpoints behind one of the cluster's
**268 Services** (some services have a headless Service as well as a normal one; a few have canary
Services).

`euw1-prod-a` carries two-thirds of a US cluster's load, and runs two-thirds of its size:

```
EU nodes:   150 × (9,000 ÷ 13,500)                                   = 100 nodes
EU pods:    100 × 64                                                 = 6,400 pods
```

### The pod address plan, and where it runs out

This is the most important derivation in the doc, because doc 03, doc 12 and case study `CS-1`
all depend on it.

Copperline's general clusters use the AWS VPC CNI with two features turned on:

- **Custom networking**: pods get addresses from dedicated pod subnets in the `100.64.0.0/16`
  range, not from the node subnets.
- **Prefix delegation**: instead of attaching pod addresses to a node one at a time, the CNI
  attaches whole **/28 prefixes** — blocks of 16 consecutive addresses — to the node's network
  interfaces, and hands out addresses from those blocks. This is much faster and lets a node hold
  many more pods. The cost is that addresses are now reserved in blocks of 16.

Each cluster has **one pod subnet per Availability Zone**, each a **/19**:

```
Addresses in a /19:                   2^(32 − 19)                     = 8,192
/28 prefixes in a /19:                8,192 ÷ 16                      = 512
```

AWS reserves the first four addresses and the last address of every subnet. A /28 prefix must be
entirely free to be handed out, so the first prefix (which contains the four reserved addresses at
the start) and the last prefix (which contains the reserved address at the end) can never be used:

```
Usable /28 prefixes per zone:         512 − 2                         = 510
Usable pod addresses per zone:        510 × 16                        = 8,160
```

Now, how many prefixes does one node hold? A node with 64 pods needs 64 addresses, which is exactly
4 prefixes. But the CNI also keeps a **warm** spare so that the next pod to start does not have to
wait for an AWS API call. Copperline uses `WARM_PREFIX_TARGET=1`: one spare prefix per node, always.

```
Prefixes per node:                    ⌈64 ÷ 16⌉ + 1 warm              = 5
Addresses reserved per node:          5 × 16                          = 80
```

So a node with 64 running pods takes 80 addresses out of its zone's subnet. With the 150 nodes
spread evenly across three zones:

```
Nodes per zone, normal peak:          150 ÷ 3                         = 50
Prefixes used per zone:               50 × 5                          = 250 of 510   (49%)
```

At normal peak, each zone's pod subnet is half full. That looks comfortable. Now apply the event
the subnets were never tested against: **`use1-prod-a` fails, and `use1-prod-b` must carry all of
the US.** Its pods double (doc 12 derives how fast), so its nodes double from 150 to 300:

```
Nodes per zone, if spread evenly:     300 ÷ 3                         = 100
Prefixes per zone:                    100 × 5                         = 500 of 510   (98%)
```

Even a perfectly even spread leaves 10 spare prefixes per zone — two nodes' worth. And the spread
is not even. Copperline's node autoscaler (Karpenter) places each new node wherever the cheapest
suitable capacity is available at that moment, and during a game day in 2026 it placed **45%** of
the new nodes in one zone, `use1-az4`, because spot capacity there was cheapest:

```
Nodes in use1-az4:                    300 × 45%                       = 135
Prefixes they would need:             135 × 5                         = 675
Prefixes available in that zone:                                        510
Nodes that zone can serve:            510 ÷ 5                         = 102
Nodes in use1-az4 with no addresses:  135 − 102                       = 33
```

Thirty-three nodes start, join the cluster, are reported `Ready`, and receive pods from the
scheduler — and every one of those pods sits in `ContainerCreating` with a "failed to assign an IP
address" error, because their node cannot get a single prefix. At 64 pods per node that is about
**2,100 pods** that cannot start, during a failover, while the other two zones' subnets have
hundreds of free prefixes. This is scenario `P-01` in doc 03 and the opening of case study `CS-1`.

The `use1-pci` cluster uses Cilium's own ENI IP management, with 900 pods on 24 nodes; its pod
subnets are less than a quarter full and it never doubles, so it is not part of this story.

---

## Services, rules and connection tracking

### How many kube-proxy rules a US cluster carries

In iptables mode, kube-proxy writes a small chain of rules per Service and a few rules per
endpoint. Roughly: one jump rule per endpoint in the Service's chain, plus two rules in each
endpoint's own chain (one to mark packets for source NAT if needed, one to rewrite the destination),
plus a handful per Service.

```
Per-endpoint rules:   9,000 endpoints × 3                            ≈ 27,000
Per-Service rules:      268 Services × about 4                       ≈  1,100
                                                                       ──────
Rules in the nat table on every node                                 ≈ 28,000
```

Every one of the 150 nodes holds all 28,000, because any pod on any node might call any Service.
Copperline's measured `kubeproxy_sync_proxy_rules_duration_seconds` — how long kube-proxy takes to
apply a change — has a 99th percentile of **1.1 seconds** at this size. Doc 04 explains why that
number grows with the number of endpoints, and what it means for requests sent to a pod that has
just been deleted.

### The connection-tracking table

Every connection through a node's netfilter gets a **conntrack** entry, held in a fixed-size kernel
table. kube-proxy sets the table's size from the number of CPUs, using a default of 32,768 entries
per CPU with a floor of 131,072:

```
conntrack maximum, m6i.4xlarge:       max(32,768 × 16, 131,072)       = 524,288 entries
conntrack maximum, m6i.2xlarge (pci): Cilium manages its own tables; see doc 02
```

The busiest general nodes measured about **140,000 entries** at peak — 27% of the table. Doc 02
shows the kinds of change (a client that stops reusing connections; a burst of short-lived DNS
flows) that fill the rest in minutes, and what a node does when the table is full: it drops new
connections silently.

---

## DNS: how one lookup becomes many queries

Every pod's `/etc/resolv.conf` is written by the kubelet. For a pod in the `checkout` namespace on
a US cluster it says (in `euw1-prod-a` the last search suffix is `eu-west-1.compute.internal`
instead of `ec2.internal`; everything else is the same):

```
search checkout.svc.cluster.local svc.cluster.local cluster.local ec2.internal
nameserver 172.20.0.10
options ndots:5
```

`ndots:5` means: **if a name has fewer than five dots, try it with each search suffix first, and
only then try it as written.** The C library also asks for an IPv4 address (an `A` query) and an
IPv6 address (an `AAAA` query) for each name, in parallel. Doc 05 explains why Kubernetes chose
these defaults. Here is what they cost.

Copperline's application pods in one US cluster perform about **4,100 name lookups per second** at
peak (most HTTP clients pool connections, so a lookup happens when a pool opens a new connection or
a cached answer expires — not on every request). They fall into two groups:

**60% are short in-cluster names** such as `inventory-svc.inventory` (one dot). The resolver tries
`inventory-svc.inventory.checkout.svc.cluster.local` first, which does not exist, then
`inventory-svc.inventory.svc.cluster.local`, which does:

```
Names tried:         2       Queries (A + AAAA each):   2 × 2 = 4       Wasted:   2
```

**40% are external names** such as `sqs.us-east-1.amazonaws.com` (three dots) or
`api.partner-maps.example` (two dots). All four search suffixes are tried and fail before the name
is tried as written:

```
Names tried:         5       Queries:                   5 × 2 = 10      Wasted:   8
```

Put together:

```
Queries per lookup, average:   0.6 × 4 + 0.4 × 10                     = 6.4
CoreDNS queries per second:    4,100 × 6.4                            ≈ 26,240 /s
Wasted (NXDOMAIN) queries:     4,100 × (0.6 × 2 + 0.4 × 8) ÷ 26,240   ≈ 69%
```

More than two-thirds of all DNS traffic in the cluster asks for names that do not exist. Each US
cluster runs **6 CoreDNS replicas**, so each handles about 4,400 queries per second.

**The upstream limit.** CoreDNS answers `cluster.local` names itself, but forwards everything else
— including the doomed `…ec2.internal` attempts — to the VPC's resolver. AWS allows each network
interface to send at most **1,024 packets per second** to that resolver. Each external lookup sends
four queries upstream (`A` and `AAAA` for the `ec2.internal` attempt and for the real name):

```
Upstream queries, no cache:      4,100 × 40% × 4                      = 6,560 /s
With CoreDNS's cache (85% hits):  6,560 × 15%                         ≈ 984 /s
Per CoreDNS pod (6 pods):         984 ÷ 6                             ≈ 164 /s     — fine
Per pod right after a restart,
  cache empty:                    6,560 ÷ 6                           ≈ 1,093 /s   — over 1,024
```

In steady state the limit is far away. Right after CoreDNS restarts with an empty cache, each pod
is over it, and the VPC resolver silently drops the excess. That is scenario `D-06` in doc 05.

---

## Cross-zone and cross-region traffic: what it costs

### Cross-zone traffic

AWS charges **$0.01 per GB in each direction** for traffic between Availability Zones — so
$0.02 for every gigabyte that crosses a zone boundary. Inside the same zone, traffic is free.

The mean internal call moves about **4 KB** (request plus response):

```
Internal bytes per US cluster:    87,750 calls/s × 4 KB               = 351 MB/s
```

If a caller picks any healthy endpoint at random, and endpoints are spread evenly over three zones,
**two-thirds** of calls land in a different zone from the caller:

```
Cross-zone bytes:                 351 MB/s × 2/3                      = 234 MB/s
Seconds in 30 days:               30 × 86,400                         = 2,592,000 s
Cross-zone GB per month:          234 MB/s × 2,592,000 s ÷ 1,000      ≈ 606,500 GB
Cost per US cluster per month:    606,500 GB × $0.02                  ≈ $12,130
```

For `euw1-prod-a` (58,500 calls/s → 234 MB/s → 156 MB/s cross-zone) the same arithmetic gives
about **$8,090** a month. Across the three general clusters:

```
$12,130 × 2 + $8,090                                                 ≈ $32,350 per month
                                                                     ≈ $388,000 per year
```

Copperline turned on Istio's **locality-aware load balancing** (prefer endpoints in the caller's own
zone; doc 12) in 2025, which cut cross-zone calls from 67% to about **8%**:

```
New monthly cost:    $32,350 × (8% ÷ 66.7%)                           ≈ $3,880 per month
Saving:              $32,350 − $3,880                                 ≈ $28,470 per month
```

The 8% that still cross zones are the calls whose local endpoints are busy or unhealthy — and doc 12
shows how that same setting, configured carelessly, can send a whole zone's traffic to one
overloaded pod.

### Cross-region traffic: the payments flow

Every order calls `payments-api` in `use1-pci`. US peak is **36 orders/s** and EU peak is **14
orders/s**. Each order makes **5 calls** to `payments-api` over its lifetime: 2 during checkout
(authorize the amount, then confirm the hold) and 3 later (capture on delivery, two status checks).
If a promotion ever made both regions peak together:

```
Calls into use1-pci:   (36 + 14) orders/s × 5                         = 250 calls/s
```

That is tiny next to 87,750. **Cross-region traffic matters for latency, not for cost.** At 6 KB per
call, the EU share (70 calls/s) is about 0.4 MB/s, a few dollars a day. But every one of the EU's
checkout calls crosses the Atlantic.

The measured round trip between `euw1-prod-a` and `use1-pci` is **76 ms**. An EU checkout makes its
two payment calls one after the other (the hold cannot be confirmed before it is authorized):

```
Warm connection (already open):
  2 calls × 1 round trip × 76 ms                                     = 152 ms

Cold connection (first call must open TCP, then TLS 1.3, then send):
  first call:  1 RTT TCP + 1 RTT TLS + 1 RTT request = 3 × 76 ms     = 228 ms
  second call: reuses the connection                 = 1 × 76 ms     =  76 ms
  total                                                              = 304 ms
```

A cold connection doubles the network cost of an EU checkout. Doc 11 shows the settings that keep
cross-region connections warm, and what makes them go cold — an idle timeout on the load balancer
in front of the east-west gateway is the usual culprit.

### Why EU calls US for payments at all

Card details never reach Copperline's servers: the payment processor's mobile SDK turns them into
a token on the customer's phone. The EU checkout sends `payments-api` only that token, an amount
and an order ID — no name, address or basket contents. Copperline's legal team approved this, and
building a second PCI cluster in the EU is on the roadmap but not done. This is a deliberate
exception, and doc 12's residency scenario (`R-04`) is about how easy it is to create an accidental
one.

---

## The east-west path and its packet size

Inside a VPC, AWS supports **jumbo frames**: packets up to **9,001 bytes**. Every Copperline node and
pod interface uses an MTU (maximum transmission unit — the largest packet an interface will send) of
9,001. Traffic that crosses a **Transit Gateway** can carry at most **8,500 bytes** per packet.

So a pod in `euw1-prod-a` whose interface allows 9,001-byte packets can send a packet that the path
to `use1-pci` cannot carry. Normally the sender learns the smaller limit through **Path MTU
Discovery** — a router that cannot forward a too-large packet sends back an ICMP "fragmentation
needed" message, and the sender shrinks its packets. When that message never arrives, small packets
get through and large ones vanish. Doc 03 explains the mechanism (`P-04`); doc 11 (`X-02`) and case
study `CS-2` show it at Copperline: checkouts with large baskets hung, and small ones did not.

---

## Failover: how much load moves, and how fast

### What a US cluster can absorb

Each US cluster's horizontal pod autoscalers target **60% CPU**. At 13,500 requests/s, the pods are
at 60%. If `use1-prod-a` fails and all US traffic arrives at `use1-prod-b`, its existing pods can
absorb, before CPU reaches 100%:

```
Instant capacity:     13,500 requests/s ÷ 0.60                       = 22,500 requests/s
Arriving:                                                              27,000 requests/s
Share it can serve:   22,500 ÷ 27,000                                ≈ 83%
Excess:               27,000 − 22,500                                = 4,500 requests/s
```

The excess lasts until autoscaling adds capacity. Copperline measured each step in a 2026 game day:

```
HPA notices the CPU rise and raises replica counts                     ≈ 60 s
Karpenter launches nodes, and they join the cluster                    ≈ 90 s
Images pulled, containers start, sidecars get certificates,
  readiness probes pass                                                ≈ 60 s
Ingress gateway pods registered with the ALB and passing
  its health checks (2 × 10 s)                                         ≈ 20 s
                                                                         ─────
Time to double capacity                                                ≈ 230 s, about 4 minutes
```

So a failover at peak means about four minutes during which roughly one request in six cannot be
served at normal latency — *if nothing else goes wrong*. Doc 12 is about the things that do: retries
that turn 4,500 excess requests per second into 13,500, and the pod-address exhaustion derived
above, which stops the doubling at 33 nodes short.

### How fast traffic moves

At the front door, Route 53 needs 3 failed health checks 10 seconds apart to mark `use1-prod-a`'s
record unhealthy, and resolvers may keep the old answer for the record's 60-second TTL:

```
Detection:            3 × 10 s                                       = 30 s
Plus cached answers:  up to 60 s
Most clients moved:   within about 90 s
```

Some clients — corporate resolvers, long-lived HTTP/2 connections in the mobile app — take longer,
which doc 12 discusses. Inside the mesh, failover is faster: Istio's outlier detection removes a
failing remote endpoint after **5 consecutive errors**, checked every **10 seconds**, so calls move
within seconds. The two mechanisms run independently, and doc 12 (`R-06`) shows them disagreeing.

### Where EU traffic may go

`euw1-prod-a` has no sibling in its region. Copperline's rule is:

- Services that process **personal data** (accounts, addresses, orders, delivery tracking) must
  **never** fail over to the US. If they are down in the EU, the EU is down.
- **Stateless services with no personal data** (`eta-svc`'s travel-time model, `catalog-read`'s
  product listings) **may** fail over to `use1-prod-a` or `use1-prod-b`.

Enforcing that rule is a mesh configuration problem, and getting it wrong is silent: nothing breaks,
the law does. Doc 12, scenario `R-04`.

---

## Egress to partners

Some services call the internet. The one that matters most is `eta-svc`, which asks an external
routing partner, `api.partner-maps.example`, for driving times. At the US peak each US cluster's
`eta-svc` makes **2,400 calls per second** to the partner, with a mean response time of **180 ms**.

Outbound internet traffic leaves through **NAT gateways** — one per zone, each with one Elastic IP
address. The partner allow-lists Copperline's NAT addresses. An AWS NAT gateway supports at most
**55,000 simultaneous connections to a single destination** (one destination IP address, port and
protocol) per NAT address. Little's Law again:

```
Partner calls in flight, per US cluster:   2,400/s × 0.18 s           = 432 connections
Per NAT gateway (3 zones):                 432 ÷ 3                    = 144
```

Far below 55,000. Doc 07 (`F-05`) shows the two conditions that close that gap — a partner whose
responses slow to 25 seconds, and a route table that quietly sends all three zones through one NAT
gateway.

---

## The reference table

Every number later docs reuse, in one place. If you change one, follow the right-hand column to see
what else moves.

| Quantity | Value | Derived from | Used in |
|---|---|---|---|
| Clusters | `use1-prod-a`, `use1-prod-b`, `euw1-prod-a`, `use1-pci` | — | everywhere |
| Node ranges | `10.10/16`, `10.20/16`, `10.30/16`, `10.40/16` | one per VPC | doc 09, doc 11 |
| Pod range | `100.64.0.0/16` in **every** cluster | secondary VPC range | doc 03, doc 09 |
| US peak / EU peak | **27,000** / **9,000** requests/s | 21,600 + 3,900 + 1,500 | everything below |
| Per US cluster | **13,500** requests/s | 50/50 weighted DNS | doc 06, doc 12 |
| Internal fan-out | **6.5** calls per edge request | traces | — |
| Internal calls | **87,750/s** per US cluster, **58,500/s** EU | 13,500 × 6.5 | doc 04, doc 08 |
| Internal calls in flight | **≈ 1,053** per US cluster | 87,750 × 12 ms | doc 08 |
| Nodes, pods | **150 nodes, 9,600 pods** per US cluster; 100 / 6,400 EU; 24 / 900 pci | 64 pods per node | doc 03 |
| Services, endpoints | **268** Services, **≈ 9,000** endpoints per US cluster | — | doc 04 |
| kube-proxy rules | **≈ 28,000** per node; sync p99 **1.1 s** | 9,000 × 3 + 268 × 4 | doc 04 |
| conntrack | max **524,288** per general node; busiest **140,000** | 32,768 × 16 | doc 02 |
| Pod subnet per zone | /19 → **510** usable /28 prefixes, **8,160** addresses | 512 − 2 | doc 03 |
| Addresses per node | **80** (5 prefixes) | ⌈64 ÷ 16⌉ + 1 warm | doc 03 |
| Prefix use, normal / failover | **49%** / **98%** per zone; skewed zone stops at **102** nodes, **33** short | 135 × 5 vs 510 | doc 03, doc 12, `CS-1` |
| DNS | **4,100** lookups/s → **26,240** queries/s, **69%** NXDOMAIN | ndots:5, A + AAAA | doc 05 |
| VPC resolver | **1,024** packets/s per interface; **1,093** per CoreDNS pod after restart | 6,560 ÷ 6 | doc 05 |
| Cross-zone cost | **$32,350/month** at random placement → **$3,880** with locality | 4 KB × 2/3 × $0.02/GB | doc 12 |
| Payments calls | **250/s** into `use1-pci` worst case; 5 per order | 50 orders/s × 5 | doc 11 |
| Cross-region RTT | **76 ms**; EU checkout **152 ms** warm, **304 ms** cold | 2 sequential calls | doc 11 |
| MTU | **9,001** in VPC, **8,500** across Transit Gateway | AWS limits | doc 03, doc 11 |
| Failover capacity | **22,500** of 27,000 requests/s (83%) for **≈ 4 minutes** | 13,500 ÷ 0.6 | doc 12 |
| Front-door failover | **30 s** detection + up to **60 s** TTL | 3 × 10 s | doc 12 |
| Mesh outlier detection | **5** consecutive errors, **10 s** interval | Istio settings | doc 08, doc 12 |
| Certificates | one root; one intermediate per cluster; workload certs **24 h** | Istio plug-in CA | doc 11 |
| Partner egress | **2,400** calls/s per US cluster, 180 ms → **432** in flight; NAT limit **55,000** per destination | Little's Law | doc 07 |

---

## The assumptions most likely to be wrong

Every derived number rests on a measured one. These are the measurements that, if wrong, move the
most conclusions:

1. **64 pods per node.** It comes from CPU and memory requests. If a team halves its pods' requests,
   nodes pack more pods, each node needs more prefixes, and the per-zone prefix arithmetic changes
   — possibly for the better, possibly into a fragmented mess (doc 03, `P-02`).
2. **The even spread of nodes over zones.** Every "÷ 3" above is a best case. Karpenter's 45% in one
   zone is the measured case; treat it as normal, not exceptional.
3. **The 85% CoreDNS cache hit ratio.** It falls to zero on every CoreDNS restart and is lower for
   names with short TTLs. Everything about the VPC resolver limit depends on it.
4. **The 12 ms mean internal call.** In-flight calls, connection-pool sizes and retry budgets all
   scale with it.
5. **"Failover happens rarely."** All of the most dangerous numbers on this page — 98% prefix use,
   83% instant capacity — appear only during failover. If Copperline never rehearses it, it will
   first meet these numbers during a real outage.

---

## What to take away

1. **Copperline has four clusters for three different reasons**: blast radius (two identical US
   clusters), data residency (an EU cluster), and compliance scope (a payments cluster). Each
   reason produces a different kind of cross-cluster traffic.
2. **Pod addresses overlap across clusters on purpose.** Only node addresses are routable between
   clusters, so all cross-cluster mesh traffic goes through east-west gateways.
3. **Addresses run out per zone, not per cluster.** A /19 per zone gives 510 usable prefixes; each
   node reserves 5. Failover doubles the nodes, and a 45% zone skew stops the doubling 33 nodes
   short.
4. **DNS defaults multiply queries by 6.4.** Most of Copperline's DNS traffic is for names that do
   not exist, and the VPC resolver's per-interface limit is crossed right after a CoreDNS restart.
5. **Cross-zone traffic costs real money** ($32,350 a month at random placement); cross-region
   traffic costs latency (152 ms warm, 304 ms cold, per EU checkout).
6. **Failover is when the numbers bite.** A US cluster can absorb 83% of the US load immediately and
   needs about four minutes to absorb the rest — if addresses, gateways and retries cooperate.
7. **These numbers are the contract for the rest of the primer.** When a later doc cites 510
   prefixes, 26,240 queries per second or 304 milliseconds, the arithmetic is here.

Next: [02-the-linux-networking-underneath.md](02-the-linux-networking-underneath.md), which opens up
the node and shows what a pod's network actually is: a namespace, a virtual cable, a routing table
and a set of netfilter rules.
