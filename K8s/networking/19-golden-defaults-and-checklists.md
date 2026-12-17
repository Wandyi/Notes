# Golden Defaults and Checklists

This doc collects the settings and checklists the rest of the primer recommends, in one place, with
every value justified. A default without a reason is a default you cannot change safely, so each
setting below says **what it is**, **the value Copperline uses**, **why that value** (derived from
[doc 01](01-the-running-system-and-its-numbers.md) or the owning doc), **what it costs**, and **the
scenario it prevents**.

Two warnings before the tables:

- ⚠️ **These are starting points for a system shaped like Copperline**: EKS, the AWS VPC CNI or Cilium,
  Istio sidecars, a handful of clusters in two regions. Where your numbers differ — pods per node,
  zone skew, cross-region round trip, request sizes — redo the arithmetic with yours. The arithmetic
  is the part to keep.
- ⚠️ **A default applied to one cluster is a difference between clusters.** Every setting here belongs
  in version control and should be applied to every cluster by the same pipeline. Copperline's
  `CS-3` and `CS-5` were both caused by a correct setting that reached some clusters and not others
  ([`O-01`](16-failure-modes-and-the-operations-playbook.md)).

The idea behind every value on this page:

> **Size every limit for the failover case at the busiest zone, set every timeout so that the side that
> should give up first does, and make every cluster identical unless a difference is written down and
> monitored.**

---

## Part 1 — Golden settings

### Pod addressing (doc 03)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| Pod subnet size per zone | **/18** (1,022 usable /28 prefixes) | sized for the failover case in the busiest zone, with headroom — derived below | none; private addresses in a secondary range are free | [`P-01`](03-pod-networking-and-the-cni.md) |
| `WARM_PREFIX_TARGET` | **1** (the default) | a pod starting on a node never waits for an AWS API call to attach a prefix | 16 addresses per node held spare; included in the sizing | slow pod starts during scale-out |
| Max pods per node (`m6i.4xlarge`) | **110** | the EKS recommendation for instances under 30 vCPUs with prefix delegation; CPU and memory requests, not this cap, decide the real number (64) | none | [`P-06`](03-pod-networking-and-the-cni.md) |
| Zone spread on every Deployment | `topologySpreadConstraints` on `topology.kubernetes.io/zone`, `maxSkew: 1`, `whenUnsatisfiable: ScheduleAnyway` | the node autoscaler launches nodes where pending pods need them, so nodes follow the spread instead of the cheapest zone | some scale-out lands on more expensive capacity | the 45% skew in `CS-1` |
| Alert on free prefixes per zone | page below **30% free** per zone | the failover case needs about half of a normally-sized subnet; 30% free at normal peak means failover will not fit | one metric per subnet | [`P-01`](03-pod-networking-and-the-cni.md) |
| Prefix-only node groups | never mix individual secondary IPs and prefixes in the same pod subnet | stray single addresses strand whole /28 blocks | migrating old node groups | [`P-02`](03-pod-networking-and-the-cni.md) |

**Deriving the subnet size.** Start from the failover peak, not normal peak:

```
Nodes at failover peak (one US cluster carries all US):     300
Share in the busiest zone (measured skew):                  45%
Nodes in the busiest zone:          300 × 0.45                     = 135
Prefixes per node:                  4 for 64 pods + 1 warm         = 5
Prefixes needed:                    135 × 5                        = 675
With 30% headroom for growth:       675 × 1.3                      ≈ 878
Smallest subnet with ≥ 878 usable prefixes:
  /19 → 510      /18 → 1,022       →  /18
```

With zone spread in place the busiest zone would hold about a third of 300 nodes (100 × 5 = 500
prefixes), and a /18 leaves more than half free at failover — margin for a skew the spread
constraint cannot prevent (for example a zone that has no capacity for an instance type).

