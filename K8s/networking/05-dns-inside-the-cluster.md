# DNS Inside the Cluster

Almost every call between Copperline's services begins with a name: `inventory-svc.inventory`,
`payments-api.payments.svc.cluster.local`, `sqs.us-east-1.amazonaws.com`. Before a single packet
goes to the destination, something has to turn that name into an address. Inside Kubernetes that
"something" is a chain of four pieces of software — the C library's resolver in your container,
optionally a DNS proxy in your sidecar, optionally a cache on your node, and CoreDNS — and then,
for names outside the cluster, the cloud provider's resolver.

DNS problems have a reputation for being mysterious, and the reputation is earned for one reason:
**DNS failures almost never look like DNS failures.** They look like a five-second pause in the
middle of a request, a burst of `i/o timeout` errors after a routine restart, a service that
"cannot reach" a dependency that is perfectly healthy, or a node where everything is slow. This doc
teaches you how a name is resolved inside a pod, step by step, derives what Kubernetes' defaults
cost at Copperline's scale, and then catalogues the eight DNS failures (`D-01` to `D-08`) that
account for nearly all DNS incidents.

Doc 01 derived the headline numbers this doc builds on: about **4,100 application lookups per
second** in each US cluster become about **26,240 DNS queries per second**, of which about **69%**
ask for names that do not exist; and right after CoreDNS restarts, each CoreDNS pod sends about
**1,093 packets per second** to a VPC resolver that accepts at most **1,024** per network
interface. By the end of this doc you will know exactly why each of those numbers is what it is,
and what changes each one.

---

## The cast: who answers a DNS query in a pod

When `checkout-svc` asks for `inventory-svc.inventory`, these are the pieces involved, in order:

1. **The stub resolver.** This is the code inside your process that sends DNS queries. In most
   containers it is the GNU C library (**glibc**), whose behaviour is controlled by the file
   `/etc/resolv.conf`. Images built on Alpine Linux use **musl** instead, which behaves differently
   in ways that matter below. Go programs usually use Go's own resolver, which reads the same file
   and mostly follows the same rules. "Stub" means it does not do the hard work of DNS itself; it
   asks a server and waits.
2. **The sidecar's DNS proxy (optional).** At Copperline, Istio's DNS proxying is on (doc 01). The
   sidecar's iptables rules redirect the pod's outgoing DNS queries to a small DNS server inside the
   Envoy sidecar's agent, which answers names it knows from the mesh and forwards everything else.
3. **A node-local cache (optional).** **NodeLocal DNSCache** is a DNS cache that runs as a DaemonSet
   — one copy on every node — so that queries never leave the node when the answer is cached.
   Copperline did not run it when doc 01's numbers were measured; this doc explains why it should.
4. **CoreDNS.** The cluster's DNS server. It runs as a Deployment (six replicas in each US cluster)
   behind a Service named `kube-dns` in the `kube-system` namespace, whose ClusterIP —
   `172.20.0.10` on Copperline's EKS clusters — is the `nameserver` line in every pod's
   `resolv.conf`. CoreDNS answers `cluster.local` names itself, from its watch of Services and
   EndpointSlices, and forwards all other names.
5. **The upstream resolver.** On AWS this is the **Route 53 Resolver**, also called the "Amazon
   provided DNS" or the VPC resolver, reachable at the VPC's base address plus two (`10.10.0.2` in
   `use1-prod-a`) and at `169.254.169.253`. It resolves internet names and private hosted zones.

```mermaid
flowchart LR
    APP["checkout-svc process\nglibc stub resolver"] -->|"UDP 53 to 172.20.0.10"| SC["Envoy sidecar\nDNS proxy"]
    SC -->|"mesh names:\nanswered in the pod"| APP
    SC -->|"other names"| KP["kube-proxy rules\nDNAT to one CoreDNS pod"]
    KP --> CD["CoreDNS\n6 replicas"]
    CD -->|"cluster.local:\nanswered from its watch"| KP
    CD -->|"everything else"| VPC["VPC resolver\n1,024 packets/s per interface"]
```

