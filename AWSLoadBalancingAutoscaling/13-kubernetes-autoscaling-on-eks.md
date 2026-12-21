# Kubernetes Autoscaling on EKS — Pods, Nodes, and the Gap Between Them

On an EC2 Auto Scaling group there is one unit of capacity, the instance, and one control loop that
decides how many of them you have. Doc 11 and doc 12 are about that loop. On EKS there are **two
units of capacity** — pods and nodes — and each has its own control loop, run by a different piece of
software, reading a different signal, on a different clock.

Here is the consequence, in one sentence you should be able to say in an interview: **the Horizontal
Pod Autoscaler can decide in fifteen seconds that** `checkout-api` **needs eighteen pods, and that decision
is only a wish until something else has found room for those pods, started them, and convinced the
load balancer they are healthy.** If there is room on an existing node, the wish becomes capacity in
about two minutes at Riverbend. If there is not, a second loop — Karpenter, or the Cluster Autoscaler —
must notice the pods that could not be placed, launch an EC2 instance, wait for it to join the cluster,
and only then can the first loop's decision begin to take effect. That costs about three minutes.

This doc teaches three things:

1. **How the HPA computes a number.** The formula is one line, but the inputs hide two traps: "70%

   CPU" means 70% of what the pod *requested*, not 70% of the node, and the HPA deliberately ignores
     pods that are not ready yet. Both are derived below with `checkout-api`'s real numbers.
2. **How the node layer works** — Cluster Autoscaler, Karpenter and EKS Auto Mode — and especially how

   each one *removes* nodes, because removal, not addition, is where most node-layer incidents start.
3. **The two-layer delay**: why the same HPA decision costs two minutes or three, and the ways to buy

   the gap back (placeholder pods, scheduled floors) together with when each one is a waste of money.

Doc 10 covers the step after this one — how a pod becomes an ALB target and how it stops being one
(`I-01`, `I-02`). Doc 16 covers what happens when these loops start reacting to each other.

## The loops, drawn

Before any formula, look at every component that has to act between "traffic went up" and "a new pod
is serving requests". Each box is a separate controller with its own polling period. Follow the arrows
from the top left; the dashed arrow is the moment the two layers hand off to each other.

```mermaid
flowchart TD
    T["Traffic to rb-public-alb rises"] --> M["Metrics pipeline\nmetrics-server or Prometheus"]
    M -->|"every 15 s"| HPA["HPA computes desiredReplicas"]
    HPA --> DEP["Deployment and ReplicaSet\ncreate Pod objects"]
    DEP --> SCH{"Scheduler:\nroom on a node?"}
    SCH -->|yes| KUB["kubelet pulls image\nand starts container"]
    SCH -.->|"no: pod stays Pending"| NA["Node autoscaler\nKarpenter or Cluster Autoscaler"]
    NA --> EC2["EC2 CreateFleet or ASG launch"]
    EC2 --> JOIN["Node boots, joins cluster,\nbecomes Ready"]
    JOIN --> SCH
    KUB --> RDY["Readiness probe passes"]
    RDY --> LBC["AWS Load Balancer Controller\nregisters pod IP"]
    LBC --> ALB["ALB health checks\nmark target healthy"]
    ALB --> SERVE["Pod receives its share of traffic"]
```

Read it as a chain of handoffs. Five different controllers act — the metrics pipeline, the HPA, the
scheduler, the node autoscaler and the AWS Load Balancer Controller — and the ALB's own health checker
is a sixth. None of them knows the others' timing. The total delay is the sum of their delays, and the
dashed branch only adds to it when the cluster is full.

A few terms, defined once for the rest of the doc:

- A **pod** is the smallest thing Kubernetes schedules: one or more containers sharing a network
address. `checkout-api` runs as pods.
- A **request** is the amount of CPU and memory a pod asks the scheduler to reserve for it. Riverbend's
`checkout-api` pod requests **2 vCPU and 4 GiB**. The scheduler places a pod only on a node with that
much unreserved capacity. A **limit** is the ceiling the container may use; it is a separate number.
- A **node** is an EC2 instance that has joined the cluster and runs pods.
- **Pending** is the state of a pod that exists as an object but has not been placed on any node.
Pending pods are what wake up the node autoscaler.
- A **NodePool** (Karpenter's term) is a set of rules for what kind of nodes may be launched — instance
families, architectures, Spot or On-Demand, zones — and how they may be removed.

## How the HPA turns a metric into a replica count

The Horizontal Pod Autoscaler runs a loop every **15 seconds** (the controller manager's
`--horizontal-pod-autoscaler-sync-period`; on EKS you cannot change it, so treat it as fixed). Each time
round, for each metric you configured, it computes:

```
desiredReplicas = ceil( currentReplicas × currentMetricValue / targetMetricValue )
```

That is the whole algorithm, and it is a proportional controller: if each pod is doing 1.5× the target
amount of work, ask for 1.5× as many pods. Everything else is guard rails around this line.

### Utilisation is a percentage of the request, not of the node

For CPU and memory, the HPA's "utilisation" is **average usage divided by the pod's request**. It has
nothing to do with how busy the node is. Take `checkout-api`:

```
Request per pod              2 vCPU
Measured capacity per pod    120 req/s at the p99 300 ms SLO
CPU used at that capacity    2 vCPU  → 100% of request   (Riverbend's load test, doc 01)
CPU per req/s                2 vCPU ÷ 120 = 0.0167 vCPU

HPA target                   70% of request = 1.4 vCPU per pod
Requests per pod at target   1.4 ÷ 0.0167 = 84 req/s
```

So "target 70% CPU" is, for this service, exactly the same statement as "target 84 requests per second
per pod". That equivalence holds only while CPU per request stays constant. If a release makes each
request 20% more expensive, the same 70% target silently becomes 70 req/s per pod and the fleet grows
by 20% with no change to anybody's config. Keep that in mind for `K-04`.

### A worked afternoon

Here is the HPA's arithmetic at four moments of a weekday, using the linear model above
(utilisation = req/s per pod ÷ 120).

```
17:00  1,000 req/s on 12 pods  → 83.3 req/s per pod → 69.4% CPU
       ratio = 69.4 / 70 = 0.992
       |0.992 − 1| = 0.008 ≤ 0.10 tolerance → do nothing. Stay at 12.

17:30  1,500 req/s on 12 pods  → 125 req/s per pod  → 104.2% CPU
       ratio = 104.2 / 70 = 1.488
       desired = ceil(12 × 1.488) = ceil(17.86) = 18
       scale-up limit this period = max(100% of 12, 4 pods) = 12 more → 18 allowed. Go to 18.

17:32  six new pods become Ready and serve
       1,500 req/s on 18 pods → 83.3 req/s per pod → 69.4% → within tolerance. Stay at 18.

20:30  3,400 req/s → needs ceil(3,400 ÷ 84) = 41 pods (the peak count from doc 01)
```

Notice what happened at 17:30. When the HPA acted, every pod was already above its measured capacity
(125 > 120 req/s), so latency was already past the SLO. A proportional controller only reacts to error
it can already see. That is not a defect you can tune away; it is why doc 12's scheduled and predictive
floors exist, and why the overprovisioning section below exists.

### The guard rails around the formula

Four rules change what the formula produces. Each one is there to stop a particular kind of thrash.

1. **Tolerance.** If the ratio is within 10% of 1.0 (0.9 to 1.1), the HPA does nothing. For a 70% target

   this means 63%–77% is a dead band. At 41 pods, the HPA will not add a pod until per-pod traffic
     exceeds 84 × 1.1 = 92.4 req/s, which is 41 × 92.4 = **3,788 req/s**. ⚠ **version**: a per-HPA
     configurable tolerance arrived as an alpha feature in Kubernetes 1.33; on EKS treat 10% as fixed
     unless you have confirmed the feature gate is on.
2. **Pods that are not ready count as idle when scaling up.** A pod that has started but not passed

   readiness is assumed to use 0% of target when the HPA is deciding whether to scale *up*, and its CPU
     samples from the first few minutes are ignored. This stops a JVM's start-up CPU spike from causing
     a scale-up, but it also means the HPA under-counts while new pods are warming up.
3. **Missing metrics are treated conservatively.** If a pod has no metric, the HPA assumes it is at

   100% of target when considering a scale-*down* and 0% when considering a scale-*up* — both choices
     dampen the change.
4. **Several metrics: the largest answer wins.** With CPU and a custom metric configured, the HPA

   computes `desiredReplicas` for each and takes the maximum. If one metric cannot be fetched, the HPA
     will still scale *up* on the others but will not scale *down*. This is what makes a CPU "backstop"
     metric worth having (`K-07`).

The whole decision, with the guard rails, looks like this:

```mermaid
flowchart TD
    A["Every 15 s: fetch each metric"] --> B["For each metric:\nratio = current / target"]
    B --> C{"Within tolerance?\n0.9 to 1.1"}
    C -->|yes| D["That metric proposes\ncurrentReplicas"]
    C -->|no| E["Propose ceil of\ncurrent × ratio"]
    D --> F["Take the MAX across metrics"]
    E --> F
    F --> G{"Scaling up or down?"}
    G -->|up| H["Apply scaleUp policies\ndefault: max of 100% or 4 pods per 15 s"]
    G -->|down| I["Take the highest proposal of\nthe last 300 s, then apply\nscaleDown policies"]
    H --> J["Clamp to minReplicas and maxReplicas"]
    I --> J
    J --> K["Write spec.replicas on the Deployment"]
```

The asymmetry in the middle is deliberate: scaling up acts on the newest proposal, scaling down acts
on the *highest* proposal of the last five minutes. That five-minute memory is the **scale-down
stabilisation window**, and it is the main thing standing between you and oscillation (doc 12, `P-03`).

## The behaviour block: how fast the HPA may move

Since `autoscaling/v2`, you can replace the defaults with a `behavior` block. Riverbend's
`checkout-api` HPA, with each choice justified in the comments:

```yaml
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: checkout-api
  namespace: checkout
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: checkout-api}
  minReplicas: 12          # 4 per AZ: survives losing a zone at the 640 req/s baseline (doc 15)
  maxReplicas: 60          # ⚠ bounded by orders-db connections, not by cost — see F-03 in doc 16
  metrics:
    - type: ContainerResource          # only the app container, not the sidecars (K-04)
      containerResource:
        name: cpu
        container: checkout-api
        target: {type: Utilization, averageUtilization: 70}
    - type: Pods                        # in-flight requests: the leading signal (doc 12, P-01)
      pods:
        metric: {name: http_inflight_requests}
        target: {type: AverageValue, averageValue: "12"}   # 84 req/s × 0.14 s mean latency ≈ 12
  behavior:
    scaleUp:
      stabilizationWindowSeconds: 0
      selectPolicy: Max
      policies:
        - {type: Percent, value: 100, periodSeconds: 15}   # may double every 15 s
        - {type: Pods,    value: 8,   periodSeconds: 15}   # or add 8, whichever is more
    scaleDown:
      stabilizationWindowSeconds: 600   # remember the highest proposal for 10 min, not 5
      selectPolicy: Min
      policies:
        - {type: Percent, value: 10, periodSeconds: 60}    # shed at most 10% per minute
```

The in-flight target of 12 comes from Little's law — the average number of requests inside a system
equals the arrival rate times the average time each spends there: 84 req/s × 0.14 s ≈ 11.8, rounded to
12. Doc 16's `F-02` shows when this metric misleads.

Here is what the HPA's replica count does over an evening with these settings. The "needed" series is
`ceil(rps ÷ 84)` with the minimum of 12; the "running" series lags on the way down because of the
10-minute window and the 10%-per-minute cap.

```mermaid
xychart-beta
    title "checkout-api: pods needed vs pods running, weekday evening"
    x-axis ["17:00", "18:00", "19:00", "20:00", "20:30", "21:00", "22:00", "23:00", "00:00"]
    y-axis "pods" 0 --> 50
    line [12, 21, 31, 39, 41, 37, 27, 17, 12]
    line [12, 21, 31, 39, 41, 41, 31, 21, 14]
```

The gap between the lines after 21:00 is money spent on purpose: about four to ten pods held for an
extra ten-plus minutes each night, in exchange for not removing capacity just before a promotional
email lands. You decide that trade; the default makes it for you with a five-minute window.

## Where the metric comes from, and how old it is when the HPA reads it

The HPA is only as current as its inputs, and each metric path has its own age:

```
Resource metrics (CPU, memory) via metrics-server
  cAdvisor in the kubelet samples           ~10–15 s
  metrics-server scrape resolution          60 s upstream default, commonly set to 15 s — check yours
  HPA sync                                  15 s
  → the HPA acts on data 30–90 s old

Custom metrics via Prometheus + Prometheus Adapter (http_inflight_requests)
  Prometheus scrape interval                15 s
  rate() or avg_over_time window            30–60 s
  adapter query                              ~1 s
  HPA sync                                  15 s
  → 30–90 s old

External metrics via KEDA or a CloudWatch adapter (SQS depth, CloudWatch)
  CloudWatch 1-minute datapoint usable      ~1 min after the minute ends
  KEDA polling interval                     30 s default
  → 90–150 s old
```

Two practical consequences. First, scaling on a CloudWatch metric through an adapter is more than a
minute slower than scaling on an in-cluster metric, which is one more reason to expose the signal from
the application itself. Second, the 15-second HPA period is never the term that dominates.

⚠️ For pods with sidecars (a service-mesh proxy, a log shipper), `type: Resource` averages the **sum of
all containers' usage against the sum of their requests**. A sidecar with a large request and little
usage drags the percentage down. Use `type: ContainerResource` to target the application container
alone.

## KEDA: scaling on things that are not pods

KEDA (Kubernetes Event-driven Autoscaling) is an operator that turns external signals — Kafka lag,
SQS depth, a Prometheus query, a CloudWatch metric — into HPA inputs. It does two jobs:

- **Between 1 and N replicas** it creates and feeds an ordinary HPA for you.
- **Between 0 and 1** it acts itself, because an HPA cannot scale to zero: with zero pods there is
nothing to measure.

Riverbend's order-event consumer, which reads `orders.created` (the topic from the Kafka collection):

```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: order-events-consumer
  namespace: orders
spec:
  scaleTargetRef: {name: order-events-consumer}
  minReplicaCount: 3          # not 0: this path feeds the order confirmation email
  maxReplicaCount: 24         # = partitions on orders.created; more consumers than partitions sit idle
  pollingInterval: 15         # default 30
  cooldownPeriod: 300         # only governs 1 → 0, irrelevant with minReplicaCount 3
  triggers:
    - type: kafka
      metadata:
        bootstrapServers: rb-kafka-use1.internal:9092
        consumerGroup: order-processor-group
        topic: orders.created
        lagThreshold: "500"   # messages of lag per replica
```

The `maxReplicaCount` of 24 is not a guess: a Kafka consumer group cannot have more active members than
the topic has partitions, so the 25th consumer would receive nothing. That is a scaling ceiling you
inherit from someone else's design, and it is the kind of limit doc 15 asks you to list before an event.

**When not to scale to zero:** anything on a synchronous user path. Zero replicas means the first
request after idle waits for KEDA's poll, a pod start and the ALB registration — `K-09` measures it at
about a minute. Scale-to-zero is for batch consumers and internal tools whose callers can wait.

## VPA: right-sizing the request, and why not on the HPA's signal

The Vertical Pod Autoscaler watches actual usage and recommends — or applies — new requests and limits.
It has modes: `Off` (recommend only), `Initial` (apply at pod creation only) and `Recreate`/`Auto`
(evict pods to apply new values). ⚠ **version**: Kubernetes 1.33 promoted in-place pod resize to beta,
and recent VPA releases add an `InPlaceOrRecreate` mode that uses it; check your VPA version before
relying on resizing without restarts.

The rule Riverbend follows: **VPA in** `Off` **mode on every HPA-scaled Deployment**, with its
recommendations reviewed and copied into the Helm values each quarter. VPA in an applying mode on the
same CPU signal the HPA uses produces the loop in `K-03`.

## The node layer: Cluster Autoscaler, Karpenter and EKS Auto Mode

When the scheduler cannot place a pod, the pod stays Pending with an event saying why
(`0/380 nodes are available: insufficient cpu`). A node autoscaler watches for those pods. There are
three on EKS, and they differ most in how they launch and how they remove.

**Cluster Autoscaler** works through **node groups**, which on AWS are EC2 Auto Scaling groups. Every
10 seconds it looks for unschedulable pods, simulates whether a new node from each group would fit them,
picks a group with an **expander** (`least-waste`, `priority`, `price`, `random`), and raises that
group's desired capacity. The ASG launches the instance. Because the ASG decides the instance type and
zone, each node group must contain instance types of the same shape, and zonal workloads need one group
per zone (`K-10`). It removes a node once the node has been under 50% requested for 10 minutes
(`scale-down-unneeded-time`) and its pods can move elsewhere. Riverbend's `rb-prod-euw1` cluster still
runs it; measured time from Pending pod to Ready node there is about **2 minutes 40 seconds**.

**Karpenter** skips node groups. It reads the Pending pods' requirements (CPU, memory, architecture,
zone, capacity type), chooses from every instance type the NodePool allows, and calls EC2 `CreateFleet`
directly. Each launch is tracked as a **NodeClaim** object. Riverbend's `rb-prod-use1` measures
**55 seconds** from Pending pod to Ready node. Karpenter also removes nodes actively — that is the part
to understand before you run it in production. Its lifecycle:

```mermaid
stateDiagram-v2
    [*] --> Launched: CreateFleet succeeds
    Launched --> Registered: kubelet joins cluster
    Registered --> Initialized: startup taints cleared
    Initialized --> Ready: node Ready, pods scheduled
    Ready --> Candidate: empty, underutilised, drifted or expired
    Candidate --> Ready: budget says no, or pods cannot move
    Candidate --> Disrupting: budget allows, replacement launched if needed
    Ready --> Disrupting: Spot interruption or scheduled event
    Disrupting --> Draining: tainted, pods evicted respecting PDBs
    Draining --> Terminated: drained, or terminationGracePeriod reached
    Terminated --> [*]
```

The four reasons a Ready node becomes a candidate for removal are Karpenter's **disruption methods**:

- **Consolidation** — the node is empty, or its pods would fit on other nodes or on a cheaper
replacement. Controlled by `consolidationPolicy` (`WhenEmpty` or `WhenEmptyOrUnderutilized`, the
default) and `consolidateAfter` (how long a node must qualify before acting; default `0s`).
- **Drift** — the node no longer matches its NodePool or EC2NodeClass (a new AMI was published, a
requirement changed). Karpenter replaces it.
- **Expiration** — the node is older than `expireAfter`. ⚠ **version**: in Karpenter 1.x expiration is
forceful and is not held back by disruption budgets.
- **Interruption** — a Spot interruption warning, a rebalance recommendation or a scheduled EC2 event
arrives on Karpenter's SQS interruption queue. This is involuntary and fast (`K-05`).

