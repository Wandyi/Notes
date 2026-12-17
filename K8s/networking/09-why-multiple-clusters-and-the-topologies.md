# Why Multiple Clusters, and the Ways to Connect Them

Everything up to doc 08 happened inside one cluster, where the network model's three promises
(doc 00) hold: every pod has a unique address, every pod can reach every other, and one control
plane sees everything. This doc steps outside that boundary. It asks why you would split your
services across several clusters at all, what each reason costs, and what you have to rebuild — a
network path, a way to find services, a shared identity, an agreement about what names mean — once
the single-cluster promises are gone.

It then compares the main ways of connecting clusters (Istio's multi-cluster modes, Cilium
ClusterMesh, the Multi-Cluster Services API, Submariner, Linkerd and Skupper), explains why
Copperline chose the one it did, and ends with the topology failure catalogue, `T-01` to `T-06`.

The next three docs go deeper into each thing you have to rebuild: discovery (doc 10),
connectivity and identity (doc 11), and traffic routing and failover (doc 12).

---

## Start with one cluster, and see what pushed Copperline off it

In 2022 Copperline ran everything in one cluster, `use1-prod`: about **300 nodes** in us-east-1
serving all US traffic (introduced here; it is the size of today's two US clusters added together).
It was simple. Every service could call every other by its cluster-local name, NetworkPolicy could
refer to any pod, there was one istiod, one CoreDNS, one set of dashboards.

Three events in eighteen months pushed Copperline to four clusters. Each one is a reason you will
meet, and each produces a different kind of cross-cluster traffic.

**The upgrade.** A Kubernetes minor-version upgrade of the control plane changed how an admission
webhook's timeout was handled. Every pod creation in the cluster started failing. Nothing already
running was affected — until the evening peak, when the autoscalers tried to add pods and could not.
All US traffic was degraded for 70 minutes. The lesson was that **one cluster is one failure domain
for its control plane**, and every control-plane change — Kubernetes upgrades, CNI upgrades, mesh
upgrades, admission webhooks — is applied to all of it at once. Splitting the US into two identical
clusters, `use1-prod-a` and `use1-prod-b`, lets Copperline upgrade one, watch it for a day, and only
then upgrade the other. The cost is that each cluster must be able to carry the other's load
(doc 01: it can carry 83% immediately and the rest after four minutes), and that the two must stay
configured alike.

**The EU launch.** European customers' personal data must be stored and processed in the EU. A US
cluster cannot run EU order processing, so the EU needed its own cluster, `euw1-prod-a`. This is a
different kind of split: the clusters are *not* interchangeable. Some services may fail over across
the Atlantic and most may not (doc 12, `R-04`).

**The PCI audit.** The PCI DSS standard applies to every system that stores, processes or transmits
card data, *and* to every system that can affect their security — which, in a shared cluster,
means the nodes, the control plane, and anything that could be scheduled next to a payments pod.
In the single 300-node cluster, the auditors' scope was the whole cluster. Moving payments into
`use1-pci` shrank the scope to its 24 nodes. The cost is that every order now crosses a cluster
boundary to pay (250 calls per second at worst, doc 01), and that the payments cluster can be built
differently — Cilium instead of the VPC CNI — which is good for security and bad for uniformity.

Notice what is *not* on the list: **scale**. Kubernetes is tested up to about 5,000 nodes and
150,000 pods per cluster, and EKS supports clusters well beyond Copperline's size. Copperline's
largest cluster has 150 nodes. Splitting for scale is real at some companies — the API server's
watch load and etcd's size grow with every object, and endpoint churn in a cluster with hundreds of
thousands of pods becomes a control-plane problem — but most organisations that run many clusters do
so for isolation, not size.

---

## The reasons to run many clusters, and what each one costs

| Reason | What it protects against | The cross-cluster traffic it creates | What it costs |
|---|---|---|---|
| **Blast radius of the control plane** | a bad upgrade, webhook, CRD or operator taking out everything | none normally; *all* of a cluster's load during failover | duplicate capacity or fast scaling; keeping clusters identical; failover that is rarely exercised |
| **Data residency** | personal data leaving its legal region | only what the law allows, and only by explicit rule | a region that cannot borrow capacity for most services; per-service routing rules |
| **Compliance scope** | audit scope and attack surface growing with the platform | every call into the regulated cluster, from everywhere | a permanent cross-cluster hop in the critical path; a second platform flavour |
| **Scale limits** | API server, etcd and endpoint churn limits | depends on how services are sharded | discovery across clusters; uneven load between clusters |
| **Team or tenant isolation** | one team's mistakes or noisy workloads affecting another | calls between teams' clusters | many small clusters, each with fixed overhead |
| **Regional latency and availability** | a region failing; users far from the only region | replication, and failover between regions | data consistency across regions; global traffic steering |

Two observations from the table guide the rest of the primer.

First, **different reasons create opposite traffic patterns.** Blast-radius clusters have no
cross-cluster traffic until failover, and then a flood. Compliance clusters have a steady trickle
that never stops. Residency clusters have traffic that must be *prevented*. A design that works well
for one pattern can be wrong for another — which is why Copperline's routing rules differ per
service (doc 12).

Second, **every reason costs you the uniformity of a single cluster.** You can mitigate that cost —
by templates, by GitOps, by checks that compare clusters — but never remove it. Doc 16's `O-01`
("a fix applied to one cluster only") is the most common multi-cluster incident precisely because
clusters drift apart.

---

## What you must rebuild across clusters

Doc 00 listed what a single cluster gives you for free. Across clusters, each must be rebuilt, and
each is a separate mechanism that can fail on its own:

1. **A network path.** Can a packet from a pod in cluster A reach something in cluster B at all?
   (This doc and doc 11.)
2. **Discovery.** How does a name used in cluster A come to mean endpoints that live in cluster B?
   (Doc 10.)
3. **Identity.** How does a server in cluster B know that a caller from cluster A is really
   `checkout-svc`, and how does the caller know the server is really `payments-api`? (This doc and
   doc 11.)
4. **An agreement about names.** When two clusters both have a namespace called `orders`, do they
   mean the same thing? (This doc, "namespace sameness".)
5. **Routing policy.** When a service exists in several clusters, which copy should a caller use,
   and when should it switch? (Doc 12.)

The rest of this doc is about the first, third and fourth — the decisions you make once, when you
design the topology.

---

## Two ways to connect clusters' networks: flat, or through gateways

### Flat: every pod address routable from every cluster

In a **flat** multi-cluster network, pod addresses are unique across all clusters, and routes exist
so that a pod in cluster A can send packets directly to a pod address in cluster B. The network
model's second promise is simply extended: every pod can reach every other pod, in any cluster,
without NAT.

What this gives you:

- **No extra hop.** A cross-cluster call goes pod to pod, like a local one.
- **Pod addresses mean something everywhere.** A pod address in a log identifies one pod. Network
  policies can refer to remote pods. Packet captures make sense without knowing which cluster they
  came from.
- **The simplest data plane.** Cilium ClusterMesh, Istio's single-network mode and Linkerd's flat
  mode all work this way.

What it costs:

- **Address coordination.** Every cluster needs its own non-overlapping pod range, and every new
  cluster must be allocated one from a registry that someone maintains.
- **Routes for every pod range, everywhere.** On AWS, that means VPC and Transit Gateway route
  tables carrying every cluster's pod ranges.
- **Network-level reachability between everything.** Any pod in any cluster can send packets to any
  pod in any other cluster, unless policy stops it. The network itself no longer separates clusters;
  only policy does.

### Gateway-connected: only gateways are reachable

In a **gateway-connected** network, pod addresses are not routed between clusters. Each cluster
exposes one or more **gateways** on routable addresses, and cross-cluster traffic goes to the remote
cluster's gateway, which forwards it to a local pod. Istio's multi-network mode, Linkerd's gateway
mode, Submariner (with or without its address-translation feature, Globalnet) and Skupper all work
this way in some form.

What this gives you:

- **Address ranges can overlap.** Each cluster's pod range is private to it.
- **Small, simple routing.** Only gateway (or node) addresses need routes.
- **A narrow, inspectable entry point.** All cross-cluster traffic into `use1-pci` arrives through
  its east-west gateway, which is exactly what the PCI auditors want to see.

What it costs:

- **An extra hop**, with its own latency (small) and its own capacity limits (not small, during
  failover — doc 11, `X-04`).
- **Pod addresses are meaningless outside their cluster.** A log line saying `100.64.37.12` must
  also say which cluster.
- **The source address is lost.** By the time a cross-cluster request reaches a pod, it comes from
  the gateway (or, with the VPC CNI, from a node address after source NAT). Policies based on source
  pod addresses cannot work across clusters (doc 07, `F-08`).

### Why Copperline overlaps `100.64.0.0/16` on purpose

Doc 01 showed that all four Copperline clusters give pods addresses from the same range,
`100.64.0.0/16`. It is worth being precise about *why*, because "we ran out of addresses" is not
the reason.

The whole `100.64.0.0/10` range — the block reserved for carrier-grade NAT, which AWS allows as a
secondary VPC range — holds:

```
Addresses in a /10:                  2^(32 − 10)                      = 4,194,304
/16 ranges in a /10:                 2^(16 − 10)                      = 64
```

Each Copperline cluster uses three /19 pod subnets (doc 01), which fit comfortably in a /17, and a
/16 leaves room to grow. Sixty-four /16s is enough for sixteen times Copperline's current four
clusters. Unique ranges were entirely possible.

Copperline chose to overlap for three reasons:

1. **Blue/green cluster replacement.** Copperline replaces a cluster, rather than upgrading it in
   place, for major changes such as a CNI migration. For a few days both the old and the new cluster
   run. With unique ranges, each cluster "slot" would need two ranges reserved; with overlapping
   ranges, the new cluster simply reuses `100.64.0.0/16`.
2. **No address registry to maintain.** Clusters are stamped out from one template. Nobody has to
   allocate, record and reclaim ranges.
3. **The mesh made routability unnecessary.** Istio's multi-network mode routes all cross-cluster
   calls through east-west gateways, so pods never needed to reach remote pod addresses.

The costs are real, and they make up `T-01`: Cilium ClusterMesh (which requires unique pod ranges)
is not an option for connecting `use1-pci` to the others; no NetworkPolicy can name a remote pod;
every pod address in every log, trace and flow log must be qualified with its cluster; and any
traffic that *accidentally* tries to go pod to pod across clusters goes nowhere — or to the wrong pod
(doc 10, `G-04`).

⚠️ Service ClusterIP ranges overlap too. All four clusters use EKS's default service range,
`172.20.0.0/16`, so the same ClusterIP can name different Services in different clusters. That
matters for anything that copies addresses between clusters, including some DNS-proxying setups
(doc 10).

---

## Namespace sameness: the agreement that names mean the same thing everywhere

**Namespace sameness** is the rule that a namespace with a given name means the same thing in every
cluster of a group: the same owner, the same purpose, the same services. The Multi-Cluster Services
API states it explicitly as an assumption. Istio's multi-cluster mode relies on it implicitly: a
Service named `inventory-svc` in namespace `inventory` in four clusters is treated as **one
service** with endpoints in four clusters (doc 10 shows the merging).

The rule sounds obvious, and it is easy to break by accident. Two ways Copperline has seen it
broken:

- **A same-named namespace with a different purpose.** The security team created a `search`
  namespace in `use1-pci` for a log-search tool used by the PCI auditors. The general clusters have
  a `search` namespace for product search. Both had a Service called `search-api`. The mesh merged
  them: a small fraction of product searches in the US clusters, during a locality failover, were
  sent to the auditors' log-search tool. Mutual TLS identity checks would normally catch this — the
  server's certificate names a different service account — but both teams had used the default
  service account name, `search-api`, in a namespace of the same name, so the identities were
  identical. That is `T-05`.
- **A same-named service with different data.** `orders-svc` in `euw1-prod-a` processes EU personal
  data; `orders-svc` in the US clusters processes US data. The names are the same, the code is the
  same, but the data and the law are different. The mesh will happily treat them as one service
  unless told otherwise — which is the routing problem of doc 12's `R-04`.

The practical rule Copperline adopted: **namespace names are allocated from one registry for the
whole mesh**, and a namespace that must stay local to its cluster is marked so in the mesh
configuration (Istio's `clusterLocal` service setting, doc 10).

---

## Who runs the control plane: shared, or one per cluster

For the mesh — and the same question arises for any multi-cluster tool — you must decide where the
control plane runs. Istio offers two shapes.

**Primary-remote.** One cluster (the *primary*) runs istiod; other clusters (the *remotes*) have no
istiod. The remotes' sidecars connect to the primary's istiod — across the network, usually through
an east-west gateway that exposes istiod. It is cheaper: one control plane to run and upgrade. But
the remotes depend on the primary for every new pod's configuration and certificate (recall doc 08:
a new sidecar cannot become ready without istiod). If the primary cluster or the path to it fails,
the remotes keep running but cannot start new pods. That is `T-04`.

**Multi-primary.** Every cluster runs its own istiod, and each istiod watches the API servers of all
the others so that it knows every endpoint. No cluster depends on another for configuration or
certificates. The cost is that every istiod needs credentials to every other cluster's API server,
and the number of these watch relationships grows with the square of the number of clusters:

```
Watch relationships, N clusters:     N × (N − 1)
Copperline, 4 clusters:              4 × 3                                = 12
At 10 clusters:                      10 × 9                               = 90
```

Each relationship is a set of long-lived watches on Services, EndpointSlices and pods, authenticated
by a "remote secret" containing credentials for the other cluster. Each is a thing that can expire,
be revoked, or point at a cluster that no longer exists (`T-03`, and doc 10's `G-03`).

Copperline runs **multi-primary**, because the whole point of two US clusters is that neither
depends on the other. A primary-remote design would have made `use1-prod-b` unable to scale up
during exactly the failover it exists for.

The same question applies outside the mesh. A single global Argo CD instance deploying to all
clusters, a single secrets manager, a single container registry in one region: each is a shared
control plane, and each makes clusters that were separated for blast radius depend on one thing
again.

---

## Identity: one trust domain, one root

For mutual TLS to work across clusters, each side must trust the certificate authority that signed
the other's certificate (doc 08). There are two common designs:

- **A shared root with per-cluster intermediates.** One root CA, kept offline, signs an
  intermediate CA for each cluster. Each cluster's istiod signs workload certificates with its own
  intermediate. Every sidecar trusts the root, so it accepts certificates from any cluster. This is
  Copperline's design, and the one Istio documents for multi-cluster meshes ("plug-in CA
  certificates").
- **Separate roots, with each cluster trusting the others' roots.** Possible, but every root
  rotation must be coordinated across all clusters, and a trust bundle must be distributed and kept
  current.

Alongside the root sits the **trust domain**, the first part of every SPIFFE identity
(`copperline.internal` in `spiffe://copperline.internal/ns/checkout/sa/checkout-svc`).
AuthorizationPolicy rules match on full identities, so if two clusters use different trust domains,
a policy that allows `copperline.internal/ns/checkout/sa/checkout-svc` will reject the same service
arriving from a cluster whose trust domain is `cluster.local`. Istio's `trustDomainAliases` can
declare two trust domains equivalent, but it is better to have one.

Getting this wrong is `T-02`; rotating the intermediates and root without breaking traffic is doc
11's `X-03`.

---

## The implementations, compared

Six tools cover most multi-cluster networking in practice. They solve different subsets of the five
problems listed earlier, so the comparison is by problem, not by feature count.

**Istio multi-cluster.** Istio solves discovery (each istiod watches remote API servers), identity
(shared root, SPIFFE identities), routing policy (locality-aware load balancing and failover,
doc 12) and — in multi-network mode — the network path (east-west gateways that route by the TLS
server name, so overlapping pod ranges are fine). In single-network mode it assumes a flat network
and sends pod to pod. Copperline uses multi-primary, multi-network.

**Cilium ClusterMesh.** Cilium solves the network path (flat, pod to pod, with optional
encapsulation), discovery ("global services": a Service annotated
`service.cilium.io/global: "true"` with the same name in several clusters gets endpoints from all of
them, with an affinity annotation to prefer local or remote), and identity at the network-policy
level (Cilium security identities derived from labels, shared across clusters). Each cluster runs a
`clustermesh-apiserver` that the others connect to. It requires **unique pod ranges** and a unique
cluster ID per cluster. It does not provide mutual TLS between workloads by itself in the way a mesh
does, though Cilium has its own encryption (WireGuard or IPsec) for node-to-node traffic. Because of
Copperline's overlapping ranges, it is not an option there.

**The Multi-Cluster Services API (MCS API).** This is a Kubernetes *API*, not an implementation. It
defines `ServiceExport` (created in the cluster that owns a Service, to make it available) and
`ServiceImport` (created by the implementation in consuming clusters), the DNS name
`name.namespace.svc.clusterset.local`, and the namespace-sameness assumption. Implementations
include GKE's multi-cluster Services, the AWS Cloud Map MCS controller, Submariner's Lighthouse
component, and Cilium (which added MCS API support in recent releases — check the version you run).
The value of the API is that consumers use one standard name and one standard object regardless of
the implementation underneath. Doc 10 covers it in detail.

**Submariner.** Submariner solves the network path by building encrypted tunnels (IPsec or
WireGuard) between designated gateway nodes in each cluster, and routing pod and service ranges
through them. With **Globalnet**, it supports overlapping ranges by giving exported services and
pods additional "global" addresses from a separate range and translating at the gateways. Its
Lighthouse component implements the MCS API for discovery. It does not provide workload identity or
layer-7 routing; you pair it with a mesh or with network policy.

**Linkerd multicluster.** Linkerd's service-mirror controller watches remote clusters and creates
local "mirror" Services (for example `payments-api-use1-pci`) for services that are exported.
Traffic goes through a remote gateway, or directly pod to pod in its flat mode. Linkerd's mutual TLS
works across clusters when they share a trust anchor. It is simpler than Istio and offers less
routing control.

**Skupper.** Skupper builds an application-level network: routers in each namespace connect to each
other over mutual TLS and forward application traffic for selected services, without any change to
cluster networking and without cluster-admin rights. Overlapping ranges, different clouds and
on-premises sites are all fine. The cost is that all traffic passes through the routers, which
limits throughput and adds a proxy hop you must size.

| | Needs unique pod ranges | Cross-cluster hop | Discovery | Workload identity | Fits Copperline? |
|---|---|---|---|---|---|
| Istio multi-primary, multi-network | no | east-west gateway, routed by TLS server name | each istiod watches every API server | shared root, SPIFFE | **chosen** |
| Istio, single network | yes | none, pod to pod | same | same | no: ranges overlap |
| Cilium ClusterMesh | yes | none, pod to pod | global services via `clustermesh-apiserver`; MCS API in recent versions | Cilium identities for policy; no workload mTLS by itself | no: ranges overlap |
| MCS API | depends on implementation | depends | `ServiceExport` / `ServiceImport`, `clusterset.local` | none (not its job) | as an interface, possibly later |
| Submariner (+ Globalnet) | no, with Globalnet | gateway-node tunnels with address translation | Lighthouse (MCS API) | none | possible, but would duplicate the mesh |
| Linkerd multicluster | no in gateway mode | remote gateway, or pod to pod | mirrored Services | shared trust anchor | would mean replacing Istio |
| Skupper | no | application routers | per-service exposure | router-to-router mTLS | too narrow for 210 services |

---

## Choosing a topology

The decision has a natural order: first whether you need several clusters at all, then whether pod
addresses can be unique and routable, then which problems you need solved beyond reachability.

```mermaid
flowchart TD
    Q0{"Do you need more than\none cluster for blast radius,\nresidency, compliance or scale?"}
    Q0 -->|"no"| ONE["Stay on one cluster.\nUse namespaces, quotas\nand policy for isolation."]
    Q0 -->|"yes"| Q1{"Can every cluster have\nunique, routable pod ranges?"}
    Q1 -->|"yes"| Q2{"Do you need workload mTLS,\nL7 routing or per-service\nfailover policy?"}
    Q2 -->|"no"| FLAT["Flat network:\nCilium ClusterMesh,\nor MCS API over routing"]
    Q2 -->|"yes"| MESHFLAT["Mesh in single-network mode,\nor ClusterMesh plus a mesh"]
    Q1 -->|"no"| Q3{"Do you need workload mTLS\nand L7 policy across clusters?"}
    Q3 -->|"yes"| MESHGW["Mesh in multi-network mode\nwith east-west gateways"]
    Q3 -->|"no"| TUN["Submariner with Globalnet,\nor Skupper for a few services"]
```

Then, separately, choose the control-plane shape: **one control plane per cluster** if the clusters
exist for blast radius (otherwise you have rebuilt the single failure domain you split to avoid), and
a shared control plane only where the clusters exist for other reasons and losing the shared plane
is acceptable.

---

## When not to go multi-cluster

Several clusters multiply the work of everything in this primer: four CoreDNS deployments, four
istiods, four sets of address arithmetic, cross-cluster paths with twice the hops, and an ongoing
effort to keep clusters identical. Do not take that on without one of the reasons in the table
above.

In particular:

- **Do not split for "isolation" that namespaces can give you.** Resource quotas, priority classes,
  NetworkPolicy and separate node pools isolate teams inside one cluster at a fraction of the cost.
- **Do not split for scale until the control plane tells you to.** If API server latency, etcd size
  and endpoint churn are fine, a bigger cluster is simpler than two clusters.
- **Do not build blast-radius clusters you will not fail over between.** Two clusters that each carry
  half the load, and that have never been asked to carry all of it, give you the costs of
  multi-cluster and none of the protection. Copperline's game days (doc 16) exist because of this.
- **If you need multi-region for availability, first ask what happens to your data.** Two clusters
  in two regions in front of one database in one region protect you from a cluster failure, not a
  region failure.

---

## The topology failure catalogue

### T-01 · Overlapping pod ranges make a flat network impossible

**What you see.** At design time: a proposal to connect clusters with Cilium ClusterMesh, Istio's
single-network mode or plain VPC routing is rejected because the pod ranges collide. At run time:
a pod address in a log, trace or flow log cannot be traced to a pod without also knowing the
cluster; a NetworkPolicy that tries to allow a remote pod range allows a local one by mistake.

**Mechanism.** All four Copperline clusters use `100.64.0.0/16` for pods (and `172.20.0.0/16` for
Services). An address names a pod only within its own cluster. Any design that routes pod addresses
between clusters cannot work, and any tool that records bare addresses produces ambiguous data.

**Confirm it.** Compare the pod ranges of every cluster:

```bash
for c in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  echo "$c: $(kubectl --context $c get nodes -o jsonpath='{.items[*].spec.podCIDR}' | tr ' ' '\n' | sort -u | head -3)"
done
# with the VPC CNI's custom networking, pod subnets are in ENIConfig objects instead:
kubectl --context use1-prod-a get eniconfigs -o custom-columns=NAME:.metadata.name,SUBNET:.spec.subnet
```

**Recover.** There is no quick recovery; this is a design property. Route cross-cluster traffic
through gateways, and qualify every address with its cluster in logs and dashboards.

**Prevent.** Decide deliberately. If you overlap, do it for stated reasons (as Copperline did) and
make every tool record cluster alongside address. If you may ever want a flat network, allocate
unique ranges from a registry from the first cluster.

### T-02 · Trust domains or roots differ: cross-cluster mTLS rejected

**What you see.** Cross-cluster calls fail with `UF` and a TLS error such as
`CERTIFICATE_VERIFY_FAILED` in `response_code_details`, or they succeed at the TLS level but are
rejected with `403` by AuthorizationPolicy, while calls within each cluster work.

**Mechanism.** Either the clusters' workload certificates do not chain to a common root (a cluster
was built with Istio's self-signed default CA instead of the plug-in intermediates), or they chain
correctly but carry different trust domains, so identities do not match policy.

**Confirm it.** Compare the root and trust domain each cluster's proxies use:

```bash
for c in use1-prod-a use1-pci; do
  echo "== $c"
  istioctl --context $c proxy-config secret deploy/istio-eastwestgateway -n istio-system -o json \
    | jq -r '.dynamicActiveSecrets[] | select(.name=="ROOTCA") | .secret.validationContext.trustedCa.inlineBytes' \
    | base64 -d | openssl x509 -noout -subject -fingerprint -sha256
done
kubectl --context use1-pci -n istio-system get cm istio -o jsonpath='{.data.mesh}' | grep -i trustDomain
```

**Recover.** If roots differ, distribute a combined trust bundle containing both roots to all
clusters before changing any issuer. If trust domains differ, add `trustDomainAliases` temporarily.

**Prevent.** Build every cluster with plug-in CA certificates from the shared root, and check root
fingerprint and trust domain in the cluster-creation pipeline.

### T-03 · Remote-secret credentials expire: discovery silently stops

**What you see.** Nothing, at first. Hours or days later: a cross-cluster call goes to a service
that was scaled down, a newly created service in another cluster is unknown (`NR`), or failover to
another cluster sends traffic based on an out-of-date picture. istiod's logs contain repeated
`Unauthorized` errors for one remote cluster.

**Mechanism.** In a multi-primary mesh, each istiod watches each other cluster's API server using a
remote secret. If those credentials expire or are revoked, the watches fail. istiod keeps the last
data it received and retries — so it does not forget the remote cluster, it stops *updating* it.
Copperline hit this when an engineer regenerating credentials during a cleanup used a token with a
48-hour lifetime; two days later, `use1-prod-a`'s istiod lost its view of `use1-prod-b`.

**Confirm it.**

```bash
istioctl --context use1-prod-a remote-clusters
kubectl --context use1-prod-a -n istio-system logs deploy/istiod --since=1h | grep -iE 'unauthorized|forbidden|remote' | tail
```

Decode the remote secret's kubeconfig and check its token's expiry claim.

**Recover.** Recreate the remote secret with valid credentials:

```bash
istioctl --context use1-prod-b create-remote-secret --name use1-prod-b \
  | kubectl --context use1-prod-a apply -f -
```

**Prevent.** Use credentials whose lifetime is known and monitored; alert on watch errors per remote
cluster and on the age of the last update received from each. Doc 10's `G-03` covers the related
case of a cluster that no longer exists at all.

### T-04 · A shared control plane becomes a cross-cluster single point of failure

**What you see.** A problem in one cluster — or on the path to it — stops another cluster from
starting pods, applying configuration or issuing certificates. During a failover, the surviving
cluster cannot scale.

**Mechanism.** In a primary-remote mesh, remote clusters' sidecars depend on the primary's istiod.
The same pattern appears with any shared component: a single Argo CD, a single image registry in one
region, a single secrets store. Clusters separated for blast radius are joined again through the
shared dependency.

**Confirm it.** List what each cluster's critical path depends on outside itself: where its
sidecars' `discoveryAddress` points, where images are pulled from, where deployments come from.

```bash
kubectl --context use1-prod-b -n istio-system get cm istio -o jsonpath='{.data.mesh}' | grep -i discoveryAddress
```

**Recover.** Restore the shared component or the path to it; there is usually no fast workaround.

**Prevent.** Give each blast-radius cluster its own control plane, image cache and deployment path.
Accept shared components only for clusters that are not meant to survive one another's failure.

### T-05 · Namespace sameness violated: same name, different meaning

**What you see.** A small fraction of requests to a service go somewhere unexpected — often only
during a failover or locality spill, when remote endpoints are used. The responses are wrong rather
than failed.

**Mechanism.** Two clusters each have a namespace and Service with the same names but different
purposes. The mesh merges them into one service with endpoints in both. Identity checks do not help
when the service accounts also have the same name, because the identities are then identical.

**Confirm it.** For a service, list endpoints per cluster and compare what runs behind them:

```bash
istioctl --context use1-prod-a proxy-config endpoints deploy/search-frontend.search \
  --cluster "outbound|8080||search-api.search.svc.cluster.local"
for c in use1-prod-a use1-pci; do kubectl --context $c -n search get deploy -o wide; done
```

**Recover.** Mark the rogue service cluster-local in the mesh configuration (doc 10), or rename it.

**Prevent.** Allocate namespace names from a mesh-wide registry; check in CI that a namespace name
used in more than one cluster has the same owner everywhere.

### T-06 · Version skew of the mesh or CNI across clusters

**What you see.** Behaviour that differs between clusters for no visible reason: a feature that works
in one cluster and not another, a default that changed (native sidecars on in one, off in another),
cross-cluster calls that fail only from one direction, or a CNI that handles MTU or source NAT
differently.

**Mechanism.** Clusters are upgraded one at a time — that is the point of having several — so at any
moment some run a newer version. Istio supports skew between control planes within limits, but
defaults change between versions, and two istiods may compute different configuration for the same
service.

**Confirm it.**

```bash
for c in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  echo "== $c"; istioctl --context $c version 2>/dev/null
  kubectl --context $c -n kube-system get ds aws-node cilium -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null
done
```

**Recover.** Finish the upgrade, or roll the newest cluster back, so that only one version difference
remains.

**Prevent.** Allow at most one minor version of difference, upgrade in a fixed order (Copperline:
`use1-prod-b`, then `use1-prod-a`, then `euw1-prod-a`, then `use1-pci`), and record which defaults
change in each version before starting.

---

## What to take away

1. **Clusters are split for isolation far more often than for scale.** Copperline split for the
   blast radius of control-plane changes, for data residency and for compliance scope; its largest
   cluster is far below Kubernetes' limits.
2. **Each reason creates a different traffic pattern**: none-then-a-flood for blast radius, a steady
   stream for compliance, traffic that must be prevented for residency. Design routing per pattern.
3. **Across clusters you must rebuild five things**: a network path, discovery, identity, an
   agreement about names, and routing policy. Each fails independently.
4. **Flat networks are simpler to run and require unique pod ranges; gateway networks tolerate
   overlap and add a hop.** Copperline overlaps `100.64.0.0/16` deliberately and pays for it in
   ambiguity and in the tools it cannot use.
5. **Namespace sameness is an assumption the mesh makes for you.** Same-named namespaces in different
   clusters are merged unless you say otherwise.
6. **Give each blast-radius cluster its own control plane.** Multi-primary costs N × (N − 1)
   credentialed watches — 12 for Copperline — but a shared control plane rebuilds the single failure
   domain.
7. **One root, one trust domain.** Mutual TLS across clusters depends on both.

Next: [10-cross-cluster-service-discovery.md](10-cross-cluster-service-discovery.md), which follows
how a name used in one cluster comes to mean endpoints in another — and what that picture looks like
when a cluster is stale, unreachable or gone.
