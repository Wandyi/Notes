# Load Balancing on EKS — The AWS Load Balancer Controller, Target Modes, and the Pod Termination Race

An Application Load Balancer knows nothing about Kubernetes. It has target groups, and a target
group holds IP addresses or instance IDs. Kubernetes, meanwhile, creates and destroys pods many times
a day, each with a new IP address. Something has to translate between the two, and on EKS that
something is the **AWS Load Balancer Controller** — a program running in your cluster that watches
Kubernetes objects and makes AWS API calls to match them.

That translation has two consequences that account for nearly every load-balancing incident on EKS:

1. **Every pod lifecycle event becomes an AWS API call made by a controller you operate.** Calls take
   time, are rate-limited, need IAM permissions, and stop entirely if the controller is down. During a
   rollout, the ALB's view of your service lags Kubernetes' view by seconds.
2. **Kubernetes and the ALB each have their own idea of "ready" and "gone".** A pod is Ready when its
   readiness probe passes; a target is healthy when the ALB's health checks pass. A pod is gone when
   its process exits; a target is gone when deregistration finishes draining. The gaps between those
   pairs are where 502s and 503s come from — on every deploy, on every scale-in, on every node
   consolidation.

This doc builds the mental model of the controller, derives the timing of those gaps for Riverbend's
`checkout-api`, and gives the ordering that closes them. It is the Kubernetes-specific companion to
[doc 07](07-connections-timeouts-keepalive-and-draining.md) (connections and draining in general) and
[doc 05](05-health-checks-and-what-healthy-means.md) (health checks).

Terms used throughout:

- **Ingress** — a Kubernetes object describing HTTP routing (hosts, paths, backends). The controller
  turns Ingresses into an ALB with listeners, rules and target groups.
- **Service of type `LoadBalancer`** — a Kubernetes object asking for a layer-4 load balancer; with
  this controller, an NLB.
- **EndpointSlice** — the Kubernetes object listing the IP addresses of the pods behind a Service, and
  whether each is ready. It is the controller's source of truth for which targets to register.
- **TargetGroupBinding** — a custom resource that tells the controller "keep this existing target
  group in sync with this Service's endpoints", without the controller owning the load balancer.
- **Target type `ip` / `instance`** — whether the target group holds pod IP addresses directly, or
  node instance IDs plus a NodePort.
- **Readiness gate** — an extra condition a pod must satisfy before Kubernetes considers it Ready.
  The controller can inject one that becomes true only when the pod is healthy *in the ALB*.
- **preStop hook** — a command or sleep Kubernetes runs before sending SIGTERM to a container.
- **`terminationGracePeriodSeconds`** — the total time Kubernetes waits, from the start of termination,
  before killing the container with SIGKILL. The preStop hook's time counts against it.
- **VPC CNI** — the EKS networking plugin that gives every pod a real IP address from your VPC
  subnets, which is what makes `ip` target mode possible.

## What the controller does, and the loop it runs

The controller is two reconcilers sharing one process. Look at the diagram for which Kubernetes
objects feed which AWS API calls.

```mermaid
flowchart LR
    subgraph K8s["Kubernetes API"]
        ING["Ingress /\nService type LoadBalancer"]
        TGB["TargetGroupBinding"]
        EPS["EndpointSlices\n(pod IPs + ready flag)"]
    end
    subgraph Ctrl["aws-load-balancer-controller (leader replica)"]
        M["Model reconciler\nbuild desired ALB/NLB,\nlisteners, rules, TGs"]
        T["Target reconciler\ndiff desired vs registered"]
    end
    subgraph AWS["Elastic Load Balancing API"]
        LB["Create/Modify LoadBalancer,\nListener, Rule, TargetGroup"]
        REG["RegisterTargets /\nDeregisterTargets"]
    end
    ING --> M
    M --> LB
    M -->|"creates"| TGB
    TGB --> T
    EPS --> T
    T --> REG
```

- The **model reconciler** reads Ingresses (or LoadBalancer Services), builds the desired load
  balancer, and creates or modifies the ALB, its listeners, rules and target groups. For each backend
  it creates a TargetGroupBinding.
- The **target reconciler** reads each TargetGroupBinding and the EndpointSlices of its Service, and
  calls `RegisterTargets` for new ready endpoints and `DeregisterTargets` for removed ones.

The controller runs as a Deployment (two replicas by default, with leader election, so one does the
work), authenticates to AWS through IAM (EKS Pod Identity or IRSA), and — this matters later — adds a
mutating admission webhook to inject readiness gates into pods.

**How long the loop takes** is the number every later section depends on. Riverbend measured it during
a 41-pod rollout of `checkout-api`: from a pod's endpoint changing in the EndpointSlice to the
corresponding `RegisterTargets` or `DeregisterTargets` call returning, **median 3 seconds, p99
9 seconds.** After the API call returns, the ALB still needs a few more seconds to propagate the change
to all its nodes (this doc assumes about 3 s; AWS does not publish a figure).

