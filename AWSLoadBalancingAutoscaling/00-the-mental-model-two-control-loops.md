# The Mental Model — Load Balancing and Autoscaling Are Two Control Loops That Share One Signal

When an interviewer says "this service needs to scale — how would you do it on AWS?", most answers
are a list of products: "put an Application Load Balancer in front, put the instances in an Auto
Scaling group, use target tracking on CPU at 60%." Every word of that is reasonable and the answer
still sounds junior, because it describes *what to install* and says nothing about *how the parts
behave together* — how long each takes to react, what each one is looking at when it decides, and
what happens when they disagree.

This document builds the model the rest of the collection uses. It is short on AWS feature detail
(that is what docs 02–18 are for) and long on the shape of the problem, because a staff-level answer
is recognisable by its shape: it names the loops, the signals, the delays, and the failure that the
design is meant to survive, before it names a single product.

The model in one sentence, which the rest of this document derives:

> **A load balancer and an autoscaler are two control loops running at very different speeds, and
> they are usually wired to the same signal — target health. Most production incidents in this
> area are not one of them failing; they are the two of them interacting.**

## Starting from one server, and why each piece was invented

The clearest way to see what a load balancer and an autoscaler are *for* is to start without them
and add them only when something breaks. Use Riverbend's catalogue search, which later docs call
`catalog-search`, as the example.

### One server

In its first year Riverbend ran search on a single EC2 instance with a public IP address and a DNS
`A` record pointing at it. This works, and for a small product it is the correct design. It fails
in two ways that you can feel immediately:

- When the instance is rebooted for patching, search is down. There is no second copy.
- When traffic exceeds what one instance can do — measured later as **380 requests/second** at
  acceptable latency — every request gets slower, and past that point requests start timing out.

### Two servers and DNS round robin

The first fix most teams reach for is a second instance and a second `A` record. DNS resolvers
hand out the two addresses in rotating order, so roughly half the clients go to each. Capacity
doubles. This also works, for a while, and then fails in three ways:

1. **DNS has no idea whether a server is alive.** When one instance dies, DNS keeps handing out
   its address. Half the users get errors until somebody edits the record — and then they keep
   getting errors until their resolvers' caches expire.
2. **Clients cache DNS answers for longer than you asked.** A Java client with a security manager
   historically cached forever; mobile operating systems and corporate resolvers have their own
   ideas. You do not control how long a client holds an address (this comes back as `C-05` in
   doc 07).
3. **The split is by client, not by request.** One heavy client — a partner's batch integration —
   lands on one instance and stays there. "Roughly half" is an average over many clients, and
   averages hide the client that matters.

### A load balancer

A load balancer fixes all three by putting one stable address in front of the fleet and making a
fresh decision *per request* (or per connection — the difference is the subject of doc 04). It
also probes each server on a schedule — a **health check** — and stops sending traffic to servers
that fail the probe. In plain terms, a load balancer is a component that:

- accepts connections on behalf of a group of servers (on AWS, the servers are called **targets**
  and the group is a **target group**),
- decides, for each request or connection, which target receives it,
- and continuously decides which targets are eligible at all, using health checks.

That is the first control loop. Hold on to the phrase "decides which targets are eligible",
because it is where the trouble starts later.

### A fixed fleet behind the load balancer, and why that is not enough

With a load balancer in place, Riverbend could run as many search instances as it liked. The
question became *how many*. Search traffic follows the day: **4,560 requests/second** at the
evening peak and **530** at 04:00, a ratio of 8.6 to 1 (derived in
[doc 01](01-the-running-systems-and-their-numbers.md)). A fixed fleet has to be sized for the peak
plus enough spare capacity to survive losing an Availability Zone, which doc 01 works out to be
**27 instances**. Running 27 all day:

```
Fixed fleet:     27 instances × 24 hours                         = 648 instance-hours/day
Following demand: about 12 instances on average across the day   ≈ 288 instance-hours/day
                                                                    ─────
Difference                                                        ≈ 360 instance-hours/day
At about $0.43/hour (r7g.2xlarge on demand, us-east-1 — check
current pricing)                                                  ≈ $155/day ≈ $4,700/month
```

That is for one service. Multiply across a fleet and the case for adjusting capacity automatically
makes itself. An **autoscaler** is a component that watches a measurement — CPU, requests per
target, queue depth — compares it with a target value, and changes the number of servers to bring
the measurement back to the target. On EC2 that is an **Auto Scaling group** (ASG) plus a
**scaling policy**; on Kubernetes it is a Horizontal Pod Autoscaler plus a node provisioner such as
Karpenter; on Lambda it is built into the service.

That is the second control loop.

```mermaid
flowchart LR
    S1["1 server\n(DNS A record)"] -->|"dies or saturates"| S2["2 servers\nDNS round robin"]
    S2 -->|"DNS cannot see health,\nclients cache answers"| S3["Load balancer\n+ fixed fleet"]
    S3 -->|"8.6x daily swing:\nwaste or overload"| S4["Load balancer\n+ autoscaling group"]
    S4 -->|"the two loops\nnow interact"| S5["This collection"]
```

Read the diagram left to right as a history of problems, not a history of products: each box
exists because the box before it failed in a specific way. When an interviewer asks why you need a
component, the strongest answer names the failure that created it.

## The two loops, defined precisely

A **control loop** is any mechanism that repeatedly measures something, compares it with what it
wants, and acts to close the gap. A thermostat is the standard example: it measures the
temperature, compares it with the set point, and switches the heating on or off. Both the load
balancer and the autoscaler are control loops, and describing them that way makes their behaviour
predictable.

### Loop 1 — the distribution loop (the load balancer)

- **What it decides:** which target receives *this* request or connection, and which targets are
  eligible at all.
- **What it measures:** target health (from health checks every 5–300 seconds; 30 seconds by
  default on an ALB), and for some routing algorithms the number of requests each target currently
  has in progress.
- **How fast it acts:** routing decisions take microseconds and happen per request. Eligibility
  changes take tens of seconds — with ALB defaults, a target is removed after 2 failed checks 30
  seconds apart (about 60 seconds) and admitted after 5 successful checks (about 150 seconds).
- **What it cannot do:** create capacity. A load balancer can only spread the load across the
  targets that exist.

### Loop 2 — the capacity loop (the autoscaler)

- **What it decides:** how many targets exist.
- **What it measures:** a metric aggregated across the group, sampled every 10–60 seconds.
- **How fast it acts:** minutes. Doc 01 derives **12 minutes 45 seconds** from "traffic rises" to
  "a new `catalog-search` instance is serving" with default settings, and **5 minutes 40 seconds**
  after tuning. On Kubernetes, a new pod on an existing node is about 2 minutes; needing a new node
  makes it about 3.
- **What it cannot do:** react faster than its slowest step. If the application takes 4 minutes to
  load its index, no scaling policy makes capacity arrive in less than 4 minutes.

```mermaid
flowchart TB
    subgraph L1["Loop 1 — distribution (milliseconds to ~2 minutes)"]
        R["Request arrives"] --> D{"Pick a target\n(routing algorithm)"}
        D --> T1["Target A"]
        D --> T2["Target B"]
        D --> T3["Target C"]
        HC["Health checks\nevery 30 s"] -->|"eligible / not eligible"| D
    end
    subgraph L2["Loop 2 — capacity (minutes)"]
        M["Metric: requests per target,\nCPU, queue depth"] --> C{"Above or below\ntarget value?"}
        C -->|"above"| UP["Launch targets"]
        C -->|"below"| DOWN["Terminate targets"]
    end
    T1 & T2 & T3 -->|"load produces"| M
    UP -->|"new targets register"| HC
    DOWN -->|"targets deregister"| HC
    HC -.->|"ASG ELB health check:\nunhealthy = replace"| UP
```