**Disruption budgets** limit how many nodes the voluntary methods may disrupt at once, and they can be
scheduled. Riverbend's `general` NodePool:

```yaml
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: general
spec:
  template:
    spec:
      nodeClassRef: {group: karpenter.k8s.aws, kind: EC2NodeClass, name: general}
      requirements:
        - {key: karpenter.k8s.aws/instance-category, operator: In, values: ["c", "m", "r"]}
        - {key: karpenter.k8s.aws/instance-generation, operator: Gt, values: ["6"]}
        - {key: kubernetes.io/arch, operator: In, values: ["arm64", "amd64"]}
        - {key: karpenter.sh/capacity-type, operator: In, values: ["spot", "on-demand"]}
        - {key: topology.kubernetes.io/zone, operator: In, values: ["us-east-1a", "us-east-1b", "us-east-1d"]}
      expireAfter: 720h                 # 30 days; forces regular node replacement
      terminationGracePeriod: 30m       # upper bound on a drain
  limits:
    cpu: "7000"                         # below the On-Demand vCPU quota headroom (doc 15, Q-03)
  disruption:
    consolidationPolicy: WhenEmptyOrUnderutilized
    consolidateAfter: 10m               # a node must be underused for 10 min, not 0 s
    budgets:
      - nodes: "10%"                    # never disrupt more than 38 of 380 at once
      - nodes: "0"                      # no consolidation during the evening peak
        reasons: ["Underutilized"]
        schedule: "0 22 * * *"          # ⚠️ UTC: 22:00 UTC = 17:00 US Eastern (EST)
        duration: 6h
```

⚠️ Budget schedules are cron expressions in **UTC**. Riverbend's first version used `0 17 * `* *, which
protected 12:00–18:00 Eastern and left the actual peak unprotected. When daylight saving time changes,
the protected window moves by an hour unless you change the schedule.

Note also the zone values. They are AZ *names*, which map to different physical zones in different
accounts (doc 06, `Z-04`). In Riverbend's production account these three names map to `use1-az1`,
`use1-az2` and `use1-az4`.

**EKS Auto Mode** (⚠ **version**: December 2024) runs a Karpenter-based node manager for you, along
with the VPC CNI, storage driver and load-balancer integration. You write NodePools; AWS operates the
controllers, chooses the node OS and replaces nodes on a maximum lifetime it sets. You trade control
for operations you no longer do.

The comparison that matters in practice:

| | Cluster Autoscaler | Karpenter (self-managed) | EKS Auto Mode |
|---|---|---|---|
| Unit it scales | ASG desired capacity | individual EC2 instances | individual EC2 instances |
| Instance choice | fixed per node group | any type allowed by the NodePool, per launch | any type allowed by the NodePool |
| Pending → Ready at Riverbend | ~2 min 40 s | ~55 s | similar to Karpenter (not measured) |
| Removes nodes by | scale-down of underused nodes | consolidation, drift, expiry, interruption | same as Karpenter, plus AWS-set node lifetime |
| You operate | CA + ASGs | Karpenter + its IAM, SQS queue, EventBridge rules | NodePools only |
| Choose it when | you are bound to ASG features or non-EKS tooling | you want speed, bin-packing and control | you want fewer controllers to run and accept AWS's choices |

The same Pending pod, followed through each tool:

```mermaid
flowchart TD
    P["Pod Pending\n0/380 nodes available: insufficient cpu"] --> W{"Which node autoscaler?"}

    W -->|Cluster Autoscaler| C1["Poll every 10 s\nfind unschedulable pods"]
    C1 --> C2["Simulate: would a new node\nfrom each node group fit?"]
    C2 --> C3["Expander picks a group\nleast-waste / priority / price / random"]
    C3 --> C4["Raise ASG desired capacity"]
    C4 --> C5["ASG launches instance\n(type + zone fixed by the group)"]
    C5 --> N1["Node Ready  ~2 min 40 s"]

    W -->|Karpenter| K1["Watch Pending pods\nread CPU, memory, arch, zone, capacity type"]
    K1 --> K2["Filter instance types\nallowed by the NodePool"]
    K2 --> K3["Create NodeClaim\ncall EC2 CreateFleet directly"]
    K3 --> K4["Launched → Registered → Initialized"]
    K4 --> N2["Node Ready  ~55 s"]

    W -->|EKS Auto Mode| A1["AWS-run Karpenter-based node manager\nsame flow as Karpenter, you only write NodePools"]
    A1 --> N3["Node Ready  similar to Karpenter (not measured)"]

    N1 --> S["Scheduler places the pod"]
    N2 --> S
    N3 --> S

    S --> R["Scale-down / removal later"]
    R --> R1["CA: node under 50% requested\nfor 10 min, pods can move"]
    R --> R2["Karpenter / Auto Mode: consolidation,\ndrift, expiration, interruption\n(gated by disruption budgets)"]
```

And as a decision:

```mermaid
flowchart TD
    A["New or migrating EKS cluster"] --> B{"Must nodes live in ASGs?\nwarm pools, lifecycle hooks,\ntooling that reads ASGs"}
    B -->|yes| CA["Cluster Autoscaler\none node group per AZ per shape"]
    B -->|no| C{"Do you need control over\ncontroller versions, AMIs,\nkernel or bootstrap?"}
    C -->|yes| K["Self-managed Karpenter 1.x\nwith interruption queue"]
    C -->|no| D{"Accept AWS-managed node OS\nand node lifetime?"}
    D -->|yes| AM["EKS Auto Mode"]
    D -->|no| K
```