The arrow from the stub resolver to CoreDNS is drawn through kube-proxy for a reason. The
nameserver address `172.20.0.10` is a ClusterIP: no machine owns it. Every DNS packet a pod sends
is rewritten by netfilter rules into a packet to one specific CoreDNS pod, and **conntrack** (the
kernel's connection tracker, doc 02) records that rewrite so the reply can be rewritten back. DNS is
the busiest user of those rules in the whole cluster, which is why two of the failures below
(`D-02` and part of `D-03`) are really netfilter failures wearing a DNS costume.

---

## How the stub resolver turns one name into many queries

### What `resolv.conf` says

The kubelet writes every pod's `/etc/resolv.conf` when the pod starts. For a pod in the `checkout`
namespace in a US cluster:

```
search checkout.svc.cluster.local svc.cluster.local cluster.local ec2.internal
nameserver 172.20.0.10
options ndots:5
```

Three lines, three ideas:

- **`nameserver`** is the server to ask. One address, the `kube-dns` ClusterIP.
- **`search`** is a list of suffixes the resolver may append to a name. The first three are added by
  the kubelet, built from the pod's namespace; the last, `ec2.internal`, is inherited from the
  node's own `resolv.conf` (in `euw1-prod-a` it is `eu-west-1.compute.internal`).
- **`ndots:5`** is the rule for *when* to use the search list: **if the name contains fewer than
  five dots, try it with each search suffix first, in order, and only after all of those fail, try
  the name exactly as written.** If the name has five or more dots, try it as written first.

There is one escape: a name that ends with a dot, such as `sqs.us-east-1.amazonaws.com.`, is called
**fully qualified**, and the resolver never applies the search list to it.

### Why Kubernetes chose `ndots:5`

This default looks wasteful, and it is, but it exists to make a convenient promise. Kubernetes wants
all of these to work from a pod in `checkout`:

```
inventory-svc                                   → same namespace     (0 dots)
inventory-svc.inventory                         → other namespace    (1 dot)
inventory-svc.inventory.svc                     → explicit form      (2 dots)
inventory-svc.inventory.svc.cluster.local       → full form          (4 dots)
search-0.search-svc.search.svc.cluster.local    → one pod of a StatefulSet (5 dots)
```

For each of these short forms to be tried as a cluster name *before* anything else, the threshold
has to be higher than the number of dots in the longest short form anyone might use. The longest
interesting one — a pod name inside a headless Service, written without the trailing
`.cluster.local` — has four dots, so the threshold became five. The promise is "any short name you
might mean as an in-cluster name will be found in the cluster first". The price is paid by every
name that is *not* an in-cluster name.

### Two queries for every name

The second multiplier is quieter. Unless told otherwise, glibc asks for **both** an IPv4 address
(an `A` record) and an IPv6 address (an `AAAA` record) for every name it tries, and it sends the two
queries **at the same time, from the same socket**. Copperline's clusters are IPv4-only, so every
`AAAA` query for an in-cluster name gets an empty answer — but it is still a query, a packet, a
conntrack entry and a unit of CoreDNS work.

### The arithmetic at Copperline

Doc 01 split the 4,100 lookups per second in a US cluster into two groups. Walk through one of each
by hand, from a pod in the `checkout` namespace.

**A short in-cluster name, `inventory-svc.inventory`** (one dot, fewer than five, so search first):

```
1. inventory-svc.inventory.checkout.svc.cluster.local   A + AAAA   → does not exist (NXDOMAIN)
2. inventory-svc.inventory.svc.cluster.local            A + AAAA   → found
   Names tried: 2      Queries: 4      Wasted: 2
```

The resolver stops at the first suffix that produces an answer.

**An external name, `sqs.us-east-1.amazonaws.com`** (three dots, fewer than five, so search first):

```
1. sqs.us-east-1.amazonaws.com.checkout.svc.cluster.local   A + AAAA   → NXDOMAIN  (CoreDNS)
2. sqs.us-east-1.amazonaws.com.svc.cluster.local            A + AAAA   → NXDOMAIN  (CoreDNS)
3. sqs.us-east-1.amazonaws.com.cluster.local                A + AAAA   → NXDOMAIN  (CoreDNS)
4. sqs.us-east-1.amazonaws.com.ec2.internal                 A + AAAA   → NXDOMAIN  (VPC resolver)
5. sqs.us-east-1.amazonaws.com                              A + AAAA   → found     (VPC resolver)
   Names tried: 5      Queries: 10      Wasted: 8
```

Look at where each query is answered. CoreDNS is **authoritative** for `cluster.local` — it owns that
zone, so it can say "no such name" by itself for attempts 1 to 3. But `…ec2.internal` is not its
zone, so attempt 4 is forwarded to the VPC resolver, as is attempt 5. Four of the ten queries leave
CoreDNS.

Combining the two groups (60% short in-cluster names, 40% external names), exactly as doc 01 did:

```
Queries per lookup, average:   0.6 × 4 + 0.4 × 10                     = 6.4
Queries per second:            4,100 × 6.4                            ≈ 26,240
Wasted per lookup:             0.6 × 2 + 0.4 × 8                      = 4.4
Share wasted:                  4.4 ÷ 6.4                              ≈ 69%
Forwarded upstream per second: 4,100 × 0.4 × 4                        = 6,560
```

Notice that the cost is concentrated in the external names: they are 40% of lookups but produce
`0.4 × 10 = 4.0` of the 6.4 queries per lookup — 62.5% of all queries — and *all* of the upstream
traffic. That tells you where a fix pays off most.

### What Istio's DNS proxy changes, and what it does not

With DNS proxying on, the query from the stub resolver is redirected into the sidecar. The proxy
holds a table of every service name the mesh knows — in all four clusters — and answers those
directly from inside the pod, without a packet leaving it. That is how
`payments-api.payments.svc.cluster.local` resolves in `euw1-prod-a`, where no such Service exists
(doc 10 owns that story, scenario `G-02`).

Two things the proxy does **not** change:

- **The stub resolver still applies the search list.** The proxy sees the same ten queries for
  `sqs.us-east-1.amazonaws.com` that CoreDNS would have seen. It cannot answer external names, so it
  forwards them, and the four upstream queries per external lookup still happen.
- **Pods without a sidecar get none of it.** CronJobs that opt out of injection, host-network pods
  and the `kube-system` agents all talk to CoreDNS directly.

So the proxy reduces CoreDNS's load for mesh names, but it does nothing for the external names,
which are the expensive ones. The fixes for those live in the resolver configuration, below.

---

## Making fewer queries: the four fixes and what each costs

There is no single right fix; each trades convenience or safety for queries.

### Fix 1: write external names fully qualified

Change the configuration of `eta-svc` from `api.partner-maps.example` to
`api.partner-maps.example.` — with a trailing dot. The resolver then sends exactly two queries
(`A` and `AAAA`) for it, both to the right name.

- **Saving:** 8 of 10 queries for every external lookup that uses the dotted form.
- **Cost:** you must change every configuration file and every library default. Some HTTP clients
  and TLS libraries mishandle a trailing dot — they send it in the TLS SNI field or the `Host`
  header, and the server rejects it. Test each client before rolling it out.
- **When not to use it:** when the names are buried in third-party SDKs you do not control, such as
  the AWS SDK's own endpoint construction. That is most of Copperline's external traffic.

### Fix 2: lower `ndots` per pod with `dnsConfig`

Every pod spec can override the resolver options:

```yaml
spec:
  dnsConfig:
    options:
      - name: ndots
        value: "2"
```

With `ndots:2`, a name with two or more dots is tried as written first. Redo the arithmetic:

```
inventory-svc.inventory   (1 dot, fewer than 2)   unchanged:   4 queries, 2 wasted
sqs.us-east-1.amazonaws.com (3 dots, ≥ 2)         as written:  2 queries, 0 wasted
api.partner-maps.example  (2 dots, ≥ 2)           as written:  2 queries, 0 wasted

Queries per lookup:   0.6 × 4 + 0.4 × 2                               = 3.2
Queries per second:   4,100 × 3.2                                     = 13,120
Upstream per second:  4,100 × 0.4 × 2                                 = 3,280
```

Halving `ndots` halves cluster-wide DNS traffic and halves upstream traffic.

- **Cost:** short forms with two or more dots now go *out* before they go *in*. A pod that calls
  `inventory-svc.inventory.svc` (two dots) sends that name to the VPC resolver first, gets
  NXDOMAIN, and only then tries the search list. Nothing breaks, but that particular form becomes
  slower. Copperline's rule is "in-cluster names are either `name.namespace` or the full
  `name.namespace.svc.cluster.local`", which works with `ndots:2`.
- **When not to use it:** for workloads that address StatefulSet pods by short names such as
  `search-0.search-svc.search.svc`. Give those the full name instead.

### Fix 3: let CoreDNS walk the search path (`autopath`)

CoreDNS has an `autopath` plugin. When CoreDNS receives the *first* search-expanded query, it works
out which namespace the asking pod is in, walks the search list itself, and returns the final
answer immediately — so the client stops after one round trip.

- **Cost:** CoreDNS has to know which pod an address belongs to, which requires the `pods verified`
  mode of the `kubernetes` plugin — CoreDNS then watches every pod in the cluster. With 9,600 pods
  per US cluster and frequent churn, that is a meaningful amount of memory and API-server watch
  traffic for each of the six replicas. It also only helps queries that reach CoreDNS, not those
  answered by the sidecar proxy.
- **When not to use it:** large clusters with high pod churn. Copperline tested it and rejected it.

### Fix 4: put a cache on every node (NodeLocal DNSCache)

This fix does not reduce the number of queries the resolver sends. It changes **where** they are
answered and **how they travel**, which fixes three separate failures at once. It is important
enough to get its own section.

---

## NodeLocal DNSCache: a cache on every node

### What it is

NodeLocal DNSCache runs a small CoreDNS-based cache (`node-local-dns`) as a DaemonSet in the host's
network namespace on every node. It listens on a link-local address, `169.254.20.10` by convention
(a **link-local** address is one that is only meaningful on the local machine or link and is never
routed). In kube-proxy's iptables mode, it *also* listens on the `kube-dns` ClusterIP,
`172.20.0.10`, and installs netfilter rules so that DNS packets sent to that address from pods on
the node are delivered to the local cache instead of being rewritten to a CoreDNS pod somewhere in
the cluster. Pods do not need a new `resolv.conf`.

The cache then does three things differently from a pod talking to CoreDNS directly:

1. **It answers from its own cache** when it can, on the same node. A cached answer never crosses
   the network.
2. **For `cluster.local` names it asks CoreDNS over TCP**, not UDP. A TCP connection is one
   long-lived conntrack entry, not one entry per query.
3. **For external names it asks the VPC resolver directly**, from the node's own network interface.

And it installs **`NOTRACK` rules**: netfilter rules that tell conntrack not to track DNS packets
between pods and the local cache at all.

### What each of those buys, in Copperline's numbers

**Upstream packet limit (`D-06`).** Without the cache, all external queries funnel through six
CoreDNS pods, each with one network interface's 1,024-packet allowance. With the cache, they leave
from 150 nodes:

```
Upstream queries per second, no cache anywhere:     6,560
Spread over 6 CoreDNS pods:                         6,560 ÷ 6     ≈ 1,093 per interface — over 1,024
Spread over 150 nodes (NodeLocal):                  6,560 ÷ 150   ≈ 44 per interface    — 4% of 1,024
```

Even with every cache empty at once, no interface comes close to the limit.

**The conntrack race (`D-02`).** The race described below needs two UDP packets racing through
conntrack's address rewriting. `NOTRACK` removes conntrack from the pod-to-cache path, and TCP to
CoreDNS removes the race from the cache-to-CoreDNS path.

**Conntrack table pressure (`L-01`).** Every UDP DNS query through a ClusterIP creates a conntrack
entry that lives about 30 seconds (the kernel's default for UDP flows that saw a reply, and longer
for "assured" flows). At 26,240 queries per second across 150 nodes:

```
DNS queries per node:           26,240 ÷ 150                         ≈ 175 per second
conntrack entries held for DNS: 175 × 30 s                           ≈ 5,250 per node
```

That is small next to the 524,288 maximum, but it is the part of conntrack use that grows fastest
during a retry storm, when every timeout produces another query. NodeLocal removes it.

### What it costs

- **Memory and CPU on every node**: one more DaemonSet pod. Copperline sized it at 50 millicores
  and 64 MiB requested per node (introduced here) — on 150 nodes, 7.5 vCPU and about 9.4 GiB per
  US cluster.
- **A new single point of failure per node.** If the cache on a node fails badly, every pod on that
  node loses DNS. That is `D-07`, and it is the reason to understand the failure behaviour before
  you deploy it.
- **Policy work.** The cache runs on the host network, so NetworkPolicies that allow "egress to
  CoreDNS pods" no longer describe the path pods actually use (`D-04`).

**When not to use it:** small clusters where CoreDNS handles a few hundred queries per second and
no limit is anywhere near. Below that scale, its failure mode costs more than it saves.

---

## Caching: who remembers an answer, and for how long

A DNS answer carries a **TTL** (time to live): the number of seconds a cache may keep it. There are
at least four caches between your code and the truth, and each has its own idea of how long to
keep an answer.

**CoreDNS's `kubernetes` plugin** gives cluster answers a TTL of **5 seconds** by default. Short,
because pods come and go.

**CoreDNS's `cache` plugin** caches forwarded (external) answers. Copperline's Corefile — the EKS
default — says `cache 30`, which caps any cached answer at 30 seconds. It also caches **negative
answers** (NXDOMAIN: "this name does not exist") up to the same cap. Negative caching is why the 69%
of wasted queries are cheap for CoreDNS: after the first `sqs.us-east-1.amazonaws.com.ec2.internal`
NXDOMAIN, CoreDNS answers the next ones from cache instead of asking the VPC resolver. That is where
doc 01's **85% cache hit ratio** for forwarded queries comes from — and why it drops to zero on a
restart.

**The sidecar's DNS proxy** answers mesh names from its own table, which istiod updates over xDS.

**Your application's runtime** may cache too, and this is the one that surprises people:

| Runtime | Default caching of positive answers |
|---|---|
| glibc (C, C++, Python, Ruby, most others) | none — every lookup goes to the server |
| Go's built-in resolver | none |
| Node.js `dns.lookup` | none (the OS decides) |
| Java (`InetAddress`) | **30 seconds** by default (`networkaddress.cache.ttl`); negative answers 10 seconds |
| Java with a security manager configured, or `networkaddress.cache.ttl=-1` | **forever** |

A Java service that caches for 30 seconds is ignoring the 5-second TTL CoreDNS gave it. A Java
service whose base image sets the cache to "forever" will keep using an address after the pod
behind it is gone. That is `D-05`.

---

## The Corefile, line by line

CoreDNS's configuration file is called the **Corefile**. Copperline's general clusters run the EKS
default, which is short enough to read in full:

```
.:53 {
    errors
    health {
        lameduck 5s
    }
    ready
    kubernetes cluster.local in-addr.arpa ip6.arpa {
        pods insecure
        fallthrough in-addr.arpa ip6.arpa
    }
    prometheus :9153
    forward . /etc/resolv.conf
    cache 30
    loop
    reload
    loadbalance
}
```

- **`errors`** logs errors. Only errors: by default CoreDNS does not log queries.
- **`health` with `lameduck 5s`** — when CoreDNS is told to stop, it keeps answering for five more
  seconds while it reports itself unhealthy, so that kube-proxy has time to remove it from the
  `kube-dns` endpoints before it stops answering. This is the DNS version of the termination
  problem in doc 06 (`N-02`).
- **`ready`** serves the readiness probe; a CoreDNS pod is ready only when its plugins (in
  particular the `kubernetes` watch) are ready.
- **`kubernetes cluster.local …`** answers names in `cluster.local` and reverse lookups, from its
  watch of Services and EndpointSlices. `pods insecure` lets it answer pod-address names
  (`100-64-37-12.checkout.pod.cluster.local`) without checking that such a pod exists.
- **`prometheus :9153`** exposes metrics, which are your main window into DNS (doc 15).
- **`forward . /etc/resolv.conf`** sends every other name to the servers listed in the *CoreDNS
  pod's* `resolv.conf` — the VPC resolver.
- **`cache 30`** caps cached answers at 30 seconds.
- **`loop`** detects forwarding loops (CoreDNS forwarding to itself) and stops the server if it finds
  one — a common failure when a node's `resolv.conf` points at a local cache that points back.
- **`reload`** re-reads the Corefile when the ConfigMap changes.
- **`loadbalance`** shuffles the order of addresses in answers.

When you debug DNS, the first question about CoreDNS is usually "which of these plugins answered,
and what did it say?" — and since only errors are logged by default, you answer it with metrics,
or by temporarily adding the `log` plugin to one replica (doc 14).

---

## Who sees what: DNS policies

Every pod has a **`dnsPolicy`** that decides which `resolv.conf` the kubelet writes:

| `dnsPolicy` | `resolv.conf` written | Used by |
|---|---|---|
| `ClusterFirst` (the default) | cluster DNS, search list, `ndots:5` | almost every pod |
| `Default` | **the node's** own `resolv.conf` — the VPC resolver, no cluster names | pods that must not depend on cluster DNS, such as CoreDNS itself |
| `ClusterFirstWithHostNet` | cluster DNS, for pods on the host network | host-network pods that need cluster names |
| `None` | only what `dnsConfig` specifies | special cases |

⚠️ The name `Default` is misleading: it is **not** the default. The default is `ClusterFirst`. And
for pods with `hostNetwork: true`, a `ClusterFirst` policy is quietly treated as `Default` — so a
host-network pod cannot resolve cluster names unless you say `ClusterFirstWithHostNet`. That is
`D-08`.

---

## The DNS failure catalogue

### D-01 · `ndots:5` search expansion multiplies DNS queries

**What you see.** DNS traffic far larger than your application's lookup rate. CoreDNS's
`coredns_dns_responses_total{rcode="NXDOMAIN"}` is the largest response code by a wide margin. CPU on
CoreDNS is higher than its role seems to justify, and DNS latency rises with traffic. At Copperline,
26,240 queries per second per US cluster, 69% NXDOMAIN, for 4,100 real lookups.

**Mechanism.** Every name with fewer than five dots is tried with each search suffix before it is
tried as written, and every attempt is two queries (`A` and `AAAA`). External names pay the most:
ten queries, eight of them wasted, four of them forwarded to the upstream resolver. The waste is not
a failure in itself, but it multiplies every other DNS limit in this catalogue: CoreDNS capacity
(`D-03`), the upstream packet limit (`D-06`) and conntrack use (`D-02`, `L-01`).

**Confirm it.** Compare NXDOMAIN to successful answers on CoreDNS:

```bash
kubectl --context use1-prod-a -n kube-system port-forward deploy/coredns 9153:9153 &
curl -s localhost:9153/metrics | grep coredns_dns_responses_total
```

Then watch the queries a single pod sends. From a debug pod in the `checkout` namespace (doc 14
explains debug pods):

```bash
kubectl --context use1-prod-a -n checkout debug -it checkout-svc-7d9c5-x2kqp \
  --image=nicolaka/netshoot --target=checkout-svc -- \
  tcpdump -ni eth0 -c 40 udp port 53
```

You will see the `…checkout.svc.cluster.local`, `…svc.cluster.local`, `…cluster.local` and
`…ec2.internal` attempts before each real name.

**Recover.** This is rarely an emergency on its own. If CoreDNS is overloaded because of it, scale
CoreDNS first (`D-03`), then reduce the query rate.

**Prevent.** In order of value at Copperline: NodeLocal DNSCache (moves the cost off CoreDNS and
spreads upstream traffic); `ndots:2` in the pod templates of services that make many external calls
(halves the query rate); fully qualified names in configuration you control. Measure NXDOMAIN share
per namespace before and after, so that you know which teams' pods produce most of it.

### D-02 · The conntrack race on parallel A and AAAA queries: five-second stalls

**What you see.** A small fraction of requests take almost exactly five seconds longer than they
should — 5.0 s, 5.01 s, 10.0 s — while everything else is fast. The application logs no DNS error;
the lookup eventually succeeds. Latency histograms show a distinct bump at five seconds. Copperline
measured about **1 lookup in 4,000** stalling this way before NodeLocal DNSCache (introduced here),
which at 4,100 lookups per second means about **one five-second stall every second** in each US
cluster — invisible in averages, very visible at the 99.9th percentile of checkout latency.

**Mechanism.** glibc sends the `A` and `AAAA` queries at the same moment, from the same socket — so
both packets have the same source address, source port, destination address and destination port.
Both are destined for the `kube-dns` ClusterIP and must be rewritten (destination NAT) to a CoreDNS
pod address. Conntrack creates an entry for a new flow when the first packet is processed, but only
**confirms** (inserts) it into the table at the end of processing. If the two packets are processed
at the same time, on two CPUs, both create an entry for what conntrack sees as the same flow, and
the second insertion clashes with the first. Linux kernels since the 5.x series resolve many of these
clashes, but when the rewrite chose **different** CoreDNS pods for the two packets — which happens,
because each packet independently picks a random endpoint — the second packet can still be dropped.
The reply to the dropped query never comes, and glibc waits for its timeout, which is **5 seconds**
by default (`options timeout:5`), before trying again.

**Confirm it.** On the node of an affected pod, look at conntrack's insert failures:

```bash
kubectl --context use1-prod-a debug node/ip-10-10-41-17.ec2.internal -it --image=nicolaka/netshoot -- \
  conntrack -S
```

A steadily rising `insert_failed` count, combined with the five-second latency bump and a client
that uses glibc, is the signature. A `tcpdump` on the pod's interface shows an `A` query answered
and the matching `AAAA` query (same port) with no answer, followed five seconds later by a retry.

**Recover.** For the services most affected, add `single-request-reopen` to their `dnsConfig`
options — glibc then sends the two queries one after the other, from different sockets, so they are
different flows and cannot clash. It costs one extra round trip per lookup (about a millisecond
inside a cluster).

**Prevent.** NodeLocal DNSCache removes conntrack from the path entirely (`NOTRACK` on the pod side,
TCP on the CoreDNS side). This is the reason most large clusters run it. If you cannot, the
`single-request-reopen` option across all glibc-based images is the fallback. Note that musl-based
(Alpine) images do not support that option and handle parallel queries differently; test them
separately.

### D-03 · CoreDNS is overloaded or throttled

**What you see.** DNS latency rises for every pod at once; some lookups return `SERVFAIL` or time
out; errors appear across many unrelated services at the same moment. It typically starts at peak
traffic, during a retry storm, or right after a large deploy when thousands of new pods resolve
their dependencies at once.

**Mechanism.** Six replicas share 26,240 queries per second — about 4,400 each. Copperline measured
about **0.45 vCPU per replica** at that load (introduced here). Three things push a replica over:

1. **CPU limits.** If the CoreDNS Deployment has a CPU *limit*, the kernel throttles it in 100 ms
   periods when it exceeds that limit, and every query that arrives during a throttled slice waits.
   The usage graph shows modest average CPU while latency is terrible, because the limit is hit in
   short bursts.
2. **Too few replicas for a surge.** A retry storm doubles or triples the query rate within
   seconds, faster than any autoscaler reacts.
3. **Uneven spread.** kube-proxy spreads *connections*, and with UDP each query from a new source
   port is a new flow — but if two replicas share a node and that node is busy, both suffer. Spread
   replicas across nodes and zones.

**Confirm it.** CoreDNS's own metrics:

```bash
curl -s localhost:9153/metrics | grep -E 'coredns_dns_request_duration_seconds_bucket|coredns_forward_request_duration'
```

and the container's CPU throttling (`container_cpu_cfs_throttled_periods_total` for the `coredns`
container). Rising request duration with low forward duration means CoreDNS itself is the
bottleneck; rising forward duration means upstream is (see `D-06`).

