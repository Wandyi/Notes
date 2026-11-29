# Golden Defaults and Checklists — Every Setting With Its Reason, and the Commands in the Order You Need Them

This is the reference doc. The rest of the collection explains *why* things fail; this one collects
the settings Riverbend and Gateline converged on after those failures, so you can start a new
service from known-good values instead of AWS's defaults. Each setting has its reason next to it,
because a default you cannot justify is a default you will change under pressure — and the
scenario that setting prevents is cited so you can go and read the failure.

Three warnings before the values:

1. **A golden default is a starting point for a measurement, not a substitute for one.** Several
   values below — grace periods, warm-up times, deregistration delays — are derived from Riverbend's
   *measured* boot times and request durations. Re-derive them from yours. The derivation is always
   shown so you can.
2. **AWS's own defaults are tuned for safety across every possible customer, not for your
   service.** Some are fine (the ALB's 60-second idle timeout), some are almost always wrong for an
   API behind a modern deployment system (the 300-second deregistration delay), and some are wrong
   in a way that only shows up during an incident (a health check that may trigger termination).
3. **Not every service deserves every setting.** The tier model in the next section exists so that
   a low-stakes internal tool stays cheap and simple.

## Pick a tier first

Riverbend sorts every service into one of three tiers, and the tier decides how much of this
document applies. The question is not "how important is the team" but "what does an hour of this
service failing cost, and how fast must it recover".

```mermaid
flowchart TD
    S["New service"] --> Q1{"Customer-facing, or on the\ncheckout / search path?"}
    Q1 -->|"yes"| Q2{"Must survive losing\none AZ at peak\nwithout scaling?"}
    Q1 -->|"no"| Q3{"Another tier-1 service\ncalls it synchronously?"}
    Q2 -->|"yes"| T1["Tier 1\nN-1 AZ headroom, warm capacity,\nall alarms page"]
    Q2 -->|"no, degraded is OK"| T2["Tier 2\nN-1 instance headroom,\nreactive scaling, alarms ticket"]
    Q3 -->|"yes"| T1
    Q3 -->|"no"| Q4{"Batch, async,\nor internal tool?"}
    Q4 -->|"yes"| T3["Tier 3\nminimum viable: shallow health check,\nscale on queue, Spot allowed"]
    Q4 -->|"no"| T2
```

| | Tier 1 (`checkout-api`, `catalog-search`, `partner-gateway`) | Tier 2 (most of the 240) | Tier 3 (batch, internal) |
|---|---|---|---|
| Headroom | Survive one AZ at peak at ≤ 70% (`Q-01`) | Survive one instance or pod | None beyond scaling |
| Scaling | Predictive or scheduled + target tracking | Target tracking | Queue depth / KEDA |
| Warm capacity | Warm pool or placeholder pods | Optional | No |
| Spot | Not for slow-to-replace tiers | Allowed for stateless | Preferred |
| Alarms | Page | Ticket, page on ELB 5xx | Ticket |
| Zonal shift | Enabled, autoshift with practice runs | Enabled | Not needed |

Every value below is the tier-1 value unless it says otherwise.

## Application Load Balancer

### Load balancer attributes

```bash
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$LB_ARN" --attributes \
  Key=idle_timeout.timeout_seconds,Value=60 \
  Key=client_keep_alive.seconds,Value=3600 \
  Key=routing.http.drop_invalid_header_fields.enabled,Value=true \
  Key=routing.http.desync_mitigation_mode,Value=defensive \
  Key=deletion_protection.enabled,Value=true \
  Key=access_logs.s3.enabled,Value=true \
  Key=access_logs.s3.bucket,Value=rb-alb-logs-use1 \
  Key=access_logs.s3.prefix,Value=rb-public-alb \
  Key=zonal_shift.config.enabled,Value=true
```

Why each one:

- **`idle_timeout.timeout_seconds=60`** — AWS's default, and right for Riverbend because no
  legitimate request takes longer than 30 seconds. The rule is: longer than your slowest legitimate
  request, *shorter* than every backend's keep-alive timeout. Raising it to fix 504s from a slow
  endpoint usually moves the problem rather than fixing it (`C-02`).
- **`client_keep_alive.seconds=3600`** — the default; how long the ALB lets a *client* connection
  live. Lower it only if you need clients to reconnect periodically, for example to pick up new ALB
  nodes after a large scale-out.
- **`drop_invalid_header_fields` and `desync_mitigation_mode=defensive`** — refuse malformed
  requests that could be interpreted differently by the ALB and the backend (HTTP request
  smuggling). `defensive` is the default mode; do not lower it to `monitor` to make one odd client
  work.
- **`deletion_protection`** — the ALB's DNS name is in CloudFront's origin configuration, in
  partners' configurations, and in runbooks. Recreating it changes the name.
- **Access logs** — they arrive in S3 about every five minutes, which makes them useless for the
  first minutes of an incident and essential for everything after (`O-03`). Without them you cannot
  tell an ALB-generated 502 from a target-generated one after the fact.
- **`zonal_shift.config.enabled=true`** — off by default. With it off, you cannot use ARC zonal
  shift to move traffic away from a bad AZ during exactly the gray failure where you need it
  (`Z-01`).

### Listener

```bash
aws elbv2 create-listener --load-balancer-arn "$LB_ARN" \
  --protocol HTTPS --port 443 \
  --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
  --certificates CertificateArn="$ACM_CERT_ARN" \
  --default-actions Type=fixed-response,FixedResponseConfig='{StatusCode=404,ContentType=text/plain,MessageBody=not found}'
```

- **TLS policy** — a TLS 1.3 + 1.2 policy. Newer policies exist, including post-quantum hybrid
  variants; list them with `aws elbv2 describe-ssl-policies` and change one only after checking
  what your oldest clients negotiate in the access logs (`T-02`).
- **Default action is a fixed 404, not a forward.** A default action that forwards to a real
  target group means any request that matches no rule — a typo, a scanner, a misconfigured
  partner — lands on a real service. It also means a broken rule change sends traffic somewhere
  instead of nowhere (`A-04`).
- Port 80 gets a separate listener whose only action is a redirect to 443.

### Target group attributes

```bash
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_ARN" --attributes \
  Key=deregistration_delay.timeout_seconds,Value=30 \
  Key=load_balancing.algorithm.type,Value=round_robin \
  Key=slow_start.duration_seconds,Value=180 \
  Key=stickiness.enabled,Value=false \
  Key=load_balancing.cross_zone.enabled,Value=use_load_balancer_configuration \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=off \
  Key=target_group_health.dns_failover.minimum_healthy_targets.percentage,Value=off
```

```bash
aws elbv2 modify-target-group --target-group-arn "$TG_ARN" \
  --health-check-protocol HTTP --health-check-path /healthz/ready \
  --health-check-interval-seconds 10 --health-check-timeout-seconds 5 \
  --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
  --matcher HttpCode=200
```

- **Deregistration delay 30 s, not 300.** This is how long the ALB keeps a deregistered target in
  `draining` so that requests already in flight can finish. It must outlast your longest legitimate
  request — `checkout-api`'s request timeout is 10 seconds and the slowest search request is well
  under 30 — and no more, because Auto Scaling scale-in and instance refresh wait for it. At 300
  seconds, refreshing `catalog-search`'s 27 instances three at a time spends 9 batches × 5 minutes
  = 45 minutes doing nothing but draining (`C-06`).
- **Routing algorithm.** Use `round_robin` with **slow start** for anything with a JIT or a cold
  cache (`catalog-search`, every JVM service): slow start ramps a new target's share over the
  window so it is not handed a full share cold (`A-03`). Use `least_outstanding_requests` for
  services whose request durations vary widely, accepting that it **cannot be combined with slow
  start** and that a target which fails fast attracts more traffic (`A-02`). Use `weighted_random`
  with anomaly mitigation (Automatic Target Weights) where a single bad target is the failure you
  fear most. Pick one per target group, deliberately.
- **Slow start 180 s** — `catalog-search` serves only about 120 requests/second when it first
  reports ready and climbs to its measured 380 over about three minutes as the JIT compiles the
  hot paths and caches fill (doc 03). Measure yours: plot latency per target for the first five
  minutes after registration, and set the window to the time it takes to flatten.
- **Stickiness off** unless the application truly needs it. It pins clients to the targets that
  existed when they arrived, so scale-out does not relieve the hot targets (`A-05`).
- **Health check: interval 10, timeout 5, healthy 2, unhealthy 3.** Admits new capacity in about
  20 seconds instead of 150 (`H-02`); removes a dead target in about 30 seconds; three failures
  rather than two absorbs a single garbage-collection pause (the timeout must be shorter than the
  interval).
- **The health check path** answers exactly one question — *can this process serve a request
  right now?* — using only local state: the process is up, the index is loaded, the worker pool is
  not wedged. It must **never** call a database, a cache or another service (`H-01`). Dependency
  health belongs in metrics and alarms, not in the signal that removes targets.
- **Target group health thresholds left `off`** unless you have designed DNS failover across load
  balancers around them; if you use them, read doc 05's section on them first, because a wrong
  percentage removes an AZ's ALB node from DNS while it still has working targets.

### What the application must do

Two application settings decide whether the ALB settings above work:

**Backend keep-alive must outlive the ALB's idle timeout.** The ALB reuses connections to your
targets. If the target closes an idle connection at the same moment the ALB sends a request on it,
the ALB returns a 502 (`C-01`). Make the backend's idle timeout longer than 60 seconds:

```javascript
// Node.js
server.keepAliveTimeout = 75_000;   // > ALB idle timeout of 60 s
server.headersTimeout   = 76_000;   // must exceed keepAliveTimeout
```

```go
// Go net/http
srv := &http.Server{Addr: ":8080", IdleTimeout: 75 * time.Second, ReadHeaderTimeout: 10 * time.Second}
```

```nginx
# nginx as the target
keepalive_timeout 75s;
```

**Shut down in the right order.** You cannot make Kubernetes or the Auto Scaling group wait for
the ALB. What you can do is make the process keep *serving* until the ALB has stopped sending to
it, then finish its in-flight work, then exit. Doc 10 derives the three numbers for `checkout-api`
from measurements; on EC2 the terminating lifecycle hook plays the part of the `preStop` sleep.

```mermaid
sequenceDiagram
    participant ORC as Kubernetes or ASG
    participant LBC as LB Controller or ASG
    participant ALB as ALB
    participant APP as Target process
    ORC->>APP: begin shutdown — preStop sleep 20 s, keep serving
    LBC->>ALB: DeregisterTargets at t = 3 to 9 s
    Note over ALB: draining — no new requests after about t = 12 s at p99
    ALB->>APP: requests already in flight finish
    ORC->>APP: SIGTERM at t = 20 s
    APP->>APP: stop accepting, finish in-flight within 10 s, close idle keep-alives
    APP-->>ORC: exit by t = 30 s, inside the 45 s grace period
    Note over ALB: the 30 s deregistration delay, started by t = 9 s, outlasts the drain
```

The ordering constraints, as arithmetic:

```
preStop sleep         20 s  >  time for the ALB to stop sending:
                               p99 9 s for the controller to deregister + ~3 s propagation = 12 s
grace period          45 s  ≥  preStop 20 s + application drain 10 s + 15 s margin
deregistration delay  30 s  ≥  longest in-flight request (10 s timeout); started by t = 9 s it
                               runs to t ≥ 33 s, past the application's exit at t = 30 s
```

Every rollout that produces a burst of 502s or 504s has broken one of those inequalities (`C-03`,
`I-01`). ⚠️ The first one moves under load: when Karpenter consolidates or nodes drain in bulk,
the controller's reconcile queue backs up, and Riverbend measured its p99 deregistration lag rising
from 9 s to **31 s** with a 10% disruption budget — longer than the 20 s sleep, which reopened the
race outside any deploy (`I-09`). Either size the sleep from the lag *under disruption*, or keep
disruption small; Riverbend did the second (the NodePool below allows 5% and blocks consolidation
at peak).

## Network Load Balancer

```bash
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$NLB_ARN" --attributes \
  Key=load_balancing.cross_zone.enabled,Value=false \
  Key=dns_record.client_routing_policy,Value=any_availability_zone \
  Key=deletion_protection.enabled,Value=true \
  Key=zonal_shift.config.enabled,Value=true

aws elbv2 modify-target-group-attributes --target-group-arn "$NLB_TG_ARN" --attributes \
  Key=deregistration_delay.timeout_seconds,Value=60 \
  Key=deregistration_delay.connection_termination.enabled,Value=true \
  Key=preserve_client_ip.enabled,Value=false
```

- **Cross-zone off is the default and usually right**, but only if every AZ has the same number of
  healthy targets; otherwise the AZ with fewer targets runs hot, because each AZ's NLB node sends
  only to its own zone (`N-01`). Turning it on fixes the imbalance and adds inter-AZ data charges
  on every byte that crosses — about $97,000 a month at Lantern's volume (`Z-03`, `M-02`). Fix the
  imbalance with topology spread or per-AZ capacity first.
- **`deregistration_delay.connection_termination.enabled=true`** — at the end of the delay, close
  the remaining connections instead of leaving them attached to a target that is going away.
  Without it, long-lived connections survive deregistration and fail when the target finally dies.
- **Client IP preservation off for IP targets** (the default for TCP/TLS IP targets) unless the
  application needs the client's address and you have checked for hairpinning — a target that
  connects to itself through the NLB with preservation on sees its own address as the source and
  the connection fails (`N-03`). If you need the client IP with preservation off, enable Proxy
  Protocol v2 on the target group and in the application.
- **Idle timeouts.** A TCP listener's idle timeout defaults to 350 seconds and can be set from 60
  to 6,000 (⚠ **version** September 2024, attribute `tcp.idle_timeout.seconds` on the listener). A
  **TLS listener's idle timeout is fixed at 350 seconds.** For pooled clients, set TCP keep-alive or
  application pings below 350 seconds — Riverbend's logistics partners were asked to ping every
  120 seconds (`N-02`).

```bash
# TCP listener only; TLS listeners cannot change this
aws elbv2 modify-listener-attributes --listener-arn "$NLB_TCP_LISTENER_ARN" \
  --attributes Key=tcp.idle_timeout.seconds,Value=600
```

  If you raise it above 350 seconds, the targets' network-interface connection-tracking timeout
  must be at least as long, or the target side forgets the connection first.

- **Long-lived connections need an end.** An NLB balances connections, not requests, so
  connections opened before a scale-out stay where they are (`N-04`). Give servers a maximum
  connection age (for example 30 minutes, with jitter) so the population turns over.

## EC2 Auto Scaling group — `catalog-search`

```hcl
resource "aws_autoscaling_group" "catalog_search" {
  name                      = "catalog-search-use1"
  vpc_zone_identifier       = [var.subnet_use1_az1, var.subnet_use1_az2, var.subnet_use1_az4]
  min_size                  = 6     # 2 per AZ; trough survives an AZ loss
  max_size                  = 45
  health_check_type         = "EC2"
  health_check_grace_period = 420   # cold launch-to-ready measured 6:15 (375 s), + margin
  default_instance_warmup   = 420
  capacity_rebalance        = false # on-demand only; see below
  target_group_arns         = [aws_lb_target_group.catalog_search.arn]
  enabled_metrics           = ["GroupDesiredCapacity", "GroupInServiceInstances",
                               "GroupPendingInstances", "GroupTerminatingInstances",
                               "GroupMaxSize", "GroupMinSize"]
  termination_policies      = ["OldestLaunchTemplate", "OldestInstance"]

  instance_maintenance_policy {
    min_healthy_percentage = 100    # launch the replacement before terminating
    max_healthy_percentage = 110
  }

  launch_template {                 # one type, On-Demand: warm pools do not support
    id      = aws_launch_template.catalog_search.id   # mixed instances policies or Spot
    version = aws_launch_template.catalog_search.latest_version  # pinned number, not "$Latest"
  }

  warm_pool {
    pool_state                  = "Stopped"
    min_size                    = 9    # one AZ's worth at peak, to backfill an evacuation
    max_group_prepared_capacity = 36   # pool = max(36 − desired, 9)
    instance_reuse_policy { reuse_on_scale_in = true }
  }

  initial_lifecycle_hook {
    name                 = "drain-before-terminate"
    lifecycle_transition = "autoscaling:EC2_INSTANCE_TERMINATING"
    heartbeat_timeout    = 120
    default_result       = "CONTINUE"
  }
}
```

The reasons, in the order a reviewer asks:

- **min 6 / max 45** come from doc 01's zone-survival arithmetic: 27 at peak (9 per AZ at 44%),
  6 at the trough (2 per AZ), and 45 as the ceiling so a runaway policy cannot launch hundreds of
  64 GiB instances.
- **`health_check_type = "EC2"`** — the deliberate choice. `catalog-search` takes 6–13 minutes to
  replace, so the only health signal allowed to *terminate* an instance is one that fails for faults
  termination fixes: EC2 status checks, plus an on-instance watchdog that calls
  `aws autoscaling set-instance-health --health-status Unhealthy` if the process is wedged for five
  minutes. The ALB health check still removes instances from *routing* within 30 seconds; it just
  cannot destroy them (`H-01`, `F-01`). Fleets that replace in a minute or two, and whose ALB check
  is strictly local, can safely use `"ELB"` — this is a decision, not a rule.
- **Grace period and default warm-up 420 s** — longer than measured launch-to-ready. A grace
  period shorter than boot time makes an ELB-checked group terminate instances before they could
  ever pass (`E-01`); a warm-up shorter than boot time makes scaling policies read metrics from
  instances that are not serving yet.
- **Instance maintenance policy 100–110%** — for instance refresh and health replacements, launch
  first and terminate after, so the group never drops below its desired capacity at peak (`E-02`).
- **One instance type, On-Demand, pinned launch template version** — a trade-off, not an
  oversight. Diversifying across instance types is the usual protection against
  `InsufficientInstanceCapacity` (`Q-02`), but at the time of writing AWS does not support warm
  pools on groups with a mixed instances policy or Spot, and for `catalog-search` the warm pool is
  worth more: it removes nearly three minutes from every scale-out. The capacity risk is covered
  another way — the 9-to-30 stopped instances in the pool *are* capacity already obtained, and the
  peak base can sit on an On-Demand Capacity Reservation (doc 15). No Spot: a 2-minute
  interruption notice is far shorter than a 6-minute replacement (`E-03`). Pinning the version
  number rather than `$Latest` means a bad template change cannot silently reach every scale-out
  (`E-04`).
- **Warm pool, Stopped, min 9, max prepared 36, reuse on scale-in** — doc 11 derives the sizing:
  at the trough the pool holds max(36 − 6, 9) = 30 stopped instances, at the peak max(36 − 27, 9)
  = 9, one zone's worth. Stopped instances cost only their EBS volumes (about $39 a month each,
  mostly the provisioned gp3 throughput that lets the 14 GB index load in seconds), and they
  already hold the index, which removes the largest term from time-to-capacity (doc 01: 12:45 →
  5:40). `reuse_on_scale_in` returns instances to the pool rather than terminating them.
  ⚠️ Refresh the pool when the AMI or the index format changes, or scale-out launches stale
  instances (`E-08`).