Look at the arrows between the two boxes, because they are the whole subject of this collection.
The load the targets serve produces the metric that drives the capacity loop. The capacity loop's
actions — launch and terminate — change the set of targets the distribution loop can choose from.
And the dotted arrow, which many teams add without thinking, lets the distribution loop's health
signal trigger the capacity loop's replacement action. Each of those arrows is a place where one
loop's behaviour becomes the other loop's input.

## The two loops run at different speeds, and that matters more than anything else

The single most useful number to carry into an interview is the ratio between how fast load can
change and how fast capacity can follow.

```mermaid
flowchart LR
    A["Routing decision\n~microseconds"] --> B["Health check removes\na dead target\n~60 s"]
    B --> C["Health check admits\na new target\n~150 s default"]
    C --> D["New pod serving\n(node available)\n~2 min"]
    D --> E["New pod serving\n(new node needed)\n~3 min"]
    E --> F["New EC2 instance serving\n(catalog-search, default)\n~12 min 45 s"]
    F --> G["New Aurora reader\n~10 min"]
```

Now place real load changes on the same scale:

- Riverbend's evening ramp goes from 11,600 to 18,000 origin requests per second over about two
  hours. That is slow relative to every box in the diagram — reactive autoscaling can follow it.
- An Availability Zone failure removes a third of capacity in seconds. Nothing in the capacity loop
  is fast enough; the capacity has to *already exist* in the other two zones.
- Gateline's onsale goes from 5,000 to 500,000 requests per second in 10 seconds. Nothing on the
  page is fast enough, including the load balancer itself.

This gives the collection its third thesis:

> **Autoscaling tracks demand. Headroom survives failure.** Autoscaling is the right tool for a
> change that is slower than your time-to-capacity. For anything faster — a zone failure, a
> retry storm, a published onsale — the capacity must be there before the event, because the
> loop that would add it is measured in minutes.

## Time to useful capacity is a sum of terms

"How long does it take to scale?" is not one number; it is a sum, and the biggest term is usually
not the one people tune. Here is the default `catalog-search` scale-out, the same one doc 01
derives line by line:

```mermaid
gantt
    title catalog-search — default settings, traffic rises at 00:00
    dateFormat mm:ss
    axisFormat %M:%S
    section Notice
    Alarm needs 3 one-minute datapoints   :n1, 00:00, 4m
    section Launch
    RunInstances to running               :l1, after n1, 45s
    Boot, cloud-init, JVM start           :l2, after l1, 90s
    section Become useful
    Download and load 14 GB index         :u1, after l2, 4m
    ALB health checks, 5 passes x 30 s    :u2, after u1, 150s
```

Five terms add to about 12 minutes 45 seconds. Ask a room of engineers how to make this faster and
most will say "use a faster instance type" or "use a smaller AMI", which attack the 45-second and
90-second bars. The two biggest bars are the 4-minute alarm (waiting for evidence) and the
4-minute index load (the application warming up), followed by 2.5 minutes of the load balancer
waiting for five consecutive passing health checks. Docs 05, 11 and 12 take each bar apart.

> **Time to useful capacity is a sum of terms, and the biggest term is rarely the one people
> tune.** It is usually application warm-up and health-check thresholds, not instance launch.

## The shared signal: health

Both loops want to know whether a target is healthy, and on AWS it is very easy to wire them to
the same answer. An ALB target group has a health check. An Auto Scaling group can be told to use
"ELB health checks", which means: *if the load balancer says an instance is unhealthy, terminate it
and launch a replacement.* Kubernetes has readiness and liveness probes. Route 53 has its own
health checks for DNS failover. Very often all four are pointed at the same URL, `/health`, which
was written by an application developer to answer a question nobody specified.

These are four different questions, and they deserve four different answers:

| Who asks | The question it should be asking | What it does with "no" |
|---|---|---|
| ALB / NLB target health | Can this target serve a request *right now*? | Stops routing to it — reversible within seconds |
| ASG with ELB health checks | Is this instance broken in a way only replacement fixes? | Terminates it — irreversible, and the replacement takes minutes |
| Kubernetes readiness probe | Should this pod receive traffic from Services? | Removes it from endpoints — reversible |
| Kubernetes liveness probe | Is this process stuck so badly that a restart is the only fix? | Restarts the container — loses in-memory state |
| Route 53 health check | Should this whole endpoint (region) receive DNS answers? | Fails over a region — large blast radius |

Now the trap. Suppose `/health` checks the database, because a developer reasonably thought "if I
can't reach the database I'm not healthy". The database has a 40-second failover. During those 40
seconds every target fails its health check at once.

- The **load balancer's** response is sensible: when *every* target in a target group is unhealthy,
  an ALB **fails open** — it routes to all of them anyway, on the logic that some answer is better
  than none (doc 05).
- The **Auto Scaling group's** response is catastrophic: it sees every instance unhealthy and starts
  terminating them, replacing each with a new instance that needs 12 minutes to become useful. The
  database recovers after 40 seconds; search is down for much longer, because the capacity loop
  destroyed the capacity that would have served the recovered traffic.

```mermaid
sequenceDiagram
    participant DB as orders-db
    participant H as /health endpoint
    participant ALB as ALB target health
    participant ASG as Auto Scaling group
    DB->>DB: failover begins (40 s)
    H->>DB: health probe queries DB
    DB-->>H: timeout
    H-->>ALB: 503 on every target
    Note over ALB: all targets unhealthy — ALB fails open, keeps routing to all
    H-->>ASG: same 503, via ELB health check type
    ASG->>ASG: mark all instances unhealthy
    ASG->>ASG: terminate and replace (12+ min each to be useful)
    DB->>DB: failover complete at 40 s
    Note over ASG: replacements still booting — outage continues long after the DB recovered
```

The distribution loop's reversible decision ("stop sending traffic for a moment") was wired into
the capacity loop's irreversible decision ("destroy this instance"). This is `H-01` in doc 05 and
`F-01` — the health-check death spiral — in doc 16, and it is the single most important coupling
failure in the collection.

> **Load balancing and autoscaling are two control loops sharing one signal.** Decide which loop
> may act on which signal. A health check that may trigger termination must only fail for faults
> that termination fixes.

## Why coupled loops misbehave: delay without memory

Control loops behave badly in predictable ways, and naming them lets you diagnose an autoscaler
from its graph. Three terms are enough:

- **Dead time** is the delay between taking an action and seeing its effect in the measurement.
  For `catalog-search`, launching an instance changes the requests-per-target metric only when the
  instance starts serving, about 8.75 minutes after the launch (from 4:00 to 12:45 in the gantt
  chart above).
- **Gain** is how big a change the loop makes per decision. "Add one instance" is low gain; "double
  the fleet" is high gain.
- **Hysteresis** is a deliberate gap between the "scale out" and "scale in" thresholds, so the loop
  does not flip back and forth around a single value.

Here is what dead time does to a loop with no memory of its own pending actions. Imagine a naive
policy on `catalog-search`: *every minute, if requests per target are above target, add 10
instances.* Demand doubles from 1,700 to 3,400 requests/second at minute 0, with 10 instances in
service (170 req/s each, exactly on target, before the jump).

```
Minute   In service   Requests/target seen   Action                  Desired
 0:00       10          340  (above 170)       — (alarm still collecting)   10
 4:00       10          340                    add 10                       20
 5:00       10          340  (new ones not serving yet)   add 10            30
 6:00       10          340                    add 10                       40
 7:00       10          340                    add 5 (hits max 45)          45
12:45       20          170  (first batch serving)        —                 45
13:45       30          113                    —                            45
14:45       40           85                    —                            45
15:45       45           76  (now far below target)       scale-in begins   45
```

