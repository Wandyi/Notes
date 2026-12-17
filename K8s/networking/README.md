# Kubernetes Networking and Multi-Cluster Debugging — A Primer

A collection that teaches Kubernetes networking from the Linux kernel upward, then across cluster
boundaries, and finishes at the level a staff engineer needs to debug microservices that span
several clusters: what actually happens to a packet between two pods; how Services, DNS, ingress,
NetworkPolicy and a service mesh each rewrite, route or reject it; what changes when the two pods
are in different clusters, different networks or different regions; and — the reason the collection
exists — a method and a toolkit for finding which of those pieces is wrong, quickly, under pressure.

Most material on this subject is either a list of `kubectl` commands or a vendor's architecture
diagram. Neither helps when an EU checkout hangs only for large baskets, when a pod sits in
`ContainerCreating` during a failover while two zones have free addresses, or when a cluster that
was deleted last week is still receiving 3% of another cluster's traffic. Those problems are not
product-specific. They come from a small number of ideas — namespaces and rewrites, control planes
that converge rather than switch, limits that are per-something, and identities that must be agreed
across boundaries — and this primer teaches those ideas first and the commands second.

The organising idea:

> **Every request between microservices crosses a chain of hops, each owned by a different
> component. The data plane at each hop almost always does exactly what it was told; incidents
> happen when what it was told is wrong, stale, or different in one cluster. Debugging is finding
> the first hop whose instructions do not match reality — and multi-cluster systems roughly double
> the number of hops and the number of control planes that must agree.**

## Who this is for

Read this if two or more are true:

- You run microservices on Kubernetes and could not explain, from memory, what rewrites a ClusterIP
  into a pod address, on which node, and when that rewrite is updated after a pod dies.
- You have seen "connection reset", "503 UF" or "i/o timeout" in a log and had no systematic way to
  decide whether DNS, the Service, the mesh, the CNI plugin or the cloud network was at fault.
- Your services span more than one cluster — for blast radius, for data residency, for compliance
  scope or for scale — and you want to know what you gave up from the single-cluster network model.
- You operate, or are about to adopt, a multi-cluster service mesh, the Multi-Cluster Services API,
  or Cilium ClusterMesh, and want to know how each one discovers, routes and authenticates.
- You are the person people page when "the network is broken", and want a method rather than a
  bag of tricks.
- You are preparing for a staff-level infrastructure interview where "how would you debug this?"
  will be the main question, not a follow-up.

**If you run one cluster, with no service mesh, and fewer than about fifty services, read docs 00,
02, 04, 05 and 13, then stop.** Keep a debug image available in the cluster, learn what `ndots:5`
does to your DNS traffic, align your readiness probes with your load balancer's health checks, and
learn to walk a request hop by hop. Everything else in this primer is the cost of a service mesh,
of multiple clusters, of overlapping address spaces, or of regional failover — and if you have
none of those, you have not bought the problems.

## How this relates to the other collections

- [`../debug`](../debug/README.md) is a compact, symptom-first reference for debugging Kubernetes in
  general (pods, storage, nodes, control plane). Its networking page is a one-page checklist. **This
  primer is the deep treatment of that one page**, extended across clusters. Use `../debug` when you
  need a quick list; use this primer when the list did not find it.
- [`../../LoadBalancing`](../../LoadBalancing/README.md) teaches load balancing from first
  principles. Its doc 12 covers kube-proxy, client-side balancing and sidecar meshes *as load
  balancers*; this primer covers them *as parts of a network you have to debug*, and does not
  repeat the balancing-algorithm material.
- [`../../MicroservicesPOF`](../../MicroservicesPOF/README.md) covers the failure points of
  microservice architectures in general — retries, cascades, discovery, cells. This primer is the
  network-layer view of several of its classes, especially discovery (`D`) and isolation (`I`).

## Start here, in this order

1. **[00-what-kubernetes-networking-promises-and-why-it-is-hard.md](00-what-kubernetes-networking-promises-and-why-it-is-hard.md)**
   — read this first even if you have run Kubernetes for years. It defines the vocabulary, the
   control-plane/data-plane split, the scenario letters, and the debugging stance every later doc
   uses.
2. **[01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md)** — the
   company every example comes from, with every number derived in visible steps: Copperline's four
   clusters, 87,750 internal calls per second per US cluster, 510 address prefixes per zone, 26,240
   DNS queries per second, and a 76-millisecond Atlantic between checkout and payments.