- **Terminating lifecycle hook, 120 s** — enough for deregistration (30 s) plus drain, with
  `CONTINUE` as the default so a crashed drain script cannot hold an instance forever (`E-05`).
- **Group metrics enabled** — they are free at one-minute granularity and are the only way to
  alarm on "pinned at max" (`O-04`).

### Scaling policies — `catalog-search`

```bash
# 1. Target tracking on requests per target (per MINUTE — P-02)
aws autoscaling put-scaling-policy --auto-scaling-group-name catalog-search-use1 \
  --policy-name rps-per-target --policy-type TargetTrackingScaling \
  --target-tracking-configuration '{
    "PredefinedMetricSpecification": {
      "PredefinedMetricType": "ALBRequestCountPerTarget",
      "ResourceLabel": "app/rb-public-alb/50dc6c495c0c9188/targetgroup/catalog-search/943f017f100becff"
    },
    "TargetValue": 10200
  }'

# 2. Predictive scaling for the daily curve, launching 10 minutes ahead of the forecast
aws autoscaling put-scaling-policy --auto-scaling-group-name catalog-search-use1 \
  --policy-name daily-curve --policy-type PredictiveScaling \
  --predictive-scaling-configuration '{
    "MetricSpecifications": [{
      "TargetValue": 10200,
      "PredefinedMetricPairSpecification": {
        "PredefinedMetricType": "ALBRequestCount",
        "ResourceLabel": "app/rb-public-alb/50dc6c495c0c9188/targetgroup/catalog-search/943f017f100becff"
      }
    }],
    "Mode": "ForecastAndScale",
    "SchedulingBufferTime": 600
  }'
```

