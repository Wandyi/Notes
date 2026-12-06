# Staff Interview Questions on Load Balancing — Model Answers, Follow-ups, and What Separates the Levels

In a system-design interview the load balancer usually appears as a box labelled "LB" in the first
five minutes, and most candidates never return to it. A staff-level interviewer returns to it on
purpose, because almost every hard property of a distributed system — how fast it notices failure,
what happens to work in flight during a change, whether capacity added now arrives now — passes
through that box. The questions in this doc are the ones that follow.

Each question has four parts:

1. **The question**, as an interviewer would ask it.
2. **A model answer**, in prose, with the arithmetic shown using Larkspur's numbers from
   [doc 01](01-the-running-systems-and-their-numbers.md). In a real interview you would use the
   interviewer's numbers or state your own assumptions; the point of the worked numbers is to show
   that every claim can be turned into a quantity.
3. **Follow-ups a strong answer invites** — the questions an interviewer asks next when the first
   answer is good. Being ready for them is most of the preparation.
4. **What separates a staff answer from a senior one.** A senior answer is correct. A staff answer is
   correct *and* quantifies, names the failure mode of its own recommendation, and says when not to
   use it.

Questions are grouped: fundamentals, algorithms and hashing, health and connections, high
availability and global traffic, AWS ALB and NLB, and two full whiteboard walk-throughs. The doc ends
with the patterns that the best answers share.

The idea that runs through every model answer:

> **A strong answer to a load-balancing question names the unit of work, puts a number on the
> busiest backend rather than the average one, and says what happens to work already in flight when
> anything changes. Answers that do those three things are rarely wrong in a way that matters.**

---

## Part 1 — Fundamentals

### Q1. What does a load balancer actually decide, and what is the real difference between layer 4 and layer 7?

**Model answer.** A load balancer makes two decisions over and over. The first is *eligibility*:
which backends may receive new work right now. It is driven by registration, health checks, passive
error detection and draining, and it runs on a timescale of seconds. The second is *placement*:
which eligible backend gets this unit of work. It is driven by an algorithm — round robin, least
outstanding requests, a hash — and runs in microseconds per decision. When something goes wrong I
first ask which decision is wrong: errors concentrated on particular backends mean eligibility is
wrong; uneven load across working backends means placement is.

The difference between layer 4 and layer 7 is the *unit of work*. A layer-4 balancer places
connections: it picks a backend when it sees a connection start and sends every later packet of that
connection to the same backend, without reading the payload. A layer-7 balancer terminates the
client's connection, reads each request, and places each request independently over its own pool of
connections to backends. That one difference decides almost everything:

- Layer 4 is cheap — doc 04 puts it at about 1.3 µs per request against about 108 µs for layer 7 —
  and content-blind. It balances only as well as connections are short. Larkspur's browser
  connections live about 48 seconds (`250,000 ÷ 5,200 per second`), so that is fine; its Sync
  agents' connections live about four hours, so a backend added at 10:00 gets almost nothing until
  the afternoon.
- Layer 7 can route on path, host or header and balances each request, so one HTTP/2 connection
  carrying thousands of requests is spread across every backend. But it is *two* connections, so
  every timeout, pool and error exists twice and the two sides can disagree — the source of the
  classic unreproducible `502`.

And neither layer rebalances a stream that never ends. A WebSocket or a long gRPC stream is one very
long request to a layer-7 proxy. The fix for both is to give connections a maximum age.

**Follow-ups a strong answer invites.**
- "Then why not always use layer 7?" — cost, the ability to pass TLS through untouched, non-HTTP
  protocols, fixed addresses (on AWS only the NLB has them), and the fact that a layer-7 tier still
  needs something in front of it.
- "What does the layer-4 balancer remember?" — a connection-table entry per flow, which dies with
  the node (`F-03`).

**Staff versus senior.** A senior answer lists features of L4 and L7. A staff answer reduces them to
the unit of work, derives the consequence for long-lived connections with a lifetime calculation,
and frames incident diagnosis around which of the two decisions is wrong.

### Q2. Size the load balancer for Larkspur's API. What numbers do you need, and which one binds?

**Model answer.** I need four separate numbers, because a load balancer has a separate limit on
each: requests per second, concurrent connections, new connections (and therefore TLS handshakes)
per second, and bytes. They are not proportional to each other, so I derive each one:

```
Requests at peak                     37,200 interactive + 22,800 integrations     = 60,000 /s
Bytes                                60,000 × 3.0 KB                               = 180 MB/s ≈ 1.44 Gbit/s
Requests in flight (Little's Law)    60,000 × 0.045 s                              = 2,700
Concurrent connections               measured                                      ≈ 250,000
New connections                      measured                                      ≈ 5,200 /s
Consistency check                    250,000 ÷ 5,200                               ≈ 48 s lifetime — plausible
Full TLS handshakes at 60% resumption 5,200 × 0.40                                = 2,080 /s
```

Bandwidth is not the constraint — 1.44 Gbit/s is a fraction of one network card. Steady-state
handshake CPU is not either: doc 09 puts Larkspur's 87 full handshakes per second per HAProxy node at
under a tenth of a core. What binds is the *failure* case. If one data centre fails, each of the
other site's 12 HAProxy nodes goes from 2,500 to 5,000 requests per second — 167% of its 3,000 rating
— and from 87 to about 225 full handshakes per second during the reconnection surge (doc 11). And if
resumption collapses because ticket keys are not shared, a restart of every node asks for about 2,083
full handshakes per second per node (doc 09). So I size for the failure I have decided to survive, and
I make resumption work across nodes and sites.

On AWS the same numbers become billing dimensions. For `lk-api-alb`:

```
New connections       5,200 ÷ 25                    = 208 LCU
Active connections    250,000 ÷ 3,000               ≈ 83 LCU
Processed bytes       648 GB/h ÷ 1 GB               = 648 LCU   ← billed
Rule evaluations      60,000 × (18 − 10) ÷ 1,000    = 480 LCU
```

Bytes bind for the bill; at 64 rules (Riverbend in the AWS collection) rule evaluations would.

**Follow-ups.**
- "Which measurement are you least sure of?" — the 45 ms mean latency: if it doubles, in-flight
  requests double to 5,400, and every concurrency-sized limit is half what I thought.
