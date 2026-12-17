# Staff Interview Questions on Kubernetes Networking and Multi-Cluster Debugging

In an infrastructure interview, Kubernetes networking rarely arrives as "explain kube-proxy". It
arrives as a symptom — "some requests between two services time out, what do you do?" — or as a
design prompt — "we need a second region; how do services find each other?" — and the interviewer
listens for whether you reach for a method or for a guess. At staff level the interviewer also
listens for numbers, for the failure mode of your own recommendation, and for whether you know when
*not* to build the thing.

Each question in this doc has four parts:

1. **The question**, as an interviewer would ask it.
2. **A model answer**, in prose, with arithmetic from Copperline's numbers in
   [doc 01](01-the-running-system-and-its-numbers.md). In a real interview you would use the
   interviewer's numbers or state your own; the worked numbers show that every claim can be turned
   into a quantity.
3. **Follow-ups a strong answer invites** — what the interviewer asks next when the first answer is
   good.
4. **What separates a staff answer from a senior one.** A senior answer is correct. A staff answer is
   correct, quantifies, names how its own recommendation fails, and says when not to use it.

The questions are grouped: foundations, inside one cluster, the service mesh, multi-cluster design,
and four whiteboard debugging walk-throughs. The doc ends with the patterns the best answers share.

The idea behind every model answer:

> **A strong answer names the flow, walks the hops in order, asks what the control plane told the
> failing hop and when, and puts a number on the limit that is about to be reached — per zone, per
> node or per cluster, never on average.**

---

## Part 1 — Foundations

### Q1. What does Kubernetes actually promise about networking?

**Model answer.** Three things. Every pod gets its own IP address, shared by its containers. Every
pod can reach every other pod in the cluster by that address without network address translation —
the address a pod sees for itself is the address others use. And agents on a node, such as the
kubelet, can reach the pods on that node.

Everything else is supplied by components you choose. The CNI plugin assigns addresses and makes
them reachable between nodes. Services and EndpointSlices give a changing set of pods a stable name
and virtual address, and kube-proxy (or an eBPF replacement) turns that into packet rewrites on every
node. CoreDNS turns names into addresses. NetworkPolicy, if the CNI enforces it, restricts who may
talk. A service mesh adds encryption, identity, retries and telemetry. Ingress and the Gateway API
bring outside traffic in.

The most important omission is that **nothing is promised across clusters**. The second rule says
"in the cluster". The moment a request crosses a cluster boundary, unique addresses, shared names, a
single control plane and a shared identity all have to be rebuilt deliberately.

I use this list when debugging: if a pod cannot reach another pod's address in the same cluster, the
model itself is broken, and only the CNI, node routing and the underlying network can be at fault. If
it can reach the address but not the Service name, the problem is in the layers above.

**Follow-ups.** "Does the model require an overlay?" (No — the AWS VPC CNI makes pod addresses real
VPC addresses; Calico in BGP mode routes them; overlays are one implementation choice.) "Where does
the 'no NAT' rule get broken in practice?" (Traffic leaving the VPC is source-NATed to the node's
address by default with the VPC CNI; meshes and gateways also change the apparent source.)

**Staff versus senior.** A senior answer lists the rules. A staff answer uses them as a diagnostic
boundary, and points out that multi-cluster designs start from losing them.

### Q2. Walk me through every hop when one pod calls another pod's Service, in a cluster with a mesh.

**Model answer.** Take `checkout-svc` calling `inventory-svc.inventory:8080` in `use1-prod-a`.

1. **Name resolution.** The C library reads `/etc/resolv.conf`: `ndots:5`, a search list starting
   with `checkout.svc.cluster.local`. The name has one dot, so it tries
   `inventory-svc.inventory.checkout.svc.cluster.local` first (no such name), then
   `inventory-svc.inventory.svc.cluster.local`. With Istio's DNS proxying on, the sidecar answers
   mesh names itself; otherwise CoreDNS does. The answer is the ClusterIP.
2. **Capture into the sidecar.** iptables rules in the pod's own network namespace, installed by
   Istio's init container or CNI plugin, redirect the outbound connection to Envoy on port 15001.
3. **Envoy picks an endpoint.** Envoy has the endpoint list from istiod over xDS, chooses one pod
   (locality-aware), and opens — or reuses — an mTLS connection *directly to that pod's address*.
   Note that with a sidecar, the ClusterIP is mostly irrelevant: Envoy does its own balancing.
4. **Leaving the pod.** The packet goes through the pod's `eth0`, a veth pair, into the node's
   network namespace.
5. **Node rules.** kube-proxy's iptables rules are consulted; since the destination is already a pod
   address, no rewrite happens. conntrack records the flow.
6. **Routing.** The node's routing table sends the packet out of the network interface; with the VPC
   CNI the pod address is a real VPC address, so the VPC fabric delivers it to the destination node.
   Security groups apply here.
7. **Destination node.** The VPC CNI's host routes send it to the destination pod's veth.
8. **Capture on the way in.** iptables in the destination pod redirect it to the sidecar's inbound
   port 15006; Envoy terminates mTLS, checks authorization policy, and forwards to the application on
   `localhost:8080`.
9. **The reply** retraces the path, with conntrack matching it to the original flow.

Each hop has an owner: the resolver and CoreDNS (or the sidecar), the mesh's capture rules, istiod's
endpoint list, kube-proxy, the CNI's routes, the VPC and its security groups, and the destination
sidecar's policy.

**Follow-ups.** "Without a mesh, where does the ClusterIP get rewritten?" (In the source node's
netfilter rules, by kube-proxy's `KUBE-SVC` and `KUBE-SEP` chains — a random choice per new
connection.) "Where would you look if only cross-node calls failed?" (CNI routes, security groups,
MTU on the path.)

**Staff versus senior.** A senior answer gets the hops right. A staff answer notices that a sidecar
bypasses kube-proxy's balancing, names the owner of each hop, and says which hops are control-plane
state that can be stale.

