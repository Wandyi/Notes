# Golden Defaults and Checklists — Every Setting With Its Reason

This is the reference doc. The rest of the primer explains why load balancers fail; this one collects
the settings Larkspur converged on after those failures, so that you can start from known-good values
instead of from each product's defaults. Every value has its reason next to it and cites the scenario
it prevents, because a setting you cannot justify is a setting someone will change under pressure
during an incident — usually in the wrong direction.

The organising idea:

> **A golden default is a measurement written down: each value below was derived from a request
> duration, a connection lifetime, a failure domain or a capacity, and when your numbers differ, the
> derivation — not the value — is what you should copy.**

Three warnings before the values:

1. **Re-derive, do not paste.** Drain times come from Larkspur's longest requests, connection limits
   from its failover load, timeouts from its latency distribution. The arithmetic is shown so you can
   redo it with yours.
2. **Product defaults are tuned to be safe for everyone, which makes some of them wrong for you.**
   Some are fine (the ALB's 60-second idle timeout). Some are wrong for almost every service (the
   ALB's 300-second deregistration delay; an ALB that fails open only at zero healthy targets). Some
   are wrong in ways that appear only during an incident (a health check that queries a database).
3. **If you are not sure of an option's name in your version, leave it out.** Every option below
   exists in the versions this primer assumes — HAProxy 3.x, Envoy 1.3x, NGINX 1.27+, Linux 6.x, AWS
   as of late 2026 — but check your own version's documentation before relying on any of them.

---

## HAProxy

### Global section

```haproxy
global
    log /dev/log local0
    maxconn 50000
    stats socket /var/run/haproxy.sock mode 600 level admin expose-fd listeners
    stats timeout 30s
    ssl-default-bind-options ssl-min-ver TLSv1.2
    ssl-default-bind-ciphersuites TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256
    hard-stop-after 30m
    close-spread-time 60s
```

Why each one:

- **`maxconn 50000`** — the per-process ceiling on concurrent connections. Size it from the failure you
  have chosen to survive, not from the normal day. Each `dc-west` node holds 10,400 client connections
  normally and 20,800 when `dc-east` fails (doc 11); add the reconnect burst of an L4 node failure —
  about 2,600 per HAProxy node in `CS-6` — and slow clients holding connections, and roughly double:

  ```
  Failover connections per node            20,800
  Reconnect burst per node                 + 2,600
  Margin for slow clients and skew         × 2           ≈ 47,000  → 50,000
  Worst-case buffer memory                 50,000 × 2 buffers × 16 KB   ≈ 1.6 GB
  ```

  HAProxy derives its file-descriptor limit from `maxconn`, so check that the service manager allows it
  (`LimitNOFILE` in systemd). ⚠️ Raising `maxconn` on a node that is already CPU-bound admits more work
  into a process that cannot finish what it has (`O-05`).
- **`stats socket ... level admin`** — the runtime API every runbook in doc 16 uses (`show stat`,
  `show servers state`, `set server ... state drain`). Mode 600 restricts it to root; `expose-fd
  listeners` lets a reload pass listening sockets to the new process without refusing connections.
- **TLS 1.2 minimum, TLS 1.3 suites** — measure who still negotiates older versions before tightening
  further; doc 09 found 0.3% of connections was 14 customers (`T-05`).
- **`hard-stop-after 30m`** — bounds how long an old process may live after a reload while it finishes
  long connections. Without it, a reload during a stream-heavy period leaves old processes for hours.
- **`close-spread-time 60s`** — spreads the closing of idle client connections on reload or shutdown
  over a minute instead of closing them all at once, which would be a reconnect burst of its own (doc 08).

### Defaults section

```haproxy
defaults
    mode http
    log global
    option httplog
    option dontlognull
    option http-keep-alive
    http-reuse safe
    retries 2
    retry-on conn-failure
    option redispatch 1
    timeout connect          3s
    timeout client           60s
    timeout http-request     10s
    timeout http-keep-alive  60s
    timeout queue            5s
    timeout server           30s
    timeout tunnel           1h
    timeout client-fin       30s
```

- ⚠️ **Every timeout carries a unit.** HAProxy reads a bare number as milliseconds: `timeout server 30`
  is 30 ms, a configuration that passes `haproxy -c` and fails every slow request on every node at once
  (`O-04`). Lint for it.
- **`option http-keep-alive` and `http-reuse safe`** — reuse back-end connections. One connection per
  request (`option httpclose`) capped every node at about 470 new connections per second to the
  `search-svc` VIP and failed 6% of searches on Monday mornings (`W-01`, `C-08`, `CS-5`). ⚠️ Before you
  turn reuse on, every backend's keep-alive timeout must exceed HAProxy's idle reuse window, or you
  inherit the `502` race (`C-01`).
- **`retries 2`, `retry-on conn-failure`, `option redispatch 1`** — retry only when the connection to a
  backend failed, which means the request provably never reached it, and retry on a *different* server.
  This is safe for every method. Do not add response-timeout retries unless every request on the route
  is idempotent; a retried `POST` performs the action twice (`P-06`).
- **`timeout connect 3s`** — a backend in the same data centre answers a SYN in well under a
  millisecond; 3 seconds covers one SYN retransmission and fails fast after that.
- **`timeout http-request 10s`** — the time a client may take to send complete request headers. Without
  it, slow clients hold connection slots indefinitely (`P-04`).
- **`timeout client 60s` and `timeout http-keep-alive 60s`** — idle client connections end after a
  minute, which is what gives the API its roughly 48-second mean connection lifetime (doc 01).
- **`timeout server 30s`** — must be shorter than the client SDK's 30-second request timeout minus the
  time spent before HAProxy, so that the inner layer gives up first (`C-06`). Doc 08 sets it to 25 s
  under the SDK's 30 s.
- **`timeout queue 5s`** — a request waiting more than five seconds for a server slot is better failed
  with a `503` than held.
- **`timeout tunnel 1h`** — applies once a connection is upgraded (WebSocket) or tunnelled; without it
  `timeout client`/`timeout server` would cut long streams after a minute.

### A per-request backend: `docs-api`

```haproxy
backend be_docs_api
    balance roundrobin
    option httpchk
    http-check send meth GET uri /healthz/ready ver HTTP/1.1 hdr Host docs-api
    http-check expect status 200
    default-server check inter 2s fastinter 500ms downinter 5s fall 3 rise 2 slowstart 60s maxconn 16 observe layer7 error-limit 10 on-error mark-down
    server-template docs-api 60 _docs-api._tcp.service.consul resolvers consul init-addr none
```

- **`balance roundrobin`** — `docs-api`'s requests wait on I/O, about 7.7 are in flight per pod, and
  round robin performs like least-loaded algorithms for it while being compatible with slow start
  (doc 05).
- **A shallow check path** — `/healthz/ready` answers "can this process serve a request" from local
  state only. It must never query the database (`H-01`, `CS-3`).
- **`fall 3 rise 2` every 2 s** — active checks remove a dead pod in about 6 seconds and admit one in
  about 4. `fastinter` and `downinter` probe faster while a server is changing state and slower while
  it is down.
- **`observe layer7 error-limit 10 on-error mark-down`** — passive detection: ten consecutive real
  errors mark a server down, about 30 ms at 350 requests per second on one node, about 120 failed
  requests across a site's 12 nodes (doc 07). This is the setting that makes HAProxy's detection two
  orders of magnitude cheaper than an ALB's.
- **`slowstart 60s`** — a server returning from down ramps its weight over a minute instead of taking a
  full share cold (`B-05`, `H-09`).
- **`maxconn 16` per server** — normally each HAProxy node has under one request in flight to each pod
  (`7.7 ÷ 12`); a cap of 16 never binds in normal operation and stops a stalled pod from absorbing
  unbounded concurrency. Excess requests wait in HAProxy's queue, bounded by `timeout queue`.
  ⚠️ `maxconn` is per HAProxy process: with N proxies in front of one backend, the backend sees up to
  N times it.
- **`server-template` with service discovery** — address pods individually rather than through a
  layer-4 VIP, so connections are spread over many destinations (`W-01`) and long-lived back-end
  connections are not pinned by a VIP (`C-08`).
- ⚠️ **No fail-open.** HAProxy answers `503` for everyone when every server is down (`H-07`). If a
  shallow check can still fail fleet-wide, add a `backup` server path that sends to the pool without
  checks, used only when all primaries are down.

### A slot-bound backend: `render-svc`

```haproxy
backend be_render_svc
    balance leastconn
    default-server check inter 2s fall 3 rise 2 slowstart 120s maxconn 8 observe layer7 error-limit 10 on-error mark-down
    timeout server 150s
    timeout queue 10s
```

- **`balance leastconn` with `maxconn` equal to slots divided by the number of proxies** — `render-svc`
  has 16 slots per instance; with an internal pair of HAProxy nodes in front, `16 ÷ 2 = 8` per node.
  Requests beyond that wait in HAProxy's queue and go to the first free slot anywhere, which makes the
  fleet behave like one queue instead of 27 separate ones (doc 05, `B-01`).
- **`timeout server 150s`** — above the longest synchronous render; exports longer than that belong on
  an asynchronous path (`C-04`).

### A hashed backend: in front of a cache

```haproxy
backend be_preview_cache
    balance uri
    hash-type consistent
    hash-balance-factor 125
```

- **`hash-type consistent`** — adding a 13th node moves about 7.7% of keys instead of 92.3% (`K-01`).
  It still overloads `render-svc` at peak; change membership at the trough (`K-02`).
- **`hash-balance-factor 125`** — bounded loads: no server takes more than 125% of the average (doc 06's
  value); excess spills to the next server on the ring. Spilled requests are cache misses, and a factor
  set too tight turns one hot key into a spillover cascade (`K-08`).

---

## Envoy

### A cluster with health checks, outlier detection, circuit breakers and connection limits

```yaml
clusters:
- name: docs_api
  type: EDS
  eds_cluster_config: { eds_config: { ads: {} } }
  connect_timeout: 1s
  lb_policy: ROUND_ROBIN
  round_robin_lb_config:
    slow_start_config: { slow_start_window: 60s }
  common_lb_config:
    healthy_panic_threshold: { value: 60.0 }
  health_checks:
  - timeout: 1s
    interval: 2s
    interval_jitter: 500ms
    unhealthy_threshold: 3
    healthy_threshold: 3
    no_traffic_interval: 60s
    http_health_check: { path: /healthz/ready }
  outlier_detection:
    consecutive_5xx: 5
    consecutive_gateway_failure: 3
    enforcing_consecutive_gateway_failure: 100
    interval: 5s
    base_ejection_time: 30s
    max_ejection_time: 300s
    max_ejection_percent: 20
  circuit_breakers:
    thresholds:
    - priority: DEFAULT
      max_connections: 512
      max_pending_requests: 128
      max_requests: 256
      retry_budget:
        budget_percent: { value: 10.0 }
        min_retry_concurrency: 3
  typed_extension_protocol_options:
    envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
      "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
      common_http_protocol_options:
        idle_timeout: 55s
        max_connection_duration: 600s
      explicit_http_config:
        http_protocol_options: {}
```

- **`healthy_panic_threshold: 60`** — Envoy's default is 50%. Doc 07 derives the right value as lying
  between the fleet's utilisation (below which survivors saturate) and the healthy fraction after the
  largest planned failure (two of three zones, about 67%). At `docs-api`'s 65% CPU target that window is
  two points wide; 60% assumes the 55% target doc 07 recommends.
- **`interval_jitter`** — spreads probes so many proxies do not probe in lockstep (`M-08`, `H-06`).
- **`consecutive_5xx: 5` and `consecutive_gateway_failure: 3` with enforcement on** — passive detection:
  about 14 ms and 5 failed requests at 350 per second (doc 07). ⚠️ Gateway-failure enforcement is off by
  default; turn it on explicitly.
- **`max_ejection_percent: 20`** — never above spare capacity, so a shared problem cannot eject the fleet
  into a death spiral (`H-08`). The default is 10%.
- **Circuit breakers sized from saturation, not from defaults.** Envoy's defaults (1,024 connections,
  pending requests and requests, and `max_retries` 3) are arbitrary. Derive yours. For an edge tier of 24
  Envoy nodes in front of `docs-api`:

  ```
  Normal in flight per node        42,000 ÷ 24 × 0.022 s           ≈ 39
  Fleet in flight at saturation    120 pods × 538 req/s × 0.022 s  ≈ 1,420
  Per node at saturation           1,420 ÷ 24                      ≈ 59
  max_requests                     ≈ 4 × saturation share          → 256
  ```

  It never trips in normal operation or moderate skew, and trips — fast `503` with the `UO` flag —
  when backends slow tenfold and in-flight requests would otherwise grow to hundreds per node.
