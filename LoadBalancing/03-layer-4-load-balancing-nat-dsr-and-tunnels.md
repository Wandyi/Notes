# Layer-4 Load Balancing: NAT, Direct Server Return and Tunnels

A layer-4 load balancer never reads a request. It sees packets — addresses, ports, TCP flags — picks
a backend for each new flow, and sends every later packet of that flow to the same place. That
sounds like a small job, and per packet it is: a lookup and a rewrite. But *which* fields it
rewrites decides three things that matter enormously in production: whether the return traffic
has to come back through the balancer, whether the backend can see who the client is, and what
happens to every open connection when a balancer node dies or the set of backends changes.

This doc teaches the four ways a layer-4 balancer can forward a packet — destination NAT, full NAT,
direct server return, and encapsulation — then the connection table every one of them keeps, then
why a tier of layer-4 nodes behind ECMP must make the *same* choice for the same flow, which is the
design idea behind Google's Maglev and Facebook's Katran. It uses Larkspur's data-centre layer-4
tier from [doc 01](01-the-running-systems-and-their-numbers.md) throughout: four nodes per site,
each forwarding to twelve HAProxy nodes with encapsulation and direct server return. The tables,
tuples and MTU facts come from [doc 02](02-the-network-underneath-packets-connections-and-tuples.md).

The central idea:

> **A layer-4 balancer is a packet rewriter with a memory. The forwarding mode decides what it
> rewrites, which direction of traffic it must see, and what the backend learns about the client;
> the memory — the connection table — decides what breaks when anything changes.**

The scenarios this doc owns are prefixed **`F-`** (layer-4 **f**orwarding).

---

## The job, for one packet

Take one packet from a client to Larkspur's API in `dc-east`:

```
(TCP, 198.51.100.7:51234 → 203.0.113.10:443)   SYN
```

`203.0.113.10` is the **VIP** — the virtual IP that belongs to `api.larkspur.example`, not to any
machine. The edge routers deliver it to one of four layer-4 nodes. That node must do four things:

1. **Recognise the flow.** Look up the five-tuple in its connection table. Is this a flow it has
   already placed?
2. **Choose a backend** if it is new — here, one of twelve HAProxy nodes.
3. **Rewrite the packet** so that the network delivers it to that backend.
4. **Remember the choice,** so that the next packet of the same flow goes to the same backend.

Steps 1, 2 and 4 are the same for every layer-4 balancer. Step 3 is where they differ, and there
are exactly four options.

---

## Mode 1 — Destination NAT: rewrite the destination address

### How it works

The simplest rewrite is to change the packet's **destination IP** (and optionally the port) from
the VIP to the chosen backend's address:

```
in:   198.51.100.7:51234 → 203.0.113.10:443
out:  198.51.100.7:51234 → 10.20.1.17:443        (HAProxy node 7)
```

The backend receives a normal packet addressed to itself, with the real client address as the
source. It replies:

```
reply:  10.20.1.17:443 → 198.51.100.7:51234
```

### Why the reply must come back through the balancer

That reply cannot go straight to the client. The client sent its SYN to `203.0.113.10`; a SYN-ACK
from `10.20.1.17` does not match any connection the client knows about, so the client's kernel
answers with RST. The reply has to pass back through the layer-4 node, which rewrites the
*source* from `10.20.1.17` back to the VIP (this "un-NAT" is why the table entry must record the
original destination).

The usual way to force that is to make the balancer the backends' **default gateway**, so every
packet they send to the outside world goes through it. That works, and it is how Linux IPVS's NAT
mode (`-m`, "masquerading") is normally deployed. It has two costs:

- **The balancer carries both directions.** For Larkspur's per-node numbers, responses are 2.2 KB
  against 0.8 KB requests:

  ```
  Inbound per L4 node (doc 01):     30,000 × 0.8 KB ÷ 4       =  6.0 MB/s
  Outbound if replies return:       30,000 × 2.2 KB ÷ 4       = 16.5 MB/s
  Total per node:                                               22.5 MB/s  (3.75× the inbound alone)
  ```

  For Larkspur that is still small. For a service that serves video or large downloads, where
  responses are thousands of times larger than requests, it decides the size of the whole tier.
- **The backends' routing is captured.** Every backend must route through the balancer, which
  constrains network design and makes the balancer a routing dependency for all outbound traffic,
  not just responses.

Destination NAT preserves the client IP, needs no changes on the backend, and allows port
translation (VIP port 443 to backend port 8443). Its weakness is the return path.

---

## Mode 2 — Full NAT: rewrite both addresses

### How it works

**Full NAT** (also called **SNAT** mode, or "two-arm" mode) rewrites the destination *and* the
source. The source becomes one of the balancer's own addresses:

```
in:    198.51.100.7:51234 → 203.0.113.10:443
out:   10.20.0.2:40001    → 10.20.1.17:443      (source is now the L4 node itself)
reply: 10.20.1.17:443     → 10.20.0.2:40001     (routes back to the L4 node naturally)
```

Because the backend replies to the balancer's own address, the reply returns through the balancer
by ordinary routing. No gateway tricks, no special backend configuration, and the balancer and
backends can be in different networks. This is why full NAT is the most common mode for software
balancers that are dropped into an existing network — and why every TCP proxy (HAProxy in
`mode tcp`, NGINX `stream`) behaves this way by nature: a proxy opens its own connection from its
own address.

### What it costs: the client's address, and ports

Full NAT has two costs that follow directly from doc 02:

1. **The backend no longer sees the client's IP address.** Every connection appears to come from
   the balancer's few addresses. Rate limiting by client IP, geolocation, fraud scoring, and audit
   logs that must record who did something all break. For Larkspur this is not cosmetic: the
   e-signature audit trail must record the signer's IP address. That is `F-01`; the PROXY protocol
   section below is the standard fix.
2. **The balancer consumes source ports.** Each connection to a given backend IP and port needs a
   unique source port on the balancer's address — exactly the ephemeral-port arithmetic of doc 02's
   `W-01`, now on the balancer. With one SNAT address and the default range, a balancer can hold at
   most 28,232 concurrent tuples toward each backend address and port; full-NAT balancers therefore
   use a pool of SNAT addresses and manage the port space themselves.

---

## Mode 3 — Direct server return: rewrite only the MAC address

### The idea

Destination NAT made the backend's reply come back through the balancer only because the reply's
source address was wrong. What if the backend could reply *from the VIP itself*? Then the reply
would match the client's connection, and it could go straight to the client by any route.

That is **direct server return (DSR)**. The balancer does not change the IP header at all. It
changes only the layer-2 **MAC address** — the hardware address that delivers a frame across one
Ethernet segment — to the chosen backend's:

```
in:   dst MAC = L4 node 2,     IP 198.51.100.7:51234 → 203.0.113.10:443
out:  dst MAC = HAProxy 7,     IP 198.51.100.7:51234 → 203.0.113.10:443   (IP header untouched)
```

The frame arrives at HAProxy node 7 with an IP destination of `203.0.113.10`. Normally a machine
discards packets for addresses it does not own, so the backend must be configured to own the VIP —
without announcing that it owns it.

### The backend's half: VIP on loopback, and staying quiet about it

Each backend adds the VIP to its **loopback interface** (`lo`), which makes the kernel accept
packets addressed to it. But if every backend on the segment answered ARP requests for the VIP —
**ARP** is how a machine asks "who has 203.0.113.10?" on a local segment — the router would send
client traffic directly to whichever backend answered last, bypassing the balancer entirely. Two
sysctls stop that:

```bash
# On every DSR backend (HAProxy node)
ip addr add 203.0.113.10/32 dev lo

# Answer ARP only for addresses configured on the interface the request arrived on (not lo)
sysctl -w net.ipv4.conf.all.arp_ignore=1
# When sending ARP, use the interface's own address as the source, never the VIP
sysctl -w net.ipv4.conf.all.arp_announce=2
```

⚠️ Get either wrong and the failure is confusing rather than total: some traffic bypasses the
balancer, or the router's ARP cache flips between machines, depending on timing. That is `F-02`.

The reply leaves the backend with source `203.0.113.10` and goes to the backend's normal default
gateway — the edge router — and from there to the client. The layer-4 node never sees it.

### What DSR buys and what it costs

DSR is the reason doc 01's layer-4 nodes move only **6 MB/s** each: they carry the inbound
direction only. For any service with large responses, that is the difference between a layer-4
tier sized for requests and one sized for responses.

The costs:

- **Layer-2 adjacency.** Rewriting only the MAC works only if the balancer and every backend share
  an Ethernet segment. Data-centre networks built on routed layer 3 between racks do not allow
  that, which is what mode 4 solves.
- **No port translation.** The IP and TCP headers are untouched, so the backend must listen on the
  same port as the VIP.
- **The balancer sees only half the conversation.** It sees the client's SYN, ACKs and FIN, but
  never the server's SYN-ACK or FIN. It must infer the connection's state from one direction, which
  is why DSR balancers use generous idle timers and why anything that needs both directions — TLS
  termination, HTTP inspection, TCP-level health inference — is impossible in this mode.
- **Asymmetric routing by design.** Any stateful firewall on only one leg drops the flow (`W-06` in
  doc 02).

---

## Mode 4 — Encapsulation: wrap the packet in another packet

### How it works

**Encapsulation** keeps DSR's best property — the inner packet is untouched, so the backend can
reply from the VIP directly — and removes its layer-2 restriction. Instead of rewriting the MAC,
the balancer wraps the whole packet inside a new IP header addressed to the backend:

```
outer IP:  10.20.0.2 → 10.20.1.17        protocol 4 (IP-in-IP)
inner IP:  198.51.100.7:51234 → 203.0.113.10:443   (exactly as the client sent it)
```

The outer packet is an ordinary routed packet, so it crosses any layer-3 network. The backend has a
tunnel interface that strips the outer header and hands the inner packet to the kernel, which
accepts it because the VIP is on loopback. The reply goes directly to the client, as with DSR.

Three encapsulations are common:

- **IP-in-IP** — an extra 20-byte IPv4 header. Simplest; used by IPVS's tunnel mode (`-i`) and by
  Katran by default.
- **GRE** (Generic Routing Encapsulation) — 24 bytes or more. Google's Maglev used GRE.
- **GUE** (Generic UDP Encapsulation) — an outer IP header, an 8-byte UDP header and a small GUE
  header. Wrapping in UDP lets the balancer choose the outer UDP source port from a hash of the
  inner flow, so the backend's network card can spread different flows across CPU cores (receive
  side scaling hashes the outer headers, and plain IP-in-IP gives every flow from one L4 node the
  same outer header).

**Larkspur's layer-4 tier uses IP-in-IP with direct server return**: its L4 nodes and HAProxy nodes
sit in different racks with routed links between them, so pure MAC rewriting is impossible, and DSR
keeps the 2.2 KB responses off the L4 tier.

### What encapsulation costs