3. **[13-the-debugging-method-hop-by-hop.md](13-the-debugging-method-hop-by-hop.md)** — if you read
   only one more, read this one. It is the method every scenario in the primer is an instance of.
4. Then read in whatever order matches your gap. The docs cross-reference by scenario ID rather than
   assuming you read them in sequence.

If something is **broken right now**, go to
[16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md),
which opens with a triage tree from symptom to scenario, and keep
[14-the-debugging-toolkit.md](14-the-debugging-toolkit.md) open beside it for the commands.

If you have **one evening before an interview**, read 00, 01, 04, 05, 09, 13, then
[18-staff-interview-questions.md](18-staff-interview-questions.md).

If you are **designing a multi-cluster platform**, read 00, 01, 09, 10, 11, 12, then
[19-golden-defaults-and-checklists.md](19-golden-defaults-and-checklists.md).

## Topics

### Part 1 — Foundations

| Doc | Covers |
|-----|--------|
| [00-what-kubernetes-networking-promises-and-why-it-is-hard.md](00-what-kubernetes-networking-promises-and-why-it-is-hard.md) | The eleven pieces one request crosses; the three promises of the network model and everything they leave out; the vocabulary; control plane versus data plane; what changes across clusters; seven reasons debugging is hard; scenario letters; the debugging stance; seven design-review questions |
| [01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md) | Copperline's four clusters and why each exists; request rates and fan-out; the pod address plan and where it runs out; kube-proxy rules and conntrack size; how one DNS lookup becomes 6.4 queries; cross-zone and cross-region cost and latency; MTU; failover capacity and timing; partner egress |
| [02-the-linux-networking-underneath.md](02-the-linux-networking-underneath.md) | `L-…`: network namespaces, veth pairs, routing tables and policy routing, netfilter hooks, iptables versus nftables, conntrack and its table, NAT, ephemeral ports, listen backlogs, reverse-path filtering, eBPF hook points; running `ip`, `ss`, `conntrack` and `tcpdump` inside a pod's namespace |

### Part 2 — Inside one cluster

| Doc | Covers |
|-----|--------|
| [03-pod-networking-and-the-cni.md](03-pod-networking-and-the-cni.md) | `P-…`: what the CNI plugin does when a pod starts; overlay, routed and cloud-native designs; the AWS VPC CNI, prefix delegation and custom networking; Cilium ENI mode; IPAM and address exhaustion per zone; MTU and encapsulation; node-level CNI failures |
| [04-services-kube-proxy-and-ebpf-dataplanes.md](04-services-kube-proxy-and-ebpf-dataplanes.md) | `S-…`: ClusterIP, NodePort, LoadBalancer and headless Services; EndpointSlices and readiness; kube-proxy in iptables, IPVS and nftables modes; Cilium's eBPF replacement; endpoint propagation and the window after a pod dies; long-lived connections; topology-aware routing; hairpin traffic |
| [05-dns-inside-the-cluster.md](05-dns-inside-the-cluster.md) | `D-…`: CoreDNS and its plugins; `resolv.conf`, search lists and `ndots`; A and AAAA in parallel; the conntrack race and five-second stalls; caching, negative caching and client caches; NodeLocal DNSCache; the VPC resolver's packet limit; DNS policies |
| [06-ingress-gateway-api-and-north-south-traffic.md](06-ingress-gateway-api-and-north-south-traffic.md) | `N-…`: Ingress versus the Gateway API; the AWS Load Balancer Controller, IP versus instance targets; `externalTrafficPolicy`; health checks and readiness; pod termination versus target deregistration; idle timeouts; client IP preservation; TLS at the edge; sizing ingress gateways for failover |
| [07-network-policy-and-egress.md](07-network-policy-and-egress.md) | `F-…`: NetworkPolicy semantics and the default-deny flip; selector logic; which CNI enforces what; policy for DNS, probes and metrics; policy for traffic arriving through gateways; egress through NAT gateways; port limits per destination; stable egress addresses and partner allow-lists |
| [08-service-mesh-mtls-and-l7-traffic.md](08-service-mesh-mtls-and-l7-traffic.md) | `M-…`: what a sidecar intercepts and how; istiod and xDS; mTLS modes; protocol detection and port naming; Envoy response flags; retries, timeouts and outlier detection; sidecar resource cost and scoping; startup and shutdown ordering; certificate issuance and expiry |

