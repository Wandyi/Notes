# The Running Systems and Their Numbers

Every later doc in this primer leans on a small set of numbers: how many requests per second arrive,
how many connections are open, how long a dead backend keeps receiving traffic, how many keys move
when a cache node is added, what an Application Load Balancer costs per hour. This doc derives
every one of them, in small visible steps, from a single concrete company. When doc 07 says "recall
the 7,000 failed requests during detection", it means an arithmetic step on this page, and you
should be able to come back here and re-do it with your own figures.

The reason for a running system is simple. "A backend fails and some requests are lost" teaches you
nothing. "One of 120 `docs-api` pods dies, each pod receives 350 requests per second, and the health
check needs 20 seconds to notice, so 7,000 requests fail" teaches you where to spend effort — and it
tells you that halving the check interval saves 3,500 requests while adding passive detection saves
about 6,880 of them.

---

## Larkspur — the company every example comes from

**Larkspur** is a business-to-business document-workflow product: contracts, approvals, signatures,
and the audit trail around them. It has **9,000 customer organisations** and about **2.1 million
active users**. Two things make it a good teacher for load balancing:

1. **It is in the middle of moving from its own data centres to AWS.** Today it runs a classic

   self-operated stack — routers, a layer-4 balancing tier, a layer-7 proxy tier — in two data
    centres. Next year it runs Application and Network Load Balancers in AWS. So every concept can be
    shown twice: once where you can see every moving part, and once where AWS hides the moving parts
    and you have to reason about them from published behaviour.
2. **It has two very different kinds of traffic.** Short HTTP requests from browsers and customer

   integrations, and long-lived TCP connections from a desktop agent. These two shapes break load
    balancers in opposite ways, and most of the hard material in this primer is about that
    difference.

Larkspur has two public front doors:

| Front door | Protocol | Clients | Shape |
|---|---|---|---|
| `api.larkspur.example` | HTTPS — HTTP/1.1, HTTP/2, and gRPC for the SDK | browsers, mobile apps, customer integrations | many short requests |
| `sync.larkspur.example` | TCP with TLS, a custom framed protocol | **420,000 desktop agents** ("Larkspur Sync") | few, very long-lived connections |

The rest of this doc derives the numbers for each, then the backends behind them, then the two
places the load balancers live (the data centres today, AWS tomorrow).

---

## The HTTP front door: `api.larkspur.example`

### Peak request rate, built from its two sources

Requests come from two kinds of client, and they behave differently enough that they are worth
counting separately.

**Interactive users.** At the weekday peak — 15:00 UTC, when European afternoon overlaps American
morning — about **310,000 users** are active at once. An active user's browser or app issues on
average **0.12 requests per second** (a page load fans out into a burst of API calls, then the user
reads for a while). So:

```
Interactive:   310,000 users × 0.12 requests/s each          = 37,200 requests/s
```

**Customer integrations.** Customers' own systems call the API to push documents and pull status.
These add **22,800 requests/s** at the same hour. They are not spread evenly: the largest customer,
a logistics firm Larkspur's engineers call **Halvorsen**, sends **6,000 requests/s** from just
**three** outbound IP addresses (their corporate network address translators). Hold on to that
fact — three source IPs carrying 10% of all traffic is the reason doc 06 warns against balancing on
the client's IP address.

```
Interactive                                                   37,200 requests/s
Integrations                                                  22,800 requests/s
                                                              ──────
Peak                                                          60,000 requests/s
```

The **trough** is about **7,500 requests/s** at 04:00 UTC, and the **daily average** is about
**26,000 requests/s**. The peak-to-trough ratio is 60,000 ÷ 7,500 = **8 to 1**.

### Bytes per second

The mean request is about **0.8 KB** (headers plus a small JSON body) and the mean response about
**2.2 KB**. Large document uploads and downloads go directly to object storage through pre-signed
URLs, so they never pass through the load balancer — which is why the mean is small.

```
Bytes per request:   0.8 KB in + 2.2 KB out                   = 3.0 KB
Peak throughput:     60,000 requests/s × 3.0 KB               = 180 MB/s
In bits:             180 MB/s × 8                             = 1.44 Gbit/s
Per hour at peak:    180 MB/s × 3,600 s                       = 648,000 MB = 648 GB
```

