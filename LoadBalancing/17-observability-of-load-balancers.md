# Observability of Load Balancers

A load balancer is on the path of every request, which makes it the best place in the system to
observe what users experience — and, if you read it carelessly, the most misleading. It is the only
component that sees requests that never reached a backend: the ones it rejected, the ones it timed
out, the ones it sent to a connection that a backend had just closed. It is also the component whose
metrics are most often averaged into meaninglessness, because a load balancer's whole job is to merge
many backends into one, and a merged number hides the one backend that is broken.

This doc is about what to measure at the load balancer, layer by layer; which of those measurements
tell the truth during which failure, and which ones look reassuring while users suffer; where the
detail lives when a metric is not enough (access logs, and the fields in them that answer real
questions); and how to turn all of it into one dashboard, a short list of alerts, and service-level
objectives measured where the user's request actually lands. It uses Larkspur's data-centre HAProxy
tier, `lk-api-alb` and `lk-sync-nlb` throughout, and it has no scenario IDs of its own — it cites the
scenarios of the docs whose failures it helps you see.

The central idea:

> **Measure at the load balancer what only the load balancer can see — who generated each error,
> where each request's time went, and which backend and which zone handled it — because every
> backend's own metrics are blind to the requests that never reached it, and every aggregate hides
> the backend that is different.**