- **`retry_budget` 10%** — replaces the `max_retries: 3` default, which silently disables retries at high
  request rates; caps the worst case at 1.1× per layer (`C-07`, `O-06`).
- **`idle_timeout: 55s` upstream** — the proxy closes idle back-end connections before the backend's
  65-second keep-alive does, so the proxy is always the side that closes (`C-01`).
- **`max_connection_duration: 600s` upstream** — pooled back-end connections are replaced every ten
  minutes, so back-end placement follows scale-outs (`C-08`).

### The listener side: ending long-lived client connections

```yaml
# inside the HttpConnectionManager
request_headers_timeout: 10s
common_http_protocol_options:
  idle_timeout: 60s
  max_connection_duration: 1800s
drain_timeout: 30s
```

- **`max_connection_duration: 1800s`** on the client side — HTTP/2 and gRPC clients are sent a `GOAWAY`
  after 30 minutes and reconnect, so a scale-out of the Envoy tier or of what is behind it takes effect
  within half an hour instead of whenever clients restart (`C-02`, `M-01`). `drain_timeout` gives
  in-flight streams time to finish.
- **`request_headers_timeout: 10s`** — the Envoy equivalent of HAProxy's `timeout http-request` (`P-04`).

---

## NGINX as a proxy: upstream keep-alive