**Recover.** Scale CoreDNS (`kubectl --context use1-prod-a -n kube-system scale deploy/coredns
--replicas=10`) and remove any CPU limit. ⚠️ Do not *restart* all CoreDNS pods to "clear" the
problem: a restart empties every cache, and the cold caches send the full upstream load at once,
turning `D-03` into `D-06`.

**Prevent.** Run CoreDNS with CPU requests and no CPU limit, with a proportional autoscaler that
scales on cluster size (the `cluster-proportional-autoscaler` pattern: replicas proportional to nodes
or cores), with topology spread across zones, and with a PodDisruptionBudget so that node drains do
not take several replicas at once. NodeLocal DNSCache removes most of the load from CoreDNS in the
first place.

### D-04 · Default-deny egress blocks DNS

**What you see.** Immediately after a team applies NetworkPolicies to a namespace, every service in
that namespace fails to reach its dependencies with name-resolution errors (`no such host`,
`Temporary failure in name resolution`), even though the policy they wrote explicitly allows traffic
to those dependencies. Calls by IP address still work.

**Mechanism.** A NetworkPolicy that selects a pod for **egress** makes all egress from that pod
denied unless some policy allows it (doc 07, `F-01`). DNS is egress — UDP and TCP port 53 to the
CoreDNS pods — and the team's policy allowed `inventory` and `pricing` but forgot DNS. A subtler
variant: the policy allows egress to pods labelled `k8s-app: kube-dns` in `kube-system`, which is
correct for direct CoreDNS traffic, but the cluster runs NodeLocal DNSCache on the host network, and
the pods' DNS now goes to an address on the node, which that rule does not describe. Another variant
allows UDP 53 but not TCP 53; most lookups work, but any answer too large for a UDP packet (the
server sets the "truncated" flag and the client retries over TCP) fails.