- **Extra bytes on every inbound packet** — 20 for IP-in-IP. A client that sends a full 1,500-byte
  packet produces a 1,520-byte packet between the L4 node and HAProxy. If that internal link has a
  1,500-byte MTU, the packet must be fragmented or dropped. That is `F-05`, below.
- **Backend configuration.** A tunnel interface, and the reverse-path filter relaxed on it:

  ```bash
  # On every HAProxy node receiving IP-in-IP
  modprobe ipip
  ip link set tunl0 up
  ip addr add 203.0.113.10/32 dev lo
  sysctl -w net.ipv4.conf.tunl0.rp_filter=0
  sysctl -w net.ipv4.conf.all.rp_filter=0
  ```

  ⚠️ The decapsulated packet arrives on `tunl0` with the *client's* source address, and the route
  back to the client leaves by the main interface — exactly the situation strict reverse-path
  filtering (doc 02) treats as spoofing. Linux uses the **maximum** of `conf.all.rp_filter` and the
  interface's own value, so setting only `tunl0` to 0 does nothing if `all` is 1.

### The four modes side by side

```mermaid
flowchart TB
    C["Client\n198.51.100.7"] --> LB["L4 node"]
    LB -->|"1. DNAT\nrewrite dst IP"| B1["Backend\nreplies via L4 node"]
    LB -->|"2. Full NAT\nrewrite src and dst"| B2["Backend\nsees L4 node IP"]
    LB -->|"3. DSR\nrewrite dst MAC"| B3["Backend, same L2\nVIP on lo"]
    LB -->|"4. Encapsulate\nouter IP header"| B4["Backend, any L3\ndecap, VIP on lo"]
    B1 -->|"reply through L4"| LB
    B3 -->|"reply direct"| C
    B4 -->|"reply direct"| C
```

| | Destination NAT | Full NAT | DSR (MAC rewrite) | Encapsulation + DSR |
|---|---|---|---|---|
| Rewrites | destination IP | source and destination IP | destination MAC | adds outer IP header |
| Return path | through the balancer | through the balancer | direct to client | direct to client |
| Backend sees client IP | yes | no (needs PROXY protocol) | yes | yes |
| Network requirement | balancer is backends' gateway | none | same layer-2 segment | routed; tunnel on backend |
| Port translation | yes | yes | no | no |
| Balancer sees | both directions | both directions | inbound only | inbound only |
| Typical use | IPVS NAT mode | software balancers, TCP proxies, cloud NAT-style balancers | classic IPVS DR | Maglev, Katran, Larkspur |

**When not to bother:** if your responses are small and your traffic modest, full NAT plus the PROXY
protocol is the simplest thing that works, and you should stop there. DSR and encapsulation pay
for themselves when responses are large, when the balancer tier must be cheap per byte, or when the
backends must see the client's address without application changes.

---

## The connection table, and why hashing alone is not enough

### Why remember anything at all?

If the balancer chose each flow's backend by hashing the five-tuple over the backend list, every
packet of a flow would hash to the same backend and no memory would be needed. That works — until
the backend list changes. Add a thirteenth HAProxy node, and the hash of some existing flows now
points somewhere new. Their next packet goes to an HAProxy node that has never seen the connection,
and that node answers with RST.

So every layer-4 balancer keeps a **connection table**: the five-tuple of every flow it has
placed, mapped to the backend it chose. The hash (or any algorithm) is consulted only for flows not
yet in the table; established flows follow the table, and survive backend-list changes.

```
key:    (TCP, 198.51.100.7, 51234, 203.0.113.10, 443)
value:  backend = HAProxy 7 (10.20.1.17), last seen = 14:02:31.118
```

### What a table entry costs, and how many there are

An entry is small: a five-tuple key, a backend index, a timestamp, and some hash-table overhead.
Linux IPVS keeps a richer per-connection structure of a few hundred bytes; an XDP balancer such as
Katran keeps a compact entry of the order of 100 bytes in an eBPF map. This doc uses **300 bytes**
for IPVS and **100 bytes** for a compact design (both introduced here; measure your own).

Entries outlive connections, because a DSR balancer sees only the client's side of the close and
must wait to be sure the flow is finished. IPVS's default timers are 900 s for established TCP,
120 s after a FIN, and 300 s for UDP (check yours with `ipvsadm -L --timeout`). For a Larkspur L4
node at peak:

```
Live flows per L4 node (doc 01):     125,000 ÷ 4                  ≈ 31,250
New flows per L4 node:               2,600 /s ÷ 4                 =    650 /s
Closed flows still in the table:     650 /s × 120 s               = 78,000
                                                                   ───────
Entries per L4 node                                              ≈ 109,250

IPVS-style, 300 B each:              109,250 × 300 B              ≈ 33 MB
Compact, 100 B each:                 109,250 × 100 B              ≈ 11 MB
```

Again the memory is trivial; the *count* under attack is not. A SYN flood creates an entry per
spoofed SYN:

```
1,000,000 spoofed SYNs/s × ~60 s half-open entry life             = 60,000,000 entries
  at 300 B each                                                    ≈ 18 GB
```

That is why modern layer-4 balancers implement the table as a **bounded LRU cache** (least recently
used entries are evicted first) rather than an unbounded table: under a flood they evict entries
instead of exhausting memory, and they rely on the next property — consistent choice — to make an
evicted flow's next packet still land on the right backend. Doc 02's `W-07` is the same flood
against the kernel's half-open queue.

---

## Why layer-4 nodes behind ECMP must choose consistently

### The tier, and how packets reach a node