- **Target value 10,200 per minute** = 170 req/s × 60, from the 44% zone-survival utilisation.
- **Predictive scaling** starts in forecast-only mode for at least a week; compare its forecast
  with the real curve before switching to `ForecastAndScale`. Its buffer of 600 seconds launches
  capacity 10 minutes ahead of each forecast hour, which covers even the untuned 12:45.
- ⚠️ Predictive scaling learns from the last 14 days, including outages and holidays. After an
  incident that distorted traffic, check the forecast before trusting it (`P-05`).
- Optionally, a **step scaling** policy on a one-datapoint alarm as a fast backstop for sudden
  rises, or high-resolution (10-second) target tracking (⚠ **version** November 2024) if the
  CloudWatch cost is acceptable — the tuned 5:40 timeline used one of the two.

## Kubernetes on EKS — `checkout-api`

### The Deployment's scaling and termination settings

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: checkout-api, namespace: checkout}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: checkout-api}
  minReplicas: 12          # 4 per AZ
  maxReplicas: 42          # (600 − 90 held by other services) ÷ 12 per pod (F-03) — not 60
  metrics:
    - type: Pods
      pods:
        metric: {name: http_requests_per_second}
        target: {type: AverageValue, averageValue: "84"}   # 70% of 120 measured
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 80}}
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0
      selectPolicy: Max
      policies:
        - {type: Percent, value: 100, periodSeconds: 30}
        - {type: Pods, value: 4, periodSeconds: 30}
    scaleDown:
      stabilizationWindowSeconds: 300
      selectPolicy: Min
      policies:
        - {type: Percent, value: 10, periodSeconds: 60}