**Confirm it.** From the affected pod, resolve a name and connect to an IP:

```bash
kubectl --context use1-prod-b -n promotions exec deploy/promo-engine -c promo-engine -- \
  getent hosts inventory-svc.inventory.svc.cluster.local
```

A timeout here with working IP connectivity, plus a policy selecting the pod for egress, confirms
it. Calico's flow logs (or Hubble in `use1-pci`) show the denied packets to port 53.

**Recover.** Apply an explicit allow-DNS policy to the namespace (below). Do not delete the whole
policy set unless you know what else it was protecting.

**Prevent.** Make an allow-DNS rule part of the platform's namespace template, applied before any
team writes its own policies, and make it cover both UDP and TCP, both the CoreDNS pods and the
node-local cache address:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: promotions
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
        - ipBlock:
            cidr: 169.254.20.10/32
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
```

Case study `CS-8` in doc 17 is this scenario, applied in one namespace of one cluster.

### D-05 · Stale answers after pods are replaced

**What you see.** After pods behind a name are replaced — a StatefulSet rolling restart, a database
failover, a migration — some clients keep connecting to the old addresses for far longer than the
TTL. They see connection refused, timeouts, or, worse, successful connections to the *wrong* pod.
The affected clients are often all written in the same language.

**Mechanism.** Copperline's `search-svc` is a StatefulSet behind a headless Service (a Service with
no ClusterIP, whose DNS name returns the pod addresses directly; doc 04). CoreDNS answers with a
5-second TTL. But `catalog-api`, a Java service, uses a base image that sets
`networkaddress.cache.ttl=-1` — cache forever — a setting copied from an old security guide. When
`search-1` is replaced, it comes back with a new address. `catalog-api` keeps sending to the old
one. If that address has been given to a different pod in the meantime (doc 03, `P-05`), the
connection succeeds and talks to the wrong service.

The same mechanism outside the cluster: an RDS database failover changes the address behind
`orders-db.cluster-abc.us-east-1.rds.amazonaws.com` (a 5-second TTL), and a client caching for 30
seconds or forever keeps writing to the old primary, which is now read-only.

Negative caching is the mirror image: a name looked up *before* it existed is remembered as "does
not exist". A new Service `promo-engine-v2` created a few seconds after its callers were deployed
returns NXDOMAIN to those callers until the negative answer expires — up to 30 seconds through
CoreDNS's cache, 10 seconds more in a Java client.

**Confirm it.** Compare what DNS says now with where the client is connected:

```bash
kubectl --context use1-prod-a -n catalog exec deploy/catalog-api -c catalog-api -- \
  getent hosts search-1.search-svc.search.svc.cluster.local