```nginx
upstream docs_api {
    least_conn;
    server 10.20.4.11:8080 max_fails=3 fail_timeout=10s;
    server 10.20.4.12:8080 max_fails=3 fail_timeout=10s;
    keepalive 64;
    keepalive_requests 1000;
    keepalive_timeout 55s;
}

server {
    location / {
        proxy_pass http://docs_api;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_connect_timeout 3s;
        proxy_read_timeout 30s;
        proxy_next_upstream error timeout;
        proxy_next_upstream_tries 2;
    }
}
```

- ⚠️ **`proxy_http_version 1.1` and an empty `Connection` header are required.** Without them NGINX
  speaks HTTP/1.0 to the backend and closes every connection, and the `keepalive` line does nothing —
  the same one-connection-per-request problem as `option httpclose`.
- **`keepalive 64`** — idle connections cached *per worker process*, not in total. Size it so a worker
  rarely has to open a new connection at its normal request rate.
- **`keepalive_timeout 55s`** — shorter than the backend's 65-second keep-alive, for the same reason as
  Envoy's upstream idle timeout (`C-01`).
- **`proxy_next_upstream error timeout`** — the default; NGINX does not pass non-idempotent requests to
  the next server unless you add `non_idempotent`, and you should not.
- **`max_fails` and `fail_timeout`** — open-source NGINX's passive detection. It has no active health
  checks; if you need them, put them in front or use a product that has them.

---

## Linux sysctls for a load-balancer node

```bash
# /etc/sysctl.d/60-lb-node.conf
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_tw_reuse = 1
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_syncookies = 1
net.netfilter.nf_conntrack_max = 262144
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 60
```

