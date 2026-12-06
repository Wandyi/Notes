# Balancing Algorithms — How the Load Balancer Picks a Backend

[Doc 00](00-what-a-load-balancer-is-and-why-it-is-hard.md) split every load balancer into two
decisions: which backends are eligible, and which eligible backend gets this unit of work. This doc
is about the second decision — the **balancing algorithm**, the rule that runs once per connection
or once per request and names one backend. Round robin, least connections, power of two choices
and the rest are often presented as a menu of interchangeable options. They are not. Each one acts
on a different piece of information, and each one fails when that information is missing, stale, or
misleading.

The doc keeps returning to Larkspur's two internal fleets from
[doc 01](01-the-running-systems-and-their-numbers.md), because they sit at opposite ends of the
only spectrum that matters. `docs-api` serves 350 requests per second per pod with about 7.7 in
flight and a 22 ms mean; almost any algorithm works for it. `render-svc` runs 16 render slots per
instance with a mean render of 1.5 s and a 99th percentile of 6.5 s; round robin quietly wastes a
large part of it, and the algorithm that fixes it introduces two new ways to fail.

> **An algorithm is only as good as the information it acts on. When work is uniform, every
> algorithm looks the same. When work is uneven, the algorithm must see backend state — and when
> many balancers each see that state separately, they can all act on the same signal at the same
> moment.**

This doc owns the `B-` scenarios, `B-01` to `B-08`, catalogued at the end.

---

## What a balancing algorithm is actually trying to do

It is tempting to say the goal is "send each backend the same number of requests." That is the
goal of round robin, and it is the wrong goal. A user does not experience the *average* backend;
they experience the backend their request landed on. The real goal is:

> **Keep the busiest backend's queue as short as possible, using only the information the load
> balancer actually has.**

Three terms carry the rest of the doc, so define them now:

- **In flight** (or **outstanding**): requests a backend has accepted and not yet answered. Little's
  Law from doc 01 gives the average: arrival rate × time each request spends there.
- **Service time**: how long one request occupies the backend, from the moment it starts being
  worked on to the moment its response leaves.
- **Queueing**: waiting *before* service starts, because the backend's workers, threads or slots
  are all busy. Queueing is the thing an algorithm can create or prevent; service time mostly it
  cannot change.

Start with the per-backend numbers for both fleets, because every later argument uses them.

```
docs-api (doc 01):
  per pod arrival rate                                   350 req/s
  mean service time                                      22 ms
  in flight per pod:   350 × 0.022                     ≈ 7.7
  p99 service time                                       180 ms

render-svc (doc 01):
  fleet arrival rate at peak                             400 renders/s
  instances × slots                                      54 × 16 = 864 slots
  per instance arrival rate:   400 ÷ 54                ≈ 7.41 renders/s
  busy slots per instance:     7.41 × 1.5 s            ≈ 11.1 of 16
  free slots per instance:     16 − 11.1               ≈ 4.9
  free slots in the whole fleet:   864 − 600           = 264
```

Hold on to the last line. At peak, `render-svc` has **264 idle render slots** somewhere in the
fleet. Whenever a render waits in a queue, it is waiting on one instance while capacity sits idle
on another. Every algorithm in this doc can be judged by how often it lets that happen.

---

## Round robin: the algorithm that counts requests and ignores everything else

**Round robin** keeps a pointer into the list of eligible backends. Each new unit of work goes to
the backend under the pointer, and the pointer advances. With 120 `docs-api` pods, each pod gets
every 120th request. It needs no information about the backends at all, which makes it cheap,
predictable, and easy to reason about.

### Why round robin works well for `docs-api`

Round robin assumes every request costs the same. `docs-api` violates that on paper — its p99 of
180 ms is about eight times its 22 ms mean, a larger ratio than `render-svc`'s (6.5 s ÷ 1.5 s ≈ 4.3).
So why is round robin fine here?

Because what matters is not how long a request takes, but **how much of the backend's scarce
resource it holds while it takes that long.** A slow `docs-api` request is slow because it is
waiting on the documents database or on `search-svc`. While it waits, it holds a goroutine and a
few kilobytes of memory, and almost no CPU. The pod's scarce resource is CPU (65% busy at 350
requests per second), and a request waiting on I/O does not consume it. Five extra slow requests
on one pod make *those five* slow, but they do not make the pod's other requests slower.

A slow `render-svc` render is the opposite. It is slow because it is rasterising 400 scanned pages,
and for its whole duration it holds one of the instance's 16 render slots and one vCPU. A slot
held by a long render is a slot nobody else can use. When all 16 are held, the next render queues.

So the property to look at is not "variance of service time" in general. It is:

> **Variance of the work each request puts on the backend's bottleneck resource, relative to how
> much of that resource is free.**

`docs-api` has plenty of slack on the resource its slow requests hold. `render-svc` has 4.9 free
slots out of 16, and its slow requests hold exactly that resource. If your fleet looks like
`docs-api` — short requests, slow parts spent waiting on something else, no hard concurrency limit —
**round robin is fine and you can skip to the section on slow start.**

### Weighted round robin, and why the naive version sends bursts

When backends differ in size, you give each a **weight**: a backend with weight 2 should receive
twice the share of a backend with weight 1. The naive implementation walks the list and sends each
backend `weight` requests in a row. With weights A=5, B=1, C=1 that is `A A A A A B C` — correct
proportions, but A receives five requests back to back, then nothing for two. For a backend with
a small number of slots, five in a row is a burst it may queue on.

**Smooth weighted round robin**, the algorithm NGINX uses, interleaves instead. Each backend keeps
a running score. On every pick, add each backend's weight to its score, choose the highest score,
then subtract the total weight (7 here) from the chosen backend's score:

```
pick   scores after adding weights      chosen   scores after subtracting 7 from chosen
 1     A=5   B=1   C=1                  A        A=-2  B=1   C=1
 2     A=3   B=2   C=2                  A        A=-4  B=2   C=2
 3     A=1   B=3   C=3                  B        A=1   B=-4  C=3
 4     A=6   B=-3  C=4                  A        A=-1  B=-3  C=4
 5     A=4   B=-2  C=5                  C        A=4   B=-2  C=-2
 6     A=9   B=-1  C=-1                 A        A=2   B=-1  C=-1
 7     A=7   B=0   C=0                  A        A=0   B=0   C=0

sequence: A A B A C A A   — still 5:1:1, scores back to zero, and A never gets more than two in a row
```

