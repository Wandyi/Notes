# Staff Interview Questions — Load Balancing and Autoscaling on AWS

This document is a question bank with model answers, written for the interview itself. Every answer
uses the numbers from [doc 01](01-the-running-systems-and-their-numbers.md), so you can rehearse
with concrete figures instead of "it depends", and every answer cites the scenario IDs where the
mechanism is explained in full. If an answer here feels thin, the cited doc is where the depth is.

Three things to know before you start.

**First, the questions are not trivia.** An interviewer at a company with heavy AWS infrastructure
already knows that you know what an ALB is. What they are trying to find out is whether you have a
working model of how the pieces behave under stress — how long each one takes, what it is looking
at when it decides, and what happens when two of them disagree. The model answers below are long
because they show that reasoning out loud. In a real interview you would say the first third, then
let the interviewer pull the rest out of you with follow-ups.

**Second, each question has a "weak answer" section.** Read it. Most candidates who fail these
questions do not say anything false; they say something true but shallow, and stop. Knowing what
the shallow version sounds like is the fastest way to avoid giving it.

**Third, this document has no summary section at the end.** The section on scoring is the summary.

## How a staff answer on this topic is scored

Interviewers for staff roles usually score an answer on a handful of dimensions, even when they do
not use a written rubric. For load balancing and autoscaling the dimensions are predictable, and you
can aim at them deliberately.

1. **Shape before products.** Does the candidate describe the two loops, the signals they act on,
   and the delays involved, before naming services? (Doc 00.)
2. **Numbers, derived.** Does the candidate produce a number — instance count, failover time, LCU
   count, time to capacity — and show where it came from? A number with visible arithmetic can be
   argued with; a number without it cannot.
3. **The failure the design survives.** Does the candidate say which failure the design is sized
   for (one instance, one Availability Zone, one Region), and what it costs to survive it?
4. **Coupling.** Does the candidate notice where one loop's output becomes another loop's input —
   health checks driving replacement, retries driving scaling, scaling driving database
   connections?
5. **Operability.** Does the candidate say how they would know the design is working: which metric,
   which alarm, which log field, and what they would do at 3 a.m.?
6. **When not to.** Does the candidate say where the design would be over-engineered, and what they
   would leave out?

The difference between a senior answer and a staff answer is mostly dimensions 3 and 4. A senior
engineer configures each component correctly. A staff engineer explains how the correctly
configured components interact during a failure, and designs so that the interaction is safe.

```mermaid
flowchart TD
    A["Candidate names products\n(ALB, ASG, target tracking)"] --> B{"Explains the loops,\nsignals and delays?"}
    B -->|no| J["Junior or mid-level answer"]
    B -->|yes| C{"Derives numbers\nwith visible arithmetic?"}
    C -->|no| S1["Senior answer, weak on evidence"]
    C -->|yes| D{"Names the failure the design\nsurvives, and what it costs?"}
    D -->|no| S2["Solid senior answer"]
    D -->|yes| E{"Finds the coupling between\nthe two loops?"}
    E -->|no| S3["Strong senior answer"]
    E -->|yes| F{"Says how it is operated\nand when not to build it?"}
    F -->|no| ST1["Staff answer with gaps"]
    F -->|yes| ST2["Clear staff answer"]
```

Read the tree from the top: each "yes" moves you down one level, and each level corresponds to one
of the six dimensions. Notice that the tree does not reward knowing more features. It rewards
connecting the features to failures and to each other.

### A structure you can use for any "make it scale" question

Most of the questions below can be answered with the same skeleton. It is the seven questions from
[doc 00](00-the-mental-model-two-control-loops.md), turned into an order of speaking.

```mermaid
flowchart LR
    R["1. Restate the demand\nshape and the SLO"] --> F["2. Name the failure\nto survive"]
    F --> D["3. Draw the path\nand each loop"]
    D --> N["4. Derive the numbers:\ncapacity, headroom,\ntime to capacity"]
    N --> C["5. Walk one failure\nthrough the design"]
    C --> O["6. What you would\nwatch and alarm on"]
    O --> W["7. What you would\nnot build, and why"]
```

Step 5 is where most of the marks are. Pick one failure — a zone loss, a database failover, a
deploy — and narrate what each loop does, second by second. If your design survives that narration,
say so; if it does not, say what you would change. Interviewers trust a candidate who finds a flaw
in their own design more than one who claims there is none.

---

## Part 1 — Choosing and understanding the load balancer

### Q1. When would you use an ALB, an NLB, or a Gateway Load Balancer — and when would you use no load balancer at all?

**What it is testing.** Whether you choose by mechanism (what each one terminates and balances)
rather than by habit.

**Model answer.** Start with what each one is. An **Application Load Balancer** terminates HTTP: it
reads each request, can route on host, path or header, and balances *per request*. A **Network
Load Balancer** works at the connection level: it picks a target when a TCP connection or UDP flow
starts, using a hash of the connection's addresses and ports, and every packet on that connection
goes to the same target until the connection ends. It gives you one static IP per Availability
Zone, which an ALB cannot. A **Gateway Load Balancer** is neither of these: it sends traffic
transparently through a fleet of network appliances such as firewalls, wrapping packets in GENEVE
on UDP port 6081, and is used for inspection rather than for serving an application.

So the choice falls out of three questions. Do you need to see requests? Then an ALB, because only
it can route by path, retry on another target, return a fixed response, authenticate, or attach a
WAF. Do you need fixed IP addresses, non-HTTP protocols, or extremely high connection rates with
TLS passed through? Then an NLB. Riverbend's partner API is the example: 1,900 seller integrations
allowlist three addresses, and an ALB's addresses change as it scales, so the partner path goes
through `rb-partner-nlb` with three Elastic IPs (`L-01`). Are you inserting a security appliance?
Then a GWLB.

The fourth answer — no load balancer — is right more often than people think. Service-to-service
traffic inside a cluster or a mesh already has discovery and client-side balancing; putting an
internal ALB in the middle adds a hop, a bill and a second health model (`L-04`). VPC Lattice,
Cloud Map with client-side balancing, or the mesh itself are the alternatives for east-west traffic.

```mermaid
flowchart TD
    S["New traffic path"] --> Q1{"Inserting a firewall\nor inspection appliance?"}
    Q1 -->|yes| GW["Gateway Load Balancer"]
    Q1 -->|no| Q2{"East-west inside a cluster\nor mesh that already\ndiscovers endpoints?"}
    Q2 -->|yes| NO["No load balancer:\nmesh, Lattice, or client-side"]
    Q2 -->|no| Q3{"Need to route, retry or\nfilter by request?"}
    Q3 -->|yes| Q4{"Also need static IPs?"}
    Q4 -->|no| ALB["Application Load Balancer"]
    Q4 -->|yes| BOTH["Global Accelerator in front of ALB,\nor NLB with an ALB target"]
    Q3 -->|no| NLB["Network Load Balancer"]
```

**Follow-ups a strong answer invites.**
- *"Can an NLB do gRPC?"* It can carry it, but it balances connections, and gRPC multiplexes many
  calls over one long-lived HTTP/2 connection, so a few clients can pin most of the load on a few
  targets (`L-02`). Use an ALB with a gRPC target group, or balance on the client.
- *"Why not put an NLB in front of everything for the static IPs?"* Because you lose every
  request-level signal — status codes, per-request latency, retries — and debugging becomes much
  harder (`L-06`).
- *"Is the Classic Load Balancer ever right?"* Not for new work; staying on it costs you features
  such as target groups, routing rules and modern TLS policies (`L-07`).

**The weak answer, and why it is weak.** "ALB for HTTP, NLB for TCP." It is true and it shows no
model: it does not mention per-request versus per-connection balancing, static IPs, or the option of
no load balancer, which are the three things that actually decide real cases.

**Cite.** `L-01`, `L-02`, `L-04`, `L-06`; [doc 02](02-the-elb-family-and-how-each-is-built.md).

### Q2. How does an ALB scale? What happens if traffic jumps twentyfold in one minute?

**What it is testing.** Whether you know the load balancer is a system with its own scaling loop,
which you do not control.

**Model answer.** An ALB is not one machine. AWS runs it as a fleet of **load balancer nodes**, at
least one in each enabled Availability Zone, and publishes their IP addresses in the ALB's DNS name
with a 60-second TTL. When load grows, AWS replaces nodes with larger ones and adds more, and the new
addresses appear in DNS. Clients only use a new node once they re-resolve the name.

That gives two consequences. First, **AWS does not publish how fast an ALB scales.** From
experience it absorbs a doubling over several minutes comfortably; it does not absorb twentyfold in
a minute. Second, **clients that cache DNS longer than the TTL keep hitting the old nodes** even
after new ones exist (`C-05`).

So a twentyfold jump in a minute produces ELB-generated 503s and connection timeouts that come from
the load balancer itself, not from your targets — `HTTPCode_ELB_5XX_Count` rises while
`HTTPCode_Target_5XX_Count` does not (`A-01`, `O-01`). Retrying clients make it worse.

What you do depends on whether the spike is known. For a known event, request an **LCU
reservation** — a floor of capacity units the ALB keeps regardless of traffic. ⚠ **version**: it
arrived in November 2024, so older material will tell you to "contact AWS to pre-warm". AWS fulfils
reservations first come, first served, depending on zonal capacity; most within an hour, some
taking a few hours. Gateline requests its reservation a day ahead and confirms it at T−1 hour. For
an unknown spike, the honest answer is that you cannot make the ALB scale faster, so you reduce
what reaches it — CloudFront caching, a waiting room, rate limiting at the edge.

Size the reservation with the four LCU dimensions. Gateline without a waiting room would need
80,000 new connections per second ÷ 25 per LCU = 3,200 LCU for new connections alone; with the
waiting room it sees 14,000 requests/second, which is a load an ALB can be reserved for.