```

- **`maxReplicas: 42`, not 60.** The ceiling is set by the database, not by the node pool: four
  other services hold about 90 of `orders-db`'s 600 connections, which leaves 510, and 510 ÷ 12
  per pod = 42.5 → 42 pods (`F-03`). The normal peak of 41 pods sits just under it. If more
  pods are needed, the fix is RDS Proxy or smaller pools, and the ceiling moves only after that.
- **Requests per second as the primary metric, CPU as a backstop.** `checkout-api` is I/O-bound;
  its CPU does not rise until it is already slow (`P-01`). With two metrics the HPA follows
  whichever asks for more pods.
- **Fast up, slow down.** Double or add four pods every 30 seconds on the way up; remove at most
  10% a minute after five quiet minutes on the way down (`P-03`).

```yaml
spec:
  template:
    spec:
      terminationGracePeriodSeconds: 45     # ≥ preStop 20 + drain 10 + margin 15
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          labelSelector: {matchLabels: {app: checkout-api}}
      containers:
        - name: checkout-api
          resources:
            requests: {cpu: "2", memory: 4Gi}
            limits: {memory: 4Gi}          # no CPU limit — see MicroservicesPOF N-06
          readinessProbe:
            httpGet: {path: /healthz/ready, port: 8080}
            periodSeconds: 5
            failureThreshold: 2
          livenessProbe:
            httpGet: {path: /healthz/live, port: 8080}
            periodSeconds: 10
            failureThreshold: 6            # one minute of being stuck, not one slow response
          lifecycle:
            preStop:
              sleep: {seconds: 20}         # native sleep action, Kubernetes 1.30+
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: checkout-api, namespace: checkout}
spec:
  minAvailable: 80%
  selector: {matchLabels: {app: checkout-api}}