### Who should own the ALB: the controller, or your infrastructure code

The controller can own everything (create the ALB from Ingresses) or only targets (bind pods into
target groups that Terraform created). Riverbend started with the first and moved to the second after
`I-04` and `I-08`. The decision:

```mermaid
flowchart TD
    Q1{"Is the ALB shared by\nmany teams or fronted by\nCloudFront / Route 53 / WAF?"} -->|yes| TF["Infrastructure code owns ALB,\nlisteners, rules, target groups.\nController owns only\nTargetGroupBindings"]
    Q1 -->|no| Q2{"One team, one service,\nALB lifetime = service lifetime?"}
    Q2 -->|yes| ING["Ingress-managed ALB is fine\n(set deletion protection)"]
    Q2 -->|no| Q3{"Using EKS Auto Mode?"}
    Q3 -->|yes| AM["Auto Mode's built-in controller,\nsame ownership question applies"]
    Q3 -->|no| TF
```

Riverbend's `rb-public-alb`, its 64 rules and its 52 target groups now live in Terraform. Each of the
51 IP target groups is bound to a Service with a TargetGroupBinding like this one:

```yaml
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: checkout-api
  namespace: checkout
spec:
  serviceRef:
    name: checkout-api
    port: 8080
  targetGroupARN: arn:aws:elasticloadbalancing:us-east-1:412398765432:targetgroup/rb-checkout-api/6d0ecf831eec9f09
  targetType: ip
  networking:
    ingress:                      # controller manages the node/pod security-group rule
      - from:
          - securityGroup:
              groupID: sg-0a1b2c3d4e5f60718   # rb-public-alb's security group
        ports:
          - protocol: TCP
            port: 8080
```

The trade is that a team can no longer add a route by merging an Ingress; it needs a Terraform change.
Riverbend accepted that because a routing change on a load balancer serving 18,000 req/s deserves the
same review as any other production infrastructure change.

## Target type `ip` versus `instance`

There are two ways an ALB can reach a pod, and the diagram shows why one of them costs more and
balances worse.

```mermaid
flowchart LR
    subgraph IP["target-type: ip"]
        A1["ALB node\nuse1-az1"] -->|"direct to pod IP"| P1["checkout-api pod\nuse1-az2"]
    end
    subgraph INST["target-type: instance"]
        A2["ALB node\nuse1-az1"] -->|"to node:NodePort 31847"| N1["Any node\nuse1-az1"]
        N1 -->|"kube-proxy picks a pod,\noften in another AZ,\nSNAT hides client IP"| P2["checkout-api pod\nuse1-az4"]
    end
```

In **`ip` mode**, the target group holds pod IPs (possible because the VPC CNI gives pods VPC
addresses), and the ALB connects straight to the pod. In **`instance` mode**, the target group holds
every node, the ALB connects to a NodePort on a node, and `kube-proxy` on that node forwards the
connection to some pod — usually not on that node and often not in that Availability Zone.

Instance mode's costs are worth deriving, because they are the reason Riverbend uses `ip` everywhere:

```
Cross-AZ hop (externalTrafficPolicy: Cluster, 3 AZs, pods spread evenly):
  share of node→pod hops that cross an AZ           ≈ 2/3
  average origin bytes (doc 01)   7,400 req/s × 14 KB = 103.6 MB/s
  bytes crossing an AZ            103.6 × 2/3        =  69.1 MB/s = 248.6 GB/hour
  inter-AZ charge ($0.01/GB each direction)   248.6 × $0.02 = $4.97/hour ≈ $3,630/month

(The ALB→target hop itself is free across zones; the node→pod hop is ordinary EC2 traffic.)

Target registrations:
  51 target groups × 380 nodes = 19,380 registrations
  versus ip mode: one registration per backing pod (checkout-api: 41 at peak)
```

The 19,380 registrations matter because ALBs have per-load-balancer target quotas (1,000 targets by
default, with registrations in several target groups counting separately — check Service Quotas). And
every node joining or leaving the cluster becomes 51 register or deregister calls.

The balancing problem is subtler (`I-03`): the ALB balances across nodes evenly, but `kube-proxy`
picks a pod per *connection*, and the ALB reuses keep-alive connections to each node for many
requests. So a few long-lived ALB→node connections can each be pinned to one pod.

When instance mode is still right: targets that are not pods with VPC IPs (for example, Fargate is
`ip`-only, but some overlay networks cannot do `ip`), or NLBs where you deliberately want node-level
targets. For an ALB in front of VPC CNI pods, use `ip`.

## Health checks for pod targets

The ALB health checks each pod IP directly in `ip` mode. Three settings matter, and Riverbend sets
all three explicitly rather than trusting defaults — the raw ALB API defaults (30-second interval,
5 healthy checks) and the controller's own annotation defaults differ, and both can change between
versions:

| Setting | Riverbend value | Why |
|---|---|---|
| Path | `/readyz` | Checks that this process can serve: listener up, warm-up finished. Does **not** check `orders-db` (`H-01`) |
| Interval × healthy threshold | 10 s × 2 = 20 s to healthy | New pods serve 20 s after registration instead of up to 150 s (`H-02`) |
| Success codes | `200` | Explicit, so a redirect or 404 is never "healthy" by accident (`I-10`) |

For an Ingress-managed target group, the same settings are annotations:

```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/healthcheck-path: /readyz
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "10"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "2"
    alb.ingress.kubernetes.io/success-codes: "200"
    alb.ingress.kubernetes.io/target-group-attributes: deregistration_delay.timeout_seconds=30
```

## The pod termination race

Here is the problem in its plainest form. When Kubernetes deletes a pod — a rollout, an HPA scale-in,
a node drain — **two things start at the same moment and nothing orders them:**

- The **kubelet** on the pod's node runs the preStop hook (if any), then sends SIGTERM to the
  container.
- The **endpoint controller** removes the pod from the Service's EndpointSlice; the load balancer
  controller notices, calls `DeregisterTargets`, and the ALB propagates "stop sending new requests to
  this target" to its nodes.

If the application exits promptly on SIGTERM — which is what most frameworks do by default — it exits
while the ALB is still sending it new requests. The sequence diagram shows the window.

```mermaid
sequenceDiagram
    participant API as Kubernetes API
    participant KL as kubelet
    participant App as checkout-api container
    participant EP as EndpointSlice
    participant LBC as LB controller
    participant ALB as rb-public-alb nodes
    API->>KL: Pod deleted (t = 0 s)
    API->>EP: Remove pod endpoint (t = 0 s)
    KL->>App: SIGTERM (no preStop hook)
    App->>App: Exit within 1 s
    Note over ALB,App: ALB still routes new requests to this pod IP
    ALB->>App: GET /api/checkout — connection refused, ALB returns 502
    EP->>LBC: Endpoint removed (watch event)
    LBC->>ALB: DeregisterTargets (t = 3 s median, 9 s p99)
    ALB->>ALB: Propagate to all nodes (about 3 s more)
    Note over ALB: New requests stop reaching the pod at t = 6 s median, 12 s p99
```

How many requests fall into that window, for one Riverbend deploy of `checkout-api` at peak:

```
Requests per pod at peak                       84 req/s   (doc 01: 3,400 / 41 ≈ 83, HPA target 84)
Window from exit to "ALB stopped sending"      ≈ 6 s median (3 s controller + 3 s propagation)
Requests sent to a dead pod                    84 × 6 = 504 per pod
Pods replaced in a rollout                     41
Failed requests per rollout                    41 × 504 ≈ 20,600

Rollout duration                               ≈ 4 minutes
Requests during the rollout                    3,400 × 240 = 816,000
Share of requests failed                       20,600 / 816,000 ≈ 2.5%
```

Two and a half percent of checkout requests fail on every deploy at peak — and Riverbend deploys
`checkout-api` about six times a day. Scale-in and node consolidation produce the same failures, a few
pods at a time, all day (`I-01`, `I-09`). In-flight requests make it worse: if the application exits
while a request is half-processed, that request also fails, with a 502 or 504 depending on timing.

## The fixed ordering: preStop sleep, graceful drain, and a grace period that covers both

You cannot make Kubernetes wait for the ALB. What you can do is make the *container* keep serving
until the ALB has stopped sending to it, then finish its in-flight work, then exit. Three settings,
chosen from the measured numbers:

1. **preStop sleep — 20 seconds.** It must exceed the p99 time for the ALB to stop sending new
   requests: 9 s controller + ~3 s propagation = 12 s, plus margin → 20 s. During the sleep the
   application is still running normally and serving whatever arrives.
2. **Graceful drain on SIGTERM — up to 10 seconds.** After the sleep, SIGTERM arrives. The application
   stops accepting new connections, finishes in-flight requests (`checkout-api`'s request timeout is
   10 s), closes idle keep-alive connections, and exits.
3. **`terminationGracePeriodSeconds` — 45 seconds.** It must cover both: 20 s + 10 s + 15 s margin. If
   it is shorter than the preStop sleep plus drain, the kubelet sends SIGKILL in the middle of the
   drain. The default is 30 seconds, which a 20 s sleep plus a 10 s drain exactly exhausts, leaving no
   margin.

And on the target group, **deregistration delay — 30 seconds** (default 300). Deregistration delay is
how long the ALB keeps a deregistered target in the `draining` state, letting in-flight requests on it
finish, before closing its connections. It starts at the `DeregisterTargets` call (t ≈ 3–9 s), so 30 s
carries it past the end of the application's drain. The 300 s default is not harmful to requests, but
it keeps targets in `draining` for five minutes, which slows anything that waits for draining to
finish and lengthens the time a reused pod IP stays ambiguous.

