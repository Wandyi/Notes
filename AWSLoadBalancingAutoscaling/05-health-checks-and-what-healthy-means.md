# Health Checks — What "Healthy" Means, Who Decides It, and How Long Deciding Takes

A health check looks like the simplest component in this collection. A load balancer sends a small
request to each target every few seconds; if the target answers correctly it receives traffic, and
if it does not, it stops receiving traffic. There is almost nothing to configure and the defaults
work in a demo.

In production, health checks cause a surprising share of the outages that involve a load balancer,
and they do it in three ways that this doc takes apart one at a time.

**First, there is not one health check — there are four.** The load balancer has one, the Auto
Scaling group has one, Kubernetes has two or three per container, and Route 53 has its own. Each of
them asks a slightly different question and, more importantly, each of them takes a different
*action* when the answer is "no". One stops sending traffic. One terminates the machine. One
restarts the process. One removes a region from DNS. Wiring all four to the same HTTP endpoint is
the single most common design mistake in this area, and doc 16 shows how it turns a 40-second
database failover into a twenty-minute outage.

**Second, deciding takes time, and the defaults are slow.** With an Application Load Balancer's
default settings, a brand-new instance that is ready to serve waits up to **150 seconds** before it
receives its first request, and a crashed instance keeps receiving requests for up to a minute.
Both numbers are derived below, and both matter more than the numbers people normally tune.

**Third, the load balancer's behaviour when *everything* looks unhealthy is the opposite of what
most engineers assume.** It does not stop sending traffic. It sends traffic to every target, healthy
or not. This is called *failing open*, it is deliberate, and once you understand why AWS built it
that way you design health checks differently.

Throughout, the examples are Riverbend's: `catalog-search` (27 instances at peak on an EC2 Auto
Scaling group, 380 requests/second each), `checkout-api` (41 pods at peak on EKS, behind
`rb-public-alb`), and `orders-db` (Aurora PostgreSQL). The numbers come from
[doc 01](01-the-running-systems-and-their-numbers.md).

## Why a load balancer needs a health check at all

Start with the version that has no health check, because it works for longer than you would expect.

`rb-public-alb` has `catalog-search` registered as 27 targets. The load balancer spreads requests
across all 27. Every instance receives about `4,560 ÷ 27 = 169` requests per second at peak. Nobody
has configured anything about health.

Now one instance's Java process crashes — an `OutOfMemoryError` during an index reload. The
operating system is still running; the TCP port is closed. The load balancer does not know. It
keeps sending that instance its 169 requests per second, and every one of them fails: the load
balancer tries to open (or reuse) a connection, gets a TCP reset, and returns `502 Bad Gateway` to
the client. One twenty-seventh of all search traffic — 3.7% — now fails, and it will keep failing
until a human notices.

A health check is the fix for exactly this. The load balancer periodically sends its own request to
each target — the **probe** — and keeps a running verdict for each one. Targets that fail enough
probes in a row stop receiving traffic. Targets that pass enough in a row start receiving it again.
That is the whole idea. Everything else in this doc is about the three words that idea hides:
*periodically*, *enough*, and *in a row*.

## How an ALB health check actually works

### Every load balancer node probes every target it might route to

An Application Load Balancer is not one machine. It is a fleet of **nodes** — AWS-managed proxies —
with at least one in each Availability Zone you enabled, and more as traffic grows
([doc 02](02-the-elb-family-and-how-each-is-built.md) explains how the fleet is built). Each node
keeps its *own* opinion of each target's health, formed from its *own* probes. There is no central
health service that the nodes consult.

That has two consequences you can observe. Different nodes can briefly disagree about the same
target. And the probe rate a target receives is the number of nodes multiplied by the probe
frequency — not the probe frequency alone.

Look at the topology first. Because cross-zone load balancing is on for `rb-public-alb` (it is
always on at the ALB level — see [doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)),
every node may route to every target, so every node probes every target:

```mermaid
flowchart LR
    subgraph AZ1["use1-az1"]
        N1["ALB node 1"]
        N2["ALB node 2"]
        T1["catalog-search\n9 instances"]
    end
    subgraph AZ2["use1-az2"]
        N3["ALB node 3"]
        N4["ALB node 4"]
        T2["catalog-search\n9 instances"]
    end
    subgraph AZ4["use1-az4"]
        N5["ALB node 5"]
        N6["ALB node 6"]
        T3["catalog-search\n9 instances"]
    end
    N1 -->|"probe every 30 s"| T1
    N1 --> T2
    N1 --> T3
    N3 --> T1
    N3 --> T2
    N3 --> T3
    N5 --> T1
    N5 --> T2
    N5 --> T3
```

The diagram draws only three nodes' arrows to keep it readable; all six behave the same way. At
Riverbend's peak, repeated DNS lookups of `rb-public-alb` over a few minutes show **12 distinct
node addresses**, four per AZ. AWS does not publish node counts, so treat 12 as an observation, not
a constant. The probe arithmetic follows from it:

```
Probes per target per second  = nodes ÷ interval
                              = 12 ÷ 30 s         = 0.4 probes/s   (default interval)
                              = 12 ÷ 10 s         = 1.2 probes/s   (Riverbend's tuned interval)

catalog-search fleet, 27 targets, tuned:
                              = 27 × 1.2          = 32.4 probes/s
```

32 probes per second is nothing for a fleet serving 4,560 real requests per second, and that is the
point: **health-check load is almost never the problem; health-check correlation is.** Every one of
those probes runs the same code against the same dependencies at the same moment. If that code
touches a shared database, all 27 instances learn about a database problem at the same time, and
that is the mechanism behind `H-01`.

### The settings, and the defaults you start with

A target group's health check has seven settings. Each one is worth knowing by what it controls,
not by its name:

| Setting | What it controls | ALB default | Range |
|---|---|---|---|
| Protocol, port, path | What the probe requests — e.g. `HTTP` to port `8080`, path `/ready` | `HTTP`, traffic port, `/` | — |
| Interval | Seconds between probes from one node | 30 s | 5–300 s |
| Timeout | How long a probe waits before counting as failed | 5 s | 2–120 s |
| Healthy threshold | Consecutive successes to become healthy | 5 | 2–10 |
| Unhealthy threshold | Consecutive failures to become unhealthy | 2 | 2–10 |
| Success codes (matcher) | Which HTTP status codes count as success | `200` | 200–499 |

⚠️ The defaults differ between ALB and NLB, between the console, the API and infrastructure-as-code
providers, and they have changed over the years. Do not trust a table — including this one — for
the values *your* target groups have. Ask the API:

```bash
aws elbv2 describe-target-groups \
  --names rb-catalog-search \
  --query 'TargetGroups[].{interval:HealthCheckIntervalSeconds,timeout:HealthCheckTimeoutSeconds,healthy:HealthyThresholdCount,unhealthy:UnhealthyThresholdCount,path:HealthCheckPath,port:HealthCheckPort,matcher:Matcher.HttpCode}'
```

## The states a target moves through

A target is not simply "healthy" or "unhealthy". It moves through a small state machine, and the
state names show up in the API, in the console and in alarms, so it is worth learning them once.

Read the diagram from the top. A newly registered target starts in `initial`. It becomes `healthy`
after the healthy threshold of consecutive passes, and `unhealthy` after the unhealthy threshold of
consecutive failures. Deregistration moves it to `draining`, which [doc 07](07-connections-timeouts-keepalive-and-draining.md)
covers in detail. `unused` means it is registered but nothing can route to it — the target group is
not attached to a listener, or the target sits in an AZ the load balancer does not have enabled.
`unavailable` means health checks are turned off for the group.

```mermaid
stateDiagram-v2
    [*] --> initial: RegisterTargets
    initial --> healthy: healthy threshold passes in a row
    initial --> unhealthy: unhealthy threshold failures in a row
    healthy --> unhealthy: unhealthy threshold failures in a row
    unhealthy --> healthy: healthy threshold passes in a row
    healthy --> draining: DeregisterTargets
    unhealthy --> draining: DeregisterTargets
    initial --> draining: DeregisterTargets
    draining --> [*]: deregistration delay ends
    unused --> initial: AZ enabled or TG attached
    [*] --> unused: registered where nothing routes
```

Each non-healthy state also carries a **reason code**, and the reason code is the first thing to
read when a target will not go healthy. The ones you will meet:

| Reason code | Plain meaning |
|---|---|
| `Elb.RegistrationInProgress` | The load balancer is still setting up the target |
| `Elb.InitialHealthChecking` | Probes have started; not enough passes yet |
| `Target.ResponseCodeMismatch` | The target answered, with a status code the matcher does not accept |
| `Target.Timeout` | The probe did not get an answer within the timeout |
| `Target.FailedHealthChecks` | Connection-level failure — refused, reset |
| `Target.NotInUse` | Registered, but nothing routes to it (`unused`) |
| `Target.DeregistrationInProgress` | It is `draining` |
| `Target.IpUnusable` | The IP address is not usable — often a pod IP that no longer exists |

```bash
aws elbv2 describe-target-health \
  --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason,TargetHealth.Description]' \
  --output table
```

## How long deciding takes — the detection arithmetic

Two durations matter, and they are governed by different settings.

**Time to remove a broken target** is governed by the *unhealthy* threshold:

```
removal time ≈ alignment + (unhealthy_threshold − 1) × interval   (+ timeout, if probes hang)

alignment: the crash happens at a random point between two probes, so somewhere in
           [0, interval) passes before the first failed probe — half an interval on average.
           The verdict flips on the LAST failed probe, so the first failure costs only
           the alignment and each further failure costs one interval.

Defaults (30 s, unhealthy 2):  [0, 30) s + 1 × 30 s = 30 to 60 s, about 45 s on average
                               (+5 s if the target hangs rather than refusing connections)
Tuned    (10 s, unhealthy 2):  [0, 10) s + 1 × 10 s = 10 to 20 s
```