```

- **Readiness and liveness are different endpoints** asking different questions (doc 05):
  readiness may fail during shutdown or overload and only removes the pod from traffic; liveness
  restarts the container and therefore fails only when the process is stuck.
- **`preStop` sleep 20 s, grace 45 s** — the shutdown inequalities from the ALB section, applied
  to pods. The sleep keeps the pod serving while the AWS Load Balancer Controller deregisters its IP
  and the ALB stops sending to it (`I-01`); the grace period covers the sleep, the 10-second drain
  and a margin, so the kubelet never sends SIGKILL in the middle of a request.
- **Zone spread with `DoNotSchedule`** — so that a zone failure removes a third of the pods, not
  all of them; `ScheduleAnyway` lets pressure collapse pods into one zone exactly when a zone has
  failed (MicroservicesPOF `N-01`).

### AWS Load Balancer Controller annotations

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: checkout-api
  namespace: checkout
  annotations:
    alb.ingress.kubernetes.io/group.name: rb-public
    alb.ingress.kubernetes.io/group.order: "120"
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS":443}]'
    alb.ingress.kubernetes.io/healthcheck-path: /healthz/ready
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "10"
    alb.ingress.kubernetes.io/healthcheck-timeout-seconds: "5"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "3"
    alb.ingress.kubernetes.io/target-group-attributes: >-
      deregistration_delay.timeout_seconds=30,load_balancing.algorithm.type=least_outstanding_requests
spec:
  ingressClassName: alb
  rules:
    - host: shop.riverbend.com
      http:
        paths:
          - path: /api/checkout
            pathType: Prefix
            backend: {service: {name: checkout-api, port: {number: 8080}}}
```

And on the namespace, so the controller injects **pod readiness gates** — a pod is not "Ready"
until its ALB target is healthy, which stops a rollout from removing old pods before new ones can
take traffic (`I-02`):

```bash
kubectl label namespace checkout elbv2.k8s.aws/pod-readiness-gate-inject=enabled
```

- **`target-type: ip`** — the ALB sends straight to pod IPs, skipping the NodePort and kube-proxy
  hop and its imbalance (`I-03`).
- **Load-balancer-level attributes live on exactly one Ingress in the group** (Riverbend keeps a
  platform-owned `rb-public-settings` Ingress for them). When several teams' Ingresses in one
  IngressGroup set `load-balancer-attributes`, they overwrite each other (`I-04`).

### Karpenter NodePool

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata: {name: general}
spec:
  template:
    spec:
      nodeClassRef: {group: karpenter.k8s.aws, kind: EC2NodeClass, name: general}
      expireAfter: 720h
      requirements:
        - {key: karpenter.sh/capacity-type, operator: In, values: ["spot", "on-demand"]}
        - {key: karpenter.k8s.aws/instance-family, operator: In, values: ["c7g", "m7g", "r7g", "c7i", "m7i"]}
        - {key: kubernetes.io/arch, operator: In, values: ["arm64", "amd64"]}
        - {key: karpenter.k8s.aws/instance-size, operator: NotIn, values: ["nano", "micro", "small", "metal"]}
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 5m
    budgets:
      - nodes: "5%"              # 10% let 304 pods drain at once and reopened I-01 (I-09)
      - nodes: "0"
        reasons: ["Underutilized"]
        schedule: "0 22 * * *"   # UTC — see the warning below
        duration: 4h
  limits:
    cpu: "6000"