```mermaid
sequenceDiagram
    participant C as Clients
    participant DNS as ALB DNS name, TTL 60 s
    participant N1 as Existing nodes
    participant AWS as ELB scaling (AWS-run)
    participant N2 as New nodes
    C->>N1: traffic rises 20x in 60 s
    N1-->>C: queueing, then 503s and timeouts
    AWS->>AWS: detects load, provisions larger and more nodes (minutes)
    AWS->>N2: new nodes ready
    AWS->>DNS: publish new node IPs
    C->>DNS: re-resolve after TTL (if the client honours it)
    C->>N2: some traffic moves to new nodes
    Note over C,N1: clients caching DNS keep hammering the old nodes
```

**Follow-ups a strong answer invites.**
- *"What else can stop an ALB scaling?"* Its subnets running out of IP addresses — each node needs
  addresses, and AWS asks for at least a /27 with free addresses per subnet (`A-06`).
- *"Does the reservation stop the ALB scaling above it?"* No. It is a floor, not a ceiling, and you
  pay for the reserved LCUs whether you use them or not.

**The weak answer, and why it is weak.** "The ALB scales automatically, so it is not a concern."
It treats a load balancer as infinitely elastic, which is exactly the belief behind `A-01`.

**Cite.** `A-01`, `A-06`, `C-05`, `O-01`; [doc 03](03-application-load-balancer-in-depth.md).

### Q3. Explain the ALB's routing algorithms. When is "least outstanding requests" dangerous?

**What it is testing.** Whether you understand that a routing algorithm is a feedback loop with its
own failure modes.

**Model answer.** An ALB target group offers three algorithms. **Round robin** sends each request to
the next target in turn, ignoring how busy they are. **Least outstanding requests** (LOR) sends each
request to the target with the fewest requests currently in progress, which is good when request
costs vary widely, because a target stuck on slow requests naturally gets fewer new ones. **Weighted
random** picks randomly with weights, and can be combined with **Automatic Target Weights**, which
lowers the weight of targets returning more 5xx responses or connection errors than their peers.

LOR is dangerous because "fewest in progress" also describes a target that **fails fast**. Suppose
one `checkout-api` pod has lost its database connection and returns a 500 in 2 milliseconds, while
healthy pods take 80 milliseconds. At any instant the broken pod has almost no requests in progress,
so LOR keeps choosing it — it attracts a disproportionate share of traffic and turns a one-pod
problem into a visible error rate (`A-02`). Round robin would have given it only its 1/41 share.

There is a second constraint that forces a choice: **slow start**, which ramps a new target's share
up over 30–900 seconds so a cold JVM is not handed a full share, **cannot be combined with LOR or
weighted random**. So for `catalog-search`, whose instances need warm-up even after the index
loads, Riverbend uses round robin with slow start (`A-03`). For services whose request costs vary
widely and whose targets start warm, LOR is the better choice, with a health check sensitive
enough to remove a fast-failing target quickly.

**Follow-ups a strong answer invites.**
- *"Does Automatic Target Weights fix `A-02`?"* It addresses the same failure by a different route:
  it reads error rates rather than in-flight counts. It only works with weighted random.
- *"What does stickiness do to all this?"* It overrides the algorithm for returning clients, so
  after scale-out the old targets keep their sticky users and the new ones stay idle (`A-05`).

**The weak answer, and why it is weak.** "LOR is better because it balances by load." It misses
that the algorithm's input can be fooled, and that the choice is constrained by slow start.

**Cite.** `A-02`, `A-03`, `A-05`; [doc 03](03-application-load-balancer-in-depth.md).

### Q4. Fifty teams need public HTTP endpoints. One shared ALB or one per team?

**What it is testing.** Blast radius, quotas and cost as architecture.

**Model answer.** A shared ALB is cheaper and simpler to give a single front door, but it is a shared
failure domain. Riverbend's `rb-public-alb` has 64 rules and 52 target groups; one rule with the
wrong priority or a catch-all path can capture every other team's traffic (`A-04`). On EKS, where
the AWS Load Balancer Controller merges many teams' Ingress objects into one ALB through an
IngressGroup, one team's malformed annotation can block reconciliation for everyone (`I-04`). Rules
per ALB also have a default quota of 100, which a shared ALB eventually hits (`L-03`).

Cost points the same way, which is less obvious. Rule evaluations are an LCU dimension: request
rate × (rules − 10 free). At Riverbend's peak that is 18,000 × 54 ÷ 1,000 = 972 LCU, which is the
dimension actually billed (`M-01`). A shared ALB carries every team's rules on every team's
requests.

The answer I would give: **group by failure domain and by team ownership, not one per service and
not one for everything.** Customer-facing checkout gets its own ALB, because its blast radius
matters most; long-tail internal tools can share. Put a guardrail in CI that checks rule priorities
and annotations before they reach a shared ALB.

**Follow-ups a strong answer invites.**
- *"Wouldn't per-team ALBs cost more?"* Each ALB has a fixed $0.0225 an hour (about $16 a month);
  LCUs are driven by traffic and rules, and splitting reduces the rules each request is charged for.
  The fixed part is small compared with the blast-radius benefit for critical paths.

**The weak answer, and why it is weak.** "One ALB, it's cheaper." It ignores blast radius and the
rule-evaluation dimension, which can make the shared ALB the more expensive one.

**Cite.** `L-03`, `A-04`, `I-04`, `M-01`.

---

## Part 2 — Network Load Balancers

### Q5. Partners need static IP addresses for their allowlists. What do you build, and what does it break?

**What it is testing.** Whether you know the trade-offs that come with an NLB, not just the feature.

**Model answer.** Two options give static IPs. An **NLB** with an Elastic IP per Availability Zone —
Riverbend's `rb-partner-nlb` — or **Global Accelerator** in front of an ALB, which gives two anycast
static IPs while keeping request-level features. If partners also need the ALB's routing, WAF or
authentication, Global Accelerator in front of an ALB is cleaner; Riverbend chose the NLB because the
partner API is TLS on port 443 to a single service.

What it breaks is mostly about connections. Riverbend's three logistics partners each hold 400
persistent connections, 1,200 in total. An NLB **TLS listener closes connections idle for 350
seconds, and that timeout cannot be changed** — the configurable 60–6,000 second TCP idle timeout
(⚠ **version**: September 2024) applies to TCP listeners only. A partner whose pool keeps
connections open for ten minutes between bursts sees resets on reuse (`N-02`). The fix is on the
client: TCP keep-alive or a pool idle limit under 350 seconds. Second, connections opened before a
scale-out stay where they are (`N-04`), so adding `partner-gateway` pods does not relieve the hot
ones until connections end.

**Follow-ups a strong answer invites.**
- *"What if you terminate TLS on the targets instead and use a TCP listener?"* Then you can raise the
  idle timeout, at the cost of managing certificates on the pods.
- *"Do partners need to know your AZs?"* For PrivateLink, yes — and they must match by **AZ ID**, not
  AZ name, because names are shuffled per account (`Z-04`).

**The weak answer, and why it is weak.** "Use an NLB with Elastic IPs." It is the right component
with none of the consequences, and the consequences are what an operator lives with.

**Cite.** `L-01`, `N-02`, `N-04`, `Z-04`; [doc 04](04-network-and-gateway-load-balancers.md).

### Q6. You doubled the number of targets behind an NLB and the original targets are still at 90% CPU. Why?

**What it is testing.** Connection-level balancing, and whether you know how to make connections end.

**Model answer.** An NLB chooses a target once, when the connection starts, and every packet on that
connection goes to the same target. Lantern's 12,000 log agents each open one long-lived TCP
connection and keep it for days. When Lantern doubles its ingest fleet from 24 to 48 targets, the
existing 12,000 connections stay on the original 24. New targets receive only *new* connections,
and there are almost none, because the agents never reconnect. The fleet doubled; the load on the
original targets did not change (`N-04`).

The fix is to make connections end on a schedule. Give each connection a **maximum age** — the
server closes it after, say, 30 minutes plus random jitter, or the agent reconnects on that
schedule. With 12,000 connections and a 30-minute age, about 12,000 ÷ 1,800 ≈ 7 connections per
second reconnect, which spreads load to new targets within half an hour without a reconnect storm.
The jitter matters: without it, a deploy that restarts every agent at once makes them all age out
together.

```mermaid
xychart-beta
    title "Lantern: share of connections on the original 24 targets after doubling to 48"
    x-axis "minutes after scale-out" [0, 5, 10, 15, 20, 25, 30, 35]
    y-axis "percent on original targets" 0 --> 100
    line [100, 100, 100, 100, 100, 100, 100, 100]
    line [100, 92, 83, 75, 67, 58, 50, 50]
```

The flat line is the situation without a maximum connection age: nothing moves. The falling line is
a 30-minute age with jitter: each minute about 1/30 of connections reconnect, half of those land on
new targets, and after 30 minutes the split is even.

**Follow-ups a strong answer invites.**
- *"Would cross-zone load balancing help?"* Not with this problem. Cross-zone spreads new connections
  across zones; it does not move existing ones. For Lantern it would also cost about $97,000 a month
  in inter-AZ charges (`Z-03`).

**The weak answer, and why it is weak.** "The NLB needs time to rebalance." It does not rebalance;
it never moves a connection. Waiting does nothing.

**Cite.** `N-04`, `L-02`, `C-04`, `Z-03`.

### Q7. A service behind an internal NLB calls itself through the NLB and some connections time out. Why?

**What it is testing.** A specific operator-only failure, and whether you can reason from packets.

**Model answer.** With **client IP preservation** on, the NLB delivers packets to the target with the
client's own IP as the source. If the client *is* a target of the same NLB, the flow hash can send
its connection back to itself. The target receives a SYN whose source and destination are both its
own address, replies directly to itself rather than through the NLB, and the handshake never
completes from the NLB's point of view — so roughly 1/N of self-calls hang, where N is the number of
targets (`N-03`). Fixes: turn client IP preservation off for that target group, or stop calling
yourself through the load balancer — call localhost, or go through a different hop.