1.44 Gbit/s is not a lot of bandwidth — a single modern server's network card does 25 Gbit/s.
Remember this when someone proposes a bigger load balancer to "handle the throughput". For Larkspur,
bandwidth is never the binding constraint; connections, handshakes, and health detection are.

### Requests in flight — Little's Law

**Little's Law** says that the average number of things inside a system equals the rate at which
they arrive multiplied by how long each one stays. It holds for any stable system — a queue at a
bank, packets in a router, requests in a server — and you will use it in almost every doc.

The mean time from "the load balancer receives a request" to "the load balancer finishes sending
the response" is about **45 ms** for Larkspur's API. So:

```
Requests in flight at peak:   60,000 requests/s × 0.045 s     = 2,700 requests
```

At any instant during the peak, about 2,700 requests are somewhere between the load balancer and a
backend. Every load-balancing algorithm in doc 05 is, at heart, a rule for deciding which backend
each of those 2,700 should be sitting on.

### Connections — a separate number from requests

A **connection** is a TCP session between two machines; a **request** is one HTTP exchange that
travels over a connection. One connection can carry thousands of requests in a row (that is HTTP
**keep-alive**), and with HTTP/2 it can carry many at once. So the number of connections and the
number of requests are different numbers, and a load balancer has a limit on each.

At peak, Larkspur's edge holds about **250,000 concurrent client connections**:

```
Browser and mobile sessions:   ~238,000 connections   (about 0.77 per active user: one HTTP/2
                                                        connection per open tab or app session,
                                                        less those that have idled out)
Integration clients:            ~12,000 connections   (HTTP/1.1 keep-alive pools)
                                ───────
Concurrent connections:         ~250,000
```

New connections arrive at **5,200 per second** at peak. Little's Law gives a sanity check on those
two measurements together: if 250,000 connections are open and 5,200 new ones arrive each second,
the average connection must live

```
Average connection lifetime:   250,000 ÷ 5,200 per s          ≈ 48 s
```

That is plausible: most browser connections are closed by an idle timeout of about a minute after
the user stops clicking. If the two measurements had implied a lifetime of 2 seconds or 2 hours,
one of them would be wrong, and you would go and find out which before building on either.

### TLS handshakes

Every new connection begins with a **TLS handshake**, the exchange in which client and server agree
on encryption keys. A *full* handshake requires the server to perform a public-key signature, which
costs real CPU. A *resumed* handshake reuses keys from an earlier session and is far cheaper
(doc 09 explains both). About **60%** of Larkspur's new connections resume, so:

```
New connections at peak                                        5,200 /s
Full handshakes:              5,200 × (1 − 0.60)            = 2,080 /s
Resumed handshakes:           5,200 × 0.60                  = 3,120 /s
```

Doc 09 turns 2,080 full handshakes per second into CPU cores, and shows ++*why the choice of
certificate key type moves that number by a factor of about twenty.*++

---

## The TCP front door: `sync.larkspur.example`

Larkspur Sync is a desktop agent that keeps a local folder in step with the user's documents. It
holds **one TLS connection open to Larkspur at all times**, sends a small heartbeat every
**30 seconds**, and receives a push notification whenever a document it cares about changes.

**420,000 agents** are installed and running at a typical weekday peak. Three properties of this
traffic matter:

- **Connections are long.** An agent reconnects only when the laptop sleeps, changes network, or
something on Larkspur's side closes the connection. On average each agent reconnects about once
every **4 hours**.
- **Customers allowlist Larkspur's IP addresses.** Many of the 9,000 customers run corporate
firewalls ++that only permit outbound connections to listed IP addresses++. That requirement — fixed,
published IP addresses that do not change — is what forces a Network Load Balancer on AWS
(doc 15), because an Application Load Balancer's addresses change as it scales.
- **Bytes per connection are tiny.** A heartbeat is about 200 bytes with TLS overhead; notifications
are a few hundred bytes. Averaged over the day, an agent moves about **150 bytes per second**.

```
New connections:      420,000 agents ÷ (4 h × 3,600 s/h)     = 420,000 ÷ 14,400 ≈ 29 /s
Heartbeats:           420,000 ÷ 30 s                         = 14,000 /s
Throughput:           420,000 × 150 B/s                      = 63 MB/s
Per hour:             63 MB/s × 3,600 s                      ≈ 227 GB
```

