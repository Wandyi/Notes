# What Kubernetes Networking Promises, and Why It Is Hard

This doc is the foundation for the rest of the primer. It explains what Kubernetes actually
promises about networking (it promises surprisingly little), which pieces of software keep each
promise, why the same pieces behave very differently once your services are spread across several
clusters, and how this primer names failures so that later docs can cite them. Read it even if you
have run Kubernetes for years: every later doc uses its vocabulary without re-explaining it.

---

## Start with one pod calling another

Suppose `checkout-svc` needs to ask `inventory-svc` whether three cartons of milk are in stock at a
dark store in Newark. In the application code this is one line:

```
GET http://inventory-svc.inventory:8080/v1/stock?store=ewr-014&sku=milk-1l
```

It returns in 4 milliseconds and nobody thinks about it. But between the moment `checkout-svc`'s
HTTP library builds that request and the moment `inventory-svc` reads it, at least eleven separate
pieces of software touched it:

1. The **C library's resolver** inside the `checkout-svc` container read `/etc/resolv.conf`,
   decided the name was "short", and appended search suffixes to it.
2. **CoreDNS**, the cluster's DNS server, answered with a **ClusterIP** — a virtual address that
   no machine actually owns.
3. The **kernel's network stack** inside the pod's own network namespace built a TCP packet to
   that virtual address.
4. A **virtual Ethernet pair** carried the packet out of the pod and onto the node.
5. If the cluster runs a service mesh, **iptables rules** written by the mesh redirected the
   packet into an **Envoy sidecar** in the same pod *before* step 4, and Envoy opened a *new*
   connection of its own, encrypted with mutual TLS.
6. **iptables or eBPF rules** written by **kube-proxy** (or by a replacement such as Cilium)
   rewrote the virtual ClusterIP into the real address of one `inventory-svc` pod.
7. The kernel's **connection tracker** recorded that rewrite so that the reply could be rewritten
   back.
8. The **routing table** on the node decided which interface leads to that pod's address.
9. The **CNI plugin** — the software that gave every pod its address — had arranged, earlier, that
   the address is reachable: on AWS by attaching it to a network card of the destination node; in
   other clusters by wrapping the packet in a tunnel.
10. The **cloud network** (the VPC, its route tables and its security groups) carried the packet
    between nodes.
11. On the destination node, the same steps ran in reverse, through the destination pod's sidecar,
    to the `inventory-svc` process.

Each of those eleven pieces has its own configuration, its own owner, its own logs (if any), and
its own ways of being wrong. When the request fails, the error the application sees — usually
"connection refused", "connection reset", "timeout" or "503" — names none of them.

That is the whole problem of Kubernetes networking in one paragraph. The rest of this doc and this
primer is about making those eleven pieces visible, one at a time, so that when something breaks
you can find *which* piece is wrong instead of guessing.

---

## What Kubernetes actually promises

Kubernetes does not implement networking. It writes down a small set of rules, called the
**Kubernetes network model**, and leaves it to plugins to make them true. The rules are:

1. **Every pod gets its own IP address.** Containers in the same pod share that address and talk to
   each other over `localhost`.
2. **Every pod can reach every other pod in the cluster by that address, without network address
   translation (NAT).** The address a pod sees for itself is the address others see for it.
3. **Agents on a node** (the kubelet, system daemons) **can reach every pod on that node.**

That is all. Notice what is *not* in the list:

- Nothing says how the address is assigned, or from which range. That is the job of the **CNI
  plugin** (Container Network Interface — the standard interface Kubernetes calls to set up a
  pod's network). Doc 03 covers it.
- Nothing says how a stable name maps to a changing set of pods. That is the job of **Services**,
  **EndpointSlices** and **kube-proxy**. Doc 04 covers them.
- Nothing says how names are resolved. That is **CoreDNS**, doc 05.
- Nothing says how traffic from outside the cluster gets in. That is **Ingress**, the **Gateway
  API**, and cloud load balancers, doc 06.
- Nothing says which pods are *allowed* to talk. That is **NetworkPolicy**, doc 07, and it only
  works if the CNI plugin implements it.
- Nothing says anything about encryption, retries or identity. That is a **service mesh**, doc 08,
  which is entirely optional.
- And — the subject of the second half of this primer — **nothing at all is promised across
  clusters.** Rule 2 says "every other pod *in the cluster*". The moment a request leaves its
  cluster, every promise above is gone, and you have to rebuild each one deliberately (docs
  09–12).

This matters for debugging because it tells you where to look. If a pod cannot reach another pod's
IP address in the same cluster, rule 2 is broken, and only the CNI plugin, the node's routing and
the cloud network can be at fault. If a pod can reach the IP but not the Service name, the problem
is in the layers Kubernetes added on top: DNS, Services, kube-proxy. If a pod in one cluster cannot
reach a service in another, you are outside the model entirely, and the question becomes "which
of the things we built to connect clusters is not doing its job?"

---

## The vocabulary

These terms are used throughout without re-definition. Each is defined in plain words here, then
in full in the doc that owns it.

**Network namespace.** A Linux kernel feature that gives a process its own private copy of the
network stack: its own interfaces, its own routing table, its own firewall rules, its own
connection table. Every pod has one. "Inside the pod" in this primer means "inside the pod's
network namespace". Doc 02.

**veth pair.** A virtual cable with two ends. One end is `eth0` inside the pod's namespace; the
other end sits on the node. A packet that goes in one end comes out the other. Doc 02.

**Netfilter, iptables, nftables, conntrack.** Netfilter is the packet-filtering and rewriting
framework inside the Linux kernel. iptables and nftables are two ways of writing rules for it.
**conntrack** (connection tracking) is the part of netfilter that remembers every connection
passing through a node so that a rewrite applied to the first packet can be applied to the rest,
and reversed on the reply. Doc 02.

**eBPF.** A way to load small, verified programs into the kernel that run on every packet at
certain hook points. Cilium and similar dataplanes use eBPF instead of iptables. Doc 02 and doc 04.

**CNI plugin.** The software that, when a pod starts, creates its network namespace's interface,
assigns it an IP address, and makes that address reachable from other nodes. On Copperline's
clusters it is the **AWS VPC CNI** in three clusters and **Cilium** in one. Doc 03.

**IPAM.** IP Address Management — the part of the CNI plugin that decides which address a pod gets,
and from which pool. Running out of addresses is an IPAM failure. Doc 03.

**Overlay network.** A design where pod-to-pod packets between nodes are wrapped in an outer packet
addressed node-to-node (VXLAN, Geneve, IP-in-IP, WireGuard), so the underlying network never sees
pod addresses. The opposite, a **routed** or **native** design, makes pod addresses real addresses
on the underlying network — which is what the AWS VPC CNI does. Doc 03.

**Service, ClusterIP.** A Service is a Kubernetes object that gives a set of pods a stable name and,
usually, a stable virtual IP address called the ClusterIP. No interface anywhere has the ClusterIP;
it exists only as a rule that says "rewrite packets to this address into packets to one of these
pods". Doc 04.

**EndpointSlice.** The object that lists which pod addresses currently back a Service, and whether
each one is ready. A controller keeps it up to date; every node's kube-proxy and every mesh control
plane watches it. Doc 04.

**kube-proxy.** The agent on each node that turns Services and EndpointSlices into netfilter rules
(or, in IPVS mode, into kernel load-balancer entries). Cilium can replace it with eBPF. Doc 04.

**CoreDNS.** The cluster's DNS server. It answers `inventory-svc.inventory.svc.cluster.local` with
the ClusterIP, and forwards everything else to an upstream resolver. Doc 05.

**Ingress, Gateway API, ingress gateway.** The ways traffic from outside reaches pods. *Ingress* is
the older Kubernetes object; the *Gateway API* is its successor; an *ingress gateway* is the proxy
fleet (in Copperline's case, Istio's Envoy-based gateway) that actually receives the traffic.
Doc 06.

**NetworkPolicy.** A Kubernetes object that lists which traffic is allowed to and from selected
pods. Enforced by the CNI plugin, if it supports it. Doc 07.

**Service mesh, sidecar, istiod, xDS.** A service mesh puts a proxy (Envoy) next to every workload —
as a **sidecar** container in each pod, or in newer "ambient" designs as a per-node proxy — and
routes all traffic through it. A central control plane (**istiod** for Istio) programs the proxies
over a streaming API called **xDS**. The mesh adds mutual TLS, retries, timeouts and detailed
telemetry. Doc 08.

**Mutual TLS (mTLS), SPIFFE identity, trust domain.** In mutual TLS both sides present
certificates. In Istio each workload's certificate carries an identity such as
`spiffe://copperline.internal/ns/checkout/sa/checkout-svc` — the **trust domain**
(`copperline.internal`), the namespace and the service account. Two clusters can authenticate
each other's workloads only if they trust the same root certificate authority. Doc 08 and doc 11.

**East-west versus north-south.** *North-south* traffic crosses the edge of your system (a customer
calling your API). *East-west* traffic flows between your own services. An **east-west gateway** is
a proxy at the edge of one cluster that accepts mesh traffic from *other clusters*. Doc 11.

**Cluster set, MCS API.** A *cluster set* is a group of clusters that agree to treat a namespace
with the same name as the same thing everywhere. The **Multi-Cluster Services (MCS) API** is the
Kubernetes standard for exporting a Service from one cluster (`ServiceExport`) and importing it in
others (`ServiceImport`), reachable as `name.namespace.svc.clusterset.local`. Doc 10.

**Locality, failover.** *Locality* is where an endpoint lives: region, zone, cluster. *Locality-aware
load balancing* prefers endpoints close to the caller; *failover* is the rule for when to send
traffic somewhere further away. Doc 12.

**Flow.** The thing you debug. In this primer a flow always names five things: the **source
workload**, the **source cluster**, the **destination service**, the **destination cluster**, and
the **port and protocol**. "Checkout is timing out" is a symptom; "`checkout-svc` in `euw1-prod-a`
→ `payments-api` in `use1-pci`, TCP 8443, mTLS, times out after the TLS ClientHello" is a flow,
and you can debug a flow.

**Hop.** One step of a flow where a different component takes responsibility for the packet:
resolver to CoreDNS, pod to sidecar, sidecar to kube-proxy rules, node to cloud network, and so on.
Every hop has an **owner** — the component whose configuration decides what happens there.

---

## Two planes: the instructions and the machinery

Networking in Kubernetes splits cleanly into two halves, and keeping them apart is the single most
useful debugging habit you can build.

The **control plane** is everything that *decides* where packets should go and writes those
decisions down: the Kubernetes API server and its controllers (which maintain EndpointSlices),
kube-proxy's watcher (which reads EndpointSlices and writes rules), CoreDNS's view of Services,
the CNI plugin's IP allocator, istiod (which computes Envoy configuration), the MCS controller
(which copies endpoints between clusters), and the cloud provider's APIs (which program route
tables and load balancers).