**The weak answer, and why it is weak.** "Security groups." It is a guess. Security groups fail every
connection, not a consistent fraction.

**Cite.** `N-03`; [doc 04](04-network-and-gateway-load-balancers.md).

---

## Part 3 — Health checks

### Q8. Design the health check endpoint for `catalog-search`. What does it check, and who calls it?

**What it is testing.** The single most important coupling in the collection.

**Model answer.** I would start by saying that there are several health systems asking different
questions, and they should not share one endpoint. The ALB's health check asks "can this instance
serve a request right now?", and its response to "no" is reversible within seconds: stop routing.
The Auto Scaling group, if configured with ELB health checks, asks "should this instance be
destroyed?", and its response is irreversible and slow: terminate, then wait about 12 minutes 45
seconds for a replacement to be useful.

So I would build two endpoints. `/ready` answers the ALB: it fails when the index is not loaded, when
the instance is shutting down, or when its local request queue is full. It does **not** check shared
dependencies, because a shared dependency failing makes every instance fail at once (`H-01`). If the
search index store or the database is down, every instance is equally unable to help, and removing
them all achieves nothing — the ALB will fail open anyway. `/live` answers replacement: it fails only
when the process is wedged in a way a new instance would fix — the JVM is out of heap, the index is
corrupted on disk. It is cheap, it never touches the network, and it is served on a separate thread
pool so it still answers when the request threads are saturated (`H-04`).

Then I would decide that the ASG uses **EC2 status checks** for replacement, or a narrow custom
check driven by `/live`, rather than the ALB's verdict. That breaks the death-spiral loop (`F-01`).

```mermaid
flowchart LR
    subgraph INST["catalog-search instance"]
        RD["/ready\nindex loaded? draining?\nqueue under limit?\nno shared dependencies"]
        LV["/live\nprocess responsive?\nheap and index OK?\nno network calls\nseparate thread pool"]
    end
    ALB["ALB target group\ninterval 10 s\nhealthy 2, unhealthy 2"] -->|"probe"| RD
    RD -->|"fail = stop routing\n(reversible, seconds)"| ALB
    ASG["Auto Scaling group\nEC2 status checks"] -.->|"does not read /ready"| RD
    AG["Agent or custom check"] -->|"probe"| LV
    LV -->|"fail = set instance unhealthy\n(irreversible, ~13 min)"| ASG
```

The dotted arrow is the decision: the replacement loop does not read the routing loop's signal.

**Follow-ups a strong answer invites.**
- *"Then how do you notice the database is down?"* With an alarm on the database and on the
  service's error rate — observability, not health checking. A health check that cannot change the
  outcome should not try to report the problem.
- *"What about the four systems disagreeing?"* Write down, per service, which endpoint each system
  calls and what it does on failure; mismatches are the source of `H-05`.

**The weak answer, and why it is weak.** "`/health` returns 200 if the app can reach its
dependencies." It is the most common design in industry and it is the one that turns a 40-second
database failover into a long outage.

**Cite.** `H-01`, `H-04`, `H-05`, `F-01`, `E-01`; [doc 05](05-health-checks-and-what-healthy-means.md).

### Q9. With default settings, how long does an ALB take to stop sending to a dead target and to start sending to a new one?

**What it is testing.** Whether you can derive detection time instead of guessing.

**Model answer.** The ALB defaults are interval 30 seconds, timeout 5 seconds, unhealthy threshold 2,
healthy threshold 5 (confirm in your account with `aws elbv2 describe-target-groups`). Removal
needs 2 consecutive failures. In the worst case the target dies just after a passing check, so the
first failure is up to 30 seconds away and the second another 30, plus a 5-second timeout on each:
roughly 60–70 seconds of requests going to a dead target. Admission needs 5 consecutive passes, 30
seconds apart: up to 30 seconds to the first check, then four more intervals, about **150
seconds** (`H-02`).

That 150 seconds is the last bar in `catalog-search`'s 12:45 timeline. Riverbend's tuned setting is
interval 10 seconds, healthy threshold 2: admission in about 20 seconds, removal in about 20–25.
The cost is probe volume — and sensitivity. Probes are cheap individually, but every load balancer
node probes every target, so many ALBs pointing at the same fleet can turn probes into real load
(`H-10`). And a tight timeout with a JVM that pauses for garbage collection makes targets flap
(`H-06`); the fix there is a timeout comfortably above the worst pause, not a looser threshold.

```mermaid
gantt
    title Admitting a new target — default vs tuned
    dateFormat mm:ss
    axisFormat %M:%S
    section Default 30 s x 5
    Wait for first check   :d0, 00:00, 30s
    Passes 2 to 5          :d1, after d0, 120s
    section Tuned 10 s x 2
    Wait for first check   :t0, 00:00, 10s
    Pass 2                 :t1, after t0, 10s
```

**The weak answer, and why it is weak.** "A few seconds." It shows the candidate has never measured
it, and it hides 2.5 minutes of every scale-out.

**Cite.** `H-02`, `H-06`, `H-10`.

### Q10. What does an ALB do when every target in a target group is unhealthy?

**What it is testing.** Fail-open behaviour, and whether you connect it to the other loop.

**Model answer.** It **fails open**: it routes to all registered targets as though they were healthy,
on the reasoning that sending traffic to targets that may work is better than sending it nowhere.
An NLB does the same (`N-05`). If no targets are registered at all, the ALB returns 503.

The staff-level point is what happens in the *other* loop at the same moment. If the ASG uses ELB
health checks, it sees every instance unhealthy and starts replacing them. So the load balancer is
keeping the service partially alive at exactly the moment the autoscaler is destroying the
capacity it is routing to (`H-01`, `F-01`). Fail-open is also why a broken health check can go
unnoticed for weeks: all targets "unhealthy", traffic flowing normally, nobody looks (`H-07`).

Target group health settings, added in November 2022, let you change the threshold: fail open, or
pull a zone out of DNS, when fewer than a count or percentage of targets are healthy. Set "to be
safe" at a high percentage, they can remove a whole zone because of a partial problem (`H-09`).

**The weak answer, and why it is weak.** "It returns 503." That is the answer for *no registered*
targets, and it shows the candidate has not seen the case that matters.

**Cite.** `N-05`, `H-01`, `H-07`, `H-09`, `F-01`.

---

## Part 4 — Availability Zones

### Q11. In `use1-az2`, 8% of requests are failing, but every health check passes. Walk me through it.

**What it is testing.** Gray failure, zonal isolation, and whether you know the tool that exists for it.

**Model answer.** This is a **gray failure**: the health check sees one thing and real traffic sees
another, perhaps because the probe path avoids the broken dependency, or because the problem is
packet loss that a single small probe usually survives (`Z-01`, `H-03`). Health checks will not
save you, so the first job is to confirm it is zonal: per-AZ CloudWatch dimensions on the ALB
(`HTTPCode_Target_5XX_Count` by `AvailabilityZone`) or per-zone error rates from access logs, since
the fleet-wide average dilutes 8% in one of three zones to about 2.7% (`O-02`).

Once it is confirmed, the move is **ARC zonal shift**: a managed, temporary operation that stops
the load balancer sending traffic to that zone, with an expiry so it cannot be forgotten. It has to
be enabled per load balancer beforehand. For autoshift — AWS starting the shift itself when it
detects a zonal problem — check the current eligibility rules; the documentation lists ALBs with
cross-zone load balancing off and NLBs.

Then the check that separates staff answers: **is there capacity in the other two zones?** Shifting
away from one of three zones moves a third of traffic onto the remaining two. `catalog-search` is
sized for this — 27 instances at 44% means 18 instances at 67% after the shift — but a service run
at 70% steady state becomes 105% — more load than its instances can serve — and fails (`Z-02`, `Q-01`). Zonal autoshift practice runs,
about weekly for about 30 minutes, exist precisely to prove that capacity is there before you need
it.

```mermaid
sequenceDiagram
    participant OPS as On-call
    participant CW as CloudWatch per-AZ metrics
    participant ARC as ARC zonal shift
    participant ALB as rb-public-alb
    participant AZ2 as use1-az2 targets
    participant AZ14 as use1-az1 and az4 targets
    CW->>OPS: az2 target 5xx at 8%, az1 and az4 normal
    OPS->>OPS: confirm by AZ ID, not by AZ name
    OPS->>ARC: start zonal shift away from use1-az2, expires in 2 h
    ARC->>ALB: stop routing to use1-az2, remove its node IPs from DNS
    ALB->>AZ14: all traffic, about 50% more each
    Note over AZ14: survives only if sized for N minus 1 zone
    OPS->>AZ2: investigate without customer traffic
    OPS->>ARC: cancel shift once fixed
```

**Follow-ups a strong answer invites.**
- *"What if the shift happens during a practice run at peak?"* Practice runs can be scheduled and
  blocked during windows you choose (`Z-07`).
- *"Why the AZ ID?"* Because `us-east-1b` in one account is not the same physical zone as
  `us-east-1b` in another (`Z-04`).

**The weak answer, and why it is weak.** "Health checks will take the bad targets out." They will
not; they are passing. The question is designed to make you say this.

**Cite.** `Z-01`, `Z-02`, `Z-04`, `Z-07`, `H-03`, `O-02`, `Q-01`.

### Q12. Cross-zone load balancing: on or off?

**What it is testing.** That the same setting has different defaults, costs and failure behaviour
per load balancer type.

**Model answer.** First, the defaults differ. On an ALB, cross-zone is always on at the load
balancer level, can be turned off per target group, and AWS does not charge for data sent from the
ALB to targets in another zone. On an NLB or GWLB it is off by default, and turning it on incurs
inter-AZ data charges.