HAProxy's `balance roundrobin` is also weighted and interleaves; weights are per server, from 0 to
256. Envoy takes per-endpoint `load_balancing_weight`. The config section near the end shows each.

### Why round robin piles queues behind long renders

Now apply round robin to `render-svc`. Two facts make it go wrong.

**First, round robin across many balancers is close to random from any one instance's point of
view.** `lk-render-int-alb` is a fleet of ALB nodes, and each node runs its own rotation. In the
data centres, preview and export calls reach `render-svc` through an internal HAProxy backend on
each site's 12 HAProxy nodes (introduced here), and each of those has its own pointer. Merge a
dozen independent rotations and the arrivals at `render-svc-17` look like a random stream: some
seconds it gets four renders, some seconds eleven.

**Second, round robin keeps sending even when the instance is full.** It does not know an instance
has 16 slots, or that 16 are busy. It sends the next render regardless, and that render queues on
`render-svc-17` while other instances have free slots.

Walk through one episode at the 400-per-second peak. A Halvorsen batch export lands six long
renders — 400-page scanned contracts, about 6.5 s each — on `render-svc-17` within one second. That
instance now has 6 slots locked for 6.5 s, and its ordinary round-robin share keeps arriving:

```
render-svc-17 during the episode, at 400 renders/s fleet-wide:
  arrivals (round robin share)                          7.41 renders/s
  slots left for ordinary work:   16 − 6                = 10
  ordinary capacity:              10 slots ÷ 1.5 s      ≈ 6.67 renders/s
  queue growth:                   7.41 − 6.67           ≈ 0.74 renders/s
  queue after 6.5 s:              0.74 × 6.5            ≈ 4.8 renders
  wait for a render arriving at the end:  4.8 ÷ 6.67/s  ≈ 0.72 s
  renders arriving during the episode:   7.41 × 6.5     ≈ 48, waiting 0.36 s on average
```

Less than a second of queueing does not sound dramatic, and at 69% utilisation it is not. Now run
the same episode with the fleet at 520 renders per second, 90% of the 576 maximum — a busy
afternoon, or the first minute after a cache change:

```
render-svc-17 at 520 renders/s fleet-wide:
  arrivals:                       520 ÷ 54              ≈ 9.63 renders/s
  ordinary capacity (10 slots):                         ≈ 6.67 renders/s
  queue growth:                   9.63 − 6.67           ≈ 2.96 renders/s
  queue after 6.5 s:              2.96 × 6.5            ≈ 19 renders
  wait for a render arriving at the end:  19 ÷ 6.67/s   ≈ 2.9 s
```

Almost three seconds of pure waiting, on top of the render itself, while — by the same arithmetic as
before — the rest of the fleet has about 54 × 16 − 520 × 1.5 = 84 idle slots. Under least
outstanding requests, none of those 19 renders would have been sent to `render-svc-17`: the
balancer would have seen it holding 16 and sent them to an instance holding 8.

```mermaid
flowchart LR
    subgraph RRside["Round robin"]
        R1["Next render"] --> RR{"Pointer says\nrender-svc-17"}
        RR --> F1["render-svc-17\n16 of 16 busy\nqueue grows"]
        I1["render-svc-31\n8 of 16 busy\nidle slots unused"]
    end
    subgraph LORside["Least outstanding requests"]
        R2["Next render"] --> LO{"Who has the\nfewest in flight?"}
        LO --> I2["render-svc-31\n8 of 16 busy\nstarts immediately"]
        F2["render-svc-17\n16 of 16 busy\nskipped"]
    end
```

### The pooling argument: 54 small queues versus one large one

There is a cleaner way to see the whole effect. Under round robin, each instance is its own
independent queue with 16 servers, and a render that lands on a full instance waits there even if
another instance is idle. Under an algorithm that always picks an instance with a free slot, the 54
instances behave like **one** queue with 864 servers.

Queueing theory gives the chance that an arrival has to wait in each case. The standard formula for
"probability of waiting" in a queue with *c* servers and random arrivals is **Erlang C**. Treat the
arrivals at one instance as random (they nearly are, as argued above) and service as roughly
exponential — the render distribution's squared coefficient of variation is about 1.1, close to
exponential's 1.0, so this is a fair approximation (introduced here):

```
One instance under round robin:
  offered load  a = 7.41 renders/s × 1.5 s              = 11.1 busy slots, on c = 16
  Erlang C(16, 11.1)                                    ≈ 0.12   → 12% of renders wait
  mean wait for those that do:  1 ÷ (16 ÷ 1.5 − 7.41)   ≈ 0.31 s

The fleet as one pool:
  offered load  a = 400 × 1.5                           = 600 busy slots, on c = 864
  Erlang C(864, 600)                                    ≈ 3 × 10⁻²⁴  → effectively nobody waits
```

Same machines, same renders, same 69% utilisation. One arrangement makes one render in eight wait;
the other makes essentially none wait. This is why the word **pooling** comes up so often in
capacity planning: a pooled queue absorbs variance that a set of separate queues cannot.

A discrete-event simulation (introduced here: 54 instances × 16 slots, random arrivals, a render
time distribution fitted to median 0.8 s, mean 1.5 s, p99 6.5 s) confirms the shape and shows how
it grows with load. "Wait" is time queued before a slot is free, not including the render:

| Fleet load | Round robin, 12 independent balancers: share waiting / p99 wait | Power of two choices: share waiting / p99 wait | Least outstanding (global view): share waiting / p99 wait |
|---|---|---|---|
| 400/s (69%) | 4% / 0.28 s | 0% / 0 s | 0% / 0 s |
| 480/s (83%) | 25% / 1.05 s | 0.6% / 0 s | 0% / 0 s |
| 520/s (90%) | 49% / 2.1 s | 10% / 0.23 s | 0.04% / 0 s |
| 550/s (95%) | 73% / 4.4 s | 40% / 0.48 s | 6% / 0.17 s |