## The two-layer delay, measured

Now put the terms together. The question is: from the moment `checkout-api` traffic steps up, how long
until a new pod is taking its share of ALB traffic? Riverbend measured both paths in a game day
(doc 01's anchors):

```
Path A — room on an existing node
  HPA notices (metric age + sync)                    45 s
  Scheduler places the pod                            5 s
  Image already cached on the node                    0 s
  Container start and app ready                      25 s
  AWS Load Balancer Controller registers pod IP      15 s
  ALB health checks, 10 s interval × 2 healthy       20 s
                                                   ─────
                                                    110 s  ≈ 2 minutes

Path B — no room, Karpenter must launch a node
  HPA notices                                        45 s
  Karpenter: Pending pod → node Ready                55 s
  Image pull on the new node (not cached)            20 s
  Container start and app ready                      25 s
  Controller registers pod IP                        15 s
  ALB health checks                                  20 s
                                                   ─────
                                                    180 s  ≈ 3 minutes
```

```mermaid
gantt
    title checkout-api new pod, existing node vs new node
    dateFormat mm:ss
    axisFormat %M:%S
    section Existing node
    HPA notices            :a1, 00:00, 45s
    Schedule               :a2, after a1, 5s
    App start              :a3, after a2, 25s
    Register IP target     :a4, after a3, 15s
    ALB health 2 x 10 s    :a5, after a4, 20s
    section New node
    HPA notices            :b1, 00:00, 45s
    Karpenter node Ready   :b2, after b1, 55s
    Image pull             :b3, after b2, 20s
    App start              :b4, after b3, 25s
    Register IP target     :b5, after b4, 15s
    ALB health 2 x 10 s    :b6, after b5, 20s
```

Two observations an interviewer will want you to make. First, the node layer adds 75 seconds (55 for
the node, 20 for the uncached image), and that is with Karpenter; with the Cluster Autoscaler's
2 min 40 s it would add over three minutes. Second, the ALB health check at Riverbend's tuned
10 s × 2 costs 20 seconds; at the default 30 s × 5 it would cost about 150 seconds on *both* paths
(doc 05, `H-02`) and become the single largest term.

Compare this with doc 11's EC2 tier: `catalog-search` takes **12 min 45 s** by default because it loads
a 14 GB index. Kubernetes did not make `checkout-api` fast; a 25-second application start did.

## Buying back the gap: placeholder pods

If the extra 70 seconds of path B matters, you can make sure path A is usually available by keeping
spare room on the nodes. The standard technique is **overprovisioning with placeholder pods**: a
Deployment of pods that only run `pause`, requesting real CPU and memory, with a **negative
PriorityClass**. When a real pod needs room, the scheduler preempts (evicts) a placeholder at once; the
placeholder goes Pending, and Karpenter launches a node for *it*, in the background, while the real pod
is already starting.

How much room? Size it from the steepest increase you must absorb inside the node delay. Riverbend's
evening ramp is gentle — about 1,400 req/s per hour, or 23 req/s per minute, so three minutes of growth
is 70 req/s, less than one pod. Placeholders would be waste for that. The case that justified them is
the marketing push notification, which adds about 1,200 req/s to `checkout-api` within two minutes:

```
Extra pods needed    1,200 ÷ 84 = 14.3 → 15 pods
Extra CPU            15 × 2 vCPU = 30 vCPU
Placeholders         4 pods × 8 vCPU = 32 vCPU, spread across the 3 AZs (round up to 6 pods
                     of ~5.4 vCPU each if you want two per AZ)
Cost                 ≈ 2 × m7g.4xlarge equivalents (16 vCPU each)
                     ≈ 2 × $0.6528/h × 730 h ≈ $953/month at us-east-1 on-demand list price
```

```yaml
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: placeholder}
value: -10
preemptionPolicy: Never          # placeholders never evict anyone else
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: capacity-placeholder, namespace: platform}
spec:
  replicas: 4
  selector: {matchLabels: {app: capacity-placeholder}}
  template:
    metadata: {labels: {app: capacity-placeholder}}
    spec:
      priorityClassName: placeholder
      terminationGracePeriodSeconds: 0
      topologySpreadConstraints:
        - {maxSkew: 1, topologyKey: topology.kubernetes.io/zone, whenUnsatisfiable: DoNotSchedule,
           labelSelector: {matchLabels: {app: capacity-placeholder}}}
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10
          resources: {requests: {cpu: "8", memory: 16Gi}}
```

⚠️ Karpenter sees placeholder pods as real pods, so it will not consolidate their nodes away — which is
the point — but it will also count them toward the NodePool `limits`. Leave room for them in the limit.

**When not to use placeholders:** if the demand is predictable (the evening peak), raise `minReplicas`
on a schedule instead — doc 12's scheduled actions, or a CronJob that patches the HPA. Placeholders are
for *unpredictable* steps faster than your node delay.

## The failure catalogue

### K-01 · Two-layer delay — the HPA waits on nodes

**What you see.** During a sudden traffic increase the HPA's `desiredReplicas` jumps within a minute,
but `kubectl get pods` shows many `checkout-api` pods Pending for a minute or more, and p99 stays above
the SLO for about three minutes instead of two.

**Mechanism.** The cluster was bin-packed tightly — Karpenter consolidation had done its job — so there
was no room for new pods. Every new pod took path B. The HPA is not aware of nodes; it set the count
and stopped.

**Confirm it.**

```bash
kubectl get pods -n checkout -l app=checkout-api --field-selector=status.phase=Pending
kubectl get events -n checkout --field-selector reason=FailedScheduling | tail
kubectl get nodeclaims -o custom-columns=NAME:.metadata.name,CREATED:.metadata.creationTimestamp,READY:.status.conditions[-1].status
```

FailedScheduling events with `insufficient cpu`, followed by NodeClaims created in the same minute,
confirm path B.

**Recover.** Nothing to do during the event other than wait about 70 extra seconds; if the spike is
continuing, raising `minReplicas` immediately starts path B for more pods sooner.

**Prevent.** Placeholder pods sized from the steepest unpredictable step; scheduled floors for the
predictable peak; images baked into the node AMI or pulled lazily so the new-node image pull drops
out; and keep the ALB health check at 10 s × 2 so it does not add 150 seconds to both paths.

### K-02 · Karpenter consolidation disrupts pods at peak

**What you see.** Around 21:00, as traffic starts to fall, `checkout-api` pods restart in batches. Brief
bursts of 502s appear at the ALB (`I-01` symptoms), and when a promotional email lands at 21:15 the
cluster is short of nodes and every new pod takes path B.

**Mechanism.** With `consolidationPolicy: WhenEmptyOrUnderutilized` and `consolidateAfter: 0s` (the
defaults), every node that becomes underused the moment the HPA removes a few pods is a candidate
immediately. Consolidation evicts pods to repack them; each evicted `checkout-api` pod is replaced by a
new pod that needs about two minutes to become useful, so for two minutes capacity is below what the
HPA thinks it has. Doing this across many nodes in the hour after the peak means the cluster is both
churning and shrinking just when a second wave is most likely.

**Confirm it.** Karpenter logs each decision with the reason:

```bash
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter --since=2h \
  | grep -E '"disrupting|reason":"(underutilized|empty)"' | head -40
kubectl get events -A --field-selector reason=DisruptionBlocked,reason=Disrupted 2>/dev/null | tail
```

Line the decision timestamps up with the 502 bursts in the ALB access logs (doc 17).

**Recover.** Stop voluntary disruption immediately by setting a budget of zero on the NodePool:

```bash
kubectl patch nodepool general --type merge -p \
  '{"spec":{"disruption":{"budgets":[{"nodes":"0"}]}}}'
```

This does not stop Spot interruptions or forceful expiry, only consolidation and drift.

**Prevent.** `consolidateAfter: 10m` so a node must stay underused; a scheduled zero budget for
`Underutilized` covering the peak (in UTC); PodDisruptionBudgets on every Deployment behind an ALB so
evictions happen one pod at a time; and `karpenter.sh/do-not-disrupt: "true"` on pods that must never
be moved voluntarily (long-running batch jobs, for example).

### K-03 · HPA and VPA fight over the same signal

**What you see.** `checkout-api`'s replica count and its CPU request both drift over a few days. Pods
restart unexpectedly (VPA evictions), and the HPA's replica count is noticeably higher or lower than the
traffic justifies.

**Mechanism.** The two loops share one variable and push it in opposite directions.

```mermaid
flowchart LR
    A["CPU usage per pod\nrises with traffic"] --> B["HPA: utilisation =\nusage ÷ request\nis above 70%"]
    B --> C["HPA adds pods"]
    C --> D["Usage per pod falls"]
    D --> E["VPA: pods use less than\nrequested, lower the request"]
    E --> F["Utilisation = usage ÷ smaller\nrequest rises again"]
    F --> B
    A --> G["VPA: pods use more than\nrequested, raise the request"]
    G --> H["Utilisation falls,\nHPA removes pods"]
    H --> A
```

Each loop is correct alone. The HPA assumes the request is a fixed denominator; the VPA changes the
denominator in response to the numerator the HPA is controlling. The result is a slow drift towards
whichever extreme the timing favours, punctuated by evictions.

**Confirm it.** Compare `kubectl get vpa checkout-api -o yaml` (the update mode, and recommendations
over time) with the HPA's history. If the VPA's `updateMode` is anything but `Off` and the HPA targets
CPU or memory utilisation, you have this.

**Recover.** Set the VPA to `updateMode: "Off"`. Restore the request in the Deployment to the measured
value (2 vCPU for `checkout-api`) and let the HPA settle.

**Prevent.** One loop per signal. If the HPA scales on CPU or memory utilisation, the VPA only
recommends. If you want the VPA to apply, the HPA must scale on a signal the VPA does not change —
requests per second or in-flight requests.

### K-04 · HPA utilisation is relative to requests, and the requests are wrong

**What you see.** Two variants. Either the HPA scales `checkout-api` to `maxReplicas` at normal
traffic, or it never scales at all until the service is overloaded.

**Mechanism.** Utilisation is usage ÷ request. Change the request and you change what "70%" means.

```
Variant 1 — request lowered from 2 vCPU to 1 vCPU (a cost-saving change)
  At 84 req/s a pod uses 1.4 vCPU → 140% of the new request
  HPA target 70% of 1 vCPU = 0.7 vCPU → 42 req/s per pod
  Pods needed at 3,400 req/s: 3,400 ÷ 42 = 81 → clamped at maxReplicas 60
  60 pods × 12 DB connections = 720 > orders-db max_connections 600   (F-03)

Variant 2 — request raised from 2 vCPU to 4 vCPU
  At 84 req/s a pod uses 1.4 vCPU → 35% of the new request
  HPA does not act until 70% of 4 vCPU = 2.8 vCPU → 168 req/s per pod
  But measured capacity is 120 req/s per pod — the pods saturate at 50% "utilisation"
```

Variant 2 is the more dangerous one, because the dashboard shows comfortable utilisation while
latency fails. The sidecar version of this is subtler: a mesh proxy requesting 1 vCPU and using 0.1 makes
`type: Resource` average the pod at (1.4 + 0.1) ÷ (2 + 1) = 50% when the application container is at 70%.

**Confirm it.** Compare the HPA's reported utilisation with the application's own throughput per pod:

```bash
kubectl get hpa checkout-api -n checkout -o jsonpath='{.status.currentMetrics}' ; echo
kubectl get deploy checkout-api -n checkout -o jsonpath='{.spec.template.spec.containers[*].resources}'
```

If per-pod req/s at the moment the HPA reads 70% is not 84, the request or the CPU cost per request
has changed.

**Recover.** Restore the request, or temporarily switch the HPA to a req/s or in-flight metric.

**Prevent.** Treat the CPU request of an HPA-scaled service as a scaling parameter, reviewed with the
same care as the target value; derive the target from a load test; use `ContainerResource` for pods with
sidecars; and carry a throughput-based metric alongside CPU so a request change cannot silently re-scale
the fleet.

### K-05 · Spot interruption storm without interruption handling

**What you see.** Around 30 Spot nodes in one zone disappear within four minutes. Pods on them vanish
without graceful shutdown, the ALB returns 502 and 504 for requests that were on those targets, and new
requests keep going to dead pod IPs for about 20 seconds per target until health checks fail.

**Mechanism.** 40% of `rb-prod-use1` nodes — about 152 of 380 — are Spot. Spot capacity is reclaimed per
**capacity pool** (one instance type in one zone), so a reclaim wave in one pool hits many nodes at
once. EC2 gives a two-minute warning, but only to whoever is listening. Without Karpenter's interruption
queue, Karpenter learns about the loss when the node goes `NotReady`; nothing cordons the node, nothing
drains it, and the AWS Load Balancer Controller never deregisters the pod IPs, so the ALB discovers the
loss through failing health checks.

With handling configured, the sequence looks like this:

```mermaid
sequenceDiagram
    participant EC2 as EC2 Spot service
    participant EB as EventBridge
    participant Q as SQS interruption queue
    participant K as Karpenter
    participant N as Node and pods
    participant L as LB Controller
    participant A as ALB
    EC2->>EB: Spot interruption warning, T minus 120 s
    EB->>Q: event delivered
    Q->>K: Karpenter reads event
    K->>K: launch replacement NodeClaim at once
    K->>N: taint and cordon, evict pods
    N->>N: preStop sleep, readiness fails
    L->>A: deregister pod IPs, draining starts
    A->>A: deregistration delay counts down
    N->>N: app finishes in-flight work, exits
    EC2->>N: instance reclaimed at T
```

⚠️ The whole drain has to fit inside 120 seconds: preStop sleep + ALB deregistration delay + the
application's shutdown. For example 15 s + 45 s + 20 s = 80 s fits; the ALB's default deregistration
delay of 300 seconds alone does not (doc 07, `C-03`).

**Confirm it.** EventBridge and SQS give the evidence: check that the queue exists, that Karpenter is
configured with it, and that messages are being consumed.

```bash
kubectl get deploy karpenter -n kube-system -o yaml | grep -A1 -i INTERRUPTION_QUEUE
aws sqs get-queue-attributes --queue-url "$KARPENTER_QUEUE_URL" \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible
aws ec2 describe-spot-instance-requests --filters Name=status-code,Values=instance-terminated-by-price,marked-for-termination
```

**Recover.** If the storm is under way and the queue is missing, the quickest protection is to move the
affected workloads to On-Demand by restricting `karpenter.sh/capacity-type` in the NodePool (doc 15,
`Q-03`, for the quota this needs).

**Prevent.** Configure the interruption queue and its EventBridge rules (Spot interruption, rebalance
recommendation, scheduled change, instance state change); allow at least 15 instance types per NodePool
so `price-capacity-optimized` can avoid deep pools of correlated risk; set deregistration delays that fit
the two minutes; and keep Spot to the capacity above your static-stability floor (doc 15, `Q-06`).

### K-06 · Pending pods that no new node can fix

**What you see.** During a zonal problem, the HPA asks for 60 pods but only about 40 run. The rest are
Pending, Karpenter keeps creating and failing NodeClaims in one zone, and the other two zones have
spare room.

**Mechanism.** `checkout-api` uses a zone topology spread constraint with `maxSkew: 1` and
`whenUnsatisfiable: DoNotSchedule`. That rule says no zone may have more than one pod more than the
emptiest zone. If `us-east-1d` cannot get nodes (`InsufficientInstanceCapacity`, doc 15 `Q-02`), its
pod count stops growing, and the rule then blocks the other two zones too. The scheduler is obeying
exactly what you asked; the constraint was written for normal days.

**Confirm it.**

```bash
kubectl get pods -n checkout -l app=checkout-api -o wide | awk '{print $7}' | sort | uniq -c
kubectl describe pod -n checkout <pending-pod> | grep -A3 -i "topology spread"
kubectl get nodeclaims | grep -i false
```

**Recover.** Relax the constraint for the duration — patch it to `ScheduleAnyway` — and, if the zone is
impaired rather than merely full, start a zonal shift (doc 06) so the ALB stops sending traffic there.

**Prevent.** Decide in advance which behaviour you want when a zone is short: strict spread (safer
blast radius, stalls scale-out) or best-effort spread (scales out, may concentrate). A common compromise
is `DoNotSchedule` with `minDomains: 3` for the replicas up to the zone-survival floor and a second,
best-effort constraint for the rest; whatever you choose, write it in the zonal-failure runbook.

### K-07 · The HPA's metric stops arriving

**What you see.** `checkout-api` stays at 12 pods through the evening ramp. `kubectl describe hpa` shows
`ScalingActive False` with `FailedGetPodsMetric`.

**Mechanism.** The Prometheus Adapter pod was OOMKilled after a label-cardinality increase, so the
custom metrics API returned errors. With no CPU backstop metric configured, the HPA had nothing it could
compute and held the replica count where it was. Holding is the safe choice for a scale-down; it is an
outage for a scale-up.

**Confirm it.**

```bash
kubectl describe hpa checkout-api -n checkout | sed -n '/Conditions/,/Events/p'
kubectl get --raw "/apis/custom.metrics.k8s.io/v1beta1" | head -c 300 ; echo
```

**Recover.** Restart the adapter; if it will not stay up, raise `minReplicas` by hand to the evening
count (41) until it does.

**Prevent.** Always pair a custom metric with a CPU `ContainerResource` metric: when one metric fails
the HPA can still scale up on the other. Alert on the HPA condition through kube-state-metrics
(`kube_horizontalpodautoscaler_status_condition{condition="ScalingActive",status="false"}`).

### K-08 · `maxReplicas` is the real limit and nobody watches it

**What you see.** At an unusually high peak, `checkout-api` sits at exactly 60 pods while latency
climbs. The HPA's condition says `ScalingLimited True`.

**Mechanism.** `maxReplicas` was set as a safety cap and then forgotten. The HPA computed a desired
count of 68 and clamped it. Nothing alarms on a clamp by default. This is doc 12's `P-06` in Kubernetes
form, and here the cap is load-bearing: it is what keeps `orders-db` connections under 600 (doc 16,
`F-03`), so raising it blindly creates a worse outage.

**Confirm it.**

```promql
kube_horizontalpodautoscaler_status_desired_replicas{horizontalpodautoscaler="checkout-api"}
  >= on(horizontalpodautoscaler) kube_horizontalpodautoscaler_spec_max_replicas
```

**Recover.** Shed load or degrade non-essential features first; ++*raise*++ `maxReplicas` ++*only after checking
the downstream budgets it protects.*++

**Prevent.** Alert when desired ≥ max for more than five minutes, and record next to `maxReplicas` in
the chart *why* it has the value it has.

### K-09 · KEDA scale-to-zero on a latency-sensitive path

**What you see.** The first gift-card balance check each morning takes about a minute or fails with a
503 from the ALB.

**Mechanism.** `gift-card-api` was given `minReplicaCount: 0` to save money overnight. With zero pods
the target group has no registered targets and the ALB returns 503 at once. KEDA notices demand on its
next poll (up to 30 s), creates one pod, which needs a node (about 55 s if none has room), a start
(25 s), a registration (15 s) and health checks (20 s): roughly 1–2 minutes before the first request can
succeed.

**Confirm it.** ALB access logs show `elb_status_code` 503 with `target:port` `-` at the times the
ScaledObject was at zero.

**Recover.** Set `minReplicaCount: 1`.

**Prevent.** Scale to zero only behind an asynchronous interface (a queue) or for internal tools whose
callers tolerate a minute of delay.

### K-10 · A multi-zone node group cannot place a zone-pinned pod

**What you see.** On `rb-prod-euw1`, which still runs the Cluster Autoscaler, a StatefulSet pod with an
EBS volume in `eu-west-1b` stays Pending. The CA scales a node group up; the new node appears in
`eu-west-1a`; the pod stays Pending.

**Mechanism.** An EBS volume lives in one zone, so its pod can only run there. The node group is one ASG
spanning three zones, and the ASG chooses the zone for each launch to keep the group balanced, not to
satisfy the pod. The CA cannot ask an ASG for "a node in `eu-west-1b`".

**Confirm it.** `kubectl describe pod` shows `volume node affinity conflict`; the ASG's activity history
shows launches in other zones.

**Recover.** Temporarily raise the desired capacity enough that a node lands in the right zone, or
cordon-and-scale by hand.

**Prevent.** One node group per zone for anything zone-pinned, with `--balance-similar-node-groups`; or
move the cluster to Karpenter, which reads the pod's zone requirement directly.

### K-11 · Image pulls slow or fail when many nodes launch at once

**What you see.** During a large scale-out, new nodes are Ready in under a minute but pods sit in
`ContainerCreating` or `ImagePullBackOff`. A DaemonSet log shipper pulled from a public registry fails
with HTTP 429.

**Mechanism.** Path B in the delay table assumed a 20-second image pull for one node. When an AZ event
or a scheduled scale-out launches dozens of nodes in a minute, every one of them pulls every image at
once. Public registries rate-limit anonymous pulls per source IP — and all of Riverbend's nodes leave
through a handful of NAT gateway addresses, so they look like one very busy client.

**Confirm it.** `kubectl get events -A --field-selector reason=Failed | grep -i pull`; count distinct
nodes reporting pull errors in the same minute.

**Recover.** Retag the failing image into Riverbend's ECR and patch the DaemonSet to use it.

**Prevent.** Every image from ECR (use ECR pull-through cache rules for public images), ECR and S3 VPC
endpoints so pulls do not cross NAT (doc 18, `M-04`), and large images either baked into the node AMI
or lazily loaded.

### K-12 · GitOps resets the replica count the HPA set

**What you see.** Every few minutes, `checkout-api` drops from 41 pods to 3, then climbs back. Each drop
produces a burst of 503s.

**Mechanism.** The Helm chart renders `spec.replicas: 3` into the Deployment. Argo CD's self-heal sees
the live value (41, set by the HPA) differ from Git (3) and "fixes" it on each sync. Two controllers own
one field. The Helm collection describes this from the GitOps side in
[`../Helm/11-helm-with-gitops-argo-and-flux.md`](../Helm/11-helm-with-gitops-argo-and-flux.md).

**Confirm it.** `kubectl get deploy checkout-api -o yaml | grep -B2 -A2 'replicas:'` alongside Argo CD's
sync history for the application; the drops align with syncs.

**Recover.** Disable self-heal on the application or add an ignore rule for `/spec/replicas`.

**Prevent.** When an HPA is enabled, the chart must omit `spec.replicas` entirely, and the Argo CD
application should ignore that field as a second layer of protection.

## What to take away

1. On EKS there are two units of capacity and two loops. The HPA decides pods in 15-second steps; a

   node autoscaler decides nodes; the pod is useful only after the LB controller and ALB health checks
     have also acted.
2. `desiredReplicas = ceil(current × metric ÷ target)`, guarded by a 10% tolerance, conservative

   treatment of unready pods and missing metrics, and "largest answer wins" across metrics.
3. CPU utilisation is usage divided by the **request**. For `checkout-api`, 70% of a 2 vCPU request is

   84 req/s per pod. Changing the request changes the scaling behaviour (`K-04`).
4. Scale-down stabilisation is a memory of the highest recent proposal. Riverbend uses 10 minutes and

   10% per minute, accepting a little cost to avoid removing capacity before a second wave.
5. Karpenter launches in about 55 seconds at Riverbend against about 2 min 40 s for the Cluster

   Autoscaler, but its consolidation removes capacity actively — use `consolidateAfter`, UTC-scheduled
     budgets and PDBs (`K-02`).
6. A new pod costs about 2 minutes on an existing node and about 3 when a node must be launched. The

   ALB health check settings matter as much as the node autoscaler choice.
7. Placeholder pods buy back the node delay for unpredictable steps; scheduled floors are cheaper for

   predictable peaks. Size placeholders from the steepest step inside the node delay — 32 vCPU at
     Riverbend.
8. Spot interruption handling needs the SQS interruption queue and a drain that fits in 120 seconds,

   including the ALB deregistration delay (`K-05`).
9. Every limit is a scaling parameter: `maxReplicas`, topology spread, partition counts, NodePool

   limits. Alert when you hit one.