**Time to admit a new target** is governed by the *healthy* threshold:

```
admission time ≈ alignment + (healthy_threshold − 1) × interval

The first passing probe arrives somewhere in [0, interval) after the application
becomes ready; each further pass needs one more interval.

Defaults:  [0, 30) s + 4 × 30 s = 120 to 150 s after the application is ready
Tuned:     [0, 10) s + 1 × 10 s = 10 to 20 s
```

Put both on one timeline. The top two bars are a `catalog-search` instance crashing under default
and tuned settings; the bottom two are a fresh instance becoming ready under each. Look at how much
of the bottom bars is pure waiting:

```mermaid
gantt
    title Health-check decision time for one target, default vs tuned
    dateFormat mm:ss
    axisFormat %M:%S
    section Crash, defaults
    Alignment before first failed probe :a1, 00:00, 30s
    Second failed probe 30 s later :a2, after a1, 30s
    section Crash, tuned
    Alignment :b1, 00:00, 10s
    Second failed probe 10 s later :b2, after b1, 10s
    section New instance, defaults
    Alignment before first pass :c1, 00:00, 30s
    Four more passes 30 s apart :c2, after c1, 120s
    section New instance, tuned
    Alignment :d1, 00:00, 10s
    One more pass :d2, after d1, 10s
```

Now attach requests to those durations, because seconds are abstract and failed requests are not.

```
A catalog-search instance crashes at peak. It was receiving 169 req/s.

Defaults: 30–60 s until removal → 169 × 30 = 5,070 to 169 × 60 = 10,140 failed requests
Tuned:    10–20 s until removal → 169 × 10 = 1,690 to 169 × 20 =  3,380 failed requests
```

And for admission: the new instance itself loses nothing, but the *rest of the fleet* runs hotter
for those 120–150 seconds than it would have. When the fleet is scaling out because it is already
above target, two extra minutes above target is two extra minutes on the steep part of the
utilisation curve (MicroservicesPOF's
[doc 12](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md) derives that curve).
This is the term that makes `catalog-search` take 12 minutes 45 seconds to add useful capacity under
default settings — the last 2 minutes 30 seconds of that figure is health-check admission alone
(the full timeline is in [doc 01](01-the-running-systems-and-their-numbers.md), and `H-02` below).

Why not set everything to the minimum? Because the same thresholds that make detection fast make
*false* detection easy. With a 10-second interval and an unhealthy threshold of 2, a target that
cannot answer for 20 seconds — a long garbage-collection pause, a brief CPU stall during an index
merge — is removed. `H-06` covers that trade. Riverbend's choice is **interval 10 s, timeout 4 s,
healthy 2, unhealthy 3**: about 10–20 s to admit, about 20–34 s to remove (`[0, 10) + 2 × 10`, plus
the 4 s timeout when a target hangs), and a stall has to cover three consecutive probes — about 24
seconds (`10 + 10 + 4`) — before capacity is withdrawn.

## There are four health systems, and each takes a different action

This is the section to read twice. When an engineer says "the instance failed its health check",
they could mean any of four unrelated systems, and the consequence differs by orders of magnitude.

The flowchart traces one unhealthy verdict from each system to its action. Look at the right-hand
column — the actions get more destructive as you go down:

```mermaid
flowchart LR
    ELB["ELB target health\nprobe from each LB node"] -->|"fails threshold"| A1["Stop routing new requests\nto this target"]
    K8R["Kubernetes readiness probe\nkubelet, every 10 s"] -->|"fails 3 times"| A2["Remove pod from Service\nendpoints and ALB via\nreadiness gate"]
    K8L["Kubernetes liveness probe\nkubelet, every 10 s"] -->|"fails 3 times"| A3["Kill and restart\nthe container"]
    ASG["ASG health check\nEC2 status, or ELB if enabled"] -->|"unhealthy once"| A4["Terminate the instance\nand launch a replacement"]
    R53["Route 53 health check\nchecker fleet, 30 s or 10 s"] -->|"fails threshold"| A5["Stop answering DNS\nwith this endpoint"]
```

Put the same information in a table, adding the question each system *should* be asking — because
the action decides what question is safe:

| System | Action on "unhealthy" | Cost of a false "unhealthy" | The question it should ask |
|---|---|---|---|
| ELB target health | Stop routing to this target | Small: one target's share moves to the others | "Can this target serve a request **right now**?" |
| Kubernetes readiness | Remove pod from endpoints | Small, same as above | Same question |
| Kubernetes liveness | Restart the container | Medium: cold start, lost in-memory state | "Is this process **wedged beyond self-recovery**?" |
| ASG health (type `ELB`) | Terminate and replace the instance | Large: minutes of lost capacity, a new cold instance | "Is this **machine** broken beyond repair?" |
| Route 53 | Remove an endpoint — often a whole region — from DNS | Very large: a region's traffic moves | "Is this **region's entry point** able to serve?" |