- "What does the Little's Law check buy you?" — two independent measurements that imply an absurd
  third number mean one of them is wrong.

**Staff versus senior.** The senior answer gives a request rate. The staff answer separates the four
limits, checks two measurements against each other with Little's Law, and sizes for the failure case
rather than the normal day.

### Q3. Your SDK uses gRPC. Do you put a layer-4 or a layer-7 balancer in front of it?

**Model answer.** Layer 7, or client-side balancing, but not plain layer 4. gRPC runs over HTTP/2, and
an HTTP/2 connection multiplexes many concurrent requests. A gRPC client opens a few connections and
keeps them for hours. A layer-4 balancer places each *connection* once, so each connection's entire
request stream lands on one backend.

Doc 04's worked case: six integration clients, each with one gRPC connection carrying 1,000 requests
per second, behind a layer-4 balancer in front of `docs-api`'s 120 pods. Six pods receive
1,000 requests per second each — almost three times their 350 rating and almost twice their
538-per-second ceiling — while 114 pods carry none of that traffic, and adding pods changes nothing because no new connections are being opened. Through a
layer-7 proxy, those 6,000 requests per second are spread over all 120 pods, 50 each.

Inside the cluster the same problem appears with Kubernetes Services: kube-proxy balances
connections, once, at random. Doc 12 scales `search-svc` from 40 to 60 pods while callers hold
long-lived gRPC connections; the 40 original pods end at about 233 requests per second — 117% of
their 200 rating — while the new 20 carry only about 133, none of it from the pinned connections, and
the autoscaler is satisfied because the average is on target. The fixes are per-request balancing (a layer-7 proxy or a
mesh sidecar), client-side `round_robin` over a headless Service (not the default `pick_first`), and
a server-side maximum connection age so clients periodically reconnect and re-resolve.

**Follow-ups.**
- "Why not just lower the connection count?" — fewer connections makes connection-level balancing
  *more* uneven, not less.
- "What does `MAX_CONNECTION_AGE` cost?" — reconnects and handshakes; with a grace period, no failed
  requests.

**Staff versus senior.** A senior engineer knows gRPC "needs L7". A staff engineer derives the
per-pod overload, explains why scaling out does nothing, notices that the autoscaler's average hides
it, and names the client-side alternative and its re-resolution problem.

---

## Part 2 — Algorithms and hashing

### Q4. Round robin or least outstanding requests — for `docs-api`, and for `render-svc`?

**Model answer.** It depends on whether slow requests hold the backend's scarce resource, not on
service-time variance in the abstract.

`docs-api` has a 22 ms mean and 180 ms p99, and its slow requests wait on I/O, not on a fixed set of
workers. At 350 requests per second per pod, about `350 × 0.022 ≈ 7.7` requests are in flight per pod.
With so few in flight and no hard slot limit, round robin and least-outstanding behave almost
identically; round robin is fine and is compatible with slow start on an ALB.

`render-svc` is different: each instance has 16 slots, the mean render is 1.5 s, the p99 is 6.5 s,
and a render holds a slot for its whole duration. Round robin sends every instance the same *count*
regardless of how many slots are busy, so instances that draw a run of 400-page contracts queue while
others have free slots. Each instance behaves like a separate 16-server queue; doc 05's Erlang C
arithmetic gives 12% of renders waiting at 400 per second and 49% at 520 per second. Least
outstanding requests sends each render to an instance with a free slot, which makes the fleet behave
like one large queue, and at the same utilisation almost nothing waits. That is why
`lk-render-int-alb` uses least outstanding requests.

Least outstanding requests has a failure mode of its own: a backend that fails fast has the fewest
requests outstanding and attracts more traffic — doc 05 shows one broken `docs-api` pod taking about
27% of its site's traffic. So pair it with outlier ejection or an error-aware weight. And on an ALB
it cannot be combined with slow start.

**Follow-ups.**
- "What about power of two choices?" — near-least-loaded quality with the randomness that stops many
  balancers herding (Q5).
- "What if the instances are different sizes?" — weights must track capacity (`B-08`).

**Staff versus senior.** The senior answer says "least connections for long requests". The staff
answer identifies the scarce resource, quantifies queueing with a model, chooses per fleet, and names
the fast-failure black hole with its mitigation.

### Q5. Why does least-connections send everything to a new backend, and why do many balancers make it worse?

**Model answer.** Least connections picks the backend with the fewest open connections. A backend
that has just been added has zero, so every new connection goes to it until it catches up — it
*herds* (`B-02`). For short HTTP requests that means a cold backend receives a burst before its caches
and JIT are warm. For long-lived connections the herding is actually what you want, as long as the
rate is survivable: after a `sync-gw` scale-out from 27 to 33, least connections would send all 29.2
new connections per second to the six new instances — 4.86 per second each — and bring the old ones
to target in about 48 minutes instead of about six hours (doc 08). Slow start bounds the burst.

The many-balancer problem (`B-03`) is that each balancer counts only what *it* sent. With 24 HAProxy
nodes each seeing a twenty-fourth of the traffic, and any event that resets every balancer's view at
once — a config reload, a new backend appearing everywhere at the same moment — all 24 independently
conclude the same backend is least loaded and send to it together. Power of two choices fixes most of
this: pick two backends at random and send to the less loaded. The random draw means 24 balancers do
not all pick the same pair, and comparing two still avoids the worst backends. It is also the right
way to consume shared or stale load information (`B-07`).

**Follow-ups.**
- "Does an NLB offer least connections?" — no; it hashes flows, so on AWS the long-lived-connection
  fix is maximum connection age (Q21).
- "How long should slow start be?" — the time it takes a new backend's latency to flatten, measured.

**Staff versus senior.** A senior answer knows herding exists. A staff answer turns it into a rate,
notes that herding is desirable for long-lived connections, and explains why independent balancers
need randomness.

### Q6. You add a 13th node to a 12-node cache. What happens to the service behind it?

**Model answer.** It depends on how keys are mapped to nodes, and in both cases the answer is about the
service *behind* the cache, because a cache in front of a slower service is part of that service's
capacity.

With modulo hashing, a key stays on its node only if `hash mod 13` equals `hash mod 12`, which is
true for one key in thirteen:

```
Keys that move                      12/13                      ≈ 92.3%
Hit ratio right after               0.94 × 0.077               ≈ 7.2%
Misses → render-svc                 6,000 × 0.928              ≈ 5,570 /s
render-svc maximum                  576 /s                     → 9.7× overload
```

With consistent hashing, only about one key in thirteen moves:

```
Hit ratio right after               0.94 × 0.923               ≈ 86.8%
Misses → render-svc                 6,000 × 0.132              ≈ 792 /s   → 1.4× overload
```

The second number is the surprise: consistent hashing is the right answer and still overloads
`render-svc` if you add the node at peak, because the miss rate more than doubles from 360 to 792 per
second. The operational answer is to change membership at the trough — at 7,500 requests per second
lookups are an eighth of peak and the same change sends about 99 misses per second — or to warm the
new node before it takes ownership. And use 100–200 virtual nodes per physical node; with one point
each, the busiest of 12 owns about three times its share (doc 06).

**Follow-ups.**
- "What about a node *failing*?" — modulo moves 91.7% of keys; consistent hashing moves the failed
  node's share.
- "Does consistent hashing fix a hot key?" — no hashing scheme splits one key (`K-04`); coalesce
  misses or replicate it.
- "Rendezvous or Maglev?" — both balance without virtual nodes; Maglev trades a little extra movement
  for constant-time lookup.

**Staff versus senior.** The senior answer says "use consistent hashing". The staff answer computes
the effect on the downstream service for both schemes, says consistent hashing still overloads at
peak, and turns that into a timing rule. `CS-1` in [doc 18](18-case-studies.md) is the incident.

### Q7. A large customer sends 6,000 requests per second. Should you use sticky sessions or source-IP hashing?

**Model answer.** Neither, unless a backend holds state the customer needs, and even then not keyed on
something that concentrates the customer. Halvorsen sends 6,000 requests per second from three NAT
addresses. With source-IP hashing toward `dc-east`'s 60 `docs-api` pods, three addresses can occupy
at most three pods:

```
Per address                         6,000 ÷ 3                  = 2,000 req/s
A pod owning one address            2,000 + its other share    ≈ 2,250 req/s
Against its rating                  2,250 ÷ 350                ≈ 6.4×
```

And the other pods never see Halvorsen at all, however idle they are (`K-05`). A sticky cookie is
worse for an integration: one worker pool with one cookie jar sends all 6,000 requests per second to
one pod (doc 06). Stickiness also pins users to backends that are draining or failed, and stops a
scale-out from relieving hot backends (`K-06`, `A-06`).

So I remove the state from the backend — sessions in a shared store, tokens verifiable anywhere — and
balance per request. If affinity is genuinely needed, I hash on a key with many distinct values (a
document ID, a user ID) with consistent hashing and bounded loads, so no single client can occupy a
backend.

**Follow-ups.**
- "What about rate-limiting that customer?" — key limits on the API credential, not the IP address,
  or the limit will hit three NAT addresses that carry 10% of traffic.

**Staff versus senior.** The staff answer quantifies the concentration, distinguishes the cookie and IP
variants, and pushes back on the premise by removing state rather than tuning affinity.

---

## Part 3 — Health and connections

### Q8. A backend dies. How long does it keep receiving traffic, and how many requests fail?

**Model answer.** Two different detectors, two different answers, and the number to give is in
requests, not seconds.

Active health checks remove a backend after `threshold × interval`, plus a probe timeout. For one
`docs-api` pod at 350 requests per second:

```
ALB defaults          2 failures × 30 s = up to 60 s      350 × 60  = 21,000 failed requests
Larkspur tuned        2 failures × 10 s = up to 20 s      350 × 20  =  7,000 failed requests
```

Halving the interval saves 3,500 requests. Passive detection — ejecting a backend after a run of real
request errors — does far better: HAProxy's `observe layer7` with an error limit of 10 removes a dead
pod in about 30 ms at 350 requests per second for one detector. But each balancer detects separately,
so across 12 HAProxy nodes it costs about 120 failed requests (doc 07). Passive detection cannot see
an idle backend and cannot readmit one, so the design is passive for removal, active for admission.
Neither ALB nor NLB has passive outlier detection (doc 13), so behind an ALB the tuned 7,000 is what
you get — or Automatic Target Weights with `weighted_random`, which softens gray failures but is not
ejection.

**Follow-ups.**
- "Why not a 1-second interval?" — health-check load is `nodes ÷ interval` per backend; cheap for a
  shallow check, real for a deep one and for meshes where every client probes every backend (`M-08`).
- "How long to admit a new backend?" — 3 × 10 s = 30 s tuned, 150 s at ALB defaults.

**Staff versus senior.** The staff answer gives the damage in requests, derives what each change saves,
knows the per-detector multiplication for passive detection, and knows which managed balancers lack it.

### Q9. What should a health check check? What happens when every backend fails it?

**Model answer.** A health check should fail only for a problem that removing *this one backend* would
fix. Process up, local caches loaded, not shutting down, worker pool not wedged — yes. A database, a
cache, another service — no, because those are shared, and a check on a shared dependency fails every
backend at once (`H-01`). Dependency status belongs in metrics and alerts.

When everything fails, load balancers differ. HAProxy fails closed — `503` for everyone unless a backup
server exists (`H-07`). Envoy enters panic mode below a healthy percentage (50% by default) and sends
to all hosts. An ALB fails open, but only at zero healthy targets by default, which produces the worst
recovery: the first target readmitted becomes the only healthy one and receives all 42,000 requests
per second — 120 times its rating — and is crushed and removed, over and over (`H-02`, `CS-3`). So
fail-open must be a percentage: on the ALB,
`target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage`.

Where to set the percentage is a derivation, not a taste (doc 07). It must sit above the fraction below
which survivors saturate — the fleet's utilisation, 65% for `docs-api` — and below the healthy fraction
after the largest real failure, two of three zones, about 67%. For `docs-api` that window is two points
wide, which tells you the fleet cannot both survive a zone loss and resist a spiral at a 65% target.
At a 55% target the window opens, at the cost of `42,000 ÷ 296 ≈ 142` pods instead of 120.

**Follow-ups.**
- "Then how do you catch a pod whose own database connection is broken?" — passive detection on real
  errors.