For the full AWS metric reference, Athena table definitions and the Auto Scaling side of triage, read
[`../AWSLoadBalancingAutoscaling/17-observability-and-triage.md`](../AWSLoadBalancingAutoscaling/17-observability-and-triage.md)
(its `O-…` IDs differ from this primer's; citations to it always name the collection).

---

## Why the backend's metrics are not enough

Start with the failure that doc 07 uses as its anchor. One of 120 `docs-api` pods dies at peak. For
the 20 seconds until the tuned health check removes it, the load balancer keeps sending it its share:

```
Requests sent to the dead pod:        350 req/s × 20 s           = 7,000 (doc 01)
What the dead pod's metrics report:                                nothing — it is dead
What the 119 live pods' metrics report:                            normal latency, no errors
What the load balancer saw:                                        7,000 failed requests
```

Every backend dashboard is green for the whole event. The only component that recorded those 7,000
failures is the load balancer — in its error counters, if they are split correctly, and in its access
log. The same is true of every failure in which the load balancer itself generates the response: the
keep-alive `502`s of `A-01`, the timeout `504`s of `A-03`, the `503`s of an empty target group in
`A-02`, the resets an NLB sends for a forgotten flow in `N-03`. Doc 16's `O-07` is the general
statement: load-balancer-generated errors are invisible in backend metrics.

So the first rule of load-balancer observability is that errors must be counted **at the load
balancer, split by who generated them**. The second rule is that every number must be available
**per backend and per zone**, because the load balancer's natural unit of reporting — the whole pool
— is exactly the unit that hides a single bad member.

```mermaid
flowchart LR
    C["Client"] -->|"1 connect, TLS, send"| LB["Load balancer node"]
    LB -->|"2 pick backend,\nforward"| B["Backend"]
    B -->|"3 response"| LB
    LB -->|"4 response"| C
    LB --- M1["Only the LB sees:\nconnections and resets from clients,\nLB-generated errors, LB-added time,\nwhich backend and zone was chosen"]
    B --- M2["Backend and LB both see:\nbackend response time and status"]
    C --- M3["Neither sees:\nDNS failures, clients that never\nconnected — use external probes"]
```

---

## What to measure at layer 4

A layer-4 balancer — Larkspur's four L4 nodes per data centre, or `lk-sync-nlb` — never sees a
request. Its vocabulary is **flows** (connections), **packets** and **resets**, and the questions it
can answer are about connection health, not application health.

### On a self-operated L4 node

Five measurements cover almost every layer-4 failure in docs 02, 03 and 10:

1. **Active flows** — entries in the connection table. Recall from doc 01: about 31,250 per L4 node
   at peak.
2. **New flows per second** — 2,600 new connections per second per data centre ÷ 4 nodes = **650 per
   node** at peak.
3. **Connection-table fill** — entries ÷ table size. This is not the same as active flows, because a
   table also holds entries for connections that have recently closed, for as long as the
   implementation keeps them. Assume (introduced here; check your implementation's timers) that a
   closed flow's entry is held for 120 seconds:

   ```
   Active flows per node:                         31,250
   Closed flows still held:  650 /s × 120 s     = 78,000
   Table entries:                                 109,250
   Share of the table that is closed flows:       78,000 ÷ 109,250   ≈ 71%
   ```

   A connection table sized for concurrency alone would be less than a third of what is needed. Watch
   the fill ratio, not the active count, and alert well before it is full (doc 02's `W-02`: a full
   table drops packets for new connections, silently).
4. **Dropped connection attempts** — SYNs dropped because a listen backlog or accept queue was full,
   or answered with SYN cookies because the half-open table was full (doc 02's `W-03`, `W-07`).
5. **Resets, by direction** — a rise in resets the node sends is a node problem (lost state, `F-03`,
   `F-04`); a rise in resets from backends is a backend problem.

On Linux, the counters behind those measurements:

```bash
# Connection tracking: entries in use and the table size (netfilter)
cat /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max
dmesg | grep -i 'table full'                    # "nf_conntrack: table full, dropping packet"

# Listen-queue overflows and SYN cookies since boot (watch the rate, not the total)
nstat -az TcpExtListenOverflows TcpExtListenDrops TcpExtSyncookiesSent

# Resets sent, and established connections reset
nstat -az TcpOutRsts TcpEstabResets

# IPVS-based L4 nodes: per-virtual-service connection and packet rates
ipvsadm -Ln --rate
```

Two views matter beyond the per-node numbers. **Balance across the L4 nodes**: ECMP should give each of
the four nodes about a quarter of the flows; a node with far more or far fewer points at an ECMP
hashing or route-announcement problem (doc 10's `R-03`, `R-06`). And **balance across the L7 nodes
behind them**: each HAProxy node should hold about 10,400 connections (doc 01); a node far from that
points at the L4 tier's consistent hashing (doc 03's `F-04`).

### On an AWS Network Load Balancer

The NLB publishes the same ideas as CloudWatch metrics in the `AWS/NetworkELB` namespace, per load
balancer and per Availability Zone:

| Question | Metric | Expected for `lk-sync-nlb` at peak |
|---|---|---|
| How many connections are open? | `ActiveFlowCount` (and `_TLS`, `_TCP`, `_UDP` variants) | ≈ 420,000 |
| How fast are connections opening? | `NewFlowCount` (and variants), a count per period | 29/s × 60 s ≈ 1,740 per minute |
| Who is resetting connections? | `TCP_Client_Reset_Count`, `TCP_Target_Reset_Count`, `TCP_ELB_Reset_Count` | a steady background from sleeping laptops |
| Are TLS handshakes failing? | `ClientTLSNegotiationErrorCount`, `TargetTLSNegotiationErrorCount` | low; spikes mean a client population or policy change (`T-05`) |
| How much data? | `ProcessedBytes` | ≈ 63 MB/s |
| Which targets are eligible? | `HealthyHostCount`, `UnHealthyHostCount` (per target group and zone) | 33 healthy, 11 per zone |

⚠️ The NLB does **not** publish flows per target. To see whether `sync-gw` instances are balanced —
the question behind `N-01`, `N-02` and doc 08's `C-02` — you must count connections on the instances
themselves (`ss -Htn state established '( sport = :443 )' | wc -l`) and publish that as a metric. For
a long-lived-connection fleet, **max ÷ median connections per instance** is the single most useful
number you can add; for Sync, doc 08's observed 19,800 against a planned 12,727 is a ratio of about
1.56.

The three reset counters are the NLB's version of "who generated the error", and they are easy to
misattribute (scenario O-10 in the [AWS load balancing collection](../AWSLoadBalancingAutoscaling/)):

- `TCP_Client_Reset_Count` — the client sent a reset. For Sync, a laptop waking on a new network and
  abandoning its old connection does this; a steady baseline is normal.
- `TCP_Target_Reset_Count` — a `sync-gw` instance sent a reset: a crash, a restart, a deploy that
  terminated instances with connections still open (`N-06`).
- `TCP_ELB_Reset_Count` — the NLB itself sent a reset, most often for a packet on a flow it had already
  forgotten after the idle timeout (`N-03`). A rise here after a client release is the first sign that
  the release made connections quieter than 350 seconds.

---

## What to measure at layer 7

A layer-7 proxy sees requests, so it can report the four signals that describe a request-serving
system — rate, errors, duration and saturation — and, crucially, split each one between itself and the
backend.

### Rate

Requests per second, per front door and per pool. For `lk-api-alb`, CloudWatch's `RequestCount` (use
the `Sum` statistic) should be about 60,000 × 60 = 3.6 million per minute at peak. Rate is also a
failure signal in its own right: a sudden drop with no rise in errors usually means the failure is
*upstream* of the load balancer (DNS, a CDN, the client's network), where no error counter can see it.

### Errors, split by who generated them

This is the split that matters most, and every load balancer offers it in some form:

| Generated by | ALB (CloudWatch / access log) | HAProxy (log) | Envoy (access log) |
|---|---|---|---|
| The backend | `HTTPCode_Target_5XX_Count`; `elb_status_code = target_status_code` | status with termination state `--` | status with no response flag |
| The LB, because the backend failed | `HTTPCode_ELB_502_Count`, `HTTPCode_ELB_504_Count`; `target_status_code = -` | `SH` (502), `sH` (504), `SC` (503) | `UC`, `UF`, `UT` |
| The LB, because no backend was eligible | `HTTPCode_ELB_503_Count` | `SC`, `sQ` (503) | `UH`, `UO` |
| The LB, because the client gave up | `460` in `HTTPCode_ELB_4XX_Count` | `CH`, `CQ`, `CC`, `CD` | `DC` |
| The LB, by policy | `403` (WAF), `463`, `464` | `PR` (403) | `NR` (no route) |

Reading the middle rows correctly is most of the work. A `502` or `504` is *counted* as a
load-balancer error but is usually *caused* by a backend: the keep-alive race (`A-01`, `C-01`), a
backend that crashed mid-request, a backend slower than the idle timeout (`A-03`). The load-balancer
column tells you where to look; the backend column alone would tell you nothing was wrong.

⚠️ On the ALB, the ELB-generated status-code metrics are published per load balancer and per zone, not
per target group (confirm the dimension list in your own console). CloudWatch can tell you
`lk-api-alb` generated 900 `502`s in a minute but not whether they came from `docs-api` or
`search-svc`. The access log can: it records the `target_group_arn` of every request.

### Duration, split into the load balancer's time and the backend's

A request's time at the load balancer divides into stages, and each product reports them differently.
The diagram aligns the ALB's three access-log fields with HAProxy's timers:

```mermaid
sequenceDiagram
    participant C as Client
    participant L as Load balancer
    participant B as Backend
    C->>L: request headers arrive
    Note over L: HAProxy TR — receiving the request
    Note over L: HAProxy Tw — waiting in a queue for a free backend slot
    Note over L: ALB request_processing_time covers this span
    L->>B: connect, unless a pooled connection is reused
    Note over L,B: HAProxy Tc — TCP connect to the backend
    L->>B: request forwarded
    Note over L,B: HAProxy Tr and ALB target_processing_time — until response headers arrive
    B-->>L: response headers
    Note over L: ALB response_processing_time — until headers start back to the client
    L-->>C: response headers and body
    Note over C,B: HAProxy Ta — total active time of the request, including the body transfer
```

The quantity you want is **load-balancer-added time** — everything except the backend's own
processing. On the ALB it is `request_processing_time + response_processing_time`, available only
from the access log; CloudWatch's `TargetResponseTime` is the backend's share
(`target_processing_time`). On HAProxy it is `Ta − Tr` for a request that completed, of which `Tw`
(queueing) and `Tc` (connection setup) are the parts that grow under trouble.

In a healthy system the load balancer's share is a millisecond or two. Recall doc 01's 45 ms mean
from the load balancer receiving a request to finishing the response; with `docs-api`'s 22 ms mean
service time, most of the remainder is network transfer to the client and the body, not proxy work. If
the load balancer's share grows from milliseconds to tens of milliseconds, something in the proxy is
saturated: CPU (TLS handshakes, doc 09's `T-02`), queueing for a backend slot, or connection setup to
backends because pooling stopped working (doc 08's `C-08`).

### Saturation: connections and queues

- **Connections.** `ActiveConnectionCount` and `NewConnectionCount` on the ALB (both count client and
  target sides, per AWS's description), `scur` (current sessions) per frontend and server on HAProxy.
  Expected for `lk-api-alb`: about 250,000 active client connections and 5,200 × 60 = 312,000 new
  connections per minute at peak.
- **Rejected connections.** `RejectedConnectionCount` on the ALB counts connections refused because the
  load balancer had reached a connection limit — the signature of a traffic step faster than the ALB
  can scale (doc 13's `E-02`). Any sustained non-zero value is worth investigating.
- **Queues.** HAProxy queues requests when every server in a backend is at its `maxconn`; `qcur` in the
  stats and `Tw` in the log show it. This is the load balancer's "surge queue", and it is the earliest
  saturation signal you have — requests queue before they fail. The Classic Load Balancer exposed
  this as `SurgeQueueLength` and `SpilloverCount`; the ALB has no equivalent metric, and its nearest
  substitutes are `RejectedConnectionCount` and rising `request_processing_time` in the log.

### Per-backend and per-zone views

Every number above needs two more cuts:

- **Per backend.** HAProxy reports every counter per server (`show stat`), so this is free. The ALB
  reports target-side metrics per target group, never per target — `RequestCountPerTarget` is a
  *group average*. Per-target views come from the access log's `target:port` field, or from the
  backends' own metrics.
- **Per zone.** ALB and NLB metrics carry an `AvailabilityZone` dimension. One zone with higher
  latency or errors (doc 16's `O-02`) disappears into the load-balancer-wide number; split by zone on
  every panel that matters.

---

## Which metrics mislead during which failure

Each of these is a real pattern: a metric that is accurate, that people watch, and that points the
wrong way during a specific failure. The derivations use Larkspur's numbers so you can see how large
the distortion is.

### Average latency improves while a backend is black-holing

A `docs-api` pod loses its connection to `search-svc` and returns `500` in 2 ms for every request. With
round robin it receives 1/120 of the traffic:

```
Mean target latency before:   22 ms
Mean target latency during:   (119 × 22 ms + 1 × 2 ms) ÷ 120   ≈ 21.8 ms   — slightly better
Error ratio:                  1 ÷ 120                           ≈ 0.83%
```

The latency panel improves during the failure. On a least-outstanding-requests pool such as
`render-svc`, the fast-failing instance attracts far more than its share (doc 05's `B-06`), so the
average drops further and the error ratio is many times 1/N. Watch errors per backend, and read
latency as percentiles of *successful* requests — and filter `-1` out of access-log latency fields, or
every failed request counts as a zero-millisecond success.

### `HealthyHostCount` is perfect during a gray failure

In the same example, `docs-api`'s `/healthz` is shallow by design (doc 07's `H-01`), so the broken pod
keeps passing it. `HealthyHostCount` stays at 120 and `UnHealthyHostCount` at 0 for the whole
incident. Health-check metrics answer "does the endpoint you probe respond?", not "is real traffic
succeeding?" — doc 07's `H-04`. Pair every health panel with a per-backend error-ratio panel, and use
passive detection where you can (HAProxy's `observe layer7`, Envoy's outlier detection, the ALB's
Automatic Target Weights).

### Backend error metrics are clean while users see `502`s

During `A-01`'s keep-alive race, every failed request is a `502` generated by the ALB.
`HTTPCode_Target_5XX_Count` is flat and `docs-api`'s own error rate is zero, because from the pod's
point of view it closed an idle connection and never received a request. Only
`HTTPCode_ELB_502_Count` and the access log show the failure. Any SLO or alert computed from backend
metrics alone misses it entirely.

### A one-minute error ratio hides a twenty-second failure

Return to the dead pod and its 7,000 failed requests. CloudWatch's finest standard resolution for these
metrics is one minute:

```
Requests in that minute at peak:      60,000 × 60                 = 3,600,000
Failed requests:                                                    7,000
Error ratio for the minute:           7,000 ÷ 3,600,000           ≈ 0.19%
```

A static alarm at 1% never fires, and that is arguably correct — the event costs a tiny fraction of an
error budget (derived below). But it means a pod that dies every few minutes in a crash loop can cost
thousands of requests per incident while staying below every threshold. Catch that with a
per-backend restart or error count, not with the pool's ratio.

### The load balancer's total hides a dead service

`auth-svc` carries 7% of `lk-api-alb`'s requests (doc 01). If it fails completely, the load balancer's
overall error ratio is 7% — high enough to notice, but a 7% problem sounds partial, and it is not: no
user can log in and every Sync agent's reconnect fails at the token check. A smaller service makes it
worse; a pool carrying 1% of traffic can fail entirely without moving the total past most thresholds.
Every pool behind a shared load balancer needs its own error ratio (from target-group metrics for
target-generated errors, from the access log for load-balancer-generated ones).

### `460` hides a latency problem among client errors

When Larkspur's mobile app gives up after 10 seconds, the ALB logs `460` and counts it in
`HTTPCode_ELB_4XX_Count`. A rising 4xx count is filed as "clients sending bad requests" and nobody is
paged; meanwhile it is measuring exactly how many users waited longer than they would tolerate
(`A-10`). Graph `460` separately, next to latency, never inside a 4xx total.

### Falling error counts can mean falling traffic

If DNS for `api.larkspur.example` breaks, error counts at the load balancer *fall*, because requests
stop arriving. Always alert on error **ratios**, and alert separately on request rate falling below
what the time of day predicts.

### An NLB's flow count stays flat while connections are wedged

In `N-07`, a `sync-gw` instance's event loop deadlocks. Its 12,727 connections stay open, so
`ActiveFlowCount` does not change. Bytes do change, but invisibly at fleet level:

```
Bytes lost from one wedged instance:     1 ÷ 33 of fleet traffic     ≈ 3%
Normal hour-to-hour variation in Sync bytes:                           larger than 3%
```

The signal exists only per instance: bytes or acknowledged heartbeats per instance, compared with its
connection count. Publish both from `sync-gw`.

The same patterns, as a reference:

| Failure | Metric that looks fine | Metric that tells the truth |
|---|---|---|
| One backend fails fast (`B-06`, `H-04`) | mean latency, `HealthyHostCount` | per-backend error ratio |
| Keep-alive race (`A-01`) | backend 5xx, backend dashboards | `HTTPCode_ELB_502_Count`, log `target_status_code = -` |
| Short pod outage | one-minute pool error ratio | per-backend error count, restarts |
| One service dies on a shared ALB | load-balancer-wide error ratio | per-target-group error ratio |
| Clients timing out (`A-10`) | 5xx metrics | `460` count, latency percentiles |
| Upstream (DNS, CDN) failure | error counts (they fall) | request rate against expected |
| One zone degraded (`O-02`) | load-balancer-wide numbers | the same metrics split by `AvailabilityZone` |
| Wedged long-lived-connection backend (`N-07`) | `ActiveFlowCount` | per-instance bytes and heartbeat acknowledgements |
| Idle-timeout resets (`N-03`) | target resets | `TCP_ELB_Reset_Count` |

---

## Access logs, and the fields that answer questions

Metrics tell you how many and how slow; logs tell you **which**. When a metric shows a problem, the
access log is where you find the backend, the path, the client network and the exact stage that
failed.

### ALB access logs

The ALB writes one line per request to S3, delivered in batches about every five minutes — so the log
is for diagnosis, not for live alerting. Enable it on every production ALB
(`access_logs.s3.enabled = true`). The fields, in order, and the question each one answers:

| Field | Answers |
|---|---|
| `type`, `time` | protocol (`http`, `https`, `h2`, `grpcs`, `ws`, `wss`) and when the response was sent |
| `client:port` | which client address connected — for `lk-api-alb`, the user's own address or their NAT |
| `target:port` | which backend handled it; `-` means none was chosen |
| `request_processing_time` | how long the ALB held the request before forwarding |
| `target_processing_time` | the backend's time to response headers; `-1` if it never responded |
| `response_processing_time` | how long the ALB took to start the response back |
| `elb_status_code` | what the client received |
| `target_status_code` | what the backend sent; `-` if it sent nothing |
| `received_bytes`, `sent_bytes` | request and response size — oversized cookies (`P-05`), large exports |
| `"request"`, `"user_agent"` | method, URL, client software — which app version is failing |
| `ssl_cipher`, `ssl_protocol` | which clients would break if you tightened the TLS policy (`T-05`) |
| `target_group_arn` | which pool — the only way to attribute ALB-generated errors to a service |
| `trace_id` | the `X-Amzn-Trace-Id` value, to join this line to the application's logs |
| `matched_rule_priority` | which rule routed it (doc 04's `P-08`, doc 14's rule set) |
| `actions_executed` | forward, redirect, fixed-response, authenticate, WAF |
| `error_reason` | populated for authenticate actions and Lambda targets (and some WAF failures); usually `-` otherwise |
| `classification`, `classification_reason` | desync-mitigation verdict (doc 04's `P-02`) |

⚠️ `-1` in the three timing fields is a signal, not a duration. AWS documents it as the ALB being
unable to dispatch the request, the target closing the connection before responding, or a malformed
request. A `502` with `target_status_code = -`, a real `target:port`, near-zero
`request_processing_time` and `target_processing_time = -1` is the keep-alive race of `A-01`. And
⚠️ `error_reason` is empty for most `502`s from ordinary targets — diagnose those from the timing
fields, not from a field that was never filled.

With the log in Athena (the AWS collection's doc 17 has the table definition — copy the parsing regex
fresh from AWS's documentation, because a stale one silently returns `NULL`s), three queries answer
most questions:

```sql
-- 1. Who generated the 5xx, for which pool, and did the target answer?
SELECT elb_status_code, target_status_code,
       regexp_extract(target_group_arn, 'targetgroup/([^/]+)/', 1) AS pool,
       CASE WHEN target_processing_time = -1 THEN 'no response' ELSE 'responded' END AS target_answered,
       count(*) AS n
FROM lk_api_alb_logs
WHERE day = '2026/11/17' AND elb_status_code >= 500
GROUP BY 1, 2, 3, 4 ORDER BY n DESC LIMIT 20;

-- 2. Which backends are worse than their peers? (per-target view CloudWatch cannot give)
SELECT target_ip,
       count(*) AS requests,
       sum(CASE WHEN elb_status_code >= 500 THEN 1 ELSE 0 END) * 1.0 / count(*) AS error_ratio,
       approx_percentile(CASE WHEN target_processing_time >= 0 THEN target_processing_time END, 0.99) AS p99_s
FROM lk_api_alb_logs
WHERE day = '2026/11/17' AND target_group_arn LIKE '%/docs-api/%'
GROUP BY target_ip ORDER BY error_ratio DESC LIMIT 10;

-- 3. How much time does the ALB itself add, and is it growing?
SELECT date_trunc('minute', from_iso8601_timestamp(time)) AS minute,
       approx_percentile(request_processing_time + response_processing_time, 0.99) AS lb_added_p99_s,
       approx_percentile(target_processing_time, 0.99) AS target_p99_s
FROM lk_api_alb_logs
WHERE day = '2026/11/17' AND target_processing_time >= 0
GROUP BY 1 ORDER BY 1;
```

### NLB access logs

An NLB produces access logs **only for TLS listeners** — one more reason doc 15 chose a TLS listener for
Sync. Each line describes one TLS connection, not a request: the listener, client and destination
addresses, `connection_time` (how long the connection lasted), `tls_handshake_time`, bytes in each
direction, `incoming_tls_alert` (a TLS alert the client sent, if any), the certificate chosen, the TLS
protocol version and cipher, and the ALPN negotiation. For Sync, the most useful query groups failed or
slow handshakes by client network: a customer whose TLS-inspecting proxy breaks agent connections
appears as one client address range with handshake failures and very short connections, long before
their help-desk ticket arrives. For TCP listeners, the substitute is VPC Flow Logs on the NLB's
network interfaces, which record flows but nothing about TLS.

### HAProxy logs: the five timers and the termination state

Larkspur's data-centre HAProxy nodes log every request with `option httplog`. A line looks like this
(wrapped at the arrow for reading):

```
203.0.113.50:51544 [17/Nov/2026:15:02:11.204] fe_api~ be_docs/docs-api-17
→ 0/0/1/21/23 200 2310 - - ---- 2480/2480/310/12/0 0/0 "GET /v1/documents/8812 HTTP/1.1"
```

Read it left to right: client address and port; when the request was accepted; frontend (`~` means
TLS); backend and server chosen; then the five timers in milliseconds; status; bytes sent; captured
cookies (none here); the **termination state** (`----`); five connection counters; two queue lengths;
the request line.

The timers, as `TR/Tw/Tc/Tr/Ta` in current versions:

- **`TR`** — time to receive the complete request headers.
- **`Tw`** — time spent waiting in HAProxy's queues for a free server slot.
- **`Tc`** — time to establish the TCP connection to the server.
- **`Tr`** — server response time: from sending the request to receiving complete response headers.
- **`Ta`** — total active time of the request, from the first byte received to the last byte sent.

Older log formats show `Tq/Tw/Tc/Tr/Tt`, where `Tq` included the connection's idle and handshake time
and `Tt` was the whole session. Either way, **`-1` means that stage never completed**, which is what
makes the timers diagnostic.

The **termination state** is the first two characters of the four-character field. The first says
what ended the session, the second what state it was in:

| State | Meaning | Status you usually see |
|---|---|---|
| `--` | completed normally | whatever the server sent |
| `cR` | client-side timeout before the full request arrived | `408` |
| `CR` | client aborted before sending the full request | — |
| `CH`, `CQ`, `CC` | client aborted while waiting for the server, the queue, or the connect | the ALB's `460` |
| `CD` | client aborted during the response body | `200` with truncated bytes |
| `SC` | server refused the connection or the connect failed | `503` |
| `SH` | server aborted before sending complete headers | `502` |
| `sH` | server-side timeout waiting for response headers | `504` |
| `sQ` | timed out in the queue waiting for a slot | `503` |
| `SD` | server aborted during the response body | truncated response |
| `PR` | the proxy blocked the request by policy | `403` |

Two more lines, decoded:

```
203.0.113.77:40112 [17/Nov/2026:15:02:14.881] fe_api~ be_search/search-svc-07
→ 0/0/1/-1/30002 504 194 - - sH-- 2511/2511/402/31/0 0/0 "GET /v1/search/q?term=nda HTTP/1.1"
```

`Tc = 1` (connected in a millisecond), `Tr = -1` (no response headers ever arrived), `Ta = 30002`
(30 seconds — the `timeout server` value configured on that backend, introduced here), state `sH`, so
HAProxy returned `504`. The server accepted the request and never answered: a slow or hung backend,
not a network problem.

```
10.30.4.12:55210 [17/Nov/2026:15:02:20.017] fe_render_int be_render/render-svc-31
→ 0/4200/0/1480/5681 200 48211 - - ---- 1904/1904/880/16/0 0/37 "POST /render HTTP/1.1"
```

In the data centres, `render-svc` sat behind an internal HAProxy backend with `maxconn 16` per server
to match its 16 slots (introduced here). `Tw = 4200`: this request waited 4.2 seconds in the queue
before a slot freed; the `16` in the counters is that server's concurrent connections (at its limit),
and the trailing `0/37` says 37 requests were waiting in the backend queue. Nothing failed — but `Tw`
was three times the render itself, which is the earliest possible warning that `render-svc` is out of
slots. A load balancer that queues tells you about saturation before anything errors; one that does
not (the ALB) tells you only after.

The five counters `2511/2511/402/31/0` are, in order: connections on the whole process, on this
frontend, on this backend, on this server, and the number of retries this request needed. A non-zero
last counter means HAProxy retried the connection — useful context for doc 08's `C-07`.

For Envoy, the equivalent is the `%RESPONSE_FLAGS%` field in the access log: `UH` (no healthy upstream),
`UF` (upstream connection failure), `UO` (overflow — a circuit breaker tripped), `UT` (upstream request
timeout), `UC` (upstream connection terminated), `URX` (retry limit exceeded), `DC` (downstream — client
— connection terminated) and `NR` (no route).

---

## A single-glance dashboard

A dashboard for a load balancer should be read top to bottom in the order of an investigation: is the
user experience within objective; if not, who is generating the errors; where is the time going; is
the pool eligible and sized; and which backend or zone is different.

```mermaid
flowchart TB
    R1["Row 1 — user experience\nerror-budget burn and p99 per front door"] --> R2["Row 2 — who generated errors\nLB 502, 503, 504 vs backend 5xx, 460 separate"]
    R2 --> R3["Row 3 — where the time goes\nbackend p50 and p99 per pool, LB-added time"]
    R3 --> R4["Row 4 — eligibility and capacity\nhealthy hosts min per pool and zone,\nanomalous hosts, rejected connections, LCU"]
    R4 --> R5["Row 5 — connections\nactive and new, NLB flows per zone,\nresets by sender"]
    R5 --> R6["Row 6 — the one that is different\ntop backends by error ratio,\nmax over median connections per instance"]
```

For Larkspur the panels, with the metric behind each and the value that should be on it at peak:

1. **Row 1.** API availability: `(HTTPCode_ELB_5XX_Count + HTTPCode_Target_5XX_Count) ÷ RequestCount`
   per minute, with a line for the error-budget burn rate (next section). API latency: p99
   `TargetResponseTime` per target group. Sync: `ActiveFlowCount_TLS` against the expected 420,000 at
   peak.
2. **Row 2.** `HTTPCode_ELB_502_Count`, `HTTPCode_ELB_503_Count`, `HTTPCode_ELB_504_Count` and
   `HTTPCode_Target_5XX_Count` stacked on one panel, so the split is visible at a glance; `460` (from
   the access log, or as a share of `HTTPCode_ELB_4XX_Count`) on its own panel next to latency.
3. **Row 3.** p50 and p99 `TargetResponseTime` for `docs-api` (expect about 22 ms mean, 180 ms p99),
   `search-svc`, `preview-svc`, `auth-svc`, and on `lk-render-int-alb` for `render-svc` (1.5 s mean,
   6.5 s p99). Load-balancer-added p99 from access-log query 3.
4. **Row 4.** `HealthyHostCount` with the `Minimum` statistic, per target group and zone (120 for
   `docs-api`, 11 per zone for `sync-gw`); `AnomalousHostCount` and `MitigatedHostCount` where
   weighted random is used; `RejectedConnectionCount`; `ConsumedLCUs` (about 648 at peak).
5. **Row 5.** `ActiveConnectionCount` and `NewConnectionCount` on the ALB; `ActiveFlowCount_TLS` per
   zone on the NLB (where `N-01`'s skew shows); the three `TCP_*_Reset_Count` metrics stacked.
6. **Row 6.** Per-backend error ratio for the worst ten targets (from access logs, or from the
   backends' own request metrics); max and median connections per `sync-gw` instance, published by
   the instances.

Keep the dashboard to these six rows. A panel that you cannot connect to a decision during an
incident is noise during an incident.

---

## Alerts, and which ones page

Page a human only for things that hurt users now and need a human to fix. Everything else is a ticket.
The cleanest way to decide is an error budget measured at the load balancer.

### The error budget, in requests

Take an availability objective of 99.9% of API requests over 30 days:

```
Requests in 30 days:     26,000 req/s average × 30 × 86,400 s   ≈ 67.4 billion
Error budget (0.1%):     67.4 billion × 0.001                   ≈ 67.4 million failed requests
The dead-pod event:      7,000 ÷ 67.4 million                   ≈ 0.010% of the budget
```

One pod dying costs a hundredth of a percent of the month's budget. That is why it should not page
anyone — the health check and the autoscaler handle it — and why an alert that fires on it is
training engineers to ignore pages.

### Burn-rate alerts

A **burn rate** is how fast you are spending the budget relative to spending it evenly over the window.
A burn rate of 1 uses exactly the whole budget in 30 days; a burn rate of 14.4 sustained for one hour
uses:

```
One hour as a share of 30 days:     1 ÷ 720                      ≈ 0.139%
At burn rate 14.4:                  14.4 × 0.139%                ≈ 2% of the budget in one hour
Error ratio that means:             14.4 × 0.1%                  = 1.44%
At peak, in requests:               60,000 × 0.0144              ≈ 864 failed requests per second
```

The common pair of alerts:

- **Page** when the error ratio exceeds 1.44% over the last hour *and* over the last five minutes (the
  short window makes the alert stop soon after the problem stops).
- **Page** when it exceeds 0.6% over six hours *and* over 30 minutes — burn rate 6, which spends
  6 × 6 ÷ 720 = 5% of the budget in six hours.
- **Ticket** at burn rate 1 over three days.

Compute the ratio at the load balancer, including both the load balancer's errors and the backends'.
In CloudWatch, metric math does it; `FILL(…, 0)` matters because the error metrics publish nothing in
a minute with no errors, and a missing numerator would otherwise make the whole expression missing:

```bash
aws cloudwatch put-metric-alarm --alarm-name lk-api-5xx-ratio-5m \
  --comparison-operator GreaterThanThreshold --threshold 0.0144 \
  --evaluation-periods 5 --datapoints-to-alarm 5 --treat-missing-data notBreaching \
  --metrics '[
    {"Id":"ratio","Expression":"(FILL(elb,0)+FILL(tgt,0))/req","ReturnData":true},
    {"Id":"elb","ReturnData":false,"MetricStat":{"Period":60,"Stat":"Sum","Metric":{
      "Namespace":"AWS/ApplicationELB","MetricName":"HTTPCode_ELB_5XX_Count",
      "Dimensions":[{"Name":"LoadBalancer","Value":"app/lk-api-alb/4e1a7c0d9b2f3a65"}]}}},
    {"Id":"tgt","ReturnData":false,"MetricStat":{"Period":60,"Stat":"Sum","Metric":{
      "Namespace":"AWS/ApplicationELB","MetricName":"HTTPCode_Target_5XX_Count",
      "Dimensions":[{"Name":"LoadBalancer","Value":"app/lk-api-alb/4e1a7c0d9b2f3a65"}]}}},
    {"Id":"req","ReturnData":false,"MetricStat":{"Period":60,"Stat":"Sum","Metric":{
      "Namespace":"AWS/ApplicationELB","MetricName":"RequestCount",
      "Dimensions":[{"Name":"LoadBalancer","Value":"app/lk-api-alb/4e1a7c0d9b2f3a65"}]}}}
  ]'
# Build the one-hour version the same way, and combine the two with a composite alarm
# (aws cloudwatch put-composite-alarm) so the page fires only when both are in alarm.
```

### The rest of the alert list

Beyond burn rate, a few conditions page because they precede user impact by minutes and a human can
act:

- **Page:** `HealthyHostCount` (minimum) reaches 0 for any target group referenced by a rule — the pool
  is failing open (`A-04`) or empty (`A-02`).
- **Page:** a pool's own error ratio crosses its burn threshold, even if the load-balancer total does
  not — the dead-`auth-svc` case above.
- **Page:** Sync's `ActiveFlowCount_TLS` drops by more than 10% within five minutes — 42,000 agents
  disconnected at once is a zone failure, an NLB problem or a mass `sync-gw` failure, and the reconnect
  storm at `auth-svc` follows (`C-03`).
- **Ticket:** `RejectedConnectionCount` non-zero; `460` rate rising week over week; `TCP_ELB_Reset_Count`
  stepping up after a client release (`N-03`); healthy hosts in one zone below the others (`N-01`);
  max ÷ median connections per `sync-gw` instance above about 1.3 (`N-02`, `C-02`); connection-table
  fill above about 60% on any L4 node (`W-02`); certificates within 30 days of expiry (`T-01`); the
  `lk-api-alb` rule count approaching 21 (`A-08`).

---

## Service-level objectives measured at the load balancer

The load balancer is the right place to measure an availability SLO because it counts both kinds of
failure — the backend's and its own — and every request that reached your infrastructure. Define the
indicators precisely:

- **Availability** for `api.larkspur.example`: the fraction of requests, over 30 days, whose
  `elb_status_code` is not a 5xx. Count `460` responses as failures only when the request had already
  waited longer than the latency objective, because otherwise a user cancelling a page is counted as an
  outage.
- **Latency**: the fraction of successful requests whose total time at the load balancer
  (`request_processing_time + target_processing_time + response_processing_time`) is under 300 ms,
  computed from the access log per pool, since a single objective across `docs-api` (22 ms mean) and
  `render-svc` (1.5 s mean) means nothing.
- **Sync connectivity**: the fraction of agent-minutes during which an agent held a working connection.
  The NLB can supply the numerator's shape (`ActiveFlowCount_TLS`), but not whether those connections
  are working; that needs `sync-gw`'s acknowledged-heartbeat counts per agent. An NLB-only SLO for Sync
  would have scored 100% during `N-07`.

Two limits keep a load-balancer SLO honest. It cannot see requests that never arrived — a DNS outage
or a broken CDN shows up as falling traffic, not failing traffic — so pair it with synthetic probes from
outside your network, aimed at paths that reach real backends. ⚠️ An uptime probe aimed at a
fixed-response path (`/status` on `lk-api-alb`, doc 14) measures only that the load balancer is up; it
stays green through a total backend outage. And it cannot see what happens after the response leaves:
a mobile client whose network drops the response counts as a success at the load balancer. For
Larkspur, both gaps are small next to what the load balancer catches that nothing else does.

---

## What to take away

1. The load balancer is the only component that sees requests that failed before reaching a backend.
   One dead `docs-api` pod costs 7,000 requests that no backend metric records; count errors at the
   load balancer or you will not see them.
2. Split every error by who generated it. On the ALB, `HTTPCode_ELB_5XX_Count` against
   `HTTPCode_Target_5XX_Count`; in HAProxy, the termination state; in Envoy, the response flags.
   `502` and `504` are generated by the load balancer and usually caused by the backend.
3. Split every latency into the load balancer's share and the backend's. On the ALB that needs the
   access log; on HAProxy, `Tw` and `Tc` are the parts that grow under saturation, and a queue that
   grows is the earliest warning you get.
4. Every aggregate hides the member that is different. Look per backend (access logs for the ALB,
   instance metrics for the NLB, per-server stats for HAProxy) and per zone, on every panel that
   matters.
5. Know which metric lies in which failure: average latency improves when a backend fails fast,
   `HealthyHostCount` is perfect during gray failure, `460` hides latency among client errors, error
   counts fall when traffic stops, and `ActiveFlowCount` stays flat while connections are wedged.
6. Access logs answer "which": `target:port`, the three timing fields with `-1` read as a signal,
   `target_group_arn`, `trace_id` and `matched_rule_priority`. `error_reason` is empty for most
   `502`s; do not wait for it.
7. An NLB publishes no per-target flow counts and produces access logs only for TLS listeners. For a
   long-lived-connection fleet, publish connections per instance yourself and watch max ÷ median.
8. Page on error-budget burn measured at the load balancer: 1.44% errors sustained for an hour
   spends 2% of a 99.9% monthly budget. One pod dying spends 0.01% and should page nobody.
9. Measure the SLO at the load balancer, pair it with external probes that reach real backends, and
   never let a fixed-response health path stand in for the service.

Next: [18-case-studies.md](18-case-studies.md), which walks eight incidents from mechanism to signal to
recovery to prevention — and shows, for each, which of these signals would have caught it first.
