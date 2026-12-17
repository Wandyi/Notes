# Observability for Kubernetes Networking

Doc 13 gave you a method and doc 14 gave you the commands. Both assume you already know roughly
where to look. This doc is about knowing that *before* you open a shell: which metrics, logs,
traces and flow records to collect at each hop, at what granularity, which of them lie during
which failures, and which alerts would have caught each of Copperline's eight case studies
(doc 17) before a customer noticed.

The guiding fact is uncomfortable. **The network almost never reports its own failures.** A full
conntrack table does not send an error to anyone; it drops a packet, and the application, several
seconds later, reports a timeout. An exhausted pod subnet does not page anyone; a pod waits in
`ContainerCreating`. A Path MTU black hole produces no error anywhere at all. The symptom always
appears in an application, and the cause sits in a component that kept quiet. Network
observability is the work of making those quiet components speak, at the granularity where their
limits actually are.

---

## Why granularity matters more than coverage

Doc 00 said every limit is per something. The same is true of every useful network metric: it is
useful only at the granularity of the limit it watches. A metric aggregated above that level
averages the one place that ran out together with all the places that did not.

Three examples from Copperline show how far an average can hide a failure.

### Pod addresses: per zone, not per cluster

During case study `CS-1`, `use1-prod-b` was doubling from 150 to 300 nodes and 45% of new nodes
were landing in `use1-az4` (doc 01). At the moment `use1-az4`'s pod subnet ran out:

```
use1-az4:      510 of 510 prefixes                                    = 100%
Other zones:   (300 − 135) nodes ÷ 2 ≈ 82 nodes each × 5 prefixes     ≈ 412 of 510 each = 81%
Cluster-wide:  (510 + 412 + 412) ÷ (3 × 510)                          = 1,334 ÷ 1,530 ≈ 87%
```

A cluster-wide gauge reads 87% — a yellow warning, the kind people look at tomorrow. The zone that
matters is at 100%, and 33 nodes in it cannot start a single pod. The only useful view is one line
per zone.

### Errors from one node: per node, not per cluster

Suppose one of `use1-prod-a`'s 150 nodes has a full conntrack table (`L-01`). It drops *new*
connections only; calls over already-open pooled connections still succeed. Copperline's
sidecars reuse connections heavily, and about **1 in 5** outbound calls needs a new connection
(introduced here, measured from `upstream_cx_total` against `upstream_rq_total`). So:

```
Calls from pods on that node:      87,750/s ÷ 150                       = 585/s
Calls needing a new connection:    585 × 1/5                            = 117/s  — these fail
Cluster-wide success rate:         1 − 117 ÷ 87,750                     ≈ 99.87%
That node's success rate:          1 − 117 ÷ 585                        = 80%
```

The cluster-wide success rate is 99.87%, comfortably above an alert threshold of 99.5%. Every
customer whose request touches a pod on that node has a one-in-five chance of a failed internal
call. Only a per-node view — success rate grouped by the *source pod's node* — shows it.

### Cross-cluster calls: per cluster pair, not per service

`payments-api` receives about 180 calls per second from the US clusters and 70 from the EU at
coinciding peaks (doc 01). If every EU call fails because of a cross-region problem (`X-02`,
`X-03`), `payments-api`'s own success rate, measured at the server, does not move at all: the
failing calls never reach it. Measured at the client, across all callers:

```
EU share of payments calls:        70 ÷ 250                             = 28%
payments-api success, server side: unchanged                            ≈ 100%
payments-api success, client side: 1 − 70 ÷ 250                         = 72%
EU → use1-pci success:                                                    0%
```

The server-side view says everything is fine. The client-side view says something is wrong. Only
the view grouped by **source cluster and destination cluster** says *what*.

So the rule for this whole doc: **every network metric gets, at minimum, a `cluster` label, and
whichever of `zone`, `node` and `source_cluster`/`destination_cluster` matches the limit it
watches.** Dashboards show those dimensions as separate lines or as a matrix, never as one number.

---

## How Copperline collects network telemetry

Each cluster runs its own Prometheus (scraping node exporters, kube-proxy or Cilium, CoreDNS, the
VPC CNI, istiod and the sidecars) and remote-writes to a central store. CloudWatch metrics for
AWS components (load balancers, NAT gateways, Transit Gateways) are pulled into the same store.
Envoy access logs and Calico flow logs go to the logging pipeline; Hubble flows from `use1-pci` go
to a restricted index because they are in PCI scope. Traces go to a central tracing backend via an
OpenTelemetry collector in each cluster. VPC Flow Logs go to S3, queried with Athena.