- **`ip_local_port_range = 10240 65535`** — the ephemeral ports available for outgoing connections to
  backends. The default 32768–60999 is 28,232 ports, about 470 new connections per second to one
  destination at 60 seconds of TIME_WAIT (`W-01`). Starting at 10240 leaves room below for local
  listeners:

  ```
  Ports                       65535 − 10240 + 1          = 55,296
  Ceiling per destination     55,296 ÷ 60 s              ≈ 920 new connections /s
  ```

  This is relief, not a fix. The fix is connection reuse; the port range buys headroom while you get
  there.
- **`tcp_tw_reuse = 1`** — lets the kernel reuse a TIME_WAIT port for a new *outgoing* connection when
  TCP timestamps make it safe. Recent kernels default to 2 (loopback only). ⚠️ `tcp_tw_recycle` was
  removed from Linux in 4.12 and broke clients behind NAT when it existed; ⚠️ `tcp_fin_timeout` does
  *not* shorten TIME_WAIT, which is fixed at 60 seconds.
- **`somaxconn = 8192` and `tcp_max_syn_backlog = 8192`** — the accept queue and the queue of
  half-open connections. The default `somaxconn` is 4,096 on current kernels (128 on old ones). Size it
  for the largest burst you expect: an L4 node failure resets about 31,000 connections that reconnect
  in a second or two across 12 HAProxy nodes, about 2,600 per node; double for margin and round up to
  8,192. ⚠️ The application's own `listen()` backlog must be raised too (HAProxy's `backlog`, NGINX's
  `listen ... backlog=`), because the effective queue is the smaller of the two (`W-03`).
- **`tcp_syncookies = 1`** — the default; keeps accepting legitimate connections when the half-open
  queue is full during a SYN flood (`W-07`).
- **`nf_conntrack_max = 262144`** — only matters if connection tracking is active on the node, and on a
  load-balancer node it is better not to be: exempt service traffic with a `NOTRACK` rule in the `raw`
  table. If tracking is unavoidable, size it from connections plus tracked TIME_WAIT entries at the
  failover load:

  ```
  Client connections at failover           20,800
  Back-end connections (pooled)            ≈ 5,000
  New connections per second at failover   ≈ 433 (5,200 ÷ 12)
  TIME_WAIT tracked for 60 s               433 × 60                   ≈ 26,000
  Total                                    ≈ 52,000 × 4 margin        ≈ 208,000 → 262,144 (2^18)
  Memory                                   262,144 × ~300 bytes       ≈ 80 MB
  ```

  Set the hash table to about a quarter of the maximum (via `nf_conntrack_buckets` or the module's
  `hashsize`, depending on kernel) and alert at 70% full (`W-02`).
- **`nf_conntrack_tcp_timeout_time_wait = 60`** — the conntrack default is 120 seconds, twice the
  kernel's own TIME_WAIT; matching it halves tracked TIME_WAIT entries.

For an IPVS layer-4 node, add `net.ipv4.vs.sloppy_tcp = 1` with a consistent-hash scheduler (`-s mh`),
so mid-flow packets that arrive after an ECMP change are scheduled to the same layer-7 node rather than
reset (`F-03`, `CS-6`). Do not enable `sloppy_tcp` with a scheduler that chooses independently per
node; it only changes how the flow dies.

---

## AWS Application Load Balancer

### Load balancer attributes

```bash
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$LK_API_ALB_ARN" --attributes \
  Key=idle_timeout.timeout_seconds,Value=60 \
  Key=client_keep_alive.seconds,Value=3600 \
  Key=routing.http.drop_invalid_header_fields.enabled,Value=true \
  Key=routing.http.desync_mitigation_mode,Value=defensive \
  Key=routing.http.xff_header_processing.mode,Value=append \
  Key=deletion_protection.enabled,Value=true \
  Key=access_logs.s3.enabled,Value=true \
  Key=access_logs.s3.bucket,Value=lk-alb-logs-use1 \
  Key=access_logs.s3.prefix,Value=lk-api-alb \
  Key=zonal_shift.config.enabled,Value=true
```

