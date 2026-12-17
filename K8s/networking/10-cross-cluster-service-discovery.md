# Cross-Cluster Service Discovery

Inside one cluster, discovery is something you never think about. A Service exists, CoreDNS
answers its name, the EndpointSlice controller lists its ready pods, and every proxy and every
node learns about changes within a second or two. Across clusters, none of that happens by itself.
`checkout-svc` in `euw1-prod-a` calls `payments-api.payments.svc.cluster.local`, and there is no
Service with that name in `euw1-prod-a` at all. Something has to make that name resolve, something
has to tell the caller's sidecar which endpoints exist in `use1-pci`, and something has to say how to
reach them across overlapping address ranges.

This doc follows that machinery in Copperline's mesh: how each istiod learns about other clusters,
how endpoints from four clusters are merged into one service, how remote endpoints are replaced by
gateway addresses, how DNS proxying makes names resolve where no Service exists, how the
Multi-Cluster Services API does the same job in a standard way, what the picture looks like when a
cluster is stale, unreachable or deleted, and how much load discovery puts on every cluster. It ends
with the discovery failure catalogue, `G-01` to `G-06`.

---

## Three questions every cross-cluster call answers before a byte moves

When `checkout-svc` in `euw1-prod-a` sends its authorization request to `payments-api`, three
separate mechanisms each answer one question, in this order:

1. **Does the name resolve here?** The application's resolver must turn
   `payments-api.payments.svc.cluster.local` into an address. CoreDNS in `euw1-prod-a` has never
   heard of it. At Copperline the answer comes from the sidecar's **DNS proxy** (this doc).
2. **Does the local proxy know endpoints for it, and where are they?** The caller's Envoy must have
   an Envoy cluster for `payments-api` with endpoints in it. Those endpoints live in `use1-pci`; the
   information comes from **`euw1-prod-a`'s istiod watching `use1-pci`'s API server** (this doc).
3. **How does the packet reach them?** The endpoint Envoy is given is not a pod address — those
   overlap — but the address of `use1-pci`'s **east-west gateway**. The network path to it is doc
   11's subject.

Each question has its own control plane, its own failure modes and its own commands. When a
cross-cluster call fails, the first step is to find out which of the three questions got the wrong
answer. A name that does not resolve (`G-02`), a sidecar with no endpoints or the wrong endpoints
(`G-01`, `G-03`, `G-06`), and a path that does not deliver (doc 11) look identical to the
application: the call fails.

---

## How istiod learns about other clusters

### Remote secrets

In a multi-primary mesh (doc 09), each cluster's istiod watches every other cluster's Kubernetes API
server. It finds out which clusters to watch, and how to authenticate to them, from **remote
secrets**: Secrets in the `istio-system` namespace, labelled `istio/multiCluster: "true"`, each
containing a kubeconfig for one remote cluster.

You create one with `istioctl`, by reading credentials from the remote cluster and applying them to
the local one:

```bash
# give use1-prod-a's istiod read access to use1-pci
istioctl --context use1-pci create-remote-secret --name use1-pci \
  | kubectl --context use1-prod-a apply -f -
```

The kubeconfig inside authenticates as a service account in the remote cluster
(`istio-reader-service-account` in `istio-system`) that has read-only access to Services,
EndpointSlices, Pods, Nodes and Namespaces. The `--name` becomes the **cluster ID** that istiod
attaches to everything it learns from that cluster. It must match the cluster ID the remote cluster
uses for itself (set at installation as `values.global.multiCluster.clusterName`), or the mesh will
treat the same cluster as two.