Compare the two front doors. The HTTP door has 5,200 new connections per second and each lives
48 seconds. The sync door has **29** new connections per second and each lives about **4 hours**.
Almost every difference between layer-4 and layer-7 load balancing in docs 03 and 04, and almost
every failure in doc 08, comes from that contrast.

---

## The backends

The API front door routes by URL path to four services. One more service sits behind them, and the
sync door has its own fleet.

```
/v1/documents/*, /v1/workflows/*   →  docs-api        42,000 req/s   (70%)
/v1/search/*                       →  search-svc       8,000 req/s   (13%)
/v1/preview/*                      →  preview-svc      6,000 req/s   (10%)
/v1/auth/*, everything else        →  auth-svc         4,000 req/s    (7%)
                                                       ──────
                                                       60,000 req/s
```

### `docs-api` — the main fleet

Load testing showed one `docs-api` pod serves **350 requests/s** while staying at 65% CPU, which
leaves room for a bad minute. The mean service time is **22 ms** and the 99th percentile is
**180 ms**.

```
Pods needed at peak:        42,000 req/s ÷ 350 req/s per pod   = 120 pods
Requests per pod at peak:                                        350 /s
Requests in flight per pod: 350 /s × 0.022 s                   ≈ 7.7
```

"350 requests per second per pod" is the number doc 07 uses for damage during health-check
detection, and doc 05 uses "7.7 in flight" to show why least-connections and round robin behave
almost identically for this fleet — but not for the next one.

### `render-svc` — the slow, uneven fleet

`render-svc` turns document pages into images and PDFs. It is not on the public load balancer; it
is called by `preview-svc` on a cache miss and by `docs-api` for exports. Its work is slow and
**heavy-tailed**: the median render takes **0.8 s**, the mean **1.5 s**, and the 99th percentile
**6.5 s**, because a 400-page scanned contract takes far longer than a one-page letter.

Each instance is a 16-vCPU machine running **16 render slots**, one render per slot. At peak it
receives **400 renders/s** (360 from preview cache misses, derived below, plus 40 exports).

```
Renders in flight at peak:   400 /s × 1.5 s                    = 600 renders
Slots needed at 100%:        600 ÷ 16                          = 37.5 instances
Slots needed at 70% target:  600 ÷ (16 × 0.70)                 = 53.6 → 54 instances
Maximum render rate, 54 instances fully busy:
                             54 × 16 slots ÷ 1.5 s             = 576 renders/s
```

So `render-svc` has headroom from 400 to 576 renders per second — a factor of 1.44. Keep that
number; doc 06 shows a cache change that sends it 792 renders per second, and doc 05 shows why
round-robin balancing fails on this fleet while least-outstanding-requests works.

### `preview-svc` and `preview-cache` — where hashing matters

`preview-svc` answers 6,000 requests/s for page thumbnails. It looks each one up in
`preview-cache`, a **12-node** in-memory cache, keyed by document, version and page. The hit
ratio is **94%**.

```
Cache lookups:          6,000 /s
Hits:                   6,000 × 0.94                          = 5,640 /s
Misses → render-svc:    6,000 × 0.06                          = 360 /s
```

Which of the 12 nodes holds a given key is decided by hashing the key — doc 06's subject. The
anchor numbers it derives are worth previewing because they are the most dramatic in the primer:

```
Add a 13th node with naive modulo hashing (hash mod N):
  keys that stay on the same node   ≈ 1/13 = 7.7%     →  92.3% move
  effective hit ratio right after   ≈ 0.94 × 0.077    ≈ 7.2%
  misses to render-svc              ≈ 6,000 × 0.928   ≈ 5,570 /s   → 9.7× the 576 maximum

Add a 13th node with consistent hashing:
  keys that move                    ≈ 1/13 = 7.7%
  effective hit ratio right after   ≈ 0.94 × 0.923    ≈ 86.8%
  misses to render-svc              ≈ 6,000 × 0.132   ≈ 792 /s     → 1.4× the 576 maximum
```

The second line is the surprise. Consistent hashing is the right answer, and it *still* overloads
`render-svc` if you add the node at the peak. Doc 06 explains why, and when to add nodes.

### `search-svc` and `auth-svc`

`search-svc` runs **40 pods** at 200 requests/s each. `auth-svc` validates session tokens for the
API and — importantly — for every Sync agent that reconnects. Its normal load is the 4,000
requests/s from the API plus 29 reconnections per second from Sync. Doc 08 shows a reconnect storm
that adds **6,364 requests/s** to it in two seconds.