kubectl --context use1-prod-a -n catalog exec deploy/catalog-api -c istio-proxy -- \
  ss -tn state established '( dport = :9200 )'
```

If the established connections go to an address DNS no longer returns, a client-side cache is
holding it. Then check the JVM settings (`java.security` file in the image, or `-D` flags).

**Recover.** Restart the affected clients, gradually. That clears every in-process cache.

**Prevent.** Set `networkaddress.cache.ttl` to a value at or below the record TTL (5 to 10 seconds) in
the shared Java base image, and add a check to the image pipeline. For connection pools, set a
maximum connection lifetime so that clients re-resolve periodically even when nothing fails. Create
Services *before* the workloads that call them, as part of the same release, so that callers never
see the NXDOMAIN.

### D-06 · The VPC resolver's 1,024 packets-per-second limit

**What you see.** Right after CoreDNS restarts — a rolling upgrade, a node drain, a ConfigMap
change that triggers a rollout — external names start failing intermittently across the cluster:
`SERVFAIL`, timeouts, slow AWS SDK calls, failed calls to the routing partner. Cluster names keep
working. It fades over a minute or two as caches warm up.

**Mechanism.** AWS allows each network interface to send at most **1,024 packets per second** to the
VPC resolver; packets above that are dropped without any error. In steady state, CoreDNS's cache
answers 85% of forwarded queries, and each of the six replicas sends about 164 packets per second
upstream. With an empty cache, each sends its full share:

```
Upstream queries, cache empty:   6,560 per second
Per CoreDNS pod:                 6,560 ÷ 6                            ≈ 1,093 per second
Over the limit by:               1,093 − 1,024                        = 69 per second per pod
```

And that is the *best* case. During a rolling restart there are fewer warm replicas, and two
CoreDNS pods on the same node can share one interface (the AWS VPC CNI places pod addresses on the
node's network interfaces), which halves their combined allowance. Dropped queries time out, the
client retries after five seconds (`D-02`'s timer), and retries add to the load.

**Confirm it.** The node's network driver counts the drops. On the node hosting a CoreDNS pod:

```bash
kubectl --context use1-prod-a debug node/ip-10-10-52-201.ec2.internal -it --image=nicolaka/netshoot -- \
  ethtool -S eth0 | grep linklocal_allowance_exceeded