Copperline has twelve remote secrets — each of the four istiods holds three (doc 09's N × (N − 1)).
You can list what an istiod is connected to, and whether it is in sync:

```bash
istioctl --context euw1-prod-a remote-clusters
```

```
NAME           SECRET                                      STATUS   ISTIOD
euw1-prod-a                                                synced   istiod-6c8d9f7b4-2k9xq
use1-prod-a    istio-system/istio-remote-secret-use1-prod-a synced   istiod-6c8d9f7b4-2k9xq
use1-prod-b    istio-system/istio-remote-secret-use1-prod-b synced   istiod-6c8d9f7b4-2k9xq
use1-pci       istio-system/istio-remote-secret-use1-pci    synced   istiod-6c8d9f7b4-2k9xq
```

(The exact output format varies by `istioctl` version. If your version lacks this command, istiod's
logs at startup list each remote cluster it adds, and errors per cluster afterwards.)

### What istiod holds

Each istiod builds one combined picture of every Service and every endpoint in the mesh. In
Copperline's mesh that is:

```
Endpoints:   9,000 (use1-prod-a) + 9,000 (use1-prod-b) + 6,000 (euw1-prod-a) + 850 (use1-pci)
                                                                            = 24,850
```

and every one of the four istiods holds all 24,850, kept current by watches on four API servers.
That is the cost of every cluster being able to reach every service: the discovery data of the whole
mesh is replicated four times, and every change in any cluster is processed four times. The last
part of this doc derives what that means during a large deployment.

---

## How endpoints from four clusters become one service

### Merging by name

istiod identifies a service by its hostname: `name.namespace.svc.cluster.local`. Services with the
same name in the same namespace in different clusters are **the same service** as far as the mesh is
concerned. This is the namespace-sameness assumption from doc 09, applied automatically and by
default.

Take `eta-svc` in namespace `eta`, which runs in all three general clusters. It has **40 pods in each
US cluster and 28 in `euw1-prod-a`** (introduced here). In the configuration that `use1-prod-a`'s
istiod sends to a caller's sidecar in `use1-prod-a`, there is one Envoy cluster,
`outbound|8080||eta-svc.eta.svc.cluster.local`, and its endpoints come from all three clusters. Each
endpoint carries three labels that later decisions use:

- **cluster** — which cluster it came from (`use1-prod-a`, `use1-prod-b`, `euw1-prod-a`);
- **network** — which network it is on (`net-use1-prod-a` and so on);
- **locality** — region, zone and subzone (`us-east-1/use1-az1/...`).

### Remote networks are replaced by their gateway

Because the clusters are on different networks, a sidecar in `use1-prod-a` cannot reach a pod
address in `use1-prod-b`: `100.64.x.x` there is ambiguous (doc 09, `T-01`). So istiod does not send
remote pod addresses at all. For each remote network that has endpoints, it sends **one endpoint:
the address of that network's east-west gateway**, with a **weight equal to the number of endpoints
behind it**.

What a sidecar in `use1-prod-a` actually receives for `eta-svc`:

```
40 endpoints:   the 40 local pod addresses, 100.64.x.x:8080, weight 1 each
 1 endpoint:    use1-prod-b east-west gateway, 10.20.x.x:15443, weight 40
 1 endpoint:    euw1-prod-a east-west gateway, 10.30.x.x:15443, weight 28
```

```mermaid
flowchart LR
    subgraph ISTIOD["istiod in use1-prod-a"]
        WA["watch use1-prod-a:\n40 eta-svc pods"]
        WB["watch use1-prod-b:\n40 eta-svc pods"]
        WE["watch euw1-prod-a:\n28 eta-svc pods"]
        M["merge by hostname\neta-svc.eta.svc.cluster.local"]
        WA --> M
        WB --> M
        WE --> M
    end
    M -->|"EDS"| S["caller sidecar in use1-prod-a:\n40 local pods, weight 1 each\nuse1-prod-b gateway, weight 40\neuw1-prod-a gateway, weight 28"]
```

Now notice what happens if nothing else is configured. Envoy balances by weight, so the share of
calls leaving the cluster is:

```
Total weight:                    40 + 40 + 28                          = 108
Share to use1-prod-b:            40 ÷ 108                              ≈ 37%
Share to euw1-prod-a:            28 ÷ 108                              ≈ 26%
Share leaving the cluster:       68 ÷ 108                              ≈ 63%
```

**Out of the box, nearly two-thirds of `use1-prod-a`'s calls to `eta-svc` would leave the cluster,
and a quarter would cross the Atlantic** — adding 76 ms to each and, for services with personal data,
breaking the law. This is the single most important fact about Istio multi-cluster discovery: **by
default, every service is shared with every cluster, and traffic is spread across all of them.**
Locality-aware load balancing (doc 12) is what keeps traffic local; it is not optional in a
multi-cluster mesh. Copperline's mesh-wide DestinationRule defaults turn it on everywhere, and
services that must never leave their cluster or region are marked as such (`clusterLocal`, below,
and doc 12's `R-04`).

### How istiod knows which network a cluster is on

Two labels tell istiod about networks, and getting either wrong causes `G-04`:

- The **`topology.istio.io/network`** label on the `istio-system` namespace of each cluster (set at
  installation through `values.global.network`) says which network that cluster's workloads are on.
  istiod records it on every endpoint it learns from that cluster.
- The **east-west gateway's Service** carries the same label, which tells istiod "this gateway is the
  entry point to network `net-use1-pci`". istiod reads the gateway's address from the Service's
  load-balancer status — at Copperline, the internal Network Load Balancer in front of the gateway.

```bash
for c in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  echo "== $c: $(kubectl --context $c get ns istio-system -o jsonpath='{.metadata.labels.topology\.istio\.io/network}')"
  kubectl --context $c -n istio-system get svc istio-eastwestgateway \
    -o jsonpath='{.metadata.labels.topology\.istio\.io/network}{"  "}{.status.loadBalancer.ingress[*].hostname}{"\n"}'
done
```

⚠️ An AWS NLB's address is a DNS name, not an IP address. istiod resolves it to addresses before
sending them to proxies. If the NLB's IP addresses change, the mesh depends on istiod re-resolving
the name. Check how your Istio version handles hostname gateway addresses; Copperline gives each
east-west NLB static private IP addresses per zone, so the answer never changes.

### What happens at the remote gateway

When a sidecar in `use1-prod-a` sends an `eta-svc` call to `use1-prod-b`'s gateway, it does not
open a connection to "the gateway" in the ordinary sense. It opens a mutual TLS connection *to an
`eta-svc` pod* and sends it to the gateway's address. The TLS handshake carries a **server name**
(SNI — the field in the TLS ClientHello that names the intended server) that encodes the
destination, in the form `outbound_.8080_._.eta-svc.eta.svc.cluster.local`.

The east-west gateway runs in **`AUTO_PASSTHROUGH`** mode: it does not terminate the TLS. It reads
the server name from the ClientHello, picks an `eta-svc` endpoint **from its own cluster's view**, and
forwards the still-encrypted bytes to it. The mutual TLS session is end to end, between the caller's
sidecar and the destination pod's sidecar.

This split matters for debugging, because two different views of the endpoints are involved in
every cross-cluster call:

- The **caller's view**, computed by the caller's istiod from a *remote* watch, decides *which
  cluster* (which gateway) gets the call, and with what weight.
- The **gateway's view**, computed by the destination cluster's own istiod from a *local* watch,
  decides *which pod* gets it.

The gateway's view is fresh, because it is local. The caller's view can be stale (`T-03`, `G-06`) or
can describe a cluster that no longer exists (`G-03`). When a cross-cluster problem depends on which
cluster you call from, suspect the caller's view.

### Keeping a service inside its cluster

Istio lets you mark services as **cluster-local**: their endpoints from other clusters are never
merged in, and callers see only the local ones. It is set in the mesh configuration:

```yaml
meshConfig:
  serviceSettings:
  - settings:
      clusterLocal: true
    hosts:
    - "*.orders.svc.cluster.local"
    - "*.accounts.svc.cluster.local"
```

Copperline uses this for the personal-data namespaces in `euw1-prod-a` — the opposite of Istio's
default. The difference between "shared unless marked local" (Istio's default) and "local unless
exported" (the MCS API's design, below) is the single biggest design choice in cross-cluster
discovery, and doc 12 returns to it.

---

## Making a name resolve where no Service exists

### The naive approach: a stub Service in every cluster

`checkout-svc` in `euw1-prod-a` looks up `payments-api.payments.svc.cluster.local`. CoreDNS in
`euw1-prod-a` answers from its own cluster's Services, finds none, and returns NXDOMAIN. The call
never starts.

The traditional fix is a **stub Service**: create the `payments` namespace and a `payments-api`
Service with no selector in every cluster that calls it. The Service gets a local ClusterIP, so
CoreDNS can answer; the application connects to that ClusterIP; the sidecar intercepts the
connection (doc 08), recognises the destination as `payments-api`, and routes to the remote
endpoints. The stub itself has no endpoints, which is fine — the merged service has endpoints from
`use1-pci`.

It works, and it is a chore: every cross-cluster service needs a namespace and a Service object in
every consuming cluster, with the right ports, kept in step with the real one. When the ports drift
apart, you get `G-01`.

### Istio's DNS proxy

Copperline instead turns on Istio's **DNS proxying** (`ISTIO_META_DNS_CAPTURE: "true"` in the proxy
configuration). With it on:

1. The pod's iptables rules (written at injection, doc 08) also redirect the pod's DNS queries — to
   port 53 — to the sidecar agent, which listens on port **15053**.
2. istiod sends each agent a **name table** covering every service in the mesh, local or remote.
3. The agent answers names it finds in the table directly, and forwards everything else to the
   nameservers in the pod's `/etc/resolv.conf` — CoreDNS, as before.

So `payments-api.payments.svc.cluster.local` resolves in `euw1-prod-a` with no Service there: the
agent answers it with an address the sidecar will recognise when the application connects to it,
and the sidecar routes the connection as a `payments-api` call.

⚠️ Check what address your Istio version returns for a service that exists only in remote clusters,
and whether it can collide with a local address. Copperline's clusters all use the same ClusterIP
range, `172.20.0.0/16` (doc 09), so an address taken from a remote cluster could, by coincidence,
equal a local Service's ClusterIP — and the sidecar would then have two services on one address.
Copperline added a CI check that compares the remote-only services' addresses against each cluster's
local ClusterIPs.

### What the DNS proxy does not cover

The DNS proxy lives in the sidecar, so it helps only traffic that goes through a running sidecar.
Everything else falls back to CoreDNS, which still knows nothing about remote services. At
Copperline, that has included:

- **Pods without sidecars**: the `payments-reconcile` CronJob in `euw1-prod-a`'s `finance`
  namespace runs with injection disabled (short-lived jobs and sidecars used to fit badly together),
  and calls `ledger-svc` in `use1-pci`. Its lookups go to CoreDNS and fail.
- **Containers that run before the sidecar is ready**, such as init containers that fetch
  configuration from a remote service.
- **Host-network pods**, which use the node's network namespace and none of the pod's rules.
- **Applications that bypass the system resolver**, for example a client library that sends DNS
  queries to a hard-coded server address.

Each of these gets NXDOMAIN for a name that works perfectly from the application pods next to it —
`G-02`. The fix is either a stub Service for the few names such workloads need, or a sidecar.

---

## The Multi-Cluster Services API

The **Multi-Cluster Services API** (MCS API) is the Kubernetes project's standard for this problem.
It defines objects and names, and leaves the implementation to others (doc 09 lists them). It is
worth understanding even if you use Istio's native discovery, because its design choices are the
clearest statement of what cross-cluster discovery must decide.

### Export explicitly, import automatically

In the cluster that owns a service, you create a **ServiceExport** with the same name and namespace
as the Service:

```yaml
apiVersion: multicluster.x-k8s.io/v1alpha1
kind: ServiceExport
metadata:
  name: payments-api
  namespace: payments
```

The implementation then creates a **ServiceImport** called `payments-api` in the `payments`
namespace of **every cluster in the cluster set**, listing the ports and, for normal services, a
cluster-set virtual IP. Consumers address it by a new name:

```
payments-api.payments.svc.clusterset.local
```

For headless services, individual pods get names that include the cluster they are in:

```
<pod-hostname>.<cluster-id>.<service>.<namespace>.svc.clusterset.local
```

Each cluster's ID comes from a **ClusterProperty** object named `cluster.clusterset.k8s.io` — another
part of the standard, so that every tool agrees on what a cluster is called.

Two design choices stand out. First, **nothing is shared until it is exported.** That is the opposite
of Istio's default, and it is safer: `orders-svc` in `euw1-prod-a` never appears in the US unless
someone exports it. Second, **the name is different** — `clusterset.local` instead of
`cluster.local` — so a caller states explicitly whether it wants the local service or the cluster-set
one.

### Conflicts between exporting clusters

If several clusters export a service with the same name, the MCS API merges them into one
ServiceImport, which only makes sense if they agree. When their exported properties conflict — for
example, `payments-api` exports port 8443 as TCP in one cluster and port 8080 in another — the
implementation must resolve it (the standard's suggested rule is that the oldest export wins) and
report a **`Conflict`** condition on the ServiceExports that lost. Nothing fails loudly: the
conflicting cluster's endpoints are simply not used, or used with the winning properties. You find
out by reading the condition.

### ⚠️ `clusterset.local` names and `ndots:5`

Recall doc 01's DNS arithmetic. `payments-api.payments.svc.clusterset.local` has **four dots** —
fewer than five — so the resolver tries every search suffix before the name itself:

```
payments-api.payments.svc.clusterset.local.checkout.svc.cluster.local   NXDOMAIN
payments-api.payments.svc.clusterset.local.svc.cluster.local            NXDOMAIN
payments-api.payments.svc.clusterset.local.cluster.local                NXDOMAIN
payments-api.payments.svc.clusterset.local.ec2.internal                 NXDOMAIN (sent to the VPC resolver)
payments-api.payments.svc.clusterset.local                              answer

Names tried: 5     Queries (A + AAAA): 10     Wasted: 8
```

Every lookup of a cluster-set name costs ten queries, and two of them go to the VPC resolver whose
limit doc 05 discusses (`D-06`). Write cluster-set names with a trailing dot
(`payments-api.payments.svc.clusterset.local.`), or lower `ndots` for pods that use them (doc 05,
`D-01`).

### Why Copperline does not use it yet

Istio can consume MCS objects (behind feature flags in recent versions — check the status in yours),
but Copperline's mesh predates that, and Istio's own discovery already works. Copperline's plan is to
adopt the MCS API as the *interface* for new cross-cluster services — so that "this service is
shared" is an explicit, reviewable object — while keeping Istio as the implementation.

---

## When a cluster is stale, unreachable or gone

A remote cluster can disappear from istiod's view in three different ways, and each leaves a
different picture behind.

**Credentials fail (stale but alive).** The remote cluster is running, but istiod's credentials for
it have expired or been revoked (doc 09, `T-03`). istiod's watches fail; it keeps the last data it
received and keeps retrying. Callers continue to send traffic to the remote gateway, which still
works, because the gateway uses its own fresh local view to pick a pod. What goes wrong is slower:
weights drift from reality, new services in that cluster are unknown, and a service scaled to zero
there still receives a share.

**The network path fails (unreachable).** istiod cannot reach the remote API server. Again it keeps
the last data and retries. But now the data-plane path to the remote gateway may also be broken,
because the same network carries both. Callers send traffic to a gateway they cannot reach, and only
outlier detection (doc 08) removes it.

**The cluster is deleted (gone), but its remote secret is not.** This is the most dangerous case. The
API server no longer exists, so istiod retries forever while holding the cluster's last known
endpoints — and those endpoints are a gateway address that no longer accepts connections. Every
istiod with the old remote secret keeps offering the dead cluster as a place to send traffic.

### What a ghost cluster costs, worked through

In 2026 Copperline built a temporary cluster, `use1-prod-c` (introduced here), to test a CNI migration.
It ran a copy of `eta-svc` with **20 pods**, was joined to the mesh, and was deleted after the test.
Its remote secrets were left in `use1-prod-a` and `use1-prod-b`.

In normal operation nobody noticed, because locality-aware load balancing (doc 12) keeps
`use1-prod-a`'s `eta-svc` calls on its 40 local pods. The ghost mattered only when `use1-prod-a`'s
local `eta-svc` became unhealthy and traffic failed over to other US clusters. The failover set was
then:

```
use1-prod-b gateway:       weight 40
use1-prod-c gateway:       weight 20     ← no longer exists
Share of failover traffic sent to the ghost:   20 ÷ (40 + 20)       ≈ 33%
```

A third of failover traffic went to an address with nothing behind it. And it failed *slowly*:
nothing answered the connection attempt, so each one waited for the mesh's connect timeout
(Istio's default is 10 seconds) rather than being refused immediately. A dead endpoint that
times out does more damage than one that refuses, because every attempt holds a connection, a
request slot and a caller's thread for the whole timeout.

Outlier detection eventually removes it, but each *caller's* sidecar learns separately. `eta-svc`'s
main caller, `storefront-api`, has **120 pods** in `use1-prod-a` (introduced here). With Copperline's
setting of 5 consecutive errors (doc 01):

```
Failures before every caller has ejected the ghost:   120 sidecars × 5      = 600 requests
Each failing for up to the connect timeout:            10 s
Ejection lasts:                                         30 s the first time (doc 08), then longer
```

After each ejection period the ghost is tried again, and each sidecar spends five more requests
rediscovering that it is dead. The ghost keeps costing requests for as long as the remote secret
exists. That is `G-03`, and the same mechanism, at larger scale, is case study `CS-7`.

```mermaid
sequenceDiagram
    participant SF as storefront-api sidecar
    participant B as use1-prod-b gateway
    participant C as use1-prod-c gateway address
    Note over SF: local eta-svc unhealthy, fail over to remote
    SF->>B: call 1, weight 40
    B-->>SF: 200
    SF->>C: call 2, weight 20
    Note over C: nothing listening, connection attempt waits
    C-->>SF: connect timeout after 10 s
    Note over SF: 5 consecutive failures, eject C for 30 s
    SF->>B: later calls all go to B
```

---

## Discovery load: one cluster's deploy is every cluster's work

Because every istiod watches every cluster, an endpoint change in one cluster is processed by all
four istiods, and each pushes it to every proxy in its own cluster that subscribes to that service.

Take a rolling deployment of `catalog-svc` in `use1-prod-a`, which has **300 pods** (introduced here).
Each pod that is replaced produces about three EndpointSlice changes: the new pod appears not ready,
then becomes ready, then the old pod is removed. So:

```
Endpoint changes in one rollout:     300 pods × 3                         = 900
Seen by:                             all 4 istiods (each watches use1-prod-a)
```

Each change, in the worst case, is pushed to every proxy that holds `catalog-svc`. How many is that?

```
Unscoped sidecars — every proxy in the mesh holds every service:
   9,600 + 9,600 + 6,400 + 900                                            = 26,500 proxies
Scoped sidecars — only `catalog-svc`'s callers hold it
   (storefront-api, search, recommendations and others; introduced here):   1,900 proxies

Proxy updates per rollout, if no changes were batched:
   unscoped:   900 × 26,500                                               ≈ 23.9 million
   scoped:     900 ×  1,900                                               ≈  1.7 million
```

istiod's debouncing (doc 08) batches changes that arrive close together, so the real numbers are
much smaller. But batching reduces both cases by roughly the same factor, so the ratio holds:
**unscoped, a deployment in one cluster costs about fourteen times more control-plane work, spread
across all four clusters**. That is `G-05`: during a busy deploy window, istiod CPU rises in the EU
and in the payments cluster because of deployments in the US, proxies everywhere converge more
slowly, and the convergence window of every *other* service grows with it.

The levers, in order of effect:

1. **Sidecar scoping** (doc 08, `M-05`) — only callers receive a service's endpoints.
2. **Cluster-local and export-explicit discovery** — services nobody calls from other clusters are
   not sent to other clusters at all.
3. **Discovery selectors** — istiod ignores namespaces with no meshed workloads.
4. **Gentler rollouts** — a smaller `maxSurge` spreads the same changes over more time.

---

## The discovery failure catalogue

### G-01 · A service is not exported, or two clusters export it differently

**What you see.** Callers in other clusters get `NR` or `UH` for a service that is healthy in its own
cluster; or they reach it on some ports and not others; or an MCS `ServiceExport` shows a `Conflict`
condition.

**Mechanism.** The service is not shared: it is marked cluster-local, restricted by an
`networking.istio.io/exportTo` annotation, hidden by a caller's Sidecar resource, or (with the MCS
API) has no ServiceExport. Or it is shared from several clusters whose Service definitions disagree —
different ports, port names or `appProtocol` values — so the merged service has the wrong properties
for some of them. A stub Service whose ports have drifted from the real one is the most common
cause at Copperline.

**Confirm it.** Compare the Service definitions in each cluster, and what the caller's sidecar
received:

```bash
for c in use1-prod-a euw1-prod-a use1-pci; do
  echo "== $c"; kubectl --context $c -n payments get svc payments-api -o jsonpath='{.spec.ports}{"\n"}' 2>&1
done
istioctl --context euw1-prod-a proxy-config clusters deploy/checkout-svc.checkout --fqdn payments-api.payments.svc.cluster.local
kubectl --context use1-pci -n payments get serviceexport payments-api -o jsonpath='{.status.conditions}' 2>/dev/null
```

**Recover.** Make the definitions agree (usually by correcting or deleting a stub), or export the
service.

**Prevent.** Generate stub Services and exports from the owning cluster's definition rather than
writing them by hand; check in CI that a service's ports agree across clusters.

### G-02 · Cross-cluster names do not resolve for some pods

**What you see.** An application pod resolves `ledger-svc.payments.svc.cluster.local` fine; a
CronJob, an init container or a host-network agent in the same cluster gets NXDOMAIN for the same
name.

**Mechanism.** The name exists only in the sidecar's DNS proxy name table. Workloads without a running
sidecar ask CoreDNS, which knows only local Services. With MCS names, a second variant applies: the
`clusterset.local` domain is not served by the cluster's DNS at all because the MCS implementation's
DNS component is missing or not wired into CoreDNS.

**Confirm it.** Run the same lookup from a pod with a sidecar and from one without:

```bash
kubectl --context euw1-prod-a -n finance run dnscheck --rm -it --restart=Never \
  --overrides='{"metadata":{"annotations":{"sidecar.istio.io/inject":"false"}}}' \
  --image=nicolaka/netshoot -- dig +search ledger-svc.payments.svc.cluster.local
kubectl --context euw1-prod-a -n checkout exec deploy/checkout-svc -c checkout -- \
  getent hosts ledger-svc.payments.svc.cluster.local
```

**Recover.** Give the failing workload a sidecar, or create a stub Service for the name it needs.

**Prevent.** List every workload that calls across clusters and check how each one resolves names;
make "cross-cluster call from a workload without a sidecar" something reviews catch.

### G-03 · A dead cluster's endpoints linger in the mesh

**What you see.** Calls fail only when traffic spills out of the local cluster — during failover or
under local overload — and the failures are slow timeouts, not refusals. Some proxies show endpoints
whose gateway address matches no existing load balancer.

**Mechanism.** A cluster was deleted but its remote secrets were not. istiod retries the dead API
server forever and keeps serving its last known endpoints, represented by a gateway address with
nothing behind it. Copperline's ghost `use1-prod-c` took a third of `eta-svc`'s failover traffic, and
each failed attempt waited for the 10-second connect timeout.

**Confirm it.**

```bash
istioctl --context use1-prod-a remote-clusters
kubectl --context use1-prod-a -n istio-system get secrets -l istio/multiCluster=true
istioctl --context use1-prod-a proxy-config endpoints deploy/storefront-api.storefront \
  --cluster "outbound|8080||eta-svc.eta.svc.cluster.local"
```

Compare the gateway addresses listed with the east-west NLBs that actually exist.

**Recover.** Delete the remote secret in every cluster that has it. istiod removes the cluster's
endpoints at the next push.

**Prevent.** Make cluster deletion a pipeline that removes the cluster's remote secrets from every
other cluster first, and alert when any istiod reports a remote cluster it cannot reach for more than
a few minutes.

### G-04 · Remote endpoints sent to directly instead of through the gateway

**What you see.** Cross-cluster calls fail with connect timeouts or TLS errors, or — on plaintext
ports — reach the wrong service entirely. The caller's sidecar lists remote endpoints with `100.64`
pod addresses instead of a gateway address.

**Mechanism.** istiod believes the remote cluster is on the *same* network as the caller, because the
`topology.istio.io/network` label is missing or wrong on one cluster, so it sends remote pod addresses
directly. Those addresses overlap with local ones (doc 09, `T-01`). A connection to `100.64.37.12`
goes to whatever local pod has that address, or to nothing. Mutual TLS usually turns this into a
handshake failure, because the local pod's certificate names a different service account than the
caller expects — a failure, not a wrong answer. Plaintext traffic has no such protection.

**Confirm it.** Count the endpoints the caller received against the local pod count, and read the
network labels:

```bash
istioctl --context use1-prod-b proxy-config endpoints deploy/storefront-api.storefront \
  --cluster "outbound|8080||eta-svc.eta.svc.cluster.local" | grep -c 100.64.
kubectl --context use1-prod-b -n eta get pods -l app=eta-svc --no-headers | wc -l
kubectl --context use1-prod-b get ns istio-system --show-labels
```

If the first number is larger than the second, remote pod addresses are being sent directly.

**Recover.** Correct the network label on the cluster that lacks it and restart that cluster's
istiod; proxies receive corrected endpoints at the next push.

**Prevent.** Set the network label in the cluster-creation template and check it as part of joining a
cluster to the mesh. Keep `STRICT` mutual TLS everywhere, so a misrouting fails instead of
succeeding.

### G-05 · One cluster's churn floods every cluster's control plane

**What you see.** istiod CPU and push latency (`pilot_proxy_convergence_time`) rise in all clusters at
once, correlated with a large deployment or an autoscaling burst in one of them. Proxies everywhere
show `STALE` in `proxy-status` for longer than usual.

**Mechanism.** Every istiod watches every cluster, and every endpoint change is pushed to every proxy
that holds the service. A 300-pod rollout produces about 900 endpoint changes, processed by four
istiods; without sidecar scoping, each is pushed to 26,500 proxies instead of about 1,900.

**Confirm it.**

```bash
# PromQL, per cluster
sum by (cluster) (rate(pilot_xds_pushes[1m]))
histogram_quantile(0.99, sum by (cluster, le) (rate(pilot_proxy_convergence_time_bucket[5m])))
```

Match the rise against deployment events in the source cluster.

**Recover.** Slow or pause the rollout; scale istiod replicas in the affected clusters.

**Prevent.** Scope sidecars, keep services cluster-local unless they must be shared, use discovery
selectors, and limit `maxSurge` for large deployments.

### G-06 · Two clusters' control planes disagree about the endpoints

**What you see.** The same call behaves differently depending on which cluster it comes from — or,
within one cluster, depending on which pod makes it. From `use1-prod-a` a service in `use1-pci` has
its current endpoints; from `euw1-prod-a` it has an older set.

**Mechanism.** Each istiod builds its own picture. If one has stale credentials for a remote cluster
(`T-03`), runs a different version (`T-06`), or has a remote secret the others lack, the pictures
differ. Inside one cluster, proxies connected to different istiod replicas can disagree briefly after
a change, or for longer if one replica is stuck.

**Confirm it.** Ask the same question from two clusters and compare:

```bash
for c in use1-prod-a euw1-prod-a; do
  echo "== from $c"
  istioctl --context $c proxy-config endpoints deploy/checkout-svc.checkout \
    --cluster "outbound|8443||payments-api.payments.svc.cluster.local"
  istioctl --context $c remote-clusters
done
istioctl --context euw1-prod-a proxy-status | awk '{print $NF}' | sort | uniq -c   # which istiod each proxy uses
```

**Recover.** Fix the stale side — refresh its remote secret, or restart the stuck istiod replica.

**Prevent.** Monitor, per istiod and per remote cluster, the time since the last successful update,
and compare endpoint counts for key cross-cluster services from every cluster in a periodic check.

---

## What to take away

1. **A cross-cluster call answers three questions with three mechanisms**: does the name resolve
   (DNS proxy or stub Service), does the caller's sidecar have endpoints (remote watches), and can it
   reach them (doc 11). Find which one gave the wrong answer.
2. **Each istiod watches every cluster through remote secrets**, and holds all 24,850 endpoints of
   Copperline's mesh. The cluster ID in each remote secret must match what that cluster calls itself.
3. **Istio merges same-named services across clusters by default, and replaces each remote network
   with its gateway, weighted by its endpoint count.** Without locality-aware routing, 63% of
   `use1-prod-a`'s `eta-svc` calls would leave the cluster.
4. **The caller's view picks the cluster; the gateway's view picks the pod.** Staleness lives in the
   caller's view.
5. **DNS proxying makes remote names resolve, but only through a running sidecar.** Jobs, init
   containers and host-network pods fall back to CoreDNS.
6. **The MCS API shares nothing until it is exported, and uses a separate name.** That is the safer
   default; its `clusterset.local` names cost ten DNS queries each under `ndots:5`.
7. **A deleted cluster whose remote secrets remain is a slow, silent failure** that appears only when
   traffic fails over — exactly when it hurts.
8. **One cluster's deployment is every cluster's control-plane work.** Scoping cuts it by about
   fourteen times at Copperline's size.

Next: [11-cross-cluster-connectivity-gateways-and-identity.md](11-cross-cluster-connectivity-gateways-and-identity.md),
which follows the packet once discovery has chosen a gateway: through the Transit Gateway, the load
balancer and the east-west gateway, across a smaller maximum packet size, and through a certificate
chain that must be trusted on both sides.