```mermaid
flowchart LR
    subgraph EACH["Each of the four clusters"]
        NE["node exporter:\nconntrack, ENA counters,\nTCP stats"]
        KP["kube-proxy or Cilium:\nsync time, drops"]
        CD["CoreDNS:\nqueries, rcodes, latency"]
        CNI["VPC CNI:\naddresses, prefixes"]
        IST["istiod and sidecars:\nrequests, flags, xDS"]
        PROM["Prometheus\nwith cluster label"]
        OTEL["OpenTelemetry collector"]
        NE --> PROM
        KP --> PROM
        CD --> PROM
        CNI --> PROM
        IST --> PROM
        IST -->|"access logs, spans"| OTEL
    end
    CW["CloudWatch:\nALB, NLB, NAT, TGW"] --> CENTRAL["Central metrics store"]
    PROM -->|"remote write"| CENTRAL
    OTEL --> LOGS["Logs and traces"]
    VFL["VPC Flow Logs in S3"] --> ATHENA["Athena"]
```

⚠️ The telemetry pipeline is itself networked, and it runs in the clusters it observes. A
NetworkPolicy that blocks Prometheus from scraping (`F-07`), or a broken remote-write path from one
cluster, makes that cluster's error series disappear — and a dashboard that sums errors shows an
absent series as zero. Doc 16 calls this `O-06`. Every alert in this doc that measures a rate of
bad things therefore has a companion that fires when the series is missing.

---

## The metrics that matter, hop by hop

For each hop: the signal, what normal looks like at Copperline, what it looks like when the
owning scenarios occur, and the alert, if any. Thresholds are derived, not picked.

### Address supply: the CNI plugin

**What to watch.** Free /28 prefixes per pod subnet — that is, per zone — and pods that fail to get
an address.

- The VPC CNI exports per-node gauges such as `awscni_total_ip_addresses` and
  `awscni_assigned_ip_addresses`. Summing them by zone (join on the node's
  `topology.kubernetes.io/zone` label) gives addresses held per zone. Dividing by 16 gives prefixes.
- The subnet's free count from AWS (`AvailableIpAddressCount`) counts free *addresses*, which
  over-states what the CNI can use when the subnet is fragmented (`P-02`). Copperline runs a small
  exporter that counts **free whole /28 blocks** per pod subnet, every minute.
- Pods failing sandbox creation: the kubelet emits `FailedCreatePodSandBox` events with the CNI's
  error text. Count them per zone.

**Normal.** 250 of 510 prefixes per zone at the US evening peak (doc 01), 49%.

**The alert that matters most is a projection, not a current value.** The danger is not today's
49%; it is the 98%–100% that failover brings. So Copperline alerts on *what usage would be if this
cluster had to double*:

```
Projected failover usage per zone  =  prefixes used in zone × 2 ÷ 510
Ticket when projected usage > 90%  →  prefixes used > 0.90 × 510 ÷ 2 ≈ 229
```

229 prefixes is about 46 nodes in one zone (229 ÷ 5). At its normal peak of 50 nodes per zone, every
US general cluster is already over that line. The alert fires every evening — and that is the
correct outcome, because it is telling the truth: **Copperline's US clusters cannot double inside
their current pod subnets.** It is a ticket for the platform team (add pod subnets, or a second
secondary range), not a page. Had it existed, it would have been open for months before `CS-1`.

The page-worthy alert is the event itself: any pod in `ContainerCreating` for more than 2 minutes
with a CNI address error, grouped by zone.

### The node: conntrack, ports, drops at the adapter

**What to watch.** From the node exporter, per node:

| Series | What it tells you | Copperline normal |
|---|---|---|
| `node_nf_conntrack_entries` ÷ `node_nf_conntrack_entries_limit` | conntrack fill | busiest node 140,000 ÷ 524,288 = 27% |
| `node_nf_conntrack_stat_drop` (rate) | packets dropped because the table was full (`L-01`) | 0 |
| `node_nf_conntrack_stat_insert_failed` (rate) | entries that could not be inserted, the signature of the parallel-lookup race (`D-02`) | a few per minute on busy nodes |
| `node_netstat_TcpExt_ListenOverflows` (rate) | connections dropped because a listen backlog was full (`L-04`) | 0 |
| `node_netstat_Tcp_RetransSegs` ÷ `node_netstat_Tcp_OutSegs` | retransmission ratio | under 0.1% |
| ENA allowance counters, from the node exporter's `ethtool` collector | packets dropped by the AWS adapter for exceeding per-instance limits: `pps_allowance_exceeded`, `conntrack_allowance_exceeded`, `linklocal_allowance_exceeded` | 0 |