The controller ordered 35 instances when 10 were enough, because for 8.75 minutes the measurement
could not see what it had already ordered. Then, with 45 instances serving 3,400 requests/second,
each target sees 76 requests/second — far below target — and the loop starts removing instances.
If it removes them as aggressively as it added them, it undershoots, latency rises, and it scales
out again. That sawtooth is called **oscillation**.

```mermaid
xychart-beta
    title "Naive controller: desired instances vs needed, demand doubles at minute 0"
    x-axis "minute" [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30]
    y-axis "instances" 0 --> 50
    line [10, 10, 20, 40, 45, 45, 45, 45, 45, 35, 15, 15, 35, 45, 45, 45]
    line [20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20, 20]
```

The flat line is what the service needed (20 instances); the other line is what the naive
controller asked for. Notice the second half: once the metric looked low, a symmetric "remove 10
a minute" rule cut the fleet to 15 by minute 20 — terminations take effect immediately, unlike
launches — which pushed requests per target to 227, above target, and the whole cycle began again
with another 8.75 minutes of dead time ahead of it. Real AWS scaling policies avoid this with exactly the two ideas the naive
one lacks: **instance warm-up** (count instances that are still warming up as capacity already
ordered, and ignore their metrics) and **asymmetry** (scale out on 3 one-minute datapoints, scale
in only after 15). Doc 12 explains both, and `P-03` covers what happens when they are
misconfigured.

When two coupled loops misbehave together, the result can be worse than oscillation: a
**metastable failure**, meaning a bad state that keeps itself going even after the original
trigger is gone. The death spiral above is one; a retry storm that keeps the fleet saturated
after the slow dependency recovers is another. Doc 16 is devoted to them.

## Where the loops live on AWS

On AWS there is not one distribution loop and one capacity loop; there is a stack of them, one per
layer, each scaling at its own speed and with its own ability (or not) to be pre-warmed. Riverbend's
request path shows the stack:

```mermaid
flowchart TB
    U["Users"] --> R53["Route 53\n(DNS, health-checked failover)"]
    R53 --> CF["CloudFront\n64,300 req/s at peak"]
    CF --> ALB["rb-public-alb\n18,000 req/s at peak"]
    ALB --> EKS["EKS pods via IP targets\nHPA + Karpenter"]
    ALB --> ASG["catalog-search\nEC2 Auto Scaling group"]
    EKS --> AUR["orders-db (Aurora)\nreader auto scaling"]
    S3["S3 uploads"] --> SQS["SQS"] --> LAM["Lambda image-resize\nconcurrency scaling"]
    LAM --> PROXY["RDS Proxy"] --> CDB["catalog-db"]
```

| Layer | Who scales it | Rough speed | Can you pre-provision it? |
|---|---|---|---|
| Route 53 | AWS, globally | Effectively always ready | Not needed |
| CloudFront | AWS, globally | Built for large, sudden spikes | Not usually needed; talk to AWS for very large events |
| ALB / NLB | AWS — you do not control the rate | Minutes for large increases; rate unpublished | Yes — LCU reservation (doc 03) |
| EKS pods | HPA, you configure | ~2 min with a node available | Yes — raise `minReplicas`, placeholder pods |
| EKS nodes | Karpenter or Cluster Autoscaler | ~1 min extra | Yes — placeholder pods, larger NodePool limits |
| EC2 ASG | Scaling policies, you configure | 5–13 min for `catalog-search` | Yes — scheduled actions, warm pools, predictive scaling |
| Lambda | AWS, per function | 1,000 execution environments per 10 s | Yes — provisioned concurrency |
| DynamoDB on-demand | AWS | Instant up to 2× previous peak | Yes — warm throughput |
| Aurora readers | Application Auto Scaling | ~10 min per reader | Yes — schedule or fix the count |