The pattern is the collection's second thesis in table form. **The more destructive the action, the
narrower and more local the question must be.** A question like "can I reach the database?" is a
reasonable input to a decision to *route around* a target; it is a terrible input to a decision to
*terminate* one, because the database being unreachable is not something a new instance will fix.
The termination will be repeated on the new instance, and on the next, and the fleet will be
replaced while the database recovers. That is `F-01` in [doc 16](16-coupled-loops-and-metastable-failures.md).

The ASG side has its own vocabulary worth defining. An Auto Scaling group's **health check type**
is `EC2` by default, which means it only acts on EC2 status checks — hardware and hypervisor
failures, an instance that is impaired at the machine level. Setting it to `ELB` makes the group
*also* treat a load balancer "unhealthy" verdict as grounds for termination. The **health check
grace period** is how long after launch the group ignores load balancer verdicts, so a booting
instance is not killed for failing probes while it boots. [Doc 11](11-ec2-auto-scaling-groups-in-depth.md)
covers both, and `E-01` is what happens when the grace period is shorter than the boot.

## Shallow, deep, and designing the endpoint

A **shallow** health check confirms the process is up and its HTTP server answers — typically a
handler that returns `200` without doing anything. A **deep** health check also exercises the
target's dependencies: it queries the database, pings the cache, perhaps calls another service.

The naive argument for deep checks is persuasive: "a target that cannot reach the database cannot
serve, so it should be marked unhealthy". Follow it through with Riverbend's original
`checkout-api` handler:

```go
// The original /health — used for the ALB check AND the liveness probe.
func health(w http.ResponseWriter, r *http.Request) {
    ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
    defer cancel()
    if err := ordersDB.PingContext(ctx); err != nil {      // orders-db, shared by all 41 pods
        http.Error(w, "db", http.StatusServiceUnavailable)
        return
    }
    if err := redis.Ping(ctx).Err(); err != nil {          // session cache, shared
        http.Error(w, "redis", http.StatusServiceUnavailable)
        return
    }
    w.WriteHeader(http.StatusOK)
}
```

The argument is correct for *one* target with a *private* problem — a pod whose connection pool is
wedged, say. It is wrong for a *shared* problem, because a shared problem fails every target's
check at once, and "route around the unhealthy targets" has nowhere to route. The check has turned
a dependency failure into a total capacity failure, and if the same endpoint drives liveness or ASG
replacement, into a restart storm as well.

Riverbend's rewrite separates the questions, following the table above:

```mermaid
flowchart TD
    Q1{"Is the process able to\naccept and answer HTTP?"} -->|no| L1["/livez fails\nkubelet restarts container"]
    Q1 -->|yes| Q2{"Has startup finished?\nconfig loaded, pools created,\ncaches warm"}
    Q2 -->|no| R1["/ready returns 503\nnot yet in rotation"]
    Q2 -->|yes| Q3{"Is something wrong that is\nPRIVATE to this target?\nwedged pool, local disk full,\ndraining after SIGTERM"}
    Q3 -->|yes| R2["/ready returns 503\nLB routes around this target"]
    Q3 -->|no| R3["/ready returns 200"]
    Q3 -.->|"shared dependency down?"| M1["Do NOT fail /ready.\nEmit a metric, serve degraded\nor fail fast per request"]
```

Read it from the top. Liveness asks only whether the process can answer at all. Readiness asks
whether startup has finished and whether anything *private* to this target is broken. A shared
dependency's health — `orders-db`, the session cache — is deliberately not an input to either
endpoint; it is reported as a metric and handled per request (fail fast, serve a degraded page,
shed load). The rewritten handlers are short:

```go
func livez(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) }

func ready(w http.ResponseWriter, r *http.Request) {
    switch {
    case shuttingDown.Load():               // set on SIGTERM, see doc 07 and doc 10
        http.Error(w, "draining", http.StatusServiceUnavailable)
    case !startupComplete.Load():
        http.Error(w, "starting", http.StatusServiceUnavailable)
    case localPoolWedged():                 // private: this pod's pool has had 0 successful
        http.Error(w, "pool", http.StatusServiceUnavailable) // checkouts for 30 s while peers succeed
    default:
        w.WriteHeader(http.StatusOK)
    }
}
```

When *not* to follow this advice: if a target has a genuinely private dependency — a sidecar, a
local cache file, a per-instance license — checking it in readiness is correct. And for
`catalog-search`, whose 14 GB index is loaded per instance, "is my index loaded and complete?" is
a private check that belongs in readiness. The rule is not "never check dependencies"; it is "never
let a *shared* dependency's failure mark *every* target unhealthy at once".

## What happens when every target is unhealthy: failing open

Here is the behaviour that surprises people. When **every** registered target in a target group is
unhealthy, an Application Load Balancer does not return errors for every request. It routes to
**all** the targets, as if they were all healthy. A Network Load Balancer does the same (`N-05` in
[doc 04](04-network-and-gateway-load-balancers.md)). This is **failing open**: when the health
signal says "nothing works", the load balancer stops trusting the health signal.