- "Liveness versus readiness?" — a liveness probe that checks a dependency *restarts* every pod during
  that dependency's outage.

**Staff versus senior.** A senior answer says "shallow checks". A staff answer explains the fail-open
behaviours per product, derives the panic threshold window from utilisation and failure domains, and
notices when the window is empty.

### Q10. About one request in 20,000 gets a `502` from the load balancer. The application logs show nothing. What is happening?

**Model answer.** My first hypothesis is the keep-alive race (`C-01`), and I would check its signature
before anything else. The load balancer pools connections to backends. If a backend closes an idle
pooled connection — Node.js does so after 5 seconds by default — while the load balancer still
considers it reusable (an ALB keeps idle connections for 60 seconds), a request written in the instant
after the backend's `FIN` meets a reset, and the load balancer generates a `502`. The backend logs
nothing because, from its side, no request arrived.

The signature has three parts. It is load-balancer-generated (`HTTPCode_ELB_502_Count` rises while
`HTTPCode_Target_5XX_Count` stays flat; target status `-` in the access log; HAProxy termination state
`SH`). It is spread thinly across all backends, not concentrated on one. And it is *worst at low
traffic*: doc 08 derives the per-request probability as `r · w · e^(−r·T)`, maximal when a connection
is used about once per keep-alive period, giving an upper bound of about `0.001 ÷ (2.718 × 5) ≈ 7.4 × 10⁻⁵`
— 0.7 per 10,000. At peak, pooled connections never idle for 5 seconds; at night they do constantly. It
also never reproduces in a load test, because load tests run hot.

The fix is one line: make the backend's keep-alive longer than the load balancer's idle timeout (65 s
behind a 60 s ALB), so the side that opened the connection always closes it. Not the reverse — lowering
the ALB's idle timeout below 5 s closes every idle browser connection and multiplies handshakes.

**Follow-ups.**
- "Why didn't you see it before the migration?" — HAProxy used one connection per request; nothing was
  reused (`CS-2`).
- "Generalise it." — on every hop, the accepting side's idle timeout exceeds the opening side's.

**Staff versus senior.** The senior answer knows the fix. The staff answer predicts the time-of-day shape
from a model, explains why load tests cannot find it, and states the general rule for every hop.

### Q11. How do you make a deploy behind a load balancer produce zero errors?

**Model answer.** A removal is three steps that must happen in order — the load balancer stops sending
new work, in-flight work finishes, the process exits — and the process cannot see when the first has
finished. So the process must keep serving until the load balancer has stopped sending to it.

The sequence: mark not-ready (fail readiness, deregister); keep serving for longer than deregistration
takes to propagate; stop accepting; finish in-flight requests; close idle keep-alive connections;
exit. In Kubernetes the "keep serving" step is a preStop sleep — 15 seconds for `docs-api` — and the
termination grace period must fit the sleep plus the drain. The drain time is set by the longest
request you will not cut off, and requests in flight are length-biased: for `render-svc` the slowest 1%
of renders are about 8% of those in progress, so `render-svc`'s deregistration delay is 60 seconds
against `docs-api`'s 15.

The cost of getting the first step wrong is large and invisible: doc 08 puts a 5-second propagation gap
at `350 × 5 = 1,750` failed requests per `docs-api` pod, 210,000 per full rollout — about 0.4% of
requests during a 20-minute rollout at peak. HAProxy hid this in the data centres by retrying refused
connections on another server; an ALB does not retry, so the migration exposed it (`C-05`). Then slow
start or a warm-up gate on admission, so a new pod is not handed a full share cold.

**Follow-ups.**
- "What if one endpoint takes five minutes?" — take it off the synchronous path (`202 Accepted` and
  polling) rather than lengthening every drain.
- "Long-lived connections?" — deregistration does not end them; the service must drain itself
  (Q21).

**Staff versus senior.** The staff answer gives the ordering as inequalities with numbers, explains why
the drain is set by the longest request, and quantifies the cost of the race per rollout.

### Q12. Where should retries live?

**Model answer.** At one layer, for idempotent operations, under a budget. Each layer that retries
independently multiplies attempts: three layers of three attempts is `3 × 3 × 3 = 27` attempts per user
action in the worst case (`C-07`). During an overload, that turns a slight slowdown into a metastable
failure: doc 16's `auth-svc` example has an eight-second blip leave it at about twice its ~6,150 per
second capacity from retries alone, after the blip has ended (`O-06`).

At the load balancer specifically, retry only what provably never reached a backend — a refused or
failed connection. A retry after a response timeout of a `POST` performs the action twice (`P-06`).
Give every retrying client a budget: retries limited to 10% of requests caps the worst case at 1.1× per
layer. Add exponential backoff with full jitter, and shed overload with responses callers do not retry
(`429` or `503` with `Retry-After`).

**Follow-ups.**
- "Envoy's default `max_retries` circuit breaker is 3 per cluster — is that a problem?" — at high
  request rates it silently disables retries; use a retry budget instead.
- "How do you recover once a retry storm is under way?" — force offered load below capacity; scaling
  alone rarely works.

**Staff versus senior.** The staff answer quantifies amplification, connects it to metastability, and
distinguishes connection-failure retries from response retries.

### Q13. You are paged: error rate 4%. Walk me through your first ten minutes.

**Model answer.** I establish two facts before changing anything: who generated the errors, and how they
are spread.

*Who:* load-balancer-generated or backend-generated? HAProxy termination states, Envoy response flags,
or the ALB's `elb_status_code` against `target_status_code` tell me. If the load balancer generated
them, the code points at a phase — `503` nothing eligible, `502` the backend reset or closed, `504`
timeout, connection refused or reset at the edge means the load balancer itself is short of something.

*Spread:* break the error rate down per backend, per load-balancer node, per zone, as rates. One of 12
HAProxy nodes failing 30% of its requests reads as 1.25% globally and 30% on that node; a global number
hides the obvious fix (`O-02`).

Then two more questions: if every load-balancer node is failing, is it connection-level or
request-level? If every backend is failing, what changed in the last hour — a deploy, a config push, a
scale event, a cache membership change?

And I avoid the actions that act on the whole fleet at once: restarting everything (cold caches,
reconnect storms), removing health checks, raising every timeout, ejecting many backends (`O-08`).