The **data plane** is everything that *moves* packets according to those decisions: the kernel's
netfilter rules and conntrack table, eBPF programs, routing tables, veth pairs, Envoy proxies, the
VPC fabric, load balancer nodes.

Here is why the distinction matters. The data plane is fast, simple and, in practice, very rarely
broken. It does exactly what it was told. **Most Kubernetes networking incidents are a data plane
faithfully executing instructions that are wrong or out of date.** A pod that was deleted 40
seconds ago is still in some node's iptables rules because kube-proxy on that node has not caught
up. A cluster that was torn down is still listed as a set of healthy endpoints in another cluster's
Envoy configuration because the credentials istiod used to watch it expired. A certificate is still
being presented after the root that signed it was rotated away.

So the first question in almost every investigation in this primer is not "is the network
broken?" but **"what did the control plane tell the data plane, and when?"** You will see it asked
in doc 13 (the debugging method) and answered with specific commands in doc 14 (the toolkit).

```mermaid
flowchart LR
    subgraph CP["Control plane: decides and writes down"]
        API["API server and\nEndpointSlice controller"]
        KP["kube-proxy watcher"]
        DNS["CoreDNS view\nof Services"]
        ISTIOD["istiod"]
        IPAM["CNI IPAM"]
        CLOUD["Cloud APIs:\nroutes, LBs, SGs"]
    end
    subgraph DP["Data plane: moves packets"]
        NF["netfilter rules\nand conntrack"]
        EBPF["eBPF programs"]
        ENVOY["Envoy proxies"]
        RT["routing tables\nand veth pairs"]
        VPC["VPC fabric and\nload balancer nodes"]
    end
    API --> KP --> NF
    API --> DNS
    API --> ISTIOD --> ENVOY
    IPAM --> RT
    CLOUD --> VPC
    API --> EBPF
```

