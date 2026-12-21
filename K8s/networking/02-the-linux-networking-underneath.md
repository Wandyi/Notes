# The Linux Networking Underneath

Every Kubernetes networking abstraction ends up as Linux kernel state on some node. A Service becomes
a set of netfilter rules or an eBPF map entry. A pod's network becomes a namespace with one
interface and a two-line routing table. A service mesh becomes a handful of `REDIRECT` rules inside
that namespace. A NetworkPolicy becomes a chain of filter rules or another eBPF program. When the
abstraction misbehaves, the kernel state is where the truth is — and it is often the only place
the truth is written down.

This doc opens up a Copperline node and walks through the pieces one at a time: the network
namespace, the virtual cable out of it, the routing tables, the netfilter hooks and tables, the
connection tracker, address translation, ephemeral ports, listen queues, reverse-path filtering, and
the eBPF hook points that Cilium uses instead. For each piece it shows what it does, how to look at
it, and how it fails. The failure catalogue at the end (`L-01` to `L-07`) collects the failures that
belong to the kernel itself rather than to any Kubernetes component.

You do not need to become a kernel engineer to debug Kubernetes networking. You need to know about
ten kernel objects well enough to recognise them, and about ten commands to look at them. That is
what this doc teaches.

---

## Why start at the kernel

Doc 00 made the claim that the data plane rarely breaks; it executes instructions faithfully.
The data plane *is* the kernel (plus Envoy, plus the cloud network). So the kernel is where you go to
read the instructions — to see what kube-proxy, the CNI plugin, Calico and Istio actually wrote,
rather than what their configuration says they should have written.

There is a second reason. A few failures really are kernel failures: a table fills up, a queue
overflows, a port range runs out, a filter drops replies that arrive on the "wrong" interface. These
failures have no Kubernetes event, no controller log line, and no metric unless you have built one.
The application sees a timeout or a reset, and every Kubernetes object looks perfectly healthy. If
you do not know these failures exist, you will spend hours looking at Services and pods that are
fine.

---

## A pod's network is a namespace

### What a network namespace is

A **network namespace** is a kernel feature that gives a group of processes their own private copy
of the networking stack: their own list of interfaces, their own IP addresses, their own routing
table, their own netfilter rules, their own connection-tracking entries, their own port numbers,
their own `sysctl` settings under `net.*`. Two processes in different network namespaces can both
listen on port 8080 without conflict, because they are in different copies of the stack.

Every pod gets exactly one network namespace. All containers in the pod join it, which is why they
share one IP address and can reach each other on `localhost`. The namespace is created when the
pod's **sandbox** starts — a tiny "pause" container whose only job is to hold the namespace open —
and destroyed when the pod is deleted. If an application container crashes and restarts, the
namespace survives, and so does the pod's IP address.

The node itself has a network namespace too: the **host namespace** (also called the root or
initial namespace). Pods with `hostNetwork: true` — Copperline's `aws-node` (the VPC CNI agent),
`kube-proxy` and `node-local-dns` — run directly in it, which is why they do not consume a pod
address.

### What is inside the namespace

Look inside the namespace of one `checkout-svc` pod in `use1-prod-a`. The simplest way is an
**ephemeral debug container** — a temporary container that joins an existing pod's namespaces — with
an image that has networking tools (doc 14 covers the options):

```bash
kubectl --context use1-prod-a -n checkout debug -it checkout-svc-7c9f6d-x2k4p \
  --image=nicolaka/netshoot --target=checkout-svc -- bash
```

Inside:

```
$ ip -brief address
lo               UNKNOWN        127.0.0.1/8
eth0@if231       UP             100.64.37.12/32

$ ip route
default via 169.254.1.1 dev eth0
169.254.1.1 dev eth0 scope link

$ ip neigh
169.254.1.1 dev eth0 lladdr 3a:8f:1c:22:09:5e PERMANENT
```

Three things are worth understanding here, because they surprise people the first time:

1. **The address is a /32.** The pod is told it is alone on its network. It has no idea that other

   pods exist nearby. Every packet to any other address — including a pod on the same node — goes to
    the default route.
2. **The default gateway,** `169.254.1.1`**, does not exist.** It is a link-local address that the AWS

   VPC CNI puts in every pod's routing table purely so that the pod has *somewhere* to send packets.
    No machine owns it.
3. **The neighbour entry for that gateway is** `PERMANENT` and points at a hardware address. That

   hardware address belongs to the *other end* of the pod's virtual cable, on the node. So when the
    pod sends a packet to "the gateway", the packet simply comes out on the node side, where the
    node's routing takes over.

Cilium (in `use1-pci`) uses a similar trick with a different gateway address. Overlay CNIs often use
a real bridge instead. The details vary; the idea is the same: the pod gets one interface and one
route, and everything interesting happens on the node.

---

## The virtual cable: veth pairs

A **veth pair** is two virtual network interfaces connected back to back: a packet transmitted on one
is received on the other. The CNI plugin creates one per pod. One end is moved into the pod's
namespace and renamed `eth0`; the other stays in the host namespace with a generated name. On
Copperline's VPC CNI nodes those names start with `eni`; on Cilium nodes they start with `lxc`.

The `eth0@if231` above means "this interface's peer is interface number 231 in some other
namespace". On the node, you can find that peer:

```
# on the node (doc 14 shows how to get a shell there)
$ ip -brief link | grep '^eni' | head -3
eni8a1f03c2d71@if3   UP   3a:8f:1c:22:09:5e
eni2b4c77e10a9@if3   UP   1e:44:90:af:3c:12
...
$ ip route | grep 100.64.37.12
100.64.37.12 dev eni8a1f03c2d71 scope link
```

The second command is the other half of the trick. The node has a **host route** for each local pod:
"to reach `100.64.37.12`, send it down this veth". So a packet from one pod to another pod *on the
same node* goes: pod A's `eth0` → its host-side veth → the node's routing table → pod B's host-side
veth → pod B's `eth0`. It never touches a physical network card.

A packet to a pod on *another* node goes to the node's routing table, matches no host route, and
follows the node's routes out of a network interface into the VPC. With the AWS VPC CNI the VPC
itself knows which node owns `100.64.x.y`, because the CNI attached that address (as part of a /28
prefix) to that node's network interface. Doc 03 explains how.

---

## Routing tables, and why a node has more than one

A **routing table** is a list of "to reach this destination range, send via this interface (and
maybe this next hop)" entries. The kernel picks the most specific matching entry.

Linux supports **policy routing**: many routing tables, plus a list of **rules** that decide which
table to consult for a given packet, based on things like its source address or a mark set by
netfilter. You list the rules with `ip rule`.

Copperline's general clusters need policy routing for a specific reason. An `m6i.4xlarge` can have
up to eight network interfaces (ENIs). Pod prefixes are attached to *secondary* ENIs (with custom
networking, never to the primary). The VPC will only accept a packet leaving an ENI if its source
address belongs to *that* ENI. So a packet from a pod whose address lives on ENI 3 must leave the
node through ENI 3 — not through the primary interface that the main routing table's default route
points at. The VPC CNI arranges that with one rule and one table per secondary ENI:

```
$ ip rule
0:      from all lookup local
512:    from all to 100.64.37.12 lookup main
...
1536:   from 100.64.37.0/28 lookup 3
...
32766:  from all lookup main

$ ip route show table 3
default via 100.64.32.1 dev ens7
100.64.32.1 dev ens7 scope link
```

Read it as: traffic *to* a local pod uses the main table (and so the host route down its veth);
traffic *from* a pod address in the prefix `100.64.37.0/28` uses table 3, whose default route leaves
through `ens7`, the ENI that owns that prefix.

Policy routing is invisible unless you look for it, and it is the cause of scenario `L-02`: replies
that arrive on one interface when the kernel's reverse-path check expected another.

---

## Netfilter: the hooks every packet passes

### The five hooks

**Netfilter** is the kernel's framework for inspecting, changing and dropping packets. It provides
five **hooks** — fixed points in the packet's journey through the stack where registered code runs:

| Hook | When it runs | Used at Copperline by |
|---|---|---|
| `PREROUTING` | as soon as a packet arrives on any interface, before the routing decision | kube-proxy (rewrite ClusterIP to pod address for traffic arriving from pods) |
| `INPUT` | packet is addressed to this namespace itself | node-level firewalls |
| `FORWARD` | packet is passing *through* this namespace to somewhere else | Calico policy (pod traffic is forwarded by the host) |
| `OUTPUT` | packet was created by a local process | kube-proxy (for host-network processes calling Services), Istio's redirect inside the pod |
| `POSTROUTING` | just before a packet leaves on an interface | source NAT: the VPC CNI and kube-proxy's masquerade |