**Follow-ups.**
- "The backend team says their dashboards are clean." — that is evidence the load balancer generated
  the errors (`O-07`).
- "What would you put on the default dashboard?" — per-node and per-zone error rates, both error
  families, and time spent in queue versus server.

**Staff versus senior.** The staff answer has an order of questions, each cheap and each halving the
space, and names the recovery moves to avoid.

---

## Part 4 — High availability and global traffic

### Q14. How do you make the load balancer itself highly available, and what happens to connections when one load-balancer node dies?

**Model answer.** The load balancer must itself be load-balanced, and the mechanism decides both how
long a dead node receives traffic and how many connections die.

An *active-passive pair* shares a floating address via VRRP; with default timers it fails over in about
3.6 seconds and drops every connection the active node held (doc 10). It wastes half the hardware and
has its own failures: split brain, and routers that ignore gratuitous ARP.

*Active-active with ECMP* has the routers treat several load-balancer nodes as equal-cost next hops,
learned over BGP. Capacity is additive. Detection time matters: a default 90-second BGP hold time at
Larkspur's peak loses `30,000 × 1/4 × 90 = 675,000` requests per site, while BFD at 300 ms × 3 loses
about 6,750. And the router's hashing matters: plain `hash mod N` moves 75% of flows when four next hops
become three — 93,750 of a site's 125,000 — while resilient hashing moves only the dead node's 31,250.

Whether moved flows *survive* depends on the layer-4 tier. If each layer-4 node chooses a layer-7 node
independently, a moved flow lands on the wrong one about 11 times in 12 and is reset. If every node uses
the same consistent hash (Maglev-style) over the same layer-7 list, any node computes the same answer
and the flow continues. Connection-table sharing covers flows placed before the layer-7 list last
changed. `CS-6` in [doc 18](18-case-studies.md) is a reboot that reset about 31,000 connections because
one site's layer-4 tier still chose independently.

Two tiers exist because layer-7 nodes terminate TCP: a flow that moves to a different HAProxy node is
always broken, so you put a layer-4 tier in front that gives the routers a stable set of next hops and
keeps flows on their layer-7 node as that tier scales.

**Follow-ups.**
- "A node's BGP session is up but it is not forwarding." — announce the VIP only while a check through
  the real data path passes (`R-06`).
- "Size the tier." — for N−1 including nodes out for maintenance; check the dead node's load spreads
  evenly.

**Staff versus senior.** A senior answer draws two load balancers. A staff answer quantifies detection
in lost requests, distinguishes "flows stay on their node" (resilient hashing) from "flows survive
moving" (consistent hashing), and explains why the two-tier design exists.

### Q15. Design failover between two active-active data centres. How long does it take, and what breaks?

**Model answer.** With DNS-based global load balancing, the plan is detection plus TTL: Larkspur's GSLB
probes every 10 seconds and needs 3 failures, then answers with a 30-second TTL, so a plan says about a
minute. The measured answer is a curve with a long tail. Doc 11's drill: 45% of the failed site's
traffic still arriving after 60 s, 5% after four minutes, 2% after thirty, because of resolvers with
minimum-TTL overrides, pooled connections, and runtimes that cache DNS forever.

```
Failed requests, first 30 minutes            ≈ 3.76 million
  the tail alone, 4 to 30 minutes             ≈ 1.33 million
What the plan assumed for the whole failover  ≈ 1.35 million
```

Lowering the TTL does almost nothing for the tail. A fixed address in front of clients you do not
control — anycast or a global proxy — does, and so does a maximum connection age that forces pooled
clients to re-resolve.

The second thing that breaks is the survivor. Each Larkspur site was provisioned for 36,000 requests per
second, 60% of peak; failover offers 60,000, a 1.67× overload, with each HAProxy node at 5,000 requests
per second and about 225 full handshakes per second during the surge. Without shedding, one site's
failure becomes two (`G-02`). The cheapest survivable design is not 100% per site: size each site for
the load you cannot defer — 37,200 interactive requests per second — and defer integrations with `429`
and `Retry-After`. Then check that the failover control plane is not inside the failed site (`G-07`),
and fail back in weighted steps from about 4%, because the cold site's cache would otherwise send
`render-svc` 10.4 times its capacity (`G-06`).

**Follow-ups.**
- "What about Sync's long-lived connections?" — they stay at the survivor until they reconnect, about
  four hours; let them drift back rather than forcing a storm.
- "How do you know the failover worked?" — measure where clients arrive, not where DNS points
  (`CS-8`).

**Staff versus senior.** The staff answer replaces "TTL 30 seconds" with a measured curve and its
cost in requests, sizes the survivor deliberately, and finds the control-plane dependency.

---

## Part 5 — AWS Application and Network Load Balancers

### Q16. Which AWS load balancer for each of Larkspur's front doors, and why?

**Model answer.** Three questions decide it: does anything need to read HTTP, does anything need fixed
addresses, should an appliance see the traffic (doc 13).

- `api.larkspur.example` needs path routing to four services, HTTP/2 and gRPC, and per-request
  balancing. That is an ALB, `lk-api-alb`. Its addresses change as it scales, which is fine for
  browsers and SDKs that resolve DNS.
- `sync.larkspur.example` carries a custom framed protocol over TLS, connections last hours, and many
  of the 9,000 customers allowlist Larkspur's IP addresses in corporate firewalls. Fixed addresses
  rule out the ALB; only the NLB offers one static (Elastic) IP per zone. That is `lk-sync-nlb`.
- `render-svc` is internal and its heavy-tailed renders need least outstanding requests, which only the
  ALB offers. That is `lk-render-int-alb`.

On cost, compute every dimension. `lk-sync-nlb` costs the same 227 NLCU whether TLS terminates on the
NLB or on `sync-gw`, because bytes dominate either way, even though a TLS listener multiplies the
active-connection dimension by 33. So the TLS decision is made on certificates, client identity, idle
timeout and access logs, not price.

**Follow-ups.**
- "Partners want static IPs for the HTTP API too." — an NLB in front of the ALB, about $1,250 a month
  more for Larkspur (doc 15), or Global Accelerator.
- "Why not one ALB for everything?" — fixed addresses, and a TLS listener's 350-second idle timeout
  versus Sync's needs.