---

## What changes when there is more than one cluster

Inside a single cluster, the network model's three rules give you a lot for free: one address
space, one DNS domain, one set of Services, one control plane that sees everything, one identity
system. Each of those is a quiet assumption, and **multi-cluster networking is the work of finding
out which ones you were relying on.**

Take the same `checkout-svc` call, but now `payments-api` lives in a different cluster, as it does
at Copperline (doc 01 explains why). Five things that were true before are no longer true:

1. **Pod IP addresses are not unique.** Copperline gives pods addresses from the same range,
   `100.64.0.0/16`, in all four clusters. A pod in `euw1-prod-a` might have exactly the same address
   as a pod in `use1-pci`. You cannot route to a remote pod's address, because the address is
   ambiguous. Doc 09 explains why Copperline did this on purpose and what it costs.
2. **Names are not shared.** `payments-api.payments.svc.cluster.local` resolves only in the cluster
   that has the Service. Something has to make a remote service's name resolvable locally, and
   decide what it resolves to. Doc 10.
3. **No single control plane sees everything.** Each cluster has its own API server and its own
   istiod. Something has to copy endpoints between them — and that copy can be stale, partial, or
   point at a cluster that no longer exists. Doc 10.
4. **Identity has to be agreed.** `checkout-svc`'s sidecar will only accept a server certificate
   from `payments-api` if both were signed under the same root of trust. Each cluster issues its
   own certificates. Doc 11.
5. **The path crosses networks you do not control from Kubernetes.** Between clusters lie a
   Transit Gateway, route tables, security groups, an east-west gateway and a load balancer in
   front of it — and, for cross-region calls, 76 milliseconds of round trip and a smaller maximum
   packet size. Doc 11.

And two new kinds of decision appear that did not exist before:

6. **Where to send traffic when there is a choice.** If `eta-svc` runs in both US clusters, a caller
   in `use1-prod-a` should normally use the local copy, and use the remote one only when the local
   one is unhealthy. Getting that wrong either wastes money and latency, or sends a whole cluster's
   load to a cluster sized for half of it. Doc 12.
7. **Where traffic must never go.** A European customer's personal data must not be processed in
   the US. A failover rule that is correct for a stateless estimate service is illegal for an
   address-book service. Doc 12.

The debugging consequence is that a cross-cluster flow has **roughly twice as many hops** as a
local one, and the extra hops belong to components — east-west gateways, the MCS controller,
remote-secret credentials, the cloud's inter-region links — that most application teams have never
looked at.

---

## Why this is hard: seven reasons

It helps to name *why* Kubernetes networking problems are slow to diagnose, because each reason
suggests a habit that counters it.

**1. Errors are reported far from their cause.** The application sees "connection reset by peer".
The cause is a conntrack table that filled up on a node the request merely passed through, or an
Envoy on the far side of an east-west gateway rejecting a certificate. The error message is
generated by whichever component gave up first, and it describes the symptom from that
component's point of view. *Habit: never debug from the error message alone; debug from the flow.*

**2. Most state is invisible by default.** Nobody looks at conntrack tables, iptables chains,
Envoy's cluster list or CoreDNS's cache until something breaks — and then they have to learn how,
under pressure. *Habit: learn the toolkit (doc 14) before you need it, and keep a debug pod image
in every cluster.*