Read the table as a capacity statement. If `render-svc` needs its 99th-percentile queue wait under
about 0.3 s, round robin delivers that up to roughly 400 renders per second — its current peak —
while least outstanding requests delivers it up to about 550. Round robin is not failing loudly; it
is making you pay for 54 instances and use the capacity of about 400 ÷ 550 × 54 ≈ 39 of them. That
is scenario `B-01`, and on AWS it is `A-05` in [doc 14](14-aws-application-load-balancer.md).

---

## Random choice, and why it is worse than round robin but still useful

**Random** sends each unit of work to a uniformly chosen backend. It needs no shared pointer and no
coordination between balancers, which is why many client-side libraries and layer-4 devices use it.
The cost is that random placement has more spread than a rotation.

The classical result here is the **balls-into-bins** problem: throw *n* balls into *n* bins
uniformly at random, and ask how full the fullest bin gets. The answer, for large *n*, grows like
ln *n* ÷ ln ln *n*. These are **asymptotic approximations** — they describe the shape as *n* grows,
and at *n* = 120 the constant terms they leave out are as large as the numbers themselves — so
read them as shape:

```
n = 120 (docs-api pods):   ln 120 = 4.79,  ln ln 120 = 1.57
  random, fullest bin ≈ ln n ÷ ln ln n  = 4.79 ÷ 1.57  ≈ 3.1   (simulated: 4.3)
n = 54 (render-svc):       ln 54 = 3.99,   ln ln 54 = 1.38
  random, fullest bin ≈ 3.99 ÷ 1.38                    ≈ 2.9   (simulated: 3.9)
```

The version that matches a load balancer more closely is the **heavily loaded** case: many more
requests than backends. Then the fullest backend sits above the average by about
√(2 × average × ln *n*), the spread of the most extreme of *n* random counts:

```
docs-api, 924 requests in flight (120 × 7.7) over 120 pods:
  fullest ≈ 7.7 + √(2 × 7.7 × 4.79)  = 7.7 + 8.6   ≈ 16.3   (simulated: 15.7)

render-svc, 600 renders in flight over 54 instances:
  fullest ≈ 11.1 + √(2 × 11.1 × 3.99) = 11.1 + 9.4 ≈ 20.5   (simulated: 19.3)
```

For `docs-api`, a busiest pod with 16 requests in flight instead of 8 is harmless, for the I/O
reason given above. For `render-svc`, the busiest instance would need about 19 slots and has 16 —
so under random placement, at any moment some instance has three or more renders queued while the
fleet has 264 free slots. Random is acceptable for `docs-api`-shaped fleets and wrong for
`render-svc`-shaped ones, for the same reason round robin is.

---

## Least connections and least outstanding requests: looking at the backend

The fix for `render-svc` is an algorithm that looks at backend state. Two variants are common and
they count different things:

- **Least connections** sends new work to the backend with the fewest open *TCP connections* from
  this balancer. At layer 4 that is all a balancer can count.
- **Least outstanding requests** (also **least request**, or **join the shortest queue**) sends
  each *request* to the backend with the fewest requests in flight from this balancer. Only a
  layer-7 balancer can count requests.

The difference matters as soon as a proxy pools connections to its backends (doc 08). An HAProxy
node may hold 20 idle keep-alive connections to `render-svc-17` and be using two of them; counting
connections says 20, counting requests says 2. In `mode http`, HAProxy's `leastconn` counts the
requests each server is currently serving, so it behaves as least outstanding requests. Envoy's
`LEAST_REQUEST` and the ALB's `least_outstanding_requests` count requests by definition.

Least outstanding requests fixes the episode above directly: an instance with 16 renders in flight
is never the least loaded while any instance has 15 or fewer. It also adapts without configuration
to an instance that has become slow, because a slow instance accumulates in-flight requests and
therefore receives fewer.

If you run a single balancer — one HAProxy process in front of a fleet — there is an even stronger
version. Give each server a connection limit equal to its slots (`maxconn 16`) and HAProxy will not
send a 17th render to that instance at all; it holds the render in its own backend queue and hands
it to whichever instance frees a slot first. That is literally the pooled 864-server queue from the
Erlang C calculation. ⚠️ It stops being true as soon as there is more than one balancer: 12 HAProxy
nodes each enforcing `maxconn 16` allow up to 12 × 16 = 192 renders on one instance, and there is
no integer per-node limit that adds up to 16. Many balancers need the backend itself to refuse
(return `503` when its slots are full) and the balancer to retry elsewhere.

That limitation is general. Every "least" algorithm counts only what *this* balancer has sent.

### Why many independent balancers weaken "least" — and then herd

Look at what each balancer actually knows. In each data centre, 12 HAProxy nodes balance over that
site's half of the `docs-api` fleet — 60 pods (introduced here: 120 ÷ 2, because each site carries
half the traffic). Across both sites that is Larkspur's 24 HAProxy nodes.

```
docs-api, one site:
  in flight per pod (all balancers together)            7.7
  share sent by any one HAProxy node                    1/12
  in flight per pod as one node sees it:  7.7 ÷ 12      ≈ 0.64

render-svc through the internal HAProxy backend, one site (27 instances, 200 renders/s):
  in flight per instance (all balancers)                11.1
  as one node sees it:                    11.1 ÷ 12     ≈ 0.93
```

With 0.64 requests in flight per pod, most of what one node sees is zeros and ones. "Least
outstanding" becomes "pick among the many pods tied at zero", and HAProxy breaks ties by rotating —
so local least-outstanding drifts toward round robin. The node cannot see that `render-svc-17` is
full, because 15 of its 16 renders were sent by the *other* eleven nodes. **Spreading the decision
across N balancers divides each balancer's information by N.** That is the first half of `B-03`.

The second half is worse. Local knowledge is not just weak; it is *synchronised* whenever every
balancer sees the same event at once. The events that do this are common:

- a backend is added, restarts, or is readmitted after a health-check failure — every balancer sees
  it at zero at the same moment;
- a backend fails a batch of requests quickly, so every balancer's count for it drops together
  (the black hole below);
- every balancer receives the same shared load report, refreshed on the same schedule (`B-07`).

Each balancer then makes the same, individually sensible choice, and the backend receives N times
the share any one of them intended.