Why would AWS build it that way? Because of exactly the deep-health-check mistake above. When every
target fails at once, the most likely explanation is not that every target broke at once — it is
that the health check itself, or a shared dependency it touches, is wrong. Sending traffic anyway
means that if the targets can in fact serve (many requests do not touch the failed dependency at
all), they do. Failing closed would guarantee a total outage; failing open gives the service a
chance.

Two refinements, added in 2022, let you tune this per Availability Zone. They are target group
attributes, and they are easiest to understand as two separate questions the load balancer asks
about each zone:

- **DNS failover threshold** (`target_group_health.dns_failover.minimum_healthy_targets.count` /
  `.percentage`): "Does this zone have enough healthy targets that I should keep advertising this
  zone's load balancer node addresses in DNS?" If not, the zone's addresses are withdrawn and
  clients resolve to the other zones. If *every* zone falls below the threshold, all addresses are
  advertised again — fail open at the DNS level.
- **Routing failover threshold** (`target_group_health.unhealthy_state_routing.minimum_healthy_targets.count`
  / `.percentage`): "Below how many healthy targets should I give up on health and route to *all*
  targets?" The default is a count of 1, which is the classic behaviour: fail open only when zero
  are healthy.

The decision tree shows how one request is routed under these rules. Start at the top with a request
arriving at a node:

```mermaid
flowchart TD
    S["Request arrives at an ALB node"] --> C1{"Healthy targets in the\ntarget group?"}
    C1 -->|"some"| C2{"Healthy count at or above the\nrouting failover threshold?"}
    C2 -->|yes| R1["Route only to healthy targets"]
    C2 -->|no| R2["Fail open: route to all targets,\nhealthy and unhealthy"]
    C1 -->|"none"| R2
    S -.-> D1{"Separately, for DNS: zone's healthy\ntargets at or above the DNS\nfailover threshold?"}
    D1 -->|yes| D2["Keep this zone's node IPs in DNS"]
    D1 -->|no| D3{"Every zone below threshold?"}
    D3 -->|no| D4["Withdraw this zone's node IPs\nclients move to other zones"]
    D3 -->|yes| D5["Advertise all zones again\nfail open at DNS"]
```

⚠️ Failing open has a sharp edge: **it hides a broken health check.** If the health check path
starts returning `404` after a framework upgrade, every target goes unhealthy, the load balancer
fails open, and *everything keeps working* — so nobody notices that health checking has silently
stopped. The next time a target really breaks, it keeps receiving traffic, because health checking
is off in all but name. `H-07` is that incident. The defence is an alarm on a sustained non-zero
`UnHealthyHostCount` and on `HealthyHostCount` reaching zero, which [doc 17](17-observability-and-triage.md)
builds.

Confirm the thresholds on a target group:

```bash
aws elbv2 describe-target-group-attributes --target-group-arn "$TG_ARN" \
  --query "Attributes[?starts_with(Key,'target_group_health')]" --output table
```

## The failure catalogue

### H-01 · Deep health check on a shared dependency marks every target unhealthy at once

**What you see.** A dependency has a brief problem — at Riverbend, `orders-db`'s writer failed over
to a reader, which took 40 seconds. Within 20–40 seconds, `UnHealthyHostCount` for `checkout-api`
jumps from 0 to 41 — every pod. Error rates spike far beyond what the 40-second failover alone
should cause, and recovery takes many minutes after the database is back.

**Mechanism.** Every pod's `/health` called `PingContext` on `orders-db` with a 3-second timeout.
During the failover the writer endpoint did not answer, so every probe from every node to every pod
failed at the same time. With interval 10 s and unhealthy threshold 2, all 41 pods were marked
unhealthy within about 20 seconds. Then three different things happened, and only one of them was
harmless:

```mermaid
sequenceDiagram
    participant DB as orders-db writer
    participant P as checkout-api pods x41
    participant ALB as rb-public-alb
    participant K as kubelet liveness
    Note over DB: t=0 failover begins, writer unreachable for 40 s
    ALB->>P: probe /health
    P->>DB: PingContext, 3 s timeout
    DB--xP: no answer
    P-->>ALB: 503
    Note over ALB: t=20 s, all 41 unhealthy, ALB fails open and keeps routing
    K->>P: probe /health, same endpoint
    P-->>K: 503
    Note over K: t=30 s, 3 failures, kubelet restarts all 41 containers
    Note over DB: t=40 s, new writer accepts connections
    Note over P: t=40 to 115 s, cold starts, pools reconnect, caches empty
    Note over ALB: requests now fail because pods are restarting, not because of the DB
```

The ALB's fail-open was the harmless part — it kept sending traffic, and requests that did not need
the writer would have succeeded. The harm came from the liveness probe sharing the endpoint: the
kubelet restarted every container, converting a 40-second dependency blip into a fleet-wide cold
start that lasted until about 115 seconds, plus a reconnection surge against the new writer. On an
EC2 Auto Scaling group with health check type `ELB`, the equivalent is worse — instances are
terminated and replaced, which takes the 12 minutes 45 seconds derived in doc 01 (`F-01`).

