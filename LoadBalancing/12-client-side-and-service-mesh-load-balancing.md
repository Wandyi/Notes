# Client-Side and Service-Mesh Load Balancing

Every load balancer so far has been a box in the middle: something the client connects to, which
then decides where the traffic goes. Inside a system of services that call each other, that box is
often unnecessary. Both ends of the call are code you deploy, so the caller itself can hold the list
of backends and pick one for each request. No extra hop, no extra machine to scale, no central point
of failure.

This doc covers that family of designs: a **service-discovery** system that tells callers which
backends exist, a **thick client** library that balances inside the caller's process (gRPC is the
main example), **look-aside** balancing where the client asks a separate service for advice, a
**sidecar mesh** that puts a proxy next to every caller (Envoy under Istio, Linkerd's proxy), the
newer **node-level and eBPF** designs, and the balancer built into every Kubernetes node —
`kube-proxy` and its replacements.

The central idea is that removing the box does not remove the two decisions from doc 00. It moves
them:

> **When the caller balances, eligibility becomes service discovery and placement becomes a library
> or a sidecar — so every balancing bug becomes a fleet-wide bug, copied into every caller, and
> every caller makes its decision with only its own view of the backends.**

The running example is Larkspur's `docs-api` calling `search-svc`: 120 callers, a backend fleet that
scales from 40 to 60 pods, and a long-lived gRPC connection that leaves the 20 new pods with none of
that traffic. This doc owns the **`M-`** scenarios. For the AWS-specific side of Kubernetes ingress —
the AWS Load Balancer Controller, target types and the pod termination race — see
[`../AWSLoadBalancingAutoscaling/10-load-balancing-on-eks-aws-load-balancer-controller.md`](../AWSLoadBalancingAutoscaling/10-load-balancing-on-eks-aws-load-balancer-controller.md).

---

## Why you might not want a box in the middle

Start with the call this doc keeps returning to. Doc 01 sized `search-svc` at **40 pods** serving
the public `/v1/search` traffic, 8,000 requests per second, 200 per pod. Suppose (introduced here)
that `docs-api` launches a "related documents" feature that calls `search-svc` over gRPC from inside
the cluster, adding **4,000 requests per second** at peak. Total demand on `search-svc` becomes
12,000 requests per second, and at 200 per pod the autoscaler wants 12,000 ÷ 200 = **60 pods**.

The 4,000 internal requests per second could go through an internal load balancer — another HAProxy
pool, or an internal ALB. Count what that costs:

- **An extra network hop** on every call, in both directions. Inside one data centre that is a
  fraction of a millisecond; across Availability Zones on AWS it is more, and often the hop crosses a
  zone twice (caller → balancer in another zone → backend in a third).
- **Another tier to size, monitor and keep available.** It needs its own redundancy (doc 10), its own
  health checks, and its own capacity for 4,000 requests per second and growing.
- **A second opinion about health.** The internal balancer's checks and Kubernetes' readiness probes
  can disagree about the same pod.

None of that buys anything the caller could not do itself, because the caller is code you control.
So the alternative is to give each caller the list of `search-svc` pods and let it choose. The
diagram shows the three shapes that take.

```mermaid
flowchart LR
    subgraph C["Central balancer"]
        A1["docs-api pod"] --> LB["internal LB"]
        LB --> S1["search-svc pods"]
    end
    subgraph T["Thick client"]
        A2["docs-api pod\ngRPC library picks"] --> S2["search-svc pods"]
        REG["discovery:\nDNS, registry,\nEndpointSlices"] -.->|"backend list"| A2
    end
    subgraph M["Sidecar mesh"]
        A3["docs-api"] --> P3["local proxy\n(Envoy, Linkerd)"]
        P3 --> S3["search-svc pods"]
        CP["control plane\n(xDS)"] -.->|"backend list,\npolicy"| P3
    end
```

In the middle shape the application library balances; in the right-hand shape a proxy running next
to the application does, so the application needs no balancing code. Either way, each `docs-api`
pod makes its own decisions with its own view. That has one consequence worth stating before any
details: **there are now 120 independent balancers**, not one — which is the situation doc 05 warns
breaks "least" algorithms (`B-03` in [doc 05](05-balancing-algorithms.md)) and which multiplies
health-check traffic (`M-08` below).

**If your internal calls are few, short, and over HTTP/1.1, and you already run a central balancer
that works, stop here.** The rest of this doc is about what you gain and what new failure modes you
take on when you remove it.

---

## Service discovery: where the eligible list comes from

A caller cannot balance across backends it does not know about. **Service discovery** is whatever
answers "which addresses currently serve `search-svc`?" — decision 1 from doc 00, eligibility,
moved out of the load balancer and into a shared system. There are three common forms.

**DNS.** The simplest: a name resolves to several `A` records, one per backend. In Kubernetes, a
**headless Service** (a Service with `clusterIP: None`) makes the cluster DNS return the IP address
of every *ready* pod behind it, instead of one virtual IP. DNS carries no health detail beyond
"listed or not", and it is cached — CoreDNS's Kubernetes plugin answers with a short TTL (5 seconds
by default), but clients may cache longer, as doc 11 showed at global scale.

**A registry.** A dedicated system such as Consul keeps a catalogue of service instances, runs or
receives health checks for each, and offers the list through an API (with blocking queries that
return as soon as the list changes) and through a DNS interface. A registry can carry more than
addresses — tags, zones, weights, metadata — and can push changes rather than waiting to be asked.

