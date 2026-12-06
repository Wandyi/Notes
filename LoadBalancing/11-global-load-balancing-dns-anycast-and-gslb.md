# Global Load Balancing — DNS, Anycast and GSLB

Everything up to doc 10 happens inside one site: a load-balancer tier in front of a pool of
backends, all within a few hundred metres of each other. This doc is about the decision made before
any of that — **which site a client reaches in the first place** — and about what happens when that
decision has to change because a whole site has failed.

At this level the load balancer is no longer a box in the traffic path. It is either a DNS server
that hands different clients different addresses (a **GSLB**, global server load balancer), or the
internet's routing system delivering one address to whichever site is nearest (**anycast**), or a
global proxy layer (a CDN or AWS Global Accelerator) that does one of those two things for you.
None of them can move a connection that already exists. All of them make the move happen through
machinery you do not control: other people's DNS resolvers, other people's connection pools, other
people's routers.

That gives this doc its central idea:

> **A global load balancer changes an answer or a route, never a connection. How long failover
> takes is decided by the slowest cache between your health check and the client's socket, and
> whether failover works at all is decided by the capacity of the site that receives the traffic.**

The first half is about time: how DNS resolution works step by step, why a 30-second TTL produces a
four-minute migration with a half-hour tail, and how to derive failover time honestly. The second
half is about capacity: why Larkspur's 50/50 active-active data centres cannot survive losing one
site as built, what failback does to a cold site, and what the AWS warm standby in `eu-west-1` must
hold before the failure rather than after it. This doc owns the **`G-`** scenarios.

---

## Why global balancing is a different problem from local balancing

Inside a data centre, the load balancer sits in the path of every packet. It sees each connection
open, it probes each backend every few seconds, and when it removes a backend the next connection
goes elsewhere within microseconds. The two decisions from doc 00 — eligibility and placement — are
both made by a machine you operate, on information that is seconds old.

Across sites, none of that holds. Consider Larkspur's on-premises setup from
[doc 01](01-the-running-systems-and-their-numbers.md): `dc-east` and `dc-west`, active-active, each
carrying about 30,000 of the 60,000 requests per second at peak. Nothing sits in front of both data
centres in the packet path. The only place a "send this client to `dc-west`" decision can be made is
at the moment the client looks up `api.larkspur.example` — and that lookup happened, for most
clients, some time ago, and was answered by a resolver that remembers it.

So global load balancing has three properties that local balancing does not:

1. **The decision is made early and cached.** A client decides which site to use when it resolves a
   name, then keeps using that answer for as long as its caches let it.
2. **The unit of work is the client, not the request.** One DNS answer covers every connection a
   client opens until the answer expires — the same per-client split doc 00 showed defeating DNS
   round robin.
3. **The failure unit is enormous.** A site failure removes half of Larkspur's capacity in one
   step. No per-request algorithm can fix that; only capacity in the other site can.

There are three levers for steering traffic between sites, and the rest of this doc covers each:

| Lever | What changes | How fast clients follow | Example |
|---|---|---|---|
| DNS (GSLB) | the address returned for a name | as fast as caches expire — seconds to hours | Larkspur's GSLB appliances, Route 53 |
| Anycast | which site the network delivers one fixed address to | as fast as BGP converges — seconds | DNS servers, CDNs, Global Accelerator |
| Global proxy | which origin a proxy you reach forwards to | per request, as soon as the proxy decides | CloudFront origin groups, a CDN |

---

## How a DNS-based GSLB answers a query, step by step

To see where failover time goes, you need the whole resolution path, because every hop on it can
cache.

Four parties take part:

- The **stub resolver** is the small DNS client inside the operating system or the language runtime
  on the client machine. It does not walk the DNS tree; it asks someone else.
- The **recursive resolver** is the server the stub asks — an ISP's resolver, a corporate one, or a
  public one such as `8.8.8.8`. It walks the DNS tree on the client's behalf and **caches** what it
  learns for the TTL each answer carries.
- The **authoritative server** holds the records for a zone and gives the final answer. For a GSLB,
  the authoritative server *is* the global load balancer: instead of returning a fixed record, it
  computes an answer per query from health and policy.
- The **TTL** (time to live) is the number of seconds an answer may be cached. It is a request to
  caches, not a command; you will see shortly who ignores it.

Larkspur delegates `api.larkspur.example` to a pair of GSLB appliances, one in each data centre.
Each appliance probes both sites' public virtual IPs every **10 seconds**, marks a site down after
**3** consecutive failures, and answers with a **TTL of 30 seconds**. When both sites are healthy, it
returns the address of the site nearer to the querying resolver.

```mermaid
sequenceDiagram
    participant B as Browser in Ohio
    participant S as OS stub resolver
    participant R as ISP recursive resolver
    participant G as GSLB in dc-east (authoritative)
    participant E as dc-east VIP
    B->>S: api.larkspur.example?
    S->>R: api.larkspur.example?
    R->>R: cache miss
    R->>G: api.larkspur.example?
    G->>G: dc-east healthy, nearer to this resolver
    G-->>R: 198.51.100.10 (dc-east), TTL 30
    R-->>S: 198.51.100.10, TTL 30
    S-->>B: 198.51.100.10
    B->>E: TCP + TLS, then HTTP/2 requests
    Note over R: answer cached for 30 s for every client of this resolver
    Note over B: browser keeps the connection open while the tab is active
```

Two things in that picture deserve emphasis.

First, **the GSLB sees the resolver, not the browser.** It chose `dc-east` because the ISP's resolver
is near `dc-east`. Usually the resolver is near its clients; sometimes it is not, and the section on
EDNS Client Subnet below covers what that costs.

Second, **the GSLB's work ends when it answers.** Once the browser has the address and an open
connection, the GSLB has no further influence over that client until the client asks again. If
`dc-east` dies a second later, the GSLB can only change what it tells the *next* person who asks.

---

## TTLs, and the clients that ignore them

A 30-second TTL suggests that 30 seconds after the GSLB changes its answer, every client is using
the new one. In practice there are at least five caches between the GSLB and the socket, and each
has its own idea of how long to keep an answer:

- **Recursive resolvers** mostly honour the TTL. Some impose a *minimum* TTL (raising 30 seconds to,
  say, 300) to reduce their own query load; this is common in corporate and some ISP resolvers.
- **The operating system's stub cache** usually honours the TTL when it caches at all.
- **Browsers** keep their own host cache, typically for about a minute regardless of a shorter TTL —
  check the browser in question rather than assuming.
- **Language runtimes** are the worst offenders. The JVM's `networkaddress.cache.ttl` defaults to a
  short value in modern releases, but older deployments and hardened configurations set it to cache
  successful lookups forever.
- **Connection pools** are not DNS caches at all, but they have the same effect: a pooled keep-alive
  connection to `dc-east` keeps being used for as long as it stays open, and the client never asks
  DNS again.

⚠️ The last one matters most during a *gray* failure. If `dc-east` still accepts TCP connections
but returns errors, a pooled connection never breaks, so the client never re-resolves, so the GSLB's
new answer never reaches it. DNS failover moves clients that ask; it cannot reach clients that do
not ask.

### The migration curve Larkspur measured

In a failover drill, Larkspur black-holed `dc-east`'s public addresses at 15:00 UTC and measured,
from `dc-east`'s edge-router flow counters and `dc-west`'s HAProxy logs, what share of the traffic
that `dc-east` had been carrying was still being sent to `dc-east`. These numbers are introduced
here and reused by `G-01` and by `CS-8` in [doc 18](18-case-studies.md):

```
Seconds after fault    Share of dc-east's traffic still arriving at dc-east
      0 – 30           100%   (GSLB still detecting: 3 probes × 10 s)
          60            45%
          90            25%
         150            12%
         240             5%   ← "95% moved in 4 minutes"
         600             3%
       1,800             2%   ← still there after 30 minutes
```

```mermaid
xychart-beta
    title "Share of dc-east traffic still at dc-east after the fault (non-uniform time axis)"
    x-axis ["0 s", "30 s", "60 s", "90 s", "150 s", "4 min", "10 min", "30 min"]
    y-axis "percent still at failed site" 0 --> 100
    line [100, 100, 45, 25, 12, 5, 3, 2]
```

The shape has three parts. The first 30 seconds is detection: the GSLB has not yet changed its
answer, so every client still goes to `dc-east`. The steep fall from 30 seconds to about two minutes
is resolvers and browsers that honour the TTL, plus browsers whose connections broke and who
re-resolved. The long flat tail is everything else: resolvers with minimum-TTL overrides,
integrations with pooled connections, and a handful of JVM services caching forever.

### Turning the curve into failed requests

`dc-east` was carrying 30,000 requests per second. During the drill, every request that still
reached `dc-east` failed. The number of failed requests is the area under the curve multiplied by
that rate. Compute the area in "full-traffic seconds" — one full-traffic second is one second of
all 30,000 requests per second failing — using the trapezoid rule between measured points:

```
Interval          Average share still at dc-east     × seconds   = full-traffic seconds
0 – 30 s          100%                                 × 30       = 30.0
30 – 60 s         (100% + 45%) ÷ 2 = 72.5%             × 30       = 21.75
60 – 90 s         (45% + 25%) ÷ 2  = 35%               × 30       = 10.5
90 – 150 s        (25% + 12%) ÷ 2  = 18.5%             × 60       = 11.1
150 – 240 s       (12% + 5%) ÷ 2   = 8.5%              × 90       = 7.65
240 – 600 s       (5% + 3%) ÷ 2    = 4%                × 360      = 14.4
600 – 1,800 s     (3% + 2%) ÷ 2    = 2.5%              × 1,200    = 30.0
                                                                   ──────
Total                                                               125.4

Failed requests in the first 30 minutes:   125.4 s × 30,000 req/s   ≈ 3.76 million
  of which the first 4 minutes:            81.0 s × 30,000          ≈ 2.43 million
  of which the tail, 4 to 30 minutes:      44.4 s × 30,000          ≈ 1.33 million
```

(This counts requests at the rate clients were offering them before the fault. Real users who see
errors give up or retry, so treat it as a count of failed request *attempts*, which is what your
error budget is charged for.)

Now compare that with what the plan assumed — that every client honours the 30-second TTL, so the
share falls in a straight line from 100% to 0% over the 30 seconds after detection:

```
Planned: detection   30 s at 100%                         = 30 full-traffic seconds
         TTL expiry  30 s falling linearly from 100% to 0% = 15 full-traffic seconds
                                                            ──
                                                             45 → 45 × 30,000 = 1.35 million
```

Two conclusions follow, and both are about where to spend effort:

1. **The tail alone (1.33 million) is as large as the entire planned failover (1.35 million).** The
   2–5% of traffic that ignores the TTL does as much damage as everything the plan accounted for,
   because it does it for 26 minutes instead of 30 seconds.
2. **The tail does not end at 30 minutes.** At 2% of 30,000 requests per second, 600 requests per
   second are still failing, and they keep failing until those clients restart:

```
Remaining tail:       30,000 × 0.02            = 600 req/s
Per additional hour:  600 × 3,600              = 2.16 million failed requests
```

Lowering the TTL from 30 seconds to 10 does almost nothing for either number — the clients in the
tail are, by definition, the ones that do not read it. What reduces the tail is taking the DNS cache
out of the client's hands: an address that never changes (anycast, a global proxy), or a server that
closes connections and forces a re-resolve. The anycast section returns to this.

---

## Deriving failover time honestly

Failover time is a sum of terms, each owned by a different party. Write it down for your own system
before you promise anyone a number:

```
Failover time for a client =
      detection          (probe interval × failure threshold, plus up to one interval of phase)
    + propagation        (time for the new answer to reach every authoritative server)
    + resolver cache     (the TTL, or the resolver's minimum TTL if larger)
    + client DNS cache   (browser, runtime, OS — may exceed the TTL)
    + connection life    (how long an existing pooled connection keeps being used)
```

For Larkspur's GSLB:

```
Detection:     first failing probe 0–10 s after the fault
               + 2 more consecutive failures × 10 s       = 20–30 s
Propagation:   two GSLB appliances sharing health state    ≈ 1 s
Resolver:      TTL                                         30 s
Client cache:  browsers about 60 s, well-behaved runtimes 0–30 s
Connections:   browser HTTP/2 connections break when dc-east stops answering,
               so 0 s for a hard failure — unbounded for a gray one
                                                           ─────────
Planned, hard failure, well-behaved client:  30 + 1 + 30 + 30   ≈ 91 s
Measured median (the 50% point on the curve):                   ≈ 57 s
Measured 95th percentile:                                       ≈ 240 s
Measured worst clients:                                         > 30 min
```

The median beating the plan is not a contradiction: many browsers lost their connections the moment
`dc-east` went silent, re-resolved immediately, and landed on a resolver that had already expired its
answer. The 95th percentile and the tail are the numbers to design for.

What each term costs to shrink:

- **Detection** falls with a shorter interval or a lower threshold, at the price of flapping on brief
  blips (`H-05` in [doc 07](07-health-checking-and-outlier-detection.md)). Going from 3 × 10 s to
  3 × 5 s saves 15 seconds — about 15 × 30,000 = 450,000 failed requests at peak, a real saving.
- **TTL** can go lower, at the price of more queries to the GSLB, but it only helps clients that
  honour it.