**Confirm it.** Look for `UnHealthyHostCount` rising across *all* targets within one or two probe
intervals, correlated with a dependency event, and for the reason code:

```bash
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].TargetHealth.[State,Reason]' --output text | sort | uniq -c
#   41 unhealthy  Target.ResponseCodeMismatch      ← every target, same reason, same minute

kubectl -n checkout get pods -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
```

**Recover.** If restarts are in progress, stop them from repeating: temporarily point the liveness
probe at a trivial path (or remove it) with a fast rollout, and on an EC2 group suspend the
replacement process (`aws autoscaling suspend-processes --scaling-processes ReplaceUnhealthy`), then
resume it after recovery — `E-06` is what happens if you forget the resume.

**Prevent.** Separate the endpoints as in the design section: `/livez` trivial, `/ready` checks
only private conditions. Never put a shared dependency in a check whose action is restart or
terminate. Alarm on the dependency directly instead.

### H-02 · Default thresholds delay new capacity by about 150 seconds

**What you see.** Scale-out events "work" — instances launch, the ASG reports them `InService` —
yet latency stays high for two to three minutes after they boot. The target group shows the new
targets in `initial` with reason `Elb.InitialHealthChecking` long after the application log says
"ready".

**Mechanism.** The admission arithmetic: with interval 30 s and healthy threshold 5, a target
becomes healthy 120–150 s after it is ready. In `catalog-search`'s default 12 minutes 45 seconds to
useful capacity, the final 2 minutes 30 seconds (worst case) is this wait. Nobody tunes it because it
is invisible — the instance is "up".

**Confirm it.** Compare the application's ready timestamp with the moment `HealthyHostCount` rises:

```bash
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='initial'].[Target.Id,TargetHealth.Reason]"
```

**Recover.** Nothing to recover — the capacity arrives eventually. If you are mid-incident and
waiting on it, lowering the healthy threshold takes effect for subsequent probes.

**Prevent.** Set interval 10 s and healthy threshold 2 for request-serving targets (admission in
10–20 s). Make sure the readiness endpoint only returns `200` when the target is genuinely warm, so
a faster admission does not admit a cold target (`A-03`).

### H-03 · Health check passes while real traffic fails

**What you see.** One target's error rate or latency is much worse than its peers, or its responses
are wrong — yet it reports healthy. At Riverbend, one `catalog-search` instance loaded a truncated
index after an S3 download was cut short; it answered searches with `200` and too few results for
six hours.

**Mechanism.** The health check exercised a different code path from real requests. `/ping`
returned `200` because the HTTP server was up; it never touched the index. This is a **gray
failure**: the component is neither up nor down, and the health signal and the user experience
disagree. Health checks are, by design, a tiny sample of a tiny path.

**Confirm it.** Break down errors and latency per target from the ALB access logs (fields
`target:port`, `target_status_code`, `target_processing_time` — see doc 17), and look for one
target that differs from the median:

```sql
SELECT target_ip, count(*) AS reqs,
       avg(target_processing_time) AS avg_s,
       sum(CASE WHEN target_status_code LIKE '5%' THEN 1 ELSE 0 END) * 1.0 / count(*) AS err_rate
FROM alb_logs
WHERE day = '2026/11/20' AND request_url LIKE '%/api/search%'
GROUP BY target_ip ORDER BY err_rate DESC LIMIT 10;
```

**Recover.** Deregister the target manually (`aws elbv2 deregister-targets`), then investigate it
while it drains — do not terminate it before you have looked.

**Prevent.** Make readiness check what the target uniquely needs (for `catalog-search`: index
document count within 0.1% of the manifest). Use the weighted-random routing algorithm with
Automatic Target Weights where it fits ([doc 03](03-application-load-balancer-in-depth.md)) —
it down-weights targets with anomalous error rates, although it cannot detect a wrong `200`. Add
synthetic canary requests that check answers, not just status codes.

### H-04 · The health endpoint starves under load and removes busy-but-fine targets

**What you see.** During a traffic surge, targets go unhealthy one after another with reason
`Target.Timeout`. Each removal makes the remaining targets busier; then they time out too. The
surge that should have been absorbed by scaling becomes an outage, ending with every target
unhealthy and the load balancer failing open.

**Mechanism.** The health endpoint shares the request queue with real work. Riverbend's
`recommendations-api` is a Node.js service — one event loop per process. At saturation the event
loop lag reached 6 seconds, so the health probe waited 6 seconds to be handled, and the 5-second
timeout counted it as a failure. The target was not broken; it was busy. Removing it moved its load
onto its neighbours:

```
12 targets at 95% utilisation. Two time out and are removed.
Remaining 10 targets: 12 × 95% ÷ 10 = 114% → saturated → their probes time out next
Remaining 7 after the next round: 12 × 95% ÷ 7 = 163% → collapse
```