```mermaid
sequenceDiagram
    participant API as Kubernetes API
    participant KL as kubelet
    participant App as checkout-api container
    participant LBC as LB controller
    participant ALB as rb-public-alb
    API->>KL: Pod deleted (t = 0 s)
    API->>LBC: Endpoint removed (t = 0 s)
    KL->>App: Run preStop sleep 20 s — app keeps serving
    LBC->>ALB: DeregisterTargets (t = 3 to 9 s)
    ALB->>ALB: Target draining, no new requests after about t = 12 s
    Note over App: In-flight requests on this pod finish normally
    KL->>App: SIGTERM at t = 20 s
    App->>App: Stop accepting, finish in-flight, close idle keep-alives
    App->>KL: Exit by t = 30 s
    Note over ALB: Deregistration delay 30 s ends near t = 33 to 39 s
    Note over KL: SIGKILL only if still running at t = 45 s
```

The same timeline as a chart, so you can see that each interval contains the one it must cover:

```mermaid
gantt
    title checkout-api pod termination with the fixed ordering (seconds)
    dateFormat mm:ss
    axisFormat %M:%S
    section Kubernetes
    preStop sleep 20 s :k1, 00:00, 20s
    SIGTERM, graceful drain up to 10 s :k2, after k1, 10s
    Remaining grace period margin :k3, after k2, 15s
    section Load balancer
    Controller deregisters, p99 9 s :l1, 00:00, 9s
    Propagation to ALB nodes about 3 s :l2, after l1, 3s
    Deregistration delay 30 s draining :l3, after l1, 30s
    section Traffic
    New requests still arrive, app serving :crit, t1, 00:00, 12s
    No new requests, in-flight finishing :t2, after t1, 18s
```

The Deployment that implements it:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: checkout-api
  namespace: checkout
spec:
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 25%
      maxUnavailable: 0
  template:
    spec:
      terminationGracePeriodSeconds: 45        # ≥ preStop 20 + drain 10 + margin 15
      containers:
        - name: checkout-api
          image: 412398765432.dkr.ecr.us-east-1.amazonaws.com/checkout-api:2026.11.18-3
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet: {path: /readyz, port: 8080}
            periodSeconds: 5
          lifecycle:
            preStop:
              sleep:
                seconds: 20                    # native sleep action, no shell needed
```

⚠ **version** — the native `sleep` preStop action needs Kubernetes 1.30 or later (Riverbend runs EKS
1.34). On older clusters people wrote `exec: {command: ["sleep", "20"]}`, which silently does nothing
useful if the image has no `sleep` binary — distroless and scratch images do not — because the hook
fails and Kubernetes proceeds straight to SIGTERM.

When not to do this: a pod that receives no traffic from a load balancer (a queue consumer, a CronJob)
gains nothing from a preStop sleep except slower rollouts. Apply it to Services behind ALBs and NLBs.

## Rollouts and pod readiness gates

The termination race is about the old pod. Rollouts have a second race, about the **new** pod. Without
help, the Deployment controller considers a new pod available as soon as its *readiness probe* passes,
and then deletes an old pod. But the new pod is not serving through the ALB yet: it still has to be
registered (3–9 s) and pass the ALB's health checks (10 s × 2 = 20 s). If the rollout moves faster than
the ALB, healthy target count drops.

A **pod readiness gate** closes this gap. With the namespace labelled for injection, the controller's
webhook adds a condition to every pod behind a bound target group; the condition becomes true only when
the ALB reports the pod's target as `healthy`. Kubernetes does not count the pod as Ready until then, so
the Deployment does not delete an old pod until its replacement is actually serving.

```bash
kubectl label namespace checkout elbv2.k8s.aws/pod-readiness-gate-inject=enabled
```

```mermaid
sequenceDiagram
    participant D as Deployment controller
    participant P as New pod
    participant LBC as LB controller
    participant ALB as rb-public-alb
    participant O as Old pod
    D->>P: Create (gate target-health condition = False)
    P->>P: Readiness probe passes at t = 25 s
    LBC->>ALB: RegisterTargets new pod IP (t = 28 s)
    ALB->>P: Health checks 10 s apart
    ALB-->>LBC: Target healthy (t = 48 s)
    LBC->>P: Set gate condition True — pod is now Ready
    D->>O: Delete old pod (termination ordering from previous section)
