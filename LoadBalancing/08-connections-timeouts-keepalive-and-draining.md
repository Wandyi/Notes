# Connections, Timeouts, Keep-Alive and Draining

Most load-balancer incidents do not look like load-balancer incidents. They look like a trickle of
`502`s at four in the morning that nobody can reproduce, a scale-out that leaves the old servers
just as hot as before, an error spike on every deploy, or an authentication service that falls over
a few seconds after an unrelated gateway restarts. Each of those is a problem with **the lifetime
of a connection**: when it starts, how long it is allowed to sit idle, who closes it, what happens
to the work on it when a backend leaves, and what the client does when it ends.

This doc is the one to read if you read only one more after doc 01. It starts with timeouts — every
hop in a request has several, and they must be ordered correctly — and then follows a connection
through its life: being reused (keep-alive and pooling), being drained when a backend leaves, living
far longer than the balancing decision that placed it, being ended on purpose, and being re-opened
by thousands of clients at once. It finishes with retries, which multiply across layers in a way
that turns a slow dependency into an outage.

The central idea, which every section returns to:

> **A load balancer places a connection once, and then has to live with that decision for as long
> as the connection lasts. Every timeout, keep-alive setting and drain period is a statement about
> how long that is — and the two ends of every connection must make the same statement.**

This doc owns the **`C-`** scenarios, `C-01` to `C-09`. The AWS-specific version of the same
material, with ALB and NLB attributes in full, is
[`../AWSLoadBalancingAutoscaling/07-connections-timeouts-keepalive-and-draining.md`](../AWSLoadBalancingAutoscaling/07-connections-timeouts-keepalive-and-draining.md);
⚠️ that collection's `C-` IDs mean different things, so citations name the collection.

---

## A proxy is two connections, so every timer exists twice

Recall from doc 00 that a layer-7 load balancer terminates the client's connection and opens a
separate one to the backend. Doc 04 covers what that means for HTTP parsing; here the consequence
that matters is simpler. There are two TCP connections, and each has its own set of timers:

- The **front-end connection**, from the client to the load balancer. The load balancer is the
  *accepting* side; the client opened it.
- The **back-end connection**, from the load balancer to the backend. Here the load balancer is the
  *opening* side and the backend accepted it.

Three kinds of timer appear on each side, and it pays to keep them separate in your head:

1. A **connect timeout** — how long to wait for the TCP (and TLS) handshake to finish before giving
   up on this backend and trying another. It should be short, because a healthy backend in the same
   data centre answers a SYN in well under a millisecond. HAProxy calls it `timeout connect`.
2. A **response or inactivity timeout** — how long to wait, with a request outstanding, for the
   other side to send bytes. This is the timer that turns a slow backend into a `504 Gateway
   Timeout`. HAProxy calls it `timeout server` (back end) and `timeout client` (front end); on an
   AWS ALB the single **idle timeout** (60 seconds by default) plays this role on both sides.
3. A **keep-alive idle timeout** — how long a connection with *no* request outstanding is kept open
   in case another request comes along. This is what makes connection reuse possible, and it is the
   timer behind the most common mystery `502` (`C-01`). In HAProxy the client-side version is
   `timeout http-keep-alive`; on the backend it is whatever your web server calls it (Node.js:
   `server.keepAliveTimeout`; nginx: `keepalive_timeout`).

The rest of this doc is, in a sense, about getting those six timers (three per side) to agree with
each other and with the timers deeper in the system.

---

## The timeout chain, and why inner timeouts must be shorter than outer ones

A Larkspur API call that lists a customer's documents passes through four layers, and each layer
has its own idea of how long it is prepared to wait:

- the **Larkspur SDK** running in a customer's integration, which waits for the HTTP response;
- the **load balancer** (HAProxy in the data centres, `lk-api-alb` on AWS), which waits for the
  backend;
- **`docs-api`**, whose request handler has a deadline;
- **`docs-db`**, the PostgreSQL cluster behind `docs-api` (introduced here), which runs the query.

### The naive chain, and what goes wrong with it

Suppose each layer was configured by a different team, at a different time, with whatever seemed
safe. This is close to what Larkspur actually had in 2023:

```
Larkspur SDK request timeout           20 s
HAProxy timeout server                 60 s   (copied from an old example config)
docs-api handler deadline              none
docs-db statement_timeout              none   (the PostgreSQL default is 0 = unlimited)
```

Everything works while every query takes 30 ms. Now `docs-db` has a bad afternoon — a missing index
after a migration — and one class of listing query takes 40 seconds. Follow one user action:

```
t =  0 s   SDK sends request 1 → HAProxy → docs-api → query 1 starts on docs-db
t = 20 s   SDK gives up, reports an error to the customer's code, which retries
t = 20 s   request 2 → docs-api → query 2 starts. Query 1 is still running.
t = 40 s   query 1 finishes; docs-api writes the response to HAProxy; HAProxy finds the
           client connection gone and discards it. 40 s of database time bought nothing.
t = 40 s   SDK gives up on request 2 → request 3 → query 3 starts. Query 2 still running.
```

Every user action now keeps about two queries running at once instead of one:

```
Each query runs                       40 s
The client starts a new one every     20 s
Queries alive per user action         40 s ÷ 20 s = 2
```

So the database's concurrent load doubles at exactly the moment it is struggling, which makes the
queries slower still, which makes the ratio worse. The work the outer layer abandoned keeps running
in the inner layers — sometimes called **orphaned work** — and orphaned work is how a slowdown
becomes an outage. That is `C-06`.

### The rule: each inner layer gives up first

The fix is an ordering rule for **request deadlines**:

> **Rule 1: every inner layer must give up before the layer outside it does**, with enough margin
> for the outer layer to do something useful with the failure (return a clear error, or try once
> more somewhere else).

When the inner layer gives up first, three good things happen. It stops consuming resources on work
nobody is waiting for. It returns a specific error (`docs-db: statement timeout`) instead of the
outer layer's generic one (`504`). And the outer layer still has time left to retry or degrade.

The second ordering rule points the other way, and it applies to **keep-alive idle timeouts**, not
deadlines. It is derived in the next section, but it belongs on the same picture:

> **Rule 2: on every connection, the side that accepted it must keep it idle longer than the side
> that opened it.** Idle timeouts *grow* as you go deeper.

Larkspur's chain after the fix, both rules on one diagram. Read the top row left to right for
deadlines, which shrink, and the bottom row for idle timeouts, which grow:

```mermaid
flowchart LR
    subgraph DL["Rule 1 — request deadlines shrink inward"]
        direction LR
        a1["Larkspur SDK\nrequest timeout 30 s"] --> a2["HAProxy timeout server 25 s\n(lk-api-alb: no per-route deadline)"]
        a2 --> a3["docs-api handler\ndeadline 10 s"]
        a3 --> a4["search-svc call\n2 s per attempt"]
        a3 --> a5["docs-db\nstatement_timeout 5 s"]
    end
    subgraph KA["Rule 2 — idle keep-alive grows inward"]
        direction LR
        k1["SDK connection pool\nidle 30 s"] --> k2["HAProxy / lk-api-alb\nidle 60 s"]
        k2 --> k3["docs-api server\nkeepAliveTimeout 65 s"]
    end
```

Check the margins in visible steps, because "shorter" is not enough on its own — each layer needs
room to act:

```
docs-api handler budget 10 s:
  docs-db query (worst case)                      5 s
  search-svc call, 2 attempts × 2 s               4 s
  own processing                                < 1 s
                                                 ─────
                                                 ≤ 10 s   ✓ fits

HAProxy 25 s vs handler 10 s:   15 s spare — a slow handler is cut off by docs-api itself,
                                which returns a 503 with a reason, long before HAProxy's 504
SDK 30 s vs HAProxy 25 s:       5 s spare — the SDK sees HAProxy's error, not its own timeout
```

Two details are easy to get wrong:

- ⚠️ **An AWS ALB's idle timeout is not a request deadline.** It is reset by every byte, so a
  response that trickles one byte every 50 seconds never hits it, and it is one value for the whole
  load balancer rather than per route. Treat it as a backstop for connections, and put real
  deadlines in the application. That is why the diagram shows `lk-api-alb` in Rule 2 but not in
  Rule 1.
- ⚠️ **Some requests do not fit any reasonable chain.** The slowest `render-svc` exports — a
  400-page scanned contract rendered to PDF — take up to **45 seconds** (introduced here), longer
  than the SDK's 30-second timeout. You cannot fix that by raising every timer to 60 seconds; that
  just makes every slow failure take a minute. The fix is to change the shape of the request: the
  export endpoint returns `202 Accepted` with a job ID, and the client polls. That one change also
  removes the hardest case from draining, below.

---

## Idle-timeout alignment: the 502 that nobody can reproduce

Rule 2 deserves its own section, because breaking it produces the single most common unexplained
error behind a load balancer: a small, steady trickle of `502 Bad Gateway` that is worse at night
than during the day, never appears in load tests, and leaves no trace in the backend's own logs.

### What keep-alive is, and why the load balancer wants it

Opening a TCP connection costs a round trip for the handshake (and two more packets to close it);
opening a TLS connection costs another round trip and a public-key operation (doc 09). If the load
balancer opened a new back-end connection for every request, it would pay that cost 30,000 times a
second per data centre. So it keeps back-end connections open after a response, in a **pool**, and
sends the next request for that backend over one of them. Keeping a connection open between
requests is **keep-alive**; picking up an idle pooled connection for a new request is **reuse**.

Reuse is only safe while both ends agree the connection is still open. Each end has a keep-alive
idle timeout, and whichever is shorter wins: that end closes the connection when it has been idle
that long.

### The race, step by step

During the AWS migration, Larkspur put `docs-api` — a Node.js service (introduced here) — behind
`lk-api-alb`. Node's `http.Server` has a default `keepAliveTimeout` of **5 seconds**. The ALB's idle
timeout is **60 seconds**. So the ALB believes an idle back-end connection is good for a minute, and
the backend closes it after five seconds. Follow one connection:

```mermaid
sequenceDiagram
    participant C as Client
    participant A as lk-api-alb node
    participant D as docs-api pod, Node.js
    A->>D: request 1 on back-end connection X
    D-->>A: 200 OK, connection X kept open
    Note over A: ALB believes X is reusable for 60 s
    Note over D: X idle for 5.000 s — Node closes it
    D->>A: FIN on X (in flight for a fraction of a millisecond)
    C->>A: request 2 arrives at the same moment
    A->>D: request 2 written to X before the FIN is processed
    D-->>A: RST — that socket is already closed
    A-->>C: 502 Bad Gateway
    Note over A: access log shows elb_status 502, target_status dash
```

The collision needs the ALB to choose connection X for a new request in the short window between
the backend sending its `FIN` and the ALB processing it. Call that window **w**: one-way network
delay plus the time for the ALB's kernel and event loop to notice, roughly a millisecond across
zones. Most reuses miss the window. But every idle connection reaches 5 seconds eventually, so the
dice are rolled constantly.

### How often it happens — deriving the rate

You cannot see how a managed load balancer picks among its pooled connections, but a simple model
bounds the rate and, more usefully, explains its strange shape. Take one back-end connection whose
requests arrive at random (a Poisson process) at **r** requests per second, and let the backend's
keep-alive timeout be **T** seconds. A request hits the race when the gap since the previous request
on that connection falls in the window `[T, T + w]`:

```
Gap between requests on one connection is exponential with rate r.
P(gap lands in [T, T + w])   ≈ density at T × width of window
                             = r · e^(−r·T) · w
```

That probability is per request. Put Larkspur's numbers in — `T = 5 s`, `w = 1 ms = 0.001 s` — for
different per-connection request rates:

```
r (req/s on this connection)    r · w           e^(−5r)            502s per request    per 10,000
0.05                            0.00005         e^(−0.25) = 0.78    3.9 × 10⁻⁵          0.39
0.2                             0.0002          e^(−1)    = 0.37    7.4 × 10⁻⁵          0.74   ← worst
1                               0.001           e^(−5)    = 0.0067  6.7 × 10⁻⁶          0.07
5                               0.005           e^(−25)   ≈ 1.4×10⁻¹¹                   ≈ 0
20                              0.02            e^(−100)  ≈ 0                           0
```

The worst case is when a connection is used about once per keep-alive period — exactly `r = 1/T`,
which you can confirm by differentiating — and the maximum is:

```
Worst-case 502 probability per request   = w ÷ (e · T)
                                         = 0.001 ÷ (2.718 × 5)
                                         ≈ 7.4 × 10⁻⁵   ≈ 0.7 per 10,000 requests
```

Now scale it to the fleet. At the 04:00 trough the API serves 7,500 requests per second (doc 01).
If every request travelled on a connection in the worst regime:

```
Upper bound at trough:   7,500 req/s × 7.4 × 10⁻⁵   ≈ 0.55 502s per second
Per hour:                0.55 × 3,600               ≈ 2,000 502s per hour
```

The real number is below that bound, because only part of the traffic rides on connections that are
used about once every five seconds. But three things about the shape are certain, and they are the
signature you look for:

1. **It is worst at low traffic.** At peak, each pooled connection carries many requests per second,
   `e^(−r·T)` vanishes, and almost no connection ever sits idle for 5 seconds. At night, the load
   balancer spreads a tenth of the traffic across a pool that grew during the day, connections idle
   for seconds at a time, and the backend closes them constantly. **An error rate that rises when
   traffic falls is almost always a timer problem, not a capacity problem.**
2. **It never reproduces in a load test,** because load tests run hot, which is the regime where the
   rate is zero.
3. **The backend never logs it,** because from the backend's point of view nothing happened: it
   closed an idle connection, then received bytes on a closed socket and answered with a reset.

### The fix is one line, and the rule that generalises it

Make the backend's keep-alive timeout longer than the load balancer's idle timeout, so the load
balancer — the side that opened the connection — is always the one that closes it. A load balancer
never writes a request to a connection it is itself closing, so the race disappears entirely; the
model's `T` stops mattering because the backend never closes first.

```javascript
const server = app.listen(8080);
server.keepAliveTimeout = 65_000;   // longer than lk-api-alb's 60 s idle timeout
server.headersTimeout   = 66_000;   // must exceed keepAliveTimeout, or Node closes on this timer instead
```

The general rule is Rule 2 from the timeout chain: **on every hop, the accepting side outlasts the
opening side.** Check each hop separately — a client to the load balancer, the load balancer to the
backend, the backend to its database pool — because each has its own pair of timers.

Two things soften the problem in some setups, and you should not rely on either:

- **HAProxy's default `http-reuse safe`** mode sends the first request of each client connection on
  a connection HAProxy knows is fresh, and only reuses idle connections for later requests, so that
  if the race does hit, the client (a browser) can safely retry. It reduces the exposure; it does not
  remove the race. HAProxy also purges idle server connections gradually on its own schedule
  (`pool-purge-delay`), which often makes it the side that closes first — again, often, not always.
- **Many HTTP clients retry silently** when a reused connection fails before any response byte
  arrives, for idempotent requests. Browsers do. An ALB does not retry a request that failed at a
  target, which is why the race surfaces as `502`s on AWS (`A-01` in
  [doc 14](14-aws-application-load-balancer.md)).

Larkspur had never seen this in its data centres, and the reason is instructive: its HAProxy nodes
used `option httpclose` to the backends — one connection per request — so there was no reuse and
nothing to race. The day it turned on pooling to fix port exhaustion (next section), it inherited
the race. `CS-2` in [doc 18](18-case-studies.md) is that migration.

---

## Connection pooling to backends: what it saves, and what it costs

### The naive design: one connection per request