- **`idle_timeout 60`** — the default, and right for `lk-api-alb`, whose longest legitimate request is
  well under it. The rule: longer than the slowest legitimate request, shorter than every target's
  keep-alive. `lk-render-int-alb` uses 150 s for long renders (doc 14's `A-03` stopgap), so its
  targets' keep-alive must exceed 150 s.
- **`client_keep_alive 3600`** — the default maximum life of a client connection. Lower it only if you
  need clients to reconnect periodically, for example to pick up new ALB nodes.
- **Header validation and `desync_mitigation_mode=defensive`** — refuse requests the ALB and a target
  could parse differently (`P-02`). Do not lower it to `monitor` to make one odd client work.
- **`xff_header_processing.mode=append`** — the ALB appends the client address it saw; targets must read
  `X-Forwarded-For` from the right, trusting only entries added by hops they control (`P-03`).
- **Deletion protection and access logs** — the ALB's DNS name is in other systems' configuration, and
  without access logs you cannot tell an ALB-generated `502` from a target's after the fact (`O-07`).
- **`zonal_shift.config.enabled`** — off by default; without it you cannot shift traffic away from a bad
  zone during exactly the gray failure where you need to (`O-02`).

### Listener

```bash
aws elbv2 create-listener --load-balancer-arn "$LK_API_ALB_ARN" --protocol HTTPS --port 443 \
  --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 --certificates CertificateArn="$CERT_ARN" \
  --default-actions Type=fixed-response,FixedResponseConfig='{StatusCode=404,ContentType=text/plain,MessageBody=not found}'
```

- **A TLS 1.3 + 1.2 policy** — list newer ones with `aws elbv2 describe-ssl-policies`, and change only
  after checking what your oldest clients negotiate in the access logs (`T-05`).
- **Default action is a fixed `404`.** A request that matches no rule should land nowhere, not on a real
  service, and a broken rule change should fail visibly (`P-08`).

### Target group attributes and health checks

```bash
# docs-api: round robin with slow start, short drain, fail open below half healthy
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_DOCS_API" --attributes \
  Key=load_balancing.algorithm.type,Value=round_robin \
  Key=slow_start.duration_seconds,Value=60 \
  Key=deregistration_delay.timeout_seconds,Value=15 \
  Key=stickiness.enabled,Value=false \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50

# render-svc: least outstanding requests, longer drain (slow start is not allowed with it)
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_RENDER" --attributes \
  Key=load_balancing.algorithm.type,Value=least_outstanding_requests \
  Key=deregistration_delay.timeout_seconds,Value=60 \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50

# health check for both
aws elbv2 modify-target-group --target-group-arn "$TG_DOCS_API" \
  --health-check-path /healthz/ready --health-check-interval-seconds 10 \
  --health-check-timeout-seconds 5 --healthy-threshold-count 3 \
  --unhealthy-threshold-count 2 --matcher HttpCode=200
```

- **`minimum_healthy_targets.percentage=50`** — the single most important non-default. With the default
  (fail open only at zero), the first target readmitted during recovery receives all 42,000 requests per
  second, 120 times its rating, and the fleet oscillates for as long as `CS-3` did. At 50%, any time
  fewer than half the targets are healthy the ALB routes to all of them, each at its normal 350 per
  second (doc 14, `H-02`). The cost: during a genuine partial failure some traffic reaches broken
  targets (`A-04`).
- **Deregistration delay 15 s for `docs-api`, 60 s for `render-svc`** — set by the longest request you
  will not cut off, not the default 300 s, which makes every deploy wait five minutes per batch for
  nothing (`A-09`). For `render-svc`, requests in flight are length-biased: the slowest 1% of renders are
  about 8% of those in progress (`C-04`).
- **Slow start 60 s on round-robin groups** — a new target's share ramps instead of arriving at full
  weight cold (`A-07`). ⚠️ It is accepted only with round robin, which is a real trade-off for
  slot-bound fleets like `render-svc` (doc 05).
- **Least outstanding requests for `render-svc`** — its heavy-tailed renders hold slots, and round robin
  wastes about a quarter of the fleet near peak (`A-05`, `B-01`). Pair it with alarms on per-target
  errors, because a fast-failing target attracts traffic (`B-06`).
- **Stickiness off** unless the application truly holds per-user state; it pins users through scale-outs
  and onto draining targets (`A-06`, `K-06`).
- **Health check 10 s / 5 s / 3 healthy / 2 unhealthy** — removes a dead target in up to 20 s (7,000
  failed requests for one `docs-api` pod) instead of 60 s (21,000); admits a new one in 30 s instead of
  150 s. The path is shallow (`H-01`).

### What the target must do

- **Keep-alive longer than the ALB's idle timeout** — 65 s behind a 60 s ALB. Node.js:
  `server.keepAliveTimeout = 65_000; server.headersTimeout = 66_000;`. Go: `IdleTimeout: 65 * time.Second`.
  NGINX as a target: `keepalive_timeout 65s;`. This prevents the `502` race (`C-01`, `A-01`, `CS-2`).
- **Shut down in order** — fail readiness, keep serving through a preStop delay that covers
  deregistration (15 s for `docs-api`), then stop accepting, finish in-flight work, close idle
  connections, exit, all inside the termination grace period (`C-05`, `O-01`).

---

## AWS Network Load Balancer

```bash
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$LK_SYNC_NLB_ARN" --attributes \
  Key=deletion_protection.enabled,Value=true \
  Key=dns_record.client_routing_policy,Value=any_availability_zone \
  Key=zonal_shift.config.enabled,Value=true

aws elbv2 modify-target-group-attributes --target-group-arn "$TG_SYNC_GW" --attributes \
  Key=load_balancing.cross_zone.enabled,Value=true \
  Key=deregistration_delay.timeout_seconds,Value=660 \
  Key=deregistration_delay.connection_termination.enabled,Value=true \
  Key=target_health_state.unhealthy.connection_termination.enabled,Value=true \
  Key=proxy_protocol_v2.enabled,Value=false

aws elbv2 modify-target-group --target-group-arn "$TG_SYNC_GW" \
  --health-check-protocol HTTP --health-check-port 8081 --health-check-path /healthz/ready \
  --health-check-interval-seconds 10 --healthy-threshold-count 3 --unhealthy-threshold-count 2
```

- **Cross-zone on for `sync-gw`** — with it off, zone shares follow client DNS behaviour: 46% in
  `use1-az1`, 17,564 connections per instance normally and over 23,000 after losing a zone. On, losing a
  zone leaves 19,091 per instance. Cost: about $2,210 a month in inter-AZ charges, more than twice the
  NLB (`N-01`, `N-08`). Fix the skew at the source (address shuffling in the agent) and revisit.
- **Deregistration delay 660 s with connection termination** — the NLB does not end existing connections
  when a target is deregistered; after 300 seconds about 12,465 of 12,727 are still open (`N-06`). So
  `sync-gw` drains itself over 600 seconds at about 21 reconnects per second, and the 660-second delay
  covers that drain plus margin; termination closes any stragglers.
- **An HTTP health check served by the same event loop as the traffic** — a TCP check proves only that
  the kernel accepts connections (`N-07`). The port shown is illustrative; use whatever port the
  service's readiness endpoint listens on.
- **PROXY protocol v2 only if the application parses it** — enabling it on one side and not the other
  breaks every connection (`N-10`, `F-06`).
- **Idle timeout** — a TCP listener's can be set from 60 to 6,000 seconds (the listener attribute
  `tcp.idle_timeout.seconds`); a **TLS listener's is fixed at 350 seconds**, so `lk-sync-nlb` stays at
  350 s. Keep a packet on every flow well inside that: Sync's 30-second heartbeat (`N-03`, `C-09`).