```mermaid
flowchart TB
    NEW["render-svc-55 added\n0 in flight"]
    subgraph Balancers["12 HAProxy nodes, each with only its own counts"]
        H1["node 1 sees:\nothers ≈ 0.9, new = 0"]
        H2["node 2 sees:\nothers ≈ 0.9, new = 0"]
        H3["node 3 sees:\nothers ≈ 0.9, new = 0"]
        HN["... node 12 sees:\nothers ≈ 0.9, new = 0"]
    end
    H1 -->|"next render"| NEW
    H2 -->|"next render"| NEW
    H3 -->|"next render"| NEW
    HN -->|"next render"| NEW
    NEW --> R["12 renders arrive within\nmilliseconds, all on a cold instance"]
```

How large the herd is depends on the size of the **deficit** — how far below the others the new
backend looks — multiplied by the number of balancers. For `render-svc` behind 12 nodes, each
node's deficit is about one render, so the new instance gets about 12 at once: fine, since it has
16 slots. For `docs-api` it is less than one request per node: harmless. The herd turns dangerous
when the deficit is large, which happens when the counted unit is long-lived.

### Why least connections herds onto a newly added empty backend

Consider `sync-gw`, whose connections live four hours, behind any connection-level least-connections
balancer — HAProxy in `mode tcp` with `balance leastconn`, or IPVS with its `lc` scheduler. Every
instance holds about 12,727 connections (doc 01). A new instance starts at zero:

```
deficit of the new instance                             12,727 connections
normal new-connection rate (doc 01)                     29 /s
time for normal arrivals to fill it:  12,727 ÷ 29       ≈ 439 s ≈ 7 minutes
```

In normal operation that is exactly what you want: for seven minutes, every new connection goes to
the empty instance, and it fills. Now combine it with a reconnect wave. Doc 08's `C-03` derives one:
when a `sync-gw` instance dies, its 12,727 agents reconnect within about two seconds. If the
replacement instance is already registered when they arrive, least connections sends **all** of
them to it — it is the unique minimum until it reaches parity:

```
reconnects arriving                                     12,727 in ≈ 2 s
under least connections, all to the empty instance:     ≈ 6,364 TLS handshakes/s on one machine
under round robin, spread across 33:  6,364 ÷ 33        ≈ 193 /s per instance
```

One instance absorbs the entire handshake burst. If it cannot, it stalls, its health check times
out, it is removed, and its 12,727 agents reconnect again — to the next empty-looking instance.
That is `B-02`. The same effect at request level is milder but real: a new `render-svc` instance
behind a single balancer receives the next 11 renders, because its deficit is 11.1, within
11 ÷ 400 ≈ 28 ms — all of them on cold caches. Slow start (below) is the fix for both.

### Why a fast-failing backend attracts traffic under least outstanding requests

Least outstanding requests rewards backends that finish quickly. A backend that *fails* quickly
finishes quickest of all. Suppose one `docs-api` pod loses its database connection pool and answers
every request with `500 Internal Server Error` in 1 ms instead of 22 ms. How much traffic does it
attract?

The balancer keeps sending to it until its in-flight count matches the others'. By Little's Law,
in-flight = arrival rate × time in system. Let X be the broken pod's arrival rate in one site
(21,000 requests per second for `docs-api` across 60 pods):

```
broken pod in flight:     X × 0.001 s
each healthy pod:         (21,000 − X) ÷ 59 × 0.022 s
set equal:                X × 0.001 = (21,000 − X) × 0.000373
                          X × 0.001373 = 7.83
                          X ≈ 5,700 req/s

share of the site's docs-api traffic:   5,700 ÷ 21,000  ≈ 27%
intended share:                         1 ÷ 60          ≈ 1.7%
amplification:                          27% ÷ 1.7%      ≈ 16×

the same equation on AWS, 120 pods and 42,000 req/s:    X ≈ 6,550 req/s → 15.6% of all
                                                        docs-api traffic, about 19× its share
```

A fault that should cost one request in sixty costs more than one in four. This is the
**black hole**, scenario `B-06`; the ALB version, with Riverbend's 58% share, is derived in
[`../AWSLoadBalancingAutoscaling/03-application-load-balancer-in-depth.md`](../AWSLoadBalancingAutoscaling/03-application-load-balancer-in-depth.md).
(The equilibrium is an approximation: each balancer equalises its own counts, and with fractional
counts per node the real share fluctuates around it.)

```mermaid
flowchart LR
    A["Pod loses its DB pool\nanswers 500 in 1 ms"] --> B["Its in-flight count\ndrops toward zero"]
    B --> C["Every balancer sees it\nas least loaded"]
    C --> D["It receives far more\nthan its share"]
    D --> E["More requests fail fast"]
    E --> B
    D -.->|"the loop is broken only by"| F["Outlier ejection or\nerror-aware load metric"]
```

The fixes all make the algorithm treat errors as a cost:

- **Outlier detection** ejects a backend after a run of errors — Envoy's `consecutive_5xx`, HAProxy's
  `observe layer7` with `error-limit`. Doc 07 derives that this removes the pod after a handful of
  failed requests instead of thousands.
- **Error-aware load metrics** count a failed response as if it were slow, so a failing backend
  looks *busy* rather than idle.
- On AWS, **weighted random with anomaly mitigation** lowers the weight of a target whose error
  rate is anomalous; it exists precisely because least outstanding requests has this failure (doc 14).

⚠️ Making failures slow — adding a delay before returning `500` — is not a fix. It trades the black
hole for a pod that ties up callers' connections and timeouts.

---

## Power of two choices: most of the benefit for almost none of the cost

You now have two unsatisfying options. Random and round robin need no information but let queues
form; least outstanding requests needs per-backend counts and herds when many balancers act on the
same counts. **Power of two choices** (P2C) sits between them: for each request, pick **two**
backends at random, and send the request to whichever of the two has fewer in flight.

It sounds like a small tweak. It is one of the most surprising results in the field. In the
balls-into-bins setting, adding a second random choice changes the fullest bin from
ln *n* ÷ ln ln *n* to about ln ln *n* ÷ ln 2 — an exponential improvement — and further choices add
only a constant factor. Again these are asymptotic approximations, labelled as such:

```
                         random: ln n ÷ ln ln n      two choices: ln ln n ÷ ln 2
n = 120 (docs-api)       4.79 ÷ 1.57 ≈ 3.1           1.57 ÷ 0.693 ≈ 2.3
                         (simulated 4.3)              (simulated 2.7)
n = 54  (render-svc)     3.99 ÷ 1.38 ≈ 2.9           1.38 ÷ 0.693 ≈ 2.0
                         (simulated 3.9)              (simulated 2.4)
```