```

A counter that rises during the incident confirms it. (The same counter covers the instance
metadata service and time sync, which share the link-local allowance.) CoreDNS's
`coredns_forward_request_duration_seconds` and forward error counts rise at the same time.

**Recover.** Wait for caches to warm if the burst is short. If it is not, scale CoreDNS out so that
more interfaces share the load, and make sure the new replicas land on different nodes. Avoid
restarting CoreDNS again.

**Prevent.** NodeLocal DNSCache spreads upstream traffic over every node (44 packets per second per
node with every cache empty, derived above). Without it: lower `ndots` (halves upstream traffic),
spread CoreDNS one replica per node with anti-affinity, roll CoreDNS slowly (one replica at a time,
with a pause between), and alert on `linklocal_allowance_exceeded`. Case study `CS-4` in doc 17
combines this with `D-01` and `D-02`.

### D-07 · NodeLocal DNSCache fails and takes a node's DNS with it

**What you see.** Every pod on **one node** fails to resolve any name, while the same services on
other nodes are fine. Applications on that node log resolution errors; their readiness probes may
start failing if they depend on a downstream call, and the node's pods drop out of their Services.
Moving the pod to another node "fixes" it.

**Mechanism.** In iptables mode, `node-local-dns` takes over the `kube-dns` ClusterIP on its node by
adding a local interface with that address and netfilter rules (including `NOTRACK`) that deliver
pod DNS traffic to itself. When it shuts down cleanly, it removes them, and pods' queries fall back
to the normal ClusterIP path to CoreDNS. If it is killed abruptly — for example, killed for exceeding
its memory limit during a burst of queries — the rules and the local address can stay in place with
nothing listening behind them. Every query on that node then goes nowhere until the pod restarts and
re-establishes itself. If the DaemonSet pod is stuck (crash-looping, or unable to pull its image on
a new node), the node stays broken.

In IPVS mode, the setup is different: the kubelet is configured to give pods `169.254.20.10` as their
nameserver directly, and there is no fallback path at all while the cache is down.

**Confirm it.** Check the DaemonSet pod on the affected node, and whether anything answers on the
local address:

```bash
kubectl --context use1-prod-a -n kube-system get pods -l k8s-app=node-local-dns \
  -o wide --field-selector spec.nodeName=ip-10-10-63-90.ec2.internal