- **Client IP preservation** — for IP targets with TCP or TLS it is off by default. If you turn it on,
  target security groups must allow client addresses (`N-05`), and a target connecting to itself through
  the NLB fails about one time in 33 (`N-04`).

---

## Checklists

Each item names the scenario it prevents. An item you cannot tick is a scenario waiting to happen.

### A new service behind a load balancer

- [ ] The unit of work is written down: request or connection, and how long one lasts. If connections
      last longer than a scale-out can wait, a maximum connection age is configured (`C-02`).
- [ ] The health check answers only from local state and fails only for faults removing this backend
      fixes (`H-01`).
- [ ] Fail-open is a percentage (ALB `minimum_healthy_targets.percentage`, Envoy panic threshold), or the
      fail-closed behaviour is accepted in writing (`H-02`, `H-07`).
- [ ] The backend's keep-alive timeout exceeds the load balancer's idle timeout on that hop (`C-01`).
- [ ] Every inner timeout is shorter than the one outside it (`C-06`).
- [ ] Shutdown order is in the service template: preStop delay longer than deregistration propagation,
      grace period longer than delay plus drain, drain set by the longest request (`C-04`, `C-05`).
- [ ] The algorithm matches the work: round robin for I/O-bound short requests, least outstanding for
      slot-bound or heavy-tailed work (`B-01`); slow start or warm-up for cold starts (`B-05`).
- [ ] Retries live at one layer, only for idempotent requests or connection failures, under a budget
      (`C-07`, `P-06`).
- [ ] Capacity survives losing the largest failure domain at peak — one zone, one site, or one node —
      including the load balancer tier itself (`R-05`, `G-02`).
- [ ] The SLO is measured at the load balancer and counts load-balancer-generated errors (`O-07`).
- [ ] Per-backend and per-zone error rates are on the default dashboard (`O-02`).

### Migrating from HAProxy (or NGINX, or F5) to ALB or NLB

- [ ] Every directive in the old configuration is listed with its AWS equivalent or its new home;
      anything without one is a behaviour that will disappear (`E-06`).
- [ ] Specifically: one-connection-per-request (`httpclose`) was hiding backend keep-alive settings —
      check every backend's keep-alive against the ALB's idle timeout (`CS-2`).
- [ ] Specifically: retry-on-refused-connection was hiding shutdown ordering — fix deploy ordering
      before cutover (`C-05`).
- [ ] Passive outlier detection is gone: decide whether a mesh or client library takes it over, or accept
      7,000 failed requests per dead `docs-api` pod instead of about 120 (doc 13).
- [ ] Hashing on arbitrary keys, per-backend queues and connection limits, direct server return: each has
      a new home or a written acceptance.
- [ ] Health checks are re-read for depth; a deep check that was tolerable behind fail-closed HAProxy
      behaves differently behind a fail-open ALB (`CS-3`).
- [ ] Fixed addresses: anything customers allowlist goes behind an NLB with Elastic IPs, and the zones
      are chosen once (doc 15).
- [ ] The cutover is a ramp — weighted DNS 1%, 5%, 25%, 50%, 100% over days — with an LCU reservation in
      place before the large steps (Larkspur: 700 LCU for the cutover week, about $941) (`E-02`).
- [ ] Subnets for the ALB have room for it to scale (`E-04`); quotas on targets, rules and certificates
      are checked at doubled scale for blue/green (`E-05`).

### A long-lived-connection fleet

- [ ] Connection lifetime is measured, including its tail; per-instance connection count against
      instance age is a dashboard panel (`C-02`).
- [ ] A maximum connection age with jitter (Sync: 6 h ± 20%) bounds rebalancing (doc 08).
- [ ] Clients reconnect with uniform jitter sized for the worst event (instance loss: 0–30 s; fleet-wide:
      minutes) and back off exponentially with full jitter on failure (`C-03`).
- [ ] Reconnects do not depend on a central service at full rate — or that service sheds fast with a
      retry-later response (`auth-svc`, about 6,150 per second).