In the heavily loaded case the result is even more useful: with two choices, the fullest backend
exceeds the average by about ln ln *n* ÷ ln 2 **regardless of how many requests are in flight**,
whereas random's excess grows with the square root of the load:

```
docs-api, 924 in flight over 120:
  random      ≈ 7.7 + 8.6  ≈ 16.3        two choices ≈ 7.7 + 2.3 ≈ 10.0   (simulated 15.7 vs 9.5)
render-svc, 600 in flight over 54:
  random      ≈ 11.1 + 9.4 ≈ 20.5        two choices ≈ 11.1 + 2.0 ≈ 13.1  (simulated 19.3 vs 12.9)
```

Under P2C the busiest `render-svc` instance holds about 13 renders — inside its 16 slots — where
random placement needed 19. The simulation table earlier shows the same thing dynamically: at 520
renders per second, P2C's p99 queue wait is 0.23 s against round robin's 2.1 s.

There is a dynamic version of the result too, for queues that drain as well as fill. For
single-server queues at utilisation ρ, the fraction of queues holding at least *i* requests falls as
ρ to the power *i* under random choice, but as ρ to the power 2ⁱ − 1 under two choices:

```
ρ = 0.9                     at least 3 queued         at least 5 queued
random:   ρ^i               0.9³  ≈ 0.73              0.9⁵  ≈ 0.59
two:      ρ^(2^i − 1)       0.9⁷  ≈ 0.48              0.9³¹ ≈ 0.038
```

Why P2C matters for *many* balancers specifically: randomness breaks the herd. When a new backend
appears at zero, every balancer running pure "least" picks it; every balancer running P2C picks it
only when it happens to be one of the two sampled — a probability of 2 ÷ *n*. That keeps the
benefit of looking at load while making it nearly impossible for N balancers to make the same
choice at once.

P2C is the default in more places than most people realise. Envoy's `LEAST_REQUEST` samples
`choice_count` hosts, default 2, rather than scanning all of them. HAProxy's `balance random(2)` and
NGINX's `random two least_conn` are P2C. Finagle and Linkerd use P2C as the selection step under
their latency-aware load metric.

### Power of two choices with stale load information