Two things to notice. First, **the layers you do not operate still have a scaling rate**, and for
the load balancer AWS does not publish it. This is the collection's first thesis:

> **A load balancer is a distributed system you do not operate.** It has its own scaling rate, its
> own health model, and its own failure modes. You design around its published behaviours, and you
> pre-provision it when you know a spike is coming.

Second, the stack is only as fast as its slowest layer for a given event. Scaling the pods in 2
minutes does not help if Aurora needs 10 minutes for a reader and the pods are waiting on reads.

## Vocabulary used across the collection

Every later doc uses these terms without re-defining them. Each is defined again, in more depth,
in the doc that owns it.

- **Listener** — a port and protocol on which a load balancer accepts connections (for example
  HTTPS on 443).
- **Rule** — on an ALB listener, a condition (host name, path, header, …) and an action (forward to
  a target group, redirect, return a fixed response). Evaluated in priority order.
- **Target** — something that receives traffic: an EC2 instance, an IP address (for example a
  Kubernetes pod), or a Lambda function.
- **Target group** — a set of targets that share a health check and routing settings.
- **Load balancer node** — one of the machines AWS runs to implement your load balancer. An ALB
  has at least one per enabled Availability Zone and more as it scales; their IP addresses are
  published in its DNS name.
- **LCU (Load Balancer Capacity Unit)** — the unit AWS bills ALB usage in, measured on four
  dimensions; you pay for whichever dimension is highest each hour (doc 18).
- **Health check** — a periodic probe the load balancer sends to each target; consecutive passes
  and failures move the target between states (doc 05).
- **Failing open** — routing to all targets when all are unhealthy, rather than to none.
- **Deregistration delay (draining)** — the time a load balancer keeps existing connections to a
  target open after the target is removed, so in-flight requests finish (doc 07).
- **Idle timeout** — how long a load balancer keeps a connection open with no data flowing.
- **Auto Scaling group (ASG)** — a set of EC2 instances that AWS keeps at a desired count, between
  a minimum and a maximum, launched from a **launch template**.
- **Desired capacity** — the number of instances the ASG is currently trying to have.
- **Scaling policy** — the rule that changes desired capacity: target tracking, step, simple,
  scheduled, or predictive (doc 12).
- **Instance warm-up** — the time after launch during which an instance's metrics are not trusted
  and it is counted as capacity already on the way.
- **Lifecycle hook** — a pause the ASG inserts when launching or terminating an instance, so your
  code can prepare or drain it (doc 11).
- **Warm pool** — pre-initialised, stopped or running instances kept beside an ASG so scale-out
  skips the slow boot steps (doc 11).
- **HPA (Horizontal Pod Autoscaler)** — the Kubernetes controller that changes a Deployment's
  replica count from metrics (doc 13).
- **Karpenter** — a Kubernetes node provisioner that launches EC2 instances directly to fit pending
  pods and removes underused nodes (**consolidation**) (doc 13).
- **Headroom** — capacity you run beyond current demand, deliberately, so that a failure or spike
  is absorbed without waiting for scaling.
- **N − k** — "the fleet with `k` units lost"; capacity planning asks what utilisation looks like
  at N − k for the largest `k` you intend to survive (doc 15).
- **Static stability** — the property that a system keeps working through a failure without having
  to make any change, such as launching instances, during the failure (doc 15).
- **Gray failure** — a partial failure that some observers see and others do not; typically real
  requests fail while health checks pass (docs 05 and 06).
- **Metastable failure** — a bad state that sustains itself after its trigger has gone (doc 16).

## The failure classes and the letters that identify them

Every failure scenario in this collection has an ID: a letter for the class (and the doc that owns
it) and a two-digit number. Later docs, the case studies and the interview answers cite scenarios
by ID, so you can follow an argument across documents.