### Part 3 — Across clusters

| Doc | Covers |
|-----|--------|
| [09-why-multiple-clusters-and-the-topologies.md](09-why-multiple-clusters-and-the-topologies.md) | `T-…`: the reasons to run many clusters and what each costs; flat versus gateway-connected networks; overlapping address spaces; namespace sameness; shared versus per-cluster control planes; trust domains and a shared root; Istio multi-primary, Cilium ClusterMesh, the MCS API and Submariner compared |
| [10-cross-cluster-service-discovery.md](10-cross-cluster-service-discovery.md) | `G-…`: how a name in one cluster comes to mean endpoints in another; Istio's remote secrets and endpoint merging; the MCS API, `ServiceExport`, `ServiceImport` and `clusterset.local`; DNS proxying; what a dead or unreachable cluster leaves behind; discovery load across clusters |
| [11-cross-cluster-connectivity-gateways-and-identity.md](11-cross-cluster-connectivity-gateways-and-identity.md) | `X-…`: east-west gateways and SNI-based passthrough; the load balancer in front of them; Transit Gateway routing and security groups; MTU across the path; the cross-region latency budget and warm connections; shared roots, intermediate rotation and clock skew; data-transfer cost |
| [12-multi-cluster-traffic-failover-and-locality.md](12-multi-cluster-traffic-failover-and-locality.md) | `R-…`: locality-aware load balancing; failover priorities; outlier detection as the trigger; capacity of the surviving cluster; retries across clusters; DNS-level versus mesh-level failover; failback and flapping; data residency as a routing constraint; gray failure of a whole cluster |

### Part 4 — Debugging and operating

| Doc | Covers |
|-----|--------|
| [13-the-debugging-method-hop-by-hop.md](13-the-debugging-method-hop-by-hop.md) | Writing down the flow; the hop ladder inside one cluster and across clusters; the yes-or-no question at each hop; asking what the control plane said and when; bisecting by cluster, zone, node and pod; intermittent failures; changing one thing in one place; a symptom-to-hop triage tree |
| [14-the-debugging-toolkit.md](14-the-debugging-toolkit.md) | The commands behind every hop, and where to run them: debug pods and ephemeral containers, node debugging, entering a pod's namespace, `ss`, `conntrack`, `tcpdump`, `iptables-save`, `nft`, Cilium and Hubble, `istioctl` and the Envoy admin API, CoreDNS logging, VPC Flow Logs and Reachability Analyzer; working safely across many kubectl contexts |
| [15-observability-for-kubernetes-networking.md](15-observability-for-kubernetes-networking.md) | The metrics that matter at each hop; per-zone, per-node and per-cluster views; Envoy access logs and response flags; tracing across clusters; flow logs; dashboards and alerts that would have caught each case study; which metrics mislead during which failure |
| [16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md) | `O-…`: the triage tree from symptom to scenario; failures caused by how people operate many clusters; recovery actions that make things worse; runbooks; failover game days |
| [17-case-studies.md](17-case-studies.md) | `CS-1…CS-8`: Copperline incidents walked from first symptom through the hop ladder to root cause, recovery and prevention |
| [18-staff-interview-questions.md](18-staff-interview-questions.md) | Questions with model answers, the follow-ups a strong answer invites, what separates a staff answer from a senior one, and whiteboard debugging walk-throughs |
| [19-golden-defaults-and-checklists.md](19-golden-defaults-and-checklists.md) | Golden settings with every value justified; checklists for a new cluster, a new cross-cluster flow, a mesh upgrade, a failover game day and incident triage; the numbers worth remembering |

## Scenario index

Every failure scenario, by ID. Use it to jump from a scenario cited elsewhere to the doc that owns
it.