kubectl --context use1-prod-a -n kube-system describe pod node-local-dns-7xq2m | grep -A3 'Last State'
```

From a debug pod on that node, `dig @169.254.20.10 kubernetes.default.svc.cluster.local` timing out,
while `dig` against a CoreDNS pod's own address works, confirms it.

**Recover.** Delete the failed `node-local-dns` pod so that the DaemonSet recreates it, or cordon and
drain the node if it will not come back.

**Prevent.** Give `node-local-dns` a memory limit with plenty of headroom (or none), a high priority
class so that it is never evicted, and an alert on "node-local-dns not ready on a node that has
application pods". Roll the DaemonSet slowly, one node at a time. Include "one node's DNS cache dies"
in game days (doc 16): the blast radius is one node by design, and you should confirm that it is.

### D-08 · A host-network pod with the wrong DNS policy

**What you see.** A node-level agent that runs on the host network — Copperline's `fluent-bit` log
shipper is the usual example — cannot resolve a cluster name such as
`otel-collector.observability.svc.cluster.local`, although the same name resolves from every
ordinary pod. It resolves external names fine.

**Mechanism.** A pod with `hostNetwork: true` uses the node's network namespace. With the default
`dnsPolicy: ClusterFirst`, the kubelet quietly gives it the **node's** `resolv.conf` instead — the
VPC resolver, which has never heard of `cluster.local`. The fix is the explicitly named policy
`ClusterFirstWithHostNet`.

**Confirm it.**

```bash
kubectl --context use1-prod-a -n logging get ds fluent-bit \
  -o jsonpath='{.spec.template.spec.hostNetwork} {.spec.template.spec.dnsPolicy}{"\n"}'