So far each balancer counted its own in-flight requests, which are always current. Some systems
instead use **load reports** — the backend tells balancers its utilisation every second or so,
through a side channel (gRPC's ORCA reports, a gossip protocol, a control plane). Reports are
global, which fixes the dilution problem, but they are **stale**: between reports, every balancer
acts on the same old number.

Suppose `render-svc` instances report load once per second and every balancer picks the instance
with the lowest reported load:

```
pure "least reported load", 1 s between reports:
  every balancer picks the same instance for a whole second
  renders it receives in that second                    ≈ 400   (onto 16 slots)

power of two choices with the same stale reports:
  chance a given instance is one of the two sampled:  2 ÷ 54  ≈ 3.7%
  if it wins every comparison it is in:  400 × 2 ÷ 54   ≈ 14.8 renders/s
  its fair share:                        400 ÷ 54       ≈ 7.41 renders/s → at most 2× fair
```

Stale information plus "pick the minimum" puts a whole second of traffic on one instance; stale
information plus P2C costs at most a factor of two for the best-looking instance. That is why P2C
is the standard way to consume shared load reports, and why `B-07` is about P2C *still* failing
when the information is not merely stale but wrong — an instance whose reporter is broken and
reports zero forever receives twice its share permanently.

---

## Latency-aware balancing: peak EWMA

Counting in-flight requests treats every request as equally expensive and every backend as equally
fast. A backend that has become slow but still succeeds — a noisy neighbour on its host, CPU
throttling, a bad disk — accumulates in-flight requests only gradually. **Latency-aware** balancing
measures each backend's actual response time and prefers fast ones.

The common building block is an **exponentially weighted moving average** (EWMA): a running
average where each new measurement moves the average part of the way toward itself, and old
measurements fade. Finagle (Twitter's RPC library) and Linkerd's proxy use a variant called
**peak EWMA**, with two twists:

1. **Peak sensitivity.** If a new latency sample is *higher* than the current average, the average
   jumps straight to it; if lower, it decays toward it gradually. A backend that suddenly slows is
   penalised immediately and forgiven slowly.
2. **Cost = latency × (outstanding + 1).** The load estimate multiplies the EWMA latency by the
   number of requests in flight plus one, so a fast backend with a queue and a slow backend with
   none are compared fairly.

Selection is then P2C on that cost. Work it for two `render-svc` instances that each have six
renders in flight, one of which is CPU-throttled and running at half speed:

```
render-svc-08 (healthy):    peak EWMA ≈ 1.5 s,  in flight 6   cost ≈ 1.5 × 7 = 10.5
render-svc-41 (throttled):  peak EWMA ≈ 3.0 s,  in flight 6   cost ≈ 3.0 × 7 = 21.0
least outstanding requests sees a tie; peak EWMA sends to render-svc-08 every time they are compared
```

Latency-aware balancing has the black-hole weakness in an even purer form: a backend that fails in
1 ms has the best latency in the fleet. Every production implementation must count failures as
expensive; if yours does not, it is `B-06` waiting to happen. The other cost is that latency is
noisy — a single 6.5 s render makes an instance look slow for a while — so peak EWMA suits fleets
with steady per-request cost better than `render-svc`'s mix, where in-flight count with P2C is
usually enough.

A related family has the backend report its own utilisation and the client turn reports into
weights: gRPC's `weighted_round_robin` policy and Envoy's client-side weighted round robin, both fed
by ORCA reports. That moves the "how busy am I" judgement to the one party that actually knows.

---

## Weights, unequal backends, and stale weights

Everything above assumed identical backends. Real fleets rarely are. Suppose `render-svc` is
halfway through a migration: 27 instances are still 16-vCPU machines with 16 slots, and 27 are new
32-vCPU machines with 32 slots (introduced here).

```
total slots:          27 × 16 + 27 × 32                  = 1,296
renders in flight at 400/s:  400 × 1.5                   = 600

Equal weights, round robin (each instance gets 400 ÷ 54 ≈ 7.41/s → 11.1 in flight):
  16-slot instances:  11.1 ÷ 16                          ≈ 69% busy
  32-slot instances:  11.1 ÷ 32                          ≈ 35% busy

Weights 1 : 2 (proportional to slots):
  per slot:           600 ÷ 1,296                        ≈ 0.46 → every instance ≈ 46% busy
```

With equal weights, the old instances run at 69% and queue exactly as in the round-robin analysis,
while the new ones idle at 35%. Fleet-average utilisation reads 52%, which looks like room to shrink
— and shrinking on that number overloads the small instances. That is `B-08`, unequal backends
treated equally.

⚠️ Least outstanding requests does **not** fix this on its own at moderate load. It equalises
*in-flight counts*, so it gives a 32-slot instance the same 11 renders as a 16-slot one; it only
starts favouring the big instances once the small ones fill and queue. HAProxy's `leastconn` and
Envoy's `LEAST_REQUEST` both take weights into account (in-flight divided by weight, roughly); the
ALB's least outstanding requests has no per-target weights at all, so on AWS keep a target group's
instances the same size.

`B-04` is the mirror image: weights that were right and became wrong. The weights 1 : 2 were set
when the fleet was mixed; then the remaining 16-slot instances were replaced by 32-slot ones, and
nobody touched the config. The original big instances still carry weight 2, the new ones weight 1:

```
27 instances weight 2 (32 slots), 27 instances weight 1 (32 slots), 400 renders/s:
  weight-2 instances get:  400 × 2 ÷ 81                  ≈ 9.9 /s → 14.8 in flight ≈ 46% of 32
  weight-1 instances get:  400 × 1 ÷ 81                  ≈ 4.9 /s → 7.4 in flight  ≈ 23% of 32
```

Nothing is overloaded at peak, which is why stale weights survive for months — until a load spike
or a cache event pushes the weight-2 half to saturation while the other half has room. The
prevention is to derive weights from something the backend reports (its slot count, its vCPUs)
rather than hand-maintained numbers, or to avoid mixed fleets behind one pool.

---

## Slow start: giving a cold backend a ramp

A backend that has just passed its health check is **eligible**, but it is often not **warm**: its
caches are empty, its connection pools to the database have not been opened, a JIT compiler has not
optimised its hot paths. Round robin gives it a full share in the first second anyway.

Suppose a fresh `docs-api` pod needs twice the CPU per request for its first 60 seconds while its
caches fill (introduced here). At 350 requests per second and 65% CPU when warm:

```
warm capacity at 100% CPU:     350 ÷ 0.65               ≈ 538 req/s
cold capacity (2× CPU/request): 538 ÷ 2                 ≈ 269 req/s
round robin share from second 0:                         350 req/s
excess while cold:              350 − 269               = 81 req/s
queued after 10 s:              81 × 10                 = 810 requests  → timeouts, failed health checks
```

**Slow start** ramps a new backend's weight from near zero to full over a configured window, so its
share grows while it warms. With a linear 60-second ramp, the pod's share at time *t* is
350 × *t* ÷ 60, which stays below its rising capacity throughout if warm-up is roughly linear too.

Slow start interacts with the algorithms above. With least connections or least outstanding
requests, it also suppresses the herd onto an empty backend (`B-02`), because a low weight means a
low share even when the count is zero. Each product implements it differently:

- HAProxy: `slowstart 60s` on the server line ramps the weight; it applies to dynamic algorithms
  such as `roundrobin` and `leastconn`.
- Envoy: `slow_start_config` under `round_robin_lb_config` or `least_request_lb_config`, with a
  window, an `aggression` curve, and a minimum weight percentage.
- ALB: `slow_start.duration_seconds`, 30–900 s. ⚠️ On the ALB, slow start works only with round
  robin, not with least outstanding requests or weighted random, so for `render-svc` you must choose
  between the right algorithm and a ramp; doc 14 and `A-07` cover the trade-off.

Without slow start you get `B-05`. Doc 07's `H-09` is the same problem seen from the health-check
side: the readiness check said "ready" before the backend was warm.

---

## Choosing an algorithm: service-time variance and connection lifetime

Put the pieces together. Two questions do most of the work: **what is the unit of work and how
long does it last**, and **how uneven is the load each unit puts on the backend's bottleneck**.

```mermaid
flowchart TD
    Q1{"Unit of work lasts\nminutes or hours?\n(sync-gw, WebSockets)"}
    Q1 -->|"yes"| LC["Least connections\n+ slow start\n+ max connection age (doc 08)"]
    Q1 -->|"no, requests"| Q2{"Do slow requests hold\nthe backend's scarce\nresource?"}
    Q2 -->|"no (docs-api:\nslow = waiting on I/O)"| RR["Round robin\n(weighted if sizes differ)\n+ slow start"]
    Q2 -->|"yes (render-svc:\nslow = holding a slot)"| Q3{"How many balancers\nmake the choice?"}
    Q3 -->|"one"| LOR["Least outstanding requests,\nper-server maxconn = slots"]
    Q3 -->|"many"| P2C["Power of two choices\non in-flight count"]
    LOR --> ERR["Always: outlier ejection\nso fast failures cannot\nattract traffic (doc 07)"]
    P2C --> ERR
```

Applied to Larkspur:

| Fleet | Unit and lifetime | Slow work holds the bottleneck? | Choice | Why not the alternatives |
|---|---|---|---|---|
| `docs-api` | request, 22 ms | no | round robin + slow start | least-X gains little at 7.7 in flight; round robin keeps slow start available on the ALB |
| `render-svc` | request, 1.5 s, p99 6.5 s | yes | least outstanding / P2C + outlier ejection | round robin wastes about a quarter of the fleet near peak |
| `sync-gw` | connection, ~4 h | n/a | least connections + slow start + max age | round robin leaves new instances empty for hours (`C-02` in doc 08) |
| `preview-cache` | request, but key-bound | n/a | consistent hashing | any non-hash algorithm destroys the hit ratio (doc 06) |

If your requests are short and their slow parts are spent waiting on something else, stop at round
robin. Least-X algorithms earn their complexity only when slow work occupies the backend.

---

## Configuration for each algorithm

Short, annotated snippets. Names follow Larkspur's fleets; addresses are illustrative.

**HAProxy** (3.x):

```haproxy
backend docs_api
    balance roundrobin                    # weighted, interleaved; weights 0-256 per server
    default-server check slowstart 60s    # ramp weight over 60 s after a server comes up
    server docs-api-001 10.20.1.11:8080 weight 100
    server docs-api-002 10.20.1.12:8080 weight 100

backend render_svc
    balance leastconn                     # in mode http: fewest requests being served, weight-aware
    # balance random(2)                   # alternative: power of two choices
    default-server check slowstart 120s maxconn 16   # maxconn = slots: exact only with ONE balancer
    server render-svc-01 10.30.0.11:8080 weight 100
    server render-svc-28 10.30.0.38:8080 weight 200  # 32-slot instance

backend sync_gw
    mode tcp
    balance leastconn                     # connections are the unit; slowstart blunts B-02
    default-server check slowstart 300s
```

**Envoy** (cluster fragments):

```yaml
- name: render_svc
  lb_policy: LEAST_REQUEST
  least_request_lb_config:
    choice_count: 2                       # power of two choices (the default)
    slow_start_config:
      slow_start_window: 120s
      min_weight_percent: { value: 10 }   # never start below 10% of full weight
- name: docs_api
  lb_policy: ROUND_ROBIN
  round_robin_lb_config:
    slow_start_config:
      slow_start_window: 60s
  # unequal hosts: set load_balancing_weight on each lb_endpoint in the ClusterLoadAssignment
```

**NGINX** (open source):

```nginx
upstream render_svc {
    random two least_conn;                # power of two choices on active connections
    server 10.30.0.11:8080;
    server 10.30.0.38:8080 weight=2;
}
upstream docs_api {
    # default is weighted (smooth) round robin
    server 10.20.1.11:8080;
}
```

**AWS ALB** (target group attribute; doc 14 has the full treatment):

```bash
aws elbv2 modify-target-group-attributes --target-group-arn "$RENDER_TG_ARN" \
  --attributes Key=load_balancing.algorithm.type,Value=least_outstanding_requests
# round_robin | least_outstanding_requests | weighted_random
# slow start (slow_start.duration_seconds) is accepted only with round_robin
```

---

## The balancing failure catalogue

| Class | Scenarios |
|---|---|
| **Algorithm blind to backend state** | `B-01`, `B-08`, `B-04` |
| **Algorithm sees state, acts on it badly** | `B-02`, `B-03`, `B-06`, `B-07` |
| **Eligible is not the same as ready** | `B-05` |

### B-01 · Round robin on heavy-tailed service times

**What you see.** `render-svc` p99 latency well above its 6.5 s p99 render time, rising sharply
from about 80% of capacity, while fleet-average CPU looks comfortable. Per-instance queue depth
varies widely at the same moment: a few instances queueing, many with free slots.

**Mechanism.** Round robin sends each instance the same count regardless of how many slots are
busy, and many independent rotations make arrivals at one instance nearly random. Each instance is
its own 16-server queue: 12% of renders wait at 400/s (Erlang C), 49% at 520/s, with a 2.1 s p99
wait in simulation. Pooled, the fleet would almost never queue.

**Confirm it.** Plot per-instance in-flight or queued renders at 10-second resolution: a wide
spread at constant total load confirms it. On the ALB, check
`load_balancing.algorithm.type` with `aws elbv2 describe-target-group-attributes`; on HAProxy,
`show stat` shows `qcur` (queued) per server. Compare render time (measured by the instance) with
total time (measured by the caller): the difference is queueing.

**Recover.** Switch the pool to least outstanding requests (ALB attribute change takes effect
without restarts; `balance leastconn` on HAProxy with a reload). ⚠️ On the ALB, this disables slow
start for the group — make sure no scale-out is in progress, or accept `B-05` for its duration.

**Prevent.** Least outstanding requests or P2C for any fleet whose slow work holds a slot, plus
outlier ejection to neutralise `B-06`. Costs: loss of ALB slow start, and the black-hole risk you
must now guard against.

### B-02 · Least connections herds onto a newly added empty backend

**What you see.** A newly added or replaced instance spikes to saturation within seconds of
becoming healthy, sometimes fails its health check and is removed, then repeats. For `sync-gw`, a
single instance shows thousands of TLS handshakes per second during a reconnect wave while its
peers show a few hundred.

**Mechanism.** The new backend's count is far below its peers' — 12,727 connections for a
`sync-gw` instance — so it is the unique minimum for every new unit of work until it reaches parity.
During a 2-second reconnect wave that is 6,364 handshakes per second on one machine instead of 193
on each of 33.

**Confirm it.** Per-backend new-session rate (the `rate` column of HAProxy `show stat`)
around the time an instance was added; the new instance's rate should be many times its peers'.

**Recover.** Put the new instance's weight down (HAProxy:
`set server sync_gw/sync-gw-34 weight 10%` on the runtime API) and raise it in steps. ⚠️ Removing
it entirely sends its agents back into the reconnect wave.

**Prevent.** Slow start on every least-connections pool; jittered reconnect at the clients (doc 08,
`C-03`); P2C instead of a full scan where the product supports it. Cost: new capacity takes the
slow-start window to become fully useful.

### B-03 · Many independent balancers running "least" pick the same backend

**What you see.** Least-outstanding balancing behaving little better than round robin in steady
state, and bursts onto one backend after an instance is added, restarted, or readmitted.

**Mechanism.** Each of N balancers sees only its own traffic — 0.64 in flight per `docs-api` pod
per HAProxy node, 0.93 per `render-svc` instance — so steady-state decisions are mostly ties. When
a shared event resets every balancer's view at once, all N make the same choice, and the backend
receives N times the intended share.

**Confirm it.** Count the balancers (HAProxy nodes, ALB nodes from DNS, client-side callers).
Compare per-backend arrivals in the second after a backend joins with the steady-state rate. A
spike of roughly N × deficit confirms it.

**Recover.** Reduce the deficit for the affected backend (lower weight, slow start); there is no
fast fix for the dilution half.

**Prevent.** P2C instead of a full "least" scan, so N balancers rarely sample the same backend;
fewer, larger balancers in front of slot-bound fleets; or backend-side admission control (`503`
when full, with a retry elsewhere). Cost: P2C is slightly worse than a perfect global scan.

### B-04 · Stale weights after an instance-type change

**What you see.** Two groups of identical-looking backends at persistently different utilisation —
for example 46% and 23% — with nothing wrong on either.

**Mechanism.** Weights encoded an old difference in size. After the instance types converged the
weights did not, so half the fleet carries twice the share of the other half.

**Confirm it.** List weights next to instance type: HAProxy `show servers state`, Envoy
`/clusters` admin output (per-host `weight`), or your service-discovery metadata. Utilisation
divided by weight should be flat; if utilisation divided by *slots* is flat instead, the weights
are wrong.

**Recover.** Set the weights to match current capacity through the runtime API or a config push.

**Prevent.** Derive weights from capacity the backend reports, never from hand-maintained numbers;
alert on sustained utilisation spread between backends of the same type.

### B-05 · No slow start, so a cold backend is overwhelmed

**What you see.** Errors and latency spikes from newly started backends during every scale-out or
deploy, concentrated in the first minute of each new backend's life; sometimes new backends fail
health checks and flap.

**Mechanism.** Eligible is not warm. A `docs-api` pod at half its warm capacity for its first
60 seconds receives a full 350 requests per second and queues 81 per second — 810 after 10 s.

**Confirm it.** Error rate and latency per backend, aligned on each backend's start time. A
consistent hump in the first minute confirms it.

**Recover.** Slow deploys down (smaller batches); on HAProxy, lower new servers' weight through the
runtime API until they settle.

**Prevent.** Slow start on the pool, sized to measured warm-up time; a readiness check that reports
ready only after warm-up (doc 07, `H-09`). On the ALB, slow start forces round robin.

### B-06 · Least outstanding requests attracts traffic to a fast-failing backend

**What you see.** One backend's error rate at 100% and its request count far above its peers' —
for `docs-api`, around 27% of a site's traffic on one of 60 pods. Overall error rate far higher than
"one bad pod out of 60" would explain.

**Mechanism.** A backend that fails in 1 ms has almost nothing in flight, so it always looks least
loaded. It takes traffic until its in-flight count matches the others', which by Little's Law
needs 22 times their arrival rate.

**Confirm it.** Per-backend request rate and error rate side by side; the black hole is the backend
with the highest rate *and* the highest error ratio, and its latency is the lowest in the pool.

**Recover.** Remove the backend now: HAProxy `set server docs_api/docs-api-017 state maint`;
Kubernetes, delete the pod; ALB, deregister the target. ⚠️ Do not wait for the health check if it is
shallow — it may be passing (`H-04`).

**Prevent.** Outlier ejection on consecutive errors (doc 07); an error-aware load metric; on AWS,
weighted random with anomaly mitigation. Cost: outlier ejection must be capped (`H-08`) or a shared
failure ejects everyone.

### B-07 · Power of two choices with stale or wrong load information

**What you see.** One backend persistently carrying about twice its peers' load under a
load-report-driven balancer; or, with "pick the least reported", one backend receiving a whole
reporting interval's traffic at once.

**Mechanism.** Every balancer acts on the same stale report. Pure minimum selection sends about
400 renders in one second to one instance; P2C limits the best-looking instance to about 2× its
share. A broken reporter that always reports zero makes that 2× permanent.

**Confirm it.** Compare reported load with measured in-flight requests per backend; a backend whose
report never changes is the giveaway.

**Recover.** Fall back to locally measured in-flight counts (most clients can switch policy by
config), or remove the backend whose reporter is broken.

**Prevent.** Use P2C, never minimum selection, on shared reports; bound report age and ignore
reports older than a few intervals; sanity-check reports against local measurements.

### B-08 · Unequal backend sizes treated equally

**What you see.** In a mixed fleet, the smaller instances queue and run hot while the larger ones
idle; fleet-average utilisation looks low enough to shrink.

**Mechanism.** Equal weights give a 16-slot and a 32-slot instance the same share: 69% versus 35%
busy at 400 renders per second. Least outstanding requests equalises counts, not utilisation, so it
does not fix this until the small instances saturate; the ALB's has no weights at all.

**Confirm it.** Utilisation grouped by instance type.

**Recover.** Set weights proportional to capacity where the balancer supports them; on the ALB,
split the sizes into separate target groups with weighted forwarding, or finish the migration.

**Prevent.** One instance size per pool, or capacity-derived weights; never shrink a mixed fleet on
fleet-average utilisation.

---

## What to take away

1. The goal of a balancing algorithm is to keep the busiest backend's queue short, not to send
   every backend the same number of requests.
2. What decides whether round robin is good enough is not service-time variance in general, but
   whether slow requests hold the backend's scarce resource. `docs-api`'s slow requests wait on I/O
   and round robin is fine; `render-svc`'s slow renders hold slots and round robin wastes about a
   quarter of the fleet near peak.
3. A fleet balanced by round robin behaves like many small separate queues; an algorithm that
   always finds a free slot makes it behave like one large queue. At the same 69% utilisation that
   is the difference between 12% of renders waiting and essentially none.
4. Every "least" algorithm counts only what its own balancer sent. With N balancers each sees 1/N of
   the information, and any event that resets everyone's view at once makes all N choose the same
   backend.
5. Least connections on long-lived connections herds onto an empty backend — a whole reconnect wave
   onto one `sync-gw` instance — so always pair it with slow start.
6. A backend that fails fast looks least loaded. Under least outstanding requests a single broken
   `docs-api` pod takes about 27% of its site's traffic. Pair every load-aware algorithm with
   outlier ejection or an error-aware load metric.
7. Power of two choices gets most of the benefit of looking at load while keeping the randomness
   that stops many balancers herding; it is the right way to consume shared or stale load reports.
8. Weights must track real capacity. Unequal backends with equal weights, or weights left over from
   an old instance type, waste capacity silently until a spike finds the overloaded half.
9. Eligible is not warm. Slow start ramps a new backend's share, and on the ALB it is only available
   with round robin — a real trade-off for slot-bound fleets.

Next: [06-consistent-hashing-affinity-and-stateful-backends.md](06-consistent-hashing-affinity-and-stateful-backends.md),
which covers the case where the algorithm must *not* choose freely, because the same key has to
reach the same backend.