With it off, each zone's load balancer node sends only to targets in its own zone, so traffic per
zone is decided by DNS — roughly a third each — regardless of how many targets each zone has. If
`use1-az1` has 4 targets and the others have 8, the four in `use1-az1` each get twice the load of
the others (`N-01`). With it on, load evens out across targets, but a gray failure in one zone now
affects requests arriving in every zone (`Z-08`), and on an NLB you pay for the crossing. Lantern's
10 TB/hour with cross-zone on sends about two thirds across zones: 6,667 GB/hour × $0.02 =
$133/hour, about **$97,300 a month** (`Z-03`, `M-02`).

My default: ALB — leave it on unless you are using zonal autoshift and have the discipline to keep
per-zone capacity equal (`Z-05`). NLB — leave it off, and keep target counts equal per zone, which
is cheaper than paying inter-AZ charges to compensate for an uneven distribution.

**The weak answer, and why it is weak.** "Always turn it on for even distribution." It ignores cost
on the NLB and zonal isolation on both.

**Cite.** `N-01`, `Z-03`, `Z-05`, `Z-08`, `M-02`.

---

## Part 5 — Connections, timeouts and draining

### Q13. About 0.05% of requests get a 502 from the ALB. Application logs show no errors. What is happening?

**What it is testing.** The classic keep-alive race, and whether you can read the ALB's own fields.

**Model answer.** The ALB keeps connections to targets open and reuses them; its idle timeout is 60
seconds by default. If the application server's keep-alive timeout is shorter — Node.js's default is
5 seconds — the server closes an idle connection at the same moment the ALB decides to reuse it.
The ALB sends a request on a connection the target has just closed, gets a reset, and returns 502
to the client. The application never saw the request, so its logs are clean (`C-01`).

The signature confirms it: in the ALB access logs, `elb_status_code` is 502 and `target_status_code`
is `-` (the target never answered), and the 502s are more frequent on *quiet* target groups, where
connections sit idle long enough to hit the server's timeout. `HTTPCode_ELB_5XX_Count` rises while
`HTTPCode_Target_5XX_Count` does not (`O-01`).

The fix is a rule: **the target's keep-alive timeout must be longer than the ALB's idle timeout**,
for example 65 seconds against 60, so the ALB always closes first.

```mermaid
sequenceDiagram
    participant ALB as ALB (idle timeout 60 s)
    participant APP as Node.js target (keepAliveTimeout 5 s)
    ALB->>APP: request 1 on connection 7
    APP-->>ALB: 200 OK, connection kept alive
    Note over ALB,APP: connection 7 idle for 5 s
    APP->>ALB: FIN — server closes the idle connection
    ALB->>APP: request 2 sent on connection 7 before the FIN is processed
    APP-->>ALB: RST
    ALB-->>ALB: elb_status_code 502, target_status_code "-"
```

**Follow-ups a strong answer invites.**
- *"And 504s?"* The target took longer than the ALB's idle timeout to respond. If the client retries,
  the target is now doing the work twice (`C-02`).
- *"What about 460?"* The client closed the connection before the ALB responded — usually a client
  timeout shorter than your latency. Easy to ignore because it is a 4xx (`O-09`).

**The weak answer, and why it is weak.** "Probably a bad deploy; check the app." The app logs are
already clean; the answer is in the ALB's fields, and a candidate who does not reach for them has
not operated one.

**Cite.** `C-01`, `C-02`, `O-01`, `O-09`; [doc 07](07-connections-timeouts-keepalive-and-draining.md).

### Q14. How do you make a scale-in or a deploy drop zero in-flight requests behind an ALB?

**What it is testing.** The ordering of drain steps, and their timings.

**Model answer.** Dropping requests at scale-in happens when the target stops serving before the load
balancer stops sending to it, or when it is killed before in-flight requests finish (`C-03`). The
fix is an ordering, enforced with timings:

1. **Stop new traffic first.** Deregister the target. The ALB stops sending new requests to it once
   the deregistration propagates to its nodes — a few seconds.
2. **Let in-flight requests finish.** The **deregistration delay** keeps existing connections open
   for up to its value (300 seconds by default) while they complete. Set it to slightly more than
   your longest legitimate request — Riverbend uses 30 seconds for `checkout-api` — because 300 seconds
   makes every deploy and scale-in five minutes slower.
3. **Only then stop the process.** On an ASG, the group deregisters the instance and waits for
   draining; a terminate **lifecycle hook** gives your own logic — flushing buffers, leaving a queue
   — time before termination proceeds.

The application side matters too: on SIGTERM, a server should keep serving for a few seconds, close
keep-alive connections gracefully, then exit — not exit immediately.

```mermaid
sequenceDiagram
    participant ASG as Auto Scaling group
    participant ALB as ALB target group
    participant I as catalog-search instance
    ASG->>ALB: deregister instance (scale-in chosen it)
    ALB->>ALB: state draining, no new requests after propagation
    ALB->>I: in-flight requests continue, up to the deregistration delay (30 s)
    ASG->>I: terminate lifecycle hook, Terminating:Wait
    I->>I: finish background work, flush, report complete
    I->>ASG: complete-lifecycle-action CONTINUE
    ASG->>I: terminate
```

**Follow-ups a strong answer invites.**
- *"And on Kubernetes?"* Harder, because pod deletion triggers SIGTERM and deregistration in
  parallel — see Q18.
- *"What about WebSockets?"* Draining cannot wait for a connection that lasts hours — see Q15.

**The weak answer, and why it is weak.** "Connection draining handles it." Draining is one step of
three, and the default of 300 seconds is wrong for most services.

**Cite.** `C-03`, `E-05`, `I-01`.

### Q15. Waypoint has about 900,000 WebSocket connections through its ALBs. How do you deploy or scale in?

**What it is testing.** Long-lived connections as a capacity event.

**Model answer.** A WebSocket is one long HTTP request, so the ALB balances it exactly once — at
connect time. Two things follow. Scale-out does not move existing connections onto new targets.
And scale-in or a deploy closes every connection on the removed targets at once; every app
reconnects within seconds, and the reconnect wave lands on the remaining targets, which are now
doing TLS handshakes and session setup for tens of thousands of clients together (`C-04`). If a
deploy replaces 25% of targets at a time, that is about 225,000 reconnects arriving together.

So I would make reconnection a designed behaviour. The server announces "reconnect within 0–60
seconds, at a random moment" before it closes, so 225,000 reconnects spread to about 3,750 per
second rather than arriving in one second. Clients use exponential backoff with full jitter.
Deploys replace small batches, with the deregistration delay set to cover the announced reconnect
window. And capacity planning includes the reconnect wave, not just steady state: the ALB's
active-connection dimension alone is 900,000 ÷ 3,000 = 300 LCU.

**The weak answer, and why it is weak.** "Use sticky sessions." Stickiness concerns which target
a *new* connection goes to; it does nothing about the reconnect wave.

**Cite.** `C-04`, `A-05`.

---

## Part 6 — Global traffic

### Q16. Design Riverbend's multi-region failover. How long does it take, end to end?

**What it is testing.** Deriving failover time, and the survivor-region capacity problem.

**Model answer.** Use Route 53 failover or weighted records with health checks on each region's
entry point. Derive the time instead of promising "automatic failover":

```
Route 53 health check, standard interval     30 s × failure threshold 3  =  90 s
DNS TTL on the record (alias to the ALB)                                  +  60 s
Resolvers and clients that ignore the TTL                                  + a long tail
                                                                           ──────
Most clients moved                                                       ≈ 2.5 minutes
With fast checks (10 s × 3)                                    30 s + 60 s ≈ 1.5 minutes
```

Then the harder half: **can the surviving region take the load?** `rb-prod-euw1` runs 140 nodes and
only the 96 customer-facing services, sized for EU traffic. Failing the US over to it would send
several times its normal load to a region that scales in minutes, onto services some of which do not
exist there (`G-02`). So Riverbend's honest design is partial: EU users fail over between zones
inside eu-west-1; US users fail over to eu-west-1 only for browsing, with checkout shown as
degraded, until the region has scaled.

Two more points a staff answer makes. The health check must test what matters — an endpoint that
returns 200 while checkout is failing gives false confidence (`G-03`). And the failover action must
not depend on a control plane in the failing region: changing DNS records is a control-plane
action, while health-check-driven failover and ARC routing controls are data-plane actions that keep
working (`G-04`).

```mermaid
gantt
    title Region failover with standard Route 53 health checks
    dateFormat mm:ss
    axisFormat %M:%S
    section Detect
    Health checks, 3 failures x 30 s   :d1, 00:00, 90s
    section Shift
    DNS TTL expires for most clients   :s1, after d1, 60s
    Long tail of cached resolvers      :s2, after s1, 3m
    section Absorb
    Survivor region scales out         :crit, a1, after d1, 8m
```

The red bar is the one people leave off the slide: the survivor's own scaling, which starts when
traffic arrives and takes longer than DNS.

**Follow-ups a strong answer invites.**
- *"Global Accelerator instead?"* It moves traffic without waiting on DNS caches, because clients
  keep the same anycast IPs; traffic dials and endpoint weights shift load in seconds. The capacity
  problem in the survivor is unchanged.
- *"What happens on failback?"* Without hysteresis it flaps (`G-07`); and drills must be undone —
  a traffic dial left at zero is an outage waiting for the next failure (`G-08`).

**The weak answer, and why it is weak.** "Route 53 failover, active-passive, automatic." It promises
a failover time it has not derived and a passive region it has not sized.

**Cite.** `G-01`, `G-02`, `G-03`, `G-04`, `G-07`, `G-08`; [doc 09](09-global-traffic-route53-global-accelerator-cloudfront.md).

### Q17. Route 53, Global Accelerator, or CloudFront in front of your ALB — how do you decide?