Health checking has turned overload into capacity *removal*, which is the opposite of what overload
needs.

**Confirm it.** Reason `Target.Timeout` across many targets during a load peak, with CPU or
event-loop lag high, and the application itself serving (slowly) when you `curl` it directly.

**Recover.** Raise the health check timeout temporarily (it takes effect on the next probes), add
capacity, and shed load at the edge.

**Prevent.** Serve the readiness endpoint on a path that does not queue behind real work — a
separate listener or thread, or at least ahead of the work queue. Size the timeout against the
worst lag you are willing to call "healthy". Signal overload by shedding (fast `503` or `429` on
real requests) and by scaling, never by failing health.

### H-05 · The four health systems disagree

**What you see.** Contradictions. A `catalog-search` instance sits `unhealthy` in the target group
for three days while the ASG reports it `Healthy` and does nothing. Or the reverse: the ASG
terminates instances the load balancer was happily routing to.

**Mechanism.** Each system has its own question, threshold and action, and nothing reconciles them.
The four combinations of "ELB says" and "ASG health check type" behave like this:

| ELB verdict | ASG type `EC2` | ASG type `ELB` |
|---|---|---|
| healthy | Serving, fine | Serving, fine |
| unhealthy | **Stuck forever**: not routed to, never replaced, still paid for | Replaced after the grace period — correct *if* the check is local, a spiral (`F-01`) if it is deep |

The stuck case is common on groups created before anyone enabled ELB health checks: instances that
fail the load balancer's probe consume a slot of capacity indefinitely.

**Confirm it.** Compare the two views side by side:

```bash
aws autoscaling describe-auto-scaling-instances \
  --query "AutoScalingInstances[?AutoScalingGroupName=='rb-catalog-search'].[InstanceId,HealthStatus,LifecycleState]" --output text
aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output text
```

**Recover.** For stuck instances, mark them unhealthy explicitly so the group replaces them:
`aws autoscaling set-instance-health --instance-id i-0abc… --health-status Unhealthy`.

**Prevent.** Decide deliberately, per tier, which system may take which action, and write it in the
service's runbook. For EC2 tiers, health check type `ELB` *with a local-only readiness check* and a
grace period longer than the measured boot time.

### H-06 · Pauses and tight timeouts make targets flap

**What you see.** Targets alternate between healthy and unhealthy every minute or two.
`HealthyHostCount` is a sawtooth. Each flap shifts load around the fleet.

**Mechanism.** The detection window is shorter than routine pauses. `catalog-search` once ran with
interval 5 s, timeout 2 s, unhealthy threshold 2: two consecutive probes fail if the pause covers
one probe and its 2-second timeout plus the next probe 5 seconds later — so a pause of about 7
seconds (`5 + 2`) could remove the instance, and one of 12 seconds certainly would. Its old garbage collector produced occasional 4–8 second
pauses during index merges, so instances were removed and re-admitted throughout the day, and every
removal moved 169 req/s onto 26 other instances.

**Confirm it.** Correlate target state changes with GC logs or CPU stalls on the same instance; the
reason code alternates between `Target.Timeout` and healthy.

**Recover.** Loosen the unhealthy threshold or timeout; the change takes effect immediately.

**Prevent.** Make the removal window longer than the longest pause you accept as normal: Riverbend's
interval 10 s, unhealthy threshold 3 and 4 s timeout tolerate pauses up to about 24 seconds. Fix the pauses
themselves (a low-pause collector) rather than tuning around them forever.

### H-07 · The health check silently stopped checking anything

**What you see.** Nothing, which is the problem. Months later a real target failure is not
detected: a crashed instance keeps receiving traffic, and investigation shows `HealthyHostCount` has
been **zero** for weeks while traffic flowed normally.

**Mechanism.** A framework upgrade changed `/health` to redirect to `/health/` with a `301`. The
matcher accepts only `200`, so every target became unhealthy with `Target.ResponseCodeMismatch`.
The load balancer failed open and routed to everything, so users saw no change. Health checking was
now disabled in effect, and nobody had an alarm on it.

**Confirm it.**

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name HealthyHostCount --statistics Minimum --period 3600 \
  --start-time 2026-10-20T00:00:00Z --end-time 2026-11-20T00:00:00Z \
  --dimensions Name=TargetGroup,Value=targetgroup/rb-catalog-search/6d0ecf831eec9f09 \
               Name=LoadBalancer,Value=app/rb-public-alb/50dc6c495c0c9188