```

The chart compares the healthy-target count on `checkout-api`'s target group during one rollout batch
in the incident that taught Riverbend this (`I-02`): a team had set `maxSurge: 100%` to make deploys
faster, with no readiness gates.

```mermaid
xychart-beta
    title "checkout-api healthy targets during a 100% surge rollout"
    x-axis "seconds after rollout start" [0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50, 55, 60]
    y-axis "healthy targets" 0 --> 90
    line [41, 41, 41, 41, 41, 41, 0, 0, 0, 0, 41, 41, 41]
    line [41, 41, 41, 41, 41, 41, 41, 41, 41, 41, 82, 41, 41]
```

The first line is without readiness gates: all 41 new pods pass their readiness probes at about 25 s,
all 41 old pods are deleted and deregistered by about 28 s, and the new targets do not become healthy
until about 48 s. For roughly 20 seconds the target group has **no healthy targets**, and the ALB
returned 503s for most of that window. The second line is with gates: the old pods stay until the new
ones are healthy, so the count briefly doubles instead of dropping to zero.

With Riverbend's normal `maxSurge: 25%` and no gates, the dip is smaller but still real: 11 targets
missing per batch, leaving 30 pods to carry 3,400 req/s — 113 req/s each, 94% of the 120 req/s a pod can
serve, on the steep part of the latency curve.

## IP addresses: what the VPC CNI consumes, and why it limits scale-out

`ip` mode depends on pods having VPC addresses, and the VPC CNI allocates them in advance so pods start
quickly. With default settings (`WARM_ENI_TARGET=1`), each node keeps one entire spare network interface
full of addresses. For a typical Riverbend node — an `m7g.2xlarge` with up to 4 interfaces of 15
addresses each — running 8 pods:

```
Interface 1:  1 primary address + 14 secondary (8 used by pods, 6 free)
Interface 2:  1 primary address + 14 secondary (all free — the "warm" interface)
Addresses held by one node:                     1 + 14 + 1 + 14 = 30

Riverbend node subnets: three /20s, 4,096 − 5 reserved = 4,091 usable each
Nodes per AZ:          380 / 3 ≈ 127
Addresses used per AZ: 127 × 30 = 3,810 of 4,091  → 93% used, 281 free
```

At steady state that works. It fails the first time a zone is lost or shifted away: the remaining two
zones must each absorb half of the lost zone's pods (`Z-02` in
[doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)):

```
Nodes needed per remaining AZ:  127 × 1.5 ≈ 191  → about 64 more nodes per AZ
Addresses needed:               64 × 30 = 1,920  against 281 free
```

So during an ARC zonal-shift practice run, Karpenter launched the nodes, but pods sat `Pending` with
`failed to assign an IP address to container`, and the ALB itself — which needs at least 8 free
addresses in each of its subnets to add nodes — could not scale either (`I-05`).

The fixes, in order of how much they change:

- **`WARM_IP_TARGET=4`, `MINIMUM_IP_TARGET=12`** — keep a few spare addresses instead of a whole spare
  interface. A node now holds about `1 + max(8 + 4, 12) = 13` addresses, so a zone uses
  `127 × 13 = 1,651` of 4,091 (40%). The cost is more EC2 API calls as pods churn, which can hit EC2 API
  throttling during a large scale-out.
- **Custom networking with a secondary CIDR** — add `100.64.0.0/16` to the VPC, split into three /18s
  for pods only. Pods stop consuming the node subnets entirely; node subnets hold node and load-balancer
  addresses.
- **Prefix delegation** — the CNI assigns `/28` prefixes (16 addresses) per interface slot, raising pod
  density, at the cost of needing contiguous free `/28` blocks in fragmented subnets.

## EKS Auto Mode

⚠ **version** — EKS Auto Mode (December 2024) runs the load-balancing controller for you as part of the
AWS-managed control plane: there are no controller pods to upgrade or monitor, and Ingresses use an
IngressClass backed by `eks.amazonaws.com/alb`. It removes `I-06` (controller unavailable) as something
you operate, but none of the timing in this doc changes — deregistration still lags pod deletion, so the
preStop sleep and readiness gates still apply. Some annotations and defaults differ from the
self-managed controller; check the Auto Mode documentation before migrating an Ingress.

## The failure catalogue

### I-01 · Pod exits before the ALB deregisters it, causing 502s and 504s on every rollout

**What you see.** A burst of `HTTPCode_ELB_502_Count` (and some 504s) on the target group during every
deploy, scale-in, and node drain, roughly proportional to the number of pods replaced. Access logs show
`elb_status_code` 502 with `target_status_code` `-` (the target never answered) and targets whose IPs
belong to terminating pods. Riverbend measured about 2.5% failed requests per peak rollout.

**Mechanism.** The race derived above: SIGTERM and deregistration start together, the application exits
in about 1 s, the ALB stops sending new requests 6–12 s later.

**Confirm it.** Match 502 timestamps and target IPs against pod deletion times:

```sql
-- ALB access logs in Athena: 502s with no target response, during a rollout window
SELECT time, target_ip, elb_status_code, target_status_code, error_reason
FROM alb_logs
WHERE day = '2026/11/18'
  AND time BETWEEN '2026-11-18T19:40:00' AND '2026-11-18T19:46:00'
  AND elb_status_code = 502 AND target_status_code = '-'