```

- **At most 5% of nodes disrupted at once.** With 10%, Riverbend's 380-node cluster drained 38
  nodes — about 304 pods — together, the controller's deregistration lag rose to 31 seconds, and
  `checkout-api` saw `I-01`'s 502s with no deploy in progress (`I-09`).
- **Consolidation is on, but never at peak.** The second budget allows zero
  underutilisation-driven disruptions for four hours starting 22:00 UTC, covering Riverbend's
  evening peak (`K-02`). ⚠️ Budget schedules are in **UTC**, and US Eastern time moves by an hour
  when daylight saving time changes. In summer the window is 18:00–22:00 Eastern; in winter it is
  17:00–21:00. Both include the 20:00–21:00 peak. A window sized to the summer clock alone — 22:00
  UTC for three hours — ends at 20:00 Eastern in winter, exactly when the peak begins (doc 12's
  `P-09` is the same trap for scheduled scaling actions).
- **`consolidateAfter: 5m`** — so a node is not removed the moment it empties during a brief dip.
- **Spot and on-demand in one pool, wide instance families** — diversity is what makes Spot
  reliable. Tier-1 workloads that must not run on Spot use a node selector on
  `karpenter.sh/capacity-type: on-demand`.
- **An interruption queue is configured** (`settings.interruptionQueue` in the Karpenter
  installation, fed by EventBridge rules for Spot interruption warnings and rebalance
  recommendations), so Karpenter drains Spot nodes in their two-minute notice instead of losing
  pods abruptly (`K-05`).
- **`limits.cpu`** caps what a runaway HPA can buy.

### Placeholder pods for instant headroom

```yaml
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: placeholder}
value: -10
preemptionPolicy: Never
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: capacity-placeholder, namespace: platform}
spec:
  replicas: 6
  selector: {matchLabels: {app: capacity-placeholder}}
  template:
    metadata: {labels: {app: capacity-placeholder}}
    spec:
      priorityClassName: placeholder
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10
          resources: {requests: {cpu: "2", memory: 4Gi}}
```

Six placeholder pods the size of a `checkout-api` pod keep six pods' worth of node capacity
running. When the HPA adds real pods, the scheduler evicts placeholders to make room — instantly —
and Karpenter launches nodes for the evicted placeholders in the background. This turns the
three-minute "new node needed" path into the two-minute "node available" path for the first six
pods (`K-01`).

## Lambda, queues and managed stores

```bash
# Cap image-resize so it cannot exhaust catalog-db (S-02); it has 1,000 reserved for itself (S-03)
aws lambda put-function-concurrency --function-name image-resize --reserved-concurrent-executions 1000
aws lambda update-event-source-mapping --uuid "$ESM_UUID" --scaling-config MaximumConcurrency=1000

# Gateline: pre-warm a table before an onsale (S-04) — warm throughput, charged when raised
aws dynamodb update-table --table-name seat-inventory \
  --warm-throughput ReadUnitsPerSecond=60000,WriteUnitsPerSecond=40000
```

- **Reserved concurrency** both guarantees and caps a function's share of the account quota. Give
  it to anything that must not be starved and anything that must not starve others.
- **Event-source maximum concurrency** caps the queue consumer without throttling messages back
  onto the queue; keep reserved concurrency at or above it.
- **Validate tokens at the edge (CloudFront Functions), not in Lambda**, for anything at the full
  spike rate (`S-01`).
- **Aurora readers** — set the minimum to what the peak needs and let auto scaling add only for
  growth; a new reader is about 10 minutes away (`S-05`).

## The alarm set

Riverbend's tier-1 alarms, with the reason each exists. Rates are computed with metric math so the
alarm is about proportion, not volume.

| Alarm | Condition | Severity | Why |
|---|---|---|---|
| ELB 5xx rate | `HTTPCode_ELB_5XX_Count / RequestCount > 0.1%` for 3 of 5 minutes | Page platform | The load balancer itself is failing requests — no healthy targets, connection errors, capacity (`O-01`) |
| Target 5xx rate | `HTTPCode_Target_5XX_Count / RequestCount > 1%` per target group | Page owning team | The application is failing requests |
| Latency | `TargetResponseTime` p99 > SLO for 5 minutes | Page owning team | Slowness precedes errors |
| Healthy hosts per AZ | `HealthyHostCount` (per AZ) < per-AZ minimum for 2 minutes | Page | Detects a zone going bad before the average moves (`O-02`) |
| Rejected connections | `RejectedConnectionCount > 0` | Page platform | The ALB is refusing connections — capacity |
| Pinned at max | `GroupDesiredCapacity = GroupMaxSize` for 10 minutes | Page | Scaling has stopped helping (`O-04`, `P-06`) |
| Scaling not converging | `GroupInServiceInstances < GroupDesiredCapacity` for 15 minutes | Page | Launches failing: capacity, quota, bad template (`Q-02`, `Q-03`, `E-04`) |
| HPA at max | `kube_horizontalpodautoscaler_status_desired_replicas >= spec_max_replicas` for 10 min | Page | Same, for pods |
| Pending pods | Pods `Pending` > 0 for 3 minutes in tier-1 namespaces | Ticket, page if sustained | Nodes or IPs are not arriving (`K-01`, `I-05`) |
| Lambda throttles | `Throttles > 0` on tier-1 functions | Page | Concurrency exhausted (`S-03`) |
| LCU near reservation | `ConsumedLCUs > 80%` of reserved during an event | Page | The reservation was undersized |

```bash
# Example: ELB 5xx rate as metric math
aws cloudwatch put-metric-alarm --alarm-name rb-public-alb-elb-5xx-rate \
  --evaluation-periods 5 --datapoints-to-alarm 3 --comparison-operator GreaterThanThreshold \
  --threshold 0.001 --treat-missing-data notBreaching \
  --metrics '[
    {"Id":"e","MetricStat":{"Metric":{"Namespace":"AWS/ApplicationELB","MetricName":"HTTPCode_ELB_5XX_Count",
      "Dimensions":[{"Name":"LoadBalancer","Value":"app/rb-public-alb/50dc6c495c0c9188"}]},"Period":60,"Stat":"Sum"},"ReturnData":false},
    {"Id":"r","MetricStat":{"Metric":{"Namespace":"AWS/ApplicationELB","MetricName":"RequestCount",
      "Dimensions":[{"Name":"LoadBalancer","Value":"app/rb-public-alb/50dc6c495c0c9188"}]},"Period":60,"Stat":"Sum"},"ReturnData":false},
    {"Id":"rate","Expression":"e / r","Label":"ELB 5xx rate","ReturnData":true}
  ]'