### `sync-gw` — the connection-holding fleet

`sync-gw` terminates the agents' application protocol. Load testing showed that above about 22,000
connections per instance the 99th-percentile heartbeat acknowledgement crossed one second, so the
**rated ceiling is 20,000 connections per instance**.

The fleet must survive losing one of three Availability Zones (on AWS) or one of two power domains
(on premises) at peak. The AWS sizing:

```
Connections to absorb:            420,000
Instances needed, any zones:      420,000 ÷ 20,000             = 21
After losing 1 of 3 zones, the remaining 2 zones must hold 21:
  instances per zone:             ⌈21 ÷ 2⌉                     = 11
Total, 3 zones × 11:                                             33 instances
Normal connections per instance:  420,000 ÷ 33                 ≈ 12,727
```

Notice what this sizing assumes: that connections are spread evenly. A load balancer that spreads
*new* connections evenly does not keep *existing* connections even — a fact that doc 08 and doc 15
spend a lot of time on, because 12,727 per instance in theory became 19,800 on some instances in
practice.

---

## Where the load balancers live today: two data centres

Larkspur runs **two data centres**, `dc-east` and `dc-west`, active-active. A DNS-based global load
balancer sends each client to the nearer one (doc 11), so at peak each carries about half:

```
Per data centre at peak:
  requests                60,000 ÷ 2                           = 30,000 /s
  concurrent connections  250,000 ÷ 2                          = 125,000
  new connections         5,200 ÷ 2                            = 2,600 /s
  full TLS handshakes     2,080 ÷ 2                            = 1,040 /s
```

Inside each data centre the traffic passes through three tiers:

```mermaid
flowchart LR
    C["Clients"] --> R1["Edge router 1"]
    C --> R2["Edge router 2"]
    subgraph DC["One data centre"]
        R1 -->|"ECMP"| L1["L4 node 1"]
        R1 -->|"ECMP"| L2["L4 node 2"]
        R2 -->|"ECMP"| L3["L4 node 3"]
        R2 -->|"ECMP"| L4["L4 node 4"]
        L1 & L2 & L3 & L4 -->|"encapsulated packets"| P["12 HAProxy L7 nodes"]
        P --> B["docs-api, search-svc,\npreview-svc, auth-svc"]
    end
    P -.->|"responses go straight back\n(direct server return)"| C
```

- **Two edge routers** announce the public addresses and spread packets across the layer-4 tier
using **ECMP** (equal-cost multi-path routing — the router treats the four layer-4 nodes as four
equally good routes and hashes each flow onto one). Doc 10 covers ECMP.
- **Four layer-4 nodes** per data centre. Each one picks an HAProxy node for every new connection
using consistent hashing, remembers that choice in a connection table, and forwards the packets by
wrapping them in an outer IP header. Doc 03 covers how this works.
- **Twelve HAProxy nodes** per data centre terminate TLS, parse HTTP, and route by path to
backends. Their responses go **directly back to the client**, not back through the layer-4 nodes —
a technique called direct server return, also in doc 03.

The per-node load at peak:

```
Each L4 node:       30,000 req/s ÷ 4                            = 7,500 req/s
                    125,000 connections ÷ 4                     ≈ 31,250 tracked flows
                    inbound bytes only: 30,000 × 0.8 KB ÷ 4     = 6 MB/s
Each HAProxy node:  30,000 req/s ÷ 12                           = 2,500 req/s
                    125,000 connections ÷ 12                    ≈ 10,400 connections
                    2,600 new connections/s ÷ 12                ≈ 217 /s
                    1,040 full handshakes/s ÷ 12                ≈ 87 /s
```

The layer-4 nodes carry only **6 MB/s** each, because with direct server return the 2.2 KB
responses never pass through them. That is why four small machines can sit in front of twelve
larger ones: the layer-4 tier's job is cheap per packet, and it only sees the cheap direction.

Two facts about the data-centre stack are used repeatedly later:

- **HAProxy to backends used** `option httpclose` — one TCP connection per request — for years,
because an old backend leaked memory on long connections. Doc 02 derives the port exhaustion this
caused: 333 new connections per second from each HAProxy node to the `search-svc` virtual IP,
against a ceiling of about **470 per second**.
- **HAProxy used passive health detection.** It marks a backend down after a run of real request
errors, as well as on failed probes. Doc 07 shows this removes a dead backend in about a
third of a second instead of 20 seconds: each of the 12 HAProxy nodes detects on its own share of the
pod's traffic, so about **120 requests** fail in total instead of 7,000.