| ID | Doc | Scenario |
|---|---|---|
| `L-01` | 02 | The conntrack table fills and new connections are silently dropped |
| `L-02` | 02 | Asymmetric routing and reverse-path filtering drop replies |
| `L-03` | 02 | Ephemeral port exhaustion and TIME_WAIT on a busy client |
| `L-04` | 02 | Listen backlog overflow: SYNs dropped while the application looks idle |
| `L-05` | 02 | Two agents fight over netfilter rules |
| `L-06` | 02 | A host firewall or security agent drops pod traffic |
| `L-07` | 02 | Source NAT hides the real client and breaks allow-lists |
| `P-01` | 03 | One zone's pod subnet runs out of prefixes: pods stuck in `ContainerCreating` |
| `P-02` | 03 | Free addresses but no free /28: prefix fragmentation |
| `P-03` | 03 | The CNI agent is down on one node |
| `P-04` | 03 | MTU mismatch: small requests work, large ones hang |
| `P-05` | 03 | A pod address is reused while old state still points at it |
| `P-06` | 03 | The scheduler places pods the node's network cannot serve |
| `P-07` | 03 | Security groups block pod traffic between nodes |
| `P-08` | 03 | The pod range overlaps a network you need to reach |
| `S-01` | 04 | The selector matches no ready pods: an empty EndpointSlice |
| `S-02` | 04 | `targetPort` or named-port mismatch |
| `S-03` | 04 | Endpoint propagation lag: errors during rolling deploys |
| `S-04` | 04 | Long-lived connections stay unbalanced after scale-out |
| `S-05` | 04 | kube-proxy sync falls behind at scale |
| `S-06` | 04 | Topology-aware routing overloads one zone |
| `S-07` | 04 | Hairpin traffic: a pod calling its own Service fails |
| `S-08` | 04 | Headless Services and client-side caching keep sending to dead pods |
| `D-01` | 05 | `ndots:5` search expansion multiplies DNS queries |
| `D-02` | 05 | The conntrack race on parallel A and AAAA queries: five-second stalls |
| `D-03` | 05 | CoreDNS is overloaded or throttled |
| `D-04` | 05 | Default-deny egress blocks DNS |
| `D-05` | 05 | Stale answers after pods are replaced |
| `D-06` | 05 | The VPC resolver's 1,024 packets-per-second limit |
| `D-07` | 05 | NodeLocal DNSCache fails and takes a node's DNS with it |
| `D-08` | 05 | A host-network pod with the wrong DNS policy |
| `N-01` | 06 | Idle-timeout mismatch: intermittent 502s from the load balancer |
| `N-02` | 06 | Pod termination races target deregistration: errors on every deploy |
| `N-03` | 06 | `externalTrafficPolicy: Local` with no local pod |
| `N-04` | 06 | The health check does not test what readiness tests |
| `N-05` | 06 | The client's address is lost through the ingress chain |
| `N-06` | 06 | A LoadBalancer Service stuck in `<pending>` |
| `N-07` | 06 | Certificate or SNI mismatch at the gateway |
| `N-08` | 06 | Ingress gateways sized for normal load meet failover load |
| `F-01` | 07 | The first policy flips a pod to default-deny |
| `F-02` | 07 | `namespaceSelector` and `podSelector`: AND versus OR |
| `F-03` | 07 | Policies that are silently not enforced |
| `F-04` | 07 | Policy cannot see the real source behind a proxy or NAT |
| `F-05` | 07 | NAT gateway port exhaustion to one destination |
| `F-06` | 07 | Egress addresses change and a partner allow-list breaks |
| `F-07` | 07 | Policy blocks probes, metrics scraping or webhooks |
| `F-08` | 07 | Cross-cluster traffic does not match pod-selector policies |
| `M-01` | 08 | Sidecar startup and shutdown ordering breaks calls |
| `M-02` | 08 | mTLS mode mismatch between client and server |
| `M-03` | 08 | Retries at every layer multiply load |
| `M-04` | 08 | Envoy response flags misread |
| `M-05` | 08 | Sidecars carry the whole mesh's configuration |
| `M-06` | 08 | istiod is unavailable: stale configuration and no new certificates |
| `M-07` | 08 | Protocol detection is wrong for a port |
| `M-08` | 08 | Outlier detection ejects too much, or panic mode sends traffic to bad hosts |
| `M-09` | 08 | A workload certificate expires or fails to rotate |
| `T-01` | 09 | Overlapping pod ranges make a flat network impossible |
| `T-02` | 09 | Trust domains or roots differ: cross-cluster mTLS rejected |
| `T-03` | 09 | Remote-secret credentials expire: discovery silently stops |
| `T-04` | 09 | A shared control plane becomes a cross-cluster single point of failure |
| `T-05` | 09 | Namespace sameness violated: same name, different meaning |
| `T-06` | 09 | Version skew of the mesh or CNI across clusters |
| `G-01` | 10 | A service is not exported, or two clusters export it differently |
| `G-02` | 10 | Cross-cluster names do not resolve for some pods |
| `G-03` | 10 | A dead cluster's endpoints linger in the mesh |
| `G-04` | 10 | Remote endpoints sent to directly instead of through the gateway |
| `G-05` | 10 | One cluster's churn floods every cluster's control plane |
| `G-06` | 10 | Two clusters' control planes disagree about the endpoints |
| `X-01` | 11 | The east-west gateway does not expose the service |
| `X-02` | 11 | A Path MTU black hole across the inter-region link |
| `X-03` | 11 | Intermediate or root rotation breaks cross-cluster mTLS |
| `X-04` | 11 | The load balancer in front of the east-west gateway misbehaves |
| `X-05` | 11 | Cross-region latency multiplied by sequential calls and cold connections |
| `X-06` | 11 | A route or security group is missing for a new cluster |
| `X-07` | 11 | Cross-zone and cross-region data-transfer cost explodes |
| `X-08` | 11 | Clock skew breaks certificate validation |
| `R-01` | 12 | Locality failover never triggers |
| `R-02` | 12 | Failover sends all the load to a cluster sized for half |
| `R-03` | 12 | Failback flaps between clusters |
| `R-04` | 12 | Failover violates data residency |
| `R-05` | 12 | A retry storm across clusters during a partial failure |
| `R-06` | 12 | DNS-level and mesh-level failover disagree |
| `R-07` | 12 | Gray failure of a whole cluster |
| `O-01` | 16 | A fix applied to one cluster only |
| `O-02` | 16 | Debugging or changing the wrong cluster's context |
| `O-03` | 16 | Restarting a shared component everywhere at once |
| `O-04` | 16 | Rolling a CNI or mesh upgrade across all clusters together |
| `O-05` | 16 | A network change during an incident widens it |
| `O-06` | 16 | One cluster's telemetry is missing, so it looks healthy |
| `CS-1` | 17 | Promo-night failover: one zone runs out of pod addresses |
| `CS-2` | 17 | The EU checkout that hung only for large baskets |
| `CS-3` | 17 | Errors on every deploy, in one cluster only |
| `CS-4` | 17 | The five-second DNS stalls |
| `CS-5` | 17 | An intermediate CA rotation in `use1-pci` |
| `CS-6` | 17 | The failover that made things worse |
| `CS-7` | 17 | The deleted cluster that kept receiving traffic |
| `CS-8` | 17 | Default-deny breaks DNS in one namespace of one cluster |