**Model answer.** They solve different problems. **CloudFront** caches and terminates connections at
the edge; at Riverbend it absorbs 72% of requests (64,300 at the edge, 18,000 at the origin) and pools
connections to the ALB. It is the first layer for any cacheable web traffic. **Route 53** decides
which endpoint a name resolves to, with health checks; it is how you choose regions, but it moves
traffic only as fast as caches let it. **Global Accelerator** gives two static anycast IPs and routes
over the AWS network to the nearest healthy endpoint, moving traffic without DNS; it suits non-HTTP
traffic, static-IP requirements, and fast regional shifts.

One trap: CloudFront's **origin failover only applies to GET, HEAD and OPTIONS requests**, so it does
not protect a checkout POST (`G-05`). And if you lock the ALB to CloudFront's IP ranges to stop
origin bypass (`T-03`), the Route 53 health checkers can no longer reach it (`G-06`).

**The weak answer, and why it is weak.** Picking one as "the global load balancer". They compose;
Riverbend uses all three for different paths.

**Cite.** `G-05`, `G-06`, `T-03`.

---

## Part 7 — Load balancing on EKS

### Q18. Every rollout of `checkout-api` produces a short burst of 502s and 504s. Why?

**What it is testing.** The pod-termination race — the most-asked Kubernetes-on-AWS question.

**Model answer.** When a pod is deleted, two things start **in parallel**: the kubelet sends SIGTERM
to the container, and the pod is removed from the Service's endpoints. The AWS Load Balancer
Controller notices the endpoint change and calls the ALB to deregister the pod's IP; the ALB then
takes a few more seconds to stop sending on all its nodes. If the application exits on SIGTERM
immediately, there is a window of several seconds where the ALB is still sending requests to a pod
that has stopped (`I-01`).

The fix is to delay the shutdown until the ALB has stopped sending:

- A **preStop** hook that sleeps 15–20 seconds (Kubernetes 1.30+ has a native `sleep` action; older
  clusters run `sleep` in the container), during which the pod keeps serving.
- A **deregistration delay** on the target group of about 30 seconds, so in-flight requests finish.
- `terminationGracePeriodSeconds` longer than preStop plus drain — 45 seconds, say — so the kubelet
  does not kill the pod mid-drain.

The other half of the bursts happens on the way *in*: a rollout can mark new pods Ready (Kubernetes
readiness) before the ALB considers them healthy, remove the old pods, and leave the target group
with no healthy targets (`I-02`). **Pod readiness gates** fix that — the controller injects a
condition that only becomes true when the ALB reports the target healthy, so the rollout waits.

```mermaid
sequenceDiagram
    participant K as Kubernetes API
    participant P as checkout-api pod
    participant LBC as AWS Load Balancer Controller
    participant ALB as ALB nodes
    K->>P: delete pod
    par in parallel
        K->>P: SIGTERM — preStop sleep 20 s starts, pod keeps serving
    and
        K->>LBC: endpoint removed
        LBC->>ALB: DeregisterTargets
        ALB->>ALB: propagate to all nodes, a few seconds
    end
    ALB->>P: no new requests, in-flight drain (deregistration delay 30 s)
    P->>P: preStop ends, app closes gracefully
    Note over P: terminationGracePeriodSeconds 45 s covers preStop plus drain
```

**The weak answer, and why it is weak.** "Add a readiness probe." It addresses the wrong direction
and says nothing about the parallel SIGTERM and deregistration.

**Cite.** `I-01`, `I-02`; [doc 10](10-load-balancing-on-eks-aws-load-balancer-controller.md).

### Q19. IP target mode or instance target mode on EKS?

**Model answer.** **Instance mode** registers nodes, sends traffic to a NodePort, and lets kube-proxy
forward it to a pod — possibly on another node, possibly in another zone. It is a double hop, it
hides the pod from the load balancer's health check, and with `externalTrafficPolicy: Cluster` it
balances unevenly (`I-03`). **IP mode** registers pod IPs directly: one hop, per-pod health, and
readiness gates work. Riverbend uses IP mode for all 51 EKS target groups.

The cost of IP mode is addresses. With the VPC CNI every pod takes a VPC IP; a scale-out that needs
200 more pods needs 200 more free addresses in the right subnets, and when the surviving zones'
subnets are small, scale-out fails exactly during a zone failure (`I-05`, `Q-07`).

**Cite.** `I-03`, `I-05`, `Q-07`.

---

## Part 8 — EC2 Auto Scaling groups

### Q20. Should an Auto Scaling group use ELB health checks?

**What it is testing.** Whether you see the coupling and can state the conditions under which it is safe.

**Model answer.** ELB health checks make the ASG replace instances the load balancer considers
unhealthy. They are useful, because EC2 status checks only notice a dead machine, not a wedged
application. They are dangerous for two reasons.

First, the **health check grace period**: the ASG ignores health results for that long after launch.
If it is shorter than the time an instance takes to become healthy — for `catalog-search`, about 10
minutes from launch to passing — the ASG terminates every new instance before it ever becomes
healthy, launches another, and loops (`E-01`).

Second, **correlated failure**: if the ALB's check depends on anything shared, a shared failure marks
everything unhealthy and the ASG destroys the fleet (`H-01`, `F-01`).

So my answer is: use ELB health checks only when the health check endpoint fails *only* for
instance-local faults, and the grace period is longer than the measured time to healthy with margin.
Otherwise use EC2 status checks plus a narrow custom check that calls `set-instance-health`.

**The weak answer, and why it is weak.** "Yes, always — it replaces bad instances." It is the
configuration behind the most damaging failure in this collection.

**Cite.** `E-01`, `H-01`, `F-01`.

### Q21. `catalog-search` takes almost 13 minutes to add useful capacity. Make it faster.

**What it is testing.** Decomposing time to capacity into terms, and attacking the largest.

**Model answer.** First, write the sum. With defaults: alarm 4:00, launch 0:45, boot and JVM 1:30,
index download and warm-up 4:00, health checks 2:30 — **12 minutes 45 seconds**. Then attack the
terms in order of size:

- **The index (4:00).** Use a **warm pool** of Stopped instances that downloaded the index during
  their initialisation, so it is already on the EBS volume; loading from local disk takes 1:10. Watch
  for stale warm instances carrying old configuration (`E-08`) and lifecycle scripts that assume
  first boot (`E-11`).
- **The alarm (4:00).** High-resolution target tracking with 10-second metrics (⚠ **version**:
  November 2024), or a step policy whose alarm needs one datapoint: about 2:00. It costs more in
  CloudWatch.
- **Health checks (2:30).** Interval 10 seconds, healthy threshold 2: 0:20.

That gives **5 minutes 40 seconds**. The biggest saving came from the index, not from the instance.

Then the point that matters most: for Riverbend's *daily* peak, none of this should be on the
critical path at all. **Predictive scaling** launches capacity ahead of the forecast, so the evening
ramp is served by instances that were already warm. Reactive scaling covers only the difference
between forecast and reality.

```mermaid
gantt
    title catalog-search time to capacity — default vs tuned
    dateFormat mm:ss
    axisFormat %M:%S
    section Default 12m45s
    Alarm 3 datapoints     :a1, 00:00, 4m
    Launch                 :a2, after a1, 45s
    Boot and JVM           :a3, after a2, 90s
    Index from S3          :a4, after a3, 4m
    Health 5 x 30 s        :a5, after a4, 150s
    section Tuned 5m40s
    10 s metrics           :b1, 00:00, 2m
    Start from warm pool   :b2, after b1, 40s
    Boot and JVM           :b3, after b2, 90s
    Index from EBS         :b4, after b3, 70s
    Health 2 x 10 s        :b5, after b4, 20s
```

**The weak answer, and why it is weak.** "Use a smaller AMI and a faster instance type." It attacks
the 45-second bar and leaves the 4-minute ones alone.

**Cite.** `E-08`, `E-11`, `P-07`; [doc 11](11-ec2-auto-scaling-groups-in-depth.md), [doc 12](12-scaling-policies-and-the-control-loop.md).

### Q22. How do you roll a new AMI across an ASG that serves peak traffic, and how much Spot do you use?

**Model answer.** **Instance refresh** replaces instances in batches with a minimum healthy
percentage. The trap is that "minimum healthy" is a percentage of *current* capacity, and an AZ
rebalance or a refresh during the evening peak removes capacity the zone-survival plan counted on
(`E-02`). Schedule refreshes off-peak, set the minimum healthy percentage to 100% with a maximum
above 100% where the instance maintenance policy allows launching before terminating, use
checkpoints and automatic rollback, and keep a bad launch template from propagating by canarying the
first batch (`E-04`).

For Spot: diversify across many instance types and zones with the price-capacity-optimized
allocation strategy, because interruptions are correlated within a capacity pool (`E-03`); enable
Capacity Rebalancing; and set a floor of on-demand capacity that, on its own, survives the failure
you designed for (`Q-06`). Riverbend's rule is that Spot may supply headroom and burst, never the
N−1 floor.

**Cite.** `E-02`, `E-03`, `E-04`, `Q-06`.

---

## Part 9 — Scaling policies

### Q23. Which metric do you scale `catalog-search` on, and what value do you configure?

**What it is testing.** Metric choice, units, and whether the metric responds to capacity.

**Model answer.** Request count per target, because it rises before CPU does and it is the unit the
capacity was measured in: 380 requests/second per instance. The zone-survival plan sets the target
utilisation at 44.4%, so 380 × 0.444 ≈ 170 requests/second per instance.

Then the unit trap. `ALBRequestCountPerTarget` is a **sum per minute**, so the configured value is
170 × 60 = **10,200**. Configure 170 and the policy believes every instance is 60 times over target
and scales to the maximum (`P-02`).

I would also reject two other candidates explicitly. CPU, for an I/O-bound service, stays low while
threads wait on a database (`P-01`). And latency is dangerous as a scaling metric when the cause is
downstream: adding instances does not make a slow database faster, so the metric never falls and the
policy runs to the maximum (`P-08`).