### Packet size (docs 03 and 11)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| Pod and node MTU, VPC CNI clusters | **8,500** (`AWS_VPC_ENI_MTU=8500` on `aws-node`) | the smallest MTU on any Copperline path is the Transit Gateway's 8,500; packets that fit everywhere never depend on ICMP | about 0.03 percentage points more header overhead per full packet — not measurable | [`P-04`](03-pod-networking-and-the-cni.md), [`X-02`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Cilium MTU, `use1-pci` | **8,500** (Cilium's `mtu` setting; ENI mode has no encapsulation to subtract) | same reason | same | same |
| Overlay clusters (if you run one) | interface MTU minus encapsulation: VXLAN **−50**, Geneve **−50 or more**, WireGuard **−60 (IPv4) to −80 (IPv6)** | the outer headers must fit inside the underlay's MTU | — | [`P-04`](03-pod-networking-and-the-cni.md) |
| ICMP "fragmentation needed" (type 3, code 4) | **allowed inbound** in every node and gateway security group | Path MTU Discovery works on any path whose devices send the message | one rule | [`X-02`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Synthetic large-payload probe | a 12 KB request and 12 KB response across every cross-cluster pair, every minute | the next path with a smaller MTU is found by a probe | 12 pairs for 4 clusters | `CS-2` |

The overhead arithmetic: at 9,001 bytes, 52 bytes of IP and TCP headers are 0.58% of the packet; at
8,500 they are 0.61%. The difference is 0.03 percentage points.

Why 12 probe pairs: each of the 4 clusters probes each of the other 3 — 4 × 3 = 12 ordered pairs, so
both directions of every cluster-to-cluster path are tested (the MTU black hole in `CS-2` affected
only one direction's large packets).

### DNS (doc 05)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| `dnsConfig.options` `ndots` | **2** for application pods | short in-cluster names (`svc` or `svc.namespace`, 0–1 dots) still use the search list; external names (2+ dots) are tried as written first — 1 pair of queries instead of 5 | a name like `svc.ns.svc` (2 dots) is no longer expanded; use full names for those | [`D-01`](05-dns-inside-the-cluster.md) |
| `dnsConfig.options` `single-request-reopen` | **on** (glibc images) | `A` and `AAAA` are sent from different sockets, so they are different conntrack flows and cannot race | slightly slower lookup when both are needed; ignored by musl-based images | [`D-02`](05-dns-inside-the-cluster.md) |
| External names in configuration | **fully qualified with a trailing dot** (`sqs.us-east-1.amazonaws.com.`) | the resolver skips the search list entirely | must be done in each service's configuration; some libraries mishandle the trailing dot in TLS names — test it | [`D-01`](05-dns-inside-the-cluster.md) |
| NodeLocal DNSCache | **on**, every node | queries go to a cache on the node's link-local address with conntrack disabled for that traffic; removes the race; spreads upstream queries over every node's network interface instead of 6 CoreDNS pods | one DaemonSet; another component to monitor | [`D-02`](05-dns-inside-the-cluster.md), [`D-06`](05-dns-inside-the-cluster.md), [`D-07`](05-dns-inside-the-cluster.md) |
| CoreDNS replicas | **6** per US cluster, spread across zones and nodes, with a PodDisruptionBudget of `maxUnavailable: 1` | about 4,400 queries/s each at peak; a rolling restart never empties more than one cache at a time | — | [`D-03`](05-dns-inside-the-cluster.md), [`O-03`](16-failure-modes-and-the-operations-playbook.md) |
| CoreDNS `cache` | **30 s**, with `prefetch` | the default upper bound; prefetch refreshes popular names before they expire, so the cache does not empty all at once | answers can be up to 30 s stale | [`D-05`](05-dns-inside-the-cluster.md), [`D-06`](05-dns-inside-the-cluster.md) |
| Alert on upstream rate per CoreDNS or NodeLocal pod | page above **50%** of 1,024 packets/s | leaves room for the cache-empty burst after a restart | — | [`D-06`](05-dns-inside-the-cluster.md) |

**What NodeLocal DNSCache does to the upstream limit**, from doc 01's numbers:

```
Upstream queries, cache empty, per US cluster:              6,560 /s
Through 6 CoreDNS pods:           6,560 ÷ 6                      ≈ 1,093 /s per interface   (over 1,024)
Through 150 node-local caches:    6,560 ÷ 150                    ≈ 44 /s per node           (4% of 1,024)
```

**And what `ndots: 2` does to query volume:**

```
Before:   4,100 lookups/s × 6.4 queries                         ≈ 26,240 queries/s
After:    short names: 0.6 × 4 = 2.4     external names: 0.4 × 2 = 0.8
          4,100 × (2.4 + 0.8)                                   ≈ 13,120 queries/s   (half)
```

(Short names still try one search suffix that fails before the one that succeeds, which is why they
stay at 4 queries each.)

### Node networking (doc 02)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| `nf_conntrack_max` | kube-proxy default: **32,768 per CPU**, minimum 131,072 → **524,288** on 16 vCPUs | the busiest general node peaks at 140,000 (27%); the default leaves 3.7× headroom | about 300 bytes of kernel memory per entry: about 150 MB at the maximum | [`L-01`](02-the-linux-networking-underneath.md) |
| Higher conntrack maximum on gateway nodes | **2×** the default on nodes running ingress or east-west gateways | they terminate many short client connections and double their load in failover | memory, as above | [`L-01`](02-the-linux-networking-underneath.md), [`N-08`](06-ingress-gateway-api-and-north-south-traffic.md) |
| Alerts | conntrack count above **75%** of max; `insert_failed` and `drop` rates above zero, per node | the table fills per node, and races show as `insert_failed` long before a table is full | node-level metrics | [`L-01`](02-the-linux-networking-underneath.md), [`D-02`](05-dns-inside-the-cluster.md) |
| Listen backlog | `net.core.somaxconn` **4096** (the kernel default since 5.4), and the application's own backlog set to match | connection bursts at failover queue instead of dropping SYNs | — | [`L-04`](02-the-linux-networking-underneath.md) |
| HTTP clients | **connection pooling and keep-alive on, explicitly configured**, idle timeout below the server's | avoids per-request DNS lookups, TLS handshakes, ephemeral-port churn and conntrack churn | — | [`L-03`](02-the-linux-networking-underneath.md), `CS-4` |

### Pod termination and deploys (docs 04, 06, 08)

The goal: **a pod keeps serving until every caller has stopped sending it new requests, then stops
accepting, then finishes what it has.** Copperline measured 2 to 4 seconds for endpoint removal to
reach every sidecar, and kube-proxy's sync p99 is 1.1 s.

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| Application `preStop` (or shutdown code) delay | **10 s** | 2.5× the worst measured propagation time of 4 s | every termination takes 10 s longer | [`S-03`](04-services-kube-proxy-and-ebpf-dataplanes.md), `CS-3` |
| Application drain after the delay | up to **15 s** | the 99.9th-percentile request at Copperline completes well inside it | — | — |
| `terminationGracePeriodSeconds` | **30 s** (the default) | 10 s delay + 15 s drain + 5 s margin = 30 s | — | requests killed mid-flight |
| Istio sidecar shutdown | `EXIT_ON_ZERO_ACTIVE_CONNECTIONS: "true"` and native sidecars (`ENABLE_NATIVE_SIDECARS`) | the sidecar outlives the application and leaves when its connections are done | — | [`M-01`](08-service-mesh-mtls-and-l7-traffic.md) |
| `holdApplicationUntilProxyStarts` | **true** | the application cannot make calls before its sidecar can carry them | a second or so of pod start time | [`M-01`](08-service-mesh-mtls-and-l7-traffic.md) |
| Rollout `maxSurge` / `maxUnavailable` | **25% / 0** | capacity never drops during a deploy | 25% more pods during a rollout | — |

**For the ingress gateway behind the ALB**, the slow path is the load balancer, not the mesh:

| Setting | Copperline value | Why this value | Prevents |
|---|---|---|---|
| Pod readiness gate from the AWS Load Balancer Controller | **on** (namespace label `elbv2.k8s.aws/pod-readiness-gate-inject: enabled`) | a new gateway pod counts as ready only when the ALB reports it healthy, so a rollout never removes old pods before new ones receive traffic | [`N-02`](06-ingress-gateway-api-and-north-south-traffic.md) |
| Gateway `preStop` delay | **20 s** | ALB nodes can keep sending new requests to a deregistering target for several seconds after deregistration starts; 20 s covers that with margin | [`N-02`](06-ingress-gateway-api-and-north-south-traffic.md) |
| Target group deregistration delay | **30 s** | longer than the gateway's `preStop` delay, so in-flight requests finish before the ALB drops the connections | [`N-02`](06-ingress-gateway-api-and-north-south-traffic.md) |
| Gateway `terminationGracePeriodSeconds` | **60 s** | 20 s delay + Envoy drain (Istio `terminationDrainDuration` 30 s) + 10 s margin | — |

### Timeouts and keep-alive (docs 06 and 08)

The rule: **on every connection, the client must give up on an idle connection before the server
does.** Otherwise the client sends a request on a connection the server has just closed, and gets a
reset or a `502`/`503 UC` for a request that never reached the application.

| Connection | Client side | Server side | Copperline values |
|---|---|---|---|
| ALB → ingress gateway | ALB idle timeout **60 s** | Envoy downstream idle timeout (Istio default **1 h**) | 60 s < 1 h ✓ |
| Sidecar → application in the same pod | `DestinationRule` `connectionPool.http.idleTimeout` **60 s** | application keep-alive timeout **75 s** | 60 s < 75 s ✓ — note Node.js's default keep-alive is 5 s, which must be raised |
| Caller's sidecar → callee's sidecar | `idleTimeout` **60 s** | Envoy default 1 h | ✓ |
| Sidecar → remote east-west gateway NLB | TCP keep-alive probes every **60 s** (`connectionPool.tcp.tcpKeepalive.time: 60s`) | NLB TCP idle timeout **350 s** | probes keep cross-region connections warm, avoiding the 304 ms cold EU checkout ([`X-05`](11-cross-cluster-connectivity-gateways-and-identity.md)) |
| `eta-svc` → partner API | client idle timeout **90 s** | partner's documented 120 s | ✓ |

Cross-region warm-connection arithmetic, from doc 01: a warm EU checkout spends 152 ms in
round trips, a cold one 304 ms. With TCP keep-alive at 60 s, an idle connection is never silent long
enough for the 350-second NLB timeout to close it.

| Other timeouts | Copperline value | Why |
|---|---|---|
| Route timeout, edge routes | **15 s** | longest acceptable customer wait for a checkout step |
| Route timeout, internal calls | p99.9 of the callee × 2, and always **less than the caller's own timeout** | the caller must not give up before its callee; deeper calls get shorter timeouts |
| `perTryTimeout` | about half of the route timeout | leaves time for the one retry |
| Max connection duration for long-lived HTTP/2 or gRPC connections | **10 minutes** (`connectionPool.tcp.maxConnectionDuration`) | connections end and re-balance after scale-out | [`S-04`](04-services-kube-proxy-and-ebpf-dataplanes.md) |

### Retries and outlier detection (docs 08 and 12)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| Retry layers | **one** — the caller's sidecar | three layers of 3 attempts is 27 attempts at the bottom; one layer of 2 is 2 | applications must not add their own retries on the same errors | [`M-03`](08-service-mesh-mtls-and-l7-traffic.md), [`R-05`](12-multi-cluster-traffic-failover-and-locality.md) |
| Retry `attempts` | **1** | caps amplification at 2×; `CS-6`'s two retries settled near 2× demand anyway, and with less benefit | some transient errors reach callers | same |
| `retryOn` | `connect-failure,refused-stream,unavailable,cancelled`; add `503` / `retriable-status-codes` only for idempotent routes whose 503 is not overload | retrying overload adds load to the overloaded | — | same |
| Retry budget on high-fan-in services | **20%** of active requests (Envoy `retry_budget`, via `EnvoyFilter`) | retries cannot exceed a fixed share of traffic, whatever the error rate | an `EnvoyFilter` to keep working across upgrades | `CS-6` |
| Outlier detection `consecutive5xxErrors` | **5** | doc 01's setting; enough to avoid ejecting on a single bad request | — | — |
| `interval` | **10 s** | evaluation frequency | — | — |
| `baseEjectionTime` | **30 s** | grows with each repeated ejection, so a host that keeps failing stays out longer | — | [`R-03`](12-multi-cluster-traffic-failover-and-locality.md) |
| `maxEjectionPercent` | **100** for services allowed to fail over; **lower (for example 50)** for services that must stay local | locality failover only happens when *all* local endpoints can be ejected; a lower cap keeps a no-failover service sending to its own endpoints | with 100, a bad health signal can eject everything | [`R-01`](12-multi-cluster-traffic-failover-and-locality.md), [`M-08`](08-service-mesh-mtls-and-l7-traffic.md) |

⚠️ Envoy also has a **panic threshold**: when too large a share of a group of endpoints is unhealthy,
it ignores health and sends to all of them. How this interacts with locality priorities differs
between versions — test your failover with a fault injection, do not infer it from the
configuration.

### Mesh scope and control plane (docs 08 and 10)

| Setting | Copperline value | Why this value | Cost | Prevents |
|---|---|---|---|---|
| `Sidecar` resource per namespace | egress hosts limited to observed dependencies plus `istio-system` | 210 MB → 45 MB per sidecar; about 23 nodes of memory per US cluster | must be generated from observed traffic and kept current, or new dependencies break | [`M-05`](08-service-mesh-mtls-and-l7-traffic.md) |
| `outboundTrafficPolicy` | **`REGISTRY_ONLY`** in `use1-pci`; `ALLOW_ANY` elsewhere | PCI scope requires known egress; elsewhere, unknown destinations should not break on day one | `use1-pci` must register every external host as a `ServiceEntry` | — |
| Port naming | every Service port named with its protocol (`http-`, `grpc-`, `tcp-`) or `appProtocol` set | protocol detection by sniffing is a guess; a wrong guess changes routing, retries and telemetry | — | [`M-07`](08-service-mesh-mtls-and-l7-traffic.md) |
| istiod replicas | **3**, one per zone, PDB `maxUnavailable: 1` | an istiod outage stops configuration and certificate issuance | — | [`M-06`](08-service-mesh-mtls-and-l7-traffic.md) |
| Remote secrets | one per remote cluster; token lifetime **90 days**, rotated by automation; alert **14 days** before expiry and when any remote cluster's sync status is not synced for 5 minutes | a lost watch freezes that cluster's endpoints silently | a rotation job | [`T-03`](09-why-multiple-clusters-and-the-topologies.md), [`G-03`](10-cross-cluster-service-discovery.md) |
| Decommissioning order | remove the remote secret everywhere **before** deleting the cluster | istiod keeps the last endpoints it saw | — | `CS-7` |
| DNS proxying | `ISTIO_META_DNS_CAPTURE: "true"`, `ISTIO_META_DNS_AUTO_ALLOCATE: "true"` | remote service names resolve without stub Services | pods without sidecars (jobs, host-network) cannot resolve remote names — they need a different path | [`G-02`](10-cross-cluster-service-discovery.md) |

### Locality, failover and residency (doc 12)

| Setting | Copperline value | Why this value | Prevents |
|---|---|---|---|
| Locality load balancing | **on** for all meshed services | cross-zone share from 67% to 8%: about $28,470 a month across three clusters | [`X-07`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Failover order | same zone → same cluster → other cluster in the same region → (only where allowed) other region | each step is further and more expensive; cross-region costs 76 ms per round trip | — |
| Residency for personal-data services in `euw1-prod-a` | `DestinationRule` `localityLbSetting.distribute` restricting `eu-west-1/*` to `eu-west-1/*` 100% | the default is to fail over to the next-nearest locality, including the US | [`R-04`](12-multi-cluster-traffic-failover-and-locality.md) |
| Cross-region failover allowed | only `eta-svc`, `catalog-read` and other services on a written list with no personal data | — | [`R-04`](12-multi-cluster-traffic-failover-and-locality.md) |
| Route 53 health checks | **shallow** (the ingress gateway's own readiness), 10 s × 3, TTL **60 s** | DNS failover only when the front door is down; back-end failures are handled by the mesh | [`R-06`](12-multi-cluster-traffic-failover-and-locality.md), `CS-6` |
| Failback | manual, or automatic only after **10 minutes** of continuous health | a cluster that recovers for 30 s and fails again must not pull traffic back | [`R-03`](12-multi-cluster-traffic-failover-and-locality.md) |
| N+1 capacity for gateways and the busiest services | sized for **27,000** edge requests/s at a 60% target in each US cluster | the survivor serves 83% instantly without this; with it, 100% for those tiers | [`R-02`](12-multi-cluster-traffic-failover-and-locality.md), [`N-08`](06-ingress-gateway-api-and-north-south-traffic.md) |

**N+1 sizing for the ingress gateway, derived.** 24 gateway pods carry 13,500 requests/s at the
60% CPU target, which is 562.5 requests/s per pod. To carry 27,000 at the same target:

```
Gateway pods needed:     27,000 ÷ 562.5                                = 48 pods
Extra pods per US cluster:   48 − 24                                   = 24
```

At Copperline's gateway sizing (2 vCPU per pod, introduced here) that is 48 vCPUs — three
`m6i.4xlarge` nodes per cluster.

### East-west gateways (doc 11)

| Setting | Copperline value | Why this value | Prevents |
|---|---|---|---|
| Replicas | at least **3**, one per zone, HPA on CPU, PDB `maxUnavailable: 1` | survives a zone; scales for failover traffic | [`X-04`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Sizing | for **failover** cross-cluster load, not steady state | in a US failover, the whole of one cluster's mesh failover traffic arrives through these pods | [`X-04`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Load balancer | **internal NLB**, IP targets, cross-zone load balancing **on**, health check on `15021` `/healthz/ready` | cross-zone avoids the imbalance of a client-side DNS skew; the readiness port reflects Envoy's real state | [`X-04`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Security groups | allow **15443** from every peer cluster's node range, and **15021** from the NLB | missing either is the most common cause of a new cluster that "cannot reach anything" | [`X-06`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Passthrough server | `Gateway` on 15443 with `tls.mode: AUTO_PASSTHROUGH`, hosts `*.local` | exposes all mesh services by SNI without terminating TLS | [`X-01`](11-cross-cluster-connectivity-gateways-and-identity.md) |

### Certificates and identity (docs 08, 09, 11)

| Setting | Copperline value | Why this value | Prevents |
|---|---|---|---|
| Root CA | offline in AWS Private CA, **10-year** validity, one trust domain `copperline.internal` | a root that rarely rotates, kept where no cluster can be compromised to reach it | [`T-02`](09-why-multiple-clusters-and-the-topologies.md) |
| Intermediate CA per cluster | **2-year** validity, rotated **yearly** | a rotation is practised every year, and an expiry is never less than a year away | [`X-03`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Workload certificates | **24 h** (Istio default), renewed well before expiry | a stolen key is useful for hours | [`M-09`](08-service-mesh-mtls-and-l7-traffic.md) |
| Root rotation overlap | trust bundle with both roots in **every** cluster, **verified at the sidecars**, before any intermediate changes; old root removed no sooner than **24 h** after the last intermediate change, plus 1 h for clock skew | every certificate signed under the old root has expired before the root is removed | `CS-5` |
| Alerts | intermediate expiry at **60 days**; trusted-root fingerprint differing between clusters; cross-cluster mTLS handshake failures from the probe pairs | mismatches are seen before a deploy turns them into an outage | [`X-03`](11-cross-cluster-connectivity-gateways-and-identity.md) |
| Clock sync | Amazon Time Sync on every node; alert on offset above **100 ms** | a node whose clock is ahead rejects new certificates as not yet valid | [`X-08`](11-cross-cluster-connectivity-gateways-and-identity.md) |

### Policy and egress (doc 07)

| Setting | Copperline value | Why this value | Prevents |
|---|---|---|---|
| Base policy shipped with every default-deny | egress UDP and TCP 53 to CoreDNS (and NodeLocal DNSCache's address); ingress from `monitoring` on metrics ports; ingress from the gateways the namespace uses | the three omissions that break namespaces silently | [`F-01`](07-network-policy-and-egress.md), [`D-04`](05-dns-inside-the-cluster.md), [`F-07`](07-network-policy-and-egress.md) |
| Cross-cluster authorization | mesh `AuthorizationPolicy` on SPIFFE identities, not NetworkPolicy pod selectors | traffic from another cluster arrives from the east-west gateway pod | [`F-08`](07-network-policy-and-egress.md) |
| NAT gateways | **one per zone**, each zone's private route table pointing at its own | a single NAT gateway is a zonal single point of failure and concentrates the per-destination port limit | [`F-05`](07-network-policy-and-egress.md) |
| NAT addresses for a busy single destination | add secondary Elastic IPs to the NAT gateway when in-flight connections to one destination exceed **50%** of 55,000 | each address adds 55,000 connections to that destination | [`F-05`](07-network-policy-and-egress.md) |
| Partner allow-lists | list **every** NAT address, including secondary ones, before they are used; alert on changes to NAT addresses | a new address the partner does not know looks like an outage | [`F-06`](07-network-policy-and-egress.md) |

**Why the NAT threshold is 50%.** `eta-svc` normally holds 432 partner connections per US cluster
(144 per NAT gateway). If the partner slows to 25 s and all three zones route through one NAT gateway,
Little's Law gives 2,400/s × 25 s = 60,000 connections on one address — over 55,000. Alerting at half
the limit leaves time to add addresses or shed load before the hard failure.

---

## Part 2 — Checklists

Each checklist item is phrased as a question with a yes-or-no answer and names the doc that explains
it. Every command shown names its cluster with `--context`.

### Checklist: a new cluster

**Addressing**
- [ ] Is the pod subnet per zone sized for the failover peak in the busiest zone, with 30% headroom?
  (doc 03; derivation in Part 1)
- [ ] Is the node range unique among all clusters and routed by the Transit Gateway? Is the pod range
  documented as overlapping (gateway model) or unique (flat model)? (doc 09)
- [ ] Are pod subnets prefix-only, with no individual secondary addresses? (`P-02`)

**Dataplane**
- [ ] Is the MTU set to the smallest path any of this cluster's traffic will take? (`P-04`, `X-02`)
- [ ] Is ICMP "fragmentation needed" allowed in node and gateway security groups?
- [ ] Do the CNI and kube-proxy (or its replacement) match the version and mode of the other clusters,
  or is the difference written down? (`T-06`)
- [ ] Are conntrack alerts (count, `insert_failed`) in place per node? (`L-01`)

**DNS**
- [ ] NodeLocal DNSCache installed? CoreDNS replicas spread across zones with a PDB? (doc 05)
- [ ] Is the default `dnsConfig` (`ndots: 2`, `single-request-reopen`) injected for application pods?

**Mesh**
- [ ] Intermediate CA installed, chaining to the shared root; trusted roots verified at a test
  sidecar:

  ```bash
  istioctl --context <new-cluster> proxy-config secret deploy/<test-workload> -n <ns> -o json \
    | jq -r '.dynamicActiveSecrets[] | select(.name=="ROOTCA") | .name'
  ```
- [ ] Network label set on the cluster (`topology.istio.io/network`) and on its east-west gateway?
  (`G-04`)
- [ ] Remote secrets created **in both directions** with every existing cluster, with token expiry
  recorded and alerted? (`T-03`)
- [ ] `istioctl --context <each-cluster> remote-clusters` shows the new cluster as synced from every
  existing cluster?
- [ ] East-west gateway: replicas per zone, NLB with cross-zone on, security groups for 15443 and
  15021, passthrough `Gateway`? (doc 11)

**North-south**
- [ ] Pod readiness gates on in the gateway namespace? Gateway `preStop`, deregistration delay and
  grace period set as in Part 1? (`N-02`)
- [ ] Route 53 record with a shallow health check, and only added to the weighted set after a test at
  expected load?

**Policy and egress**
- [ ] NAT gateway per zone, each zone's route table pointing at its own? (`F-05`)
- [ ] Partners notified of the new NAT addresses before traffic is sent? (`F-06`)
- [ ] Base NetworkPolicy template available before any namespace enables default-deny? (`F-01`)

**Sameness**
- [ ] Cluster-scoped objects (admission policies, webhooks, mesh configuration) applied from the same
  repository as every other cluster? Nightly cross-cluster diff includes this cluster? (`O-01`)

### Checklist: a new cross-cluster flow

For each new flow — source workload and cluster → destination service and cluster — answer the three
questions of doc 09 separately.

**Name**
- [ ] How does the destination's name resolve in the source cluster: DNS proxy, a stub Service, or
  `clusterset.local`? Does it resolve for every source pod, including any without sidecars? (`G-02`)
- [ ] Does the namespace mean the same thing in both clusters? (`T-05`)

**Route**
- [ ] Does the source sidecar list the destination's endpoints as the remote gateway's address, not as
  pod addresses? (`G-04`)

  ```bash
  istioctl --context <source-cluster> proxy-config endpoints deploy/<source> -n <ns> \
    --cluster 'outbound|<port>||<service>.<namespace>.svc.cluster.local'
  ```
- [ ] Is the largest request and response on this flow tested across the path? Is it below the path's
  MTU in a single packet, or does it work with Path MTU Discovery? (`X-02`)
- [ ] What is the round trip, and how many sequential calls does one user action make? Is the
  connection kept warm? (`X-05`)
- [ ] What does the flow cost per month in cross-zone, cross-region and Transit Gateway processing
  charges? (`X-07`)

**Identity**
- [ ] Is the destination's `AuthorizationPolicy` written for the source's SPIFFE identity? Is any
  NetworkPolicy at the destination written for the gateway, not the source pod? (`F-08`)

**Failure behaviour**
- [ ] When the destination cluster is unavailable, what happens: fail, degrade, or fail over? Is that
  allowed for this data (residency)? (`R-04`)
- [ ] Is there a probe for this flow (handshake and large payload) that alerts per pair?
- [ ] Are retries for this flow in one layer, with a budget? (`R-05`)

### Checklist: a mesh or CNI upgrade

- [ ] Is the upgrade rolled **one cluster at a time**, with a soak period between clusters, never all
  clusters in one change? (`O-04`)
- [ ] Is the order least critical to most critical — `euw1-prod-a` or one US cluster first,
  `use1-pci` last — and is the version skew between clusters during the rollout supported by the
  mesh's documented skew policy? (`T-06`)
- [ ] For Istio, is a revision-based (canary) control-plane upgrade used, so workloads move to the new
  istiod namespace by namespace?
- [ ] For the CNI, is the DaemonSet rolled with a small `maxUnavailable`, and are pods being created
  successfully on upgraded nodes before continuing? (`P-03`)
- [ ] Are cross-cluster probes (handshake and large payload) green from and to the upgraded cluster
  before the next cluster starts?
- [ ] Have changed defaults been reviewed — for example a new default for protocol detection,
  retries, or DNS capture — and either accepted in every cluster or pinned?
- [ ] Is there a tested rollback, and does it work for workloads that already restarted onto the new
  version?
- [ ] After the last cluster: does the nightly cross-cluster diff show no unintended differences?

### Checklist: a failover game day

Run quarterly, **at peak**. Doc 01's dangerous numbers — 98% of prefixes, 83% instant capacity — only
appear at peak.

**Before**
- [ ] Written hypothesis: "`use1-prod-b` absorbs all US traffic, serving 83% within a minute and 100%
  within about four minutes, with no zone's pod subnet above 80%."
- [ ] Abort criteria agreed: for example US error rate above 2% for 3 minutes.
- [ ] Watchers assigned for each limit: prefixes per zone, gateway CPU, conntrack per gateway node,
  CoreDNS upstream rate, NAT ports, retry rate.
- [ ] Inventories compared: Route 53 records, cloud clusters, and mesh remote secrets list the same
  clusters. (`R-06`, `CS-7`)

**During**
- [ ] Shift front-door traffic by Route 53 weight; record when each client population moves.
- [ ] Inject a mesh-level fault for at least one service (eject its local endpoints) and confirm
  traffic goes **only** to permitted clusters — never to a cluster that should not exist, never across
  a residency boundary. (`R-01`, `R-04`)
- [ ] Record the time to full capacity, step by step (HPA, nodes, pods, gateway registration), and
  compare with doc 01's ≈ 230 s.

**After**
- [ ] Fail back with the hold-down timer; confirm no flapping. (`R-03`)
- [ ] For every limit that came within 20% of its maximum, file a change.
- [ ] Update doc 01's numbers (or your equivalent) with the measured values.

### Checklist: incident triage

The first ten minutes, from doc 13 and doc 16.

1. **Scope.** One cluster or several? One service or many? One zone? Break errors down by cluster,
   destination service, response flag and zone — per cluster, not summed.
2. **Name the flow.** Source workload and cluster, destination service and cluster, port and
   protocol, for one concrete failing request.
3. **Discriminating attribute.** What do failures share that successes do not — size, zone, node,
   source cluster, a fixed delay?
4. **What changed.** Deploys, policies, mesh configuration, certificates, node events — in this
   cluster — and did the same change reach the others?
5. **Walk the hops** with doc 14's commands until one is wrong. Ask what the control plane told it,
   and when.
6. **Before any mitigation that moves traffic**, check the destination's capacity (83% at peak for a
   US failover) and whether retries will multiply the load. (`R-02`, `R-05`)
7. **Never restart a shared component in every cluster at once.** (`O-03`)
8. **Name the context in every command.** (`O-02`)

   ```bash
   kubectl config current-context                     # check before anything that changes state
   kubectl --context use1-prod-b -n <ns> get pods -o wide
   ```
9. **Check the monitoring is still seeing the affected cluster** — missing series look like zero
   errors. (`O-06`, `CS-8`)
10. **After recovery, ask whether the cause exists in the other clusters**, and track any one-cluster
    fix as a change to be made everywhere. (`O-01`)

---

## Part 3 — The numbers worth remembering

From doc 01, with what each one is for. If you remember nothing else from the primer, these let you
redo most of its arithmetic.

| Number | Value | Use it to |
|---|---|---|
| Usable /28 prefixes in a /19 | **510** (512 − 2) | size pod subnets per zone |
| Addresses per node with 64 pods and 1 warm prefix | **80** (5 × 16) | convert nodes into prefixes |
| Nodes a /19 serves | **102** | know when a zone runs out |
| Prefix use at normal peak / failover | **49%** / **98%** | see why failover is where it breaks |
| Queries per lookup with `ndots:5`, A + AAAA | **4** (short name), **10** (external), **6.4** (Copperline mix) | estimate DNS load |
| VPC resolver limit | **1,024** packets/s per network interface | size CoreDNS or use node-local caches |
| conntrack default | **32,768 per CPU**, minimum 131,072 | check headroom per node |
| Internal calls per US cluster | **87,750/s**, 12 ms mean, **≈ 1,053** in flight | size pools and gateways |
| Cross-zone charge | **$0.02/GB** crossing (both directions) | price locality |
| Cross-zone cost, random vs locality | **$32,350** vs **$3,880** per month | justify locality |
| Cross-region round trip | **76 ms**; EU checkout **152 ms** warm, **304 ms** cold | budget latency, keep connections warm |
| MTU | **9,001** in a VPC, **8,500** across Transit Gateway | set the pod MTU |
| TCP payload in a full 8,500-byte packet | **8,448** bytes | find the size where hangs begin |
| Failover instant capacity | **22,500** of 27,000 requests/s (**83%**) | decide whether failing over is safe |
| Time to full capacity | **≈ 4 minutes** (230 s) | plan the gap |
| Route 53 failover | **30 s** detection + up to **60 s** TTL | estimate front-door failover time |
| Outlier detection | **5** errors, **10 s** interval | estimate mesh failover time |
| Endpoint propagation to every sidecar | **2–4 s** | set the `preStop` delay (10 s) |
| Sidecar memory, unscoped vs scoped | **210 MB** vs **45 MB** → about **23 nodes** per US cluster | justify `Sidecar` scoping |
| NAT gateway limit | **55,000** connections per destination per address | size egress for slow partners |
| Workload certificate lifetime | **24 h** | set root-rotation overlap |

---

## What to take away

1. **Every default here has a derivation; keep the derivation, not just the value.** When your
   numbers differ, redo the arithmetic.
2. **Size for failover in the busiest zone** — subnets, gateways, conntrack, NAT ports, DNS upstream.
   Normal peak is the easy case.
3. **Make the side that should give up first give up first**: clients before servers on idle
   connections, callers' sidecars before their callees, the pod after the last caller has stopped
   sending.
4. **Retries in one layer, at most one retry, with a budget.** Retries are load.
5. **Separate name, route and identity for every cross-cluster flow**, and test each with a probe.
6. **Apply every setting to every cluster from the same source**, and diff the clusters nightly.
7. **Rehearse failover at peak**, with the checklist, and update the numbers afterwards.

Back to the [README](README.md) for the full list of docs and the scenario index.