### Q3. Why do you separate the control plane from the data plane when debugging?

**Model answer.** Because they fail differently. The data plane — netfilter rules, conntrack, eBPF
programs, Envoy, the VPC fabric — is simple and fast, and in practice it almost always does exactly
what it was told. The control plane — the EndpointSlice controller, kube-proxy's watcher, istiod,
the CNI's IPAM, the cloud APIs — decides what the data plane is told, and it *converges*: news of a
pod's death reaches different nodes and different sidecars at different times.

So most incidents are a correct data plane executing wrong or stale instructions. A pod deleted three
seconds ago is still in some callers' endpoint lists. A cluster deleted eight weeks ago is still in
every istiod, because the remote secret was left behind and istiod kept the last endpoints it saw
(Copperline's `CS-7`). A sidecar trusts one root because its cluster's trust bundle was never
updated (`CS-5`).

The practical question at the failing hop is therefore: **what did the control plane tell this hop,
and when?** It turns "the network is broken" into "this sidecar's endpoint list for this cluster is
eight weeks old", which you can fix.

**Follow-ups.** "Give an example where the data plane itself is the problem." (Conntrack table full
— `L-01`; an MTU mismatch — `P-04`; the conntrack race on parallel DNS queries — `D-02`.) "How do you
see what the control plane told Envoy?" (`istioctl proxy-config` against that pod; compare with
`istioctl proxy-status` to see whether it is in sync with istiod.)

**Staff versus senior.** The staff answer has a concrete example of convergence lag with a time
window, and a habit — comparing intended state with programmed state at the failing hop.

---

## Part 2 — Inside one cluster

### Q4. New pods are stuck in `ContainerCreating` with "failed to assign an IP address". The cluster has thousands of free addresses. What is going on?

**Model answer.** First question: **which zone are the stuck pods in?** Pod addresses come from
subnets, and subnets are per Availability Zone, so "thousands free in the cluster" can coexist with
"none free in one zone".

At Copperline, each zone has a /19 pod subnet. With the AWS VPC CNI's prefix delegation, addresses
are handed to nodes in /28 blocks of 16, and a block must be entirely free:

```
/28 blocks in a /19:            8,192 ÷ 16                           = 512
Usable (first and last contain reserved addresses):                     510
Per node: 64 pods → 4 blocks, plus 1 warm spare                        = 5 blocks
Nodes per zone the subnet can serve:   510 ÷ 5                         = 102
```

Normal peak is 50 nodes per zone. In a failover the cluster doubles to 300 nodes, and if the node
autoscaler puts 45% of them in one zone — which Copperline measured — that zone needs 135 × 5 = 675
blocks and has 510. The 103rd node in that zone joins the cluster, looks `Ready`, receives pods, and
cannot set up a single one.

There is a second, quieter cause: **fragmentation**. Stray single addresses left by older nodes or
other ENIs strand the /28 they sit in, so a subnet can report dozens of free addresses and still have
no free block.

To confirm: `kubectl describe pod` for the sandbox error, the `aws-node` logs on that node for
`InsufficientCidrBlocks`, and `aws ec2 describe-subnets` for free addresses per zone. To recover:
restore whatever caused the doubling, stop new nodes going to that zone, and shrink the warm pool.
To prevent: larger pod subnets per zone, zone topology spread on workloads so nodes follow pods, an
alert on free *blocks* per zone, and failover tests at peak.

**Follow-ups.** "Why not just use a bigger subnet from the start?" (You should — private addresses in a
secondary VPC range cost nothing, and Copperline's fix was a /18 per zone from a second range,
`100.65.0.0/16` — but the arithmetic must include doubling and zone skew, not only normal peak.) "What happens with Cilium in ENI mode?" (Same per-subnet limit; different IPAM settings.)

**Staff versus senior.** A senior engineer finds the full subnet. A staff engineer asks "which zone"
first, derives the failover number, and fixes the placement as well as the size.

### Q5. How does a ClusterIP work, and why do rolling deploys produce errors even with readiness probes?

**Model answer.** A ClusterIP is not an address any interface owns. kube-proxy watches Services and
EndpointSlices and writes netfilter rules on every node: packets to the ClusterIP and port jump to a
chain that picks one ready endpoint at random for each new connection and rewrites the destination;
conntrack remembers the rewrite for the rest of the connection and reverses it on replies.

Readiness controls *entry* into the endpoint list. The problem on deploys is *exit*. When a pod is
deleted, two things begin at the same moment and run independently: the kubelet runs the `preStop`
hook and then sends `SIGTERM`; and the endpoint is marked terminating, after which every kube-proxy
and every sidecar removes it. The second takes time — at Copperline, 2 to 4 seconds to reach all
sidecars, with kube-proxy's own sync p99 of 1.1 seconds on 28,000 rules. If the application stops
accepting connections on `SIGTERM`, callers keep sending it new requests for that window.

For `catalog-svc` (180 pods, 50 calls/s each), a 3-second window sends about 150 calls to each dying
pod. Retries rescue most; with a quarter of the pods terminating in a batch, a retry has a 25% chance
of hitting another dying pod, so about 6% of those 150 fail twice — roughly 9 per pod, 1,600 per
deploy.

