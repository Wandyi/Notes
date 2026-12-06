# High Availability of the Load-Balancer Tier

Everything in this primer so far has been about the load balancer keeping *backends* available:
removing dead ones, draining departing ones, spreading load across live ones. This doc turns the
question around. The load balancer is a machine too. It has power supplies, kernels, network cards
and configuration files, and every one of them fails eventually. When the only load balancer in
front of a service dies, the service is down — however many healthy backends sit behind it.

So the load balancer has to be load-balanced, as doc 00 put it. Something in front of the
load-balancer nodes must decide which node receives each packet, and must stop sending packets to a
node that has died. There are only a few ways to build that something: a pair of machines sharing a
floating address, routers spreading traffic across several nodes with equal-cost routes, and the
internet's routing system itself (anycast). Each has its own detection time, its own way of losing
connections, and its own failure modes — which are different from the load balancer's.

The idea this doc develops:

> **The mechanism that load-balances your load balancers decides two numbers: how long a dead node
> keeps receiving traffic, and how many connections die when the set of nodes changes. Design for
> both numbers explicitly, size the tier so the survivors can carry the load, and test it, because
> the redundancy you have not exercised is the redundancy that fails.**

This doc owns the **`R-`** scenarios, `R-01` to `R-07`. Global load balancing across sites — DNS,
anycast between data centres, failover between regions — is doc 11. On AWS, the managed load
balancers do everything in this doc for you, invisibly; doc 13 explains what that means.

---

## The load balancer as a single point of failure

A **single point of failure** is a component whose failure alone takes the whole service down. Put
one load balancer in front of 120 `docs-api` pods and you have replaced 120 points of failure, any
of which the load balancer can route around, with one that nothing can route around.