**Follow-ups a strong answer invites.**
- *"What if the metric stops arriving?"* The alarms go to INSUFFICIENT_DATA; target tracking does not
  scale in on missing data and cannot scale out either (`P-04`). Alarm on that state.

**The weak answer, and why it is weak.** "CPU at 60%." It is the default, and for most
request-serving services it is the wrong signal.

**Cite.** `P-01`, `P-02`, `P-04`, `P-08`.

### Q24. Explain target tracking, step scaling, scheduled scaling and predictive scaling. Which do you combine?

**Model answer.** **Target tracking** keeps a metric near a value; AWS creates and manages two
CloudWatch alarms — a scale-out alarm that, in commonly observed configurations, needs 3 one-minute
datapoints, and a scale-in alarm that needs about 15 (inspect the alarms in your own account rather
than trusting the numbers). That asymmetry is deliberate hysteresis. **Step scaling** maps alarm
breach size to an adjustment, useful when you want a large, fast reaction to a large breach.
**Scheduled scaling** sets capacity bounds at times you choose. **Predictive scaling** forecasts
hourly capacity for the next 48 hours from up to 14 days of history, refreshed every 6 hours, and
launches ahead of the forecast; start in forecast-only mode and compare.

At Riverbend: predictive for the daily curve, target tracking for the residual, scheduled for known
events. The hazards: predictive learning from an outage or a holiday (`P-05`); instance warm-up not
set, so booting instances' metrics drag the average and the loop double-counts (`P-07`); two policies
disagreeing — the group satisfies the largest, but a scale-in from one can fight a scale-out from
another (`P-10`); and a scheduled action written in UTC drifting an hour at a daylight-saving change
(`P-09`).

**Cite.** `P-03`, `P-05`, `P-07`, `P-09`, `P-10`.

---

## Part 10 — Kubernetes autoscaling

### Q25. The HPA scales `checkout-api`, but new pods take three minutes. Explain and fix.

**What it is testing.** The two-layer delay.

**Model answer.** On Kubernetes, two loops add capacity: the HPA adds pods, and Karpenter adds nodes
when pods cannot be placed. If there is room on existing nodes, a new pod serves in about 2 minutes.
If not, the pod waits Pending while Karpenter launches a node — 55 seconds measured — and the total
becomes about 3 minutes (`K-01`).

To hide the second layer, keep spare node capacity with **overprovisioning**: low-priority placeholder
pods that reserve space and are evicted the moment a real pod needs it, so the real pod schedules
instantly and the placeholder becomes the one waiting for a node. Size the placeholders to one
scale-out step: if the HPA typically adds 8 pods of 2 vCPU, reserve about 16 vCPU.

Also check the HPA's arithmetic. Utilisation is a percentage of the pod's **request**, not of the
node, so wrong requests mean wrong scaling (`K-04`). And `maxReplicas` is the real limit — when it is
reached, nothing complains (`K-08`).

```mermaid
gantt
    title checkout-api new pod — with and without spare node capacity
    dateFormat mm:ss
    axisFormat %M:%S
    section Placeholder pods present
    HPA notices            :a1, 00:00, 45s
    Evict placeholder, schedule :a2, after a1, 5s
    App start              :a3, after a2, 25s
    Register and health    :a4, after a3, 35s
    section No spare capacity
    HPA notices            :b1, 00:00, 45s
    Karpenter node to Ready :b2, after b1, 55s
    Schedule and start     :b3, after b2, 30s
    Register and health    :b4, after b3, 35s
```

**Cite.** `K-01`, `K-04`, `K-08`; [doc 13](13-kubernetes-autoscaling-on-eks.md).

### Q26. Karpenter consolidation is causing errors during the evening peak. What do you change?

**Model answer.** Consolidation removes or replaces underused nodes to save money. Each removal evicts
pods, and evicted pods behind an ALB go through the termination race in Q18. At peak, consolidation
churn plus traffic plus deploys adds up to errors and lost capacity (`K-02`). The fixes are
Karpenter's own controls: **disruption budgets** that limit how many nodes may be disrupted at once
and can be set to zero during the 18:00–22:00 window; `consolidateAfter` long enough that nodes are
not churned by short dips; PodDisruptionBudgets on every service; and the termination ordering from
Q18 on every pod, because consolidation is just another source of pod deletion.

For Spot, Karpenter needs its **interruption queue** — EventBridge rules feeding an SQS queue — so it
sees the two-minute interruption warning and drains the node in time. Without it, interrupted nodes
disappear with their pods still registered (`K-05`).

**Cite.** `K-02`, `K-05`, `I-01`.

---

## Part 11 — Serverless and managed scaling

### Q27. Gateline's first waiting room validated tokens in Lambda. Why did it fail at onsale?

**What it is testing.** Concurrency = rate × duration, and Lambda's scaling rate.

**Model answer.** Concurrency is arrival rate times duration: 500,000 requests/second × 20
milliseconds = **10,000 concurrent executions**. Since late 2023, each function scales by 1,000
execution environments every 10 seconds (⚠ **version**: Nov/Dec 2023; before that the ramp was
account-wide and slower). Starting cold, reaching 10,000 takes 10,000 ÷ 1,000 × 10 = **100
seconds** — and that assumes the account's concurrency quota has been raised above the default of
1,000. For the first 100 seconds of the onsale, most requests were throttled, and retries made it
worse (`S-01`). The account-wide quota also means one function at this scale starves every other
function in the account (`S-03`).

The working design validates tokens in CloudFront Functions at the edge, and uses Lambda only to
mint tokens at the admission rate: 250 per second × 50 ms ≈ 13 concurrent executions. Provisioned
concurrency is the other tool — it keeps execution environments initialised in advance — but it
costs money for every hour it is held, and it still counts against the account quota.

**Cite.** `S-01`, `S-03`; [doc 14](14-serverless-and-managed-scaling.md).

### Q28. A Lambda function scales up and takes the database down. What do you do?

**Model answer.** Lambda scales to the work available, and the database does not. Riverbend's
`image-resize` would reach 4,000 × 1.8 = 7,200 concurrent executions in a bulk upload, each wanting a
connection to `catalog-db` (`S-02`). Three controls, used together: put **RDS Proxy** between them,
so thousands of function instances share a bounded pool; cap concurrency at the event source with
SQS **maximum concurrency** (set to 1,000 at Riverbend) and give the function reserved concurrency at
least that large so the cap is not undercut by throttling; and accept that the cap moves the queue
into SQS. At 1,000 concurrency the function processes 556 images per second, so a 1.2-million-image
burst leaves about 1.03 million queued, draining at 556 − 300 = 256 per second — about **67 minutes**.
State that trade-off out loud; it is a product decision as much as a technical one.

**Cite.** `S-02`, `F-03`.

### Q29. Which managed services scale on their own, and which do you have to prepare for a known event?

**Model answer.** For Gateline's onsale: **DynamoDB on-demand** absorbs up to double the previous
peak instantly, but onsale writes are about 30 times normal, so throttling is certain unless the
table's **warm throughput** is raised in advance (⚠ **version**: November 2024; pre-warming is
charged) (`S-04`). **Aurora replica auto scaling** takes about 10 minutes per reader, useless for a
spike (`S-05`). **ECS on Fargate** scales via Application Auto Scaling, but for a step you raise the
minimum on a schedule — 180 tasks at T−30 minutes. **The ALB** needs its LCU reservation. The
waiting room's edge layer, CloudFront, is built for the spike. The general rule: every layer gets
asked "what does it do with 100× in 10 seconds?", and anything whose answer is "scales over minutes"
is pre-provisioned.

**Cite.** `S-04`, `S-05`, `A-01`.

---

## Part 12 — Capacity and headroom

### Q30. How much headroom should `catalog-search` run with? Derive it.

**What it is testing.** N − k arithmetic, and the cost of surviving a zone.

**Model answer.** Start from the requirement: survive losing one of three zones at peak without
waiting for scaling, staying at or below 70% utilisation. Two zones must carry the peak at 70%:

```
4,560 req/s ÷ (380 req/s × 0.70) = 17.1 instances in two zones
17.1 × 3/2 = 25.7 → 27 instances, 9 per zone
Steady-state utilisation = 4,560 ÷ (27 × 380) = 44.4%
General form: steady state ≤ 0.70 × 2/3 = 46.7%
```

So the answer is "about 44% at peak", and the reason is the failure, not caution. A team that sets a
70% target "for efficiency" has decided — perhaps without knowing it — that a zone failure at peak is
an outage (`Q-01`). The alternative of relying on autoscaling during the failure is not static
stability: it needs the control plane, free capacity, and 5–13 minutes, at the worst possible moment
(`Q-04`, `Q-02`).

```mermaid
xychart-beta
    title "Utilisation per surviving instance after losing one AZ at peak"
    x-axis "steady-state target utilisation" ["40%", "44%", "50%", "60%", "70%"]
    y-axis "percent after AZ loss" 0 --> 110
    bar [60, 67, 75, 90, 105]
    line [70, 70, 70, 70, 70]
```

Each bar multiplies the steady-state target by 3/2; the line is the 70% ceiling. Everything above
the line is a design that cannot survive the failure it claims to.

**Follow-ups a strong answer invites.**
- *"That's expensive. What else could you do?"* Accept degraded latency for the duration; shed
  low-value traffic during a zone loss; use four zones where available so a loss costs 25% instead
  of 33%; or reserve the replacement capacity so the scale-out cannot fail on insufficient capacity.
  Each is a decision someone signs, not a default.
- *"Where did 380 come from?"* A load test with the production query mix. If it was assumed rather
  than measured, every number above is wrong (`Q-08`).

**Cite.** `Q-01`, `Q-02`, `Q-04`, `Q-08`; [doc 15](15-capacity-planning-headroom-quotas-and-spot.md).

### Q31. We have Savings Plans for our whole fleet, so capacity during a zone failure is guaranteed. Right?