- **Client cache and connection life** cannot be fixed from the server's DNS. They are fixed by a
  fixed address in front (anycast, a global proxy) or by servers that close long-lived connections
  periodically so clients reconnect and re-resolve (doc 08's maximum connection age).

---

## Choosing which site: geographic, latency and weighted routing

When every site is healthy, the GSLB still has to choose. Three policies cover nearly every design,
and each answers a different question.

**Geographic routing** answers "which site should serve clients in this country or region?" The
GSLB maps the querying resolver's IP address to a location using a geolocation database and returns
the site configured for that location. Use it when the reason is legal or contractual — data
residency, "EU customers must be served from the EU" — not when the reason is speed, because the
nearest site on a map is not always the fastest one on the network.

**Latency routing** answers "which site responds fastest to this client?" The GSLB keeps a table of
measured round-trip times from each site to networks across the internet and returns the site with
the lowest latency to the querying resolver. This is what Larkspur uses between `dc-east` and
`dc-west`. It is usually close to geographic routing, but it tracks real network paths: a client in
Denver whose ISP backhauls through Chicago may genuinely be faster to `dc-east`.

**Weighted routing** answers "what fraction of clients should each site get?" The GSLB returns site
A to, say, 90% of queries and site B to 10%. It ignores location entirely. Use it for migrations
(moving traffic from the data centres to AWS a few percent at a time — `E-02` in
[doc 13](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md)), for canarying a new
site, and for controlled failback after an outage (`G-06` below).

⚠️ Weighted routing splits *resolver queries*, not requests. A corporate resolver serving 40,000
users counts as one query per TTL. So a 10% weight can send far more or far less than 10% of the
traffic, depending on which resolvers happened to draw the 10%. The split converges only over many
resolvers and many TTLs; do not judge a 1% canary in its first minute.

All three policies combine with health: an unhealthy site is removed from consideration, and the
policy chooses among the rest.

---

## EDNS Client Subnet: letting the authoritative server see the client

Latency and geographic routing both decide on the **resolver's** address, because that is the only
address the authoritative server sees. When the resolver is near the client, that works. When it is
not, the client is routed for somebody else's location.

Larkspur's example: a customer with a large office in Seattle runs a corporate network whose DNS
resolvers are all in its Virginia headquarters. Every Seattle user is sent to `dc-east`, because the
resolver asking is in Virginia. Suppose (introduced here) the round-trip time from Seattle is
**12 ms** to `dc-west` and **70 ms** to `dc-east`. A new HTTPS connection needs one round trip for the
TCP handshake, one for a TLS 1.3 handshake, and one for the first request and response:

```
Extra latency per round trip:         70 − 12                   = 58 ms
Round trips before first response:    TCP 1 + TLS 1 + request 1 = 3
Extra time to first response:         3 × 58 ms                 = 174 ms per new connection
Extra time per later request:         1 × 58 ms                 = 58 ms
```

A page load that issues six sequential API calls costs those users about a third of a second more
than their colleagues on the home network, every time.

**EDNS Client Subnet (ECS)** is the extension that fixes this. **EDNS** is the mechanism for
attaching optional fields to DNS queries; the client-subnet option lets the recursive resolver
include a truncated form of the *client's* address — typically the first 24 bits of an IPv4 address
— in its query to the authoritative server. The authoritative server routes on that subnet instead
of on the resolver, and tells the resolver which subnet its answer is valid for (the **scope**), so
the resolver caches separate answers per client subnet.

ECS helps only where every party participates, and several decline:

- **Some large public resolvers send ECS and some deliberately do not**, for privacy reasons —
  sending part of the client's address to every authoritative server leaks information. Check the
  resolvers your clients actually use.
- **Corporate resolvers usually do not send it**, which is exactly the Seattle case. For those
  clients ECS changes nothing.
- **Caching gets worse.** A resolver that caches per /24 subnet stores many copies of each answer and
  asks the authoritative server far more often.

So ECS reduces misrouting for clients behind large public resolvers and leaves the corporate case
untouched. For corporate clients, the robust fixes are anycast or a global proxy whose edge is near
the *user* (the user connects to the nearest edge regardless of where the resolver is), or simply
accepting the extra latency for that population. This is `G-03`.

---

## Anycast across sites, and why TCP makes it delicate

DNS steers by changing the address. **Anycast** steers by keeping one address and changing where it
leads. Each site announces the same IP prefix to the internet using **BGP** (Border Gateway
Protocol, the protocol by which networks tell each other which addresses they can reach). Routers
across the internet pick the "best" path to that prefix — usually the fewest network hops — so each
client's packets arrive at whichever site is nearest *in routing terms*.

Doc 10 used anycast inside one site's edge; here the same idea spans sites.

```mermaid
flowchart LR
    C1["Client in Ohio"] --> ISP1["ISP router"]
    C2["Client in Oregon"] --> ISP2["ISP router"]
    ISP1 -->|"best BGP path"| E["dc-east\nannounces 203.0.113.0/24"]
    ISP2 -->|"best BGP path"| W["dc-west\nannounces 203.0.113.0/24"]
    ISP1 -.->|"if dc-east withdraws,\nnext-best path"| W
```

Failover with anycast is fast and needs no client cooperation: when `dc-east` fails, its routers
stop announcing the prefix (**withdraw** the route), BGP converges within seconds to tens of seconds,
and new packets for the same address arrive at `dc-west`. Nobody re-resolves anything. The DNS tail
from the previous section disappears, because there is no cached answer to be wrong.

The cost is that anycast decides per **packet**, and TCP connections are made of many packets. BGP
paths can change at any time — a link fails somewhere, a peer changes its preferences, a site
withdraws and re-announces. When a path changes mid-connection, the client's next packet arrives at
a different site, which has no record of that connection and answers with a reset. The client sees
a dropped connection with nothing wrong at either site. This is `G-05`.

How much this matters depends on how long connections live:

```
Exposure grows with connection lifetime. Suppose (introduced here, for illustration)
that 0.1% of client networks see a path change in any given hour.

Larkspur API, 48 s connections:
  chance a connection sees a change   ≈ 0.001 × (48 ÷ 3,600)     ≈ 0.0013%
Larkspur Sync, 4 h connections:
  chance a connection sees a change   ≈ 0.001 × 4                 = 0.4%
  agents affected per 4 h:            420,000 × 0.004             ≈ 1,680
```

For short HTTP connections anycast across sites causes almost no resets; for four-hour Sync connections it
causes a steady trickle of resets, each of which costs an `auth-svc` token check on reconnect.

That is why anycast is used in three places where TCP's sensitivity to path changes does not matter:

1. **DNS itself** — queries are single UDP packets, so a path change between queries is harmless.
2. **Edges that terminate connections close to the client** — a CDN or Global Accelerator edge
   accepts the client's TCP connection at the nearest location and carries traffic to the origin over
   its own network. Path changes between the client and its nearest edge are rare, because the edge is
   few hops away; path changes beyond the edge do not touch the client's connection.
3. **Short connections**, where the chance of a path change during one connection is negligible.

Larkspur's data centres use DNS between sites and anycast only within each site's edge (doc 10).
Its AWS design uses anycast through Global Accelerator for Sync, covered below.

---

## Active-active versus active-passive

There are two basic postures for two sites.

**Active-passive**: one site serves all traffic; the other is idle or nearly so, and receives
traffic only on failover. The GSLB uses a failover policy — "return the primary unless it is
unhealthy". It is simpler (one site's data is authoritative, no conflict resolution between sites),
but the passive site's readiness is never proven by real traffic, so it decays: configuration drifts,
capacity is never exercised, and certificates or allowlists go stale. Doc 10's `R-07` describes the
same decay for a standby load-balancer node.

**Active-active**: both sites serve traffic all the time. Readiness is continuously proven, and each
site's users get a nearby site. The cost is that each site must also be able to take the other's
load, and the data layer must accept writes in both places or route writes to one of them.

Larkspur's data centres are active-active, 50/50. The next section shows what that posture quietly
assumes.

### What the surviving site must be able to carry

Doc 01 gave each data centre half the peak: 30,000 requests per second. The question every
active-active design must answer is what happens when one site fails at peak and all 60,000 arrive
at the other.

Larkspur's sites were provisioned (introduced here) with **20% headroom above their normal half**:
each site's backends and HAProxy tier can serve 36,000 requests per second — 60% of the global peak.
That looks generous on a normal day: each site runs at 30,000 ÷ 36,000 = 83%.

On failover:

```
Demand on dc-west:          60,000 req/s
dc-west capacity:           36,000 req/s  (60% of global peak)
Overload factor:            60,000 ÷ 36,000             = 1.67×
Share of demand served,
  if the site degrades
  gracefully at capacity:   36,000 ÷ 60,000             = 60%
```

And "degrades gracefully" is the optimistic case. An overloaded site rarely serves exactly its
capacity: queues grow, latency rises past client timeouts, clients retry (`C-07` in
[doc 08](08-connections-timeouts-keepalive-and-draining.md)), and goodput — the requests that
succeed within their deadline — falls well below 36,000. Without shedding, the likely outcome is
that the failure of one site becomes the failure of both. That is `G-02`.

The load-balancer tier doubles too, and the connection-side numbers are the ones that surprise
people, because they include a reconnection surge:

```
Per HAProxy node in dc-west (12 nodes), before and after dc-east fails:
                          normal (doc 01)          after failover
Requests:                 2,500 /s                 60,000 ÷ 12  = 5,000 /s
Concurrent connections:   10,400                   250,000 ÷ 12 ≈ 20,800
Full TLS handshakes:      87 /s                    2,080 ÷ 12   ≈ 173 /s, steady state
Reconnection surge:       —                        125,000 displaced connections arriving
                                                   over the steep part of the curve, 30–150 s
                                                   ≈ 125,000 × 0.6 ÷ 12 ÷ 120 s ≈ 52 extra full
                                                   handshakes /s per node (60% full, no
                                                   resumption tickets shared across sites)
```

The surge line assumes 60% of displaced connections need a full handshake because `dc-west` cannot
resume sessions issued by `dc-east` unless the two sites share ticket keys (doc 09). So each
`dc-west` HAProxy node goes from 87 to roughly 173 + 52 = 225 full handshakes per second for a
couple of minutes — about 2.6 times normal — exactly when it is already overloaded on requests.

There are three honest ways to size for this:

| Option | Per-site capacity | Normal utilisation | Failover outcome | Cost |
|---|---|---|---|---|
| Size each site for the whole peak | 60,000 req/s | 50% | serves everything | twice the normal-day hardware of a 50% site |
| Size each site to the critical load, shed the rest | 37,200 req/s | 81% | serves all interactive users, defers integrations | ~3% more than today's 36,000, plus shedding logic |
| Keep 60% and shed blindly | 36,000 req/s | 83% | 40% of all requests rejected, chosen at random | none — but the outage is user-visible |

The middle row uses doc 01's split of the peak into 37,200 interactive and 22,800 integration
requests per second. Integrations are machine clients that already retry with backoff; deferring
them for twenty minutes with `429 Too Many Requests` and a `Retry-After` header costs a delay, not
lost work. Interactive users cannot be deferred the same way:

```
Interactive demand at peak:     37,200 req/s
Site sized at 62% of peak:      0.62 × 60,000              = 37,200 req/s
Integrations deferred:          22,800 req/s → 429 with Retry-After
```

So the cheapest survivable design is not "size for 100%" but "size for the load you cannot defer,
and build the mechanism that defers the rest" — admission control at HAProxy, keyed on whether the
caller is an integration credential. ⚠️ The shedding mechanism must be tested under real overload; a
shedder that is only exercised on the day of a site failure tends not to work on that day.

### Failback is a second failover

When `dc-east` recovers, the instinct is to restore the 50/50 split immediately. That sends 30,000
requests per second at a site whose caches are empty, whose connection pools are cold, and whose
autoscaled fleets may have shrunk during the outage.

The `preview-cache` shows how bad this is. Suppose (introduced here) each data centre runs half of
the render fleet doc 01 sized for AWS — 27 `render-svc` instances, a maximum of 576 ÷ 2 = 288 renders
per second — and its own 12-node `preview-cache`. After an hour-long outage `dc-east`'s cache is
empty, so its hit ratio starts at 0%:

```
Preview requests arriving at dc-east at 50% weight:   6,000 ÷ 2      = 3,000 /s
Misses at 0% hit ratio:                                               3,000 /s
dc-east render capacity:                                              288 /s
Overload:                                              3,000 ÷ 288   ≈ 10.4×
```

That is doc 06's cache-flush problem (`K-01` and `K-02` in
[doc 06](06-consistent-hashing-affinity-and-stateful-backends.md)), triggered by a DNS change. The
fix is to fail back with **weighted** records in steps, starting from a weight the cold site can
absorb with no cache at all:

```
Largest weight dc-east can take at 0% hits:   288 ÷ 6,000          ≈ 4.8% → start at 4%
At 4%:  preview requests to dc-east           6,000 × 0.04         = 240 /s, all misses, < 288
```

Raise the weight as the hit ratio recovers (watch `preview-cache` hits in `dc-east`, not the clock),
and expect each step to take minutes. This is `G-06`.

Long-lived connections add a second, slower failback problem: the Sync agents that moved to
`dc-west` stay there until they reconnect — about four hours on average (doc 01). DNS failback does
nothing for them. Forcing them back by closing connections is a reconnect storm (`C-03` in
[doc 08](08-connections-timeouts-keepalive-and-draining.md)); letting them drift back takes the
afternoon. The usual answer is to let them drift, and size `dc-west`'s `sync-gw` to hold them until
they do.

---

## The control plane you need during a failover

A failover is a sequence of actions taken during the incident. Each action depends on something, and
the question to ask of each is: **is that something inside the site that just failed?**

For Larkspur's GSLB, three dependencies were inside `dc-east` until a drill found them:

1. **The GSLB configuration master.** The two appliances shared health automatically, but manual
   overrides — "force all traffic to `dc-west`" — were made on the master in `dc-east`. With
   `dc-east` down, the override console was unreachable.
2. **The authoritative name servers themselves.** One of the two GSLB appliances lives in `dc-east`.
   Resolvers that tried it first waited for a timeout (typically a few seconds) before trying the
   one in `dc-west`, adding seconds to every uncached lookup during the incident.
3. **The engineers' access path.** The VPN concentrator and single sign-on both ran in `dc-east`.

```mermaid
flowchart TB
    F["dc-east fails"] --> HC["GSLB health checks\n(data plane, both sites)"]
    HC -->|"automatic, needs\nnothing in dc-east"| OK["answers switch to dc-west"]
    F --> MAN["Manual override\n(control plane)"]
    MAN --> M1{"Config master\nin dc-east?"}
    M1 -->|"yes"| STUCK["override unavailable\nduring the incident"]
    M1 -->|"no, or a local\noverride on each node"| OK2["override works"]
```

The principle is to arrange, before the event, that failover needs only **data-plane** actions —
health checks flipping answers automatically — and that any **control-plane** action you might need
(a manual override, a weight change) can be made from the surviving site. Each GSLB node should
accept a local override; the authoritative name-server set should include at least one server
outside both data centres (a secondary DNS provider); and break-glass access must not depend on the
failed site. This is `G-07`, and the AWS version of it appears in the next section.

---

## On AWS: Route 53, Global Accelerator and CloudFront in brief

Every idea above has an AWS implementation. The deep treatment — health-check mechanics, measured
failover curves, Application Recovery Controller, regional postures — is in
[`../AWSLoadBalancingAutoscaling/09-global-traffic-route53-global-accelerator-cloudfront.md`](../AWSLoadBalancingAutoscaling/09-global-traffic-route53-global-accelerator-cloudfront.md).
Here is the mapping, so that you can read that doc in this doc's terms.

| Concept in this doc | AWS service | Notes |
|---|---|---|
| GSLB (DNS answers from health and policy) | **Route 53** routing policies | failover, latency, geolocation, geoproximity, weighted, multivalue, IP-based |
| Site health probes | Route 53 **health checks** | run from checkers in several Regions; standard every 30 s or fast every 10 s; default threshold 3 |
| "Healthy if the load balancer has healthy targets" | **alias record with Evaluate Target Health** | inherits the ALB's or NLB's own target health, so a shallow target check means shallow failover |
| Anycast to the nearest edge | **Global Accelerator** | two static anycast IPv4 addresses; traffic dial per Region; uses the load balancer's target health |
| Global proxy with origin failover | **CloudFront** origin groups | retries a failed request on the secondary origin — for `GET`, `HEAD` and `OPTIONS` only |
| Control-plane-free failover lever | **Application Recovery Controller** routing controls | switches served from a multi-Region cluster, tied to Route 53 health checks |