**Kubernetes EndpointSlices.** Inside a cluster the authoritative list is the **EndpointSlice**
objects for a Service: each slice lists up to 100 endpoints by default, with conditions for each —
`ready` (passing its readiness probe and not terminating), `serving` (passing readiness, even if
terminating), and `terminating`. Everything else in Kubernetes networking — `kube-proxy`, CoreDNS,
mesh control planes, the AWS Load Balancer Controller — watches EndpointSlices and translates them.

### How stale the list is, derived

Every form of discovery lags reality. The lag is a chain, and like failover time in doc 11 it is a
sum. For a `search-svc` pod that hangs (gray failure — the process is alive but not answering) in a
Kubernetes cluster, with a readiness probe every 5 seconds and a failure threshold of 3:

```
Readiness probe notices:      up to 3 × 5 s                          ≈ 15 s
EndpointSlice updated:        API server write and watch delivery     ≈ 1 s
Consumers react:
  kube-proxy rewrites rules   ≈ 1 s (batched)
  mesh control plane pushes   ≈ 1 s (EDS update to every sidecar)
  DNS-based gRPC client       CoreDNS TTL 5 s, then the client must re-resolve —
                              which many gRPC resolvers do only when a connection fails
                                                                     ─────────
Total for kube-proxy or mesh: ≈ 17 s
Total for a DNS-based client: ≈ 21 s at best, unbounded if it never re-resolves
```

At 200 requests per second per `search-svc` pod, 17 seconds of a dead pod still being eligible is
200 × 17 = **3,400 requests** sent to it. That is the same arithmetic as doc 01's 7,000 failed
requests for `docs-api`, and it has the same fix: **passive detection** in the caller. A mesh sidecar
or a gRPC client that ejects a backend after a few consecutive failures stops sending to it within
milliseconds of the first errors, long before discovery catches up (`H-08` in
[doc 07](07-health-checking-and-outlier-detection.md) covers ejecting too many). When discovery is
the only signal, a stale list is `M-02`.

---

## Thick clients: gRPC balancing inside the library

gRPC is the most common thick client, and its defaults are the most common source of surprise.

A gRPC **channel** is the client object representing "a connection to service X". Underneath, it
holds one or more **subchannels**, each an HTTP/2 connection to one backend address. Two pieces of
the library decide what happens:

- The **resolver** turns the target name into a list of addresses (the DNS resolver by default; xDS
  is another).
- The **load-balancing policy** decides which subchannels to open and which one each call uses.

Two policies are built in everywhere:

- **`pick_first`** — the default. It tries the resolved addresses in order and uses the **first one
  that connects** for every call on the channel. It is a connection policy, not a balancing policy.
- **`round_robin`** — opens a subchannel to **every** resolved address and sends successive calls to
  successive subchannels.

### Why `pick_first` sends everything to one backend

Suppose `docs-api` follows advice to "use a headless Service so gRPC can see every pod", but keeps
the default policy. Each `docs-api` pod resolves `search-svc-headless`, gets 60 addresses, and
connects to the first. What happens next depends on the address order each client sees:

```
If every client sees the same order (a resolver library that sorts addresses, or a DNS
server that does not shuffle):
  all 120 docs-api pods connect to the same first pod
  internal load on that one pod:      4,000 req/s
  against a per-pod rating of:        200 req/s            → 20× overload on one pod,
                                                              59 pods get no internal traffic

If each client sees a random order (shuffled answers):
  each of 120 clients lands on a random pod; per-client load 4,000 ÷ 120 ≈ 33 req/s
  mean clients per pod:               120 ÷ 60 = 2
  chance a given pod gets no client:  (59/60)^120 ≈ e^(−2) ≈ 13.5%
  pods with no internal traffic:      60 × 0.135 ≈ 8
  busiest pod:                        typically 5–6 clients ≈ 170–200 req/s of internal traffic,
                                       on top of its share of the public traffic
```

The first outcome is `M-01`. The second looks better and is still poor: placing 120 long-lived
clients onto 60 backends at random leaves some idle and some with nearly three times the average.
Some resolver libraries sort addresses (the longest-matching-prefix rule of RFC 6724), which can turn
a shuffled DNS answer back into the same order on every client — so do not rely on shuffling.

### The fix: `round_robin` over the full list, and a way to learn about new pods

Switching the policy is one line of service configuration. In Go:

```go
conn, err := grpc.NewClient(
    // headless Service: DNS returns every ready pod, not a single ClusterIP
    "dns:///search-svc-headless.search.svc.cluster.local:9090",
    grpc.WithDefaultServiceConfig(`{"loadBalancingConfig": [{"round_robin": {}}]}`),
    grpc.WithTransportCredentials(creds),
)
```

Now each `docs-api` channel holds 60 subchannels and spreads calls evenly: 4,000 ÷ 60 ≈ 67 internal
requests per second on every pod. Two details decide whether this keeps working:

- ⚠️ **It must be a headless Service.** Against a normal `ClusterIP` Service, DNS returns one virtual
  address, so `round_robin` has exactly one subchannel — one connection — and `kube-proxy` places
  that connection on one pod. `round_robin` over a ClusterIP behaves exactly like `pick_first`.
- ⚠️ **The client must learn about new pods.** gRPC's DNS resolver in most implementations does not
  poll; it re-resolves when a subchannel fails or a connection is closed. When `search-svc` scales
  from 40 to 60, a client that resolved when there were 40 keeps using 40 until something closes a
  connection. The standard fix is on the server: set a **maximum connection age**, so each server
  sends a graceful close (an HTTP/2 `GOAWAY`) after a few minutes and clients re-resolve.