Larkspur lived with that for years. Until 2022, each data centre ran **one active-passive pair of
HAProxy machines** in front of everything (introduced here): one machine served all traffic, and the
other waited to take over. Look at what the single active machine was carrying in each data centre
by the time the design was retired ([doc 01](01-the-running-systems-and-their-numbers.md)'s per-site numbers):

```
Requests                         30,000 /s
Concurrent client connections    125,000
New connections                  2,600 /s
Full TLS handshakes              1,040 /s
```

A large machine can do all of that, so capacity was not the immediate reason to change. Three other
things were:

1. **Every failover dropped every connection.** HAProxy terminates TCP, so the 125,000 client
   connections lived on the active machine. When it died, they died, and all 125,000 clients
   reconnected to the standby within seconds — a reconnect storm ([doc 08](08-connections-timeouts-keepalive-and-draining.md)'s `C-03`) with a full TLS
   handshake each ([doc 09](09-tls-termination-and-security-at-the-load-balancer.md)'s `T-02`).
2. **Half the hardware did nothing.** The standby sat idle, so the tier ran at 50% utilisation at
   best, and the active machine's size was the ceiling for the whole data centre.
3. **The standby was never tested by real traffic** until the moment it was needed — `R-07`, the
   scenario this doc ends on.

This doc follows Larkspur's path: active-passive first, because it is still the right design in many
places and because its mechanism (a floating address) appears everywhere, then active-active with
routers, which is what Larkspur runs today.

---

## Active-passive: a floating address, VRRP and gratuitous ARP

### How a floating address works

A **floating IP address** (also called a virtual IP, or VIP — doc 00) belongs to the service rather
than to a machine. At any moment exactly one machine holds it. Clients connect to the VIP and never
learn which machine is behind it, so moving the VIP from one machine to another moves the service.

Two pieces of machinery make that move happen on an ordinary Ethernet network:

- **VRRP** (Virtual Router Redundancy Protocol) is how the two machines agree which of them holds
  the address. The machine holding it — the **master** — multicasts a small **advertisement** every
  *advertisement interval* (1 second by default). The **backup** listens. If the backup hears no
  advertisement for long enough, it concludes the master is dead and takes the address. Each machine
  has a **priority** from 1 to 254, and the higher priority wins when both are alive. On Linux the
  usual implementation is **keepalived**.
- **ARP** (Address Resolution Protocol) is how the router in front of the pair knows which physical
  network card owns an IP address: it asks "who has 203.0.113.10?", and the owner answers with its
  MAC (hardware) address, which the router caches. When the backup takes over the VIP, the router's
  cache still points at the dead master's MAC address. So the new master sends a **gratuitous ARP** —
  an unrequested announcement, "203.0.113.10 is at *my* MAC address" — which switches and routers
  use to update their tables immediately.

### Failover, step by step

```mermaid
sequenceDiagram
    participant R as Edge router
    participant P as haproxy-a, master, priority 150
    participant B as haproxy-b, backup, priority 100
    P->>B: VRRP advertisement, every 1 s
    P->>B: VRRP advertisement
    Note over P: t = 0 — haproxy-a loses power
    Note over B: no advertisement for 3 intervals plus skew
    B->>B: t ≈ 3.6 s — declares master down, adds VIP 203.0.113.10
    B->>R: gratuitous ARP — 203.0.113.10 is at haproxy-b's MAC address
    R->>R: updates ARP cache
    R->>B: packets for the VIP now go to haproxy-b
    Note over R,B: the 125,000 TCP connections lived on haproxy-a — clients get resets or timeouts and reconnect
```

### Deriving the failover time

VRRP defines how long the backup waits before declaring the master dead. It is three advertisement
intervals plus a small **skew** that depends on the backup's priority — so that, with several
backups, the highest-priority one acts first:

```
Skew time              = (256 − backup priority) ÷ 256 × advertisement interval
Master down interval   = 3 × advertisement interval + skew time

Larkspur's pair: interval 1 s, backup priority 100
  skew                 = (256 − 100) ÷ 256 × 1 s      = 156 ÷ 256 s    ≈ 0.61 s
  master down interval = 3 × 1 s + 0.61 s                              ≈ 3.61 s
Gratuitous ARP sent and processed                                      ≈ milliseconds
                                                                       ──────────
Traffic flowing to haproxy-b                                           ≈ 3.6 s after the failure
```

During those 3.6 seconds, packets for the VIP go to a dead machine:

```
Requests arriving during detection     30,000 /s × 3.6 s     ≈ 108,000 requests stalled or failed
Connections lost at the moment of failure                       125,000 (all of them)
Reconnects arriving at haproxy-b in the next few seconds        up to 125,000
```

You can shorten detection. VRRP version 3 allows advertisement intervals in hundredths of a second,
so 0.1-second advertisements give a master down interval of about `3 × 0.1 + 0.06 ≈ 0.36 s`. The
price is false failovers: a master that stalls for half a second — a long garbage-collection pause,
a CPU starved by a traffic spike, a busy network card — misses three advertisements, the backup takes
over while the master is still alive, and you have the next scenario.

A minimal keepalived configuration for the backup, with the details that matter annotated:

```
vrrp_script chk_haproxy {
    script "/usr/bin/killall -0 haproxy"   # is the HAProxy process alive?
    interval 1
    fall 2                                 # 2 failures → give up the VIP
    rise 2
}

vrrp_instance api_vip {
    state BACKUP
    interface eth0
    virtual_router_id 51
    priority 100                  # haproxy-a uses 150
    advert_int 1
    nopreempt                     # do not snatch the VIP back when haproxy-a returns
    unicast_peer {
        10.10.0.11                # haproxy-a — unicast avoids depending on multicast
    }
    virtual_ipaddress {
        203.0.113.10/32
    }
    track_script {
        chk_haproxy
    }
}
```

The `track_script` matters: without it, keepalived keeps the VIP on a machine whose HAProxy process
has crashed, because VRRP only checks that *keepalived* is alive. `nopreempt` matters too: without
it, a flapping primary takes the VIP back every time it recovers, and every move drops every
connection again.

### Split brain: both machines hold the address

VRRP decides who is master by *not hearing* the other side. If the advertisements stop arriving for
any reason other than the master's death — a switch change that blocks multicast, a firewall rule
that drops VRRP (it is IP protocol 112, which generic rules often forget), a misconfigured unicast
peer address — the backup concludes the master is dead and takes the address, while the master,
very much alive, keeps it. Two machines now claim `203.0.113.10`. Both send gratuitous ARPs; the
switch's MAC table flips between their ports; the router's ARP cache follows whichever spoke last.
Packets of a single TCP connection alternate between two machines, and the one that does not know
the connection answers with a reset. That is **split brain**, `R-01`, and it looks like random
connection resets with no pattern by client or backend.

Defences: send advertisements over a path that does not share failure modes with client traffic
(unicast over a dedicated link, or two paths); make each machine check that it can reach the
upstream gateway before claiming the address; and monitor from outside by asking *both* machines
whether they hold the VIP — "two masters" is an alert, not a log line.

### When gratuitous ARP is ignored

The new master's gratuitous ARP is a request, not a command, and not everything honours it. Some
routers and firewalls ignore unsolicited ARP replies as a defence against address spoofing; some
only update an existing entry when it expires. Many routers keep ARP entries for hours by default —
four hours is a common default; check yours. If the router ignores the announcement, it keeps
sending the VIP's traffic to the dead master's MAC address until its cache entry expires. That is a
**black hole**: no errors from anything, just packets disappearing, for as long as the cache lives.
That is `R-02`.

Two designs avoid depending on ARP updates. keepalived can give the VIP a **virtual MAC address**
that moves with it (`use_vmac`), so the router's cached MAC stays correct. Or you stop using layer-2
failover entirely and announce the VIP with a routing protocol, which is the next section.

⚠️ On cloud networks, layer-2 tricks generally do not work: AWS VPCs, for example, do not carry
multicast or honour gratuitous ARP for moving addresses. A floating address there is moved by an API
call — reassigning a secondary private IP or an Elastic IP from a keepalived notify script — which
takes seconds and depends on that API being available during the failure. On AWS the usual answer is
to let a managed load balancer do this (doc 13).

### When active-passive is the right design

Active-passive is simple, well understood and adequate when the whole service fits comfortably on
one machine, connections are short (so losing them all costs a few retries), and a few seconds of
failover is acceptable. Larkspur still uses a keepalived pair for its internal admin tools. Stop
here if that describes your service. Larkspur's public front door outgrew it for the three reasons
above.

---

## Active-active: ECMP and BGP across a tier of nodes

### Routers already know how to spread traffic

A router chooses where to send each packet by looking up the destination in its routing table. If
the table holds several routes to the same destination that are equally good, the router can use all
of them: **ECMP**, equal-cost multi-path routing. To keep each TCP connection on one path — so its
packets do not arrive out of order, and so a stateful device sees the whole connection — the router
**hashes** each packet's five-tuple (doc 02) and uses the hash to pick a path. All packets of a
connection hash the same, so they take the same path.

That is load balancing, done by hardware that is already in front of you. To use it for the
load-balancer tier, make every load-balancer node announce the VIP to the routers as a route to
itself. Nodes do that with **BGP** (Border Gateway Protocol), the routing protocol routers use to
tell each other which addresses they can reach. Each node runs a small BGP daemon — BIRD, FRR and
ExaBGP are common — that opens a BGP session to each edge router and announces "203.0.113.10/32 is
reachable via me". The router sees four equal routes and spreads flows across all four.

Recall Larkspur's data-centre stack from doc 01: two edge routers, four layer-4 nodes, twelve HAProxy
nodes. Every layer-4 node peers with both routers:

```mermaid
flowchart TB
    I["Internet"] --> R1["Edge router 1"]
    I --> R2["Edge router 2"]
    R1 -->|"ECMP over 4 next hops"| L1["L4 node 1"]
    R1 --> L2["L4 node 2"]
    R1 --> L3["L4 node 3"]
    R1 --> L4N["L4 node 4"]
    R2 -->|"ECMP over 4 next hops"| L1
    R2 --> L2
    R2 --> L3
    R2 --> L4N
    L1 & L2 & L3 & L4N -->|"consistent hash,\nencapsulated"| H["12 HAProxy nodes"]
    L1 -.->|"BGP session + BFD\nannounces 203.0.113.10/32"| R1
```

(Only one BGP session is drawn; each of the four layer-4 nodes has one to each router, eight in
all.)

Now every node carries traffic. There is no idle standby, the tier's capacity is the sum of its
nodes, and adding capacity means adding a node that announces the same route. What remains is the
question every load balancer faces, one level up: what happens when one of the four nodes dies?

---

## What happens when a layer-4 node dies

Two separate things must go right when L4 node 3 dies: the routers must **stop sending it flows**
(detection, below), and the flows must **land somewhere that can carry them on** (remapping, here).

### Plain ECMP rehashes most flows

The simplest ECMP implementation picks the next hop as `hash mod N`, where N is the number of next
hops. When N changes from 4 to 3, the modulo changes for almost every flow — exactly the problem doc
06 derives for cache keys, at a smaller N. Count it over the twelve possible values of `hash mod 12`
(twelve is the smallest number divisible by both 4 and 3, so it covers every combination):

```
hash mod 12:     0  1  2  3  4  5  6  7  8  9  10 11
next hop of 4:   0  1  2  3  0  1  2  3  0  1  2  3      (hash mod 4)
next hop of 3:   0  1  2  0  1  2  0  1  2  0  1  2      (hash mod 3)
same?            ✓  ✓  ✓  ·  ·  ·  ·  ·  ·  ·  ·  ·

Flows that keep their next hop      3 ÷ 12     = 25%
Flows that change next hop          9 ÷ 12     = 75%
  of which: were on the dead node              25%   (must move — unavoidable)
            were on a healthy node             50%   (moved for no reason — collateral)
```

(Real routers often implement ECMP with a table of hash buckets rather than a literal modulo, but if
the table is rebuilt from scratch when a next hop disappears, the effect is the same.) For Larkspur's
data centre:

```
Tracked flows per data centre (doc 01)                 125,000
On the dead node                     125,000 × 25%     = 31,250
Collateral: moved off healthy nodes  125,000 × 50%     = 62,500
Total flows arriving at an L4 node that has
  never seen them                                      = 93,750
```

### Resilient hashing moves only the dead node's flows

**Resilient hashing** keeps the bucket table and changes only the buckets that pointed at the dead
next hop. With 128 buckets over four nodes, each node owns 32. When node 3 dies, its 32 buckets are
handed out among the three survivors (about 11 each), and the other 96 buckets — and every flow in
them — stay exactly where they were:

```
Buckets reassigned        32 of 128        = 25%    (only the dead node's)
Flows moved               125,000 × 25%    = 31,250
Collateral                                 = 0
```

Many data-centre switches and routers support resilient hashing as an option, and Linux supports it
for its own ECMP routes (`ip nexthop` groups of `type resilient`, since kernel 5.13). Turn it on
wherever the router in front of a stateful tier offers it. The difference between plain and resilient
ECMP is `R-03`: 93,750 flows moved versus 31,250.

### Why moved flows can survive anyway

Here is the subtle part, and the reason Larkspur's layer-4 tier is built the way it is. A flow that
arrives at a different layer-4 node does not necessarily break. Recall from doc 03 what a layer-4
node does with a packet: it picks an HAProxy node, records the choice in its connection table, and
forwards the packet. A layer-4 node that receives a packet for a flow it has never seen must make
that choice *now* — and the flow survives only if it picks **the same HAProxy node** the old
layer-4 node picked, because that HAProxy node holds the TCP connection.

If the layer-4 nodes chose HAProxy nodes by something local — round robin, least connections — the
new node would pick differently and all 93,750 moved flows would be reset. Larkspur's layer-4 nodes
instead choose by **consistent hashing** of the five-tuple over the same list of HAProxy nodes
(Maglev-style, doc 03 and doc 06). Every layer-4 node computes the same answer for the same flow,
without talking to the others, so a flow that moves between layer-4 nodes lands on the same HAProxy
node and continues as if nothing happened.

That covers the collateral 62,500 flows, and most of the dead node's 31,250. It does not cover flows
that were placed *before the HAProxy list last changed*: for those, the hash now points somewhere
else, and only the dead node's connection table remembered the original choice. Those are the flows
doc 03 owns as `F-03` (the connection table is lost with the node) and `F-04` (layer-4 nodes disagree
after the backend set changed); sharing connection-table entries between layer-4 nodes is the
defence. `CS-6` in [doc 18](18-case-studies.md) is the night Larkspur learned this, when an L4 node
reboot reset about 31,000 connections.

So the two mechanisms protect different things. Resilient hashing at the router keeps flows **on
their layer-4 node**; consistent hashing and connection-table sharing in the layer-4 tier make flows
**survive moving** to a different one. Larkspur wants both, because each covers the other's gaps.

---

## Detecting a dead node: BGP timers and BFD

Remapping only begins when the routers decide the node is gone. If L4 node 3 is shut down cleanly,
its BGP daemon withdraws the route first and the routers react within a second or so. If it dies
hard — power loss, kernel panic — nothing tells the routers. They keep sending it a quarter of the
traffic until the BGP session times out.

A BGP session stays up as long as each side hears from the other within the **hold time**. Each side
sends **keepalive** messages, usually every third of the hold time. RFC 4271 suggests a hold time of
90 seconds, and many implementations default to 90 or 180 seconds — check yours. Work out what a
dead node costs while the routers wait:

```
Share of the data centre's flows hashed to the dead node        25%
Requests per second sent into the black hole    30,000 × 25%    = 7,500 /s

Hold time 90 s:     7,500 × 90 s       = 675,000 requests lost or stalled
Hold time 180 s:    7,500 × 180 s      = 1,350,000
```

Shortening the BGP timers to a few seconds is possible but crude: BGP runs in the router's general
control-plane CPU, and aggressive timers on many sessions cause false session drops when that CPU is
busy. The purpose-built tool is **BFD** (Bidirectional Forwarding Detection): a lightweight protocol
that sends tiny packets between the two ends many times a second — often handled in the router's
forwarding hardware — and tells BGP the moment the path stops answering. With BFD packets every
300 ms and a multiplier of 3:

```
BFD detection time      300 ms × 3        = 0.9 s
Requests lost           7,500 × 0.9 s     ≈ 6,750
Improvement over a 90 s hold time         675,000 ÷ 6,750    = 100×
```

The same arithmetic as [doc 07](07-health-checking-and-outlier-detection.md)'s health-check damage, one layer up: detection time multiplied by
traffic share is the cost of a failure. An FRR configuration on a layer-4 node, peering with one edge
router with BFD:

```
router bgp 65010
 neighbor 10.0.0.1 remote-as 65000
 neighbor 10.0.0.1 timers 10 30          ! keepalive 10 s, hold 30 s — a backstop, not the detector
 neighbor 10.0.0.1 bfd                   ! let BFD tear the session down fast
 address-family ipv4 unicast
  network 203.0.113.10/32
 exit-address-family
!
bfd
 peer 10.0.0.1
  receive-interval 300
  transmit-interval 300
  detect-multiplier 3
```

For **planned** maintenance, do not rely on detection at all: withdraw the route first (stop
announcing, or tell the routers with BGP's graceful-shutdown mechanism), wait until the routers have
moved the flows and new connections have stopped arriving, then take the node down.

### Flapping: when the route keeps coming and going

A route that is withdrawn and re-announced repeatedly — because a health check is flapping, because
BFD timers are too tight for a busy CPU, because a link is taking errors — is **flapping**, `R-04`.
Each flap is a remapping event. With plain ECMP, each one moves 75% of the data centre's flows; with
flows that cannot survive moving, each one resets them. Routers defend themselves against flapping
routes with **route flap damping**, which suppresses a route that changes too often for minutes at a
time — so a node that flaps a few times may then stay out of rotation long after it has recovered,
reducing the tier's capacity without anyone having decided to.

The defence is hysteresis in whatever drives the announcement: require several consecutive failures
before withdrawing and several consecutive successes before re-announcing (the `fall` and `rise` of
a health checker), and set BFD timers with margin for the worst CPU load the node sees.

---

## Announce only while the data plane works

BGP and BFD prove that the *control plane* between the node and the router is alive: the BGP daemon
answers, the BFD packets come back. They prove nothing about whether the node can actually forward
traffic. A layer-4 node can have a healthy BGP session on its external interface while:

- its packet-forwarding program has been unloaded or has crashed;
- its internal network card, the one that reaches the HAProxy tier, is down;
- its consistent-hash table is empty because it lost contact with service discovery.

In each case the routers keep sending it a quarter of the traffic, BFD keeps answering, and every
flow hashed to it disappears — not for 90 seconds, but until a human notices. That is `R-06`. If it
takes twenty minutes to notice at peak:

```
7,500 req/s × 1,200 s     = 9,000,000 failed requests
```

The fix is **health-gated announcement**: the node announces the VIP only while a local check proves
its data plane works end to end, and withdraws it the moment that check fails.

```mermaid
flowchart TB
    C["Every 1 s: send a probe through this node's\nown forwarding path to an HAProxy node"] --> Q{"3 failures\nin a row?"}
    Q -->|"no"| A["Keep announcing\n203.0.113.10/32"]
    Q -->|"yes"| G{"Would withdrawing leave\nfewer than 2 nodes announcing?"}
    G -->|"no"| W["Withdraw the route\nrouters remap within ~1 s"]
    G -->|"yes"| K["Keep announcing and page\n(failing open)"]
    W --> RISE["Re-announce only after\n3 successes in a row"]
```

```
Detection with a 1 s check and 3 failures      ≈ 3 s
Route withdrawal and router convergence        ≈ 1 s
Requests lost                                  7,500 × 4 s     ≈ 30,000   (instead of 9,000,000)
```

The check must exercise the real path — a probe that goes out through the same forwarding code and
the same internal interface as client traffic, and comes back from an HAProxy node — not merely
confirm that a process exists. ExaBGP, for example, ships a health-check helper built for this
pattern, and BIRD or FRR can be driven by a script that adds and removes the announcement.

⚠️ The guard in the middle of the diagram is not optional. If the check depends on something shared —
the HAProxy tier itself, or service discovery — then a failure of that shared thing makes *every*
layer-4 node's check fail at once, every node withdraws, and the data centre disappears from the
internet. Sometimes that is exactly right: the global load balancer then sends clients to the other
site (doc 11). But it should be a deliberate decision, because the other site must be able to carry
the whole load (`G-02`). It is the same reasoning as failing open when every backend looks unhealthy
([doc 07](07-health-checking-and-outlier-detection.md)'s `H-07`): a check that can take out the whole tier needs a rule for when not to obey it.

---

## Why two tiers: layer 4 in front of layer 7

Larkspur's stack has two tiers of load balancers, and it is fair to ask why. The routers can already
spread flows with ECMP. Why not have the twelve HAProxy nodes announce the VIP themselves and skip the
layer-4 tier?

Because **an HAProxy node terminates TCP**, so a flow that moves to a different HAProxy node is
always broken — there is no shared state that could carry a terminated TCP connection and its TLS
session to another machine. With ECMP straight to HAProxy, every change to the HAProxy set — a node
added for capacity, a node removed for a kernel patch, a node that crashes — remaps flows at the
router, and with plain ECMP that is 75% of flows for a 4-to-3 change and roughly `1 − 1/N` of them
for larger N, every one of which is reset. Even with resilient hashing, adding a node moves flows
onto it, and those flows break.

The layer-4 tier exists to absorb that. Its nodes do not terminate anything: they forward packets,
and any layer-4 node can carry any flow because they all compute the same consistent hash. The
routers only ever see four stable next hops, so the router-level remapping happens only when a
layer-4 node changes — rarely — and the layer-4 tier's consistent hashing keeps existing flows on
their HAProxy node when the *HAProxy* set changes. Division of labour:

- **Layer 4** is cheap per packet and sees only inbound traffic (with direct server return, doc 03):
  6 MB/s per node in doc 01. It provides a stable set of next hops and consistent placement.
- **Layer 7** does the expensive work — TLS, HTTP parsing, routing, retries — and is the tier you
  scale horizontally. Adding the thirteenth HAProxy node is a change to the layer-4 tier's hash
  list, not to the routers.

Two more practical reasons: routers support a limited number of ECMP next hops per route (the limit
is model-dependent), and every node that announces a route is a BGP session the network team has to
operate. Four sessions per router is easier than twelve, or forty.

When **not** to build two tiers: if your connections are short and your layer-7 tier is a handful of
nodes that rarely changes, ECMP straight to the proxies (with resilient hashing) or an active-passive
pair is simpler and adequate. And in the cloud, the provider's network load balancer is your layer-4
tier: AWS's NLB in front of proxies, or an ALB that does both internally, is this design without the
operations (doc 13).

---

## Sizing the tier for N−1

A redundant tier is only redundant if the survivors can carry the load when a node is lost. Designing
for that is called **N−1 sizing** (or N+1, counting the spare): the tier must handle peak traffic with
one node missing. It sounds obvious, and it is the most common way an apparently redundant tier fails,
because nobody re-checks the arithmetic as traffic grows.

### The HAProxy tier

Larkspur load-tested one HAProxy node and rated it at **3,000 requests per second** at 70% CPU
(introduced here). Per data centre, at peak:

```
Nodes up    Requests per node           Connections per node        vs 3,000 rating
12          30,000 ÷ 12  = 2,500        125,000 ÷ 12  ≈ 10,400      83%
11          30,000 ÷ 11  ≈ 2,727        125,000 ÷ 11  ≈ 11,364      91%
10          30,000 ÷ 10  = 3,000        125,000 ÷ 10  = 12,500      100%
 9          30,000 ÷ 9   ≈ 3,333        125,000 ÷ 9   ≈ 13,889      111%   ← overloaded
```

So the HAProxy tier survives one node lost comfortably and two at its rating. The trap is
**maintenance**: a hardware refresh that takes two nodes out for a week turns the tier into a
10-node tier with no spare, and the next failure at peak overloads the nine survivors. Sizing has to
count the nodes you will have *during* planned work, not the nodes on the diagram.

There is a bigger number hiding in the same table. If `dc-west` fails and the global load balancer
moves all traffic to `dc-east` (doc 11):

```
All 60,000 req/s on dc-east's 12 nodes      60,000 ÷ 12      = 5,000 per node   (167% of rating)
Nodes needed to carry it at the rating      60,000 ÷ 3,000   = 20
```

Within the data centre, the tier is sized for N−2. Across data centres, it has 12 of the 20 nodes a
site failover would need — 60% of what that failover asks of it. That is `G-02` in [doc 11](11-global-load-balancing-dns-anycast-and-gslb.md), and it is a deliberate business decision or an
accident — and you want to know which.

### The layer-4 tier

```
Nodes up    Requests per node          Flows per node               Inbound bytes per node
4           30,000 ÷ 4  = 7,500        125,000 ÷ 4  = 31,250        24 MB/s ÷ 4  = 6 MB/s
3           30,000 ÷ 3  = 10,000       125,000 ÷ 3  ≈ 41,667        24 MB/s ÷ 3  = 8 MB/s
2           30,000 ÷ 2  = 15,000       125,000 ÷ 2  = 62,500        24 MB/s ÷ 2  = 12 MB/s
```

(24 MB/s is the data centre's inbound traffic: 30,000 × 0.8 KB.) The layer-4 work is cheap enough that
the limit is usually the connection table's size or packets per second rather than CPU; check both
against the two-nodes-lost row.

### N−1 assumes the load spreads evenly

Every row above divides by the number of survivors, which assumes the dead node's load spreads evenly
across them. Whether it does depends on the hashing. Maglev-style hashing spreads a removed node's
flows nearly evenly across all survivors. A simple hash ring without enough virtual nodes hands a
removed node's whole share to its neighbour on the ring, which then carries *twice* its normal load
([doc 06](06-consistent-hashing-affinity-and-stateful-backends.md)'s `K-03`). Check the hashing before you trust the N−1 table — with a poor ring, the "one node
lost" row is really "one node at 200%".

---

## Anycast: the same address from more than one place

Everything above balanced traffic across nodes inside one data centre. The same BGP trick extends
across sites. With **anycast**, more than one site announces the *same* address to the internet, and
the internet's routing sends each client to whichever announcement is "closest" by routing metrics.
If a site withdraws its announcement — because it failed, or for maintenance — traffic flows to the
other sites with no DNS change and no client action, typically within seconds to tens of seconds as
routes propagate.

Larkspur today steers clients between `dc-east` and `dc-west` with DNS (doc 01), and anycast is the
alternative it evaluated. Anycast has failure modes of its own — the internet can change which site a
client reaches in the middle of a TCP connection (`G-05`), "closest" by routing is not always closest
by latency, and a site's capacity must match whatever share of the internet decides it is nearest.
Doc 11 covers anycast between sites, DNS-based global load balancing, and how each fails over.

---

## Testing failover

Every mechanism in this doc is a code path that runs only when something has failed. Code paths that
never run rot quietly: a standby whose certificate was never renewed, a layer-4 node whose BGP
configuration differs from its siblings', a keepalived priority edited on one machine and not the
other. You find out at the worst possible moment unless you find out on purpose.

What Larkspur tests, on a schedule, in each data centre, during business hours with people watching:

1. **Kill an HAProxy node hard** (power off, not a clean stop) at moderate traffic. Measure: time until
   the layer-4 tier stops sending it new flows, connections reset, error rate at the edge.
2. **Kill a layer-4 node hard.** Measure: BFD detection time as seen by the routers, flows remapped,
   connections reset (this is how resilient hashing and connection-table sharing are verified — the
   reset count should be near zero for flows that did not live on HAProxy nodes affected by recent
   changes).
3. **Break a layer-4 node's data plane while leaving BGP up** — unload the forwarding program, or down
   the internal interface. Measure: time until health-gated announcement withdraws the route.
4. **Fail over the admin keepalived pair** both ways, and check that the router's ARP entry moved.
5. **Drain a data centre** through the global load balancer at a quiet hour, and watch the surviving
   site's per-node load against the sizing table.

And between tests, keep drift from accumulating: every node in a tier is built from the same
configuration pipeline, with the same certificates, the same ticket keys, the same kernel settings;
the pipeline reports any node whose running configuration differs from the intended one. The
strongest defence against an untested standby is to have no standby at all — in an active-active tier
every node serves real traffic every second, so a broken node shows up as errors on real traffic
rather than as a surprise during a failover. Where a standby must exist, swap the roles on a schedule
(a planned monthly failover), so that the standby is the active machine half of the time.

---

## The load-balancer tier failure catalogue

| Group | Scenarios |
|---|---|
| Active-passive pairs | `R-01`, `R-02` |
| Active-active with routing | `R-03`, `R-04`, `R-06` |
| Capacity and operations | `R-05`, `R-07` |

### R-01 · Active-passive split brain

**What you see.** Random TCP resets and stalled connections on a VIP, with no pattern by client or
backend, starting suddenly. Both machines of the pair show themselves as master. The upstream switch
logs MAC-address moves ("MAC flapping") for the VIP's address.

**Mechanism.** VRRP advertisements stop reaching the backup while the master is still alive —
multicast blocked, protocol 112 dropped by a firewall, a wrong unicast peer, a broken link between the
two — so the backup takes the VIP and both claim it. Packets of one connection alternate between two
machines, and the one that does not know the connection resets it. Described in the active-passive
section.

**Confirm it.** On each machine, `ip addr show` for the VIP and keepalived's log of state changes; if
both hold it, this is split brain. On the switch, the MAC table entry for the VIP alternating between
two ports.

**Recover.** Stop keepalived (or remove the VIP) on one machine — the one *not* holding most of the
connections, if you can tell — so only one claims the address, then fix the advertisement path before
starting it again. ⚠️ Restarting both at once can hand the VIP to the machine with the stale state and
drops every connection on the other.

**Prevent.** Advertisements over a path that does not share failure modes with client traffic
(unicast, dedicated or redundant link), gateway-reachability checks before claiming the address, and
an external monitor that alerts when both machines hold the VIP. Cost: a second network path and a
monitor.

### R-02 · Gratuitous ARP not honoured → black hole after failover

**What you see.** keepalived reports a clean failover, the new master holds the VIP and is healthy,
and traffic to the VIP has stopped entirely — no errors, no connections, nothing — until it recovers
on its own, sometimes hours later, or until someone clears the router's ARP cache.

**Mechanism.** The router ignores unsolicited ARP announcements (anti-spoofing) or does not update an
existing entry, so it keeps sending the VIP's traffic to the dead master's MAC address until its ARP
entry expires — four hours is a common default. On cloud networks, gratuitous ARP is not honoured at
all.

**Confirm it.** On the router, show the ARP entry for the VIP and compare its MAC address with the new
master's interface. A packet capture on the new master shows no traffic for the VIP arriving.

**Recover.** Clear the ARP entry for the VIP on the router (and on any firewall between the router and
the pair).

**Prevent.** A virtual MAC address that moves with the VIP (keepalived `use_vmac`), router
configuration that accepts gratuitous ARP from the pair's ports, or BGP announcement instead of
layer-2 failover. Test failover in both directions and check the router's ARP table each time. Cost:
network-team involvement, once.

### R-03 · ECMP rehash on L4 node failure moves most flows

**What you see.** When one layer-4 node fails or is removed, connection resets spike across the whole
data centre — not just for clients that were on that node — and long-lived connections (Sync agents,
HTTP/2 sessions) reconnect in a burst.

**Mechanism.** Plain ECMP picks a next hop by `hash mod N`; going from 4 to 3 next hops moves 75% of
flows, 50% of them from healthy nodes. For Larkspur's 125,000 flows per data centre, 93,750 land on a
layer-4 node that has never seen them, versus 31,250 with resilient hashing. Moved flows survive only
if the layer-4 tier's consistent hashing and connection-table sharing agree on the HAProxy node
(`F-03`, `F-04` in [doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md)). Derived in the
node-failure section.

**Confirm it.** Compare per-node flow counts on the surviving layer-4 nodes before and after: if the
survivors' counts jumped by far more than a third of the dead node's flows each, flows moved off
healthy nodes too. Check the router's ECMP configuration for a resilient-hashing option. Count resets
at the HAProxy tier against the time of the change.

**Recover.** Nothing to undo — the remapping has happened. Expect the reconnect burst and make sure the
reconnect path can absorb it ([doc 08](08-connections-timeouts-keepalive-and-draining.md)'s `C-03`). ⚠️ Do not bring the failed node straight back during
peak: re-adding it is another rehash of the same size.

**Prevent.** Resilient hashing on the routers; consistent hashing plus connection-table sharing in the
layer-4 tier; planned removals done by withdrawing the route first. Cost: router support for resilient
hashing, and the state-sharing machinery in the layer-4 tier.

### R-04 · BGP flapping

**What you see.** A layer-4 node's route appears and disappears repeatedly; each change brings a burst
of resets or a latency blip across the data centre. Later, the node is healthy but carries no traffic,
because the routers have suppressed its route.

**Mechanism.** Something toggles the announcement — a flapping health check, BFD timers too tight for
the node's worst CPU load, a link with errors. Each change remaps flows (75% with plain ECMP), and
route flap damping on the routers may then suppress the route for minutes, silently reducing the
tier's capacity.

**Confirm it.** Router logs of BGP session or route state changes for that neighbour, with timestamps
matching the resets; BFD session-down events; route-damping status for the prefix on the routers; the
node's health-check history.

**Recover.** Withdraw the node's announcement deliberately and leave it out until the cause is fixed —
a node that is out is better than a node flapping in and out. Clear damping on the routers only once
it is stable.

**Prevent.** Hysteresis (several failures to withdraw, several successes to re-announce), BFD timers
with margin, and alerts on announcement changes per hour. Cost: slightly slower reaction to genuine
failures.

### R-05 · Tier sized for N, not N−1

**What you see.** One load-balancer node fails at peak and the survivors overload: latency rises
across all traffic, connections queue, handshakes time out, and the failure spreads from one node to
the tier.

**Mechanism.** The tier had no spare at the moment of failure — sized without headroom, or with
headroom eaten by growth or by nodes out for maintenance. Larkspur's 12 HAProxy nodes at 3,000 req/s
each survive two losses; with two out for a hardware refresh, a third loss puts 3,333 req/s on each of
nine nodes (111%). A site failover puts 5,000 on each (167%). Uneven redistribution (a poor hash ring)
makes it worse. Derived in the sizing section.

**Confirm it.** Per-node load against the tested rating at the time of the incident, and the count of
nodes in service (including any in maintenance).

**Recover.** Shed load at the edge — reject lower-priority traffic or rate-limit — to protect the rest,
and return maintenance nodes to service. ⚠️ Adding a new node mid-incident helps only if it can take
traffic without moving existing flows; adding it to a plain-ECMP router is another rehash.

**Prevent.** Size for peak with N−1 (or N−2) *including* planned maintenance, re-check every quarter
against measured traffic, alert when the tier can no longer survive losing its largest node, and check
that the hashing spreads a dead node's load evenly. Cost: idle headroom — at Larkspur's rating, two
nodes in twelve that exist only to be lost.

### R-06 · Node keeps announcing its route while its data plane is broken

**What you see.** A fixed fraction of connections to the data centre fail or hang — about a quarter,
with four layer-4 nodes — while every BGP and BFD session is up and every dashboard about the
load-balancer tier's control plane is green.

**Mechanism.** The node's control plane (BGP daemon, BFD) is alive, so the routers keep sending it
flows, but its forwarding path is broken — forwarding program unloaded, internal interface down,
empty hash table. At 7,500 requests per second, twenty minutes before a human notices is 9,000,000
failed requests. Described in the announcement section.

**Confirm it.** Probe through each layer-4 node individually (from a test client whose flows you can
steer, or from the node itself through its own forwarding path); one fails and the others pass. Look
for a node whose forwarded-packet counter has stopped while its received-packet counter has not.

**Recover.** Withdraw that node's announcement by hand (stop the BGP daemon or remove the network
statement), confirm the routers have three next hops, then investigate.

**Prevent.** Health-gated announcement with a check that exercises the real forwarding path, a
minimum-announcers guard so a shared-dependency failure cannot withdraw every node, and hysteresis.
Cost: building and maintaining the check, and deciding explicitly when the whole site should
withdraw.

### R-07 · Untested standby and configuration drift

**What you see.** A failover happens — planned or not — and the standby, or the node that takes over,
fails in a new way: an expired certificate (`T-01`), an older HAProxy configuration missing a route, a
smaller connection-tracking table ([doc 02](02-the-network-underneath-packets-connections-and-tuples.md)'s `W-02`), different ticket keys so nothing resumes
(`T-02`), a keepalived priority that makes it give the VIP straight back.

**Mechanism.** The standby carries no traffic, so nothing reveals that its configuration has drifted
from the active node's. Every manual change made to "the load balancer" was made to the active one.

**Confirm it.** Compare running configuration, certificate expiry dates, ticket-key checksums and
kernel settings across every node in the tier, active and standby. A configuration pipeline that
reports drift answers this before the incident.

**Recover.** Fail back to the previous active node if it is healthy; otherwise fix the specific
difference on the new active one. Then compare the whole configuration, because one difference is
rarely the only one.

**Prevent.** Build every node from one pipeline; report drift continuously; prefer active-active so
every node serves real traffic; where a standby must exist, swap roles on a schedule; run the failover
tests in the previous section regularly, with people watching. Cost: test time, and the discipline of
never editing one node by hand.

---

## What to take away

1. **The load balancer must itself be load-balanced,** and the mechanism you choose — a floating
   address, ECMP with BGP, anycast — decides how long a dead node keeps receiving traffic and how many
   connections die when the node set changes.
2. **An active-passive pair fails over in about 3.6 seconds with default VRRP timers** (three
   one-second advertisements plus skew) and drops every connection the active machine held. Faster
   timers trade detection time for false failovers.
3. **Split brain and ignored gratuitous ARP are the pair's two characteristic failures.** Advertise
   over a path independent of client traffic, monitor for two masters, and do not depend on routers
   honouring ARP announcements — use a virtual MAC or a routing protocol.
4. **Active-active with ECMP uses every node and makes capacity additive,** but plain ECMP's
   `hash mod N` moves 75% of flows when four next hops become three; resilient hashing moves only the
   dead node's 25%.
5. **Consistent hashing in the layer-4 tier makes moved flows survive,** because every layer-4 node
   picks the same layer-7 node for the same flow; connection-table sharing covers the flows placed
   before the layer-7 set last changed.
6. **Detection time multiplied by traffic share is the cost of a dead node.** A 90-second BGP hold time
   loses 675,000 requests at Larkspur's peak; BFD at 300 ms × 3 loses about 6,750.
7. **A healthy BGP session does not mean a working data plane.** Announce the VIP only while a check
   through the real forwarding path passes, and guard against a shared failure withdrawing every node.
8. **Two tiers exist because layer-7 nodes terminate TCP.** The layer-4 tier gives the routers a stable
   set of next hops and keeps flows on their layer-7 node as the layer-7 tier scales.
9. **Size for N−1 including the nodes out for maintenance, and check that a dead node's load spreads
   evenly.** Larkspur's HAProxy tier survives two losses within a site, and is sized for 60% of what a
   full site failover would ask of it.
10. **Redundancy that is never exercised fails when needed.** Kill nodes on purpose, on a schedule, and
    keep every node built from the same pipeline so standbys cannot drift.

Next: [11-global-load-balancing-dns-anycast-and-gslb.md](11-global-load-balancing-dns-anycast-and-gslb.md),
which takes the same question up one more level — what happens when a whole site fails — and derives
how long DNS and anycast take to move clients to the survivor.