Three AWS-specific facts change designs:

- ⚠️ **Route 53's control plane — the API that changes records — is hosted in `us-east-1`.** Its data
  plane (answering queries, running health checks) is global and keeps working through a Region's
  failure. A runbook step that says "change the record" depends on `us-east-1`. For Larkspur, whose
  active Region *is* `us-east-1`, that makes `G-07` the default rather than a corner case. Use
  health-check-driven failover or ARC routing controls so that failover needs no record change.
  ⚠ version (late 2025): AWS has announced an accelerated-recovery option intended to let you change
  public DNS records during a prolonged `us-east-1` impairment; check whether it is enabled for your
  hosted zones and what recovery time it promises before relying on it.
- **When every record in a set is unhealthy, Route 53 answers as if all were healthy** — it fails
  open, like a local load balancer's panic mode (doc 07). A fault that breaks every health check at
  once silently disables failover.
- **Alias records for ALB and NLB use a 60-second TTL**, and every caching problem above applies
  unchanged. Global Accelerator and CloudFront remove the client's DNS cache from the failover path,
  because the address the client holds never changes.

### Larkspur on AWS: what the `eu-west-1` warm standby must hold

Doc 01's AWS layout makes `us-east-1` active, serving all traffic, and `eu-west-1` a **warm standby**:
the full stack deployed at reduced size, receiving no user traffic, ready to be scaled and promoted.
The design question is which things the standby must hold *before* the failure, because they cannot
be obtained during it.

```mermaid
flowchart TB
    U["API clients"] --> R53["Route 53\napi.larkspur.example\nfailover records + ARC"]
    A["420,000 Sync agents"] --> GA["Global Accelerator\n2 anycast IPs\n(allowlisted once)"]
    R53 --> ALB1["lk-api-alb\nus-east-1"]
    R53 -.->|"on failover"| ALB2["lk-api-alb-euw1\neu-west-1"]
    GA --> NLB1["lk-sync-nlb\nus-east-1\ndial 100%"]
    GA -.->|"on failover"| NLB2["lk-sync-nlb-euw1\neu-west-1"]
    NLB2 --> SG2["sync-gw euw1\npre-provisioned"]
    SG2 --> AU2["auth-svc euw1\nadmission-limited"]
```

Work through the list, each with its reason:

**1. Addresses that customers have already allowlisted.** Sync customers allowlist fixed IPs (doc 01).
If the standby NLB has its own three Elastic IPs, every customer must have allowlisted *six*
addresses in advance, and most will not have. Two designs work: put **Global Accelerator** in front
of both Regions' NLBs so customers allowlist two anycast addresses that serve either Region, or
publish and test the `eu-west-1` Elastic IPs as part of customer onboarding. Global Accelerator also
removes Sync's DNS caching from the failover path entirely.

**2. Certificates in the standby Region.** ACM certificates are regional. `lk-api-alb-euw1` and the
standby NLB's TLS listener need their own certificates for `api.larkspur.example` and
`sync.larkspur.example`, issued and renewed in `eu-west-1` long before any failover.

**3. Load-balancer capacity, or a plan for not having it.** An idle ALB in `eu-west-1` that suddenly
receives 60,000 requests per second faces `E-02` in
[doc 13](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md): an ALB scales over minutes.
An LCU capacity reservation fixes that, but reservations take from under an hour to several hours to
fulfil, so it must already be in place — and you pay for reserved LCUs whether used or not:

```
Reserve the peak permanently:   648 LCU × $0.008 × 730 h       ≈ $3,784 per month
  compared with lk-api-alb's own monthly bill (doc 01):          ≈ $1,657 per month
```

Holding the full peak in reserve costs more than twice the active ALB. A common compromise is to
reserve part of it and accept that the first minutes of a failover are served at reduced capacity,
with shedding (the next point).

**4. Backend capacity sized for what you will shed.** Suppose (introduced here) the standby runs at
**20%** of peak — 24 `docs-api` pods instead of 120, able to serve 12,000 requests per second — and
can scale to the full 120 in about **8 minutes** once the failover begins. During those 8 minutes the
standby can serve at most 12,000 of 60,000 requests per second unless it sheds deliberately. Write
down which 12,000: integrations deferred first, as in the data-centre case, then lower-priority
interactive paths.

**5. A Sync landing plan that does not overload `auth-svc`.** When `us-east-1` fails, all 420,000 Sync
connections break at once, and every agent reconnects and re-authenticates against `auth-svc`:

```
Reconnects, agents jittered over 0–30 s:     420,000 ÷ 30 s     = 14,000 token checks /s
auth-svc's normal total load (doc 01):        4,000 req/s + 29 reconnects/s
Standby auth-svc at 20%:                      0.20 × 4,000       = 800 req/s
Overload at the standby:                      14,000 ÷ 800       = 17.5×
```

The standby cannot be sized for 14,000 token checks per second cheaply, so the agents must be made
to arrive more slowly. If the standby `auth-svc` is pre-provisioned to admit **2,000** token checks
per second (introduced here) and agents back off exponentially with jitter when they are rejected:

```
Time to re-admit every agent at 2,000 /s:    420,000 ÷ 2,000    = 210 s = 3.5 minutes
sync-gw needed to hold 420,000:              420,000 ÷ 20,000   = 21 instances minimum
                                              (33 to also survive a zone loss — doc 01)
```

So the standby must pre-provision at least 21 `sync-gw` instances (Sync connections cannot wait for
autoscaling, because they arrive in the first few minutes), an `auth-svc` with an explicit admission
limit, and an agent release whose reconnect backoff has actually been tested against that limit.

**6. Quotas and the failover lever.** EC2 vCPU quotas, load-balancer quotas and EKS node-group
maximums in `eu-west-1` must already allow the full failover size; quotas cost nothing until used.
The failover lever itself — Route 53 health-check failover and ARC routing controls — must not need
the `us-east-1` control plane (`G-07`).

Data replication — whether `eu-west-1` has the documents and workflow state to serve from — is the
other half of a regional design and is out of this primer's scope; the load-balancing layer can only
send traffic to a Region whose data is ready to receive it.