**3. The same symptom has many causes, and the same cause has many symptoms.** "Intermittent
timeouts" can be DNS (doc 05), conntrack exhaustion (doc 02), MTU (doc 03), endpoint lag
(doc 04), or a single bad node (doc 03). A full conntrack table can look like DNS failure, failed
health checks, or random 503s. *Habit: classify by the first hop that misbehaves, not by the
symptom.*

**4. Limits are per something, and the "something" is rarely what you monitor.** Pod addresses run
out per subnet, which means per Availability Zone. DNS queries to the VPC resolver are limited per
network interface. NAT ports run out per destination per NAT address. Conntrack fills per node.
You can have plenty of everything on average and run out in exactly one place. *Habit: for every
limit, ask "per what?" and monitor at that granularity.*

**5. Control planes converge, they do not switch.** When a pod dies, the news spreads: the kubelet
notices, the EndpointSlice controller updates the slice, every kube-proxy on every node rewrites
its rules, istiod recomputes and pushes to every sidecar, and in a multi-cluster mesh, every
*other* cluster's istiod does the same. Each step takes from milliseconds to seconds, and during
that window different nodes disagree. *Habit: when something is intermittent, ask "is part of the
fleet acting on an older version of the truth?"*

**6. Multi-cluster multiplies the number of things that must agree.** Four clusters means four API
servers, four istiods, four sets of CoreDNS, four CNI versions, four sets of security groups. A
change applied to three of them creates a difference that will one day be the cause of an
incident. *Habit: treat "is this the same in every cluster?" as a debugging question, and treat
"I'll fix it in this cluster first" as a change that needs tracking.*

**7. The failure modes appear at the worst moment.** Most of the limits in this primer — addresses,
conntrack, gateway capacity, NAT ports, DNS throughput — are fine at normal load and are reached
only when one cluster suddenly carries another's traffic. Failover is exactly when you most need
the network to work, and exactly when it is most likely to hit a limit nobody has tested.
*Habit: test failover at peak load on purpose (doc 16), so the first time is not an outage.*

---

## How this primer names failures

Every failure scenario has a stable ID made of a letter and a number, such as `D-02` or `X-03`. The
letter names the doc that owns the scenario, and later docs, case studies, interview answers and
the playbook cite scenarios by ID instead of re-explaining them.

| Letter | Doc | Covers |
|---|---|---|
| **L** | 02 | the **L**inux networking underneath: namespaces, routes, netfilter, conntrack, ports |
| **P** | 03 | **P**od networking and the CNI plugin: addresses, IPAM, MTU, node-level failures |
| **S** | 04 | **S**ervices, EndpointSlices, kube-proxy and eBPF dataplanes |
| **D** | 05 | **D**NS inside the cluster |
| **N** | 06 | **N**orth-south: Ingress, Gateway API, cloud load balancers, ingress gateways |
| **F** | 07 | **F**irewalling: NetworkPolicy and egress |
| **M** | 08 | the service **M**esh: sidecars, mTLS, retries, Envoy |
| **T** | 09 | multi-cluster **T**opologies: why many clusters, flat versus gateway networks, trust |
| **G** | 10 | **G**lobal (cross-cluster) service discovery |
| **X** | 11 | cross-cluster connectivity: east-west gateways, routing, MTU, identity |
| **R** | 12 | multi-cluster **R**outing: locality, failover, failback, residency |
| **O** | 16 | **O**perations: failures caused by how people run and change the system |

Case studies in doc 17 are `CS-1` to `CS-8`.

⚠️ The [`LoadBalancing`](../../LoadBalancing/README.md) primer in this repo uses some of the same
letters with different meanings (its `M` is client-side and mesh load balancing; its `N` is AWS's
Network Load Balancer). Citations across collections always name the collection.

Every scenario has the same five parts:

- **What you see** — the symptom, as a person on call would first meet it.
- **Mechanism** — what is actually happening, explained from the component's point of view.
- **Confirm it** — the commands or metrics that prove this is the cause and not a lookalike.
- **Recover** — what to do now, including what *not* to do.
- **Prevent** — what to change so it does not happen again, and what that change costs.