For years Larkspur's HAProxy nodes opened a fresh back-end connection for every request and closed it
afterwards (doc 01: an old backend leaked memory on long connections). That design works, and it is
easy to reason about: no reuse, no stale connections, no race. Count what it costs per HAProxy node:

```
Requests per HAProxy node at peak (doc 01)                      2,500 /s
New back-end TCP connections, one per request                   2,500 /s
Packets spent on setup + teardown per connection
    (SYN, SYN-ACK, ACK, then FIN/ACK each way)                  ≈ 7
Overhead packets per node                    2,500 × 7          = 17,500 /s
Latency added per request: one in-DC round trip                 ≈ 0.2 ms
Sockets left in TIME_WAIT on the closing side, 60 s each
                                             2,500 × 60 s       = 150,000 per node
```

The latency and packets are tolerable for `docs-api`, whose mean service time is 22 ms. The last
line is the one that hurts, because of where those sockets point. A closed connection's
four-tuple — source IP, source port, destination IP, destination port — cannot be reused while it
sits in **TIME_WAIT**, the state TCP keeps a closed connection in for a while so that late packets
are not mistaken for a new connection (doc 02 derives it). When many connections go to *one*
destination address and port, every one of them needs a different local port:

```
search-svc traffic per data centre      8,000 ÷ 2               = 4,000 req/s
Per HAProxy node                        4,000 ÷ 12              ≈ 333 new conns/s, all to one VIP
Linux ephemeral port range              32,768 – 60,999          = 28,232 ports
Ceiling at 60 s TIME_WAIT               28,232 ÷ 60 s           ≈ 470 new conns/s
Headroom                                470 ÷ 333               ≈ 1.4×
```

So a 40% rise in search traffic — one busy Monday morning — exhausts the ports, and new back-end
connections fail with "cannot assign requested address". That is `W-01` in
[doc 02](02-the-network-underneath-packets-connections-and-tuples.md) and `CS-5` in doc 18. In this
doc it appears as `C-08`, because the cure is a connection-lifetime decision.

### With a pool

With pooling, a back-end connection carries request after request. How many connections does the
pool need? Little's Law (doc 01) gives it — connections busy at once equal request rate times time
each request holds a connection:

```
search-svc requests per HAProxy node              333 /s
Mean search-svc service time (introduced here)    40 ms
Connections busy at once                          333 × 0.040       ≈ 13
Pool sized with headroom for bursts               ≈ 20–30 connections
New connections needed per second                 only when a pooled connection is retired:
  if each lives 10 minutes:  30 ÷ 600 s                              = 0.05 /s
```

