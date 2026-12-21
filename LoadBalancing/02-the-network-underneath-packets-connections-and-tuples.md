# The Network Underneath: Packets, Connections and Tuples

Every load balancer, whatever its marketing calls it, is a machine for deciding where packets and
connections go. Before you can reason about how one forwards a packet (doc 03) or proxies a request
(doc 04), you need a precise picture of what a packet carries, what a TCP connection actually is
inside a kernel, what it costs to hold one open, and which hidden tables fill up when you open too
many too quickly. Most "mysterious" load-balancer incidents — connections that fail one time in a
thousand, a proxy that cannot reach a healthy backend, large responses that hang while small ones
work — turn out to be one of a handful of facts in this doc.

This doc teaches those facts from zero, using Larkspur's data-centre stack from
[doc 01](01-the-running-systems-and-their-numbers.md): the four layer-4 nodes and twelve HAProxy
nodes in each of `dc-east` and `dc-west`, and the backends behind them. The central idea:

> **A connection is not a wire; it is a set of entries in tables — on the client, on the server,
> and in every stateful device between them — and each table has a size, a lifetime and an owner.
> Most network-level load-balancer failures are one of those tables filling up or disagreeing.**

The scenarios this doc owns are prefixed `W-` (the **w**ire): ephemeral ports, connection
tracking, backlogs, MTU, TIME_WAIT, asymmetric routing, SYN floods and NAT port reuse.

---

## What a packet carries

Everything on an IP network travels as **packets**: a chunk of bytes with a header in front that
tells routers where to deliver it. Two headers matter for load balancing.

### The IP header — where the packet is going

The **IP header** (layer 3) is at least **20 bytes** for IPv4 and carries, among other fields:

- **Source and destination IP address** — who sent it and who should receive it.
- **Protocol** — a number saying what comes next: 6 for TCP, 17 for UDP, 1 for ICMP, 4 for another
IP header (IP-in-IP, which doc 03 uses).
- **TTL (time to live)** — a counter each router decrements; at zero the packet is dropped, which
stops routing loops from circulating packets forever.
- **Total length** and the **DF (don't fragment) bit** — which matter for the MTU section below.

A router looks only at this header. It reads the destination address, consults its routing table,
and sends the packet out of the appropriate interface. It does not know or care that the packet is
part of a connection.

### The TCP header — which conversation it belongs to

Inside the IP packet sits the **TCP header** (layer 4), also at least **20 bytes**, carrying:

- **Source and destination port** — 16-bit numbers that identify which program on each machine the
bytes are for. HAProxy listens on port 443; the client's side uses a temporary port chosen by its
kernel.
- **Sequence and acknowledgement numbers** — byte counters that let TCP deliver data in order,
detect loss, and retransmit.
- **Flags** — single bits with names: **SYN** (start a connection), **ACK** (this packet
acknowledges data), **FIN** (I have finished sending), **RST** (abort this connection now).
- **Window** — how many more bytes the receiver is willing to accept, which is TCP's flow control.
- **Options** — extras negotiated at connection start, including **MSS** (the largest segment the
sender will accept), window scaling, selective acknowledgements and timestamps.

So a minimal TCP/IP packet spends **40 bytes** on headers before the first byte of data. On an
Ethernet link that carries at most 1,500 bytes per packet, that leaves **1,460 bytes** of data —
a number that returns in the MTU section.

### UDP has no connection at all

**UDP** (User Datagram Protocol) has an 8-byte header with source port, destination port, length and
checksum — and nothing else. There is no handshake, no sequence number, no acknowledgement, no
FIN. Each UDP datagram is independent; if the application wants reliability or ordering, it builds
them itself (as DNS retries, and as QUIC does inside UDP). This matters for load balancers in one
specific way: **a UDP "flow" never announces that it has ended**, so every table that tracks UDP
must guess, using an idle timer. Doc 03's `F-08` is the consequence.

---

## The TCP connection: how it starts and how it ends

A **TCP connection** is an agreement between two kernels to exchange an ordered, reliable stream of
bytes. Neither the network nor any router knows the connection exists. It exists only as state in
the two endpoints — and, as later sections show, in any stateful middlebox that has decided to
track it.

### The three-way handshake

A connection starts with three packets:

1. The client sends **SYN** with its initial sequence number and its options (MSS, window scale,

   SACK, timestamps).
2. The server replies **SYN-ACK**: its own initial sequence number, an acknowledgement of the

   client's, and its options.
3. The client sends **ACK**. Both sides now consider the connection established.

The handshake costs one full **round-trip time (RTT)** — the time for a packet to reach the other end
and a reply to come back — before any data flows. For a user in Frankfurt talking to `dc-east`, an
RTT of about 80 ms means the TCP handshake alone costs 80 ms, and the TLS handshake on top (doc 09)
costs at least one more round trip. That is the whole reason connection reuse matters so much: a
new connection is not just CPU, it is latency.

### Closing gracefully with FIN, and abruptly with RST

A connection closes **gracefully** when each side sends a **FIN** and the other acknowledges it.
The side that sends the first FIN is called the **active closer**; the other side is the **passive
closer**. Each direction closes independently, so a full close is usually four packets (FIN, ACK,
FIN, ACK), sometimes three when the passive closer combines its ACK and FIN.

A connection closes **abruptly** when either side sends **RST** ("reset"). RST means "I have no
state for this connection, or I am abandoning it — stop." No acknowledgement follows; the receiver
discards the connection immediately, along with any unsent data. You will see RST as the symptom in
half of this primer's scenarios, because RST is what a machine sends when a packet arrives for a
connection it does not recognise.

```mermaid
sequenceDiagram
    participant C as Client (198.51.100.7)
    participant S as HAProxy (VIP 203.0.113.10)
    C->>S: SYN seq=x, MSS 1460
    S->>C: SYN-ACK seq=y, ack=x+1, MSS 1460
    C->>S: ACK ack=y+1
    Note over C,S: Established — 1 RTT spent, no data yet
    C->>S: TLS ClientHello, then HTTP request
    S->>C: TLS and HTTP response
    Note over C,S: Connection idles, then the server times it out
    S->>C: FIN (server is the active closer)
    C->>S: ACK
    C->>S: FIN
    S->>C: ACK
    Note over S: Server holds TIME_WAIT for 60 s
    Note over C: Client socket freed immediately
    C->>S: data, minutes later, on the forgotten connection
    S->>C: RST — no state for this tuple
```

### TIME_WAIT, and which side holds it

After the active closer sends the final ACK, it does not free the connection. It holds it in a state
called **TIME_WAIT** for a fixed period. TIME_WAIT exists for two reasons:

1. **The final ACK might be lost.** If it is, the passive closer retransmits its FIN, and the

   active closer must still recognise the connection to ACK it again. Without TIME_WAIT it would
     reply with RST, and the passive closer would report an error for a connection that closed
     correctly.
2. **Old packets might still be in the network.** If a new connection reused exactly the same

   addresses and ports immediately, a delayed packet from the old connection could be accepted as
     data in the new one. TIME_WAIT keeps the tuple (defined next) reserved until any stragglers have
     died.

The TCP standard sets TIME_WAIT at twice the "maximum segment lifetime". **Linux hard-codes it at
60 seconds**; it is a compile-time constant, not a sysctl.

⚠️ `net.ipv4.tcp_fin_timeout` does **not** shorten TIME_WAIT, despite its name and despite many blog
posts. It controls a different state (FIN_WAIT_2, the active closer waiting for the peer's FIN).
Lowering it during a TIME_WAIT incident does nothing.

The rule to remember: **TIME_WAIT is held by whichever side closes first.** That one fact decides
whether TIME_WAIT is harmless or an outage, as the ephemeral-port section shows.

---

## The five-tuple, and why it identifies a flow

How does a kernel know which connection an arriving packet belongs to? It looks at five fields:

```
(protocol,  source IP,      source port,  destination IP,  destination port)
(TCP,       198.51.100.7,   51234,        203.0.113.10,    443)
```

This is the **five-tuple**. Two packets with the same five-tuple belong to the same **flow** — in
practice, the same TCP connection. No two simultaneous connections can share a five-tuple, because
the kernel would have no way to tell their packets apart. (When the protocol is fixed, people often
say "four-tuple".)

The five-tuple is also the key in almost every table this primer discusses:

- The client's and server's kernels look up sockets by it.
- A **layer-4 load balancer** (doc 03) keys its connection table by it, so later packets of a flow
reach the same backend as the first.
- A router running **ECMP** hashes it to pick one of several equal paths, so that all packets of a
flow take the same path and arrive in order (doc 10).
- A **NAT** device or a Linux **conntrack** table (below) keys its translations by it.

Hold on to one consequence. Between a fixed client IP and a fixed server IP and port, three of the
five fields are constant. **The only field that can vary is the client's source port** — and there
are only 65,536 port numbers. That is the root of `W-01`.

---

## What one connection costs, on each side

A connection is not free just because it is idle. Each side holds kernel memory for it, and a
proxy holds more on top. You need these numbers to answer two practical questions: how many
connections can a node hold, and what makes an idle connection expensive?

### The kernel's share

For every TCP socket, the Linux kernel allocates a socket structure (the `TCP` slab object, which
holds sequence numbers, timers, congestion state and options), plus a file descriptor, an inode and,
for event-driven servers like HAProxy, an epoll registration. Together those come to roughly
**3.5 KB per connection** on a 6.x kernel (check `slabtop` on your own machines; the figure moves
between versions).

**Socket buffers** are the second part. `net.ipv4.tcp_rmem` and `tcp_wmem` set the minimum,
initial and maximum receive and send buffer sizes, and the kernel grows them on demand up to the
maximum. The important point is that these are **limits, not allocations**: memory is consumed only
by bytes actually queued. An idle keep-alive connection with nothing queued costs almost nothing in
buffers. A connection to a slow client with 64 KB of response waiting to be acknowledged costs
64 KB until the client catches up.

A connection in **TIME_WAIT** is cheaper: the kernel replaces the full socket with a small
"timewait" structure of a few hundred bytes. Linux caps how many it keeps with
`net.ipv4.tcp_max_tw_buckets`; above that it destroys new TIME_WAIT sockets immediately and logs
`TCP: time wait bucket table overflow`.

### The proxy's share

A proxy adds its own state on top of the kernel's:

- **TLS state.** A terminated TLS connection holds keys, the session, and record buffers in the
TLS library. With OpenSSL this is tens of kilobytes per connection; this primer uses **40 KB**
(introduced here — measure your own build, it varies with library version and buffer settings).
- **Request buffers.** HAProxy allocates buffers of `tune.bufsize` (16 KB by default), one per
direction, while a request is being processed. Recent versions release them when a connection
goes idle, so an idle keep-alive connection holds no buffer.

### HAProxy's 10,400 connections per node, derived

Recall from doc 01 that each HAProxy node holds about **10,400 client connections** at peak and
handles **2,500 requests per second**. Requests in flight per node follow from Little's Law, using
doc 01's 45 ms:

```
Requests in flight per HAProxy node:   2,500 req/s × 0.045 s       ≈ 113
  (check: 2,700 in flight ÷ 24 nodes in both data centres         ≈ 113)
```

Now add up the memory, using the per-item costs above:

```
Client sockets (kernel):     10,400 × 3.5 KB                       ≈  36 MB
Client TLS state:            10,400 × 40 KB                        ≈ 416 MB
HAProxy buffers, active:     113 requests × 2 × 16 KB              ≈ 3.6 MB
Backend sockets, active:     113 × 3.5 KB                          ≈ 0.4 MB
TIME_WAIT toward backends:   150,000 × ~0.25 KB (derived below)    ≈  38 MB
                                                                    ──────
Total                                                               ≈ 494 MB
```

Three conclusions follow:

1. **Half a gigabyte is small.** A 32 GB HAProxy node is nowhere near memory-bound at 10,400

   connections. Memory becomes the limit only when connections are artificially held open — the
     slow-client attack in doc 04 (`P-04`) — or when **buffers fill because clients read slowly.**
2. **TLS dominates.** 416 of the 494 MB is TLS state. An idle TLS connection costs more than ten

   times as much as the kernel socket underneath it (40 KB against 3.5 KB).
3. **A layer-4 node's per-flow cost is tiny by comparison.** A connection-table entry in an L4

   balancer is a few hundred bytes at most, not 43.5 KB, which is one reason doc 01's four L4 nodes
     can sit in front of twelve HAProxy nodes. Doc 03 derives the L4 table's size.

The server side — a `search-svc` pod, for example — holds a kernel socket for each connection from
HAProxy, and nothing else from this list unless it also terminates TLS.

---

## NAT and connection tracking

So far the only machines holding connection state were the two endpoints. Two very common kinds of
middlebox also hold it, and they hold it in tables with fixed sizes.

### What NAT does

**Network address translation (NAT)** rewrites the addresses in a packet as it passes through. A
corporate network that gives every laptop a private address (`10.x.x.x`) and shows the internet a
handful of public addresses uses **source NAT**: outbound packets get their source IP and port
replaced with one of the public addresses and a port the NAT chooses, and replies get translated
back. Halvorsen's three outbound IP addresses from doc 01 are exactly this — thousands of internal
machines appear to Larkspur as three addresses.

To translate replies back, the NAT must remember every mapping:

```
inside (10.8.4.21, 40112)  ⇄  outside (192.0.2.33, 61007)   for destination (203.0.113.10, 443)
```

That memory is a table keyed by five-tuples, and it has a size and an idle timeout. When a mapping
expires and the NAT reuses the outside port for a different inside machine, the far end may still
remember the old connection on that tuple — `W-08`.

### What Linux conntrack does

Linux has a general-purpose connection tracker, **conntrack** (part of netfilter), that records
every flow passing through or terminating on the machine. It exists so that NAT rules and stateful
firewall rules ("allow replies to connections we started") can work. Conntrack is loaded whenever
any iptables or nftables rule uses NAT or connection state — which happens more often than people
realise, because container runtimes, Kubernetes and many host-firewall baselines add such rules.

Each conntrack entry is roughly **300 bytes**, and the table has a hard maximum,
`net.netfilter.nf_conntrack_max`. The default is computed from RAM at boot and differs between
kernel versions, so read it rather than assume it. When the table is full, the kernel **drops the
first packet of every new flow** and logs `nf_conntrack: table full, dropping packet`. Existing
connections keep working; new ones fail. From outside it looks like random connection timeouts.

Conntrack entries also have their own timers, independent of the kernel's sockets. Two defaults
matter most:

```
net.netfilter.nf_conntrack_tcp_timeout_established   432,000 s   (5 days)
net.netfilter.nf_conntrack_tcp_timeout_time_wait         120 s
```

Note that conntrack's TIME_WAIT timer (120 s) is **twice** the kernel's TIME_WAIT (60 s), so
conntrack remembers a closed connection longer than the socket layer does.

### The size of conntrack on an HAProxy node, derived

Suppose conntrack is active on an HAProxy node. What would it hold at peak? Recall doc 01's fact
that HAProxy used `option httpclose` toward backends — one new backend connection per request — and
that each node accepts 217 new client connections per second:

```
Live client connections                                           10,400
Live backend connections (≈ requests in flight)                      113
Backend connections in conntrack TIME_WAIT:
    2,500 new/s × 120 s                                          300,000
Client connections in conntrack TIME_WAIT:
    217 new/s × 120 s                                             26,040
                                                                 ───────
Conntrack entries                                               ≈ 336,500
Memory:   336,500 × 300 B                                       ≈ 101 MB
```

The memory is trivial. The count is not: on a node whose table maximum is 262,144 (the value
Larkspur's base image set, introduced here), the table is 128% full and new flows are being
dropped. Notice what dominates — **closed connections**, not open ones. 300,000 of the 336,500
entries are connections that finished up to two minutes ago. `W-02` is this calculation happening
in production.

```mermaid
flowchart LR
    C["Client\n198.51.100.7:51234"] -->|"SYN to VIP:443"| N{"Conntrack table\nfull?"}
    N -->|"no — insert entry"| H["HAProxy\naccepts"]
    N -->|"yes — drop packet"| X["SYN lost,\nclient retransmits\nafter 1 s, 3 s, 7 s"]
    H -->|"httpclose: new conn\nper request"| B["search-svc VIP\n10.40.0.20:8080"]
    B -->|"FIN, then entry\nkept 120 s"| N
```

**When not to care:** if your nodes carry no NAT or stateful-firewall rules, conntrack is not
loaded and none of this applies. Check with `lsmod | grep nf_conntrack` before you tune anything.
High-traffic proxy and L4 nodes commonly exclude their service traffic from tracking with a
`NOTRACK` rule in the `raw` table, precisely so that this table cannot become the limit.

---

## Ephemeral ports and TIME_WAIT: the ~470 connections-per-second ceiling

This is the most important derivation in the doc, because it bites every proxy that opens many
short connections to one destination.

### What an ephemeral port is

When a program connects out without asking for a specific source port, the kernel picks one from
the **ephemeral port range**, `net.ipv4.ip_local_port_range`. On Linux the default is
**32768–60999**:

```
Ephemeral ports available:   60,999 − 32,768 + 1                   = 28,232
```

The kernel only needs the full five-tuple to be unique, so the same source port can be used at the
same time for connections to *different* destinations. But toward **one** destination IP and port,
from **one** source IP, every connection needs a distinct source port — and a port stays occupied
for as long as the connection, *including its TIME_WAIT*, exists on that machine.

### The ceiling, derived

If the machine opening connections is also the one that closes them first, each connection holds
its port for its lifetime plus 60 seconds of TIME_WAIT. For short request-per-connection traffic,
the lifetime is milliseconds and TIME_WAIT is everything:

```
Ports per (source IP, destination IP, destination port):   28,232
Each port is unavailable for:                               ~60 s (TIME_WAIT)
Sustainable new connections per second:   28,232 ÷ 60 s    ≈ 470 /s
```

Above about 470 new connections per second to the same destination, the range runs dry and
`connect()` fails with `EADDRNOTAVAIL` ("Cannot assign requested address").

### Larkspur's HAProxy → `search-svc` VIP

In the data centres, three of HAProxy's four backends were listed pod by pod — 120 `docs-api`
addresses, and so on — but `search-svc` was reached through **one internal virtual IP**,
`10.40.0.20:8080`, because the search team ran their own internal balancer in front of their 40
pods (introduced here; doc 01 gives only the resulting rate). With `option httpclose`, every search
request was a new TCP connection from an HAProxy node to that single address:

```
search-svc traffic at peak (doc 01):            8,000 req/s
per data centre:              8,000 ÷ 2       = 4,000 req/s
per HAProxy node:             4,000 ÷ 12      ≈ 333 new connections/s to 10.40.0.20:8080
ports held in TIME_WAIT:      333 × 60 s      ≈ 20,000 of 28,232      (71% of the range)
```

At 71% the node works, and nobody looks. The other backends were safe for a reason worth seeing:

```
docs-api per HAProxy node:   42,000 ÷ 24 nodes ≈ 1,750 req/s,
                             spread over 120 pod addresses ≈ 15 new conns/s per destination
```

Spreading connections across 120 destination addresses divides the per-destination rate by 120;
funnelling them into one VIP removes that protection.

On Monday mornings, search traffic runs **1.5 times** the weekday peak as users catch up on the
weekend's documents (introduced here):

```
Monday peak per HAProxy node:   333 × 1.5      ≈ 500 new connections/s
ports needed:                   500 × 60 s     = 30,000   >  28,232 available
```

The node needs 30,000 ports and has 28,232. Once the range is exhausted, each new connection
waits for a TIME_WAIT to expire, so roughly 470 per second succeed and the remaining ~30 per second
fail — about 6% of search requests from every HAProxy node, all at once, while `search-svc` itself
is healthy and idle. That is `W-01`, and the case study `CS-5` in [doc 18](18-case-studies.md).

```mermaid
flowchart TB
    R["333 requests/s per node\n(500/s Monday)"] --> HC["option httpclose:\none TCP connection\nper request"]
    HC --> AC["HAProxy closes first\n→ HAProxy holds TIME_WAIT"]
    AC --> P["Each port busy 60 s\ntoward one VIP:port"]
    P --> Q{"500 × 60 = 30,000\n> 28,232 ports?"}
    Q -->|"yes"| F["connect fails with\nEADDRNOTAVAIL\n~6% of search requests"]
    Q -->|"no (weekday, 20,000)"| OK["Works at 71%\n— nobody notices"]
```

### Why the side that closes first matters

If `search-svc` had closed each connection first (by answering `Connection: close` and closing its
socket), TIME_WAIT would sit on the `search-svc` pods instead. On the server, TIME_WAIT entries
share the *listening* port 8080 and consume no ephemeral ports, so they cost only a few hundred
bytes of memory each. The HAProxy side, as passive closer, would free its port the moment its own
close completed.

So the same 333 connections per second are harmless or fatal depending on who sends the first FIN.
**TIME_WAIT is only dangerous on the side that opens connections to a fixed destination** — which
for a proxy is its backend side.

⚠️ A related trap: a program that calls `bind()` with port 0 before `connect()` (common when it wants
to choose a source *address*) makes the kernel reserve a port that is unique across *all*
destinations, collapsing the per-destination ceiling into one shared 28,232-port pool. Linux 4.2
added the `IP_BIND_ADDRESS_NO_PORT` socket option to defer port choice to `connect()`; check that
your proxy uses it when you configure source addresses.

### The fixes, in order of preference

1. **Reuse connections.** Keep-alive pools to backends replace hundreds of new connections per

   second with a few dozen long-lived ones. Assuming a 30 ms mean `search-svc` latency (introduced
     here), each HAProxy node needs only `333 × 0.03 ≈ 10` connections in use at once. Doc 08 covers
     pooling; doc 01 explains why Larkspur could not do this at first (a backend that leaked memory on
     long connections).
2. **Spread across more destinations.** Address the 40 pods directly instead of one VIP:

   `40 × 470 ≈ 18,800` connections per second of headroom.
3. **Widen the port range.** `ip_local_port_range = 1024 65535` gives `64,512 ÷ 60 ≈ 1,075` per

   second. Reserve any ports your services listen on with `net.ipv4.ip_local_reserved_ports`.
4. **Add source addresses.** Each extra source IP on the HAProxy node adds another 28,232 ports.
5. **Enable** `tcp_tw_reuse` (next section).

### `tcp_tw_reuse` versus the removed `tcp_tw_recycle`

`net.ipv4.tcp_tw_reuse` lets the kernel reuse a port that is in TIME_WAIT for a **new outgoing**
connection, provided TCP timestamps show the new connection is newer than the old one — which
protects against old packets being mistaken for new data. It has no effect on incoming connections.
On recent kernels its default is **2**, meaning "loopback traffic only"; setting it to **1** enables
it for all outgoing connections. For a proxy talking to backends inside one data centre, `1` is
generally safe and removes most of the TIME_WAIT pressure, but it requires timestamps to be enabled
on both ends.

#### What the three values mean

| Value | Meaning | When to use it |
|---|---|---|
| `0` | Off. A TIME_WAIT port stays unusable for the full 60 s | very conservative setups |
| `1` | Reuse a TIME_WAIT port for **any new outgoing** connection, if timestamps prove it is safe | proxies and clients opening many short connections to one backend |
| `2` | As `1`, but **only for loopback** (`127.0.0.1`, `::1`) connections. **The default** on recent kernels (since roughly 4.19/5.x) | the safe default; helps sidecars |

Check it with `sysctl net.ipv4.tcp_tw_reuse`. ⚠️ **Larkspur's HAProxy →** `10.40.0.20:8080` **traffic is
not loopback, so the default** `2` **does nothing for it.** Fix 5 means setting it to `1`.

#### What reuse changes

```
 Without reuse — HAProxy node → 10.40.0.20:8080 (one VIP)
 t=0s    connect() from :40001 ─ request ─ HAProxy closes first ─► :40001 in TIME_WAIT
 t=0.1s  connect() from :40002 ─ ...                            ─► :40002 in TIME_WAIT
   ...
 t=56s   all 28,232 ports in TIME_WAIT
 t=56s   connect() ──► ✗ EADDRNOTAVAIL      (port 40001 frees only at t=60s)

 With tcp_tw_reuse = 1
 t=56s   connect() → no free port, but :40001 is in TIME_WAIT toward the SAME
         destination and its last packet was > 1 s ago
         → new SYN timestamp (TSval) > last timestamp on the old connection?  ✅
         → reuse :40001 immediately
```

A TIME_WAIT entry becomes reusable about a second after its last packet, so the ceiling moves from
`28,232 ÷ 60 s ≈ 470/s` toward `28,232 ÷ 1 s`.

#### Why timestamps make it safe

TIME_WAIT exists so a delayed packet from the old connection cannot be mistaken for data on a new
connection with the same four-tuple. TCP timestamps (RFC 7323) tell the two apart instead:

```
 old connection (port 40001)            new connection (same port, reused)
   last packet TSval = 1000               SYN TSval = 2050
   ┌─ a late duplicate from the old connection arrives: TSval = 998
   └─► receiver: "998 < what this connection has seen" → PAWS drops it ✅
       (Protection Against Wrapped Sequences)
```

That is why both ends need `net.ipv4.tcp_timestamps = 1` (the Linux default), and why reuse applies
only to the side that called `connect()` — exactly the side where TIME_WAIT is dangerous.

#### Why the default is loopback-only

```
 LOOPBACK  (app ⇄ sidecar on 127.0.0.1)          REAL NETWORK
 ┌──────────── same host ─────────────┐          host A ── switches / NAT / LB / firewall ── host B
 │ envoy ──► 127.0.0.1:8080 ──► app   │
 │ • same kernel, same clock          │          • middleboxes may strip or rewrite timestamps
 │ • no NAT, no reordering, no delay  │          • packets can be delayed or reordered in transit
 │ • timestamps guaranteed            │          • the peer might not send timestamps at all
 │ → reuse is always safe             │          → usually safe, but the kernel cannot prove it
 └────────────────────────────────────┘
```

Loopback carries the heaviest connection churn on modern hosts (sidecars, local agents, health
checks to `localhost`) and is the one case where reuse is provably safe, so it is on by default.
Across a real network, safety depends on things the kernel cannot see, so `1` is an explicit opt-in.

`net.ipv4.tcp_tw_recycle` was a more aggressive option that remembered the last timestamp *per
remote host* and dropped any SYN with an older one. Clients behind NAT — many machines, one IP
address, unrelated timestamp clocks — had their connections silently dropped. It was **removed in
Linux 4.12**. ⚠️ Any runbook that tells you to set it is from before 2017; on a modern kernel the
sysctl does not exist.

```
 tcp_tw_recycle (server side): "remember the last timestamp PER REMOTE IP;
                                drop any SYN with an older one"

   laptop-1 (TS clock at 5,000,000) ─┐
                                     ├─ NAT 203.0.113.7 ─► server: 203.0.113.7 last TS = 5,000,000
   laptop-2 (TS clock at   800,000) ─┘
                                        laptop-2 SYN TS=800,000 < 5,000,000 → silently DROPPED ✗
```

| | `tcp_tw_reuse` | `tcp_tw_recycle` (removed) |
|---|---|---|
| Side | outgoing (client) | incoming (server) |
| Timestamp compared | per **connection** (same four-tuple) | per **remote IP** |
| NAT | unaffected | broken: many hosts share one IP but have unrelated clocks |
| Status | supported, default `2` | removed in Linux 4.12 (2017) |

It got worse after Linux 4.10 randomised each connection's timestamp offset: from then on, even a
single host on its own IP could fail the per-IP check.

⚠️ Do not "solve" TIME_WAIT by closing with RST (setting `SO_LINGER` with a zero timeout, or
HAProxy's `option nolinger`). It does avoid TIME_WAIT, by discarding exactly the protections
TIME_WAIT exists for, and it can drop data that was still in flight.

---

## Backlogs: the SYN queue, the accept queue, and SYN cookies

A server does not receive a connection in one step. Between the first SYN and the moment the
application calls `accept()`, the kernel holds the connection in one of two queues.

### Two queues

1. **The SYN queue** holds *half-open* connections: a SYN arrived, the kernel sent a SYN-ACK, and it

   is waiting for the client's final ACK. Its size is governed by `net.ipv4.tcp_max_syn_backlog`.
2. **The accept queue** holds *fully established* connections waiting for the application to call

   `accept()`. Its size is the `backlog` argument the application passed to `listen()`, capped by
     `net.core.somaxconn` (default **4096** since Linux 5.4; it was 128 before that, and old values
     survive in many base images and container defaults).

```mermaid
flowchart LR
    SYN["SYN arrives"] --> SQ{"SYN queue\nfull?"}
    SQ -->|"no"| SA["Send SYN-ACK,\nhold half-open"]
    SQ -->|"yes, syncookies on"| CK["Send SYN-ACK with\ncookie, hold nothing"]
    SA --> ACK["Client ACK"]
    CK --> ACK
    ACK --> AQ{"Accept queue\nfull?"}
    AQ -->|"no"| Q["Queued until\napp calls accept"]
    AQ -->|"yes"| DR["ACK dropped,\ncounted in\nListenOverflows"]
    Q --> APP["HAProxy or\nsearch-svc"]
```

### What happens when the accept queue overflows

By default (`net.ipv4.tcp_abort_on_overflow = 0`), when the accept queue is full the kernel
**silently drops the client's final ACK**. The client believes the connection is established and
may even send its request; the server retransmits the SYN-ACK, and the connection completes later
if space frees up. The visible effect is not an error but a **latency step**: requests that
normally take 30 ms take a second or more, because recovery waits on retransmission timers that
start at about one second.

### A burst against `search-svc`, derived

Each `search-svc` pod receives a new connection for every request under `option httpclose`:

```
New connections per search-svc pod:   8,000 req/s ÷ 40 pods       = 200 /s
```

Suppose the pod's HTTP framework calls `listen()` with a backlog of 128 (a common framework default,
introduced here as Larkspur's value), and the process pauses for 0.8 s in a garbage-collection
pause, during which it calls `accept()` not at all:

```
Connections arriving during the pause:   200 /s × 0.8 s          = 160
Accept queue capacity:                                              128
Connections whose final ACK is dropped:  160 − 128               =  32
```

Those 32 connections complete only after a retransmitted SYN-ACK, about a second later. In metrics,
`search-svc`'s p99 latency jumps above one second during every long GC pause while its own request
timings stay normal — the delay happens before the application ever sees the connection. That is
`W-03`. With a keep-alive pool there would be no new connections to queue at all.

### SYN cookies

The SYN queue has a different enemy: a **SYN flood**, in which an attacker sends SYNs from spoofed
source addresses and never completes the handshake. Each SYN occupies a half-open slot for as long
as the kernel keeps retransmitting the SYN-ACK. With `net.ipv4.tcp_synack_retries` at its default
of 5 and exponential backoff from one second, that is:

```
Half-open lifetime:   1 + 2 + 4 + 8 + 16 + 32 s                    = 63 s
At 10,000 spoofed SYNs/s per HAProxy node:
    10,000 × 63 s                                                  = 630,000 half-open entries
```

No reasonable SYN queue holds that, so legitimate SYNs would be dropped. **SYN cookies**
(`net.ipv4.tcp_syncookies = 1`, the default) solve this: when the SYN queue is full, the kernel
encodes the essential connection parameters into the sequence number of its SYN-ACK and keeps no
state at all. A real client's ACK carries that number back, and the kernel rebuilds the connection
from it. Spoofed SYNs cost nothing to hold. Cookies have small costs — some TCP options are encoded
less precisely, so very old clients may get a slightly worse connection — which is why the kernel
uses them only under pressure. `W-07` is the case where cookies are off, or where something
*other* than the kernel holds per-SYN state (an L4 balancer's connection table, doc 03).

---

## MTU, MSS and path MTU discovery

### Why packet size has a ceiling

Every link has a **maximum transmission unit (MTU)**: the largest IP packet it carries. Ethernet's
is 1,500 bytes. Tunnels, VPNs and PPPoE links add their own headers and so have smaller effective
MTUs — a VPN might offer 1,400. Inside data centres, **jumbo frames** with a 9,000-byte MTU are
common.

TCP avoids sending packets that are too large by advertising an **MSS (maximum segment size)** in
its SYN: the largest TCP payload it wants to receive. A host on a 1,500-byte Ethernet link
advertises:

```
MSS = 1,500 MTU − 20 IP header − 20 TCP header                     = 1,460 bytes
```

But each host only knows its *own* link's MTU. If a 1,400-byte link sits somewhere in the middle,
neither end's MSS reflects it.

### Path MTU discovery, and how it fails

**Path MTU discovery (PMTUD)** finds the smallest MTU along the path. The sender sets the **DF
(don't fragment)** bit on every packet. When a router cannot forward a packet because it is too
large for the next link, it drops it and sends back an **ICMP "fragmentation needed"** message
(ICMPv4 type 3, code 4; for IPv6, ICMPv6 "Packet Too Big", type 2) containing the smaller MTU. The
sender lowers its packet size and retransmits.

PMTUD depends entirely on that ICMP message getting back. Firewalls configured to "block all ICMP"
throw it away. Then the router keeps dropping the large packets, the sender keeps retransmitting
them at full size, and the connection hangs. This is an **MTU black hole**, and its signature is
unmistakable once you know it:

- The TCP handshake works (SYNs are small).
- Small requests and responses work.
- Anything that needs a full-size packet — a response larger than about 1,400 bytes, a TLS
certificate chain, a large POST body — **hangs** until a timeout.

For Larkspur's API, whose mean response is 2.2 KB (two full-size segments), a black-holed client
sees the handshake succeed and then nothing. That is `W-04`.

Two Larkspur-specific twists are worth flagging now and covered in doc 03. First, with direct
server return the *response* comes from an HAProxy node, but the ICMP message is addressed to the
VIP — which routes to the L4 tier, not to the HAProxy node that needs it. Second, encapsulation
between the L4 and L7 tiers adds header bytes to every *inbound* packet, creating an MTU problem
inside the data centre (`F-05` in [doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md)).

The defences:

- **Allow the ICMP messages PMTUD needs** (type 3 code 4, and ICMPv6 type 2) through every
firewall you control.
- **Clamp the MSS** on the device that knows about the small link, so the SYN advertises an MSS that
fits: `iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu`.
- **Enable packetization-layer PMTUD** with `net.ipv4.tcp_mtu_probing = 1`: when the kernel detects
a black hole (repeated timeouts on full-size segments), it probes with smaller segments instead of
relying on ICMP. The default is 0 (off).

---

## Asymmetric routing

**Asymmetric routing** means the packets of one connection travel one path in one direction and a
different path in the other. On the internet this is normal and harmless — routers do not care.
It becomes a problem only when a **stateful** device sits on one of the paths, because that device
sees half the conversation.

A stateful firewall that sees an inbound SYN, never sees the SYN-ACK (which left by another
path), and then sees the client's ACK, concludes the ACK does not belong to any valid handshake
and drops it. The connection never completes. Conntrack on a Linux host classifies the same
packets as `INVALID`.

Larkspur's data-centre stack is asymmetric **on purpose**: with direct server return, client
requests go router → L4 node → HAProxy, but responses go HAProxy → router → client, skipping the L4
tier (doc 03). That is fine as long as nothing stateful sits on only one of the two paths. A
stateful firewall placed in front of the L4 tier, or a router configured with **unicast reverse
path forwarding** (which drops packets whose source address would not be routed back out of the
interface they arrived on), breaks it.

Hosts have a version of the same check: Linux's **reverse path filter**,
`net.ipv4.conf.*.rp_filter`. In strict mode (1), the kernel drops a packet if the route back to its
source would leave by a different interface than the one it arrived on. Hosts with several
interfaces, or that receive decapsulated tunnel traffic, trip over it. `W-06` is this class.

---

## Putting the tables side by side

Each table in this doc has a key, a size, a lifetime and an owner. When you are debugging, the
first question is which of these tables is involved.

| Table | Where | Keyed by | Entry lifetime after close | Full means |
|---|---|---|---|---|
| Sockets in TIME_WAIT | active closer's kernel | five-tuple | 60 s | ports exhausted (client side) or bucket overflow |
| Ephemeral ports | connecting side's kernel | source IP, destination IP and port | the socket's life plus TIME_WAIT | `EADDRNOTAVAIL` |
| Conntrack | any Linux host with NAT or stateful rules | five-tuple | 120 s for TIME_WAIT, 5 days established | new flows dropped |
| SYN queue | listening server | five-tuple | ~63 s of SYN-ACK retries | SYN cookies, or drops |
| Accept queue | listening server | — | until `accept()` | final ACK dropped, latency step |
| NAT mappings | NAT device | five-tuple | device's idle timer | port reuse, resets |

---

## The wire failure catalogue

| Class | Scenarios |
|---|---|
| **Ports and closed-connection state** | `W-01`, `W-05`, `W-08` |
| **Tables and queues filling** | `W-02`, `W-03`, `W-07` |
| **Paths** | `W-04`, `W-06` |

### W-01 · Ephemeral port exhaustion from a proxy to a single backend VIP

**What you see.** A fraction of requests to one backend — Larkspur's `search-svc` — fail with `503`
from every HAProxy node at the same moment, at the busiest hour, while `search-svc` reports low CPU
and no errors. Other backends behind the same proxies are fine.

**Mechanism.** One new connection per request to one destination IP and port, with the proxy
closing first, so each connection holds an ephemeral port for 60 s of TIME_WAIT. The ceiling is
`28,232 ÷ 60 ≈ 470` per second per source IP; Larkspur ran at 333 per second normally and 500 on
Monday peak, needing 30,000 ports against 28,232.

**Confirm it.** Count TIME_WAIT sockets toward the VIP and compare with the range:
`ss -tan state time-wait dst 10.40.0.20:8080 | wc -l` (near 28,000 means exhausted) and
`sysctl net.ipv4.ip_local_port_range`. HAProxy logs `Connect() failed for backend search: no free ports` and shows the requests with termination state `SC`. The failures track request rate, not
backend health.

**Recover.** Enable `net.ipv4.tcp_tw_reuse = 1` on the HAProxy nodes (takes effect immediately for
new connections), and widen `ip_local_port_range` to `1024 65535` after reserving any local
listening ports. ⚠️ Do not lower `tcp_fin_timeout` (it does not affect TIME_WAIT) and do not
restart HAProxy (the TIME_WAIT sockets stay in the kernel).

**Prevent.** Pool backend connections (`http-reuse` instead of `httpclose`; doc 08 `C-08`), or
address backends individually rather than through one VIP. Pooling costs you idle connections on
the backend and makes the backend's keep-alive timeout matter (doc 08 `C-01`). Alert on TIME_WAIT
count per destination above 50% of the range.

### W-02 · Conntrack table full, new flows dropped

**What you see.** Random new-connection timeouts — clients retrying after one second, three
seconds, seven — while established connections are unaffected. CPU is normal. The node's kernel
log repeats `nf_conntrack: table full, dropping packet`.

**Mechanism.** Conntrack is tracking every flow, including closed ones for 120 s. On an HAProxy
node with `httpclose`, that is about 336,500 entries at peak, mostly backend connections in
conntrack's TIME_WAIT, against a 262,144 maximum. Typically someone added a stateful host-firewall
rule or a NAT rule, loading conntrack on a node that never had it.

**Confirm it.** `sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max` (count at
max), `conntrack -S` (rising `drop` and `insert_failed`), `dmesg | grep conntrack`. Group entries by
state with `conntrack -L | awk '{print $4}' | sort | uniq -c` to see TIME_WAIT dominate.

**Recover.** Raise the maximum (`sysctl -w net.netfilter.nf_conntrack_max=1048576`; at ~300 bytes
each that is about 300 MB) and shorten `nf_conntrack_tcp_timeout_time_wait` to the kernel's own
60 s. Both take effect immediately.

**Prevent.** Exempt high-volume service traffic from tracking with a `NOTRACK` rule in the `raw`
table, so only management traffic is tracked; reduce new connections by pooling. Alert on
`nf_conntrack_count / nf_conntrack_max > 0.7`. The cost of `NOTRACK` is that stateful firewall
rules no longer apply to that traffic, so express the policy with stateless rules instead.

### W-03 · SYN backlog or accept-queue overflow under a connection burst

**What you see.** A latency step of about one second (and sometimes three) on a fraction of
requests, at the backend or proxy, coinciding with bursts — a GC pause, a deploy, a peer failing
and its clients reconnecting. The application's own timings show nothing slow.

**Mechanism.** The accept queue (`min(backlog, somaxconn)`) fills faster than the application calls
`accept()`; the kernel drops the client's final ACK and the connection completes only after a
retransmit. A `search-svc` pod receiving 200 new connections per second with a backlog of 128 loses
32 ACKs in a 0.8 s pause.

**Confirm it.** `nstat -az TcpExtListenOverflows TcpExtListenDrops` rising; `ss -lnt sport = :8080`
shows `Recv-Q` (current queue) reaching `Send-Q` (the queue's maximum) during bursts.

**Recover.** Raise `net.core.somaxconn` and the application's `listen()` backlog (requires a
restart of the application to re-listen); shed the burst at the source if it is a reconnect storm
(doc 08 `C-03`).

**Prevent.** Set `somaxconn` and application backlogs to thousands, not 128; reduce new-connection
rate with pooling; spread reconnects with jitter. A larger queue costs nothing until it is used,
but it can hide an application that is genuinely too slow, so alert on overflows rather than
treating the larger queue as a fix.

### W-04 · MTU black hole: large responses hang

**What you see.** Some clients — often one customer, one office, one VPN — can connect and receive
small responses, but large responses, TLS handshakes with long certificate chains, or large uploads
hang until a timeout. Everyone else is fine.

**Mechanism.** A link on the path has a smaller MTU than the endpoints' MSS assumes, and the ICMP
"fragmentation needed" message that PMTUD relies on is blocked by a firewall. Full-size packets are
dropped silently and retransmitted forever at the same size.

**Confirm it.** From an affected network, `ping -M do -s 1472 api.larkspur.example` (1,472 + 28
bytes of headers = 1,500) fails while `-s 1372` succeeds; `tracepath` shows where the MTU drops. A
packet capture on the server shows the same full-size segment retransmitted with no ACK, and no
inbound ICMP type 3 code 4.

**Recover.** Clamp MSS on Larkspur's outbound path for the affected range, or enable
`net.ipv4.tcp_mtu_probing = 1` on the HAProxy nodes so the kernel probes smaller segments after
detecting the stall. Ask the customer to allow ICMP type 3 code 4.

**Prevent.** Never block ICMP "fragmentation needed" or ICMPv6 "Packet Too Big" on firewalls you
control; set `tcp_mtu_probing = 1` on internet-facing nodes; with DSR, make sure ICMP addressed to
the VIP reaches the node that sent the packet (doc 03, `F-05`). The costs are negligible.

### W-05 · TIME_WAIT accumulation on the side that closes first

**What you see.** `ss -s` shows hundreds of thousands of TIME_WAIT sockets on a proxy or backend,
and someone opens an incident about it — or the kernel logs `TCP: time wait bucket table overflow`.

**Mechanism.** Every connection closed actively leaves a TIME_WAIT entry for 60 s. An HAProxy node
closing 2,500 backend connections per second holds `2,500 × 60 = 150,000`. On the server side
(listening port) these cost a few hundred bytes each and nothing else; on the connecting side they
consume ephemeral ports per destination (`W-01`). Above `tcp_max_tw_buckets`, new TIME_WAIT
sockets are destroyed immediately, losing the protection TIME_WAIT provides.

**Confirm it.** `ss -tan state time-wait | awk '{print $5}' | sort | uniq -c | sort -rn | head`
groups TIME_WAIT by remote address. If the top entries are backends this node connects *to*,
check the port arithmetic in `W-01`. If they are clients connecting *in*, it is memory only.

**Recover.** Usually nothing — a large TIME_WAIT count on the server side is not a fault. ⚠️ Do not
reach for `tcp_tw_recycle` (removed in Linux 4.12, and it broke NAT clients when it existed), and
do not switch to RST-on-close to make the number go down.

**Prevent.** Reuse connections so fewer are closed; where you control the protocol, arrange for the
side with the fixed destination (the client of each hop) to be the passive closer.

### W-06 · Asymmetric routing dropped by a stateful device

**What you see.** After a network change, new connections to a VIP fail or hang at the handshake
from some sources but not others; packet captures show SYNs arriving and SYN-ACKs leaving, but the
client never seems to receive them, or the final ACK never arrives at the server.

**Mechanism.** The two directions of the flow take different paths, and a stateful firewall,
conntrack, or strict reverse-path check sees only one direction, classifies the remaining packets
as invalid, and drops them. Direct server return is asymmetric by design, so any stateful device
on only one leg breaks it.

**Confirm it.** Capture at both legs and compare; check the firewall's "invalid state" or
"no session" drop counters; on Linux hosts, `conntrack -S` (`invalid`) and
`nstat -az TcpExtIPReversePathFilter`.

**Recover.** Bypass the stateful device for the VIP's traffic, or set `rp_filter` to loose mode (2)
on the affected interfaces.

**Prevent.** Put stateful inspection where it sees both directions (in front of the routers, not
between L4 and L7), or use stateless filters on DSR paths. Document which paths are asymmetric so a
later change does not add a stateful hop to one of them.

### W-07 · SYN flood exhausting half-open state

**What you see.** New connections to the VIP fail broadly; the kernel logs `Possible SYN flooding on port 443. Sending cookies.`; `ss -tan state syn-recv` is enormous; inbound packet rate is far
above normal while request rate has fallen.

**Mechanism.** Spoofed SYNs each hold half-open state for up to 63 s of SYN-ACK retries. At 10,000
SYNs per second per node that is 630,000 entries. With SYN cookies on, the kernel stops holding
state and survives; with cookies off — or where another component holds per-SYN state, such as an
L4 balancer's connection table (doc 03) — legitimate SYNs are dropped.

**Confirm it.** `nstat -az TcpExtSyncookiesSent TcpExtSyncookiesRecv TcpExtListenDrops`; source
addresses in a capture are widely scattered and never complete handshakes.

**Recover.** Make sure `net.ipv4.tcp_syncookies = 1`; reduce `tcp_synack_retries` to 2 to shorten
half-open lifetime; engage upstream DDoS filtering (doc 09 `T-08`).

**Prevent.** Keep SYN cookies on everywhere; size L4 connection tables as bounded caches (LRU)
rather than unbounded tables; put volumetric protection upstream of anything stateful.

### W-08 · NAT or port-mapping reuse resets a new connection

**What you see.** A customer behind a large NAT — Halvorsen, with 6,000 requests per second from
three addresses — reports occasional "connection reset" on connect, a fraction of a percent, with
no pattern by time of day. Other customers do not see it.

**Mechanism.** The NAT reuses an outside port while the server still holds state for the old
connection on the same five-tuple. Two variants:

- *The server is in TIME_WAIT for that tuple.* Suppose Halvorsen opens 600 new connections per
second (introduced here), 200 per NAT address, and Larkspur closes idle connections first, so
TIME_WAIT sits on the HAProxy side. Because the L4 tier hashes the same tuple to the same HAProxy
node, each NAT address has about `200 × 60 = 12,000` tuples in TIME_WAIT. If the NAT chooses
outside ports at random from 64,512, the chance a new connection lands on one of them is
`12,000 ÷ 64,512 ≈ 18.6%`. Linux accepts a SYN for a TIME_WAIT tuple only if its sequence number
or timestamp is newer than the old connection's; machines behind a NAT have unrelated clocks, so
some SYNs fail that check and are answered with an ACK for the old connection, to which the
client replies with RST.
- *The server still thinks the connection is established.* The NAT's idle timer expired on a quiet
keep-alive connection and the port was given to another machine; the new SYN hits a tuple the
server considers live, the server answers with an ACK (a "challenge ACK"), and the client resets.

**Confirm it.** Capture on the HAProxy node filtered to the customer's NAT addresses: a SYN answered
by a bare ACK rather than a SYN-ACK, followed by an RST from the client. The PAWS counters in
`nstat` (names beginning `TcpExtPAWS`) rise with the resets.

**Recover.** Ask the customer to enable keep-alive pooling (fewer new connections) and to shorten
their idle connections below their NAT's mapping timeout.

**Prevent.** Keep TCP timestamps enabled; set server idle timeouts shorter than common NAT mapping
timeouts so the server, not the NAT, ends idle connections; for very large integrators, offer
dedicated connection guidance. Each costs little; the hard part is that the fix lives on the
customer's side.

---

## What to take away

1. **A connection is state in tables, not a wire.** The client, the server, every NAT and every

   Linux host running conntrack each hold an entry, keyed by the five-tuple, with its own size and
     lifetime. Ask which table is involved before tuning anything.
2. **The five-tuple has only one free field between a fixed client and a fixed service: the source

   port.** That caps connections from one source IP to one destination at the size of the ephemeral
     range — 28,232 by default on Linux.
3. **TIME_WAIT lasts 60 seconds on Linux and is held by whoever closes first.** On a server it costs

   a little memory; on a proxy connecting to one backend address it consumes ports, capping new
     connections at about 470 per second.
4. **Larkspur's HAProxy → `search-svc` VIP ran at 333 new connections per second (71% of the

   range) and 500 on Monday peak (106%).** The fixes, best first, are connection pooling, more
     destination addresses, a wider port range, more source addresses, and `tcp_tw_reuse = 1`.
5. `tcp_tw_recycle` **was removed in Linux 4.12 and** `tcp_fin_timeout` **does not shorten TIME_WAIT.**

   Runbooks that use either are wrong.
6. **Closed connections dominate stateful tables.** On an HAProxy node with `httpclose`, 300,000

   of 336,500 conntrack entries are connections that already finished.
7. **An idle TLS connection costs about 40 KB in a proxy, an L4 flow entry a few hundred bytes.**

   HAProxy's 10,400 connections per node cost about half a gigabyte, most of it TLS state.
8. **An overflowing accept queue shows up as a one-second latency step, not an error,** because the

   kernel drops the final ACK and waits for a retransmit.
9. **Keep SYN cookies on, and never block ICMP "fragmentation needed".** The first protects

   half-open state from floods; the second is what makes path MTU discovery work, and blocking it
     produces connections where small things work and large things hang.
10. **Direct server return is asymmetric routing by design.** Any stateful device on only one of

    its two paths will drop its packets.

Next: [03-layer-4-load-balancing-nat-dsr-and-tunnels.md](03-layer-4-load-balancing-nat-dsr-and-tunnels.md),
which uses these tables and tuples to explain the four ways a layer-4 balancer can forward a packet,
and how Larkspur's L4 tier keeps 31,250 flows per node pinned to the right HAProxy node.