## The running system used throughout

Every number in this primer belongs to one concrete company, and the numbers do not change between
docs. [Doc 01](01-the-running-system-and-its-numbers.md) derives them all; this is the summary.

**Copperline** is a quick-commerce company — groceries delivered from 640 dark stores in about 20
minutes, in the US and the EU — running about 210 microservices on four EKS clusters joined by one
Istio mesh.

| Fact | Value | Why it matters |
|---|---|---|
| `use1-prod-a`, `use1-prod-b` | two identical US clusters, **13,500 req/s** each, 150 nodes, 9,600 pods | blast radius; failover between them doubles one cluster's load |
| `euw1-prod-a` | the EU cluster, **9,000 req/s**, 100 nodes | data residency: some services may fail over to the US, most may not |
| `use1-pci` | payments, card vault, ledger; Cilium instead of VPC CNI | PCI scope; every order in both regions calls it, **250 calls/s** worst case |
| Address plan | nodes on unique `10.x/16` ranges; pods on `100.64.0.0/16` in **every** cluster | pod addresses are ambiguous across clusters, so traffic goes through east-west gateways |
| Pod subnets | /19 per zone → **510** usable /28 prefixes; **80** addresses per node | normal 49% full; failover 98%; a 45% zone skew stops 33 nodes short |
| Internal traffic | **87,750 calls/s** per US cluster, 12 ms mean, 1,053 in flight | the fan-out every sidecar and rule carries |
| DNS | 4,100 lookups/s → **26,240 queries/s**, 69% for names that do not exist | `ndots:5` and A+AAAA; the VPC resolver's 1,024 packets/s per interface |
| Cross-zone cost | **$32,350/month** random → **$3,880** with locality | why locality-aware routing exists |
| Cross-region | **76 ms** round trip; EU checkout **152 ms** warm, **304 ms** cold | why connections across the Atlantic must stay warm |
| MTU | **9,001** in a VPC, **8,500** across Transit Gateway | the large-basket hang |
| Failover | surviving US cluster serves **83%** instantly, the rest after **≈ 4 minutes** | where retries, addresses and gateways are tested together |