- [ ] The service drains itself on shutdown at a controlled rate; deregistration alone does not end
      connections (`N-06`).
- [ ] Heartbeat interval is below half of the shortest idle timeout on the path, including customers'
      NATs and the NLB's 350 seconds (`C-09`, `N-03`).
- [ ] Zone skew is measured and either absorbed (cross-zone on, or per-zone sizing) or removed at the
      source (`N-01`).
- [ ] Runbooks say: never restart hot instances to rebalance; shed at a rate (`O-08`).

### Adding or removing cache nodes

- [ ] The client uses consistent hashing (ring with 100–200 virtual nodes, rendezvous, or Maglev), not
      `hash mod N` — verified in the library's configuration, not assumed (`K-01`).
- [ ] Every caller hashes with the same key bytes, function, membership and order (`K-07`).
- [ ] The change is scheduled at the trough, and the expected miss rate after the change is computed
      against the capacity of the service behind the cache: at Larkspur's peak, 792 renders per second
      against 576 even with consistent hashing (`K-02`).
- [ ] The service behind the cache has not scaled down in proportion to the trough.
- [ ] The cache hit ratio is on the on-call dashboard, with an alert on a drop (`CS-1`).
- [ ] The rollback path is known: reverting membership restores the old mapping, whose data is mostly
      still on the old nodes.

### Before a known traffic event (onsale, launch, migration step, planned failover)

- [ ] The step is quantified: requests, new connections and handshakes per second at the load balancer,
      and how fast they arrive.
- [ ] If the step is faster than a managed load balancer scales (minutes), it is turned into a ramp
      (waiting room, weighted DNS) or met with reserved capacity confirmed in place hours ahead (`E-02`,
      `CS-7`).
- [ ] Every layer behind the load balancer is pre-scaled, not left to react.
- [ ] TLS session-ticket keys are shared across nodes (and sites, for a failover), so reconnecting
      clients can resume (`T-02`).
- [ ] The shedding plan exists, says what is shed first, and has been exercised under real overload.
- [ ] The control plane needed during the event is reachable if the thing you are protecting fails
      (`G-07`).

### Incident triage — the first ten minutes

- [ ] Who generated the errors? HAProxy termination state, Envoy response flag, ALB `elb_status_code`
      against `target_status_code` (`O-07`).
- [ ] How are they spread? Per backend, per load-balancer node, per zone, as rates (`O-02`).
- [ ] If every load-balancer node is failing: connection-level (capacity, `O-05`) or request-level
      (what is behind it)?
- [ ] If every backend is failing: what changed in the last hour — deploy, config push, scale event,
      cache membership (`O-01`, `O-04`, `K-01`)?
- [ ] If nothing changed: is load at the struggling service far above user-level demand — a retry or
      reconnect storm (`O-06`, `C-03`)?
- [ ] Before any recovery action: what does it do to capacity and load in the next five minutes, and does
      it act on one component or all of them (`O-08`)?

---

## What to build at your scale

Not every system needs everything above. Three tiers, each a complete design for its size; move up a
tier only when you have the problem the next tier solves.

```mermaid
flowchart TD
    S["A service needs a load balancer"] --> Q1{"Long-lived connections,\nstateful backends, fixed IPs,\nor more than one site?"}
    Q1 -->|"none of these"| T1["Tier 1\nmanaged L7 balancer,\nshallow check, aligned timeouts"]
    Q1 -->|"some"| Q2{"Do you run your own\nnetwork edge or several\nsites at high connection rates?"}
    Q2 -->|"no"| T2["Tier 2\nper-service L7 pools,\nconnection lifetime managed,\npassive detection"]
    Q2 -->|"yes"| T3["Tier 3\nECMP plus consistent-hash L4 tier,\nL7 tier, GSLB or anycast,\nsized for site loss"]
```

### Tier 1 — one or a few stateless HTTP services

A managed Application Load Balancer, or a pair of HAProxy or NGINX nodes, in front of at least N+1
backends. Shallow health check; fail-open at a percentage; backend keep-alive longer than the load
balancer's idle timeout; deregistration delay set to the longest request; access logs on. That is the
whole design. If your connections are short and your backends hold no state, the rest of this doc is
the cost of problems you do not have.

### Tier 2 — many services, gRPC, some long-lived or stateful paths

Everything in tier 1, plus: per-request balancing for HTTP/2 and gRPC (a layer-7 proxy, a mesh, or
client-side `round_robin` with a maximum connection age); algorithm chosen per fleet; passive outlier
detection where the platform offers it, capped below spare capacity; retry budgets; deploy ordering in
the service template; maximum connection age and reconnect jitter for any long-lived fleet; consistent
hashing for any cache; per-node and per-zone dashboards; staged load-balancer configuration rollout.
On AWS this is usually an ALB per traffic class, an NLB for anything needing fixed addresses or
long-lived TCP, and Envoy or a mesh inside.

### Tier 3 — your own edge, several sites, very high connection rates

Everything in tier 2, plus: ECMP from routers with resilient hashing and BFD; a layer-4 tier where every
node computes the same consistent hash over the same layer-7 list, with mid-flow packets accepted and
connection-table sync; route announcement tied to a data-plane health check; direct server return with
MTU handled; a layer-7 tier sized for N−1 nodes and for a site failure or a tested shedding plan;
global load balancing with a failover control plane outside every site and measured client migration;
TLS session-ticket keys shared across nodes and sites; game days on a schedule. This is Larkspur's data
centres, and the reason the self-operated stack costs what it does.