---

## Where the load balancers live next year: AWS

The migration target is **us-east-1** as the active region, serving all traffic, with **eu-west-1**
as a warm standby. The layout:

```mermaid
flowchart TB
    U["Browsers, apps,\nintegrations"] -->|"api.larkspur.example"| ALB["lk-api-alb\nApplication Load Balancer\n18 rules on :443"]
    A["420,000 Sync agents"] -->|"sync.larkspur.example\n3 static IPs"| NLB["lk-sync-nlb\nNetwork Load Balancer\nTLS listener :443"]
    ALB --> D["docs-api\n120 pods"]
    ALB --> S["search-svc\n40 pods"]
    ALB --> P["preview-svc"]
    ALB --> AU["auth-svc"]
    P --> PC["preview-cache\n12 nodes"]
    P -->|"misses"| RI["lk-render-int-alb\ninternal ALB"]
    D -->|"exports"| RI
    RI --> RS["render-svc\n54 instances"]
    NLB --> SG["sync-gw\n33 instances, 11 per zone"]
    SG -->|"token check on reconnect"| AU
```

Three load balancers, each chosen for a reason later docs derive:

| Load balancer | Type | Why this type |
|---|---|---|
| `lk-api-alb` | internet-facing Application Load Balancer | needs path routing, HTTP/2 and gRPC, per-request balancing |
| `lk-sync-nlb` | internet-facing Network Load Balancer, TLS listener, one Elastic IP per zone | customers allowlist fixed IPs; connections last hours |
| `lk-render-int-alb` | internal Application Load Balancer, **least outstanding requests** | `render-svc`'s heavy-tailed service times defeat round robin |

### What `lk-api-alb` costs — the four LCU dimensions

An Application Load Balancer is billed per hour for existing, plus per **LCU-hour** — Load Balancer
Capacity Unit. AWS measures four things every hour and charges for whichever one is largest. As of
late 2026 in us-east-1 (check current pricing before quoting these), one LCU is:

- **25 new connections per second**,
- **3,000 active connections** (per minute),
- **1 GB of processed bytes per hour** for EC2 and IP targets,
- **1,000 rule evaluations per second**, where the first 10 rules on a listener are free.

Price: **$0.0225 per load-balancer-hour** and **$0.008 per LCU-hour**.

At Larkspur's peak:

```
New connections:     5,200 /s ÷ 25                              = 208 LCU
Active connections:  250,000 ÷ 3,000                            ≈ 83 LCU
Processed bytes:     648 GB/h ÷ 1 GB                            = 648 LCU   ← largest
Rule evaluations:    60,000 req/s × (18 − 10 free) rules ÷ 1,000 = 480 LCU
                                                                  ───
Billed at peak:      648 LCU × $0.008                           ≈ $5.18 per hour
```

Over a month, both the bytes and the rule evaluations scale with the request rate, so bytes stay
the largest dimension all day. Using the daily average of 26,000 requests/s:

```
Average processed bytes:  26,000 × 3.0 KB × 3,600 s             ≈ 281 GB/h → 281 LCU
Monthly LCU charge:       281 × 730 h × $0.008                  ≈ $1,641
Fixed charge:             730 h × $0.0225                       ≈ $16
                                                                  ──────
lk-api-alb per month                                             ≈ $1,657
```

(Billing takes the largest dimension *each hour*, so this is an approximation built from an
average — close enough to make decisions with, and doc 14 shows how to compute it exactly from
CloudWatch.)

Compare **Riverbend**, the marketplace in
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md): its public ALB has 64
rules, so its largest dimension is *rule evaluations* — 972 LCU at peak. Larkspur's 18 rules keep
rule evaluations below bytes. The lesson is that you cannot know which dimension dominates without
computing all four; the ++dimension you are paying for is the one you can actually redu++ce.

### What `lk-sync-nlb` costs — the NLCU dimensions for TLS

A Network Load Balancer is billed per **NLCU-hour**, with dimensions that depend on the listener
protocol. For a **TLS** listener, one NLCU is **50 new connections per second**, **3,000 active
connections**, or **1 GB processed per hour**. For a plain **TCP** listener it is **800 new
connections per second**, **100,000 active connections**, or 1 GB per hour. Price: **$0.0225 per
hour** plus **$0.006 per NLCU-hour**.