```

**Recover.** Fix the path or the matcher, and watch targets move to `healthy`.

**Prevent.** Alarm when `HealthyHostCount` is below the expected minimum, and when
`UnHealthyHostCount` is above zero for longer than a deploy takes. Test the health path in CI
against the exact matcher.

### H-08 · A network rule blocks the probes

**What you see.** Right after a security-group change, every target in one target group goes
unhealthy with `Target.Timeout`, yet the application answers when you `curl` it from inside the VPC.
Traffic keeps flowing because of fail-open, which delays the diagnosis.

**Mechanism.** Health probes come from the load balancer nodes' addresses in the load balancer's
subnets, and to the *health check* port, which may differ from the traffic port. Riverbend moved
`catalog-search`'s health endpoint to management port `8081` but the instance security group allowed
the ALB's security group only on `8080`. Real traffic passed; probes were dropped.

**Confirm it.** VPC Flow Logs for the instance ENI show `REJECT` on port 8081 from the load
balancer's subnet addresses.

**Recover.** Add the ingress rule for the health check port from the load balancer's security group.

**Prevent.** Define the health check port and the security-group rule in the same infrastructure
module, so one cannot change without the other.

### H-09 · A failover threshold set "to be safe" pulls a whole zone out of DNS

**What you see.** One or two targets in a zone fail, and the zone's traffic vanishes — the
remaining zones absorb 50% more load each, and latency rises across the service.

**Mechanism.** Someone set `target_group_health.dns_failover.minimum_healthy_targets.percentage` to
`80` on a target group with cross-zone load balancing turned off. `catalog-search` has 9 targets per
zone at peak; two failures leave `7 ÷ 9 = 77.8%`, below 80%, so the load balancer withdraws that
zone's node addresses from DNS. The zone still had 7 working targets. The remaining 18 targets now
carry `4,560 ÷ 18 = 253` req/s each — 67% of their 380 req/s capacity, survivable by design, but
only because the fleet was sized for one zone's loss (`Q-01`). A second zone dipping below 80% at
the same time would push the load balancer into DNS-level fail-open.

**Confirm it.** Check the attribute, and look for the zone's node addresses missing from
`dig +short` results while the zone still has healthy targets.

**Recover.** Set the threshold back to a count of 1 or a modest percentage.

**Prevent.** Choose the threshold from arithmetic, not instinct: the threshold should trigger only
when the zone's remaining targets cannot carry the zone's share. For `catalog-search`, that is about
`ceil(4,560 ÷ 3 ÷ 380) = 4` targets — a count of 4, not 80%.

### H-10 · Health-check traffic multiplied by many load balancers becomes real load

**What you see.** A service's access logs show health probes as a large fraction of all requests,
and a deep check's database queries show up in the database's top-queries list.

**Mechanism.** `partner-gateway` pods are registered in four target groups — the TLS listener and the
PrivateLink listener of `rb-partner-nlb`, an internal ALB and `rb-public-alb`. Each load balancer's
nodes probe independently:

```
Probes per pod per second ≈ Σ over target groups (nodes ÷ interval)
  rb-public-alb      12 nodes ÷ 10 s = 1.2
  internal ALB        6 nodes ÷ 10 s = 0.6
  rb-partner-nlb TLS  3 nodes ÷ 10 s = 0.3   (counting one probing address per zone)
  PrivateLink TG      3 nodes ÷ 10 s = 0.3
  kubelet readiness + liveness         0.2
                                     = 2.6 probes per pod per second
× 30 pods = 78 probes/s, each running a deep check with two database queries = 156 queries/s
```

156 queries per second is a measurable share of a small database's load, and every one of them
fires in the same instant during a dependency problem.

**Confirm it.** Count requests by user agent in the access logs — ALB probes identify themselves as
`ELB-HealthChecker/2.0`.

**Recover.** Shallow the check; raise the interval on the less important target groups.

**Prevent.** Keep readiness checks cheap and local (the design section), and treat "how many load
balancers probe this service" as part of its design.

## What to take away

1. **There are four health systems** — ELB target health, Kubernetes readiness and liveness, ASG
   health, Route 53 — and each takes a different action. Name which one you mean.
2. **The more destructive the action, the narrower the question.** Routing around a target can use
   a broad readiness question; restarting or terminating it must use only "is *this* process or
   machine broken beyond self-repair?".
3. **Never let a shared dependency fail every target's check at once.** Report shared dependencies
   as metrics and handle them per request; keep readiness local.
4. **Detection time is arithmetic.** Removal ≈ alignment + (unhealthy threshold − 1) × interval;
   admission ≈ alignment + (healthy threshold − 1) × interval. The ALB defaults make admission up to 150
   seconds, which is the last 2 minutes 30 seconds of `catalog-search`'s 12-minute-45-second
   scale-out.
5. **Faster detection costs false positives.** Make the removal window longer than any pause you
   consider normal; Riverbend's interval 10 s, timeout 4 s, healthy 2, unhealthy 3 tolerates pauses
   up to about 24 seconds.
6. **Load balancers fail open when every target is unhealthy.** That protects you from a broken
   health check, and it also hides one — alarm on `HealthyHostCount` and sustained
   `UnHealthyHostCount`.
7. **Overload must never look like ill health.** A busy target that times out its probe is removed,
   and its load moves to targets that are just as busy. Serve probes off the work queue and signal
   overload by shedding and scaling.
8. **Probes are cheap but correlated.** The rate is nodes ÷ interval per target group; the danger is
   not the rate but that every probe on every target hits the same dependency in the same second.