**Staff versus senior.** The staff answer derives the choice from requirements rather than features,
and checks the cost assumption with the billing dimensions.

### Q17. Your NLB puts 46% of connections in one zone. Do you turn cross-zone load balancing on?

**Model answer.** First, why it happens: with cross-zone off (the NLB default), each zone's NLB node
sends only to targets in its own zone, so each zone's share is set by which address clients chose — and
corporate resolvers cache one answer for a whole building while many clients try the first address.
With 11 `sync-gw` instances per zone:

```
use1-az1 per instance, normally        420,000 × 0.46 ÷ 11         ≈ 17,564   (88% of 20,000)
After losing another zone              over 23,000                  — above the ceiling (doc 15)
With cross-zone on, after losing a zone 420,000 ÷ 22               ≈ 19,091
```

Cross-zone on restores the designed sizing, at a price: two of every three bytes cross a zone boundary,
about $2,210 a month in inter-AZ charges, more than twice the NLB's own $1,010. The alternatives are
sizing each zone for its skew (36 instances instead of 33, and only as good as the skew staying put) or
removing the skew at the source — the agent shuffles the three resolved addresses. Larkspur did all
three in sequence: cross-zone on immediately, shuffling in the next agent release, revisit cross-zone
once the skew is near a third each.

**Follow-ups.**
- "Does turning it on move existing connections?" — no; only new flows. Existing ones stay until they
  reconnect (`N-02`).
- "Is it charged the same way on an ALB?" — no; an NLB's cross-zone traffic is charged, an ALB's is not.

**Staff versus senior.** The staff answer explains the cause, computes the zone-loss case rather than
the normal one, prices the fix, and offers a fix at the source.

### Q18. An ALB is returning `5xx`. How do you know who generated them, and what each one means?

**Model answer.** CloudWatch splits them: `HTTPCode_Target_5XX_Count` is what targets returned,
`HTTPCode_ELB_5XX_Count` is what the ALB generated. The access log has both `elb_status_code` and
`target_status_code`, with `-` when the target never answered. The ALB-generated codes each point at a
phase (doc 14):

- `503` — the matched target group has **no registered targets**. Not "all unhealthy": all-unhealthy
  fails open (`A-02`).
- `502` — the target reset or closed with a request outstanding, sent a malformed response, failed the
  TLS handshake on re-encryption, or was still working when its deregistration delay expired. Spread
  thinly across targets and worse at night: the keep-alive race (`A-01`).
- `504` — the ALB could not connect within 10 seconds, or the target sent nothing within the idle
  timeout (`A-03`).
- `460` — the client gave up first. It counts as a `4xx`, which nobody pages on, so a slow service can
  hide inside "client errors" for weeks (`A-10`).

The trap is that `502` and `504` are *generated* by the ALB but usually *caused* by the target, and they
never appear in the target's metrics (`O-07`). So the service's SLO must be measured at the ALB,
counting both families.

**Follow-ups.**
- "How do you tell a crashing target from the race?" — concentration: one target versus all of them.

**Staff versus senior.** The staff answer knows the 503 trap, the 460 trap, and turns the attribution
problem into an SLO decision.

### Q19. You are migrating from HAProxy to ALB and NLB. What do you lose, and what bites you?

**Model answer.** Doc 13's list: retries, fine-grained timeouts, per-backend queues and connection
limits, hashing on arbitrary keys, direct server return, passive outlier detection, and visibility of the
load balancer's nodes. Each loss either needs a new home or was hiding a behaviour.

Two hidden behaviours bit Larkspur. `option httpclose` meant no connection to a backend was ever reused,
so `docs-api`'s 5-second Node.js keep-alive never mattered — until the ALB pooled connections and
produced the nightly `502` race (`CS-2`). And HAProxy's retry-on-refused-connection hid shutdown ordering
on every deploy; without it, 210,000 failed requests per `docs-api` rollout appeared (`C-05`). Passive
detection disappears too: one dead pod costs about 7,000 failed requests behind the tuned ALB instead of
about 120 behind HAProxy.

And the cutover is itself a step. An ALB scales over minutes, so moving 60,000 requests per second in one
DNS change would ask a fresh `lk-api-alb` to reach 648 LCU in about one TTL (`E-02`). Larkspur ramped with
weighted DNS — 1%, 5%, 25%, 50%, 100% over days — and reserved 700 LCU for the cutover week, about $941.

**Follow-ups.**
- "Where do retries and outlier detection go?" — into a mesh or client library, or accepted as a loss with
  a tighter health check.
- "What about the Sync agents' allowlisted addresses?" — new Elastic IPs are a firewall change at 9,000
  customers; announce months ahead and choose zones once.

**Staff versus senior.** The staff answer inventories what the old load balancer was silently doing,
expects the hidden behaviours to surface, and treats the cutover as a traffic step.

### Q20. What does `lk-api-alb` cost, and if you had to reduce it, what would you change?

**Model answer.** An ALB charges per hour plus per LCU-hour, and an LCU is whichever of four dimensions
is largest each hour: 25 new connections per second, 3,000 active connections, 1 GB processed per hour,
or 1,000 rule evaluations per second with the first 10 rules free. At peak:

```
New connections      208 LCU     Active connections    83 LCU
Processed bytes      648 LCU ←   Rule evaluations     480 LCU
Monthly, from the 26,000 req/s average:  ≈ 281 LCU × 730 h × $0.008 + $16  ≈ $1,657
```

Bytes bind, so the only change that reduces the bill is fewer bytes through the ALB — which Larkspur
already does by sending uploads and downloads directly to object storage with pre-signed URLs; that is
why the mean request is only 3 KB. Consolidating rules would not change the bill until rule evaluations
exceed bytes. At Riverbend, with 64 rules, the opposite holds: rule evaluations bind at 972 LCU, and rule
consolidation is the lever. The answer to "how do I reduce it" is always "compute all four, then reduce
the one you pay for".