```
                       TLS listener                    TCP listener (TLS on sync-gw)
New connections:       29 ÷ 50       ≈ 0.6 NLCU        29 ÷ 800        ≈ 0.04 NLCU
Active connections:    420,000 ÷ 3,000 = 140 NLCU      420,000 ÷ 100,000 = 4.2 NLCU
Processed bytes:       227 GB/h      = 227 NLCU  ←     227 GB/h        = 227 NLCU  ←
                                       ───                               ───
Billed:                227 NLCU × $0.006 ≈ $1.36/h      the same, $1.36/h
Per month:             ≈ $994 + $16 ≈ $1,010            ≈ $1,010
```

Terminating TLS on the NLB multiplies the active-connection dimension by 33 — and changes the bill
not at all, because bytes dominate either way. So the decision about where TLS terminates for Sync
is made on other grounds (certificate management, CPU on `sync-gw`, whether `sync-gw` needs the
client certificate), which doc 09 and doc 15 work through. Again: compute every dimension before
deciding what a choice costs.

### Zones and DNS

`lk-sync-nlb` has one Elastic IP in each of three Availability Zones, which AWS identifies by zone
ID as `use1-az1`, `use1-az2` and `use1-az4`. Clients reach it by resolving
`sync.larkspur.example`, which returns all three addresses. You might expect each zone to get a
third of the agents. Measured in the first pilot, they got:

```
use1-az1   46%
use1-az2   31%
use1-az4   23%
```

The skew comes from corporate DNS resolvers that cache one answer and hand it to every laptop in a
building, and from clients that always try the first address in the list. With cross-zone load
balancing **off** (the NLB default), the 11 `sync-gw` instances in `use1-az1` carry 46% of the
connections:

```
use1-az1 per instance:   420,000 × 0.46 ÷ 11                   ≈ 17,564 connections
rated ceiling:                                                    20,000
```

That is 88% of the ceiling in normal operation, with no room to absorb anything. Doc 15 works
through what that means for zone failure and for the cross-zone setting.

### Health-check timing

Health checks are doc 07's subject. The two configurations every later doc refers to:

```
ALB defaults:      every 30 s, 2 failures to remove, 5 successes to admit
                   removal  ≈ 2 × 30 s = up to 60 s (plus the probe timeout)
                   admission ≈ 5 × 30 s = 150 s

Larkspur tuned:    every 10 s, 5 s timeout, 2 failures to remove, 3 successes to admit
                   removal  ≈ 2 × 10 s = up to 20 s
                   admission ≈ 3 × 10 s = 30 s

Damage while one docs-api pod is dead but not yet removed:
                   350 req/s × 20 s                            = 7,000 failed requests
```

---

## The reference table

Every number later docs reuse, in one place. If you change one, follow the arrows in the right-hand
column to find what else moves.

| Quantity | Value | Derived from | Moves |
|---|---|---|---|
| API peak | **60,000 req/s** | 37,200 interactive + 22,800 integrations | everything below |
| API trough / average | 7,500 / 26,000 req/s | measured | monthly LCU |
| Halvorsen | 6,000 req/s from 3 source IPs | measured | doc 06 source-IP hashing |
| Bytes per request | 3.0 KB (0.8 in, 2.2 out) | measured | 180 MB/s, 648 GB/h, LCU |
| Requests in flight | **2,700** | 60,000 × 45 ms | doc 05 |
| Concurrent client connections | **250,000** | measured | LCU, doc 08 |
| New connections | **5,200/s**, lifetime ≈ 48 s | measured; Little's Law check | LCU, doc 09 |
| Full TLS handshakes | **2,080/s** | 5,200 × 40% | doc 09 CPU |
| Sync agents | **420,000**, 29 new conns/s, 14,000 heartbeats/s, 63 MB/s | 4 h reconnect, 30 s heartbeat, 150 B/s | NLCU, doc 08 |
| `docs-api` | **120 pods × 350 req/s**, 22 ms mean, 7.7 in flight | load test | doc 05, doc 07 |
| `render-svc` | **54 instances × 16 slots**, 1.5 s mean, p99 6.5 s, max **576/s** | 400/s × 1.5 s ÷ (16 × 0.7) | doc 05, doc 06 |
| `preview-cache` | **12 nodes**, 94% hits, 360 misses/s | 6,000 lookups/s | doc 06 |
| Modulo vs consistent hashing, 12→13 | 92.3% vs 7.7% of keys move; 5,570 vs 792 renders/s | 1/13 | doc 06 |
| `sync-gw` | **33 instances**, ceiling 20,000, normal 12,727 | 21 needed, 11 per zone | doc 08, doc 15 |
| Per data centre | 30,000 req/s; 4 L4 nodes; 12 HAProxy nodes | 50/50 split | doc 03, doc 10 |
| HAProxy → `search-svc` VIP | 333 new conns/s vs ~470/s ceiling | 28,232 ports ÷ 60 s TIME_WAIT | doc 02 |
| ALB health detection | 60 s default, **20 s** tuned, **7,000** failed requests | 350 × 20 | doc 07 |
| `lk-api-alb` | **648 LCU** at peak (bytes); ≈ $1,657/month | four dimensions | doc 14 |
| `lk-sync-nlb` | **227 NLCU** (bytes); ≈ $1,010/month | TLS vs TCP dimensions | doc 15 |
| Sync zone skew | 46% / 31% / 23%; 17,564 per instance in `use1-az1` | measured | doc 15 |