ORDER BY time;
```

```bash
kubectl -n checkout get events --field-selector reason=Killing \
  --sort-by=.lastTimestamp | tail -50
```

**Recover.** Pause the rollout (`kubectl rollout pause deploy/checkout-api`) if errors are significant;
the fix is configuration, not code.

**Prevent.** preStop sleep longer than the p99 deregistration lag, graceful SIGTERM handling, a grace
period covering both, deregistration delay of about 30 s. Measure the controller's lag in your own
cluster rather than copying 20 s; it grows with cluster churn (`I-09`).

### I-02 · Rollout outruns ALB registration, leaving no healthy targets

**What you see.** 503s (or a sharp latency rise) at the start of each rollout batch, with
`HealthyHostCount` dipping while `kubectl` shows all pods Ready. Worst with large `maxSurge` values.

**Mechanism.** Kubernetes counts a new pod as available when its readiness probe passes; the ALB needs
another 20–30 s to register and health-check it. The chart in the readiness-gate section shows the
20-second zero during Riverbend's 100% surge incident.

**Confirm it.** `HealthyHostCount` for the target group at one-minute or finer resolution against the
rollout timeline, and check pods for a readiness gate:

```bash
kubectl -n checkout get pod -l app=checkout-api \
  -o jsonpath='{range .items[*]}{.metadata.name}{"  gates="}{.spec.readinessGates}{"\n"}{end}'
```

**Recover.** Pause the rollout; let registration catch up.

**Prevent.** Pod readiness gates on every namespace with ALB-bound Services, `maxUnavailable: 0`, and a
moderate `maxSurge`.

### I-03 · Instance mode adds a double hop, cross-AZ cost, and kube-proxy imbalance

**What you see.** Higher latency than the pod's own processing time explains, uneven CPU across pods of
the same Deployment, inter-AZ data-transfer charges on the bill, and application logs showing node IPs
instead of client IPs.

**Mechanism.** The ALB connects to a NodePort; `kube-proxy` forwards to a pod chosen per new connection,
about two-thirds of the time in another AZ (`$3,630/month` at Riverbend's average traffic), with source
NAT hiding the client address. Because the ALB reuses keep-alive connections, each long-lived ALB→node
connection stays on the pod `kube-proxy` chose when it opened. With `externalTrafficPolicy: Local`,
traffic stays on the node, but every node with a pod gets an equal share — so on a node with one pod
that pod gets three times the load of each pod on a node with three.

**Confirm it.** `describe-target-health` shows node instance IDs rather than pod IPs; compare per-pod
request rates from your metrics.

**Recover.** Switch the target group to `ip` mode (a new target group and a weighted cut-over on the
listener rule, rather than an in-place change).

**Prevent.** `ip` mode as the platform default for ALB-fronted pods.

### I-04 · IngressGroup merge — one team's annotation breaks the shared ALB

**What you see.** Nobody can change anything on the shared ALB. New routes do not appear, a canary's
target group is never created, and the controller logs repeat a reconcile error for the group. In a
second variant, one team's change silently takes over traffic for other teams' paths.

**Mechanism.** An **IngressGroup** merges every Ingress with the same `group.name` annotation into one
ALB model. Riverbend's original group `rb-public` merged 31 Ingresses from 19 teams. The controller
builds and applies the model as a whole, so one invalid Ingress fails it for everyone. The diagram shows
the shape.

```mermaid
flowchart TD
    I1["Ingress: checkout\ngroup rb-public"] --> MOD["One merged model\nfor rb-public-alb"]
    I2["Ingress: search\ngroup rb-public"] --> MOD
    I3["Ingress: seller-portal\ngroup rb-public"] --> MOD
    I4["Ingress: promo-banner\ngroup rb-public\ncertificate-arn in wrong Region"] --> MOD
    MOD --> V{"Model valid?"}
    V -->|"no: CertificateNotFound"| BLK["Whole group fails to deploy\nno team can change routes"]
    V -->|"yes but promo-banner\nhas group.order 1 and path /*"| CAP["Catch-all rule evaluated first\ncaptures every route, see A-04"]
```

In Riverbend's incident, an Ingress referencing an ACM certificate in the wrong Region blocked changes to
the group for 3 hours 20 minutes. In the controller version Riverbend ran, existing TargetGroupBindings
kept registering pods, so scaling continued to work and only changes were blocked — verify this on your
version rather than assuming it. The second variant, a low `group.order` with a broad path, is `A-04` in
[doc 03](03-application-load-balancer-in-depth.md), arriving through Kubernetes.

**Confirm it.**

```bash
kubectl -n kube-system logs deploy/aws-load-balancer-controller --since=1h \
  | grep -E 'Failed deploy model|error' | tail -20