**Alerts.**

- **conntrack fill above 75% on any node, for 5 minutes.** Why 75%: the busiest node normally sits
  at 27%; failover roughly doubles connections on the surviving cluster's nodes to about 54%; 75%
  leaves room above that for the burst that comes with a reconnecting fleet, and still fires before
  100%. Page if `node_nf_conntrack_stat_drop` is non-zero at all.
- **`linklocal_allowance_exceeded` increasing on any node hosting CoreDNS.** Any increase means DNS
  queries to the VPC resolver are being dropped (`D-06`). Page.
- **Retransmission ratio above 1% between a specific pair of zones or clusters.** A ratio that rises
  only on cross-region traffic is the classic sign of a path problem — including MTU (`X-02`),
  where retransmissions of large segments never succeed.

⚠️ `node_nf_conntrack_*` means nothing in `use1-pci`, where Cilium keeps its own connection tables in
eBPF maps. There, watch `cilium_bpf_map_pressure` for the connection-tracking maps (a value of 1.0
means full) and `cilium_drop_count_total` by `reason`.

### Name resolution: CoreDNS and the clients

**What to watch.**

| Series | Use | Copperline normal, per US cluster |
|---|---|---|
| `coredns_dns_requests_total` (rate, by `type`) | query volume; `A` and `AAAA` should be roughly equal | ≈ 26,240/s |
| `coredns_dns_responses_total` (rate, by `rcode`) | `NOERROR`, `NXDOMAIN`, `SERVFAIL`, `REFUSED` | NXDOMAIN ≈ 69% |
| `coredns_dns_request_duration_seconds` (histogram) | time CoreDNS takes per query | p99 under 5 ms for cluster names |
| `coredns_cache_hits_total`, `coredns_cache_misses_total` | cache hit ratio | ≈ 85% for upstream names |
| CoreDNS forward-plugin latency to the VPC resolver | upstream health | a few milliseconds |
| Application DNS lookup duration (Copperline's HTTP client library records it) | what clients actually experience | p99 under 20 ms |

**The misleading one is `NXDOMAIN`.** At Copperline, 69% of answers are `NXDOMAIN` all day, every
day, because of search-list expansion (doc 01, `D-01`). An alert on "NXDOMAIN ratio above 10%"
would fire permanently and teach everyone to ignore it. Alert instead on *change*: NXDOMAIN ratio
moving more than 10 percentage points from the same hour last week (a new service using a wrong
name, or a search-list change), and on `SERVFAIL` above 0.1%, which is never normal.

**The most valuable one is on the client side.** CoreDNS cannot see the five-second stall in `D-02`:
from CoreDNS's point of view, the lost query never arrived. The application can. Copperline's
client library records lookup duration in a histogram with a bucket boundary at 5 seconds; a
growing count above 5 seconds is a near-certain signature of the conntrack race or of upstream
drops, because 5 seconds is the C library's default retry timeout. That is the alert that would
have caught `CS-4` on its first evening.

### Service translation: kube-proxy and Cilium

**What to watch.**

- `kubeproxy_sync_proxy_rules_duration_seconds` — how long one rule sync takes. Copperline's p99 is
  1.1 seconds (doc 01). Rising steadily means more endpoints or more churn; it is a capacity signal.
- `kubeproxy_network_programming_duration_seconds` — the time from an endpoint change being made in
  the API server to that change being in a node's rules. This is the window in which nodes send
  traffic to pods that are gone (`S-03`, `S-05`). Alert if its p99 exceeds the pods' shutdown delay
  (doc 06 sets that at 15 seconds), because then requests can reach a pod after it has stopped
  accepting them.
- `kubeproxy_sync_proxy_rules_last_timestamp_seconds` per node — when that node last synced.
  A node whose value stops advancing while others continue has a stuck kube-proxy; that node
  alone is acting on old instructions.
- In `use1-pci`: `cilium_drop_count_total` by `reason` (policy denials, missing service backends,
  invalid packets), `cilium_endpoint_regeneration_time_stats_seconds` (how long it takes to apply a
  policy or endpoint change), and the agent's health.

### The mesh: requests, response flags, and the control plane

Istio's standard metric `istio_requests_total` is the richest network signal Copperline has,
because every request through a sidecar is counted with labels that include `source_workload`,
`source_cluster`, `destination_service`, `destination_cluster`, `response_code`,
`response_flags` and `reporter`.

**Use `reporter` deliberately.** Every request is counted twice: once by the client's sidecar
(`reporter="source"`) and once by the server's (`reporter="destination"`). Requests that never
reached the server — connection failures, no healthy upstream, cross-cluster drops — appear only
with `reporter="source"`. **Every error-rate panel for network problems uses `reporter="source"`**,
for exactly the reason the payments example above showed. Summing both reporters double-counts
successes and single-counts the failures that matter most.

**Group by `response_flags`.** The flags (doc 08, `M-04`; doc 14 has the table) tell you which
hop failed:

```promql
sum by (source_cluster, destination_cluster, response_flags) (
  rate(istio_requests_total{reporter="source", response_flags!="-"}[5m])
)
```

A rise in `UF` between one cluster pair is a connectivity or certificate problem on that path
(`X-01`, `X-03`, `X-04`, `T-02`). A rise in `UH` is endpoints being ejected or missing (`M-08`,
`R-01`, `G-03`). `NR` is configuration (`M-07`, `G-01`). `URX` and `UO` are retries and circuit
breakers reaching their limits (`M-03`, `R-05`).

**Watch retries as a ratio.** A retry that succeeds turns a failure into a success, so retried
failures do not show up in error rates at all — only in load and latency. Copperline enables the
per-cluster Envoy counters `upstream_rq_retry` and `upstream_rq_total` (through `proxyStatsMatcher`;
Istio does not collect them by default, as doc 14 warns) and graphs the ratio per destination
service. Normal is under 0.5%. A ratio that climbs to 10% means the destination is failing one
attempt in ten, and the callers are hiding it by sending more traffic — the beginning of `R-05`.

**Outlier ejections.** `envoy_cluster_outlier_detection_ejections_active` (also through
`proxyStatsMatcher`) counts endpoints currently ejected. A spike across many callers for one
destination is real failure; a steady low level for one endpoint is a bad pod; ejections of the
*east-west gateway endpoint* for a remote cluster mean that cluster has been dropped from the
caller's view entirely.

**The control plane.** From each istiod:

| Series | What it tells you |
|---|---|
| `pilot_xds` (by type) | connected proxies; a drop means sidecars lost their control plane (`M-06`) |
| `pilot_proxy_convergence_time` (histogram) | how long a configuration change takes to reach proxies; a rise means slow pushes (`M-05`, `G-05`) |
| `pilot_xds_pushes` (rate, by type) | push volume; a storm of EDS pushes follows churn in *any* cluster in a multi-primary mesh |
| `pilot_total_xds_rejects` | configuration a proxy refused; should be 0 |
| `istiod_managed_clusters` (by `cluster_type`) | how many clusters this istiod is watching; at Copperline, 1 local and 3 remote |
| Certificate expiry of the istiod signing chain (`citadel_server_cert_chain_expiry_timestamp`, `citadel_server_root_cert_expiry_timestamp` in recent Istio versions) | how long until the intermediate or root expires (`X-03`, `M-09`) |

Alert when `istiod_managed_clusters{cluster_type="remote"}` is not 3 in any cluster, because a
missing remote cluster means endpoint updates from it have stopped (`T-03`), and when the signing
chain has less than 30 days left.

### North-south: the load balancer and the ingress gateway

From CloudWatch, per ALB (one per general cluster):

- `HTTPCode_ELB_5XX_Count` and especially `HTTPCode_ELB_502_Count` — errors the **load balancer
  itself** generated, because a target closed a connection, refused it or sent garbage. These are
  network-layer failures between the ALB and the ingress gateway (`N-01`, `N-02`).
- `HTTPCode_Target_5XX_Count` — errors the gateway (and services behind it) returned. A rise here
  is a problem inside the cluster.
- `UnHealthyHostCount`, `TargetConnectionErrorCount`, `RejectedConnectionCount`, `TargetResponseTime`.

Keeping ELB and target errors on separate lines is the whole trick: their sum tells you that
something is wrong; their split tells you which side.

From the ingress gateway's Envoy: `downstream_cx_active` (connections from the ALB), `downstream_rq_total`
by response code class, and the gateway pods' CPU. During failover each US gateway fleet's load
doubles (doc 01); the capacity alert is gateway CPU above 60% at normal peak, because 60% doubled
is above 100% (`N-08`).

### Cross-cluster: gateways, Transit Gateways, cluster pairs

- **East-west gateway NLBs.** `UnHealthyHostCount`, `ActiveFlowCount`, `NewFlowCount`, and the reset
  counters `TCP_ELB_Reset_Count` (resets the NLB generated, for example on idle timeout),
  `TCP_Target_Reset_Count` and `TCP_Client_Reset_Count`. A rise in ELB resets on the `use1-pci`
  east-west NLB is the signature of connections being cut by the load balancer's idle timeout —
  the reason EU checkouts go cold (`X-04`, `X-05`).
- **Transit Gateways.** `PacketDropCountBlackhole` and `PacketDropCountNoRoute`, per attachment.
  Any non-zero value after a change to routing is `X-06`. `BytesIn` and `BytesOut` per attachment
  are also how you see cross-cluster traffic volume move during failover.
- **Cluster-pair matrix.** The `istio_requests_total` query above, laid out as a 4 × 4 grid of
  source cluster by destination cluster, with success rate and p99 latency in each cell. Twelve of
  the sixteen cells are cross-cluster. At Copperline, three of those carry traffic every day (each
  general cluster to `use1-pci`), two carry traffic only during failover (between the US clusters),
  and two carry traffic only for EU's permitted failover services. The rest should be empty. **A
  cell that should be empty and is not is a finding** — the `euw1-prod-a` → US cells for a personal
  data service are `R-04`, and a column for a cluster that no longer exists is `G-03` (`CS-7`).

### Egress: NAT gateways

`ErrorPortAllocation` per NAT gateway (any non-zero value is `F-05`), `ActiveConnectionCount`,
`PacketsDropCount`, and — easy to forget — `BytesOutToDestination` per gateway, compared across the
three zones. Three gateways should carry roughly a third each; one carrying everything means the
route tables send all zones through it.

The partner-call arithmetic from doc 01 gives a capacity alert: in-flight connections to one
destination through one NAT address must stay under 55,000. Copperline alerts on `eta-svc`'s
partner latency, because Little's Law makes latency the variable that moves: at 2,400 calls per
second per cluster, the 55,000 limit is reached through one NAT gateway when latency reaches
55,000 ÷ 2,400 ≈ 23 seconds, and through three evenly used ones at 3 × 23 ≈ 69 seconds. A partner
that slows to 25 seconds therefore exhausts a single NAT gateway and not three.

---

## Access logs: the record of one request

Metrics tell you a rate. When you need to know *which* endpoint a failed request went to and *why*
it failed, you need the access log.

Copperline turns on Envoy access logging through Istio's Telemetry API, mesh-wide, but only for
requests that failed or that carry a response flag — logging every one of 87,750 calls per second
per cluster would cost more than it is worth:

```yaml
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: mesh-default
  namespace: istio-system
spec:
  accessLogging:
  - providers:
    - name: envoy
    filter:
      expression: "response.code >= 500 || response.code == 0 || response.flags != '-'"
```

Istio's default text format already includes the fields that matter for network debugging. A
failed EU payment call looks like this (wrapped for reading):

```
[2026-12-14T18:07:41.322Z] "POST /v1/authorize HTTP/1.1" 503 UF,URX
  upstream_reset_before_response_started{connection_failure,TLS_error:|268435581:SSL_routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED}
  - "-" 2214 0 1503 - "-" "checkout-svc/4.18" "0c7e...-a91f" "payments-api.payments.svc.cluster.local:8443"
  "10.40.7.212:15443" outbound|8443||payments-api.payments.svc.cluster.local
  - 172.20.94.3:8443 100.64.22.17:48812 - default
```

Reading it left to right: the request, the status `503`, the **response flags** `UF,URX`
(connection failed, retries exhausted), the **failure reason** (the server's certificate did not
verify), bytes received and sent, duration (1,503 ms, including retries), the **authority**
requested, the **upstream host** chosen (`10.40.7.212:15443`, `use1-pci`'s east-west gateway NLB),
and the **upstream cluster** (Envoy's name for the destination service and port). That one line
names the hop (the TLS handshake with the remote side) and the cause (an untrusted issuer) — the
first log line of `CS-5`.

**What access logs cannot do.** A request that never reached any sidecar — because DNS failed, or
the application timed out before connecting — leaves no access log at all. The absence of logs is
information too.

---

## Traces across clusters

Distributed tracing records, for one customer request, every service call it caused, as a tree of
**spans** (one span per operation, with start time, duration and attributes). It answers "where did
the time go?" across services — and across clusters.

Copperline's services propagate the W3C `traceparent` header; every sidecar emits a span for each
request it handles, tagged with its cluster. Three facts about tracing across clusters matter for
debugging:

1. **The east-west gateway does not appear as a span.** In `AUTO_PASSTHROUGH` mode (doc 11) the
   gateway forwards encrypted bytes without decrypting them; it cannot read the trace header, so it
   creates no span. A cross-cluster call therefore shows as a client span in `euw1-prod-a` and a
   server span in `use1-pci`, with a gap between the client span's start and the server span's
   start. **That gap is the network path**: the Atlantic, the Transit Gateways, the NLB in front of
   `use1-pci`'s east-west gateway, and the gateway itself. For a warm EU payment call it is about 38 ms, one direction of the 76 ms round trip; if it grows
   to hundreds of milliseconds, the time went to connection setup (`X-05`) or retransmissions
   (`X-02`), not to `payments-api`.
2. **Clocks in different regions disagree slightly.** Spans from two regions are positioned using
   two clocks. With normal time synchronisation (Amazon Time Sync) the error is well under a
   millisecond and does not matter; if a span ever *starts* before its parent, suspect a host with
   broken time synchronisation, which also breaks certificates (`X-08`).
3. **Sampling must be decided once.** Copperline samples 1% of traces at the edge and every service
   respects the decision in `traceparent`. If one cluster's collector sampled independently, cross-
   cluster traces would be missing their far half most of the time. Errors are additionally
   captured by tail-based sampling in each cluster's collector, so failing requests are kept even
   when the head decision dropped them.

---

## Flow records: who talked to whom

Flow records answer questions that request-level telemetry cannot, because they include traffic
that never became a request: refused connections, policy drops, traffic from un-meshed pods.

- **VPC Flow Logs**, with the custom fields listed in doc 14, are Copperline's source for
  cross-zone byte accounting (sum bytes where source and destination `az-id` differ — this is how
  the $32,350 a month in doc 01 was measured, and how the drop to $3,880 was verified) and for
  `REJECT` decisions by security groups.
- **Calico flow logs** in the general clusters record allow and deny decisions per flow with the
  policy name.
- **Hubble** in `use1-pci` records every flow with Kubernetes identities and a verdict; its metrics
  (`hubble_flows_processed_total`, `hubble_drop_total` by `reason`) feed Prometheus.

Flow records are delayed (minutes for VPC Flow Logs) and large. Use them to confirm and to account,
not to page.

---

## Synthetic probes: testing the paths nobody is using right now

Several of the most dangerous paths at Copperline carry no traffic most of the time: US cluster to
US cluster (used only during failover), EU to US for the permitted failover services, every path
with a payload large enough to exceed 8,500 bytes. A metric about real traffic says nothing about a
path with no traffic. A probe does.

Copperline runs a small prober Deployment in each cluster that calls an `echo` service in every
cluster, through the mesh, with two payload sizes:

```
Cluster pairs:            4 sources × 4 destinations                     = 16
Payload sizes:            1 KB and 16 KB                                 = 2
Probes per second:        16 × 2 × 1 per second                          = 32 probes/s  (introduced here)
```

The 16 KB probe is the important one. It exists because of `X-02`: a 1 KB request fits in one
packet below every MTU on every path; a 16 KB request needs segments larger than 8,500 bytes if the
connection's segment size was set from the 9,001-byte interfaces at each end. A 16 KB probe that
fails on the `euw1-prod-a` → `use1-pci` path while the 1 KB probe succeeds is an MTU black hole,
detected within a minute, with no customer involved. That probe would have caught `CS-2`.

Each probe records success, latency, and the TLS issuer it saw on the server certificate. An issuer
that differs from the expected intermediate for that cluster is a rotation in progress or gone wrong
(`X-03`).

---

## Dashboards: one row per hop, one column per cluster

A network dashboard that serves debugging follows the hop ladder from doc 13, top to bottom, with
one column per cluster (or one line per cluster in each panel), so that "is it the same in every
cluster?" is answered by looking across a row.

Copperline's **network overview** dashboard:

| Row (hop) | Panels | Grouped by |
|---|---|---|
| Addresses | free /28 prefixes; projected failover use; pods waiting on the CNI | zone |
| Node | conntrack fill (top 10 nodes); conntrack drops; ENA allowance drops; retransmission ratio | node, zone |
| DNS | queries by `rcode`; CoreDNS p99; client lookups over 5 s; upstream drops | cluster |
| Services | kube-proxy programming latency p99; nodes not synced in 2 minutes; Cilium drops by reason | node |
| Mesh | error rate by `response_flags` (`reporter="source"`); retry ratio; ejections; xDS convergence | source cluster, destination service |
| Cross-cluster | 4 × 4 success-rate matrix; 4 × 4 p99 matrix; probe results by size; east-west NLB resets | source cluster × destination cluster |
| Edge | ALB ELB 5xx versus target 5xx; gateway CPU | cluster |
| Egress | NAT port allocation errors; bytes per NAT gateway | zone |
| Telemetry health | samples received per cluster in the last 5 minutes | cluster |

The last row matters as much as any other: it is the only one that tells you that the rest of the
dashboard is lying because a cluster stopped reporting.

---

## The alerts that would have caught each case study

Each of doc 17's case studies was found, in the story, by a customer or by a person noticing
something odd. Here is the alert that would have found each one first, and why it works.

| Case study | Alert | Why it fires before customers notice |
|---|---|---|
| `CS-1` Promo-night failover: one zone runs out of pod addresses | Projected failover prefix use > 90% per zone (ticket); pods waiting on CNI > 2 min per zone (page) | the ticket fires months before, at normal peak; the page fires within 2 minutes of the first stuck node |
| `CS-2` The EU checkout that hung only for large baskets | 16 KB synthetic probe failing on a cluster pair while 1 KB succeeds | probes run on every path, every second, independent of real traffic |
| `CS-3` Errors on every deploy, in one cluster only | ALB `HTTPCode_ELB_502_Count` per cluster, annotated with deploy events; `kubeproxy_network_programming_duration_seconds` p99 above the shutdown delay | the split between ELB and target errors, per cluster, points at the termination race in the one cluster whose settings differ |
| `CS-4` The five-second DNS stalls | Client DNS lookups above 5 s; `node_nf_conntrack_stat_insert_failed` rising; `linklocal_allowance_exceeded` rising | CoreDNS cannot see lost queries; clients and the kernel can |
| `CS-5` An intermediate CA rotation in `use1-pci` | `UF` rate by cluster pair (`reporter="source"`); probe issuer mismatch; signing-chain expiry under 30 days | the per-pair view shows "all callers into `use1-pci`, from every cluster, failing TLS"; the expiry alert prompts a planned rotation instead of a rushed one |
| `CS-6` The failover that made things worse | Retry ratio > 5% for any destination; surviving cluster's gateway CPU > 85%; conntrack fill > 75% | retries hide failures from error rates but not from the retry ratio; the capacity signals show the surviving cluster saturating |
| `CS-7` The deleted cluster that kept receiving traffic | Traffic in the cluster-pair matrix to a `destination_cluster` not in the cluster inventory; `istiod_managed_clusters{cluster_type="remote"}` ≠ 3 | a column that should not exist is a finding regardless of its error rate |
| `CS-8` Default-deny breaks DNS in one namespace of one cluster | Per-namespace request rate compared with the same namespace in the sibling cluster; client DNS failure rate by namespace; Calico deny count by policy | the failure is local to one namespace in one cluster, so only a comparison across clusters and a per-namespace view see it |

---

## Metrics that mislead, and during which failures

Some metrics are not wrong, but answer a different question than the one you are asking. Each of
these has misled a Copperline on-call engineer at least once.

1. **Cluster-wide averages of per-zone limits.** Prefix use, NAT connections, gateway load. 87%
   cluster-wide was 100% in the zone that mattered (`CS-1`).
2. **Cluster-wide success rates.** One node failing one call in five moved the cluster to 99.87%
   (derived above).
3. **Server-side success rates for cross-cluster calls.** Calls that never arrive are invisible to
   the server. Use `reporter="source"`.
4. **Error rates while retries are on.** Successful retries convert failures into latency and load.
   Watch the retry ratio alongside the error rate.
5. **CoreDNS's own latency and success rate during a resolver problem.** A query dropped before
   CoreDNS, or a response dropped after it, is not in CoreDNS's metrics. Watch client lookup time.
6. **`NXDOMAIN` as an error.** At Copperline it is 69% of answers on a healthy day.
7. **Load balancer `HealthyHostCount` when targets fail open.** When every target fails its health
   check, an ALB sends traffic to all of them anyway; the healthy count reads 0 while traffic flows,
   or — with checks that test too little (`N-04`) — reads full while every request fails.
8. **`synced` in `istioctl remote-clusters`.** It describes the control-plane watch, not whether
   the data path to that cluster works (doc 14).
9. **A flat line at zero.** Zero errors from a cluster can mean zero errors or zero samples. Every
   error-rate alert at Copperline has a companion `absent()` alert on the same series, per cluster.
10. **Subnet `AvailableIpAddressCount`.** Counts addresses, not usable /28 blocks (`P-02`).

---

## SLOs for cross-cluster flows

A **service level objective (SLO)** is a target for the fraction of events that must be good over a
period — for example, 99.95% of calls succeed over 30 days. The **error budget** is the remainder:
the number of bad events you can afford. SLOs are usually set per service. For networks spanning
clusters, Copperline also sets them **per cross-cluster flow**, because a flow can fail while both
services at its ends are healthy.

Take the EU payments flow, `checkout-svc` in `euw1-prod-a` → `payments-api` in `use1-pci`, measured
at the client sidecar (`reporter="source"`).

**The objective.** 99.95% of calls succeed, and 99% complete within 400 ms, over 30 days. Why 400
ms: a warm call costs one 76 ms round trip (doc 01), `payments-api`'s own p99 is about 250 ms
(introduced here), and the remaining ~74 ms is margin for the gateway path and queueing. A cold
connection's extra 152 ms (two more round trips) would push a slow call over 400 ms — which is
deliberate: a rise in calls over 400 ms is how this SLO notices connections going cold (`X-05`).

**The budget.** EU payments calls peak at 70 per second (doc 01); averaged over the day they are
about 40% of peak, **28 per second** (introduced here):

```
Calls in 30 days:          28/s × 2,592,000 s                         ≈ 72,576,000
Allowed failures (0.05%):  72,576,000 × 0.0005                        ≈ 36,288 calls
```

**The alert.** Alerting on every failure is noise; alerting when the budget is spent is too late.
The standard approach is a **burn-rate** alert: page when failures are arriving fast enough to
spend a meaningful share of the 30-day budget in a short time. At a burn rate of 14.4 — failures
arriving 14.4 times faster than the budget allows — one hour consumes:

```
Budget consumed in 1 hour at 14.4×:   14.4 × 1 h ÷ (30 × 24 h)        = 14.4 ÷ 720 = 2%
Failure rate that means:              14.4 × 0.05%                     = 0.72% of calls
```

So Copperline pages if more than 0.72% of EU → `use1-pci` calls fail over the last hour *and* over
the last 5 minutes (the short window stops the alert firing for an hour after the problem is
fixed). A complete outage of the flow (100% failures) trips it within the 5-minute window.

The same pattern applies to each of the three daily cross-cluster flows (each general cluster to
`use1-pci`). The failover-only flows between US clusters have no steady traffic to measure; their
"SLO" is the synthetic probe's success, because a path that has not been exercised is the path that
fails during failover.

---

## When not to build all of this

If you run one cluster without a mesh, most of this doc reduces to four things: per-node conntrack
fill and drops, per-zone address supply, client-side DNS lookup duration, and load balancer errors
split into "generated by the load balancer" and "returned by targets". Those four cover the most
common single-cluster incidents. The cluster-pair matrix, synthetic probes between clusters,
remote-cluster health and cross-cluster SLOs are the cost of having more than one cluster — and
you should not pay for them before you have one.

---

## What to take away

1. **The network rarely reports its own failures.** The symptom appears in an application; the
   cause sits in a component that stayed quiet. Observability makes the quiet components speak.
2. **Measure each limit at its own granularity.** Per zone for addresses, per node for conntrack
   and adapter drops, per cluster pair for cross-cluster calls. A cluster-wide average turned 100%
   into 87% and a one-in-five failure into 99.87%.
3. **Use the client's view for network errors.** `reporter="source"` sees the calls that never
   arrived; the server's view cannot.
4. **Alert on projections for failover limits.** "Prefixes used × 2" fires at normal peak, months
   before the failover that would have exhausted the zone.
5. **Probe the paths with no traffic.** Failover paths and large-payload paths are invisible to
   metrics about real requests; a 16 KB probe per cluster pair finds an MTU black hole in a minute.
6. **Watch what hides failures.** Retries, fail-open health checks, NXDOMAIN-as-normal and absent
   series all make a broken network look healthy; each needs its own signal.
7. **Give cross-cluster flows their own SLOs.** A flow can fail while both services are healthy;
   burn-rate alerts on the flow catch it without paging on every lost call.

Next: [16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md),
which starts from a symptom, maps it to the scenarios that cause it, and covers the failures that
come from how people operate four clusters rather than from any single component.