---

## Riverbend, Gateline and the other collections

This primer is the foundation that
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md) builds on, so its AWS
docs (13, 14, 15) borrow two of that collection's systems for contrast rather than inventing new
ones:

- **Riverbend**, the online marketplace: **18,000 requests/s** at its public ALB, **64 rules**,
**972 LCU** at peak from rule evaluations, and a partner NLB with three Elastic IPs. Doc 01 of
that collection derives these.
- **Gateline**, the ticketing platform: **5,000 → 500,000 requests/s in 10 seconds** at a published
time. It appears in doc 18 here as the case where no load balancer of any kind scales fast enough
on its own.

The numbers for those systems are not re-derived here; follow the links.

---

## The assumptions most likely to be wrong

Every derived number rests on a measured one. These are the measurements that, if wrong, move the
most conclusions:

1. **The 45 ms mean latency.** Requests in flight is proportional to it. If a dependency slows and

   the mean doubles to 90 ms, in-flight requests double to 5,400, and every limit sized on
    concurrency — connection pools, worker threads, load-balancer surge queues — is suddenly half as
    large as you thought.
2. **The 60% TLS resumption rate.** It depends on clients, ticket-key rotation, and how many load

   balancer nodes share session state. If it falls to 20%, full handshakes double from 2,080 to
    4,160 per second.
3. **The 20,000-connection ceiling on** `sync-gw`**.** It came from one load test with one message mix.

   A product change that makes notifications ten times more frequent could halve it.
4. **The even spread of anything.** Every "÷ 120 pods" or "÷ 33 instances" above assumes a perfect

   spread. Doc 05 shows how far real algorithms deviate; doc 15's 46% zone shows how far DNS
    deviates. Treat every per-instance number as a *best case*.

---

## What to take away

1. **Count requests and connections separately.** Larkspur's API has 60,000 requests per second

   over 250,000 connections; its Sync door has 29 new connections per second over 420,000
    connections. A load balancer has limits on both, and the two front doors stress opposite ones.
2. **Use Little's Law to check measurements against each other.** 250,000 connections and 5,200

   new per second imply a 48-second lifetime; if that number had been absurd, one measurement
    would have been wrong.
3. **Bandwidth is rarely the constraint.** 1.44 Gbit/s at peak is a fraction of one network card.

   Connections, handshakes and detection time are what you size for.
4. **Per-instance numbers are best cases.** Every division by the number of backends assumes a

   perfect spread that no algorithm and no DNS resolver delivers.
5. **Compute every billing dimension before deciding what a choice costs.** Larkspur's ALB is billed

   on bytes and Riverbend's on rule evaluations; terminating TLS on the NLB multiplies one dimension
    by 33 and changes the bill by nothing.
6. **The numbers on this page are the contract for the rest of the primer.** When a later doc cites

   7,000 failed requests or 792 renders per second, the arithmetic is here.

Next: [02-the-network-underneath-packets-connections-and-tuples.md](02-the-network-underneath-packets-connections-and-tuples.md),
which explains what a connection actually is, because every load balancer is, underneath, a machine
for deciding where connections go.