```go
// search-svc server: end every connection after ~5 minutes, let in-flight calls finish
grpc.NewServer(grpc.KeepaliveParams(keepalive.ServerParameters{
    MaxConnectionAge:      5 * time.Minute,
    MaxConnectionAgeGrace: 30 * time.Second,
}))
```

The cost of `round_robin` is connections: 120 clients × 60 servers = **7,200** HTTP/2 connections,
each with keep-alive pings. At this size that is fine. At thousands of callers and hundreds of
backends it is not, and clients use **subsetting** — each client connects to a deterministic subset
of backends, chosen so that every backend is in roughly the same number of subsets.

---

## Look-aside balancing and xDS

A thick client knows only what it sees: its own requests, its own latencies. **Look-aside**
balancing adds a separate service that knows more — load reports from every backend — and that each
client consults for which backends to use and in what proportions. The client still sends requests
directly to backends; the look-aside service is advice, not a hop.

gRPC's original look-aside protocol, `grpclb`, is deprecated. Its successor is **xDS**, the family of
APIs Envoy introduced and that gRPC now speaks natively:

- **LDS** (listeners) and **RDS** (routes) — what to accept and how to route it.
- **CDS** (clusters) — the pools of backends and their policies: balancing algorithm, timeouts,
  outlier detection, circuit breakers.
- **EDS** (endpoints) — the backend addresses in each cluster, with weights, zones and health.

An **xDS control plane** — Istio's `istiod`, a Consul server, or a custom one — watches the service
registry (EndpointSlices in Kubernetes) and **pushes** updates to every client that subscribed. A gRPC
client using an `xds:///search-svc` target gets the endpoint list pushed within about a second of an
EndpointSlice change, with no DNS caching and no need to wait for a connection to close. This is
called **proxyless** mesh: mesh-style central configuration with no sidecar.

Backends can also report their own load. gRPC's **ORCA** (Open Request Cost Aggregation) lets a
server attach utilisation to responses or send it out of band, and the `weighted_round_robin` policy
uses those reports to send less traffic to busier backends. This fixes the problem that `round_robin`
treats a pod on a slow node the same as a pod on a fast one (`B-08` in
[doc 05](05-balancing-algorithms.md)).

The price of xDS is a dependency: every client now depends on the control plane for its view of the
world. What happens when that control plane is unavailable is `M-06`.

---

## Sidecar meshes: a proxy next to every caller

A **service mesh** moves balancing out of the application entirely. Each pod gets a **sidecar** — a
proxy container in the same pod — and the pod's outbound traffic is redirected through it (Istio uses
iptables rules installed at pod start to capture traffic transparently). The application connects to
`search-svc` as if to one address; the sidecar terminates that connection, chooses a backend per
request, and sends the request over its own pooled connection — doc 04's layer-7 proxy, running in
every pod.

```mermaid
sequenceDiagram
    participant App as docs-api container
    participant SC as Envoy sidecar (same pod)
    participant CP as istiod (xDS)
    participant S as search-svc pod 47
    CP-->>SC: EDS push — 60 search-svc endpoints
    App->>SC: gRPC call to search-svc (captured by iptables)
    SC->>SC: pick endpoint (least request), check outlier state
    SC->>S: same call on pooled mTLS connection
    S-->>SC: response
    SC-->>App: response
    Note over SC: per-request choice — one app connection fans out across all 60 pods
```

Because the sidecar balances per request, the application's single long-lived connection to its
local sidecar no longer matters: the sidecar spreads its calls across all 60 pods, and EDS pushes tell
it about new pods within about a second. A mesh solves both `M-01` and `M-03` without changing the
application.

The two widely used meshes balance differently:

- **Envoy (Istio, and Envoy-based meshes)** supports round robin, least request (power of two choices
  on outstanding requests), ring hash, Maglev and random. Plain Envoy defaults to round robin; Istio
  has defaulted to least request since around its 1.14 release — check your version's
  `DestinationRule` documentation. It adds **outlier detection** (eject an endpoint after consecutive
  `5xx` or gateway errors), retries, timeouts and circuit breakers, configured centrally.
- **Linkerd** balances every request with **power of two choices over an exponentially weighted
  moving average (EWMA) of latency**: it picks two endpoints at random and sends to the one whose
  recent latency, weighted toward the most recent responses, is lower. That is doc 05's latency-aware
  balancing, and it handles heavy-tailed backends like `render-svc` well without configuration.

What a sidecar mesh costs:

```
Per-pod overhead (illustrative; measure your own):
  sidecar memory, tens of MB per pod × pods in the mesh
  sidecar CPU, roughly proportional to request rate
  added latency, two extra proxy traversals per call (caller's sidecar, callee's sidecar),
  commonly on the order of a millisecond in total at the median
```

And a lifecycle problem: the sidecar is a second container whose start and stop must be ordered
relative to the application (`M-05`).

### Node-level and eBPF designs

Two newer designs reduce the per-pod cost.