The important insight is that **a packet from a pod is "forwarded" from the host's point of view**.
It arrives on a veth (so it passes the host's `PREROUTING`), the host routes it, and it leaves on
another interface (`FORWARD`, then `POSTROUTING`). A packet created by a process in the host
namespace, such as the kubelet's health probe, passes `OUTPUT` instead. This is why a rule that
works for pod traffic can fail to apply to probe traffic, and the other way round.

Inside the pod's own namespace there is a separate set of the same five hooks. Istio's sidecar
injector puts its rules there: an `OUTPUT` rule in the pod's `nat` table redirects every outbound TCP
connection from the application to Envoy on port 15001, and a `PREROUTING` rule redirects every
inbound connection to Envoy on port 15006. That is how a sidecar intercepts traffic without the
application knowing. Doc 08 covers it.

```mermaid
flowchart LR
    subgraph POD["Pod network namespace"]
        APP["checkout-svc\nprocess"] --> POUT["OUTPUT hook:\nIstio redirect to Envoy"]
        POUT --> ENV["Envoy sidecar"]
        ENV --> PETH["eth0"]
    end
    PETH --> VETH["host-side veth\neni8a1f…"]
    subgraph HOST["Host network namespace"]
        VETH --> PRE["PREROUTING:\nkube-proxy DNAT,\nconntrack lookup"]
        PRE --> RT["routing decision:\nip rule, tables"]
        RT --> FWD["FORWARD:\nCalico policy"]
        FWD --> POST["POSTROUTING:\nSNAT if leaving the VPC"]
    end
    POST --> ENI["ENI to the VPC"]
```

### Tables and chains

Each hook can run rules from several **tables**, each table with a purpose: `raw` (before connection
tracking, used to exempt traffic from it), `mangle` (change packet fields, set marks), `nat` (address
translation, consulted only for the first packet of a connection), and `filter` (accept or drop).
Rules are grouped into **chains**; a rule can jump to another chain. kube-proxy's chains are named
`KUBE-SERVICES`, `KUBE-SVC-…`, `KUBE-SEP-…` and so on; Calico's start with `cali-`; Istio's start
with `ISTIO_`.

### iptables versus nftables

There are two command-line front ends for writing netfilter rules:

- **iptables**, the original. Rules live in fixed tables and chains, are evaluated top to bottom,
and are replaced in bulk: to change one rule, a writer typically dumps the whole table, edits it,
and loads it back with `iptables-restore`. Evaluation is linear — a packet to a Service is
compared against Service rules one after another.
- **nftables**, the successor. It has sets and maps (so "is this destination one of these 268
ClusterIPs, and if so which chain?" is a single hash lookup rather than 268 comparisons) and
supports incremental changes.

⚠️ A complication that causes real incidents: modern distributions ship an `iptables` command that is
actually a translation layer writing *nftables* rules (`iptables-nft`), alongside the older
`iptables-legacy` that writes to the original kernel tables. The two backends are separate. Rules
written with one are invisible to `iptables-save` from the other, and **both sets of rules run**.
If kube-proxy writes through one backend and another agent writes through the other, each sees only
its own rules, and neither can reason about the combined effect. Scenario `L-05`.

To see which backend a binary uses:

```
$ iptables --version
iptables v1.8.10 (nf_tables)      # the nft backend
```

and to see everything the kernel is actually running, regardless of who wrote it:

```
$ nft list ruleset | less          # includes iptables-nft rules, shown in nft syntax
$ iptables-legacy-save | wc -l     # anything written through the legacy backend
```

Copperline's general clusters run kube-proxy in iptables mode on the nft backend. Doc 04 explains
the alternatives (IPVS, nftables mode, eBPF) and why the choice matters at 28,000 rules.

---

## Connection tracking

### What conntrack is for

Address translation creates a problem. When kube-proxy rewrites the first packet of a connection
from `checkout-svc` to `inventory-svc`'s ClusterIP `172.20.88.14:8080` into a packet to the pod
`100.64.41.7:8080`, the reply comes back *from* `100.64.41.7`. The client opened a connection to
`172.20.88.14`; if a reply arrives from a different address, the client's TCP stack ignores it.
Someone has to remember the rewrite and reverse it on every reply, and apply it to every later packet
of the same connection without re-evaluating the rules.

That someone is **conntrack**, the kernel's connection tracker. For every connection (TCP, UDP or
ICMP) passing through netfilter, it stores one entry with two directions:

```
$ conntrack -L -d 172.20.88.14 2>/dev/null | head -1
tcp 6 86397 ESTABLISHED src=100.64.37.12 dst=172.20.88.14 sport=41822 dport=8080
    src=100.64.41.7 dst=100.64.37.12 sport=8080 dport=41822 [ASSURED] mark=0 use=1
```

The first half is the original direction as the client sent it. The second half is what the reply
is expected to look like — from the real pod. The number `86397` is the seconds remaining before the
entry expires if no more packets arrive.

Only the first packet of a connection is evaluated against the `nat` table. Every later packet, and
every reply, is matched against the conntrack entry instead. This has a consequence you will meet
again in doc 04: **changing kube-proxy's rules does not affect connections that already exist.** A
connection to a deleted pod keeps using its old entry until it ends or the entry times out.

### How long entries live

Each entry has a timeout that depends on the protocol and state. The values that matter (kernel
defaults, as adjusted by kube-proxy on Copperline's nodes):

| State | Timeout | Who set it |
|---|---|---|
| TCP `ESTABLISHED` | 86,400 s (24 hours) | kube-proxy; the kernel default is 5 days |
| TCP `CLOSE_WAIT` | 3,600 s | kube-proxy |
| TCP `TIME_WAIT` | 120 s | kernel default |
| UDP, reply seen once | 30 s | kernel default |
| UDP, traffic seen repeatedly both ways | 120 s | kernel default on Copperline's kernel |

Note the `TIME_WAIT` line. After a TCP connection closes normally, its conntrack entry stays for **two
minutes**. A node that sees many short connections accumulates entries for connections that no
longer exist. That is the mechanism of `L-01`.

### The size of the table

The table has a fixed maximum, `net.netfilter.nf_conntrack_max`. Doc 01 derived Copperline's value:
kube-proxy sets it to 32,768 per CPU with a floor of 131,072, so a 16-vCPU node gets **524,288**
entries. The busiest general nodes hold about **140,000** at peak.

When the table is full, the kernel **drops the first packet of every new connection** and writes
`nf_conntrack: table full, dropping packet` to the kernel log. Existing connections keep working,
because their entries already exist. So the symptom is not "the node is down"; it is "new connections
from or through this node time out at random, and retries sometimes work" — the retries succeed
when an old entry happens to expire.

You can check the table at any time:

```
$ sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max
net.netfilter.nf_conntrack_count = 141877
net.netfilter.nf_conntrack_max = 524288

$ conntrack -S | head -2        # per-CPU statistics, including drops
cpu=0  found=0 invalid=211 insert=0 insert_failed=0 drop=0 early_drop=0 error=0 search_restart=14
```

`drop` and `early_drop` counting upward mean the table is full or nearly full. `insert_failed` means
two packets raced to create the same entry — the mechanism behind the five-second DNS stalls of
`D-02` in [05-dns-inside-the-cluster.md](05-dns-inside-the-cluster.md).

### Cilium keeps its own tables

In `use1-pci`, Cilium tracks connections in its own eBPF maps instead of (for most traffic) the
kernel's conntrack. Those maps have their own maximum sizes, set by Cilium's configuration (by
default as a fraction of node memory). The commands differ — run them inside the Cilium agent pod:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg bpf ct list global | wc -l
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg metrics list | grep -i ct
```

The failure is the same in principle — a full table drops new flows — but the counters and log lines
are Cilium's, not the kernel's. Doc 14 lists both sets.

---

## Address translation: DNAT and SNAT

**DNAT** (destination NAT) rewrites where a packet is going. kube-proxy uses DNAT to turn a ClusterIP
into a pod address. **SNAT** (source NAT) rewrites where a packet appears to come from;
**masquerade** is SNAT to "whatever address the outgoing interface has".

Copperline's nodes do SNAT in two situations, and both matter later:

1. **Traffic leaving the VPC.** The VPC CNI, by default, source-NATs pod traffic whose destination is

   outside the VPC's own address ranges to the node's primary address. So when a pod in
    `use1-prod-a` (`100.64.37.12`) connects to `use1-pci`'s east-west gateway load balancer at a
    `10.40.x.x` address — outside `use1-prod-a`'s VPC — the packet leaves with the source address of
    the node, `10.10.x.x`. This is not optional for Copperline: the pod address is ambiguous outside
    its cluster (every cluster uses `100.64.0.0/16`), so the far side could not route a reply to it.
    But it means the far side never sees which pod called. Scenario `L-07`.
2. **Hairpin and node-port traffic.** When kube-proxy sends a packet to a pod that is also its source

   (a pod calling its own Service and getting itself), or when traffic arrives at a node port and
    must be forwarded to a pod on another node, kube-proxy marks the packet for masquerade so that the
    reply comes back through the same node. Doc 04 (`S-07`) and doc 06 (`N-03`) cover these.

SNAT has a resource cost that DNAT does not: the translator must pick a **source port** for each
translated connection, and the combination (source address, source port, destination address,
destination port, protocol) must be unique. When many connections go from one translated address to
one destination, ports become the limit — at the node, at a NAT gateway (`F-05`), and inside a
single pod (`L-03`).

---

## Ephemeral ports and TIME_WAIT

When a client opens a TCP connection without choosing a source port, the kernel picks one from the
**ephemeral port range**, `net.ipv4.ip_local_port_range`. The Linux default is 32768 to 60999:

```
Ephemeral ports:     60,999 − 32,768 + 1                             = 28,232
```

A TCP connection is identified by its four-tuple (source address, source port, destination address,
destination port). So from one source address to one destination address and port, at most 28,232
connections can exist at once.

When the client closes a connection first, its socket enters **TIME_WAIT** for 60 seconds (a fixed
value in Linux) and the port cannot be reused for the same destination during that time. So a client
that opens a *new* connection for every request to the same destination can sustain at most:

```
New connections per second to one destination:   28,232 ÷ 60 s       ≈ 470 per second
```

That is the same ceiling the [`LoadBalancing`](../../LoadBalancing/README.md) primer derives for an
HAProxy node, and for the same reason. Because each pod has its own network namespace, each pod has
its own 28,232 ports — so this limit is per pod per destination, not per node. Two things change
it: connection reuse (keep-alive or pooling removes the problem entirely) and the
`tcp_tw_reuse` setting, which lets the kernel reuse a TIME_WAIT port for a new outgoing connection
when TCP timestamps prove it is safe.

Inside a mesh, the application's connections go to its own sidecar over a redirected socket, and
Envoy pools connections upstream, so application-level connection churn rarely reaches the network.
The pods that hit this limit at Copperline are the ones **outside** the mesh: batch jobs, which
Copperline deliberately runs without sidecars so that they can exit cleanly. Scenario `L-03`.

---

## Listen queues

A server process calls `listen()` on a socket with a **backlog** argument: how many fully established
connections may wait for the application to `accept()` them. The kernel caps the backlog at
`net.core.somaxconn` (4,096 by default on modern kernels). When the queue is full and another
client completes the handshake, the kernel by default *ignores* the client's final handshake packet.
The client believes it is connected; the server has no record of it. The client then retransmits,
and the connection eventually succeeds after one or more retransmission delays of 1 s, 2 s, 4 s and
so on, or times out.

Many application servers pass a much smaller backlog than the kernel allows. Apache Tomcat's default
`acceptCount` is **100**; Java's plain `ServerSocket` defaults to **50**; Node.js uses 511. The kernel
counts every overflow:

```
$ nstat -az TcpExtListenOverflows TcpExtListenDrops
TcpExtListenOverflows     1834       0.0
TcpExtListenDrops         1834       0.0

$ ss -ltn 'sport = :8080'
State   Recv-Q  Send-Q  Local Address:Port
LISTEN  101     100     0.0.0.0:8080
```

For a listening socket, `ss` shows the current accept-queue length in `Recv-Q` and the backlog limit
in `Send-Q`. `101` waiting against a limit of `100` means the queue is overflowing right now.

Run these inside the *pod's* namespace, not on the node: each namespace has its own counters. Scenario
`L-04` shows why this overflow appears at Copperline as Envoy errors rather than as client timeouts.

---

## Reverse-path filtering

**Reverse-path filtering** is a kernel check against spoofed source addresses. With the strict setting,
when a packet arrives on an interface, the kernel asks: "if I were sending a reply to this packet's
source address, would I send it out of this same interface?" If not, the packet is dropped, silently.

The setting is `net.ipv4.conf.<interface>.rp_filter`: `0` off, `1` strict, `2` loose (accept the
packet if the source is reachable through *any* interface). ⚠️ The kernel uses the **higher** of the
interface's value and the value under `conf.all`. So setting `conf.all.rp_filter=1` makes every
interface strict, whatever its own value says.

Strict filtering and policy routing do not mix well. The check uses the routing decision for the
reply, and with several ENIs and per-ENI tables the answer depends on rules the strict check may not
evaluate the way you expect. The VPC CNI sets loose filtering on the interfaces where it needs it;
hardened machine images that set `conf.all.rp_filter=1` undo that. Scenario `L-02`.

---

## eBPF: programs at hook points

**eBPF** lets a privileged agent load small programs into the kernel, verified for safety, that run
at specific hook points. The hooks Kubernetes dataplanes use:

- **XDP** — on the network card's receive path, before the kernel builds its usual packet structure.
Used for very fast dropping or forwarding of traffic arriving at the node.
- **tc (traffic control) ingress and egress** — on any interface, including each pod's veth. Cilium
attaches its main programs here: policy enforcement, service translation for traffic that did not
go through the socket hooks, and its own connection tracking.
- **Socket and cgroup hooks** — run when a process calls `connect()`, `sendmsg()` and similar.
Cilium's **socket-level load balancing** uses these: when `payments-api` connects to the ClusterIP
of `ledger-svc`, the program rewrites the destination *before any packet exists*. The socket is
connected straight to a backend pod's address.

That last point changes how debugging looks. In `use1-prod-a` (iptables), a packet capture inside
the client pod shows the ClusterIP as the destination, and the rewrite happens on the node. In
`use1-pci` (Cilium), a capture inside the client pod already shows the backend pod's address,
because the translation happened at `connect()`. Neither is wrong; they are different dataplanes,
and a person who has only used one will misread a capture from the other.

eBPF state is also not visible to `iptables-save` or `conntrack -L`. You read it with the dataplane's
own tools (`cilium-dbg bpf lb list`, `cilium-dbg bpf ct list global`, `cilium-dbg bpf policy get`)
or generic ones like `bpftool`. A useful tool for any dataplane is **pwru** ("packet, where are
you?"), which traces a packet through kernel functions and reports where it was dropped. Doc 14
covers these.

---

## Looking at a pod's namespace from the node

Ephemeral debug containers are the easiest way in, but sometimes you cannot use them (the pod is
crash-looping, or the cluster's policy forbids them in `payments`). From a shell on the node you can
enter a container's network namespace directly:

```bash
# on the node: find the container, then its process ID, then enter only its network namespace
crictl ps --name checkout-svc -q
crictl inspect --output go-template --template '{{.info.pid}}' 4f1c9a2e7b3d
nsenter -t 81234 -n ss -tanp
nsenter -t 81234 -n tcpdump -ni eth0 -c 50 port 8080
```

`nsenter -n` enters only the network namespace, so you use the *node's* tools (`ss`, `tcpdump`)
against the *pod's* network. This is the most reliable way to capture traffic exactly as the pod sees
it.

⚠️ Capturing on the node's own interfaces (the ENIs) shows traffic after SNAT and, on Cilium nodes,
after socket-level translation. Capturing on the pod's `eth0` shows it before. When two captures
disagree, they are usually both right, taken at different hops.

---

## The kernel failure catalogue

### L-01 · The conntrack table fills and new connections are silently dropped

**What you see.** On a few nodes in `use1-prod-b`, new connections time out while existing ones keep
working. Envoy sidecars on those nodes report upstream connect timeouts (`UF` with
`connection timeout` in the access log; see `M-04` in
[08-service-mesh-mtls-and-l7-traffic.md](08-service-mesh-mtls-and-l7-traffic.md)). kubelet
readiness probes on the same nodes start failing intermittently, so pods flap between ready and not
ready. Other nodes are fine. Nothing in Kubernetes events explains it.

**Mechanism.** Every connection forwarded through a node takes a conntrack entry, and every closed
connection keeps its entry for 120 seconds in `TIME_WAIT`. A node holding 140,000 entries normally
has 384,288 spare. Copperline filled them like this.

`pricing-svc` answers about **18,000 calls per second** per US cluster at peak from 36 pods
(introduced here) — product tiles show prices everywhere. A well-meant change to its Istio
`DestinationRule` set `maxRequestsPerConnection: 1`, intended to spread load evenly across pods after
someone noticed long-lived connections favouring old pods (`S-04` in
[04-services-kube-proxy-and-ebpf-dataplanes.md](04-services-kube-proxy-and-ebpf-dataplanes.md)).
That setting makes every caller's Envoy open a **new TCP connection for every request**. The busiest
node happened to host 8 of the 36 `pricing-svc` pods:

```
Calls per pricing-svc pod:          18,000 ÷ 36                        = 500 per second
New connections into that node:     8 pods × 500                       = 4,000 per second
TIME_WAIT entries held at once:     4,000/s × 120 s                    = 480,000
Plus the node's normal load:        480,000 + 140,000                  = 620,000
Table maximum:                                                           524,288
Time to fill from 140,000:          (524,288 − 140,000) ÷ 4,000/s      ≈ 96 seconds
```

Ninety-six seconds after the change reached that node's callers, the table was full. From then on,
the kernel dropped the first packet of any new connection through that node — not only connections
to `pricing-svc`, but kubelet probes and every other pod's new connections too.

**Confirm it.** On the suspect node:

```bash
sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max
dmesg -T | grep -i 'nf_conntrack: table full' | tail -3
conntrack -S | awk '{print $1, $6, $7}'        # cpu, drop, early_drop
conntrack -L -p tcp --state TIME_WAIT 2>/dev/null | awk '{print $8}' | sort | uniq -c | sort -rn | head
```

The last command groups `TIME_WAIT` entries by destination: thousands pointing at `pricing-svc` pod
addresses on port 8080 identifies the source of the churn. Across the fleet, the node-exporter metric
`node_nf_conntrack_entries / node_nf_conntrack_entries_limit` above 0.9 on a handful of nodes, with
the rest at 0.3, confirms that it is placement-specific.

**Recover.** Remove the cause first: revert the `DestinationRule`. The table drains as `TIME_WAIT`
entries expire, within two minutes. If you need relief before that, raise the maximum on the
affected nodes (`sysctl -w net.netfilter.nf_conntrack_max=1048576`) — each entry costs a few hundred
bytes of kernel memory, so doubling the table costs a few hundred megabytes, which a 64 GiB node can
afford. ⚠️ Do not restart kube-proxy or flush the table with `conntrack -F` to "clear it": flushing
also deletes the entries of healthy established connections, which then break on their next packet.

**Prevent.** Alert per node on conntrack usage above 75% of the limit, not on a cluster average. Treat
any change that increases connection churn — disabling keep-alive, `maxRequestsPerConnection: 1`,
very short idle timeouts — as a capacity change and estimate its conntrack cost with the arithmetic
above. To rebalance long-lived connections, use a maximum connection *duration* (minutes, not one
request), which creates a few new connections per minute instead of one per request. Spread dense
services across nodes with ++topology spread constraints++, so that eight replicas of one hot service do
not share a node.

### L-02 · Asymmetric routing and reverse-path filtering drop replies

**What you see.** After a new node group is introduced in `euw1-prod-a`, pods on those nodes can
reach some destinations but not others. Connections to pods on the same node work; connections to
some pods on other nodes hang on the first packet. Nodes from the old node group are unaffected.
`ping` from the node to the same destinations works.

**Mechanism.** The new node group used a hardened machine image that follows a common security
benchmark, which sets `net.ipv4.conf.all.rp_filter=1` (strict). Because the kernel uses the higher of
`all` and the per-interface value, every interface became strict, overriding the loose setting the
VPC CNI relies on. A pod's traffic leaves through the secondary ENI that owns its prefix (policy
routing, table 3 above). Replies arrive on that ENI. For some source addresses the strict check
computes the reverse route using a different table from the one that delivered the packet,
concludes the reply arrived on the "wrong" interface, and drops it. Which destinations fail depends
on which ENI the pod's prefix lives on — which is why it looks random.

**Confirm it.** Compare the settings on a good node and a bad node:

```bash
sysctl -a 2>/dev/null | grep '\.rp_filter'
nstat -az TcpExtIPReversePathFilter
```

A non-zero and rising `TcpExtIPReversePathFilter` counter (packets dropped by the check) on the new
nodes only, together with `conf.all.rp_filter = 1`, confirms it. A packet capture on the secondary
ENI shows the replies arriving; a capture on the pod's veth shows them never delivered.

**Recover.** Set `net.ipv4.conf.all.rp_filter=2` (loose) on the affected nodes, and cordon and replace
them with a corrected image. Loose mode keeps most of the anti-spoofing value: the source must still
be reachable through some interface.

**Prevent.** Make the node image's network `sysctl` values part of the platform's node-image test: boot
a node, run a pod on a secondary-ENI prefix, and test a cross-node connection before the image is
published. When adopting a security benchmark, list its networking settings explicitly and check
each against the CNI plugin's documentation; reverse-path filtering, IP forwarding and ICMP
redirects are the usual conflicts.

### L-03 · Ephemeral port exhaustion and TIME_WAIT on a busy client

**What you see.** A batch job, `pricing-sync`, which recomputes prices for all dark stores every 15
minutes, fails partway through with `connect: cannot assign requested address` (`EADDRNOTAVAIL`).
Retrying the job sometimes succeeds. The Redis cache it writes to is healthy and lightly loaded.

**Mechanism.** `pricing-sync` runs without an Istio sidecar (Copperline excludes jobs from the mesh)
and its Redis client was configured to open a connection per write. It writes to the
`pricing-cache` Service's single primary at about **600 writes per second per pod** (introduced
here). From one pod to one destination, the ceiling derived above is about 470 new connections per
second:

```
Ports consumed per second:      600
Ports released per second:      28,232 ÷ 60 s TIME_WAIT                ≈ 470
Net loss per second:            600 − 470                              = 130
Time to exhaust from empty:     28,232 ÷ 130                           ≈ 217 s, about 3.6 minutes
```

After about three and a half minutes the pod's namespace has no free port for that destination, and
every new `connect()` fails immediately. Because the limit is per pod per destination, adding more
pods of the job hides the problem, and removing them brings it back.

**Confirm it.** Inside the job pod's namespace:

```bash
ss -tan state time-wait | wc -l
ss -tan state time-wait '( dport = :6379 )' | wc -l
cat /proc/sys/net/ipv4/ip_local_port_range
```

A TIME_WAIT count near 28,000 for one destination port is decisive.

**Recover.** Restart the job with fewer writes per second, or with more pods so that each pod's rate
is under 470 per second. Do not raise the rate further "to finish faster".

**Prevent.** Use a connection pool; it is the only real fix, and it removes the problem completely.
If a client must make many short connections, widen the pod's port range with the
`net.ipv4.ip_local_port_range` sysctl (it is on Kubernetes' list of safe, namespaced sysctls, so a
pod can set it in its security context) and consider `net.ipv4.tcp_tw_reuse=1` (check whether your
kubelet allows it). Neither is a substitute for reuse.

### L-04 · Listen backlog overflow: SYNs dropped while the application looks idle

**What you see.** `inventory-svc` in `use1-prod-a` shows a p99 latency that jumps from 15 ms to just
over 1 second during the evening peak, with a second cluster of requests at about 3 seconds. Its CPU
is at 35%, below the autoscaler's 60% target, so it does not scale. Callers' Envoy sidecars log a
small rate of upstream connection timeouts and resets.

**Mechanism.** `inventory-svc` runs on Tomcat with the default `acceptCount` of 100. Its worker
threads are blocked waiting on a slow downstream (`store-stock-db`), so they accept new connections
slowly. Inbound connections in a mesh arrive from the local Envoy over the pod's loopback interface,
and Envoy opens new upstream connections when its pool is exhausted at peak. When more than 100
completed handshakes are waiting, the kernel drops the final handshake packet, and the connecting
Envoy retransmits after 1 second, then after 2 more seconds. The latency clusters at 1 s and 3 s are
the signature of those retransmission delays. CPU stays low because the threads are waiting, not
working — so the autoscaler, which only sees CPU, sees nothing wrong.

**Confirm it.** Inside the `inventory-svc` pod's namespace:

```bash
nstat -az TcpExtListenOverflows TcpExtListenDrops      # rising during the peak
ss -ltn 'sport = :8080'                                 # Recv-Q at or above Send-Q
```

Rising overflow counters in the pod, while the node-level counters are flat, show the problem is this
socket's queue.

**Recover.** Scale `inventory-svc` out manually: more pods means more accept queues and more threads.
Raise the backlog (`acceptCount`) to something like 1,024 in the next deploy; the kernel will cap it
at `somaxconn`.

**Prevent.** Set application backlogs explicitly instead of inheriting framework defaults. Export
`TcpExtListenOverflows` per pod as a metric (doc 15) and alert when it increases. Autoscale
thread-pool-bound services on concurrency or latency, not only CPU, because blocked threads use no
CPU.

### L-05 · Two agents fight over netfilter rules

**What you see.** After the general clusters' node image is updated, Services work from some nodes
and not others. On bad nodes, ClusterIP connections hang while pod-to-pod connections work. Or,
separately: kube-proxy's logs on busy nodes show `Another app is currently holding the xtables lock`,
and its sync duration rises from 1.1 s to over 10 s.

**Mechanism.** Two distinct ways that more than one agent writing netfilter rules goes wrong:

1. **Mixed backends.** The new image's `iptables` command uses the nft backend, but one node-level

   agent bundled its own `iptables` binary using the legacy backend. kube-proxy's image picks its
    backend by checking which one already holds more rules when it starts. On nodes where the agent
    started first and wrote enough legacy rules, kube-proxy chose legacy too, and wrote its Service
    rules there, while Calico and the VPC CNI wrote to nft. Both sets run, in an order neither agent
    controls, and Calico's rules no longer saw the marks kube-proxy's rules set. Which nodes are bad
    depends on start-up order — so it looks random.
2. **Lock contention.** iptables writers take a global lock, `/run/xtables.lock`, while they modify

   rules. With 28,000 rules, a full `iptables-restore` takes long enough that kube-proxy, Calico's
    Felix and the VPC CNI queue behind each other. kube-proxy waits, and endpoint changes reach the
    node's rules late (`S-05` in
    [04-services-kube-proxy-and-ebpf-dataplanes.md](04-services-kube-proxy-and-ebpf-dataplanes.md)).

**Confirm it.** On a bad node, count rules in each backend and compare with a good node:

```bash
iptables-legacy-save 2>/dev/null | grep -c KUBE-
iptables-nft-save 2>/dev/null | grep -c KUBE-
```

Any `KUBE-` rules in both backends on one node confirms mixed backends. For contention, look for the
lock message in kube-proxy's logs and compare `kubeproxy_sync_proxy_rules_duration_seconds` across
nodes.

**Recover.** For mixed backends, cordon and replace the bad nodes; do not try to clean up rules by hand
on a live node. For contention, reduce the rate of changes (pause the deploy that is churning
endpoints) and give kube-proxy and Calico enough CPU that they are not throttled while holding the
lock.

**Prevent.** Make every node agent use the host's iptables backend, and test that in the node-image
pipeline. Move off bulk iptables rewriting: kube-proxy's nftables mode or an eBPF dataplane removes
both the global lock and most of the rewriting (doc 04).

### L-06 · A host firewall or security agent drops pod traffic

**What you see.** Pods on one node group in `use1-prod-b` cannot receive traffic from other nodes on
some ports. Health checks from the kubelet on the same node pass. Pod-to-pod traffic within the node
works. The problem started the day the security team rolled out a host intrusion-detection agent to
"one node group as a pilot".

**Mechanism.** The agent installed its own nftables table with a `FORWARD` chain whose policy drops
traffic it does not recognise, at a priority that runs before Calico's and kube-proxy's chains. Pod
traffic is *forwarded* traffic from the host's point of view, so it hit the agent's chain. The
kubelet's probes are created on the host and pass through `OUTPUT`, not `FORWARD`, so they were
unaffected — which made every Kubernetes health signal look green.

**Confirm it.** On a bad node:

```bash
nft list tables
nft list chain inet <agent_table> forward
nft monitor trace     # with a trace rule added, shows which chain dropped a test packet
```

A table that exists on bad nodes and not on good ones, with a drop policy in a forward hook, is the
answer. `pwru` (doc 14) shows the exact kernel function where a test packet was dropped.

**Recover.** Disable the agent's network enforcement on the pilot node group, or cordon and drain the
group back to the previous image.

**Prevent.** Any software that installs netfilter rules or eBPF programs on a node is part of the
Kubernetes dataplane, whoever owns it. Require it to go through the same node-image testing as the
CNI plugin, including a cross-node pod-to-pod test on several ports.

### L-07 · Source NAT hides the real client and breaks allow-lists

**What you see.** Copperline's loyalty-points system runs on virtual machines in a separate VPC
(`10.50.0.0/16`), reached over the Transit Gateway. Its security group allows only the addresses of
the `loyalty-adapter` pods. Calls from `loyalty-adapter` in `use1-prod-a` fail with connection
timeouts. When an engineer instead allows "all of `use1-prod-a`'s nodes", it works — until the next
node replacement, when it breaks again for some pods.

**Mechanism.** The destination is outside `use1-prod-a`'s VPC, so the VPC CNI source-NATs the
packets to the node's primary address. The loyalty VPC never sees a `100.64` pod address — and it
could not route a reply to one if it did, because that range is ambiguous across Copperline's VPCs.
Allowing node addresses works only for nodes that exist when the rule is written. Karpenter replaces
nodes constantly, so the allow-list goes stale.

**Confirm it.** Capture on the destination side (VPC Flow Logs for the loyalty instances' interfaces,
or `tcpdump` on a loyalty VM) and look at the source address: it is a `10.10.x.x` node address, not
a `100.64` pod address. On the node, `iptables -t nat -S | grep -i snat` shows the CNI's SNAT rule.

**Recover.** Allow the node *subnets* (or, better, the node security group, if the two VPCs' security
groups can reference each other across the Transit Gateway — check whether your setup permits it) on
the destination, as a temporary measure.

**Prevent.** Do not use source addresses as identity across cluster boundaries. Use something that
survives translation: mutual TLS with workload identity (the mesh, if the destination can join it),
or a dedicated egress path with stable addresses (an egress gateway, `F-06` in
[07-network-policy-and-egress.md](07-network-policy-and-egress.md)). If you truly need pod addresses
visible outside the VPC, the pod range must be unique and routable — which is the decision doc 09
(`T-01`) explains Copperline deliberately did not make.

---

## What to take away

1. **A pod's network is a namespace with one interface and one route.** Everything interesting —

   routing, rewriting, filtering — happens on the node, in the host namespace, and on Cilium nodes in
    eBPF programs.
2. **Pod traffic is forwarded traffic; probe traffic is local traffic.** They pass different netfilter

   hooks, which is why a rule can break one and leave the other green.
3. **conntrack remembers every rewrite, and existing connections ignore new rules.** It is a fixed-size

   table: Copperline's 524,288 entries fill in 96 seconds when one change makes 4,000 new connections
    per second through a node, each kept 120 seconds after it closes.
4. **Ports are per pod per destination.** One pod can open about 470 new connections per second to one

   destination without reuse. Pooling is the fix; sysctls only widen the margin.
5. **Kernel failures have no Kubernetes events.** Listen overflows, reverse-path drops, conntrack

   drops and port exhaustion are visible only in kernel counters. Export the counters before you need
    them.
6. **Anything that writes netfilter rules or loads eBPF programs is part of the dataplane** — the

   security agent and the node image included — and needs the same testing as the CNI plugin.
7. **Two captures at two hops can both be right.** Know which side of SNAT, DNAT and socket-level

   translation you captured on before you compare them.

Next: [03-pod-networking-and-the-cni.md](03-pod-networking-and-the-cni.md), which explains how a pod
gets its address in the first place, why addresses run out per zone, and what happens when packets
are bigger than the path.