From 333 new connections per second to one every twenty seconds — a reduction of more than 99.9% —
and the TIME_WAIT pile, the port ceiling, the extra round trip and the extra packets all go with it.
If the back-end hop is encrypted ([doc 09](09-tls-termination-and-security-at-the-load-balancer.md)'s "re-encrypt" mode), the saving is larger still: without
pooling, a data centre would perform 30,000 back-end TLS handshakes per second, about **29 times**
the 1,040 full handshakes per second it performs for clients (doc 01).

In HAProxy, pooling is the default in modern versions as long as you have not turned it off; the
knobs that bound it are per server line:

```
backend search-svc
    http-reuse safe                       # default: share idle back-end connections safely
    # pool-max-conn: cap idle connections kept per server
    # max-reuse:     retire a connection after N requests, so it is re-placed now and then
    server search-01 10.20.4.11:8080 check pool-max-conn 30 max-reuse 10000
```

### What pooling costs

Pooling is not free, and three costs are worth stating before you turn it on:

1. **It creates the keep-alive race** (`C-01`). Turning on pooling without checking the backend's
   keep-alive timeout swaps a port problem for a `502` problem.
2. **It multiplies idle connections.** Every load-balancer node keeps a pool to every backend: 12
   HAProxy nodes × 120 `docs-api` pods is 1,440 pools per data centre. With a sidecar mesh, where
   *every* pod pools to *every* other pod, the count grows with the product of the two fleet sizes
   (doc 12).
3. ⚠️ **Pooling through a layer-4 VIP turns your proxy into a long-lived-connection client.** If
   HAProxy pools connections to `search-svc`'s virtual IP rather than to individual pods, the VIP
   balances each pooled connection once, at open, and then that connection carries thousands of
   requests to the same pod for its whole life. When `search-svc` scales out, the new pods get
   nothing until pooled connections are retired. Address pods directly (service discovery), or cap
   connection age or reuse (`max-reuse` above) so connections are re-placed regularly. This is the
   same problem as the next-but-one section, at a smaller scale, and `M-03` in
   [doc 12](12-client-side-and-service-mesh-load-balancing.md) is its Kubernetes form.

---

## Draining: letting work finish when a backend leaves

Backends leave all the time: every deploy, every scale-in, every instance replacement, every node
drain in Kubernetes. Each departing backend has requests in progress. **Draining** — called
*deregistration delay* on AWS and *drain* state in HAProxy — is the mechanism that lets them finish:
the load balancer stops sending the backend *new* work immediately, but lets work already in
progress complete, up to a time limit. If the limit is right and the backend stays alive and
serving until it expires, a departure is invisible to users.

### The longest request sets the drain time

The rule is simple: **the drain time must exceed the longest request you are not willing to cut
off.** What makes it subtle is that the requests in progress at the moment of deregistration are not
a typical sample of requests. Long requests are *over-represented* among the ones in flight, because
a request that lasts ten times longer is ten times more likely to be in progress at any given moment.
This is called **length-biased sampling**, and `render-svc` shows how much it matters.

Recall from doc 01 that `render-svc` renders take 1.5 s on average with a 99th percentile of 6.5 s.
Suppose the slowest 1% average 12 seconds (introduced here). Then:

```
Share of renders that are slow                         1%
Their share of in-flight renders at any instant        0.01 × 12 s ÷ 1.5 s mean   = 8%
Renders in flight per instance (doc 01)                600 ÷ 54                    ≈ 11.1
Slow renders in flight when an instance is drained     11.1 × 0.08                 ≈ 0.9
```

So almost every `render-svc` deregistration finds one slow render in progress. A drain time sized on
the median (0.8 s) or even the 99th percentile (6.5 s) cuts it off. Larkspur sizes the drain on the
longest synchronous request — the 45-second export — plus margin:

```
Longest synchronous request (45 s export)          45 s
Margin                                             15 s
lk-render-int-alb deregistration delay             60 s
```

…until the export endpoint moved to `202 Accepted` and polling, after which the longest synchronous
render is in the tens of seconds and the drain could come down. That is the general lesson: if one
kind of request forces a drain time far longer than everything else, the request is the problem,
not the drain.

Draining too long costs time, not errors, but the time adds up. Every rolling deploy waits for each
batch to drain. The default AWS deregistration delay is 300 seconds, which is far too long for a
fleet like `docs-api` whose handler deadline is 10 seconds; [doc 14](14-aws-application-load-balancer.md)'s `A-09` works through that cost.
Draining too short is `C-04`: requests cut off mid-flight on every deploy.

### Graceful shutdown: the ordering that makes draining work

Draining only works if the backend co-operates, and the order of operations matters more than any
single setting. A backend that is being removed must:

1. **Stop receiving new work from the load balancer** — be deregistered, or fail its readiness check
   — *and wait until that has actually taken effect everywhere.*
2. **Keep serving while it waits.** Requests that were already routed to it, or that arrive from a
   load-balancer node that has not yet heard the news, must still succeed.
3. **Stop accepting new connections and finish requests in progress**, up to its own deadline.
4. **Close idle keep-alive connections politely** — `Connection: close` on the next response for
   HTTP/1.1, a `GOAWAY` frame for HTTP/2 — so that clients and the load balancer open new
   connections elsewhere instead of racing a closed socket.
5. **Exit.**

The step everyone gets wrong is the first one: *wait until it has taken effect.* Deregistration is
not instantaneous. In Kubernetes, deleting a pod starts two things **at the same time**: the kubelet
sends the container `SIGTERM`, and the control plane removes the pod from the Service's endpoints,
which the AWS Load Balancer Controller then turns into an ALB deregistration, which the ALB then
propagates to its nodes. The second path takes seconds. If the application exits on `SIGTERM`
straight away, the load balancer is still sending it requests for those seconds, and every one
fails. That is `C-05`, and it produces errors on every single deploy.

The fix is to delay the application's shutdown by a fixed sleep that covers propagation. Larkspur's
`docs-api` pod shutdown, in order:

```mermaid
sequenceDiagram
    participant K as Kubernetes control plane
    participant L as AWS LB Controller and lk-api-alb
    participant P as docs-api pod
    K->>P: pod marked Terminating, preStop hook starts
    K->>L: pod removed from EndpointSlice
    Note over P: preStop sleep 15 s — still serving every request it receives
    L->>L: target deregistered, enters draining, ALB nodes stop sending new requests
    Note over L,P: propagation takes seconds, finishes well inside the 15 s sleep
    P->>P: preStop ends, kubelet sends SIGTERM
    P->>P: stop accepting, finish in-flight requests (handler deadline 10 s)
    P->>P: close idle keep-alive connections, exit 0
    Note over K,P: terminationGracePeriodSeconds 45 s bounds the whole sequence
```

The budget, in visible steps:

```
preStop sleep (covers deregistration propagation)        15 s
Longest in-flight request (docs-api handler deadline)    10 s
Margin for closing connections and flushing logs          5 s
                                                          ────
Minimum terminationGracePeriodSeconds                    30 s   → Larkspur sets 45 s
```

```yaml
spec:
  terminationGracePeriodSeconds: 45
  containers:
    - name: docs-api
      lifecycle:
        preStop:
          sleep:
            seconds: 15        # built-in sleep action in recent Kubernetes versions;
                               # on older clusters use exec: ["sleep", "15"]
```

And the application side of the same contract, in Node.js:

```javascript
process.on('SIGTERM', () => {
  server.close(() => process.exit(0));   // stop accepting; exit when in-flight requests finish
  server.closeIdleConnections();         // close keep-alive sockets that have no request on them
  setTimeout(() => process.exit(1), 20_000).unref();   // hard stop if something hangs
});
```

⚠️ The preStop sleep must fit inside `terminationGracePeriodSeconds` together with the drain, or the
kubelet kills the container mid-request. The default grace period is 30 seconds; a 15-second sleep
plus a 20-second drain does not fit in it.

In the data centres the same ordering is done with HAProxy's runtime API — put the server into
`drain` state (`set server docs-api/docs-017 state drain`), wait until its current-sessions count
reaches zero, then stop the process. On deploy, HAProxy's own replacement uses a *soft stop*: the old
process stops accepting, finishes its connections, and exits; `hard-stop-after` bounds how long that
may take, and `close-spread-time` spreads the closing of idle client connections over a period
instead of closing them all at once — which matters for the reconnect storms below.

---

## Long-lived connections never rebalance

Everything so far assumed connections that carry short requests and end within a minute or so. For
Larkspur's API that is true: a connection lives about 48 seconds on average (doc 01). For Larkspur
Sync it is not: each of 420,000 agents holds one connection for about **4 hours**. That difference
breaks scaling in a way that surprises almost everyone the first time.

### The naive expectation

The load balancer — `lk-sync-nlb` on AWS — spreads **new** connections evenly across the `sync-gw`
instances. So if you add instances, you would expect load to spread over them. It does, eventually.
The question is how long "eventually" is.

### What actually happens after a scale-out

Start before the fleet reached its designed size. `sync-gw` ran **27 instances**, 9 per zone, and
heartbeat latency was climbing, so the team added 6 instances (2 per zone) to reach the planned 33:

```
Before:  420,000 connections ÷ 27 instances      ≈ 15,556 per instance
Target:  420,000 connections ÷ 33 instances      ≈ 12,727 per instance
```

The moment the 6 new instances become eligible, nothing happens to the 420,000 existing
connections. None of them moves; the load balancer has no way to move an established TCP connection
and would break it if it tried. The only thing that changes is where *new* connections go:

```
New Sync connections, fleet-wide (doc 01)        420,000 ÷ 14,400 s    ≈ 29.2 /s
Spread evenly over 33 instances                  29.2 ÷ 33             ≈ 0.88 /s per instance
```

So each new instance gains less than one connection per second. Meanwhile each old instance loses
connections only as agents reconnect naturally — and an agent that reconnects lands on any of the 33,
old or new, with equal probability.

Model each connection as ending at random with an average lifetime **τ = 4 hours** (an exponential
lifetime — the simplest assumption, and an optimistic one, as you will see). Then an instance with
`N` connections loses them at `N ÷ τ` per second and gains 0.88 per second, and its count relaxes
toward the target exponentially:

```
Old instance:   N_old(t) = 12,727 + (15,556 − 12,727) · e^(−t/τ)  = 12,727 + 2,829 · e^(−t/4h)
New instance:   N_new(t) = 12,727 · (1 − e^(−t/4h))

Check the total at any t:  27 · N_old + 6 · N_new
                         = 33 × 12,727 + (27 × 2,829 − 6 × 12,727) · e^(−t/4h)
                         = 420,000 + (76,383 − 76,362) · e^(−t/4h)  ≈ 420,000   ✓
```

Evaluate it:

```
Hours after scale-out     e^(−t/4h)     Old instance     New instance
0                         1.000         15,556           0
1                         0.779         14,930           2,815
2                         0.607         14,443           5,008
4                         0.368         13,768           8,045
6                         0.223         13,358           9,888
8                         0.135         13,110           11,005
12                        0.050         12,868           12,093
```

```mermaid
xychart-beta
    title "sync-gw connections per instance after 27 → 33 scale-out"
    x-axis ["0 h", "1 h", "2 h", "4 h", "6 h", "8 h", "12 h"]
    y-axis "connections per instance" 0 --> 16000
    line [15556, 14930, 14443, 13768, 13358, 13110, 12868]
    line [0, 2815, 5008, 8045, 9888, 11005, 12093]
```

The upper line is one of the 27 original instances; the lower line is one of the 6 new ones. They
meet at 12,727 only asymptotically. Read off the times that matter:

```
Half of the excess gone from old instances:   τ · ln 2   = 4 h × 0.693   ≈ 2.8 hours
Old instances within 5% of target:            2,829 · e^(−t/4h) = 636
                                              t = 4 h × ln(2,829 ÷ 636) = 4 h × 1.49  ≈ 6 hours
New instances at 90% of target:               t = 4 h × ln 10            ≈ 9.2 hours
```

So a scale-out to relieve the old instances relieves them by half in nearly three hours. For a
problem that is happening now, that is no relief at all.

### Why the oldest instances held 19,800, not 12,727

Doc 01 promised that "12,727 per instance in theory became 19,800 on some instances in practice".
The even-spread model above cannot produce a number *above* the starting 15,556, so something else
was at work: **zone skew**. Recall from doc 01 that the pilot measured 46% of agents in `use1-az1`,
because corporate resolvers cache one address and many clients always try the first. With
cross-zone balancing off, a zone's agents stay in that zone (doc 15 owns this, as `N-01`). Redo the
arithmetic for `use1-az1` alone:

```
Agents in use1-az1                        420,000 × 0.46                 = 193,200
Before: 9 instances in the zone           193,200 ÷ 9                    ≈ 21,467 per instance
                                          — above the 20,000 rated ceiling; this is why
                                            heartbeat latency was climbing
After: 11 instances in the zone           193,200 ÷ 11                   ≈ 17,564 (doc 01)
Excess on each old instance               21,467 − 17,564                = 3,903

N_old(t) in use1-az1 = 17,564 + 3,903 · e^(−t/4h)
At t = 2.25 h:     e^(−0.5625) = 0.570    →  17,564 + 3,903 × 0.570       ≈ 19,800
```

So two and a quarter hours after the scale-out, the nine original instances in `use1-az1` still
held about 19,800 connections each — 99% of the rated ceiling — while the two new instances in the
zone held about 17,564 × 0.430 ≈ 7,550. The scale-out had been the right decision and had done
almost nothing yet. Two failures compound here: zone skew sets a higher target for the zone
(`N-01`), and never-rebalancing (`C-02`) keeps the old instances above even that target for hours.
`CS-4` in doc 18 tells the whole incident.

### The exponential model is the optimistic case

An average lifetime of 4 hours does not mean every connection lives about 4 hours. Laptops that
sleep at lunch reconnect several times a day; a desktop on a wired office network that never sleeps
may hold one connection for a week. Lifetimes are **heavy-tailed**, and the long-lived tail is
exactly the part that never moves. Real rebalancing therefore has a fast start (the laptops) and a
very slow finish (the desktops) — slower than the exponential curve above. That is the argument for
the fix in the next section, which puts a hard upper bound on the tail.

### Two things that do rebalance faster

- **Least-connections for long-lived connections.** If the balancer sends each new connection to the
  instance with the fewest, all 29.2 new connections per second go to the 6 new instances — 4.86 per
  second each — until they catch up. Old instances drop from 15,556 to 12,727 when
  `15,556 · e^(−t/4h) = 12,727`, i.e. `t = 4 h × ln(1.222) ≈ 0.8 h`, and the new ones fill to meet
  them in the same time. About 48 minutes instead of about 6 hours. [Doc 05](05-balancing-algorithms.md)'s `B-02` warns that
  least-connections *herds* onto a new backend; for long-lived connections that herding is precisely
  what you want, as long as the new-connection rate (4.86 per second here) is something a fresh
  instance can absorb. ⚠️ An NLB does not offer least-connections — it hashes flows (doc 15) — so on
  AWS this option needs a proxy tier or the fix below.
- **Shedding the excess on purpose.** The old instances can close a controlled number of their own
  connections with a "reconnect now" message, at a rate the rest of the system can absorb. At
  2 connections per second per old instance, `use1-az1`'s nine old instances shed their 3,903 excess
  each in `3,903 ÷ 2 ≈ 33 minutes`, adding `9 × 2 = 18` reconnects per second to `auth-svc` — under
  half a percent of its normal 4,000 per second.

---

## Ending connections on purpose: maximum connection age

The only general fix for connections that never rebalance is to stop them from living forever.
Give every connection a **maximum age**; when it is reached, the server ends the connection
gracefully and the client reconnects — through the load balancer, which places it afresh. This is
the "make the connections end" of [doc 00](00-what-a-load-balancer-is-and-why-it-is-hard.md)'s thesis.

Larkspur sets `sync-gw`'s maximum connection age to **6 hours ± 20%**: each connection draws its own
limit uniformly between 4.8 and 7.2 hours. Three properties follow.

**It bounds the time to rebalance, regardless of the tail.** Every connection that existed at the
moment of a scale-out is gone within 7.2 hours, so by then every connection was placed by the
current balancing decision. The heavy tail of week-long desktop connections, which the exponential
model ignores, is cut off.

**It costs very little.** Even if every connection reached its maximum age (most end sooner on their
own), the extra reconnect rate is small:

```
Upper bound on forced reconnects:   420,000 ÷ (6 h × 3,600 s)     ≈ 19.4 /s fleet-wide
auth-svc normal load                                                4,000 /s
Added load                          19.4 ÷ 4,000                   ≈ 0.5%
```

**The jitter is not optional.** Without it, connections opened together expire together. After a
reconnect storm (`C-03`, below), 12,727 agents opened their connections within the same 2 seconds;
with a fixed 6-hour age they would all be told to reconnect within the same 2 seconds six hours
later, recreating the storm on a timer, forever. With ±20%:

```
Expiry window          7.2 h − 4.8 h = 2.4 h          = 8,640 s
12,727 expiries spread over 8,640 s                    ≈ 1.5 /s
```

How a connection ends gracefully depends on the protocol:

- **HTTP/2 and gRPC** have a built-in mechanism: the server sends a **`GOAWAY`** frame naming the
  last stream it will process. The client finishes streams already in flight on that connection,
  opens a new connection for new streams, and nothing fails. gRPC servers expose this as a maximum
  connection age plus a grace period for in-flight streams (`MAX_CONNECTION_AGE` and
  `MAX_CONNECTION_AGE_GRACE`; some implementations add a small jitter of their own — check yours).
  Envoy has `max_connection_duration`; an AWS ALB has its *HTTP client keep-alive duration*
  (doc 14).
- **HTTP/1.1** ends a connection gracefully by sending `Connection: close` on a response.
- **A custom protocol**, like Sync's, needs an application message that means "finish what you are
  doing and reconnect", and a client that honours it with jitter. Larkspur added one; without it,
  the only way to end a Sync connection is to close the socket, which the agent sees as a failure.

When **not** to bother: if your connections already end within a minute or two, as Larkspur's API
connections do, natural churn rebalances the fleet faster than any maximum age you would choose.
Maximum age is for connections whose natural lifetime is longer than you can wait for a scale-out
to take effect.

---

## Reconnect storms, and why jitter is a capacity decision

When a `sync-gw` instance dies, every agent on it loses its connection at the same moment, and every
agent's code says the same thing: reconnect. That burst is a **reconnect storm**, and the component
it hurts is not usually the load balancer. It is whatever every reconnect has to touch — for Sync,
`auth-svc`, which validates the agent's token on every new connection.

### One instance lost

```
Agents on the lost instance                               12,727
If they all reconnect within about 2 seconds              12,727 ÷ 2 s     ≈ 6,364 /s
auth-svc normal load (doc 01)                             4,000 + 29       ≈ 4,029 /s
auth-svc load during the burst                            4,029 + 6,364    ≈ 10,393 /s   (2.6×)
```

If `auth-svc` runs at the same 65% target as `docs-api`, its capacity is about
`4,000 ÷ 0.65 ≈ 6,150` requests per second (introduced here), so the burst asks for 169% of it.
Requests queue, token checks start timing out, the agents treat a timeout as a failed connection and
retry — and the retries are new load on top of the burst. And recall the previous section: the
instance most likely to be the oldest, the one holding **19,800**, makes it worse, at
`19,800 ÷ 2 ≈ 9,900` per second.

The ~2 seconds is not a law of nature. It is how fast agents notice. If the instance shuts down
cleanly, or crashes in a way where the kernel still sends resets, every agent learns within a round
trip and the storm is synchronised. If the instance silently disappears, agents only notice when a
heartbeat goes unanswered, which naturally spreads detection across the 30-second heartbeat period.
Ironically, a clean shutdown produces the worse storm — which is why a planned shutdown should shed
connections gradually, as in the draining section, instead of closing them all at once.

### Jitter spreads the same work over time

The fix is to make each agent wait a random time before reconnecting. With a delay drawn uniformly
between 0 and 30 seconds:

```
Reconnect rate with 0–30 s jitter       12,727 ÷ 30 s     ≈ 424 /s
auth-svc load                           4,029 + 424       ≈ 4,453 /s    (+10.5%, inside capacity)
```

The same 12,727 reconnects happen; the peak falls by a factor of 15. **Jitter does not reduce the
work; it decides how much of the work arrives in any one second**, which is why it is a capacity
decision and belongs in the design review, not in the client team's backlog.

### The whole fleet at once

Now the bad case: something disconnects every agent at the same moment — a network event at the
edge, a load-balancer listener change, a `sync-gw` configuration push that restarts every instance
(`O-04` in [doc 16](16-failure-modes-and-the-operations-playbook.md)).

```
Agents                                  420,000
No jitter, ~2 s                         420,000 ÷ 2 s      = 210,000 /s   (52× auth-svc's normal load)
0–30 s jitter                           420,000 ÷ 30 s     = 14,000 /s    (3.5×)
Window that keeps the extra load to
  1,000 /s (25% of normal)              420,000 ÷ 1,000/s  = 420 s = 7 minutes
```

A fixed 30-second jitter window is right for losing one instance and wrong by a factor of 14 for
losing all of them. The agent cannot tell the two apart from its side, so the extra information has
to come from somewhere else:

- **From the server.** When `sync-gw` closes connections on purpose, its close message carries a
  "reconnect after a random delay up to *N* seconds" hint, and it knows *N* because it knows how many
  connections it is closing.
- **From failures, via exponential backoff with full jitter.** When a reconnect attempt fails —
  `auth-svc` rejected it, or it timed out — the agent waits longer before the next attempt, doubling
  the window each time, and picks a uniformly random point inside the window:

```
delay(attempt) = random_uniform(0, min(cap, base × 2^attempt))
with base = 1 s, cap = 300 s:
  attempt 0: 0–1 s     attempt 3: 0–8 s      attempt 6: 0–64 s
  attempt 1: 0–2 s     attempt 4: 0–16 s     attempt 8: 0–256 s
  attempt 2: 0–4 s     attempt 5: 0–32 s     attempt 9+: 0–300 s
```

"Full" jitter means the whole interval from zero, rather than a small random addition to a fixed
delay. It matters because it keeps rejected clients spread out: with a fixed doubling and only a
little jitter, everyone who failed together retries together, one doubling later, in a smaller but
still synchronised wave.

- **From `auth-svc` itself.** Rejecting excess load quickly, with a status the agent understands as
  "back off", is far better than accepting everything and timing out. A rejected agent waits; a
  timed-out agent retries.
- **By taking `auth-svc` off the reconnect path.** If `sync-gw` issues each agent a short-lived
  signed session token that it can verify locally, a reconnect within the token's lifetime needs no
  call to `auth-svc` at all. The storm still costs TLS handshakes ([doc 09](09-tls-termination-and-security-at-the-load-balancer.md)'s `T-02`), but it no longer
  lands on a shared dependency.

---

## Retries, and why they multiply across layers

A retry is a second attempt at a request that failed or timed out. One retry at one layer is
cheap insurance against a transient failure. The problem is that every layer believes it is the only
one retrying.

Follow a document-listing request that needs a `search-svc` call, through Larkspur's stack before
anyone looked at this:

```
Larkspur SDK                    3 attempts   (1 + 2 retries, the library default)
HAProxy                         3 attempts   (retries 3, with retry-on set to include response timeouts)
docs-api → search-svc client    3 attempts   (the HTTP client library's default)

Worst case attempts on search-svc for one user action:   3 × 3 × 3 = 27
```

When `search-svc` is healthy, nobody retries and the multiplication is invisible. When it slows down
until calls time out, every layer retries at once. Suppose 2,000 listing requests per second depend
on `search-svc` (introduced here):

```
Normal search-svc calls from listings                  2,000 /s
Worst case while search-svc is timing out              2,000 × 27     = 54,000 /s
search-svc capacity (doc 01): 40 pods × 200 req/s                      = 8,000 /s
```

A dependency that was slow is now being asked for nearly seven times its total capacity by a single
caller, and it will not recover while that continues — the retries keep it overloaded, and the
overload keeps causing timeouts, which cause retries. A failure that sustains itself after its
trigger is gone is called **metastable**, and retry amplification is its most common engine
([`../MicroservicesPOF`](../MicroservicesPOF/README.md) covers the general theory). That is `C-07`.

Three rules contain it:

1. **Retry at one layer.** Pick the layer that knows whether the request is safe to repeat — usually
   the one closest to the caller's intent, or the load balancer for connection-level failures only —
   and set the others to zero retries.
2. **Retry only what is safe to repeat.** A retried `POST` that created a document creates two;
   [doc 04](04-layer-7-load-balancing-proxies-and-http.md)'s `P-06` is that failure. Connection failures before any byte was sent are safe to retry
   anywhere; timeouts after the request was sent are not, unless the operation is idempotent.
3. **Give retries a budget.** A retry budget caps retries as a fraction of normal requests over a
   short window, so that when everything is failing, retries stop instead of multiplying:

```
Budget: retries ≤ 10% of requests
One layer with a budget:              2,000 × 1.10        = 2,200 /s on search-svc
Three layers, each with 10%:          2,000 × 1.10³       ≈ 2,662 /s   (1.33×, not 27×)
```

In Envoy the budget is a circuit-breaker setting:

```yaml
circuit_breakers:
  thresholds:
    - priority: DEFAULT
      retry_budget:
        budget_percent: { value: 10.0 }   # retries may be at most 10% of active requests
        min_retry_concurrency: 3          # always allow a few, so low-traffic routes can retry
```

gRPC clients have the equivalent as retry throttling in their service config, and most HTTP client
libraries can be configured to the same effect. HAProxy's `retries` and `retry-on` decide *what*
is retried; keep `retry-on` to connection-level failures unless you know the requests are
idempotent.

---

## Idle timeouts on the path, and the quiet connections they kill

The last connection-lifetime problem is the opposite of the long-lived one: a connection that is
meant to stay open but goes quiet, and something on the path decides it is dead.

Every stateful device between a Sync agent and `sync-gw` keeps an entry for the connection and
forgets it after some period with no packets:

- the customer's **NAT gateway or firewall**, which maps the laptop's private address to a public
  one — corporate firewalls often keep idle TCP entries for an hour, but some NAT devices and mobile
  carriers forget them after a few minutes;
- **`lk-sync-nlb`**, whose idle timeout is **350 seconds** (on TCP listeners it has been
  configurable from 60 to 6,000 seconds ⚠ since September 2024, but `lk-sync-nlb` uses a TLS
  listener, which stays at 350 s — [doc 15](15-aws-network-load-balancer.md)'s `N-03`); after that, a packet on the flow gets a
  TCP reset;
- in the data centres, the **layer-4 nodes**, which expire idle entries from their connection tables
  (doc 03);
- **`sync-gw`** itself, which treats an agent as gone after 90 seconds without a heartbeat
  (introduced here).

When any of these forgets a connection, neither end is told. The agent believes it is connected; a
push notification from `sync-gw` either goes nowhere or is answered with a reset; the agent finds
out only when its next heartbeat fails. In between, the user's documents silently stop syncing.

The defence is traffic: **send a heartbeat more often than the smallest idle timeout anywhere on
the path**, with room for one heartbeat to be lost:

```
Rule:   heartbeat interval ≤ (smallest idle timeout on the path) ÷ 2
Sync:   heartbeat every 30 s  → safe for any path whose shortest idle timeout is ≥ 60 s
NLB:    350 s                  → safe with a large margin
```

⚠️ The operating system's own TCP keep-alive does not help by default: on Linux the first keep-alive
probe is sent after **7,200 seconds** of silence (`net.ipv4.tcp_keepalive_time`), long after every
device above has forgotten the connection. Use an application heartbeat, or set the socket's
keep-alive interval explicitly.

Heartbeats cost something, so you cannot simply send them every second. Sync's 30-second heartbeat
already accounts for 14,000 messages per second fleet-wide (doc 01); halving the interval doubles
that to 28,000. The interval is a trade between that cost and the shortest idle timeout you expect
on customers' networks — and those you do not control, which is why `C-09` below starts with a
product change that seemed harmless.

---

## The connection-lifetime failure catalogue

The scenarios fall into three groups:

| Group | Scenarios |
|---|---|
| Timers that disagree | `C-01`, `C-06`, `C-09` |
| Backends leaving and joining | `C-02`, `C-03`, `C-04`, `C-05` |
| Work multiplied | `C-07`, `C-08` |

### C-01 · Backend keep-alive shorter than the load balancer's idle timeout → intermittent 502

**What you see.** A low, steady rate of `502 Bad Gateway` from the load balancer — a fraction of
one per 10,000 requests — that rises at night and falls at peak. The backend's logs show no
matching errors. Nobody can reproduce it, and load tests come back clean.

**Mechanism.** The backend closes an idle pooled connection (Node.js default: 5 s) while the load
balancer still considers it reusable (ALB default: 60 s). A request written to the connection in the
millisecond the `FIN` is in flight is answered with a reset. The rate per request is
`r · w · e^(−r·T)`, worst when a connection is used about once per keep-alive period, which is why
it peaks at low traffic. Derived in the idle-timeout section.

**Confirm it.** On AWS, ALB access logs with `elb_status_code` 502 and `target_status_code` `-`
(the target never answered), plotted by hour against request rate: the two move in opposite
directions. In HAProxy logs, the termination state `SH` (the server aborted while HAProxy waited for
response headers). Then read the backend's keep-alive setting — log `server.keepAliveTimeout` at
startup — and compare it with the load balancer's idle timeout. A packet capture on a backend shows
an incoming request immediately answered by `RST` a moment after the backend sent `FIN`.

**Recover.** Raise the backend's keep-alive timeout above the load balancer's idle timeout and
redeploy (Node.js: `keepAliveTimeout = 65_000`, `headersTimeout = 66_000`). ⚠️ Do not "fix" it by
lowering the load balancer's idle timeout below the backend's 5 seconds — that makes the load
balancer close connections constantly, raises connection churn for every backend behind it, and
cuts off any response that pauses for more than 5 seconds.

**Prevent.** A platform-wide rule that the accepting side of every hop outlasts the opening side,
checked in the service template. Cost: idle connections held a little longer — negligible.

### C-02 · Long-lived connections never rebalance after scale-out

**What you see.** You add instances to a connection-holding fleet because the existing ones are hot.
Hours later the new instances are nearly idle and the old ones are still near their ceiling.
Per-instance connection counts correlate with instance age, not with anything about the clients.
`sync-gw`: 12,727 per instance planned, about 19,800 on the oldest instances in `use1-az1` two and a
quarter hours after a 27 → 33 scale-out.

**Mechanism.** The load balancer places only new connections, and Sync's arrive at 29 per second
fleet-wide; existing connections move only when they end on their own, about every 4 hours on
average and much longer for the long tail. Old instances relax toward the target as
`e^(−t/4h)`: half the excess gone in 2.8 hours, within 5% after about 6 hours. Zone skew (`N-01`)
raises the target in the busiest zone on top of that. Derived in the long-lived section.

**Confirm it.** Per-instance open-connection count (`sync-gw` exports it) against instance launch
time. Plot new connections per second per instance: if the new instances receive the same small
share as the old ones, nothing is moving existing connections.

**Recover.** Have the hot instances shed connections deliberately, at a rate the reconnect path can
absorb — 2 per second per instance clears `use1-az1`'s excess in about half an hour and adds 18
reconnects per second to `auth-svc`. ⚠️ Do not restart the hot instances to "rebalance" them: that
dumps 19,800 agents at once onto the reconnect path (`C-03`), and because reconnects are spread
evenly, a large share of them land back on the other old, hot instances.

**Prevent.** A maximum connection age with jitter (6 h ± 20% for Sync), which bounds rebalancing to
7.2 hours regardless of the tail; least-connections placement for long-lived connections where the
balancer supports it; and scaling out *before* instances reach their ceiling, because for this
fleet capacity added now arrives hours later. Cost: about 19 extra reconnects per second.

### C-03 · Reconnect storm after an instance is lost

**What you see.** One `sync-gw` instance fails or is restarted, and seconds later `auth-svc` latency
and error rates spike — sometimes long enough that agents on healthy instances start failing
heartbeats too. The load balancer's metrics look fine.

**Mechanism.** 12,727 agents reconnect within about 2 seconds: 6,364 token checks per second on top
of `auth-svc`'s 4,029, about 169% of its estimated capacity. Timeouts cause retries, which add more.
With 0–30 s jitter the same reconnects arrive at 424 per second. A fleet-wide disconnect is 420,000
agents: 210,000 per second without jitter, 14,000 per second with 30 s jitter. Derived in the
reconnect-storm section.

**Confirm it.** New connections per second at the load balancer (`lk-sync-nlb`'s new-flow count, or
the layer-4 nodes' connection-table insert rate) at one-second resolution, lined up against
`auth-svc` request rate and the time of the instance loss. A storm is a vertical spike in both that
starts within a second of the loss.

**Recover.** Make `auth-svc` shed load fast with a "retry later" response rather than queueing until
everything times out — rejected agents back off, timed-out agents retry. Scale `auth-svc` if it can
start fast enough to matter. ⚠️ Do not restart `sync-gw` instances to "clear" errors during the
storm; each restart adds another 12,727 reconnects.

**Prevent.** Uniform reconnect jitter on the agent, sized for the worst event you expect
(7 minutes for the whole fleet, not 30 seconds); exponential backoff with full jitter on failure;
server-directed reconnect delays when closing on purpose; and a locally verifiable session token so
reconnects do not touch `auth-svc` at all. Cost: agents take longer to reconnect after an outage —
up to minutes for a fleet-wide event — which is the price of not turning one failure into two.

### C-04 · Draining shorter than the longest request

**What you see.** A small burst of errors on every deploy or scale-in, concentrated on the slowest
endpoints — exports, large uploads, long renders — while fast endpoints are untouched. The errors
are `502`s or connection resets, not timeouts.

**Mechanism.** The drain period ends while requests are still in progress, and the backend is
stopped underneath them. Requests in flight are length-biased: for `render-svc`, the slowest 1% of
renders are about 8% of those in progress, so nearly every drained instance holds at least one.
Derived in the draining section.

**Confirm it.** Compare the drain setting (deregistration delay, HAProxy drain wait, pod grace
period) with the duration distribution of the failed requests in the access logs: failed requests
cluster just above the drain time. Error timestamps line up with instance or pod terminations.

**Recover.** Raise the drain time above the longest synchronous request, plus margin, and make sure
the process stays alive for all of it (pod grace period, Auto Scaling lifecycle).

**Prevent.** Size the drain on the longest request, not the median or the 99th percentile, and move
requests that are far longer than everything else off the synchronous path (`render-svc` exports to
`202 Accepted` and polling). Cost: a longer drain makes every rolling deploy slower — which is the
reason to shorten the longest request rather than lengthen the drain.

### C-05 · Shutdown before deregistration propagates → errors on every deploy

**What you see.** A burst of `502`s or connection-refused errors at the start of every pod or
instance shutdown, on every deploy, on every service, in proportion to each pod's request rate.
On AWS it appears after migrating from a stack where it never did.

**Mechanism.** The backend stops accepting on `SIGTERM` while the load balancer is still sending it
requests, because deregistration takes seconds to propagate. For `docs-api`, a 5-second gap
(assumed) costs `350 × 5 = 1,750` failed requests per pod, and `120 × 1,750 = 210,000` per full
rollout — about 0.4% of the 50 million requests served during a 20-minute rollout at peak. In the data
centres HAProxy hid most of this by retrying refused connections (`retries` with
`option redispatch` sends the retry to another server); an ALB does not retry, so the migration
exposed it.

**Confirm it.** Errors begin within a second of each pod's termination timestamp and stop a few
seconds later, before the pod's in-flight requests would have finished. The pod spec has no
preStop delay, or the application exits immediately on `SIGTERM`.

**Recover.** Add a preStop sleep that covers propagation (15 s for `docs-api`) and raise
`terminationGracePeriodSeconds` to fit sleep plus drain.

**Prevent.** Make the shutdown order — deregister, wait, stop accepting, finish, close idle
connections, exit — part of the service template, with the budget written down. Cost: each pod takes
15 seconds longer to stop.

### C-06 · Inverted timeout chain

**What you see.** When a dependency slows down, the load on it rises instead of falling. Database
or downstream concurrency climbs while user-facing success drops. Clients see generic timeouts from
an outer layer (`504`, or the SDK's own timeout) instead of specific errors.

**Mechanism.** An inner layer waits longer than an outer one — no `statement_timeout` under a
20-second client timeout — so abandoned work keeps running while the client retries, and each user
action keeps `40 s ÷ 20 s = 2` queries alive. Derived in the timeout-chain section.

**Confirm it.** Write down every timer on the path, layer by layer, and check that each inner
deadline is shorter than the one outside it. During an incident, look for work that completes after
the client has gone: HAProxy logs with termination state `CD` or `cD` (the client closed or timed
out first), ALB `460` codes, database queries that ran longer than the client's timeout.

**Recover.** Set the innermost deadline first — the database `statement_timeout`, the
downstream-call timeouts — because that sheds the orphaned work immediately.

**Prevent.** Rule 1 — every inner layer gives up first, with margin for the outer layer to act —
checked in review whenever any timeout changes. Cost: some requests that would eventually have
succeeded now fail fast; that is the intent.

### C-07 · Retry amplification across layers

**What you see.** A dependency that slowed slightly becomes completely unavailable, and stays
unavailable after the original cause is fixed. Its request rate is several times anything its
callers normally send.

**Mechanism.** Each layer retries independently: 3 × 3 × 3 = 27 attempts per user action in the
worst case, so 2,000 listing requests per second become 54,000 calls per second against a
`search-svc` with 8,000 per second of capacity. Derived in the retries section.

**Confirm it.** Compare the request rate arriving at the struggling service with the rate of
user-level requests that need it; a ratio well above 1 during the incident is amplification. Look
for retry counters in client metrics and for HAProxy log entries with a non-zero retry count.

**Recover.** Turn off retries at all but one layer, or shed load at the struggling service with a
response that tells callers not to retry. ⚠️ Adding capacity alone rarely works, because the
amplified load grows with every new timeout.

**Prevent.** Retry at one layer, retry only idempotent operations, and give every retrying client a
budget (10% caps the worst case at 1.1× per layer). Cost: fewer transient errors are hidden from
callers.

### C-08 · No connection pooling to backends → handshake cost and port exhaustion

**What you see.** "Cannot assign requested address" errors on the load-balancer nodes, or failed
back-end connections that rise with traffic to one particular backend; tens of thousands of
sockets in TIME_WAIT; a load-balancer CPU profile dominated by connection setup.

**Mechanism.** One back-end connection per request: 2,500 new connections per second per HAProxy
node, 150,000 TIME_WAIT sockets each, and 333 per second to the single `search-svc` VIP against a
ceiling of about 470. Derived in the pooling section; the port arithmetic is `W-01` in [doc 02](02-the-network-underneath-packets-connections-and-tuples.md).

**Confirm it.** `ss -s` and `ss -tan state time-wait | wc -l` on a load-balancer node; count
TIME_WAIT sockets grouped by destination address and port (one destination dominating is the
danger). Check the configuration for `option httpclose` or an equivalent "close after each
request" setting.

**Recover.** Enable connection reuse to the backend (`http-reuse safe` in HAProxy, with
`option httpclose` removed). ⚠️ Before you do, check every backend's keep-alive timeout, or you
convert a port-exhaustion outage into `C-01`. Short-term relief: widen the ephemeral port range, or
add destination addresses so ports are counted per destination (doc 02).

**Prevent.** Pool by default; cap connection age or reuse so pooled connections are re-placed; and
address pods directly rather than pooling through a layer-4 VIP. Cost: more idle connections held
open, and the keep-alive alignment work in `C-01`.

### C-09 · Idle timeout kills quiet long-lived connections

**What you see.** Long-lived clients silently stop receiving pushes, then reconnect when their next
send fails. Reconnect rate rises for a subset of clients — often one customer, one network, or one
client version — while server metrics show nothing wrong.

**Mechanism.** A stateful device on the path — a customer's NAT or firewall, the NLB (350 s), a
layer-4 node's connection table — forgets a connection that has been quiet longer than its idle
timeout. Larkspur's instance: Sync 5.2 added a battery-saver mode that stretched the heartbeat to
5 minutes on idle laptops. Customers whose firewalls expire idle entries after 4 minutes started
losing connections. If 20% of agents (84,000) were affected (assumed), each reconnecting about every
5 minutes:

```
84,000 agents ÷ 300 s       = 280 reconnects /s    — almost 10× the fleet's normal 29 /s
```

…and those agents missed every notification between a silent drop and the next failed heartbeat.

**Confirm it.** Distribution of connection lifetimes per client version or per customer network:
a sharp spike just above some fixed value (240 s here) is an idle timeout on the path. On AWS, NLB
reset counts (doc 15) rising with the change. Compare the heartbeat interval with every idle timeout
you know of on the path.

**Recover.** Ship a configuration change that restores a heartbeat interval below half the smallest
idle timeout you have seen — for Sync, back to 30 s — and raise the NLB idle timeout if the NLB is
the device involved.

**Prevent.** Make "heartbeat interval ≤ smallest idle timeout on the path ÷ 2" a written constraint
on the client, and test new client versions behind a deliberately short-timeout NAT before release.
Cost: heartbeats are traffic — 14,000 per second for Sync at 30 s, double that at 15 s.

---

## What to take away

1. **A proxy is two connections, and every timer exists on both.** Connect, response and keep-alive
   idle timeouts must be set on the front-end and back-end sides separately, and the two sides must
   agree.
2. **Request deadlines shrink as you go deeper; idle timeouts grow.** Every inner layer gives up
   before the layer outside it, with margin to act. On every hop, the side that accepted the
   connection keeps it idle longer than the side that opened it.
3. **A `502` rate that rises when traffic falls is a keep-alive race.** The backend closes a pooled
   connection first; the fix is a backend keep-alive timeout longer than the load balancer's idle
   timeout — 65 seconds behind a 60-second ALB.
4. **Pool back-end connections, and know what pooling costs.** It removes 99.9% of back-end
   connection setup and the port exhaustion that comes with one connection per request, but it
   creates the keep-alive race and, through a layer-4 VIP, long-lived imbalance.
5. **The drain time is set by the longest request you will not cut off,** and requests in flight
   are biased toward the long ones. If one kind of request forces a drain far longer than the rest,
   take that request off the synchronous path.
6. **Shutdown order is deregister, wait, stop accepting, finish, close idle connections, exit.** In
   Kubernetes the wait is a preStop sleep, and it must fit inside the termination grace period
   together with the drain.
7. **Long-lived connections never rebalance on their own in useful time.** After `sync-gw` scaled
   from 27 to 33 instances, the old instances needed about six hours to come within 5% of the
   target, and zone skew kept the oldest at 19,800 two hours in. Scale before you need it.
8. **Make connections end: maximum connection age with jitter.** Six hours ± 20% bounds Sync's
   rebalancing at 7.2 hours for about 19 extra reconnects per second; the jitter stops connections
   opened together from expiring together.
9. **Jitter is a capacity decision.** Losing one `sync-gw` instance is 6,364 reconnects per second
   without jitter and 424 with 30 seconds of it; losing all of them needs about 7 minutes of spread,
   plus exponential backoff with full jitter on failure.
10. **Retries multiply across layers.** Three layers of three attempts is 27 attempts per action;
    retry at one layer, only for idempotent work, under a budget.
11. **Heartbeats must beat the shortest idle timeout on the path,** including the ones on customers'
    networks you do not control; the operating system's default TCP keep-alive is far too slow to
    help.

Next: [09-tls-termination-and-security-at-the-load-balancer.md](09-tls-termination-and-security-at-the-load-balancer.md),
which looks at the most expensive thing that happens when a connection opens — the TLS handshake —
and at the load balancer's role as the system's security boundary.