kubectl --context use1-prod-a -n logging exec ds/fluent-bit -- cat /etc/resolv.conf
```

`true ClusterFirst` and a `resolv.conf` whose nameserver is `10.10.0.2` confirms it.

**Recover.** Set `dnsPolicy: ClusterFirstWithHostNet` and roll the DaemonSet.

**Prevent.** An admission policy that rejects `hostNetwork: true` without
`ClusterFirstWithHostNet` unless the workload is on an explicit exception list (CoreDNS itself must
use `Default`, since it cannot depend on itself).

---

## What to take away

1. **A DNS lookup in a pod is not one query.** With `ndots:5` and parallel `A`/`AAAA`, Copperline's
   4,100 lookups per second become 26,240 queries, 69% of them for names that do not exist, and
   external names pay the most: 10 queries each, four of them sent upstream.
2. **The search list is applied by your process, not by CoreDNS.** Istio's DNS proxy answers mesh
   names inside the pod but does not reduce the queries for external names; only resolver
   configuration does.
3. **`ndots:2` halves DNS traffic** (26,240 to 13,120 queries per second) at the cost of one
   discipline: write in-cluster names as `name.namespace` or in full.
4. **Several DNS failures are really netfilter failures.** The five-second stall (`D-02`) is a
   conntrack race on two simultaneous UDP packets; it disappears when DNS stops going through
   conntrack.
5. **DNS limits are per interface.** Six CoreDNS pods share 6,560 upstream queries per second on
   six interfaces — 1,093 each when caches are empty, over AWS's 1,024. NodeLocal DNSCache spreads
   that over 150 nodes, 44 each.
6. **Every cache has its own TTL**, and the application's runtime is the one most likely to ignore
   the record's. A Java image that caches forever will keep talking to a replaced pod.
7. **Restarting CoreDNS is not a neutral action.** It empties caches and multiplies upstream traffic;
   roll it slowly and never restart all replicas at once during an incident.
8. **Default-deny egress must allow DNS** over UDP and TCP, to wherever pods actually send it —
   including a node-local cache on the host network.

Next: [06-ingress-gateway-api-and-north-south-traffic.md](06-ingress-gateway-api-and-north-south-traffic.md),
which follows a customer's request from the internet through the load balancer and the ingress
gateway into the cluster.