Mid-incident you want the first and third parts; in a design review you want the second and fifth.

---

## The debugging stance this primer teaches

Doc 13 teaches the debugging method in full. Its core can be stated now, because every doc in
between is organised around it.

**Write down the flow.** Source workload and cluster, destination service and cluster, port,
protocol. If you cannot fill in all five, your first job is to find out — "some requests fail" is
not yet debuggable.

**Walk the hops in order, and find the first one where reality differs from expectation.** For a
request, the order is: name resolution → local proxy (if any) → service translation → node routing
→ the network between nodes (or clusters) → the destination node → the destination proxy → the
destination process. At each hop there is a question with a yes-or-no answer ("does the name
resolve to the address I expect, from inside the source pod?") and a command that answers it.

**At the first wrong hop, ask what the control plane told it, and when.** This is where most
investigations end.

**Change one thing, in one place, and check whether that place is now right.** In a multi-cluster
system, also ask whether the same thing is wrong in the other clusters, and record that you made a
change that the other clusters do not have.

```mermaid
flowchart TD
    S["Symptom: errors, latency,\nor timeouts"] --> F["Write down the flow:\nsource, source cluster,\ndestination, destination cluster,\nport and protocol"]
    F --> H["Walk the hops in order"]
    H --> Q{"Is this hop\nwhat you expect?"}
    Q -->|"yes"| N["Next hop"]
    N --> Q
    Q -->|"no"| C["Ask what the control plane\ntold this hop, and when"]
    C --> X["Fix in one place,\nverify that hop,\ncheck the other clusters"]
```

---

## Seven questions to ask of any Kubernetes network design

Use these in a design review, or when you inherit a platform and want to know where it will break.

1. **What is the address plan, and is it per-zone?** How many pod addresses exist per subnet, per
   Availability Zone, per cluster — and how many does a doubling of the fleet need? (Doc 03,
   doc 01's derivation.)
2. **What happens in the gap between a pod dying and the last node forgetting it?** How long is
   that gap, and what does a request sent into it experience? (Doc 04, doc 06.)
3. **What does every pod's DNS resolver do with a name that has fewer than five dots?** (Doc 05.)
4. **Which traffic is denied by default, and who has tested that DNS, health checks and metrics
   still work?** (Doc 07.)
5. **For each cross-cluster flow: how is the name resolved, how is the packet routed, and how is
   the identity verified?** Three different mechanisms, each of which can fail on its own. (Docs
   10 and 11.)
6. **When one cluster disappears, where does its traffic go, how long does it take to move, and
   can the destination absorb it?** (Doc 12.)
7. **Is every cluster configured the same way, and how would you know if one was not?** (Doc 16.)

---

## What to take away

1. **Kubernetes promises only three things about networking**: every pod has an address, every pod
   can reach every other pod in the cluster without NAT, and node agents can reach their pods.
   Everything else — names, Services, policy, encryption, ingress — is added by components you
   chose, and each one is a place where things can go wrong.
2. **Nothing at all is promised across clusters.** Unique addresses, shared names, a single control
   plane and a shared identity system all have to be rebuilt deliberately.
3. **Separate the control plane from the data plane.** The data plane rarely breaks; it faithfully
   executes instructions that are wrong or stale. Ask what the control plane told the failing hop,
   and when.
4. **Debug flows, not symptoms.** Write down the source workload and cluster, destination service
   and cluster, port and protocol, then walk the hops in order until one of them is not what you
   expect.
5. **Every limit is per something.** Per subnet, per network interface, per node, per destination.
   Averages hide the one place that ran out.
6. **Multi-cluster failures concentrate at failover**, because that is when one cluster suddenly
   carries another's load and every untested limit is reached together.
7. **Scenario IDs are stable.** The letter names the owning doc; every scenario has the same five
   parts.

Next: [01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md), which
introduces Copperline — the company every example in this primer comes from — and derives every
number the later docs reuse.