```mermaid
flowchart TB
    subgraph DIST["The distribution loop"]
        L["L — choosing the load balancer (02)"]
        A["A — Application LB (03)"]
        N["N — Network and Gateway LB (04)"]
        H["H — health checks (05)"]
        Z["Z — zones and cross-zone (06)"]
        C["C — connections, timeouts, draining (07)"]
        T["T — TLS and edge security (08)"]
        G["G — global traffic and DNS (09)"]
        I["I — ingress on EKS (10)"]
    end
    subgraph CAP["The capacity loop"]
        E["E — EC2 Auto Scaling groups (11)"]
        P["P — scaling policies (12)"]
        K["K — Kubernetes autoscaling (13)"]
        S["S — serverless and managed scaling (14)"]
        Q["Q — capacity, headroom, quotas, Spot (15)"]
    end
    subgraph BOTH["Where they meet"]
        F["F — coupled loops and metastable failures (16)"]
        O["O — observability and triage (17)"]
        M["M — cost (18)"]
    end
    DIST --> F
    CAP --> F
```

| Letter | Class | Owning doc | The question the class answers |
|---|---|---|---|
| `L` | Load balancer choice | [02](02-the-elb-family-and-how-each-is-built.md) | Is this the right kind of load balancer, or should there be one at all? |
| `A` | Application Load Balancer | [03](03-application-load-balancer-in-depth.md) | How does request-level routing fail? |
| `N` | Network / Gateway Load Balancer | [04](04-network-and-gateway-load-balancers.md) | How does connection-level balancing fail? |
| `H` | Health checks | [05](05-health-checks-and-what-healthy-means.md) | When does "healthy" mean the wrong thing? |
| `Z` | Zones | [06](06-availability-zones-cross-zone-and-zonal-shift.md) | What happens when one zone is bad, or merely expensive? |
| `C` | Connections and draining | [07](07-connections-timeouts-keepalive-and-draining.md) | What breaks at connection boundaries — timeouts, keep-alive, drain? |
| `T` | TLS and edge security | [08](08-tls-certificates-and-edge-security.md) | What breaks where encryption and filtering happen? |
| `G` | Global traffic | [09](09-global-traffic-route53-global-accelerator-cloudfront.md) | What breaks when traffic moves between regions? |
| `I` | Ingress on EKS | [10](10-load-balancing-on-eks-aws-load-balancer-controller.md) | What breaks between Kubernetes and the AWS load balancer? |
| `E` | EC2 Auto Scaling groups | [11](11-ec2-auto-scaling-groups-in-depth.md) | What breaks in the instance lifecycle? |
| `P` | Scaling policies | [12](12-scaling-policies-and-the-control-loop.md) | Why does the loop decide the wrong thing, or nothing? |
| `K` | Kubernetes autoscaling | [13](13-kubernetes-autoscaling-on-eks.md) | What breaks between pods and nodes? |
| `S` | Serverless and managed | [14](14-serverless-and-managed-scaling.md) | What breaks when AWS scales it for you? |
| `Q` | Capacity and quotas | [15](15-capacity-planning-headroom-quotas-and-spot.md) | What happens when there is nothing to scale into? |
| `F` | Coupled loops | [16](16-coupled-loops-and-metastable-failures.md) | What breaks when the two loops interact? |
| `O` | Observability | [17](17-observability-and-triage.md) | How do you see which of the above is happening? |
| `M` | Money | [18](18-cost-of-load-balancing-and-scaling.md) | What does each choice cost, and what does cutting cost break? |

A useful rule of thumb that the case studies in [doc 19](19-case-studies.md) bear out: **the
trigger of an incident is usually in the distribution loop or an external event (`H`, `Z`, `C`,
`G`), and what makes it last is usually the capacity loop or the coupling (`E`, `P`, `F`, `Q`).**
That mirrors MicroservicesPOF's observation that triggers and durations belong to different
classes (see [`../MicroservicesPOF/04-cascading-and-metastable-failures.md`](../MicroservicesPOF/04-cascading-and-metastable-failures.md)).