```

## Checklists

### A new service behind the ALB

- [ ] Tier chosen with the flowchart above, and written in the service's README.
- [ ] Per-instance (or per-pod) capacity **measured** with a load test at the latency SLO — not
      guessed from CPU.
- [ ] Health check path uses only local state; a separate liveness endpoint if on Kubernetes.
- [ ] Backend keep-alive timeout > ALB idle timeout (75 s vs 60 s).
- [ ] Shutdown ordering holds: pre-stop wait > p99 time for the ALB to stop sending (measured
      under node disruption, not only during a quiet deploy); grace period ≥ wait + drain +
      margin; deregistration delay ≥ the longest legitimate request.
- [ ] Deregistration delay set from the longest legitimate request, not left at 300 s.
- [ ] Routing algorithm chosen deliberately; slow start if the process has a JIT or cold cache.
- [ ] Scaling metric matches the bottleneck, and its target value is in the metric's units.
- [ ] `maxReplicas × connections per replica` fits the database's limit with room to spare.
- [ ] Minimum capacity survives losing one AZ at the service's tier.
- [ ] Zone spread enforced (`DoNotSchedule`, or ASG subnets in all three AZs).
- [ ] Alarms from the table above exist for this target group.
- [ ] A rollout was watched end to end with zero ELB 5xx before the service took real traffic.

### Before a known traffic event

```mermaid
flowchart TD
    E["Event date and expected peak known"] --> A1["T-7 days: load test every layer\nat 1.5x expected peak"]
    A1 --> A2["T-7 days: raise service quotas\nLambda, vCPU, ENIs, EIPs"]
    A2 --> A3["T-1 day: request LCU reservation\nfor every ALB/NLB on the path"]
    A3 --> A4["T-1 day: DynamoDB warm throughput,\nAurora readers to peak count"]
    A4 --> A5["T-1 hour: confirm reservation active\nwith describe-capacity-reservation"]
    A5 --> A6["T-30 min: scheduled actions raise minimums\nprovisioned concurrency in place"]
    A6 --> A7["T-30 min: freeze deploys,\nconsolidation budgets to zero"]
    A7 --> A8["T: watch ELB 5xx, LCU vs reservation,\nadmission rate, throttles"]
    A8 --> A9["T+1 hour: lower minimums, release\nreservation, restore budgets"]
```

- [ ] Every layer on the request path listed, including the ones AWS scales: CloudFront, every
      ALB/NLB, Lambda, DynamoDB, Aurora, NAT gateways.
- [ ] For each: who scales it, how fast, and what pre-provisions it (doc 00's table).
- [ ] Admission control in front if the peak is a step function (`A-01`).
- [ ] LCU reservation requested **at least a day ahead** — most are fulfilled within an hour, but
      some take a few hours, and fulfilment depends on capacity in each zone.
- [ ] Scheduled actions have **matching scale-down actions**, with an owner (`M-03`).
- [ ] Deploy freeze and Karpenter consolidation budgets at zero for the event window.
- [ ] Rollback plan for the scheduled actions themselves.

### Zone-failure readiness (quarterly)

- [ ] For each tier-1 service: peak load ÷ (instances in two AZs × measured capacity) ≤ 70%.
- [ ] Zonal shift enabled on every tier-1 load balancer; a manual zonal shift exercised on one
      load balancer this quarter; zonal autoshift practice runs passing where enabled.
- [ ] No zonal dependency hidden in the stack: a NAT gateway per AZ, per-AZ VPC endpoints, no
      single-AZ cache primary on the hot path.
- [ ] Capacity in the surviving zones does not depend on launching instances during the event
      (static stability, `Q-04`) — or the dependency is written down and accepted.
- [ ] AZ IDs, not names, used for everything that must line up across accounts (`Z-04`).

### The first ten minutes of an incident

```mermaid
flowchart TD
    S["Alert: errors or latency at the edge"] --> Q1{"ELB 5xx or\ntarget 5xx?"}
    Q1 -->|"target 5xx"| APP["Application problem:\nowning team, recent deploys,\ndependency latency"]
    Q1 -->|"ELB 5xx"| Q2{"Which code?"}
    Q2 -->|"503"| N503["No healthy targets or capacity:\ndescribe-target-health,\nscaling activity, LCU"]
    Q2 -->|"502"| N502["Connection closed or bad response:\nkeep-alive mismatch, crashing targets,\nrollout drain ordering"]
    Q2 -->|"504"| N504["Target too slow:\nidle timeout vs request time,\ndependency latency"]
    N503 --> Q3{"One AZ\nor all?"}
    N502 --> Q3
    N504 --> Q3
    Q3 -->|"one AZ"| ZS["Consider zonal shift away from it\n(check headroom first, Z-02)"]
    Q3 -->|"all"| Q4{"Is the autoscaler\nmaking it worse?"}
    Q4 -->|"terminating instances,\nreplacing healthy ones"| FREEZE["Suspend ReplaceUnhealthy,\nraise min, stop the spiral (F-01)"]
    Q4 -->|"pinned at max"| CAP["Capacity or downstream limit:\nshed load, check DB connections (F-03)"]
```

- [ ] Split ELB 5xx from target 5xx first; it decides whose problem it is (`O-01`).
- [ ] Look per AZ before looking at averages (`O-02`).
- [ ] Check what the autoscaler did in the last 30 minutes before deciding what to do next.
- [ ] If the capacity loop is destroying capacity, freeze it before anything else.
- [ ] Write down every suspended process and raised minimum, so they are reverted afterwards
      (`E-06`).

## The commands, in the order you need them

**1. Which targets are healthy, per zone, and why not:**

```bash
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,Target.AvailabilityZone,TargetHealth.State,TargetHealth.Reason,TargetHealth.Description]' \
  --output table