**Follow-ups.**
- "When would Larkspur cross over to rule-bound?" — when `rules − 10` grows enough that rule evaluations
  exceed processed bytes (doc 14's `A-08`).

**Staff versus senior.** The staff answer computes every dimension before proposing a change and
notices which dimension is being paid for.

---

## Part 6 — Whiteboard walk-throughs

The two questions below are open design questions. A strong answer moves through the same steps each
time: clarify the requirements and put numbers on them; choose the unit of work; choose the balancer
and the algorithm; size for failure; then walk through every change — add, remove, fail, deploy — and
say what happens to work in flight. The text below follows that order and shows what to write on the
board.

### Q21. Whiteboard: design the load balancing for Larkspur Sync's 420,000 persistent connections

#### Step 1 — requirements, with numbers

Write these on the board first, and ask about anything you do not know:

```
Agents connected at peak                  420,000, one TLS connection each
Mean connection lifetime                  ≈ 4 hours  →  new connections 420,000 ÷ 14,400 s ≈ 29 /s
Heartbeats                                every 30 s →  420,000 ÷ 30 ≈ 14,000 /s
Bytes                                     ≈ 150 B/s per agent → 63 MB/s
Clients                                   corporate networks, many allowlisting our IPs
Backend                                   sync-gw, rated 20,000 connections per instance
Dependency on every new connection        auth-svc token check, capacity ≈ 6,150 /s
Availability goal                         survive losing one of three zones at peak
```

The shape is the opposite of the HTTP API: very few new connections, enormous concurrency, tiny bytes.
That tells you where the design effort goes — not throughput, but *connection lifetime*.

#### Step 2 — unit of work and balancer

The protocol is a custom framed protocol over TLS, so there are no requests for a layer-7 balancer to
see; the unit of work is the connection. A layer-4 balancer suffices. Customers allowlist addresses, so
the front door needs fixed IPs: on AWS that forces an NLB with one Elastic IP per zone; in a data centre
it is the existing ECMP-plus-L4 tier.

TLS termination: on the NLB (TLS listener) or on `sync-gw` (TCP listener). The bill is the same 227 NLCU
either way. Decide on other grounds: a TLS listener's idle timeout is fixed at 350 seconds, which the
30-second heartbeat comfortably beats; terminating on `sync-gw` keeps the client certificate visible if
`sync-gw` ever needs client identity.

```mermaid
flowchart LR
    A["420,000 agents"] -->|"sync.larkspur.example\n3 Elastic IPs"| N["lk-sync-nlb\nflow hash, cross-zone on"]
    N --> Z1["sync-gw x 11\nuse1-az1"]
    N --> Z2["sync-gw x 11\nuse1-az2"]
    N --> Z4["sync-gw x 11\nuse1-az4"]
    Z1 & Z2 & Z4 -->|"token check\nonly on reconnect"| AU["auth-svc\n~6,150 /s capacity"]
```

#### Step 3 — size for the failure

```
Instances needed at 20,000 each           420,000 ÷ 20,000             = 21
After losing 1 of 3 zones, 2 zones hold 21  ⌈21 ÷ 2⌉ per zone          = 11 per zone
Total                                     3 × 11                       = 33
Normal per instance                       420,000 ÷ 33                 ≈ 12,727
```

Then attack your own sizing: it assumes an even spread. The pilot measured 46% / 31% / 23% across zones.
With cross-zone off, `use1-az1` runs at 17,564 per instance normally and over 23,000 after another zone
fails. So: cross-zone on (about $2,210 a month), plus address shuffling in the agent to remove the skew
at its source. With cross-zone on, losing a zone leaves `420,000 ÷ 22 ≈ 19,091` per instance — under
the rating.

#### Step 4 — what happens on every change

This is where the interview is won. Walk each event:

**Scale-out.** The NLB places only new connections — 29 per second fleet-wide. After going from 27 to
33 instances, old instances relax toward the target as `e^(−t/4h)`: half the excess gone in 2.8 hours,
within 5% after about 6 hours. The fix is a **maximum connection age with jitter**, 6 hours ± 20%:
every connection ends gracefully within 7.2 hours and reconnects through the balancer. Cost:

```
Upper bound on forced reconnects          420,000 ÷ 21,600 s           ≈ 19.4 /s   (+0.5% on auth-svc)
```

The jitter is not optional; without it, connections opened together expire together.

**Instance loss.** 12,727 agents reconnect at once. Without jitter, about 6,364 token checks per second
hit `auth-svc` on top of its 4,029 — 169% of capacity. With 0–30 s uniform jitter, about 424 per second.
Jitter is a capacity decision, sized for the worst event: a fleet-wide disconnect of 420,000 needs about
seven minutes of spread to keep the extra load near 1,000 per second. Better still, a locally verifiable
session token so reconnects do not touch `auth-svc` at all.

**Deploy.** NLB deregistration does not close existing connections: after a 300-second delay about
12,465 of an instance's 12,727 connections are still open (doc 15). So `sync-gw` drains itself: on
shutdown it tells its agents to reconnect, spread over ten minutes, and only then exits. Doc 15's
arithmetic:

```
Self-drain over 600 s                     12,727 ÷ 600 s               ≈ 21 reconnects/s
Deregistration delay                      660 s (drain plus margin), connection termination on
One instance per zone at a time           3 × 21                       ≈ 64 /s at auth-svc
Waves, and duration                       33 ÷ 3 = 11 waves × 11 min   ≈ 2 hours
```

Two hours is slow for a deploy, and it is the honest cost of four-hour connections; the alternative is
33 separate reconnect storms.

**Idle connections.** The NLB forgets a silent flow after 350 seconds, and so do customers' NATs and
firewalls on their own timers. The 30-second heartbeat must stay below half of the shortest idle timeout
on the path — a client release that stretches it to 5 minutes is `C-09`.

#### Step 5 — what you would watch

Per-instance connection count against instance age (imbalance), per-zone active flows (skew), reconnect
rate at one-second resolution against `auth-svc` request rate (storms), and connection-lifetime
distribution per client version and customer network (idle-timeout kills). The NLB's fleet totals will
look fine during every one of these failures.

#### What separates a staff answer here

A senior answer stops at Step 3 with "NLB, 33 instances, cross-zone on". A staff answer spends most of
its time in Step 4, derives the rebalancing time, the reconnect-storm rate and the drain time, and
recognises that the dangerous component is `auth-svc`, which is not on the diagram's main path.

### Q22. Whiteboard: design a layer-4 load-balancing tier for a data centre

#### Step 1 — requirements, with numbers

Use one Larkspur site:

```
Requests                                  30,000 /s
Concurrent client connections             125,000
New connections                           2,600 /s
Layer-7 tier behind it                    12 HAProxy nodes, each rated 3,000 req/s at 70% CPU
Inbound bytes                             30,000 × 0.8 KB = 24 MB/s   (responses bypass L4, below)
Goals                                     no single point of failure; a node change must not reset
                                          connections it does not have to; layer-7 tier can scale
```

#### Step 2 — the shape: routers, an L4 tier, an L7 tier

Clarify why there are two tiers before drawing them: layer-7 nodes terminate TCP, so any flow that moves
to a different HAProxy node is broken. If the routers spread flows straight across the 12 HAProxy nodes,
every change to that set remaps flows at the router. A layer-4 tier in the middle gives the routers a
small, stable set of next hops and keeps each flow on its HAProxy node while the HAProxy set changes.

```mermaid
flowchart LR
    C["Clients"] --> R1["Edge router 1"]
    C --> R2["Edge router 2"]
    R1 & R2 -->|"ECMP, resilient hashing\nBGP plus BFD"| L["4 L4 nodes\nMaglev hash over\nthe HAProxy list"]
    L -->|"encapsulated"| H["12 HAProxy nodes\nVIP on loopback"]
    H -.->|"direct server return"| C
```

#### Step 3 — how each L4 node forwards

- **Placement:** a consistent hash (Maglev, or IPVS `-s mh`) of the five-tuple over the same HAProxy list
  in the same order on every L4 node, with mid-flow packets accepted (`sloppy_tcp = 1`). Then any L4 node
  computes the same HAProxy node for any flow, and a flow that moves between L4 nodes survives.
- **Forwarding:** encapsulate (IP-in-IP or GUE) to the chosen HAProxy node, which holds the VIP on a
  loopback interface and answers the client directly — direct server return. The L4 nodes see only
  inbound bytes, 6 MB/s each, which is why four small machines can front twelve large ones. The client's
  address survives to HAProxy, because the inner packet is untouched.
- **The cost of encapsulation:** the outer header reduces the usable MTU, so large packets need MSS
  clamping or a larger underlay MTU, or they disappear (`F-05`).
- **State:** a connection table per node for flows already placed, plus connection-table sync between
  nodes to cover flows placed before the HAProxy list last changed (`F-04`).

#### Step 4 — size for failure

```
Flows per L4 node                         125,000 ÷ 4                  ≈ 31,250
After losing one                          125,000 ÷ 3                  ≈ 41,667
Requests per L4 node, after losing one    30,000 ÷ 3                   = 10,000 /s
```

The L4 work per packet is small, so the binding constraint is usually packets per second and connection
table memory, both modest here. The HAProxy tier is sized separately: 12 nodes rated 3,000 each survive
two node losses at 30,000 requests per second, but a full site failover asks 5,000 per node, 167% of
rating — a decision for doc 11's shedding plan, not for the L4 tier.

#### Step 5 — walk every change

**An L4 node dies.** Detection: BGP's default 90-second hold time loses about 675,000 requests; BFD at
300 ms × 3 loses about 6,750. Routing: resilient hashing moves only the dead node's 31,250 flows; plain
`hash mod N` would move 93,750. Survival: with consistent hashing on every L4 node, moved flows land on
the same HAProxy node and continue. Without it, about 11 in 12 reset — `CS-6`.

**An L4 node returns.** Even resilient hashing hands it back a quarter of the buckets, so the flows in
those buckets move onto a node with an empty table. With consistent hashing they survive; without it,
bring nodes back at the trough.

**An HAProxy node is added.** Consistent hashing moves about one flow in thirteen of the hash space to
the new node. New flows in that slice go there; existing flows in it survive only on the L4 node holding
their table entry. Add it with zero weight and ramp, and push the HAProxy list from one source of truth
to every L4 node at once so nodes never disagree (`F-04`).

**An L4 node's data plane breaks but BGP stays up.** It keeps attracting a quarter of the traffic and
dropping it. Tie route announcement to a health check through the real forwarding path (`R-06`), and
guard against a shared failure withdrawing every node at once.

**A SYN flood.** The L4 tier does not terminate TCP, so SYN cookies on the HAProxy nodes absorb it; the
L4 tier must not create unbounded state for half-open flows.

#### What separates a staff answer here

A senior answer draws routers, an L4 tier and HAProxy. A staff answer explains why the L4 tier exists,
distinguishes "flows stay on their node" from "flows survive moving", quantifies detection in lost
requests, and walks the return of a node and the addition of an HAProxy node, which is where most real
resets come from.

---

## The patterns of a strong answer

Across all twenty-two questions, the answers that read as staff-level share six habits. None of them
requires knowing more facts; each is a way of using the facts.

1. **Name the unit of work first.** Packet, connection or request, and how long one lasts. Most
   load-balancing behaviour follows from that, including the answers to "why did the scale-out not
   help" and "why does gRPC need layer 7".
2. **Put a number on it, in the unit that hurts.** Detection time in failed requests (7,000, not
   "20 seconds"); failover in failed requests (3.76 million, not "TTL 30"); cache changes in renders per
   second against capacity (792 against 576). Little's Law and a lifetime calculation cover most of the
   arithmetic.
3. **Ask about the busiest backend, not the average one.** Every per-instance number is a best case.
   Zone skew, source-IP affinity, pinned connections and round robin on heavy tails all live in the gap
   between the average and the maximum.
4. **Walk every change and say what happens to work in flight.** Add, remove, fail, return, deploy,
   fail over. Load balancers rarely fail in steady state; they fail at transitions.
5. **Name the failure mode of your own recommendation, and its cost.** Least outstanding requests
   attracts traffic to a fast-failing backend; consistent hashing still overloads at peak; cross-zone
   costs $2,210 a month; fail-open sends traffic to broken targets. An answer with no downside has not
   been thought through.
6. **Say when not to.** If connections are short, maximum connection age is unnecessary. If there is no
   state, there is no need for hashing. If one stateless service runs on a handful of servers, a managed
   load balancer with a shallow health check and aligned keep-alive timeouts is the whole design.

Next: [20-golden-defaults-and-checklists.md](20-golden-defaults-and-checklists.md), which collects the
settings and checklists these answers keep referring to, with each value justified.