One layer-4 node is a single point of failure, so Larkspur runs four per data centre. The edge
routers spread flows across them with **ECMP** (equal-cost multi-path): the router sees four
equally good next hops for the VIP and hashes each packet's five-tuple to pick one. All packets of
one flow hash the same way, so normally a flow sticks to one L4 node. Doc 10 covers how routers
learn about the nodes (BGP) and how they rehash.

### The naive tier: each node chooses independently

Suppose each L4 node runs IPVS with a **weighted least-connection** scheduler and keeps its own
table. Each node places new flows on whichever HAProxy node *it* thinks has the fewest connections.
This works perfectly in steady state: every flow stays on one L4 node, which remembers where it
sent it.

Now L4 node 2 reboots. Its routes are withdrawn, and the routers rehash its 31,250 flows onto the
three survivors. The next packet of each flow — a mid-connection ACK or data packet — arrives at a
node with no table entry for it. One of two things happens:

- By default IPVS creates entries only on a SYN (`net.ipv4.vs.sloppy_tcp = 0`), so the packet
  matches nothing and the connection dies.
- With `sloppy_tcp = 1`, the node schedules the flow afresh — on whichever HAProxy node *it* thinks
  is least loaded. The chance that is the original HAProxy node is 1 in 12:

  ```
  Flows reset when an L4 node dies:   31,250 × (11 ÷ 12)          ≈ 28,600
  ```