## Using the model in an interview

When you are handed a "make it scale" question, the model turns into seven questions you can ask
out loud. Asking them is most of what distinguishes a staff-level answer, because each one exposes
a decision a feature list hides.

```mermaid
flowchart TD
    Q1["1. What does demand look like?\nRamp, daily curve, or step function?"] --> Q2
    Q2["2. How long do connections live?\nRequests, keep-alive, WebSocket, gRPC stream?"] --> Q3
    Q3["3. What is the real bottleneck?\nCPU, concurrency, a database, a quota?"] --> Q4
    Q4["4. What failure must we survive\nwithout scaling? One instance, one AZ, one region?"] --> Q5
    Q5["5. What is time-to-useful-capacity,\nterm by term?"] --> Q6
    Q6["6. Which loop may act on which signal?\nWho is allowed to terminate?"] --> Q7
    Q7["7. What does the headroom cost,\nand who agreed to pay it?"]
    Q1 -->|"step function"| PRE["Pre-provision every layer\n+ admission control (Gateline)"]
    Q2 -->|"long-lived"| CONN["Balancing and scaling need\nconnection lifetimes (docs 04, 07)"]
    Q4 -->|"one AZ"| HEAD["Steady-state utilisation\nabout 47% or less (doc 15)"]
```

Walk the questions in order and the design falls out. For Riverbend's search: demand is a daily
curve (question 1), so predictive plus target tracking can follow it; connections are short
requests through CloudFront's pooled origin connections (question 2), so request-level balancing
on an ALB is right; the bottleneck is CPU-bound query execution at 380 requests/second per
instance (question 3); the design must survive losing one AZ at peak without scaling (question 4),
which forces 27 instances at peak and a utilisation target near 44%; time-to-capacity is 12:45
untuned and dominated by index loading (question 5), so a warm pool is worth its cost; the ALB may
stop routing on a failed check but the ASG must only replace on EC2 status failure or a separate,
narrow liveness check (question 6); and the headroom costs real money that someone signs off on
(question 7).

For Gateline the first question ends the reactive conversation immediately: a 100× step in ten
seconds means every layer is provisioned before the onsale, and the spike is converted into a queue
by a waiting room. That is the collection's sixth thesis:

> **Nothing reactive follows a 100× step in 10 seconds.** Pre-provision every layer for a known
> event, and convert the spike you cannot scale for into a queue with admission control.

## What to take away

1. A load balancer and an autoscaler are two **control loops**: one decides *where* each request
   goes and *which* targets are eligible; the other decides *how many* targets exist.
2. They run at very different speeds — routing in microseconds, eligibility in tens of seconds,
   capacity in minutes — and the ratio between how fast load changes and how fast capacity follows
   decides whether autoscaling can help at all.
3. **Autoscaling tracks demand; headroom survives failure.** A zone failure, a retry storm and a
   published onsale are all faster than any capacity loop on AWS.
4. **Time to useful capacity is a sum of terms.** For `catalog-search` it is 12 minutes 45 seconds
   by default, and the biggest terms are waiting for evidence, application warm-up and health-check
   thresholds — not instance launch.
5. The two loops usually share one signal, **target health**. A health check that can trigger
   termination must only fail for faults that termination fixes; otherwise a 40-second database
   failover becomes a long outage (`H-01`, `F-01`).
6. Loops with **dead time and no memory of pending actions overshoot and oscillate**. Instance
   warm-up, asymmetric scale-in and hysteresis exist to stop that.
7. On AWS there is a loop per layer, including layers you do not operate. The load balancer has its
   own unpublished scaling rate, so for a known spike you reserve its capacity.
8. In an interview, ask the seven questions — demand shape, connection lifetime, bottleneck,
   failure to survive, time to capacity, who acts on which signal, and who pays for headroom —
   before you name a product.