```

**2. ELB 5xx versus target 5xx over the last 30 minutes:**

```bash
aws cloudwatch get-metric-data --start-time "$(date -u -v-30M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
  --metric-data-queries '[
   {"Id":"elb","MetricStat":{"Metric":{"Namespace":"AWS/ApplicationELB","MetricName":"HTTPCode_ELB_5XX_Count","Dimensions":[{"Name":"LoadBalancer","Value":"app/rb-public-alb/50dc6c495c0c9188"}]},"Period":60,"Stat":"Sum"}},
   {"Id":"tgt","MetricStat":{"Metric":{"Namespace":"AWS/ApplicationELB","MetricName":"HTTPCode_Target_5XX_Count","Dimensions":[{"Name":"LoadBalancer","Value":"app/rb-public-alb/50dc6c495c0c9188"}]},"Period":60,"Stat":"Sum"}}
  ]' --query 'MetricDataResults[].[Id,Values]'
```

(`date -v-30M` is the macOS form; on Linux use `date -u -d '30 minutes ago' +%FT%TZ`.)

**3. What the Auto Scaling group did, and why:**

```bash
aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" --max-items 20 \
  --query 'Activities[].[StartTime,StatusCode,Description,Cause]' --output table
```

**4. Stop the capacity loop from destroying capacity** (⚠️ changes behaviour; record it):

```bash
aws autoscaling suspend-processes --auto-scaling-group-name "$ASG" \
  --scaling-processes ReplaceUnhealthy AZRebalance
# afterwards — do not forget (E-06):
aws autoscaling resume-processes --auto-scaling-group-name "$ASG" \
  --scaling-processes ReplaceUnhealthy AZRebalance
```

**5. Add capacity by hand** (raise the floor; the policy can still scale above it):

```bash
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --min-size 27
kubectl -n checkout patch hpa checkout-api -p '{"spec":{"minReplicas":30}}'
```

**6. Move traffic away from a bad zone** (check the other zones' headroom first — `Z-02`):

```bash
aws arc-zonal-shift start-zonal-shift --resource-identifier "$LB_ARN" \
  --away-from use1-az2 --expires-in 2h --comment "elevated 5xx in use1-az2, incident 4417"
aws arc-zonal-shift list-zonal-shifts --status ACTIVE
```

**7. Reserve load-balancer capacity for a known event, and check it:**

```bash
aws elbv2 modify-capacity-reservation --load-balancer-arn "$LB_ARN" \
  --minimum-load-balancer-capacity CapacityUnits=1500
aws elbv2 describe-capacity-reservation --load-balancer-arn "$LB_ARN"
# afterwards, release it (M-03):
aws elbv2 modify-capacity-reservation --load-balancer-arn "$LB_ARN" --reset-capacity-reservation
```

**8. On Kubernetes — is the pod Ready, and is its readiness gate satisfied:**

```bash
kubectl -n checkout get pods -l app=checkout-api -o wide
kubectl -n checkout get pod "$POD" -o jsonpath='{.status.conditions}' | jq
kubectl -n checkout describe hpa checkout-api
kubectl get nodeclaims -o wide
```

**9. After the incident — what did the ALB itself return, from the access logs** (Athena, with
the standard ALB log table; doc 17 has the table definition):

```sql
SELECT elb_status_code, target_status_code, error_reason, count(*) AS n
FROM alb_logs
WHERE day = '2026/11/20' AND time BETWEEN '2026-11-20T20:00:00' AND '2026-11-20T20:30:00'
  AND elb_status_code >= 500
GROUP BY 1, 2, 3
ORDER BY n DESC;
```

## The numbers to carry into the interview

These are the numbers this collection keeps deriving. Knowing where each comes from matters more
than the number.

| Number | What it is | Where it comes from |
|---|---|---|
| 30 s / 5 s / 5 / 2 | ALB health check interval, timeout, healthy and unhealthy thresholds (defaults — confirm with `describe-target-groups`) | Doc 05 |
| ~150 s | Time for a new target to pass 5 checks 30 s apart | 5 × 30 s |
| 60 s | ALB idle timeout default (1–4,000 s) | Doc 07 |
| 300 s | Deregistration delay default — usually too long | Doc 07 |
| 350 s | NLB idle timeout: TCP default (60–6,000 configurable), TLS fixed | Doc 04 |
| 25 / 3,000 / 1 GB / 1,000 | ALB LCU: new conn/s, active conn/min, GB/h, rule evaluations/s | Doc 01 |
| 3 and 15 | One-minute datapoints the target-tracking alarms commonly need to scale out and in (inspect yours) | Doc 12 |
| 14 days / 48 h / 6 h | Predictive scaling history, forecast horizon, refresh interval | Doc 12 |
| 1,000 per 10 s | Lambda per-function scaling rate | Doc 14 |
| 2× within 30 min | DynamoDB on-demand absorbs up to double the previous peak | Doc 14 |
| 2 min | Spot interruption notice | Doc 15 |
| 46.7% | Highest steady utilisation that survives losing 1 of 3 AZs at ≤ 70% | 0.70 × 2/3 |
| 12:45 → 5:40 | `catalog-search` time to useful capacity, default → tuned | Doc 01 |
| 972 LCU | `rb-public-alb` at peak, billed on rule evaluations | Doc 01 |
| 720 > 600 | `checkout-api` at 60 pods × 12 connections versus `orders-db` | Doc 01 |
| 500,000 → 14,000 | Gateline's onsale requests per second, before and after the waiting room | Doc 01 |