And it is worse than one node's worth, because when the routers rehash they may also move flows
*between surviving nodes* (doc 10's `R-03`), and each of those moves is another lost table entry.
This is `F-03`, and the reboot in case study `CS-6` ([doc 18](18-case-studies.md)), which reset about
31,000 connections while `dc-west`'s tier still used independent least-connection scheduling.

### The fix: every node computes the same answer

The fix is to make the choice a **pure function of the five-tuple and the backend set**, identical
on every node. Then it does not matter which L4 node a packet reaches: every node, with or without a
table entry, picks the same HAProxy node. The table becomes a cache that protects flows when the
*backend set* changes, and consistent hashing protects them when the *L4 node set* changes.

The function must also move as few flows as possible when the backend set changes, which is what
**consistent hashing** provides (doc 06 derives it). Google's **Maglev** uses a specific variant: a
lookup table of a prime size, 65,537 slots, filled so that each backend owns about the same number
of slots and a backend change reassigns close to the minimum:

```
Slots per HAProxy node:           65,537 ÷ 12                     ≈ 5,461
Add a 13th node:                  65,537 ÷ 13                     ≈ 5,041 each
Share of slots that change owner  ≈ 1 ÷ 13                        ≈ 7.7%
```

```mermaid
flowchart LR
    R1["Edge router 1"] -->|"ECMP hash"| N1["L4 node 1"]
    R1 -->|"ECMP hash"| N2["L4 node 2"]
    R2["Edge router 2"] -->|"ECMP hash"| N3["L4 node 3"]
    R2 -->|"ECMP hash"| N4["L4 node 4"]
    subgraph SAME["Every node: local LRU table, then the same Maglev table"]
        N1
        N2
        N3
        N4
    end
    N1 & N2 & N3 & N4 -->|"same tuple → same choice"| H["HAProxy 1 … 12"]
```

### What this design looks like in practice

The design shared by Maglev, Facebook's **Katran**, and most modern software layer-4 balancers:

- **Stateless-looking nodes behind ECMP.** Each node announces the VIP to the routers over BGP;
  adding a node adds capacity, and losing one moves its flows to nodes that compute the same
  answers.
- **Consistent hashing over the backend set**, plus a **local** connection table (an LRU cache) so
  that flows survive backend changes on the node that owns them. Tables are not synchronised between
  nodes; consistency comes from the shared hash function and a shared view of which backends are
  healthy.
- **A fast packet path.** Katran runs as an **XDP** program — **eBPF** code the kernel runs in the
  network driver, before it allocates any socket buffer — so a packet is looked up, encapsulated
  and sent back out of the same card without entering the normal network stack. Such forwarders
  handle on the order of millions of packets per second per core (check published benchmarks for
  your card and kernel).
- **Encapsulation to backends** (IP-in-IP or GUE for Katran, GRE for Maglev) and **DSR** for
  replies.
- **Health checking** done by each node, or by a shared component, feeding the backend set.
  Disagreement between nodes about which backends are healthy is a source of `F-04`.

**Linux IPVS** is the classic in-kernel layer-4 balancer and remains widely used (it is also one of
kube-proxy's modes, doc 12). It supports all three kernel modes — NAT (`-m`), direct routing (`-g`)
and IP-in-IP tunnelling (`-i`) — and, since Linux 4.18, a Maglev-hash scheduler (`mh`) that gives
the consistent choice described above:

```bash
# On each L4 node: VIP 203.0.113.10:443, Maglev hashing over the full tuple, IP-in-IP to HAProxy
ipvsadm -A -t 203.0.113.10:443 -s mh -b mh-port      # mh-port: hash includes the source port
ipvsadm -a -t 203.0.113.10:443 -r 10.20.1.11:443 -i -w 1
ipvsadm -a -t 203.0.113.10:443 -r 10.20.1.12:443 -i -w 1
# ... one line per HAProxy node, identical order and weights on all four L4 nodes
sysctl -w net.ipv4.vs.sloppy_tcp=1     # schedule mid-flow packets (consistent hash makes this safe)
```

⚠️ Without `mh-port`, the hash uses only the source address, so all of Halvorsen's 6,000 requests
per second from three NAT addresses land on at most three HAProxy nodes (doc 06 `K-05`).

---

## The load on one Larkspur layer-4 node, derived

Doc 01 gave the per-node inputs: 7,500 requests per second, 31,250 flows, 6 MB/s inbound. What does
that mean in packets and CPU?

Count inbound packets only — with DSR, that is all the node sees:

```
Request packets:     7,500 req/s × 1 packet (0.8 KB fits one segment)           =  7,500 /s
ACKs for responses:  7,500 × 1 (2.2 KB = 2 segments, one delayed ACK per two)   =  7,500 /s
Connection setup and teardown:
                     650 new flows/s × ~6 inbound packets
                     (SYN, ACK, TLS ClientHello, client Finished, FIN, last ACK) =  3,900 /s
                                                                                  ───────
Inbound packets per L4 node                                                     ≈ 18,900 /s
```

Encapsulation overhead and CPU:

```
IP-in-IP overhead:   18,900 × 20 B                      ≈ 0.38 MB/s   (about 6% on 6 MB/s)
GUE overhead:        18,900 × 32 B (20 IP + 8 UDP + 4)  ≈ 0.60 MB/s   (about 10%)
CPU, XDP path at ~2 million packets/s per core (introduced here):
                     18,900 ÷ 2,000,000                 ≈ 1% of one core
```

One per cent of a core. Why, then, four machines? Because the layer-4 tier is sized for things
other than steady-state packets: surviving the loss of a node (doc 10's N−1 sizing), absorbing a
SYN flood at line rate, and having enough network-card bandwidth that a volumetric attack saturates
the upstream links before it saturates the balancer. The steady-state numbers tell you the tier is
never the bottleneck for Larkspur's real traffic; the attack numbers tell you how big it must be.

```mermaid
sequenceDiagram
    participant C as Client 198.51.100.7
    participant R as Edge router
    participant L as L4 node 2
    participant H as HAProxy 7
    C->>R: SYN to 203.0.113.10 port 443
    R->>L: ECMP hash of the five-tuple picks node 2
    L->>L: no entry, Maglev lookup picks HAProxy 7, insert entry
    L->>H: IP-in-IP, outer 10.20.0.2 to 10.20.1.17, inner untouched
    H->>H: tunl0 decapsulates, VIP on lo accepts the SYN
    H->>R: SYN-ACK from 203.0.113.10 port 443, bypassing L4
    R->>C: SYN-ACK
    C->>R: ACK and TLS ClientHello
    R->>L: same hash, same node
    L->>H: table hit, encapsulate to HAProxy 7
    H->>R: TLS and HTTP responses, direct
    R->>C: responses
    Note over L: L4 node never sees a single byte of response
```

---

## Client IP visibility and the PROXY protocol

### Who sees the client's address

With destination NAT, DSR and encapsulation, the backend sees the client's real IP address as the
packet's source. With full NAT — and with *any* proxy, at layer 4 or layer 7 — it sees the
balancer's. At layer 7 the fix is a header (`X-Forwarded-For`, doc 04). At layer 4 there is no
HTTP to put a header in, so the fix is to prepend the information to the TCP stream itself.

### The PROXY protocol

The **PROXY protocol**, defined by HAProxy and now supported by NGINX, Envoy, AWS NLB and most
proxies, sends one header at the very start of the connection, before any application bytes.

**Version 1** is a single line of text:

```
PROXY TCP4 198.51.100.7 203.0.113.10 51234 443\r\n
```

**Version 2** is binary: a fixed 12-byte signature, then the protocol family, addresses and ports,
then optional **TLVs** (type-length-value fields) that can carry extra facts — the TLS SNI the
client sent, or, on AWS, the VPC endpoint ID. Version 2 is faster to parse and extensible; use it
unless something in the path only speaks version 1.

Both ends must agree. The sender adds the header; the receiver must expect it on that listener, and
must accept it only from trusted sources, or any client could claim to be anyone:

```
# HAProxy as receiver: require PROXY protocol on this listener
frontend fe_api
    bind :443 accept-proxy ssl crt /etc/haproxy/certs/api.pem alpn h2,http/1.1

# HAProxy as sender, toward a backend that expects it
backend be_sync
    server sync-gw-1 10.30.1.11:7443 send-proxy-v2 check
```

```nginx
# NGINX as receiver
server {
    listen 443 ssl proxy_protocol;
    set_real_ip_from 10.20.0.0/16;      # only trust the header from the balancer subnet
    real_ip_header   proxy_protocol;
}
```

```yaml
# Envoy as receiver: listener filter, before TLS
listener_filters:
- name: envoy.filters.listener.proxy_protocol
  typed_config:
    "@type": type.googleapis.com/envoy.extensions.filters.listener.proxy_protocol.v3.ProxyProtocol
    allow_requests_without_proxy_protocol: true   # only during a migration window
```

⚠️ The header is not optional for most receivers. A receiver that expects it and does not get it
rejects the connection; a receiver that does not expect it reads the header as the first bytes of
TLS or HTTP and fails the handshake. Turning it on at one end before the other breaks **every**
connection, not some of them (`F-06`). Envoy's `allow_requests_without_proxy_protocol` exists for
exactly that migration; HAProxy can require the header only from listed sources with
`tcp-request connection expect-proxy layer4 if { src 10.20.0.0/16 }`.

---

## Hairpinning: a backend calling its own VIP

**Hairpinning** is traffic that leaves a backend, reaches the balancer, and is sent back to the
same backend — like a hairpin bend. It happens whenever a service calls the VIP of the pool it is a
member of, and every forwarding mode handles it badly in a different way.

**Under destination NAT.** In the data centres, `search-svc`'s internal VIP `10.40.0.20` (doc 02)
was an IPVS balancer in NAT mode (introduced here). Search pods themselves call that VIP when a
re-index job warms caches. A call from pod `10.41.0.9` is DNAT-ed, and 1 time in 40 the balancer
picks pod `10.41.0.9` itself:

```
in:     10.41.0.9:51000 → 10.40.0.20:8080
DNAT:   10.41.0.9:51000 → 10.41.0.9:8080           (same pod chosen)
reply:  10.41.0.9:8080  → 10.41.0.9:51000          (delivered locally, never reaches the balancer)
```

The reply never passes through the balancer to be un-NAT-ed, so it arrives with source `10.41.0.9`
instead of `10.40.0.20`. The calling socket does not recognise it, the SYN is retransmitted until
the connect times out, and

```
Share of self-calls that hang:     1 ÷ 40 pods                    = 2.5%
```

The fix is **hairpin SNAT**: when source and chosen destination are the same machine, the balancer
also rewrites the source to its own address, forcing the reply back through it. kube-proxy does
exactly this for Kubernetes Services (doc 12).

**Under DSR or encapsulation.** Every backend has the VIP on its loopback, so a backend that
connects to the VIP never leaves the machine at all: its own kernel considers the address local. The
call always lands on itself — no balancing, no health checking — and is refused if nothing on that
machine listens on the VIP's port. On AWS, NLB client IP preservation produces a related failure
(`N-04` in [doc 15](15-aws-network-load-balancer.md)).

---

## UDP through a layer-4 balancer

UDP has no handshake and no close (doc 02). A layer-4 balancer can still balance it — the five-tuple
still identifies a "flow" — but it must guess when a flow has ended, using an idle timer. Two
problems follow, in opposite directions.

**Flows that never end.** In the data centres, every host's metrics agent sends StatsD over UDP to
a pool of six `metrics-agg` aggregators behind IPVS (introduced here, about 1,200 hosts per data
centre). Each agent uses one socket, so each host is one flow, and because it sends every few
seconds its table entry is refreshed long before IPVS's 300 s UDP timer expires. Two consequences:

- **Balance by host, not by volume.** Each aggregator gets about `1,200 ÷ 6 = 200` hosts, but an
  HAProxy node emits far more metrics than a quiet batch host, so the aggregator that happens to
  receive several HAProxy nodes runs hot while the others idle, and it never changes.
- **Stale entries after a backend is removed.** When an aggregator is replaced, the entries pointing
  to it stay. With the default `net.ipv4.vs.expire_nodest_conn = 0`, IPVS silently drops packets
  for entries whose backend no longer exists — and the traffic keeps refreshing those entries, so
  they never expire. Metrics from about 200 hosts disappear until each agent restarts.

**Flows that are all new.** A DNS client sends each query from a fresh random source port, so every
query is a new flow and a new table entry that lingers for the full UDP timer:

```
Internal DNS through IPVS at 20,000 queries/s (introduced here) × 300 s   = 6,000,000 entries
```

That is `F-08`. The fixes are a short UDP timer matched to the protocol (a few seconds for DNS),
`expire_nodest_conn = 1` so entries for removed backends are dropped on their next packet, and
per-packet rather than per-flow balancing for protocols that tolerate it.

**QUIC** (HTTP/3) runs over UDP but *does* have connections, identified by a **connection ID** in
each packet rather than by the five-tuple — so that a phone moving from Wi-Fi to cellular keeps its
connection even though its address and port change. A five-tuple balancer sends the migrated
connection to a different backend. Balancing QUIC well requires routing on the connection ID, which
the backend encodes so that any balancer node can decode which backend owns it.

---

## The layer-4 forwarding failure catalogue

| Class | Scenarios |
|---|---|
| **What the backend sees** | `F-01`, `F-06` |
| **Mode configuration** | `F-02`, `F-05`, `F-07` |
| **The connection table and consistency** | `F-03`, `F-04`, `F-08` |

### F-01 · The backend sees the balancer's IP instead of the client's

**What you see.** Logs, rate limiters and audit records show a handful of private addresses — the
balancer's — instead of client addresses. Per-IP rate limits throttle everybody at once, or nobody.
At Larkspur, the e-signature audit trail in a staging environment built with an L4 hop in full-NAT
mode recorded every signer as `10.20.0.11`–`10.20.0.14`.

**Mechanism.** Full NAT (or any TCP proxy) rewrites the source address to the balancer's own, so
the client's address is gone from the packet.

**Confirm it.** On a backend, `ss -tn state established '( sport = :443 )'` shows peers that are
all balancer addresses. Compare with the balancer's own view of client addresses.

**Recover.** Switch the hop to a mode that preserves the source (DNAT, DSR, encapsulation), or
enable the PROXY protocol at both ends together (watch for `F-06`). For HTTP, add
`X-Forwarded-For` at the first proxy (doc 04).

**Prevent.** Decide, before choosing a forwarding mode, which components need the client's
address and how they will get it. Full NAT costs you the address; the PROXY protocol costs a
coordinated change on both ends.

### F-02 · DSR misconfigured: VIP not on loopback, or backends answering ARP

**What you see.** After adding or rebuilding a backend, either it receives no traffic at all while
passing health checks, or traffic to the VIP intermittently bypasses the balancer and lands on one
backend, flipping every few minutes as ARP caches refresh.

**Mechanism.** If the VIP is missing from loopback, the backend's kernel drops frames addressed to
the VIP. If `arp_ignore`/`arp_announce` are not set, the backend answers ARP for the VIP and the
router sends client traffic straight to it, skipping the balancer.

**Confirm it.** On the backend, `ip addr show dev lo` must list the VIP;
`sysctl net.ipv4.conf.all.arp_ignore net.ipv4.conf.all.arp_announce` must be 1 and 2. On the
router, `show arp 203.0.113.10` (or equivalent) must show the L4 node's MAC, never a backend's.

**Recover.** Fix the sysctls and loopback address on the backend, then clear the router's ARP entry
for the VIP.

**Prevent.** Make the DSR settings part of the backend's base image and check them in the backend's
readiness test, not by hand. The cost is a few lines of configuration management.

### F-03 · A layer-4 node fails and its connection table is lost

**What you see.** At the moment an L4 node reboots, tens of thousands of established connections
reset at once — clients reconnect, TLS handshakes spike on the HAProxy tier, and reconnect-related
errors appear in every service.

**Mechanism.** The routers move the dead node's flows (and possibly some survivors' flows, `R-03`)
to other nodes, which have no table entries for them. If those nodes choose backends independently
(least connections, round robin, random), about 11 in 12 of the moved flows land on the wrong
HAProxy node and are reset: ≈ 28,600 of 31,250.

**Confirm it.** The reset spike coincides to the second with the node's BGP session dropping. On
HAProxy nodes, a burst of RSTs sent in reply to non-SYN packets (`nstat -az TcpOutRsts`) without matching client-side errors beforehand.

**Recover.** Nothing recovers the reset connections; clients reconnect. Protect the HAProxy tier
from the reconnect burst (TLS session resumption, doc 09; jittered client reconnects, doc 08
`C-03`).

**Prevent.** Make the choice consistent across nodes: Maglev or consistent hashing over the
same backend list in the same order on every node (IPVS `-s mh`), with `sloppy_tcp` enabled so
mid-flow packets are scheduled rather than dropped. Use resilient ECMP hashing on the routers
(doc 10). Connection-table synchronisation (IPVS's sync daemon) is an alternative that costs
bandwidth and complexity and lags under churn.

### F-04 · Layer-4 nodes disagree about the backend after a backend-set change

**What you see.** A trickle of mid-connection resets — not a burst — during and after a change to
the HAProxy pool: adding a node, removing one, or one flapping between healthy and unhealthy.

**Mechanism.** Consistent hashing protects a flow only while its packets reach a node that either
holds its table entry or computes the same answer. After the change, about 7.7% of the hash space
belongs to a different HAProxy node. Flows in that slice survive only on the L4 node that holds
their entry; any of them whose packets reach a different L4 node — because the routers rehashed,
or a node restarted, or LRU evicted the entry — are reset. While the change propagates, or when
each L4 node's own health checks see a flapping HAProxy node differently, two L4 nodes hold
different tables, and any flow that crosses between them is at risk. If an L4 node also restarted
during the change, about `31,250 × 0.077 ≈ 2,400` of its flows would reset.

**Confirm it.** Compare the backend list and its health state on every L4 node at the same moment
(`ipvsadm -Ln` on each); a difference in order, weights or membership is the cause. Correlate resets
with the change's timestamp.

**Recover.** Bring every node's backend list into agreement; stop a flapping backend by removing it
administratively rather than by health check.

**Prevent.** Drive the backend set from one source of truth pushed identically to every node,
rather than from each node's private health checks; add backends with zero weight and ramp them;
avoid changing the backend set and the L4 node set at the same time. Doc 07's `H-05` covers
flapping.

### F-05 · Encapsulation overhead triggers MTU trouble

**What you see.** After introducing or changing the L4 tier's encapsulation, connections from
browsers stall at the TLS handshake while `curl` from a test box works; or large POST bodies hang
while small requests succeed. Responses are unaffected.

**Mechanism.** IP-in-IP adds 20 bytes and GUE 32 bytes to every inbound packet. A client that sends a
full 1,500-byte packet (MSS 1,460) produces a 1,520-byte packet on the link between L4 and HAProxy;
with a 1,500-byte internal MTU and DF set, it is dropped. ⚠️ Modern browsers' TLS ClientHello now
often exceeds one packet, because hybrid post-quantum key shares add more than a kilobyte, so the
*first* packet of the handshake is full-size and every such handshake stalls. Responses are not
encapsulated (DSR), so they are fine. A second DSR twist: ICMP "fragmentation needed" messages
about *responses* are addressed to the VIP and arrive at whichever L4 node the routers pick; the
node must read the original flow's tuple from inside the ICMP message to forward it to the right
HAProxy node, or PMTUD fails (doc 02 `W-04`).

**Confirm it.** On an HAProxy node, `tcpdump -ni tunl0` shows small packets arriving and the large
ones missing; on the L4 node, look for fragmentation-needed errors or drop counters on the outbound
interface. `ip link show` on the internal links shows an MTU of 1500.

**Recover.** Advertise a smaller MSS from the HAProxy nodes so clients never send full-size packets:
for IP-in-IP, `1,500 − 20 − 40 = 1,440` (`ip route change ... advmss 1440`, or a `TCPMSS
--set-mss 1440` rule on outgoing SYN-ACKs).

**Prevent.** Run the internal L4-to-L7 network with jumbo frames (MTU 9,000), so encapsulated
packets always fit; or bake the MSS clamp into the HAProxy nodes. Make sure the L4 nodes forward
ICMP for the VIP by inner tuple. Jumbo frames cost a network-wide change; the clamp costs 1.4% of
payload per packet.

### F-06 · PROXY protocol mismatch between sender and receiver

**What you see.** Immediately after a change, 100% of connections through one path fail: TLS
handshake errors and "bad request" at the receiver, or connections that hang and time out. Nothing
partial about it.

**Mechanism.** One end sends the PROXY header and the other does not expect it (the receiver tries
to parse `PROXY TCP4 …` or the v2 binary signature as TLS), or the receiver expects it and the
sender does not send it (the receiver tries to parse a TLS ClientHello as a PROXY header). Larkspur
hit this fixing `F-01` in staging: `send-proxy-v2` went out on the L4 hop an hour before
`accept-proxy` reached the HAProxy listener.

**Confirm it.** Capture the first bytes of a connection at the receiver: a v1 header starts with the
ASCII text `PROXY`, a v2 header with the bytes `0D 0A 0D 0A 00 0D 0A 51 55 49 54 0A`. HAProxy logs
a PROXY-protocol parse error, or a handshake failure, on every connection.

**Recover.** Roll back whichever end changed last.

**Prevent.** Make the receiver tolerant first (Envoy's `allow_requests_without_proxy_protocol`, or a
second listener that expects the header), then enable the sender, then make the receiver strict.
Restrict which sources may send the header. On AWS, `N-10` in [doc 15](15-aws-network-load-balancer.md)
is the same failure with an NLB as the sender.

### F-07 · Hairpinning: a backend connecting to its own VIP fails

**What you see.** A small, steady fraction of internal calls from a service to its own pool's VIP
hang until timeout — 2.5% for 40 `search-svc` pods — while calls from other services to the same VIP
are fine.

**Mechanism.** Under destination NAT, when the balancer picks the calling backend itself, the reply
is delivered locally with the backend's address rather than the VIP's and the caller discards it.
Under DSR or encapsulation the VIP is local on every backend, so the call never reaches the balancer
at all.

**Confirm it.** The failure rate equals `1 ÷ pool size` and occurs only for calls originating inside
the pool; a capture on the pod shows SYN-ACKs from its own address answering SYNs it sent to the
VIP.

**Recover.** Point self-calls at a different address (a peer list, or a VIP on a different
balancer), or exclude the caller from its own selection.

**Prevent.** Enable hairpin SNAT on the balancer, or design services not to call their own VIP. Doc
12 covers kube-proxy's handling; doc 15 covers NLB's (`N-04`).

### F-08 · UDP flows with no end: stale entries and uneven balance

**What you see.** UDP-based services behind an L4 balancer are unevenly loaded in a way that never
changes; after a backend is replaced, a fixed subset of clients' traffic disappears; or the
balancer's table holds millions of entries for a modest query rate.

**Mechanism.** UDP has no close, so the balancer relies on an idle timer (300 s by default in IPVS).
Long-running senders on one socket are one flow forever, pinned to whichever backend they got first;
entries for a removed backend are kept alive by the traffic itself and, with
`expire_nodest_conn = 0`, their packets are dropped; one-query-per-port protocols such as DNS create
an entry per query (6,000,000 at 20,000 queries per second).

**Confirm it.** `ipvsadm -Lnc | grep UDP | wc -l` for the table size; `ipvsadm -Lnc` entries pointing
at a backend address that is no longer in `ipvsadm -Ln`; per-backend packet rates that never shift.

**Recover.** `sysctl -w net.ipv4.vs.expire_nodest_conn=1` to drop entries for removed backends on
their next packet; restart the senders pinned to a hot backend.

**Prevent.** Set UDP timers to match the protocol (`ipvsadm --set 900 120 5` makes the UDP timer
5 s); turn on `expire_nodest_conn`; for senders that hold one socket forever, have them rotate the
source port periodically or use per-packet balancing. For QUIC, use a balancer that routes on
connection ID.

---

## What to take away

1. **A layer-4 balancer is a packet rewriter with a memory.** The forwarding mode decides what it
   rewrites; the connection table decides what breaks when anything changes.
2. **Destination NAT preserves the client address but forces replies back through the balancer;
   full NAT works in any network but hides the client address and consumes source ports.**
3. **DSR rewrites only the MAC address and lets backends reply from the VIP directly,** which is why
   Larkspur's L4 nodes carry 6 MB/s instead of 22.5 MB/s. It needs the VIP on loopback,
   `arp_ignore = 1`, `arp_announce = 2`, layer-2 adjacency, and no stateful device on only one leg.
4. **Encapsulation removes DSR's layer-2 restriction at the cost of 20–32 bytes per inbound packet,**
   which must fit inside the internal MTU — use jumbo frames or clamp the MSS to 1,440 for IP-in-IP.
5. **Every layer-4 balancer keeps a connection table so established flows survive backend changes.**
   Entries are a few hundred bytes; the count, not the memory, is the risk, and bounded LRU tables
   survive floods that unbounded tables do not.
6. **Layer-4 nodes behind ECMP must compute the same choice for the same flow.** Consistent
   (Maglev) hashing over an identical backend list makes any node able to pick up any flow; without
   it, losing one node resets about 28,600 of its 31,250 flows.
7. **A Larkspur L4 node handles about 18,900 inbound packets per second — around 1% of one core on
   an XDP path.** The tier is sized for failure and attack, not steady state.
8. **The PROXY protocol carries the client address across a layer-4 hop,** but both ends must agree
   and change together; a one-sided change breaks every connection.
9. **A service calling its own pool's VIP fails 1 time in N under destination NAT** unless the
   balancer applies hairpin SNAT.
10. **UDP flows never announce their end,** so timers must match the protocol and entries for
    removed backends must be expired explicitly.

Next: [04-layer-7-load-balancing-proxies-and-http.md](04-layer-7-load-balancing-proxies-and-http.md),
which follows the packet into an HAProxy node, where the connection is terminated and each request
is balanced on its own.