## The theses the primer is built on

1. **A request crosses a chain of hops, each owned by a different component.** Debug by naming the
   flow and finding the first hop that is not what you expect — never by the error message alone.
2. **The data plane rarely breaks; it executes stale or wrong instructions faithfully.** Ask what
   the control plane told the failing hop, and when.
3. **Kubernetes networking is Linux networking with controllers writing the rules.** Namespaces,
   routes, netfilter, conntrack and eBPF are where every abstraction ends up; learn to look there.
4. **Every limit is per something** — per zone, per node, per interface, per destination. Monitor
   at that granularity, because averages hide the one place that ran out.
5. **Names, addresses and identities are three different things.** Inside one cluster they line up;
   across clusters each must be rebuilt, and each fails on its own.
6. **Multi-cluster multiplies the control planes that must agree**, and failover is the moment
   they are all tested at once, at peak load.
7. **A fix applied to one cluster is a new difference between clusters.** Track it as a change,
   because it will be the cause of a future incident if it is not made everywhere.

## Conventions used across docs

- **Scenario IDs.** Failure scenarios have stable IDs, cited by ID across docs. The letter names the
  owning doc: **L** Linux (02), **P** pod networking and CNI (03), **S** Services (04), **D** DNS
  (05), **N** north-south (06), **F** firewalling and egress (07), **M** mesh (08), **T** topologies
  (09), **G** global discovery (10), **X** cross-cluster connectivity (11), **R** routing and
  failover (12), **O** operations (16). Case studies are `CS-n`. ⚠️ Other collections in this repo
  reuse some letters with different meanings, so citations across collections always name the
  collection.
- **Scenario shape.** Every scenario has the same five parts: **What you see**, **Mechanism**,
  **Confirm it**, **Recover**, **Prevent**. Mid-incident you want the first and third; in a design
  review you want the second and fifth.
- **Every doc ends with a numbered "What to take away."** If you are revisiting a doc, read that
  first.
- **Numbers are derived in visible steps.** Where a doc says 510 prefixes or 26,240 queries per
  second, the arithmetic is on the page or in doc 01, with its assumptions named.
- **Commands name their cluster.** Every command in this primer that could run against more than
  one cluster shows `--context` explicitly, because running the right command against the wrong
  cluster is itself a scenario (`O-02`).
- ⚠️ marks a foot-gun: a default that is wrong for most people, a behaviour that contradicts a
  reasonable assumption, or a recovery step that makes an incident worse.
- **Versions and dates.** Behaviour is described as of late 2026: Kubernetes 1.34, Istio 1.28,
  Cilium 1.18, the AWS VPC CNI 1.20, CoreDNS 1.12, Linux 6.x, and AWS as documented at that time.
  AWS prices are us-east-1 on-demand and exist to make trade-offs concrete; check current pricing
  and limits before quoting one.

## Related collections in this repo

- [`../debug`](../debug/README.md) — the quick-reference Kubernetes debugging guide; its networking
  page is the checklist version of this primer.
- [`../cronJobs`](../cronJobs/README.md) — Kubernetes CronJobs in depth, including the network side
  of jobs that start, call out and exit.
- [`../../LoadBalancing`](../../LoadBalancing/README.md) — load balancing from the packet up,
  including kube-proxy and sidecar meshes as balancers.
- [`../../AWSLoadBalancingAutoscaling`](../../AWSLoadBalancingAutoscaling/README.md) — ALB, NLB and
  EKS autoscaling in depth, behind the north-south and failover-capacity material here.
- [`../../MicroservicesPOF`](../../MicroservicesPOF/README.md) — retries, cascades, discovery and
  cells, which this primer revisits at the network layer.
- [`../../Observability`](../../Observability/README.md) — metrics, logs, traces and alerting, applied
  to the network in doc 15.