**Model answer.** No. Savings Plans and Reserved Instances in their regional form are **billing
constructs**: they discount usage; they do not hold capacity (`Q-05`). When a zone fails, every
customer in the region tries to launch in the surviving zones at once, and launches can fail with
`InsufficientInstanceCapacity` (`Q-02`). Capacity is guaranteed only by capacity you hold: running
instances (headroom), **On-Demand Capacity Reservations** in specific zones, or Capacity Blocks for
specific workloads. Diversifying instance types reduces the odds of an insufficient-capacity error
but does not eliminate them. And check the quotas — vCPU-based On-Demand limits, ENIs, subnet
addresses — because a quota can block a scale-out that capacity would have allowed (`Q-03`).

**Cite.** `Q-02`, `Q-03`, `Q-05`.

---

## Part 13 — Coupled loops

### Q32. Walk me through a health-check death spiral, and how you get out of one while it is happening.

**What it is testing.** The central question of the collection: two loops making each other worse.

**Model answer.** The trigger is small: `orders-db` fails over for 40 seconds. The `/health` endpoint
checks the database, so every instance fails its ALB health check. The ALB fails open and keeps
routing — harmless. The ASG uses ELB health checks, so it marks every instance unhealthy and starts
terminating them (`F-01`). Replacements need about 12 minutes 45 seconds to serve. The database comes
back at 40 seconds; the fleet does not. Worse, the few surviving instances now take the whole load,
fail their health checks because they are overloaded (`H-04`), and are replaced too. The system has
reached a bad state that sustains itself after the trigger has gone — a **metastable failure**.

```mermaid
flowchart TD
    T["Trigger: DB failover, 40 s"] --> HC["Deep /health fails\non every instance"]
    HC --> ALB["ALB: all unhealthy,\nfails open, keeps routing"]
    HC --> ASG["ASG with ELB health checks:\nmarks all unhealthy"]
    ASG --> TERM["Terminate and replace"]
    TERM --> FEW["Fewer serving instances,\nreplacements need ~13 min"]
    FEW --> OVL["Survivors overloaded"]
    OVL --> SLOW["Health checks time out\non overloaded survivors"]
    SLOW --> ASG
    T -.->|"DB recovers at 40 s,\nloop keeps running"| FEW
```

The way out is to **stop the loop that is destroying capacity** before doing anything else:

1. Suspend the ASG's `ReplaceUnhealthy` process (and `AZRebalance`), so it stops terminating:
   `aws autoscaling suspend-processes --auto-scaling-group-name catalog-search --scaling-processes ReplaceUnhealthy AZRebalance`.
2. Raise the minimum and desired capacity so replacements already in flight add capacity rather
   than replace it.
3. Shed load if survivors are overloaded, so health checks start passing.
4. Fix the health check after the incident (Q8), and — the step that is always forgotten — **resume
   the suspended processes**, with a ticket and an alarm, because a group left with
   `ReplaceUnhealthy` suspended will not replace genuinely dead instances next week (`E-06`).

**Cite.** `F-01`, `H-01`, `H-04`, `E-06`; [doc 16](16-coupled-loops-and-metastable-failures.md).

### Q33. A downstream slowdown makes the fleet scale out to its maximum, and errors get worse. Why?

**Model answer.** Two feedback loops. First, when a downstream dependency slows, each request holds a
thread longer, CPU and in-flight counts rise, and the autoscaler adds capacity to the tier that is
*not* the bottleneck. Clients and upstream services retry timed-out requests, which multiplies load
on the slow dependency, so the more the front tier scales, the harder the bottleneck is hit
(`F-02`). Second, the extra instances each open database connections. `checkout-api` with
`maxReplicas` 60 and 12 connections per pod needs 720 connections against a `max_connections` of 600
(`F-03`) — so new pods fail to start, and the existing ones lose connections in the churn.

The fixes are bounds, not tuning: `maxReplicas × pool size` must fit within the database's
connection limit with room for everyone else (or connect through a proxy); retries have a budget and
jitter; the scaling metric must be one that falls when capacity is added (`P-08`); and the reverse
case deserves a sentence too — when errors become fast, CPU falls and the autoscaler can scale *in*
during an outage (`F-05`).

```mermaid
xychart-beta
    title "checkout-api connections to orders-db as the HPA scales"
    x-axis "pods" [12, 20, 30, 41, 50, 60]
    y-axis "connections" 0 --> 800
    bar [144, 240, 360, 492, 600, 720]
    line [600, 600, 600, 600, 600, 600]
```

**Cite.** `F-02`, `F-03`, `F-05`, `P-08`.

### Q34. One region fails. The survivor scales out, and the scale-out fails. What went wrong?

**Model answer.** Three things that look independent arrive together. Failover sends the failed
region's load to the survivor (`G-02`). The survivor's autoscalers launch capacity — at the same
moment as every other AWS customer who failed over to the same region — and launches fail with
insufficient capacity (`Q-02`). The survivor collapses under load it was promised it could absorb
(`F-06`). Static stability is the answer: hold the capacity the failover plan needs, in the survivor,
before the failure, and test it.

**Cite.** `F-06`, `G-02`, `Q-02`, `Q-04`.

---

## Part 14 — Observability

### Q35. What is on the dashboard and which alarms page someone, for a service behind an ALB?

**Model answer.** Organise it by the two loops.

- **Distribution loop:** `HTTPCode_ELB_5XX_Count` and `HTTPCode_Target_5XX_Count` *separately* —
  they mean different things (`O-01`); `TargetResponseTime` p99, not average; `UnHealthyHostCount`
  and `HealthyHostCount` per target group and per Availability Zone, because averages hide one bad
  zone (`O-02`); `RejectedConnectionCount` and `TargetConnectionErrorCount`; and 460s, which are
  4xx but mean clients giving up (`O-09`).
- **Capacity loop:** desired versus in-service instances (`GroupDesiredCapacity` versus
  `GroupInServiceInstances`) — the gap is launches failing (`O-07`); time pinned at max capacity,
  which nobody alarms on (`O-04`); `INSUFFICIENT_DATA` on scaling alarms.
- **Joins:** a trace ID (`X-Amzn-Trace-Id`) carried from the ALB into application logs, so one
  request can be followed across both (`O-12`).

And one warning to say out loud: ALB access logs are delivered every 5 minutes, so they are for
explanation, not for the first five minutes of an incident (`O-03`). Live triage runs on metrics.

```mermaid
flowchart TD
    E["5xx alert"] --> W{"ELB 5xx or Target 5xx?"}
    W -->|"Target 5xx"| APP["Application or its dependency:\nper-target-group, per-AZ breakdown"]
    W -->|"ELB 5xx"| C{"Which code?"}
    C -->|"502"| K["Keep-alive race or target reset:\nC-01, I-01"]
    C -->|"503"| H["No healthy or no registered targets,\nor ALB capacity: A-01, I-02"]
    C -->|"504"| T["Target slower than idle timeout:\nC-02"]
    APP --> Z{"One AZ?"}
    Z -->|yes| ZS["Gray zonal failure: Z-01,\nconsider zonal shift"]
    Z -->|no| D["Fleet-wide: deploy, dependency,\ncapacity (O-02)"]
```

**Cite.** `O-01`, `O-02`, `O-03`, `O-04`, `O-07`, `O-09`, `O-12`; [doc 17](17-observability-and-triage.md).

---

## Part 15 — Cost

### Q36. The load-balancing bill rose 40% last month. How do you find out why?

**Model answer.** Find the dimension first, because you are billed on the largest LCU dimension each
hour. CloudWatch publishes `ConsumedLCUs` and the per-dimension inputs — `NewConnectionCount`,
`ActiveConnectionCount`, `ProcessedBytes`, `RuleEvaluations` — so compare last month's peak hours
with this month's. At Riverbend the billed dimension is rule evaluations (972 LCU at peak from 64
rules), so ten new rules would raise the bill by about 18,000 × 10 ÷ 1,000 = 180 LCU at peak — about
18% — with no change in traffic (`M-01`). If bytes rose, look for bots or an application-layer flood,
which scales the ALB and the fleet and sends you the bill (`T-08`). If an NLB's cost rose, check
whether someone turned on cross-zone (`M-02`). Outside the load balancer, check NAT gateway
processing for traffic that should use VPC endpoints (`M-04`), and minimum capacities raised for an
event and never lowered (`M-03`).

**The weak answer, and why it is weak.** "Traffic grew." Possibly — but a candidate who does not
know there are four dimensions cannot tell traffic growth from a routing change.

**Cite.** `M-01`, `M-02`, `M-03`, `M-04`, `T-08`; [doc 18](18-cost-of-load-balancing-and-scaling.md).

---

## Whiteboard design 1 — Riverbend's edge and scaling: 18,000 requests/second at the origin, survive an AZ

The interviewer says: *"Design the edge and the scaling for a marketplace. 18,000 requests per second
reach the origin at peak, 2,100 at the trough. It must survive losing an Availability Zone at peak.
Go."*

### Step 1 — Restate and ask

Say back the shape: a daily curve, 8.6× from trough to peak, an evening ramp that adds about 53
requests/second per minute. Ask for the SLO (p99 300 ms for checkout, 120 ms for search), the
connection pattern (short HTTP requests, mostly through CloudFront), and the failure to survive (one
AZ, at peak, without waiting for scaling). Ask what is cacheable: about 72% at peak.

### Step 2 — Draw the path

```mermaid
flowchart TB
    U["Shoppers"] --> R53["Route 53"]
    R53 --> CF["CloudFront, 72% hit ratio\n64,300 req/s edge"]
    CF -->|"VPC origin or\nprefix-list lock"| ALB["rb-public-alb\ncross-zone on, zonal shift enabled\n18,000 req/s"]
    subgraph Z1["use1-az1"]
        P1["checkout pods"]
        S1["search x9"]
    end
    subgraph Z2["use1-az2"]
        P2["checkout pods"]
        S2["search x9"]
    end
    subgraph Z4["use1-az4"]
        P4["checkout pods"]
        S4["search x9"]
    end
    ALB --> P1 & P2 & P4
    ALB --> S1 & S2 & S4
    P1 & P2 & P4 --> PROXY["RDS Proxy"] --> DB["orders-db\nwriter + 2 to 6 readers"]
```