---

## The global failure catalogue

### G-01 · DNS TTL ignored, so traffic lingers at the failed site

**What you see.** The GSLB or Route 53 shows the failed site marked unhealthy and answers pointing at
the survivor, yet the failed site's edge still receives traffic minutes later — 5% after four
minutes, 2% after thirty in Larkspur's drill. Error rates fall quickly at first, then plateau above
zero. Specific customers report "still down" long after the incident channel declared failover done.

**Mechanism.** Failover changes the answer to the *next* query. Resolvers with minimum-TTL overrides,
runtimes caching forever, and pooled connections that never break keep clients on the old address.
The curve section above derives the cost: about 3.76 million failed requests in 30 minutes for a
30,000 req/s site, of which 1.33 million are the tail after four minutes, plus 600 failing requests
per second indefinitely.

**Confirm it.** Count traffic still arriving at the failed site: edge-router flow counters or the
load balancer's connection logs there, grouped by source network. Then check what the world
resolves:

```bash
dig +short api.larkspur.example @8.8.8.8          # a public resolver's current answer
dig +short api.larkspur.example @<customer-resolver>   # if the customer will run it for you
```

A source network still arriving long after its resolver returns the new answer is holding pooled
connections or caching in the client runtime.

**Recover.** If the failed site is partly reachable, make it *fail fast* rather than black-hole: a
listener that resets connections promptly, or returns a response that closes the connection, drives
clients to re-resolve. Contact the largest stuck customers directly; a restart of their integration
fleet moves them. ⚠️ Lowering the TTL now does nothing for clients already holding the old answer.

**Prevent.** Put a fixed address in front of anything whose clients you do not control — anycast or a
global proxy — so failover does not depend on client caches. Cap connection age on servers so pooled
clients re-resolve periodically. Publish client guidance (JVM DNS cache settings, re-resolve on
connection failure). Cost: an extra hop and service charge for the fixed address, and more reconnects
from the age cap.

### G-02 · Failover sends 100% of traffic to a site sized for 50%

**What you see.** Failover "works" — the GSLB moves traffic — and then the surviving site's latency
climbs, its error rate rises, and within minutes it is failing too. Dashboards show the survivor at
full CPU with request rate *falling*, because timeouts and retries are replacing goodput.

**Mechanism.** Active-active sites sized near their normal share cannot carry the whole load. Each
Larkspur site has capacity for 36,000 req/s, 60% of the global peak; failover offers 60,000, a
1.67× overload, and each `dc-west` HAProxy node faces twice the requests and about 2.6 times its
normal full TLS handshakes during the reconnection surge. Overload plus client retries turns one site
failure into two.

**Confirm it.** On the survivor: request rate against its known capacity, queue depth or
`haproxy` `qcur` per backend, the ratio of `5xx` and timeouts to total, and full TLS handshakes per
second on the proxy nodes. If offered load is above capacity and goodput is falling, this is it.

**Recover.** Shed deliberately and immediately: reject integration traffic with `429` and
`Retry-After`, keep interactive traffic, and raise backend capacity if you have any to raise.
⚠️ Do not fail traffic *back* to the damaged site to relieve the survivor unless the damaged site is
actually healthy — that produces flapping between two broken sites.

**Prevent.** Size each site for the load you cannot defer — 37,200 req/s for Larkspur's interactive
traffic, 62% of peak — and build and test the admission control that defers the rest. Or size each
site for 100% of the peak, at twice the hardware of a half-sized site. Write the chosen capacity and
shed order into the failover runbook.

### G-03 · Geo or latency routing misplaces clients behind big resolvers

**What you see.** A subset of users — often one customer's offices — has consistently higher latency
than others in the same city. Their requests arrive at the far site. Nothing is broken; it is just
slow, and the customer's complaints are about speed, not errors.

**Mechanism.** The GSLB routes on the resolver's address. A corporate resolver in Virginia sends
Seattle users to `dc-east`, adding about 58 ms per round trip and about 174 ms to every new
connection's first response. EDNS Client Subnet would fix it only if the resolver sent it, and
corporate resolvers usually do not.

**Confirm it.** In access logs, group by client IP's geolocation and by site served; look for
networks served by the far site. Ask the customer which resolvers their offices use, or check
whether the GSLB's query log shows their resolver's address in a different region from their
traffic.

**Recover.** For one large customer, an explicit override in the GSLB for their resolver's address
range (route it by latency to their largest office population, or split by subnet if ECS is
available).

**Prevent.** Enable ECS support on the authoritative side for resolvers that send it. For clients
behind corporate resolvers, use anycast or a global proxy whose edge location is chosen by the
user's own network path. Cost: ECS fragments resolver caches and raises query volume; edges add a
service charge.

### G-04 · Site health measured from the wrong place

**What you see.** A site is clearly broken for users — its internet uplink is down, or every request
returns an error — and the GSLB keeps sending traffic to it because its health check passes. Or the
reverse: a healthy site is failed out because of a problem between the *checker* and the site.

**Mechanism.** The health check asks a question that differs from the user's experience. Larkspur's
first GSLB probes ran from inside each data centre against that site's own VIP — so when `dc-east`'s
upstream transit failed, the probe from inside `dc-east` still succeeded. Other versions: a probe
that checks the HAProxy VIP's TCP port, which stays open while every backend is failing; an alias
record whose target check is so shallow that the ALB reports healthy targets that cannot serve
(`H-04` in [doc 07](07-health-checking-and-outlier-detection.md)); or a single checker location whose
own network blip fails a healthy site.

**Confirm it.** Compare the health check's view with real traffic: synthetic requests from several
external networks, and the site's own success rate. A site with a passing check and a collapsing
success rate is this scenario.

**Recover.** Fail the site out manually (with a control plane that still works — `G-07`).

**Prevent.** Probe each site from outside it, from several independent locations, and require a
quorum before failing a site (Route 53's checker fleet does this). Make the probe exercise the path a
user takes: through the public address, through the proxy tier, to an endpoint that reflects backend
health — shallow enough not to depend on a shared database (`H-01`), deep enough to fail when the
site cannot serve. Consider deriving site health from the site's real success rate (a
metric-driven check) rather than from a synthetic probe alone.