**Ambient mode** (Istio's sidecar-less mode, generally available since Istio 1.24) splits the
proxy's job in two. A per-node component called **ztunnel** handles layer-4 work for every pod on the
node — mTLS, identity, connection-level policy — and optional **waypoint** proxies, deployed per
namespace or per service, handle layer-7 work such as per-request balancing, retries and routing. You
pay for layer-7 proxies only where you need them. ⚠️ Without a waypoint, traffic is balanced per
connection, not per request — so long-lived gRPC connections are pinned exactly as `M-03` describes.

**eBPF-based networking** (Cilium is the common example) replaces iptables-based forwarding with small
programs loaded into the Linux kernel. Its relevance here is in the next section: it can replace
`kube-proxy` entirely.

---

## Kubernetes Services: the balancer built into every node

The balancer most teams use without noticing is the Kubernetes **Service**. A `ClusterIP` Service
gets a virtual IP address that belongs to no machine. When a pod connects to it, the node the pod runs
on rewrites the destination to one of the Service's ready endpoints. The component that programs that
rewrite is **`kube-proxy`**, running on every node, and it has several modes.

### iptables mode: a random choice per connection

In the long-standing default mode, `kube-proxy` writes iptables rules. For a Service with three
endpoints, the chain looks like this:

```
# KUBE-SVC chain for search-svc: choose an endpoint for each NEW connection
-A KUBE-SVC-SRCH -m statistic --mode random --probability 0.33333333349 -j KUBE-SEP-A
-A KUBE-SVC-SRCH -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-B
-A KUBE-SVC-SRCH -j KUBE-SEP-C
# each KUBE-SEP chain rewrites the destination to one pod
-A KUBE-SEP-A -p tcp -j DNAT --to-destination 10.42.1.17:9090
```

Read the probabilities in order: the first rule takes 1/3 of connections; of the remaining 2/3, the
second takes half (another 1/3); the last takes everything left (the final 1/3). For *n* endpoints
the probabilities are 1/n, 1/(n−1), …, 1. The result is a uniform random choice — but only on a
connection's **first packet**. After that, the kernel's connection tracking (conntrack, doc 02)
remembers the rewrite and applies it to every later packet of that connection. So iptables mode
balances **connections, at random**, with no knowledge of load, and it never moves an existing
connection. Rule count also grows with services × endpoints, and large clusters see slow rule
updates.

### IPVS mode: real algorithms, still per connection

IPVS is the Linux kernel's layer-4 load balancer (doc 03). In IPVS mode `kube-proxy` programs IPVS
virtual servers instead of iptables chains, which scales better with many services and offers real
algorithms — round robin, least connections, source hashing and others. It still balances
connections, not requests. ⚠️ Upstream Kubernetes has been steering users away from IPVS mode toward
nftables; check your version's release notes for its status before adopting it.

### nftables mode

The nftables mode replaces iptables rules with the newer nftables framework, mainly to fix update
performance in large clusters. It was beta in Kubernetes 1.31 and became generally available in 1.33;
the default mode remained iptables at that point, so check what your distribution configures. The
balancing behaviour is the same as iptables mode: a random choice per connection.

### eBPF replacements

Cilium can run without `kube-proxy`, doing service translation in eBPF programs. Two properties
matter for balancing. With **socket-level load balancing**, the translation happens when the
application calls `connect()`, so the application's socket is connected straight to the pod's
address and no per-packet rewrite is needed. And Cilium can use **Maglev** consistent hashing for
service backends (doc 06), so that nodes agree on a flow's backend without shared state. It is still
a connection-level choice.

### Prefer the same zone: topology-aware routing

All modes above choose among all endpoints in the cluster, so on AWS about two-thirds of calls cross
an Availability Zone when pods are spread across three. The Service field `trafficDistribution:
PreferClose` (generally available in Kubernetes 1.33 — check your version) asks the proxy to prefer
endpoints in the caller's zone. The trade-off: a zone with few endpoints and many callers gets
overloaded unless you keep pods spread evenly per zone.

### Why the 20 new `search-svc` pods get none of `docs-api`'s traffic

Now put the pieces together for the scenario from the start of this doc, before any mesh or
`round_robin` fix. `docs-api` uses a gRPC channel to the `search-svc` ClusterIP, one HTTP/2
connection per `docs-api` pod. The feature was rolled out — so all 120 `docs-api` pods restarted and
connected — while `search-svc` had 40 pods. Then the autoscaler added 20.

```
Connections from docs-api:           120 (one per pod), placed at random by kube-proxy
  on the original 40 pods:           120 ÷ 40 = 3 per pod on average
  on the 20 new pods:                0 — no new connections are being opened
Internal load per connection:        4,000 ÷ 120 ≈ 33 req/s

Per-pod load after scale-out:
  public traffic (per request, via the ALB or HAProxy):   8,000 ÷ 60 ≈ 133 req/s on every pod
  internal traffic on each original pod:                  4,000 ÷ 40 = 100 req/s
  original 40 pods:                   133 + 100 = 233 req/s   (117% of the 200 rating)
  new 20 pods:                        133 +   0 = 133 req/s   (67% of the rating)

What the autoscaler sees:
  fleet average:  (40 × 233 + 20 × 133) ÷ 60  = (9,333 + 2,667) ÷ 60 = 200 req/s per pod
                                                → exactly on target, so it adds nothing more
```

That last line is the trap. The autoscaler balances the *average*, and the average is perfect, while
two-thirds of the fleet runs 17% over its rating. Doc 00's warning — ask about the busiest backend,
not the average — applies to autoscalers too. This is `M-03`, and it is the in-cluster version of
`C-02` in [doc 08](08-connections-timeouts-keepalive-and-draining.md).

It is worse than the average for the original 40, because three connections per pod is itself an
average of a random placement:

```
120 connections placed at random on 40 pods (roughly Poisson with mean 3):
  chance a pod gets 7 or more connections   ≈ 3.4% → about 1 of the 40 pods
  that pod's internal load                   7 × 33 ≈ 233 req/s
  its total                                  133 + 233 ≈ 366 req/s → 1.8× its rating
```

And even forcing every connection to reconnect does not fully fix it, because re-placing 120
connections at random onto 60 pods still leaves about eight pods idle and a few with five or six
connections — the same arithmetic as the `pick_first` case above. **Connection-level balancing with
few connections is uneven by construction.** The fixes, in order of preference:

1. **Balance per request**: a mesh sidecar or waypoint, or gRPC `round_robin` over a headless Service.
2. **Cap connection age** on `search-svc` (five minutes is a common choice) so that whatever balances
   connections gets to re-place them continuously, and clients re-resolve.
3. **Open more connections per client**, which makes random placement more even — at the cost of
   more connections.

---

## externalTrafficPolicy: Cluster versus Local

Traffic entering the cluster from outside — from a hardware load balancer, an NLB, or HAProxy —
through a `NodePort` or `LoadBalancer` Service arrives at *some node* first. The Service's
`externalTrafficPolicy` decides what that node does next.

Suppose (for illustration) that Larkspur's `dc-east` HAProxy tier reached `docs-api` through a
NodePort Service on 30 Kubernetes nodes, rather than directly at pod IPs.

```mermaid
flowchart LR
    subgraph CL["externalTrafficPolicy: Cluster"]
        H1["HAProxy"] --> N1["node 1\nno docs-api pod"]
        N1 -->|"SNAT to node IP,\nforward to any pod"| P1["docs-api pod\non node 7"]
    end
    subgraph LO["externalTrafficPolicy: Local"]
        H2["HAProxy"] --> N2["node 2\n2 docs-api pods"]
        H2 --> N3["node 3\n6 docs-api pods"]
        N2 --> P2["local pods only,\nclient IP preserved"]
        N3 --> P3["local pods only"]
    end
```

**`Cluster`** (the default): any node accepts the traffic and forwards it to any ready pod in the
cluster, possibly on another node. To make the reply come back through the same node, the node
rewrites the *source* address to its own (**SNAT**), so the pod sees the node's IP instead of the
client's. Costs: a second hop for most connections, cross-zone traffic on AWS, and the loss of the
client address at layer 4 (HTTP proxies still carry it in `X-Forwarded-For`).

**`Local`**: a node forwards only to pods on itself, and does not SNAT, so the pod sees the real
client address. Nodes with no local pod fail a dedicated health-check port (`healthCheckNodePort`),
so the external balancer stops sending to them. The cost is imbalance, because the external balancer
spreads traffic per **node**, not per pod:

```
docs-api at peak:                    42,000 req/s across 30 nodes, Local policy
Per node (external LB spreads evenly):   42,000 ÷ 30 = 1,400 req/s
Node with 6 docs-api pods:           1,400 ÷ 6 ≈ 233 req/s per pod   (67% of 350)
Node with 2 docs-api pods:           1,400 ÷ 2 = 700 req/s per pod   (2× the 350 rating)
```

The pods on lightly populated nodes take three times the load of pods on crowded ones. That is
`M-04`. The fixes are to keep pods spread evenly across nodes (topology spread constraints), to give
the external balancer per-node weights proportional to local pod count, or — best — to skip the node
layer and send directly to pod IPs, which is what `ip` target mode does on AWS (see the AWS
collection's doc 10).

---

## Sidecar lifecycle: starting and stopping in the right order

A sidecar adds a second container to every pod, and Kubernetes historically started and stopped all
of a pod's containers with no ordering between them. Two failures follow:

- **At start**, the application starts before its proxy is ready. Its first outbound calls — often
  fetching configuration or warming a cache — fail, because traffic is captured into a proxy that is
  not listening yet. The pod crash-loops or comes up half-initialised.
- **At stop**, both containers receive `SIGTERM` together. If the proxy exits first, the application's
  in-flight requests and its final calls (flushing a buffer, deregistering) fail. On every rollout of
  `docs-api`, a burst of errors appears in the calls it was making as it shut down.

Kubernetes now has **native sidecar containers** (generally available in Kubernetes 1.33): an init
container with `restartPolicy: Always` starts before the regular containers, keeps running alongside
them, and is stopped only *after* they have exited.

```yaml
spec:
  initContainers:
    - name: proxy
      image: envoyproxy/envoy:v1.34-latest   # illustrative tag
      restartPolicy: Always                  # native sidecar: starts first, stops last
      startupProbe:                          # app containers wait until this passes
        httpGet: { path: /ready, port: 15021 }
  containers:
    - name: docs-api
      image: larkspur/docs-api:2026.11.3
```

Recent mesh releases can inject their proxy this way; check whether yours does by default. Without
native sidecars, the workarounds are mesh-specific (Istio's option to hold the application until the
proxy has started, and a drain duration for the proxy at shutdown). This is `M-05`.

---

## When the control plane goes away

In a mesh or xDS setup, the control plane is the source of every client's backend list and policy.
When it is unavailable, the data plane does not stop — but it freezes.

- **Existing proxies keep their last configuration.** Envoy and gRPC xDS clients continue routing with
  the endpoints and policies they last received. Traffic keeps flowing.
- **Changes stop arriving.** Pods that are added are not learned; pods that are removed are not
  forgotten. If `search-svc` rolls out a new version during a 40-minute `istiod` outage, every sidecar
  keeps sending to the *old* pod IPs, which no longer exist. Outlier detection ejects them as
  connections fail — and with too many ejected, the sidecar's panic threshold may send traffic to all
  of them anyway (`H-08`).
- **New proxies cannot start properly.** A new pod's sidecar has no configuration and, in Istio, no
  workload certificate, so new pods do not become ready. Autoscaling stops working at exactly the
  moment load may be rising.
- **Certificates expire.** Mesh workload certificates are short-lived — Istio's default lifetime is 24
  hours — and are renewed by the control plane. An outage longer than the remaining lifetime breaks
  mTLS between pods.

This is `M-06`. The design response is to run the control plane redundantly, across zones, sized for
the push storm after it recovers (every proxy reconnects and requests full state at once), and to know
what your proxies do with stale configuration before you need to.

---

## UDP, conntrack and DNS

Connection tracking gives a TCP connection a clear lifetime: a handshake to start, a close to end.
UDP has neither. Conntrack keeps a UDP "connection" entry for as long as packets keep matching it,
and expires it after a timeout of seconds to a couple of minutes (on recent Linux kernels, on the
order of 30 seconds for one-way flows and 120 seconds for flows that have seen replies — check
`net.netfilter.nf_conntrack_udp_timeout` and `nf_conntrack_udp_timeout_stream` on your nodes).

The case that causes outages is cluster DNS. Pods send DNS queries over UDP to the `kube-dns` ClusterIP, and
the node's conntrack records which CoreDNS pod that flow was rewritten to. When that CoreDNS pod is
replaced, `kube-proxy` tries to delete the matching conntrack entries — but if an entry survives (a
race, a bug, or a client that keeps reusing the same source port so the entry never idles out), the
client's queries keep going to an IP address with no pod behind it. The client sees DNS timeouts —
commonly five seconds per attempt before the resolver retries — and every outbound call from that pod
becomes five seconds slower. That is `M-07`.

The robust mitigations are to run a **node-local DNS cache** (so pods query a local address and only
the cache talks to CoreDNS), to make the cache use TCP to CoreDNS, and to keep CoreDNS replicas stable
rather than churning them.

---

## Choosing: a central load balancer, a smarter client, or a mesh

None of these designs is best everywhere. The deciding questions are who controls the client, what
the unit of work is, and how much operational weight you can carry.

```mermaid
flowchart TD
    Q1{"Do you control\nthe client code?"} -->|"no: browsers,\npartners, agents"| CLB["Central load balancer\n(docs 03, 04, 13-15)"]
    Q1 -->|yes| Q2{"Long-lived connections\nor HTTP/2 / gRPC?"}
    Q2 -->|"no: short HTTP/1.1"| KS["Kubernetes Service\nor DNS is enough"]
    Q2 -->|yes| Q3{"Many languages, or need\nmTLS, retries, policy\nconfigured centrally?"}
    Q3 -->|"no: one or two\nlanguages"| TC["Thick client:\ngRPC round_robin,\nheadless Service,\nmax connection age"]
    Q3 -->|yes| Q4{"Can you run and\nupgrade a mesh?"}
    Q4 -->|yes| MESH["Sidecar or ambient mesh\nwith L7 waypoints"]
    Q4 -->|no| CLB2["Internal L7 load balancer\n(central, per-request)"]
```

Larkspur's own paths show that the answer is per call, not per company:

| Path | Choice | Why |
|---|---|---|
| Browsers, integrations → API | central: HAProxy, then `lk-api-alb` | clients are not Larkspur's code |
| Sync agents → `sync-gw` | central L4: L4 tier, then `lk-sync-nlb` | fixed IPs, four-hour connections |
| `docs-api` → `search-svc` | gRPC `round_robin` over a headless Service, max connection age 5 min | long-lived gRPC, one language |
| `preview-svc` → `preview-cache` | client-side consistent hashing | the key decides the node (doc 06) |
| `preview-svc`, `docs-api` → `render-svc` | central: `lk-render-int-alb`, least outstanding requests | heavy-tailed service times; a central view of outstanding requests beats many independent "least" choosers (`B-03`) |

The last row is the useful counterexample. Client-side balancing gives up the one thing a central
balancer has: a single view of every outstanding request. For a fleet like `render-svc`, where one
render can take a hundred times longer than another, that global view is worth the extra hop.

---

## The client-side, mesh and Kubernetes failure catalogue

### M-01 · gRPC `pick_first` sends everything to one backend

**What you see.** One `search-svc` pod at very high CPU and latency while the others idle, or a
handful of pods hot and many cold. Request rate per pod is wildly uneven; restarting the hot pod moves
the problem to another pod rather than fixing it.

**Mechanism.** gRPC's default policy uses the first address that connects for every call. With a
deterministic address order, all 120 `docs-api` clients pick the same pod — 4,000 req/s on a pod
rated for 200. With shuffled order, random placement leaves about 8 of 60 pods with no clients. The
same happens with `round_robin` against a ClusterIP, which offers only one address.

**Confirm it.** Count established connections per server pod and compare with request rate per pod:

```bash
kubectl -n search exec search-svc-6d9f-k2x7p -- ss -Htn state established '( sport = :9090 )' | wc -l
```

Then check the client's service config and target: a `dns:///` target to a non-headless Service, or no
`loadBalancingConfig`, confirms it.

**Recover.** Restart the client pods gradually (a few at a time) to re-place connections — a temporary
measure. Scale the hot pod's capacity only if restarts are not possible.

**Prevent.** Use `round_robin` (or a weighted policy) over a headless Service, or an xDS target, or a
mesh. Add a maximum connection age on servers so clients re-resolve. Cost: one connection per client
per backend, which needs subsetting at large scale.

### M-02 · Stale discovery endpoints

**What you see.** Errors such as `connection refused` or timeouts to addresses that no longer belong to
any pod, usually just after a rollout or a scale-in, from some callers and not others.

**Mechanism.** The caller's backend list lags reality. The chain — readiness probe, EndpointSlice
update, consumer reaction, DNS TTL, client re-resolution — adds up to about 17 seconds for kube-proxy
or a mesh and is unbounded for a DNS-based client that re-resolves only on failure. Registries with
long cache intervals or clients that cache DNS indefinitely make it worse. Each stale second costs
about 200 requests per dead `search-svc` pod.

**Confirm it.** Compare the failing destination IPs from caller logs with the current EndpointSlices:

```bash
kubectl -n search get endpointslices -l kubernetes.io/service-name=search-svc \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} {.conditions.ready}{"\n"}{end}'
```

An address in the caller's errors but absent from the slices is stale discovery.

**Recover.** Restart or force re-resolution on the affected callers.

**Prevent.** Passive outlier detection in every caller so a dead backend is ejected within a few
failed requests; push-based discovery (xDS, registry watches) instead of polled DNS; re-resolve on
connection failure; graceful shutdown on servers that keeps serving until discovery has caught up
(doc 08's draining). Cost: library or mesh configuration in every caller.

### M-03 · kube-proxy plus long-lived connections stay unbalanced after scale-out

**What you see.** After `search-svc` scales from 40 to 60 pods, the original 40 run hotter than
before the scale-out was supposed to fix, the new 20 run cool, and the autoscaler reports the fleet on
target and adds nothing.

**Mechanism.** kube-proxy (any mode) and ambient mode without a waypoint balance per connection, and
only when a connection opens. `docs-api`'s 120 long-lived gRPC connections were placed on the
original 40 pods, so the new 20 get none of the internal 4,000 req/s: 233 req/s on each original pod
(117% of rating) against 133 on each new one, with the fleet average at exactly 200. Random placement
puts one original pod near 1.8× its rating.

**Confirm it.** Per-pod request rate or established connection count plotted against pod age — load
correlating with age is the signature.

**Recover.** Roll the client deployment slowly to re-place connections; this helps but leaves
random-placement unevenness.

**Prevent.** Balance per request (mesh, waypoint, or gRPC `round_robin` over a headless Service), cap
connection age on servers, and autoscale on the busiest pods' saturation as well as the average.
Cost: reconnection churn from the age cap, mesh or client changes.

### M-04 · externalTrafficPolicy: Cluster hides clients and adds a hop; Local unbalances pods

**What you see.** With `Cluster`: backends log node IPs instead of client IPs, IP-based allowlists or
rate limits misfire, latency and cross-zone transfer are higher than expected. With `Local`: some pods
run at twice their rating while others idle, and the hot pods are the ones on nodes with few replicas.

**Mechanism.** `Cluster` forwards from any node to any pod and SNATs so replies return through the
same node. `Local` forwards only to local pods and preserves the client IP, but the external balancer
spreads per node — 1,400 req/s per node means 700 per pod on a two-pod node and 233 on a six-pod node.

**Confirm it.** `kubectl get svc docs-api -o jsonpath='{.spec.externalTrafficPolicy}'`, then per-pod
request rate grouped by node and by pods-per-node.

**Recover.** For `Local` imbalance, reschedule pods to even out pods-per-node; for `Cluster`, read
client IP from `X-Forwarded-For` or PROXY protocol at layer 7.

**Prevent.** Send external traffic straight to pod IPs where possible (`ip` targets on AWS). Otherwise
use `Local` with topology spread constraints, or per-node weights in the external balancer. Cost: tighter
scheduling constraints, or integration work in the balancer.

### M-05 · Sidecar start and stop ordering breaks calls at deploy time

**What you see.** New pods fail their first outbound calls and crash-loop or start without cached
configuration; during every rollout, a burst of errors on calls made by terminating pods. The errors
mention connection refused to `127.0.0.1` or upstream resets from the local proxy.

**Mechanism.** The application and the proxy start and stop without ordering. The application calls
out before the proxy listens; at shutdown the proxy exits before the application has finished its
in-flight and final calls.

**Confirm it.** Compare container start timestamps and proxy readiness in pod events; check proxy logs
for shutdown before the application's last request.

**Recover.** Add a startup wait for proxy readiness in the application entrypoint, and a drain delay
for the proxy, as a stopgap.

**Prevent.** Native sidecar containers (`restartPolicy: Always` init containers, generally available in
Kubernetes 1.33) or the mesh's equivalent setting. Cost: a cluster and mesh version that supports it.

### M-06 · xDS control-plane outage leaves proxies on stale configuration

**What you see.** The mesh control plane is down; traffic mostly flows, but errors to recently changed
services rise, new pods do not become ready, autoscaling appears stuck, and — if the outage lasts
long enough — mTLS handshakes start failing with certificate errors.

**Mechanism.** Proxies keep their last-known configuration and endpoints. Changes stop arriving, so
removed pods stay in every proxy's list and new pods are unknown; new sidecars get no configuration or
certificate; workload certificates (24 hours by default in Istio) eventually expire.

**Confirm it.** Control-plane pod health and logs; proxy sync status (for Istio, `istioctl
proxy-status` shows proxies whose configuration is stale or not synced); compare a proxy's endpoint
list for a service with the current EndpointSlices.

**Recover.** Restore the control plane first. ⚠️ Expect a push storm when it returns — every proxy
reconnects and requests full state — so scale the control plane up before it recovers fully, and do
not restart all workloads at once to "refresh" them.

**Prevent.** Run the control plane with replicas across zones, size it for the reconnect storm, alert
on proxy staleness, and practise a control-plane outage in a game day. Cost: control-plane capacity
that idles most of the time.

### M-07 · Stale conntrack for UDP DNS after pod replacement

**What you see.** Some pods see DNS lookups taking about five seconds or timing out, intermittently,
after CoreDNS pods are rescheduled. Other pods on the same node may be fine. Every outbound call from
an affected pod is slow.

**Mechanism.** UDP has no close. A conntrack entry for a DNS flow can outlive the CoreDNS pod it points
to — when cleanup races, or when a client keeps reusing a source port so the entry never idles out —
and the client's queries go to an address with no pod.

**Confirm it.** On the node, list UDP conntrack entries for the DNS ClusterIP and check whether their
reply addresses match current CoreDNS pod IPs:

```bash
conntrack -L -p udp --orig-dst 10.96.0.10 2>/dev/null | head
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
```

**Recover.** Delete the stale entries (`conntrack -D -p udp --orig-dst 10.96.0.10`) on affected nodes.

**Prevent.** Node-local DNS cache, TCP from the cache to CoreDNS, and stable CoreDNS replicas. Cost: a
DaemonSet on every node.

### M-08 · N clients × health checks overload the backends

**What you see.** A backend fleet's request rate is far higher than real traffic explains; much of it
is health-check paths. Backend CPU rises when the *caller* fleet scales out, not when users increase.
If the check is deep, the backends' dependency sees the load too.

**Mechanism.** With client-side or sidecar active health checking, every caller checks every backend.
Suppose (introduced here) about 250 meshed caller pods each actively check `auth-svc`'s 20 pods every
2 seconds:

```
Total checks:              250 callers × 20 backends ÷ 2 s   = 2,500 checks/s
Per auth-svc pod:          250 ÷ 2                           = 125 checks/s
auth-svc pod rating:       4,000 req/s ÷ 20 pods             = 200 req/s (introduced here)
Share of a pod's capacity: 125 ÷ 200                         ≈ 62%
```

Doc 07's `H-06` is the same problem caused by many load-balancer nodes; here every caller is a load
balancer.

**Confirm it.** Backend access logs grouped by path — health-check paths dominating request counts —
and the number of distinct callers checking each pod.

**Recover.** Lengthen check intervals or disable active checks from callers immediately; rely on
Kubernetes readiness and passive outlier detection meanwhile.

**Prevent.** Do not run active checks from every caller. Let one system (Kubernetes readiness, feeding
discovery) decide eligibility centrally, and let callers use passive outlier detection on real traffic,
which costs nothing extra. If you need active checks, have them performed by the control plane or a
small set of checkers, and keep the check shallow. Istio, for example, does not configure active
checks from sidecars by default for this reason.

---

## What to take away

1. **Removing the box in the middle moves the two decisions, it does not remove them.** Eligibility
   becomes service discovery; placement becomes a library or a sidecar — in every caller.
2. **Discovery is always stale by a derivable amount** — about 17 seconds through readiness probes and
   EndpointSlices — so every caller needs passive outlier detection to stop sending to a dead backend
   in milliseconds rather than seconds.
3. **gRPC's default `pick_first` is a connection policy, not a balancing policy.** Use `round_robin` or a
   weighted policy over a headless Service; against a ClusterIP, every policy sees one address.
4. **gRPC clients learn about new pods only when they re-resolve,** which most do only when a connection
   closes. A server-side maximum connection age makes them re-resolve.
5. **kube-proxy in every mode balances connections at random, once.** With 120 long-lived connections,
   scaling `search-svc` from 40 to 60 gives the new pods none of `docs-api`'s traffic, puts the original
   pods at 117% of rating, and leaves the autoscaler satisfied because the average is exactly on target.
6. **Connection-level balancing with few connections is uneven by construction.** Random placement of
   120 connections on 60 pods leaves about 8 idle; only per-request balancing fixes it.
7. **A sidecar mesh solves per-request balancing without code changes,** and adds per-pod cost, lifecycle
   ordering problems (solved by native sidecars) and a control plane whose outage freezes every proxy.
8. **Ambient mode without a waypoint, and eBPF service translation, are still connection-level.** Know
   which layer your mesh balances at.
9. **`externalTrafficPolicy: Local` preserves client IPs and unbalances pods** by pods-per-node;
   `Cluster` balances pods and costs a hop, SNAT and cross-zone traffic. Sending straight to pod IPs avoids
   both.
10. **Active health checks from every caller scale as callers × backends** — 62% of an `auth-svc` pod's
    capacity in the example. Decide eligibility centrally and detect failures passively.
11. **Choose per call path.** Central balancers for clients you do not control and for fleets that need a
    global view of outstanding requests (`render-svc`); thick clients or a mesh for long-lived internal
    gRPC.

Next: [13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md),
which maps everything so far onto AWS's load balancers and shows what each one is built from.