Explain each choice as it goes on the board. CloudFront first, because it removes 72% of the load and
pools origin connections, which keeps the ALB's connection dimensions small. Lock the origin to
CloudFront (`T-03`) — and remember the Route 53 health checkers then need another way in (`G-06`).
One ALB for the storefront, with checkout on its own target group and alarmed separately (`O-08`).
EKS pods registered by IP with readiness gates (`I-02`); `catalog-search` on its ASG.

### Step 3 — Derive the numbers

```
Search fleet:   4,560 ÷ (380 × 0.70) = 17.1 in two zones → ×1.5 → 27 (9 per AZ), 44.4% steady
Scaling target: 170 req/s per instance → ALBRequestCountPerTarget 10,200 per minute
Checkout pods:  3,400 ÷ 84 = 41 at peak; min 12 (4 per AZ); max limited by the database:
                (600 × 0.8 − other clients) ÷ 12 per pod → cap maxReplicas at what fits
ALB:            972 LCU at peak, billed on rule evaluations
Time to capacity: search 12:45 default → 5:40 tuned; checkout ~2 min (~3 with a new node)
```

### Step 4 — The scaling plan

Search follows the curve with predictive scaling and keeps a floor that survives a zone loss at each
hour. Reactive target tracking covers forecast errors.

```mermaid
xychart-beta
    title "catalog-search instances needed per hour (bars) vs a fixed 27 (line)"
    x-axis [0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 19, 20, 21, 22, 23]
    y-axis "instances" 0 --> 30
    bar [8, 6, 6, 6, 9, 11, 13, 12, 12, 18, 23, 27, 23, 16, 11]
    line [27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27, 27]
```

The bars come from the search share of the hourly curve (4,560 ÷ 18,000 = 25.3% of origin traffic)
divided by 170 requests/second per instance, with a floor of 6. Summed over all 24 hours they come to
about 285 instance-hours a day, against 648 for a fixed 27 — the saving that justifies the
autoscaling at all.

### Step 5 — Walk a failure: lose `use1-az2` at 20:30

At 20:30, search is at 27 instances. `use1-az2` starts failing requests. If the failure is visible to
health checks, the ALB removes its targets within about 20 seconds (tuned) and the other 18 instances
run at 253 requests/second each — 67%, under the 70% line. If it is a gray failure, health checks
pass and on-call starts a zonal shift after confirming per-AZ errors (`Z-01`). In both cases the ASG
tries to replace capacity in the surviving zones; launches may fail with insufficient capacity
(`Q-02`) — which is fine, because the design does not need them. Checkout runs at 41 pods with 14
lost; the HPA adds pods in the surviving zones, and the cap on `maxReplicas` keeps it inside the
database's connection budget. The design survives because the capacity was already there.

### Step 6 — What you watch

Per-AZ 5xx and latency, desired versus in-service, time at max, `INSUFFICIENT_DATA` on scaling
alarms, database connections against `max_connections`, and LCU by dimension.

### Step 7 — What you would not build

Multi-region active-active for search, because the cost of a second full region is far larger than
the cost of an occasional degraded search experience; an NLB in front of the ALB, because nobody
needs static IPs on the storefront; Spot below the zone-survival floor (`Q-06`).

---

## Whiteboard design 2 — Gateline's onsale: 500,000 requests/second in 10 seconds

The interviewer says: *"Tickets for a stadium tour go on sale at 10:00. Half a million requests per
second arrive within ten seconds. 100,000 seats. Design it."*

### Step 1 — Say the decisive thing first

"Nothing reactive on AWS follows a 100× step in 10 seconds — not autoscaling, not the load balancer,
not Lambda's scaling, not DynamoDB on-demand. So the design has two parts: **pre-provision every layer
before 10:00**, and **turn the spike into a queue** so that only a rate we choose reaches the
expensive parts." Everything else is detail on those two sentences.

### Step 2 — Draw the path

```mermaid
flowchart LR
    B["~1.5M browsers"] --> CF["CloudFront"]
    CF -->|"no token"| WR["Waiting room page\ncached at edge"]
    CF -->|"token valid,\nchecked by CloudFront Function"| ALB["gl-onsale-alb\nLCU reservation"]
    WR -->|"poll position"| ADM["Admission controller\n250 users/s"]
    ADM -->|"mint token\n(Lambda, ~13 concurrent)"| B
    ALB --> ECS["seat-service\nECS Fargate, 180 tasks"]
    ECS --> DDB["DynamoDB seat-inventory\nwarm throughput set"]
    ECS -.->|"p99 latency, error rate"| ADM
```

The dotted arrow is worth pointing at: the admission rate is itself a control loop. Its input is the
purchase path's health; its output is how many users enter per second. Make it slow and bounded —
adjust the rate in small steps, never above a ceiling set by the pre-provisioned capacity — because
a fast, unbounded admission loop is just another way to oscillate.

### Step 3 — Derive the numbers

```
Without a waiting room:
  ~400,000 browsers × 2 TLS connections ÷ 10 s = 80,000 new connections/s
  80,000 ÷ 25 per LCU = 3,200 LCU for new connections alone, from a cold ALB → A-01

With a waiting room admitting 250 users/s:
  250 × 180 s in the flow = 45,000 users in the purchase flow
  45,000 ÷ 5 s per request = 9,000 req/s + 5,000 baseline = 14,000 req/s at the ALB
  seat-service: 14,000 ÷ (150 × 0.60) = 156 tasks → scheduled minimum 180 at T−30 min

Token validation in Lambda (the trap):
  500,000 × 0.020 s = 10,000 concurrent; 1,000 per 10 s ramp → ≥ 100 s → S-01
```

### Step 4 — The schedule is the design

```mermaid
gantt
    title Gateline onsale preparation, onsale at 10:00
    dateFormat HH:mm
    axisFormat %H:%M
    section Day before
    Request ALB LCU reservation        :r1, 00:00, 60m
    Set DynamoDB warm throughput       :r2, 01:00, 30m
    section Onsale day
    Confirm reservation active         :c1, 09:00, 15m
    Scheduled minimum 180 tasks        :c2, 09:30, 30m
    Waiting room opens                 :c3, 09:45, 15m
    Onsale, admission 250 users per s  :crit, c4, 10:00, 60m
    section After
    Lower minimums, release reservation :a1, 11:00, 30m
```

### Step 5 — Walk the failures

- **The reservation is not fulfilled in time.** It was requested a day ahead precisely so that this
  is discovered with time to escalate; the runbook has a check at T−1 hour and a decision to delay.
- **DynamoDB hot partition.** Pre-warming raises table throughput, but a single hot key — one item
  per event, decremented by every purchase — is limited per partition no matter what. Model inventory
  as many items (per section, or per block of seats) so writes spread.
- **The waiting room's own state.** Queue positions and tokens must not live in something that needs
  to scale reactively; signed tokens validated at the edge need no lookup at all.
- **Retries.** Every client must back off with jitter; a waiting room that tells browsers to refresh
  every second has rebuilt the spike.

### Step 6 — What you would not build

Reactive autoscaling as the primary mechanism for the onsale (it can stay on for the hours after);
Lambda in the per-request path; a design that admits users faster than seat-service's pre-provisioned
capacity "because it will scale".

---

## Three separator questions

These three questions separate engineers who have *used* AWS load balancers from engineers who have
*operated* them through incidents. Each has a user's answer and an operator's answer; the operator's
answer is what you want to give.

```mermaid
flowchart LR
    Q["Separator question"] --> U["User's answer:\nnames the feature"]
    Q --> O["Operator's answer:\nnames the timing, the other loop,\nand what to check"]
    U --> UW["Correct but stops\nat the component"]
    O --> OW["Shows they have seen it fail"]
```

### Separator 1 — "When the ALB fails open, what exactly gets traffic, and what does your Auto Scaling group do in that same minute?"

- **User's answer:** "It routes to all targets."
- **Operator's answer:** "Every *registered* target, healthy or not — so a target that is genuinely
  dead is in rotation too, and you see a fraction of errors rather than a total outage. If the group
  uses ELB health checks, it is simultaneously terminating every one of those instances, so the
  fail-open is buying time the autoscaler is spending. The first thing I do is suspend
  `ReplaceUnhealthy`." (`H-01`, `F-01`, `E-06`.)

### Separator 2 — "You scale the fleet behind an NLB from 12 targets to 24. When does the load on the original 12 drop?"

- **User's answer:** "Immediately — the NLB balances across all 24."
- **Operator's answer:** "Only as connections end. New connections spread across 24; existing ones
  never move. If the clients hold connections for hours, nothing changes for hours. That is why we put
  a maximum age with jitter on connections, and why I check `ActiveFlowCount` per target rather than
  the fleet average." (`N-04`, `O-02`.)

### Separator 3 — "Your scaling alarm shows INSUFFICIENT_DATA. What is your autoscaler doing right now?"

- **User's answer:** "Waiting for data, then it will scale."
- **Operator's answer:** "Nothing, in either direction. Target tracking does not treat missing data as
  low load, so it will not scale in, and the scale-out alarm cannot fire without datapoints, so it
  will not scale out either. The group is frozen at its current size while traffic changes. Usually
  the metric's dimensions changed — a renamed target group, a new load balancer — and the policy is
  watching a metric that no longer exists. I alarm on INSUFFICIENT_DATA for every scaling alarm."
  (`P-04`, `O-06`.)

The pattern in all three operator answers is the same: they name the timing, they name what the
*other* loop is doing, and they name the specific thing to check. If you build that habit for every
answer in this document, you will sound like someone who has run these systems, because that is what
running them teaches.