### G-05 · Anycast route change mid-connection resets long-lived connections

**What you see.** A low, steady rate of connection resets on long-lived connections, with no
corresponding error at either site, clustered by client network. Short HTTP requests are unaffected.
Sometimes a burst coincides with a BGP event at one site or a transit provider.

**Mechanism.** Anycast steers each packet independently. A BGP path change moves a client's packets
from one site to another mid-connection; the new site has no state for the connection and sends a
reset. Exposure scales with connection lifetime: negligible for 48-second API connections, about
0.4% per four-hour connection for Sync under this doc's illustrative assumption — around 1,680 agents
every four hours.

**Confirm it.** Correlate client-side reset reports with BGP updates (your routers' BGP logs or a
public route collector) for the affected prefixes. At the receiving site, look for packets for
connections not in its connection table — mid-stream ACKs without a SYN.

**Recover.** Nothing per incident beyond letting clients reconnect with jitter; investigate the
routing instability if it is frequent.

**Prevent.** Use anycast across sites only for UDP request-response, for short connections, or with
an edge that terminates connections near the client. For long-lived TCP, prefer DNS or a global
accelerator layer between sites, and keep reconnects cheap (session resumption, jittered backoff).

### G-06 · Failback stampede onto a cold site

**What you see.** The failed site recovers, traffic is restored to 50/50, and within a minute the
recovered site's dependent services overload — `render-svc` saturated, database connection pools
exhausted, latency far above normal — even though the site is "healthy".

**Mechanism.** Failback is a failover in the other direction, onto a site whose caches are empty and
whose autoscaled fleets shrank during the outage. With a cold `preview-cache`, `dc-east` at 50%
weight sends 3,000 preview misses per second at a render fleet that can do 288 — a 10.4× overload.
Long-lived connections add the opposite problem: they do not fail back at all until they reconnect.

**Confirm it.** At the recovering site: cache hit ratio near zero, miss rate against the cache's
backing service capacity, and per-service saturation, all starting at the moment of the weight
change.

**Recover.** Cut the recovering site's weight back to a level its cold caches can absorb — about 4%
for `dc-east`'s render fleet — and raise it in steps as hit ratios recover.

**Prevent.** Fail back with weighted records in steps, gated on cache hit ratio and saturation rather
than on time. Pre-warm caches before shifting weight (replay recent keys), and scale the recovering
site's fleets to their normal size before sending it traffic. Leave long-lived connections to drift
back rather than forcing a reconnect storm.

### G-07 · Failover depends on a control plane in the failed location

**What you see.** Mid-incident, the runbook's failover step fails: the GSLB override console is
unreachable, or the DNS provider's API times out, or engineers cannot log in to make the change.
Automatic failover may have worked; the manual step you needed did not.

**Mechanism.** The action uses a control plane that lives inside the failure. Larkspur's GSLB master,
one of its two authoritative name servers, its VPN and its single sign-on were all in `dc-east`. On
AWS, Route 53's record-change API is hosted in `us-east-1` — Larkspur's active Region — so "change the
record" depends on the Region that failed.

**Confirm it.** For each runbook step, write down which service it calls and where that service runs.
Then test it: run the step in a game day with the primary site or Region blocked from the operator's
network.

**Recover.** Use the data-plane levers that still work: health-check-driven failover, ARC routing
controls from a surviving Region's endpoint, a local override on the surviving GSLB node, or a
secondary DNS provider.

**Prevent.** Design failover so that the automatic path needs only data-plane actions, and so that
every manual lever has a path that does not touch the failed location. Keep break-glass credentials
and endpoint lists offline. Drill it with the failed location actually unreachable — a drill run
from inside the healthy site proves nothing about this.

---

## What to take away

1. **A global load balancer changes an answer or a route, never a connection.** DNS failover reaches
   only clients that ask again; anycast reaches every new packet but resets connections that move.
2. **Failover time is a sum of terms owned by different parties** — detection, propagation, resolver
   TTL, client DNS cache, and connection lifetime. Only the first two are yours; write all five down
   before promising a number.
3. **The tail of the migration curve is where the damage is.** In Larkspur's drill, the 2–5% of
   traffic that ignored a 30-second TTL caused 1.33 million failed requests — as much as the entire
   planned failover — and 600 requests per second were still failing after 30 minutes.
4. **Lowering the TTL does not help clients that ignore it.** A fixed address in front (anycast, a
   global proxy, Global Accelerator) and servers that cap connection age are what remove the tail.
5. **Choose the routing policy by the question it answers:** geographic for legal placement, latency
   for speed, weighted for migrations and failback. Weighted splits resolver queries, not requests.
6. **The GSLB sees the resolver, not the user.** EDNS Client Subnet helps only where resolvers send
   it, and corporate resolvers usually do not.
7. **Anycast across sites suits UDP, short connections, and edges that terminate near the client.**
   Long-lived TCP connections are exposed to route changes in proportion to how long they live.
8. **Active-active sites must be sized for the load they will carry when the other site is gone.**
   Larkspur's 60%-sized sites face a 1.67× overload on failover; the cheapest survivable design is to
   size for the 37,200 req/s of interactive load and defer integrations deliberately.
9. **Failback is a failover onto a cold site.** Ramp weights from what the cold caches can absorb —
   about 4% for `dc-east`'s render fleet — gated on hit ratio, not on the clock.
10. **Failover must not depend on a control plane inside the failure.** On AWS, Route 53's
    record-change API lives in `us-east-1`; use health-check-driven failover or ARC routing controls.
11. **A warm standby must hold, before the failure, everything that cannot arrive during it:**
    allowlisted addresses (or Global Accelerator), regional certificates, load-balancer capacity or a
    shedding plan, enough `sync-gw` for 420,000 connections, and an `auth-svc` admission limit that a
    tested reconnect backoff respects.

Next: [12-client-side-and-service-mesh-load-balancing.md](12-client-side-and-service-mesh-load-balancing.md),
which removes the box in the middle altogether and puts the balancing decision inside every caller.