---

## The numbers worth remembering

Every number below is derived in [doc 01](01-the-running-systems-and-their-numbers.md) or in the doc
that owns the scenario. Remember the derivation as much as the value.

| Quantity | Value | Where it comes from |
|---|---|---|
| API peak / trough / average | 60,000 / 7,500 / 26,000 req/s | doc 01 |
| Requests in flight at peak | 2,700 | 60,000 × 45 ms (Little's Law) |
| Concurrent connections, new connections | 250,000; 5,200/s; mean lifetime ≈ 48 s | doc 01 |
| Full TLS handshakes | 2,080/s at 60% resumption | doc 01 |
| Sync agents | 420,000; 29 new/s; 14,000 heartbeats/s; 63 MB/s | doc 01 |
| `docs-api` | 120 pods × 350 req/s; 22 ms mean; 7.7 in flight per pod | doc 01 |
| `render-svc` | 54 × 16 slots; 1.5 s mean, p99 6.5 s; max 576 renders/s | doc 01 |
| Cache node added, 12 → 13 | modulo moves 92.3% (5,570 renders/s, 9.7×); consistent moves 7.7% (792/s, 1.4×) | doc 06, `K-01`, `K-02` |
| `sync-gw` | 33 instances, 11 per zone, ceiling 20,000, normal 12,727 | doc 01 |
| Zone skew | 46 / 31 / 23%; 17,564 per instance in `use1-az1`; 19,091 after zone loss with cross-zone on | doc 01, doc 15 |
| Never-rebalancing | oldest `use1-az1` instances at 19,800 2.25 h after 27 → 33 | doc 08, `C-02` |
| Reconnect storm, one instance | 6,364/s without jitter; 424/s with 0–30 s | doc 08, `C-03` |
| `auth-svc` capacity | ≈ 6,150 req/s | doc 08 |
| Detection damage, one `docs-api` pod | 21,000 (ALB defaults), 7,000 (tuned), ≈ 120 (HAProxy passive, 12 nodes) | doc 01, doc 07 |
| ALB fail-open at zero | first readmitted pod gets 42,000 req/s, 120× | doc 07, `H-02` |
| Port ceiling to one destination | 28,232 ÷ 60 s ≈ 470/s; Larkspur ran 333, Monday 500 | doc 02, `W-01` |
| Shutdown race on ALB | 1,750 failed requests per pod, 210,000 per rollout | doc 08, `C-05` |
| Keep-alive race, worst case | ≈ 0.7 `502`s per 10,000 requests | doc 08, `C-01` |
| Retry amplification | 3 × 3 × 3 = 27; with a 10% budget per layer, 1.33× | doc 08, `C-07` |
| L4 node | 31,250 flows; ECMP plain moves 93,750, resilient 31,250 | doc 01, doc 10 |
| BGP detection | 90 s hold ≈ 675,000 lost requests; BFD 0.9 s ≈ 6,750 | doc 10 |
| HAProxy node | 2,500 req/s normal, rated 3,000; 5,000 (167%) on site failover; 87 → ≈ 225 full handshakes/s | doc 10, doc 11 |
| DNS failover | 2% of traffic still at the failed site after 30 min; ≈ 3.76 million failed requests | doc 11, `G-01` |
| Site capacity | 36,000 req/s (60% of peak); survivable design 37,200 with integrations deferred | doc 11 |
| Full RSA-2048 handshake | ≈ 0.85 ms of CPU | doc 09 |
| `lk-api-alb` | 648 LCU at peak (bytes); ≈ $1,657/month | doc 01 |
| `lk-sync-nlb` | 227 NLCU (bytes); ≈ $1,010/month; cross-zone ≈ $2,210/month extra | doc 01, doc 15 |
| Error budget at 99.9%, 30 days | ≈ 67.4 million requests | doc 17 |

---

## What to take away

1. **Copy derivations, not values.** Every setting here came from a measured request duration,
   connection lifetime, failure domain or capacity; redo the arithmetic with yours.
2. **Five non-defaults prevent most incidents in this primer:** a shallow health check; fail-open as a
   percentage; backend keep-alive longer than the load balancer's idle timeout; a deregistration delay
   set by the longest request with a shutdown order that respects it; and connection reuse to backends.
3. **Every timeout carries a unit and has a place in a chain.** Inner layers give up first; on every hop,
   the side that accepted the connection keeps it idle longer than the side that opened it.
4. **Limits are sized for the failure you chose to survive.** `maxconn`, accept queues, conntrack and
   circuit breakers all come from failover load and reconnect bursts, not the normal day.
5. **Long-lived connections need three settings together:** a maximum connection age with jitter,
   reconnect jitter sized for the worst event, and a self-drain on shutdown.
6. **Checklists encode incidents.** Each item names the scenario it prevents; when you skip one, you know
   which incident you have accepted.
7. **Build for the tier you are in.** One stateless service needs tier 1 and nothing more; the full
   two-tier, multi-site design is the price of running your own edge.

Next: return to the [README](README.md) for the reading paths, or to
[16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md) if
something is broken right now.