The fix is to keep serving through the propagation window: a `preStop` sleep (or equivalent in the
application's shutdown code) longer than the measured propagation time, then stop accepting, then
drain, with `terminationGracePeriodSeconds` covering all three.

**Follow-ups.** "Why not just add retries?" (They hide it until a batch is large enough that retries
also land on dying pods.) "What about the load balancer in front of the ingress gateway?" (The same
race, with target deregistration as the slow path — `N-02`.)

**Staff versus senior.** The staff answer explains the race as two independent processes, quantifies
the window, and knows the fix must exist in every cluster (`CS-3` happened because it existed in one).

### Q6. Explain `ndots:5`. What does it cost, and what do you change?

**Model answer.** The kubelet writes every pod's `resolv.conf` with a search list (`<namespace>.svc.
cluster.local`, `svc.cluster.local`, `cluster.local`, plus the node's domain) and `ndots:5`. That
means: a name with fewer than five dots is tried with each search suffix *before* it is tried as
written. Kubernetes chose this so that short names like `inventory-svc` and
`inventory-svc.inventory` work from any namespace.

The cost falls on names that are already complete. `sqs.us-east-1.amazonaws.com` has three dots, so it
is tried with four suffixes first, each failing, and the C library asks for both `A` and `AAAA` each
time:

```
External name:      5 names × 2 types = 10 queries, 8 of them for names that do not exist
Short cluster name: 2 names × 2 types =  4 queries, 2 wasted
Copperline mix:     0.6 × 4 + 0.4 × 10 = 6.4 queries per lookup
4,100 lookups/s  →  26,240 queries/s to CoreDNS, 69% for names that do not exist
```

The wasted queries also go upstream: CoreDNS forwards the `…ec2.internal` attempts to the VPC
resolver, which accepts at most 1,024 packets per second per network interface. In steady state the
cache keeps that at 164 per CoreDNS pod; right after a restart it is about 1,093 — over the limit.

What I change: `ndots: 2` in a `dnsConfig` for workloads (cross-namespace short names still work;
anything with two or more dots is tried as written first), full names with a trailing dot for
external endpoints in configuration, NodeLocal DNSCache to absorb queries on each node, and
connection pooling so lookups happen per connection, not per request.

**Follow-ups.** "Why not set `ndots: 1`?" (Then `inventory-svc.inventory` — one dot — is tried as an
absolute name first: one wasted upstream query per lookup, and a risk of resolving a real public name
if one exists.) "What are the five-second stalls?" (Q7.)

**Staff versus senior.** The staff answer derives the multiplication factor and connects it to a
per-interface limit, rather than just saying "ndots is bad".

### Q7. One request in a hundred takes exactly five seconds longer than normal. Where do you look?

**Model answer.** A fixed extra delay is a timer, not congestion. The timers in a request path are
few: the C library's DNS timeout (5 s by default), TCP SYN retransmission (1 s, then 3 s more),
and timeouts set in the application or mesh. Five seconds points at DNS.

The classic mechanism is the **conntrack race on parallel UDP queries**: the resolver sends `A` and
`AAAA` at the same instant from the same socket, so both packets belong to the same new flow. When
they are processed on different CPUs, both try to create the conntrack entry for the DNAT to a
CoreDNS pod; one loses and is dropped, counted as `insert_failed`. The resolver waits its full
timeout before retrying.

`ndots:5` multiplies the exposure, because each external lookup is up to five parallel pairs. At
Copperline the measured loss was about 0.2% per pair; five pairs gives about a 1% chance per lookup —
exactly "one in a hundred". It became visible when a library upgrade turned off connection reuse in
`eta-svc` and its lookups went from a few per second to 2,400.

Confirm: latency histogram with a spike at +5 s; `conntrack -S` on the node showing `insert_failed`
rising; CoreDNS's own latency normal (the query never arrived). Fix: `single-request-reopen` (separate
sockets for A and AAAA), lower `ndots`, NodeLocal DNSCache (which uses a local address with conntrack
disabled), and restoring connection reuse.

⚠️ What not to do: restart CoreDNS. It is not the failing hop, and every restarted replica starts with
an empty cache, which pushes upstream queries over the VPC resolver's per-interface limit.

**Follow-ups.** "How would you tell this apart from a full conntrack table?" (A full table drops all
new connections on that node, not a steady one percent, and logs `table full, dropping packet`.)

**Staff versus senior.** Recognising "fixed delay means timer" is the staff move; the senior answer
usually starts by scaling CoreDNS.

### Q8. iptables, IPVS, nftables or eBPF for Service translation — when does it matter?

**Model answer.** It matters at scale and during change. In iptables mode the rules for all Services
are a long series of chains: at Copperline about 28,000 rules per node (9,000 endpoints × 3, plus
about 4 per Service). Matching a packet to a Service walks the chains, and each update rewrites rule
sets; the measured sync p99 is 1.1 s, and it grows with the number of endpoints. That sync time is
part of the window in which a dead pod still receives traffic.

IPVS uses kernel hash tables, so lookup cost does not grow with the number of Services, and it offers
real balancing algorithms — but still per connection, and it still uses iptables for some functions.
The nftables mode, generally available in recent Kubernetes, replaces the linear chains with maps
and applies incremental updates more efficiently. eBPF dataplanes such as Cilium's kube-proxy
replacement translate in eBPF maps at the socket or interface level, with constant-time lookup, and
can do socket-level translation so the rewrite happens once per connection at `connect()`.

Below a few thousand endpoints, the choice rarely matters for performance. What matters more is
**operability**: Copperline's `use1-pci` runs Cilium and the other clusters run kube-proxy, so the
commands to inspect Service translation differ by cluster (`iptables-save` versus `cilium service
list`), and an on-call engineer must know which they are in.

**Follow-ups.** "Does a mesh make this irrelevant?" (Mostly, for meshed traffic — Envoy picks the pod
— but non-meshed pods, host-network pods and the node itself still use it.) "Long-lived connections?"
(Any per-connection balancer leaves them where they landed after scale-out — `S-04`.)

**Staff versus senior.** The staff answer ties the dataplane choice to the deletion window and to
the debugging cost of running two dataplanes.

### Q9. You are rolling out default-deny NetworkPolicies. What breaks, and how do you roll it out safely?

**Model answer.** The key semantic: a pod with no policy selecting it allows everything; **the first
policy that selects it for a direction flips that direction to deny-all-except-listed**. So adding
"allow ingress from checkout" to a namespace also denies ingress from everything else — including
Prometheus, health probes from places the CNI does not exempt, and admission webhooks if they run
there.

What breaks most often: DNS egress to CoreDNS (UDP *and* TCP 53), metrics scraping, probes, egress to
cloud endpoints, and traffic arriving through gateways or NAT whose source is not the pod you
selected. A subtle one with a mesh: Istio's DNS proxy answers mesh names itself, so in-mesh calls
keep working while every external name fails — a partial failure that looks like an application bug
(Copperline's `CS-8`).

Selector logic is the other trap: `namespaceSelector` and `podSelector` in the *same* list item mean
both must match; as separate items, either matches.

Safe rollout: a base template that always includes DNS, monitoring and probe rules; one namespace in
one cluster first; health judged by signals the policy cannot switch off (cloud metrics, black-box
probes from another namespace, alerts on *missing* series); and policy-audit or flow logs (Calico flow
logs, Hubble) to see denied flows before enforcing.

**Follow-ups.** "Does NetworkPolicy work across clusters?" (Only on addresses it can see; traffic from
another cluster arrives from the east-west gateway pod, so pod selectors for the remote caller do not
match — use mesh authorization policy on identities instead, `F-08`.)

**Staff versus senior.** The staff answer plans for the monitoring blind spot the policy itself
creates.

### Q10. Small requests work, large ones hang. Explain and fix.

**Model answer.** Size-dependent *hanging*, as opposed to an error, is almost always an MTU problem.
Every interface has a maximum packet size. If a path between two hosts has a smaller limit than the
hosts' interfaces, the hosts will send packets that cannot cross. Normally the device that cannot
forward sends back an ICMP "fragmentation needed" message and the sender shrinks its packets — Path
MTU Discovery. If that message does not arrive, large packets vanish: the TCP handshake (small
packets) succeeds, small requests and responses succeed, and anything that needs a full-size packet
is retransmitted until a timeout.

Copperline's numbers: interfaces at 9,001 bytes inside a VPC; the Transit Gateway path at 8,500.
A full packet carries 8,949 bytes of TCP payload, so any response larger than about 8,448 bytes in a
single segment produced a packet that could not cross. Priced basket lines are about 150 bytes, so
baskets of more than about 53 items hung — and only when `catalog-read` had failed over across the
Atlantic.

Confirm with `ping -M do -s 8472` (passes) and `-s 8473` (silently fails) between nodes, and with a
packet capture showing the same large segment retransmitted. Fix by lowering the interface MTU to the
smallest path (8,500 — costs about 0.03 percentage points of header overhead), or clamp the TCP MSS
for routes that leave the VPC, and allow ICMP "fragmentation needed" in security groups.

**Follow-ups.** "What about overlays?" (VXLAN adds 50 bytes, WireGuard about 60 to 80; the pod MTU
must be lowered by that much, or every cross-node packet near the limit is dropped — `P-04`.)

**Staff versus senior.** The staff answer explains why the handshake succeeds, derives the size
threshold, and treats "maximum packet size end to end" as a design-time question for every
cross-cluster path.

---

## Part 3 — The service mesh

### Q11. What does a sidecar mesh cost, and how would you reduce it?

**Model answer.** Three costs: resources, latency and operational complexity.

**Resources.** Each sidecar holds the configuration it receives from istiod. By default that is every
service in the mesh — at Copperline, across four clusters, about a thousand services and twenty-five
thousand endpoints. Copperline measured about 210 MB per sidecar like that, and about 45 MB once each
workload's `Sidecar` resource limited it to the dozen or so services it actually calls:

```
Saving per sidecar:        210 − 45                                  = 165 MB
Per US cluster:            9,600 sidecars × 165 MB                    ≈ 1,584,000 MB ≈ 1,475 GiB
In nodes:                  1,475 GiB ÷ 64 GiB per m6i.4xlarge         ≈ 23 nodes
```

Twenty-three nodes out of 150 is 15% of the cluster, spent on configuration nobody uses. Scoping also
shrinks the work istiod does on every push.

**Latency.** Two proxy hops per call, typically well under a millisecond each at Copperline's sizes;
it matters for chatty call graphs. **Complexity.** Startup and shutdown ordering, protocol detection,
certificate issuance, and a control plane whose outage affects every workload.

Reductions: `Sidecar` scoping first (largest and cheapest win); `holdApplicationUntilProxyStarts` and
native sidecar containers for ordering; ambient mode (per-node proxies for L4 and mTLS, optional
per-service waypoint proxies for L7) for fleets where most services need only mTLS.

**Follow-ups.** "When would you not use a mesh?" (One cluster, a few services, no requirement for mTLS
or per-request telemetry — the cost exceeds the benefit.) "How does scoping fail?" (A new dependency
not in the `Sidecar` resource is routed to the passthrough cluster or blocked, depending on
`outboundTrafficPolicy` — so scoping needs to be generated from observed traffic, not written by
hand.)

**Staff versus senior.** The staff answer turns megabytes into nodes and knows the failure mode of
its own optimisation.

### Q12. A caller's log shows `503` with `UF`, another with `UH`, another with `NR`, another with `UT`. What does each tell you?

**Model answer.** Envoy's response flags say *which hop gave up*, which a bare `503` does not.

- **`UF`** — upstream connection failure: Envoy could not establish a connection (or TLS session) to
  the chosen endpoint. Look at the network to that endpoint, the endpoint's listener, and for mTLS the
  `upstream_transport_failure_reason` field (Copperline's `CS-5` showed `CERTIFICATE_VERIFY_FAILED`).
- **`UH`** — no healthy upstream: the endpoint list is empty or every endpoint is ejected. Look at
  endpoints (`istioctl proxy-config endpoints`) and outlier detection, not at the network.
- **`NR`** — no route: Envoy has no route or cluster for this request. Look at configuration — a
  missing `VirtualService` host, a `Sidecar` resource that does not include the destination, or a
  port named wrongly so the request was treated as TCP.
- **`UT`** — upstream request timeout: Envoy connected and sent the request, and the response did not
  arrive within the route timeout. Look at the destination's latency — or, if the destination logs a
  fast success, at the path back (Copperline's MTU black hole produced `UT`).

Others worth knowing: `URX` (retry or connect-attempt limit reached), `UC` (upstream connection
terminated), `UO` (circuit breaker overflow), `DC` (downstream closed).

**Follow-ups.** "The server's sidecar logs nothing for a request the client logged as `UF`. Why?"
(The connection never reached it — look between them: network, gateway, policy.) "Where do you find
these?" (Envoy access logs, with `%RESPONSE_FLAGS%` in the format, or the
`istio_requests_total` metric's `response_flags` label.)

**Staff versus senior.** A senior answer knows the flags. A staff answer uses them to pick which side
of the connection to look at, and compares client-side and server-side logs for the same request.

### Q13. Where should retries live in a microservice call graph?

**Model answer.** In one layer, with a budget. Retries multiply: if three layers each make up to 3
attempts, the deepest call can be made 27 times for one user action. Even one layer multiplies load
exactly when the server is overloaded, because overload produces the errors that trigger retries.

Copperline's `CS-6` is the worked example. `pricing-svc` had capacity 13,500 calls/s; a failover sent
it 18,000. The first 25% were rejected; the sidecar retried each up to twice; retries raised the
load, which raised the rejection rate. The load where those two agree:

```
load = 18,000 × (1 + r + r²),   r = 1 − 13,500 ÷ load
→ settles near 36,000 calls/s, double the real demand
```

My defaults: retries at the sidecar only, at most 1 retry, only on conditions that are safe to retry
(connection failure, refused stream, and `503` only where the service is idempotent and the 503 does
not mean overload), with a per-try timeout shorter than the overall timeout. On high-fan-in services,
a retry budget (for example Envoy's `retry_budget` at 20% of active requests) caps retries as a share
of traffic rather than a count per request. Application clients do not retry `503`s that the mesh
already retried.

**Follow-ups.** "What about idempotency?" (Retries on `POST` need idempotency keys; payments at
Copperline use the order ID.) "Timeouts?" (Set at each layer decreasing as you go deeper, so the
caller gives up after the callee, not before.)

**Staff versus senior.** The staff answer computes the amplification and treats retries as load,
not as reliability.

### Q14. How do mesh certificates work, and how do you rotate a root without an outage?

**Model answer.** Each workload's sidecar holds a short-lived certificate — 24 hours at Copperline —
naming its identity, such as `spiffe://copperline.internal/ns/checkout/sa/checkout-svc`. istiod signs
it with its cluster's **intermediate** certificate authority; the intermediate is signed by the
**root**; every sidecar trusts the root. Short workload lifetimes mean a stolen key is useful for
hours, and that renewal is continuous — so the CA is on the critical path: if istiod cannot sign, new
pods cannot start in the mesh and existing ones fail when their certificates expire.

Rotation order for a root, across clusters:

1. Distribute a trust bundle containing **both** old and new roots to every cluster, and **verify**
   it at the sidecars, not just in Git.
2. Replace intermediates with ones signed by the new root, one cluster at a time. Workloads pick up
   new certificates as they renew or restart.
3. Wait at least one workload-certificate lifetime (24 hours) after the last intermediate change, then
   remove the old root.

Copperline's `CS-5` skipped the verification in step 1: one cluster's pipeline failed quietly, and the
first `payments-api` deploy after step 2 made every payment from that cluster fail with
`CERTIFICATE_VERIFY_FAILED`.

**Follow-ups.** "Why per-cluster intermediates instead of one shared?" (A compromise or a rotation is
contained to one cluster; the root can be kept offline.) "What else breaks certificate validation?"
(Clock skew — a node whose clock is minutes ahead rejects a just-issued certificate as not yet valid —
`X-08`.)

**Staff versus senior.** The staff answer sequences the rotation across clusters, includes a
verification gate, and knows that a deploy, not the rotation itself, is often when failures appear.

---

## Part 4 — Multi-cluster design

### Q15. Why run more than one cluster? When would you argue against it?

**Model answer.** There are four good reasons, and each produces a different kind of cross-cluster
traffic:

- **Blast radius.** A cluster's control plane, its CNI and its mesh are shared by everything in it. A
  bad upgrade or a broken admission webhook takes out the whole cluster. Copperline runs two identical
  US clusters so that one bad change affects half the US. The cost: normally no traffic between them,
  and suddenly all of it during failover.
- **Data residency.** EU personal data must be processed in the EU, so the EU gets its own cluster.
  The cost: some services may fail over across regions and others must never, and that rule has to be
  encoded in routing.
- **Compliance scope.** Everything that touches card payments is in PCI scope. A separate cluster for
  payments keeps 900 pods in scope instead of 26,000. The cost: every order makes cross-cluster calls,
  including cross-region from the EU (76 ms per round trip).
- **Scale.** API server, etcd and control-plane limits — rare below several thousand nodes, but real.

I would argue against it when none of these apply. Each extra cluster multiplies control planes,
upgrade work, certificate chains, remote secrets and differences between clusters — Copperline's
`CS-3` and `CS-5` both came from a change that reached some clusters and not others. For one team, one
region and no regulatory boundary, one well-run cluster with namespaces and node pools is safer.

**Follow-ups.** "How many clusters per region?" (Enough that losing one leaves enough capacity — two
at 50% each needs each to absorb 100%; three at 33% each needs each to absorb 50%.)

**Staff versus senior.** The staff answer names what each reason costs, and argues for fewer clusters
when the reasons are absent.

### Q16. Flat network or gateway-connected? Copperline reuses `100.64.0.0/16` for pods in every cluster — defend or attack that.

**Model answer.** A **flat** network makes pod addresses routable between clusters: every cluster gets
a unique pod range and the routing (VPC routes, Transit Gateway, BGP) carries them. Calls go pod to
pod directly — lowest latency, simplest data path, and NetworkPolicy can see real source pods. The
costs are address coordination across every team that builds a cluster, route-table size, and that
each cluster's pod range must be sized up front.

A **gateway-connected** network keeps pod ranges private per cluster; traffic between clusters goes to
an east-west gateway on node-routable addresses, which forwards it into the cluster. Pod ranges can
overlap, which is what Copperline does with `100.64.0.0/16` everywhere.

Defending Copperline's choice: pod addresses never need coordinating, a cluster can be rebuilt with
the same range, and the 10.x node ranges are small enough to route. The east-west gateway also gives
one place to observe and control cross-cluster traffic.

Attacking it: every cross-cluster call takes an extra proxy hop and a load balancer; the gateways and
their NLBs become capacity and availability concerns (`X-04`); source pod identity is lost at the
network layer (NetworkPolicy sees the gateway, `F-08`), so authorization must move to mesh identity;
the mesh **must** know which network every endpoint is on, or it will send traffic directly to an
ambiguous pod address (`G-04`); and a migration to a flat model later means renumbering.

My view: for a small number of clusters with low cross-cluster volume — Copperline's is 250 calls/s
into `use1-pci` plus failover traffic — the gateway model is reasonable. With heavy steady
cross-cluster traffic, a flat model with unique ranges is worth the coordination.

**Follow-ups.** "How do you size the east-west gateway?" (For failover, not steady state — the whole of
one cluster's cross-cluster load arriving at once.)

**Staff versus senior.** The staff answer argues both sides with consequences, and decides based on
cross-cluster volume.

### Q17. How does a service in one cluster find a service in another? Compare the options.

**Model answer.** Three questions must be answered for any cross-cluster call: how the **name**
resolves, how the **packet** is routed, and how the **identity** is verified. The options differ in
who answers each.

- **Istio multi-primary.** Each cluster's istiod watches every cluster's API server, using remote
  secrets, and merges endpoints by service name and namespace (namespace sameness). Names resolve via
  a local Service or the sidecar's DNS proxy; routing goes direct (flat) or via east-west gateways
  (multi-network); identity is mTLS under a shared root. Failure modes: frozen endpoints when a watch
  is lost (`G-03`, `T-03`), cross-cluster push load (`G-05`).
- **The Multi-Cluster Services API.** A `ServiceExport` in the exporting cluster; a controller creates
  a `ServiceImport` in the others; consumers call `name.namespace.svc.clusterset.local`. It defines
  discovery only — routing and identity come from the implementation (GKE, Submariner's Lighthouse,
  Cilium). Failure modes: export conflicts between clusters (`G-01`), and `clusterset.local` having
  four dots, so `ndots:5` tries it with every search suffix first.
- **Cilium ClusterMesh.** Cilium agents share state through each cluster's clustermesh API server;
  "global services" merge endpoints across clusters; routing is flat (requires unique pod ranges);
  identity is Cilium's security identities, with optional mutual authentication.
- **DNS and global load balancers only.** Each service has a regional or global hostname behind a load
  balancer. Simple and robust, but no per-endpoint health across clusters and every call leaves the
  mesh.

For Copperline, with overlapping pod ranges and an existing Istio mesh, Istio multi-primary,
multi-network is the natural fit. ClusterMesh would need unique pod ranges.

**Follow-ups.** "What happens when a cluster disappears?" (Depends on the mechanism — Istio kept the
last known endpoints at Copperline, which made a deleted cluster receive failover traffic for eight
weeks, `CS-7`.)

**Staff versus senior.** The staff answer separates name, route and identity, and gives each option's
failure mode.

### Q18. Design failover between Copperline's two US clusters. How long does it take, and what breaks?

**Model answer.** Two layers fail over independently, and the design must make them agree.

**The front door.** Route 53 weighted records, 50/50, each with a health check every 10 s needing 3
failures, TTL 60 s: detection 30 s, most clients moved within about 90 s, some later (resolvers that
ignore TTLs, long-lived HTTP/2 connections from the app). The health check should be *shallow* — does
the ingress gateway answer? — so that a back-end problem does not move all front-door traffic (`CS-6`).

**Inside the mesh.** Locality-aware load balancing keeps calls in the caller's zone, then cluster;
outlier detection ejects failing endpoints (5 consecutive errors, 10 s interval) and failover sends
calls to the next locality. This is seconds, per service.

**Capacity.** Each US cluster runs at a 60% CPU target, so it can absorb:

```
13,500 ÷ 0.60                     = 22,500 of 27,000 requests/s    (83%)
Time to add the rest:             ≈ 60 s HPA + 90 s nodes + 60 s pods + 20 s ALB registration ≈ 4 min
```

**What breaks**, in Copperline's experience: pod addresses in a skewed zone (`P-01`, `CS-1`); ingress
gateways sized for 13,500 (`N-08`); retries doubling the load on the busiest service (`R-05`); DNS and
mesh failover disagreeing about which clusters exist (`R-06`, `CS-7`); and failback flapping (`R-03`).

Design changes: N+1 sizing for gateways and the busiest services, zone topology spread, retries in one
layer with a budget, limits on how much load mesh failover may move, shallow DNS health checks, hold-
down timers before failback, and quarterly failover tests at peak.

**Follow-ups.** "Would you run both clusters at 50% CPU instead?" (Costs about 20% more compute —
13,500 ÷ 0.5 = 27,000, full absorption without scaling — and removes the four-minute gap. Worth it for
the gateways and the busiest services, perhaps not for everything.)

**Staff versus senior.** The staff answer has two failover layers, a capacity number, a time to full
capacity, and a list of what breaks in between.

### Q19. EU personal data must stay in the EU. How do you enforce that in the network?

**Model answer.** First, by keeping requests in the EU from the start: geolocation routing at the
front door sends EU customers to `euw1-prod-a`. Latency-based routing would be wrong, because "closer"
can change.

Second, inside the mesh, by making cross-region failover **opt-in per service**. Istio's default
behaviour, once locality failover is configured, is to use the next-closest locality when local
endpoints are unhealthy — and in a multi-primary mesh, the EU istiod knows the US endpoints of every
service. For services that process personal data, configure failover so the EU locality has no
further fallback (or use a `DestinationRule` that restricts endpoints by `topology.istio.io/cluster`
or region); for stateless services with no personal data (`eta-svc`, `catalog-read`), allow failover
to the US.

Third, by checking it continuously: a test that ejects a personal-data service's EU endpoints in a
staging copy and asserts that calls fail rather than reaching the US; flow logs or Envoy access logs
alerting on EU source to US destination for services on the restricted list.

The failure mode of a residency violation (`R-04`) is that nothing breaks — requests succeed, in the
wrong country — so it can only be caught by a test or an alert built for it.

**Follow-ups.** "What about the payments exception?" (Copperline sends only a token, amount and order
ID to `use1-pci`, approved by legal; the exception is written down and the payload is checked.)

**Staff versus senior.** The staff answer knows the mesh's default is to fail over everywhere, and
builds detection for a failure that produces no errors.

### Q20. Your cross-AZ data transfer bill is large. What do you do, and what can go wrong?

**Model answer.** Quantify first. At Copperline, 87,750 internal calls/s per US cluster × 4 KB =
351 MB/s; with random placement across three zones, two-thirds crosses a zone at $0.02/GB (both
directions combined):

```
234 MB/s × 2,592,000 s/month ÷ 1,000      ≈ 606,500 GB → ≈ $12,130 per US cluster per month
All three general clusters                ≈ $32,350 per month
```

Then prefer same-zone endpoints: Istio locality-aware load balancing (which requires outlier detection
to be configured, so that unhealthy local endpoints cause fallback), or Kubernetes topology-aware
routing for non-meshed traffic. Copperline went from 67% to 8% cross-zone, about $3,880 a month.

What can go wrong: if one zone has fewer endpoints than its share of callers, same-zone preference
overloads them (`S-06`) — for example after a zone-skewed scale-out. Locality balancing must spill
over based on capacity, not only health; and workloads need zone topology spread so each zone has
endpoints in proportion to its callers.

**Follow-ups.** "And cross-region?" (Small in cost at Copperline — 0.4 MB/s — but large in latency;
optimise for warm connections, not bytes.)

**Staff versus senior.** The staff answer computes the bill and names the overload risk of the fix.

---

## Part 5 — Whiteboard debugging walk-throughs

For each walk-through, the interviewer gives a symptom and answers your questions. A strong candidate
spends the first minute writing down the flow and asking for the discriminating attribute, not
running commands. The walk-throughs use the method of [doc 13](13-the-debugging-method-hop-by-hop.md)
and the commands of [doc 14](14-the-debugging-toolkit.md).

### W1. "Some EU checkouts time out. Not all."

**Write the flow.** Ask which call times out. Answer: `checkout-svc` in `euw1-prod-a` → `catalog-read`,
`504` with flag `UT` after 15 s.

**Find the discriminating attribute.** Ask what the failing checkouts have in common. Answer: large
baskets. Ask whether `catalog-read` is being served locally. Answer: a deploy failed in the EU at
17:40; calls are failing over to the US.

**Walk the hops.**

| Hop | Your question | Answer |
|---|---|---|
| Endpoints | Where are the client's `catalog-read` endpoints? | US gateways only (EU ejected) |
| Handshake | Does TCP and mTLS complete for a failing request? | Yes |
| Destination | Does the US pod receive and answer it? | Yes, `200` in 9 ms |
| Path back | Does the response arrive? | Large ones never do; retransmissions in a capture |

**Diagnosis.** Size-dependent hang across a new path: Path MTU black hole (`X-02`). Confirm with
`ping -M do -s 8472` / `8473` between nodes. Immediate action: roll back the EU deploy so traffic
stays local. Permanent: MTU 8,500 everywhere, ICMP allowed, a large-payload cross-cluster probe.

**What earns the staff mark.** Asking about size before touching tools; noticing that "the request
reached the server" moves the search to the return path.

### W2. "Payment authorizations are failing. Only from one US cluster."

**Write the flow.** `checkout-svc` in `use1-prod-b` → `payments-api` in `use1-pci`, 8443, mTLS via
`use1-pci`'s east-west gateway.

**Discriminating attribute.** One source cluster, 100%; others 0%. So the destination is healthy and
the problem is the relationship between this source and the destination.

**Walk the hops.** Endpoints present; TCP to the gateway connects; the client's access log shows
`UF` with `CERTIFICATE_VERIFY_FAILED`. Ask: what changed in `use1-pci`'s certificates? Answer: a new
intermediate this morning, and `payments-api` deployed at 10:05.

**Diagnosis.** The client cluster does not trust the root that signed the new intermediate (`T-02`,
`X-03`). Compare trusted roots at the client sidecar with `istioctl proxy-config secret`. Immediate
action: move the source cluster's front-door traffic to the other US cluster (safe at 05:00 local
load — say that you checked), then fix its trust bundle. Prevention: a verification gate between
rotation steps and a cross-cluster mTLS probe.

**What earns the staff mark.** Recognising that "one source cluster" means a relationship problem,
and checking capacity before failing over.

### W3. "Every deploy in `use1-prod-b` causes a burst of 503s. `use1-prod-a` is fine."

**Write the flow.** Callers → `catalog-svc` in `use1-prod-b` during a rolling update. Flags `UF`,
`URX`.

**Discriminating attribute.** One cluster, same image, same manifests in Git.

**Walk the hops.** Endpoint removal takes 2–4 s in both clusters. Dying pods: in `use1-prod-b` they
refuse connections at once; in `use1-prod-a` they serve for 10 s. Ask why the pod specs differ. Answer:
live pods in `use1-prod-a` have a `preStop` hook not in Git.

**Diagnosis.** The propagation race (`S-03`), mitigated in one cluster only by a hand-applied
mutation policy (`O-01`). Fix: put the behaviour in Git for all clusters (or in the application's
shutdown code), and add a nightly cross-cluster diff of cluster-scoped objects.

**What earns the staff mark.** Comparing live objects, not Git; quantifying the window (about 150
requests per dying pod, about 1,600 failures per deploy).

### W4. "We added a new service in `use1-pci`. Callers in `use1-prod-a` cannot reach it at all."

**Write the flow.** `orders-svc` in `use1-prod-a` → `refunds-api` in `use1-pci`, port 8443.

**Walk the hops**, in order, because "not at all" means one hop is entirely missing:

| Hop | Question | Possible failure |
|---|---|---|
| Name | Does `refunds-api.refunds.svc.cluster.local` resolve in the caller's pod? | No Service and no DNS-proxy entry; pod without a sidecar (`G-02`) |
| Endpoints | Does the caller's sidecar have endpoints for it? | Namespace not the same in both clusters, or istiod's watch on `use1-pci` broken (`G-01`, `T-03`) |
| Network label | Are the endpoints shown as the `use1-pci` gateway address, not pod addresses? | Missing network label, so traffic goes to an ambiguous `100.64` address (`G-04`) |
| Gateway | Does `use1-pci`'s east-west gateway expose it? | The gateway's passthrough server does not cover the new host (`X-01`) |
| Routing | Is the gateway NLB reachable from `use1-prod-a`'s nodes? | Security group on the new target port, Transit Gateway route (`X-06`) |
| Policy | Do policies at the destination allow it? | NetworkPolicy sees the gateway, not the caller (`F-08`); mesh `AuthorizationPolicy` lacks the caller's identity |

Commands, each with its cluster named:

```bash
kubectl --context use1-prod-a -n orders exec deploy/orders-svc -c istio-proxy -- \
  curl -sv --max-time 3 http://refunds-api.refunds.svc.cluster.local:8443/healthz
istioctl --context use1-prod-a proxy-config endpoints deploy/orders-svc -n orders \
  --cluster 'outbound|8443||refunds-api.refunds.svc.cluster.local'
istioctl --context use1-pci proxy-config listeners deploy/istio-eastwestgateway -n istio-system --port 15443
kubectl --context use1-pci -n refunds get authorizationpolicy,networkpolicy
```

**What earns the staff mark.** Separating name, endpoints, route and identity, and walking them in
order rather than jumping to the most familiar one.

### Q21. You are paged: error rate 4% in `use1-prod-a`. Walk me through your first ten minutes.

**Model answer.**

1. **Minute 0–1: scope.** Is it one cluster or all? (One.) Is it one service or many? Look at errors
   by destination service and response flag, per cluster. A single service suggests that service; many
   services with the same flag suggest shared infrastructure (DNS, a node, a gateway).
2. **Minute 1–2: what changed.** Deploys, configuration pushes, policy changes, mesh or CNI rollouts,
   node scale events — in this cluster in the last hour. Also check whether the same change reached the
   other clusters, and if not, why not.
3. **Minute 2–4: discriminating attribute.** Errors by zone, by node, by source workload, by request
   size, by latency shape. One zone points at per-zone resources; one node at that node's agents or
   conntrack; a fixed delay at a timer.
4. **Minute 4–8: the hop ladder** on one concrete failing flow. Find the first hop that is wrong; ask
   what the control plane told it and when.
5. **Minute 8–10: decide on mitigation.** Prefer actions that remove a trigger (roll back) or shed
   load. Before failing over to `use1-prod-b`, check it can absorb the load (83% immediately at peak)
   and that retries will not double it. Do not restart shared components everywhere.

Throughout: name the `--context` in every command, because acting on the wrong cluster mid-incident
is its own failure (`O-02`).

**Staff versus senior.** The staff answer checks capacity before moving traffic and asks whether the
other clusters are different.

---

## The patterns the best answers share

1. **They name the flow** — source workload and cluster, destination and cluster, port and protocol —
   before diagnosing anything.
2. **They ask for the discriminating attribute** — what the failures have in common that the successes
   do not.
3. **They walk hops in order** and stop at the first one that is wrong.
4. **They ask the control-plane question** — what was this hop told, and when — and expect convergence
   lag and stale state.
5. **They quantify per something** — per zone, per node, per interface, per cluster — never on average.
6. **They name the failure mode of their own fix** — locality that overloads a zone, scoping that drops
   a new dependency, failover that overloads the survivor.
7. **They ask whether every cluster is the same**, and treat one-cluster differences as findings.

---

## What to take away

1. **Lead with a method, not a tool.** Interviewers at staff level are testing whether you will find
   the failing hop systematically.
2. **Turn every claim into a number** — prefixes per zone, queries per lookup, megabytes per sidecar,
   requests per dying pod, capacity during failover.
3. **Separate name, route and identity** for every cross-cluster flow; each fails on its own.
4. **Treat retries and failover as load.** Both move or multiply traffic exactly when capacity is
   short.
5. **Know the Envoy response flags** — they tell you which side of a connection to look at.
6. **Say when not to build it.** One cluster, no mesh, no regulatory boundary is often the right
   answer.
7. **Practise the walk-throughs aloud**, writing the flow and the hop table first; the commands follow
   from the table.

Next: [19-golden-defaults-and-checklists.md](19-golden-defaults-and-checklists.md), which collects the
settings and checklists these answers recommend, with every value justified.