kubectl get ingress -A -o json | jq -r '.items[]
  | select(.metadata.annotations["alb.ingress.kubernetes.io/group.name"]=="rb-public")
  | [.metadata.namespace, .metadata.name, (.metadata.annotations["alb.ingress.kubernetes.io/group.order"] // "0")] | @tsv'
```

**Recover.** Revert or delete the invalid Ingress; the next reconcile applies the group.

**Prevent.** Move shared ALBs to infrastructure code plus TargetGroupBindings. If you keep IngressGroups,
validate Ingresses in CI against the group (an admission policy that rejects unknown certificate ARNs or
`group.order` values outside a team's range), and keep groups small.

### I-05 · Subnet IP exhaustion blocks scale-out with IP targets

**What you see.** Pods `Pending` or stuck in `ContainerCreating` with `failed to assign an IP address to
container`; Karpenter launches nodes that never become useful; the ALB cannot add nodes in the affected
subnet. Usually first seen during a zone failure or an ARC practice run, because that is when one zone's
pods must suddenly fit in the others.

**Mechanism.** The arithmetic in the IP-address section: 30 addresses per node by default, 93% of each
/20 used at steady state, 1,920 more needed per zone after a zonal shift against 281 free.

**Confirm it.**

```bash
aws ec2 describe-subnets \
  --filters Name=tag:kubernetes.io/role/internal-elb,Values=1 \
  --query 'Subnets[].{az:AvailabilityZoneId,cidr:CidrBlock,free:AvailableIpAddressCount}' --output table
kubectl -n kube-system logs ds/aws-node -c aws-node --since=30m | grep -i 'no available ip'
```

**Recover.** Lower `WARM_ENI_TARGET` / set `WARM_IP_TARGET` on the `aws-node` DaemonSet to release spare
addresses (takes effect as the CNI reconciles), and if necessary cancel the zonal shift.

**Prevent.** Alarm when any subnet's `AvailableIpAddressCount` falls below what a zone loss requires —
compute it, as above. Use warm-IP targets, a secondary CIDR for pods, and keep load-balancer subnets
separate from pod subnets so the ALB can always scale.

### I-06 · The controller is unavailable, so targets are not registered

**What you see.** During the evening peak, the HPA raises `checkout-api` from 30 to 41 replicas but the
target group's `HealthyHostCount` stays at 30. New pods never become Ready (with readiness gates) and a
rollout started meanwhile hangs. The controller logs show `AccessDenied`.

**Mechanism.** During a migration to EKS Pod Identity, the controller's IAM role trust policy was edited
and the controller lost its credentials. Kubernetes kept working; the ALB stopped learning about it.
Readiness gates turned this into a stuck rollout and missing scale-out capacity rather than an outage:
without them, rollouts would have proceeded, deleting old pods that the controller could also not
deregister — leaving the ALB routing to dead IPs. The mutating webhook is a second dependency: if the
controller's webhook endpoint is down, pod creation in labelled namespaces may be refused, depending on
the webhook's `failurePolicy`.

**Confirm it.**

```bash
kubectl -n kube-system get deploy aws-load-balancer-controller
kubectl -n kube-system logs deploy/aws-load-balancer-controller --since=15m | grep -i -E 'accessdenied|throttl|error'
kubectl get mutatingwebhookconfiguration aws-load-balancer-webhook -o jsonpath='{.webhooks[*].failurePolicy}'
```

**Recover.** Restore the IAM permissions; the controller re-reconciles every binding and registers the
missing targets within a minute or two.

**Prevent.** Treat the controller as tier-0 infrastructure: alarms on its error rate and on the gap
between ready endpoints and registered targets per target group, two replicas spread across zones, a
PodDisruptionBudget, and IAM changes to it reviewed like changes to the ALB itself.

### I-07 · Readiness gates are silently not injected

**What you see.** `I-02`'s symptoms in a namespace that "has readiness gates", or on some pods but not
others.

**Mechanism.** The webhook injects the gate only at pod creation, and only if the namespace carries the
label and a TargetGroupBinding matches the pod's Service at that moment. A new namespace
(`checkout-v2`) created without the label, or pods created before the binding existed, have no gate —
and nothing warns you.

**Confirm it.** The `jsonpath` command in `I-02`; compare against namespace labels with
`kubectl get ns -L elbv2.k8s.aws/pod-readiness-gate-inject`.

**Recover.** Label the namespace, then restart the Deployment so pods are recreated with gates.

**Prevent.** An admission policy (Kyverno or Gatekeeper) requiring the label on any namespace containing
a Service referenced by a TargetGroupBinding, and a platform check that every pod behind a bound target
group has a gate.

### I-08 · Deleting or recreating an Ingress replaces the ALB and its DNS name

**What you see.** 100% 502s at CloudFront, or `NXDOMAIN`/stale-address errors for an internal name,
after what was supposed to be a harmless Kubernetes change — moving an Ingress to a new namespace, or
renaming it.

**Mechanism.** When the last Ingress in a group (or a standalone Ingress) is deleted, the controller
deletes its ALB. Re-creating it creates a **new** ALB with a **new** DNS name. Anything pointing at the old
name — a CloudFront origin, a hand-written Route 53 record, a partner's configuration — now points at
nothing.

**Confirm it.** CloudTrail shows `DeleteLoadBalancer` and `CreateLoadBalancer` calls made by the
controller's IAM role at the change time.

**Recover.** Update the origin or DNS record to the new ALB name; for CloudFront this is a distribution
update that takes minutes.

**Prevent.** Shared or externally referenced ALBs belong in infrastructure code. For controller-managed
ones, enable deletion protection
(`alb.ingress.kubernetes.io/load-balancer-attributes: deletion_protection.enabled=true`), which makes the
controller fail loudly instead of deleting, and point external references at a Route 53 alias you own
rather than the raw ALB name.

### I-09 · Node drain or consolidation removes pods faster than the ALB drains them

**What you see.** `I-01`'s 502s, but outside any deploy — clustered around Karpenter consolidation events
or node expiry.

**Mechanism.** Karpenter's disruption budget on Riverbend's `general` NodePool allowed 10% of nodes at
once: 38 nodes × about 8 pods = **304 pods evicted together.** The controller's reconcile queue backed up
and its p99 deregistration lag rose from 9 s to **31 s** — longer than the 20 s preStop sleep, so the race
reopened. This is the load-balancer face of `K-02` in [doc 13](13-kubernetes-autoscaling-on-eks.md).

**Confirm it.** Karpenter's disruption events (`kubectl get events -A --field-selector
reason=DisruptionTerminating`) aligned with 502 bursts; the controller's reconcile latency metrics.

**Recover.** Pause consolidation on the NodePool (set the budget to `nodes: "0"`) until the evening peak
passes.

**Prevent.** Smaller disruption budgets (5%), a schedule that blocks consolidation during peak hours, a
PodDisruptionBudget per service, and sizing the preStop sleep from the p99 lag *under disruption*, not
under a quiet rollout. Check your controller version's concurrency settings for target-group-binding
reconciles if the lag is queueing.

### I-10 · The health check uses a default path and only works because the ALB fails open

**What you see.** Every target in a target group shows `unhealthy` with `Health checks failed with
these codes: [302]`, yet the service works. Then a real partial failure happens and the ALB keeps sending
traffic to broken pods.

**Mechanism.** `seller-portal`'s Ingress had no health-check annotations, so the target group checked
`/`, which redirects to `/login`. Every target failed; with all targets unhealthy, the ALB **fails open**
and routes to all of them (`N-05` describes the NLB equivalent). The service worked by accident and had no
health checking at all.

**Confirm it.**

```bash
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].{ip:Target.Id,state:TargetHealth.State,reason:TargetHealth.Description}' --output table
```

**Recover.** Set the health-check path and success codes explicitly.

**Prevent.** A platform default (or admission policy) that requires explicit health-check settings on every
Ingress and target group, and an alarm on any target group whose `HealthyHostCount` is zero while it is
serving traffic.

## What to take away

1. **On EKS, the ALB learns about pods through a controller you operate**, with measurable lag (median 3 s,
   p99 9 s at Riverbend, more under churn). Every pod lifecycle event is a race between Kubernetes and that
   lag.
2. **Pod deletion starts SIGTERM and deregistration at the same moment.** An application that exits
   promptly loses about 500 requests per pod at peak — 2.5% of checkout requests per rollout. A preStop sleep
   longer than the p99 lag, graceful drain, and a grace period covering both close the race.
3. **Pod readiness gates make "Ready" mean "healthy in the ALB".** Without them, a fast rollout can leave a
   target group with zero healthy targets for 20 seconds. Check that gates are actually injected.
4. **Use `ip` target mode for ALB-fronted pods.** Instance mode adds a hop, about $3,630/month of cross-AZ
   traffic at Riverbend's volume, tens of thousands of target registrations, and per-connection imbalance.
5. **Decide who owns the load balancer.** Shared or externally referenced ALBs belong in infrastructure code
   with TargetGroupBindings; IngressGroups make one team's mistake everyone's outage, and recreating an
   Ingress replaces the ALB's DNS name.
6. **IP addresses are a scaling limit.** Default CNI settings hold about 30 addresses per node; Riverbend's
   subnets were 93% full and could not absorb a zonal shift. Size subnets for the zone-loss case.
7. **The controller is tier-0.** When it cannot reach AWS, scale-out stops reaching the load balancer —
   alarm on the gap between ready endpoints and registered targets.
