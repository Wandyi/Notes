# Connections, Timeouts, Keep-Alive, and Draining — Where Requests Die Between Two Healthy Things

Most `502` and `504` errors in a well-run fleet do not come from anything being broken. They come from
two healthy components that disagree about *time*. The application thinks an idle connection should
be closed after 5 seconds; the load balancer thinks it is good for 60. CloudFront gives up on a slow
request after 30 seconds and retries it; the application keeps working on the first copy for another
40. A scale-in removes an instance while 160 requests are still running on it. Every component passes
its health checks throughout, and users still see errors.

This doc is about those disagreements. It starts with a fact that changes how you read every error
code that follows — **an Application Load Balancer holds two separate connections for every request,
one on each side of it** — and then works through the timers on each connection, the order they must
be set in, what happens to requests in flight when a target leaves, and why connections that last for
minutes or hours defeat both load balancing and autoscaling. The collection's seventh thesis is the
destination:

> **L4 balances connections, L7 balances requests** — and long-lived connections defeat both scaling
> and balancing until you make them end.

The running examples are Riverbend's `recommendations-api` (Node.js), `order-export`, `catalog-search`
and `checkout-api` behind `rb-public-alb`, CloudFront in front of it, and Waypoint's 900,000 WebSockets.
Numbers come from [doc 01](01-the-running-systems-and-their-numbers.md).

## Two connections, not one

When a browser talks to Riverbend through `rb-public-alb`, there is no single TCP connection from the
browser to a `checkout-api` pod. The ALB node **terminates** the client's connection — the TCP and TLS
session end at the ALB — reads the HTTP request, chooses a target, and sends the request over a
*different* connection that the node holds to that target. The first is the **front-end connection**;
the second is the **back-end connection**.

The ALB keeps back-end connections open after a request finishes and reuses them for later requests,
including requests from completely different clients. This is **connection reuse** (or keep-alive on
the back end), and it is why a target behind an ALB sees far fewer new connections than there are
clients. A Network Load Balancer does none of this: it forwards packets of one flow to one target, so
the client's connection *is* the target's connection (unless the NLB terminates TLS, in which case it
still keeps a one-to-one mapping per client connection).

The diagram shows both. Look at where each connection ends:

```mermaid
flowchart LR
    subgraph L7["ALB, layer 7"]
        B1["Browser A"] -->|"front-end conn 1\nTLS ends here"| AN["ALB node"]
        B2["Browser B"] -->|"front-end conn 2"| AN
        AN -->|"back-end conn X\nreused for A and B"| P1["checkout-api pod"]
        AN -->|"back-end conn Y"| P2["checkout-api pod"]
    end
    subgraph L4["NLB, layer 4"]
        S1["Seller integration"] -->|"one TCP flow\nend to end"| NN["NLB node\nforwards packets"]
        NN --> G1["partner-gateway pod"]
    end
```

Everything in this doc follows from the left half. Each of the two connections has its own timers,
and the ALB is a *client* on one of them and a *server* on the other. The errors it returns describe
which side failed:

| Code | Meaning in connection terms |
|---|---|
| `502` | The back-end connection failed mid-request — the target reset or closed it, or sent something unparseable |
| `503` | No target to send to (none registered, or capacity problem at the ALB itself) |
| `504` | The back-end side timed out — could not connect within 10 s, or no response before the idle timeout |
| `460` | The client closed its front-end connection before the ALB could respond |
| `408` | The client did not send its request within the idle timeout |

## The timers on each connection

### The idle timeout

The ALB's **idle timeout** is the time a connection may carry no data in either direction before the
ALB closes it. The default is **60 seconds** (configurable from 1 to 4,000). It applies to both the
front-end and the back-end connections. Two consequences:

- A **request that receives no bytes for 60 seconds fails**. If a target takes 70 seconds to compute
  a response and sends nothing meanwhile, the ALB gives up at 60 seconds and returns `504`. The idle
  timeout is the ALB's effective request timeout, even though it is not called that.
- An **idle back-end connection is closed by the ALB at 60 seconds**, unless the target closes it
  first. Whether the target closes it first is the subject of `C-01`, the most common cause of
  unexplained `502`s.

### The client keep-alive duration

Separately, the ALB has an **HTTP client keep-alive duration** — the maximum lifetime of a front-end
connection regardless of activity, **3,600 seconds** by default (60 seconds to 7 days). When it
expires, the ALB closes the connection gracefully at the next request (a `Connection: close` header on
HTTP/1.1, a `GOAWAY` frame on HTTP/2). This matters for long-lived clients like mobile apps and
CloudFront, because it is the only thing that forces them to reconnect — and reconnecting is how
traffic moves to new ALB nodes (`C-05`).

### The target's own idle timeout

Every HTTP server has its own idle (keep-alive) timeout for connections it accepts, and the defaults
vary wildly:

| Server | Default keep-alive idle timeout | Shorter than the ALB's 60 s? |
|---|---|---|
| Node.js `http.Server` (`keepAliveTimeout`) | 5 s | **yes** |
| Gunicorn (`--keep-alive`) | 2 s | **yes** |
| Apache httpd (`KeepAliveTimeout`) | 5 s | **yes** |
| Go `net/http` (`IdleTimeout`) | falls back to `ReadTimeout`; unlimited if both are 0 | **yes, if you set `ReadTimeout` below 60 s** |
| nginx (`keepalive_timeout`) | 75 s | no |
| Java servers | depends on framework and version | check yours |

The rule that follows is short, and it is the single most valuable setting in this doc:

> **On every connection, the side that accepts the connection must keep it idle longer than the side
> that opened it.** Behind an ALB with a 60-second idle timeout, set the target's keep-alive idle
> timeout to at least **65 seconds**.

## The keep-alive race, and why it produces 502s

Here is what goes wrong when the rule is broken. Riverbend's `recommendations-api` runs Node.js with
the default `keepAliveTimeout` of 5 seconds. Follow one back-end connection through the sequence:

```mermaid
sequenceDiagram
    participant C as Browser
    participant A as ALB node
    participant T as recommendations-api, Node.js
    A->>T: request 1 on back-end conn X
    T-->>A: 200 OK, conn X stays open
    Note over A: ALB believes conn X is reusable for 60 s
    Note over T: conn X idle, Node closes it at exactly 5.000 s
    T->>A: FIN on conn X at 5.000 s
    C->>A: request 2 arrives at 5.000 s
    A->>T: request 2 sent on conn X before the FIN is processed
    T-->>A: RST, the socket is already closed
    A-->>C: 502 Bad Gateway
    Note over A: access log shows elb_status 502, target_status dash
```

The window is small — the time between the server sending its `FIN` and the ALB node processing it,
around a millisecond inside one zone — so most reuses succeed. But it is hit thousands of times a day,
because every idle connection reaches 5 seconds and is closed by the server, and some fraction of
those closes collide with a reuse.

The surprising signature is *when* it happens. At peak, `recommendations-api` is busy enough that
every back-end connection is reused within milliseconds and almost never sits idle for 5 seconds, so
the server rarely closes anything. At 04:00, traffic is about a tenth of peak and connections sit idle
constantly, so the server is closing connections constantly, and the collisions climb. Riverbend's
measured 502 rate by time of day, against request rate:

```mermaid
xychart-beta
    title "recommendations-api: 502s per 10,000 requests vs traffic"
    x-axis ["00:00", "03:00", "04:00", "06:00", "09:00", "12:00", "15:00", "18:00", "20:00", "22:00"]
    y-axis "502 per 10k requests" 0 --> 35
    bar [14, 27, 31, 22, 8, 5, 4, 3, 2, 6]
    line [10, 4, 3, 5, 14, 19, 22, 28, 31, 24]
```

The bars are 502s per 10,000 requests; the line is traffic in hundreds of requests per second, scaled
to fit. The two move in opposite directions. **An error rate that rises when traffic falls is almost
always a timer problem, not a capacity problem.**

The fix is two lines in Node.js — the second because Node will otherwise close the connection when
its header timer fires, which recreates the race:

```javascript
const server = app.listen(8080);
server.keepAliveTimeout = 65_000;   // longer than the ALB's 60 s idle timeout
server.headersTimeout   = 66_000;   // must exceed keepAliveTimeout
```

## The timeout chain, and the two rules it must obey

A Riverbend request passes through several timers: the browser's own request timeout, CloudFront's
origin timeouts, the ALB's idle timeout, the application's handler deadline, and the application's
timeouts to its own dependencies. They must be set in a particular order, and there are **two
orderings, pointing in opposite directions**, because they protect against different things.

**Rule 1 — request deadlines shrink as you go deeper.** The deeper component must give up first, so
it can return a meaningful error to the layer above *before* the layer above gives up and returns a
generic one. If `checkout-api` waits 45 seconds for the payment provider while CloudFront gives up at
30, the user sees CloudFront's generic `504`, retries, and `checkout-api` is still working on the
first attempt — which might succeed (`C-09`).

**Rule 2 — idle timeouts grow as you go deeper.** For connection reuse, the accepting side must
outlast the opening side, as derived above. CloudFront opens connections to the ALB, so CloudFront's
origin keep-alive (5 s by default) must be shorter than the ALB's idle timeout (60 s), which must be
shorter than the target's (65 s).

Riverbend's chain after it was fixed, both rules on one picture. Read the top row left to right for
deadlines (getting shorter) and the bottom row for idle timeouts (getting longer):

```mermaid
flowchart LR
    subgraph D["Request deadlines: each inner layer gives up first"]
        direction LR
        d1["Browser fetch\n20 s"] --> d2["CloudFront origin\nresponse timeout 15 s"] --> d3["checkout-api handler\ndeadline 10 s"] --> d4["payments call\n4 s"] --> d5["orders-db\nstatement_timeout 3 s"]
    end
    subgraph K["Idle keep-alive: each accepting side outlasts the opener"]
        direction LR
        k1["CloudFront origin\nkeep-alive 5 s"] --> k2["ALB idle timeout\n60 s"] --> k3["checkout-api server\nidle 65 s"]
    end
```

The ALB's idle timeout appears only in the second row, deliberately. It is not a good request
deadline, because it is reset by any byte — a response that trickles one byte every 50 seconds never
hits it — and it is one setting for the whole load balancer, not per route. Use it as a backstop and
set real deadlines in the application.

⚠️ **Retries multiply across layers.** The ALB does not retry a request that failed at a target. But
nearly everything else does, and the multiplication is worse than people expect:

```
Browser or mobile SDK:     up to 3 attempts   (1 + 2 retries)
CloudFront to origin:      up to 3 attempts   (GET/HEAD, connection-attempts setting, default 3)
checkout-api to payments:  up to 3 attempts   (client library default)

Worst case on the deepest dependency: 3 × 3 × 3 = 27 attempts for one user action
```

Twenty-seven attempts against a dependency that was slow to begin with is how a slowdown becomes an
outage ([doc 16](16-coupled-loops-and-metastable-failures.md), `F-02`). Retry at one layer, with a
budget — Riverbend caps retries at 10% of requests per client — and make the retried operation
idempotent.

## What happens to requests in flight when a target leaves

Targets leave constantly: every scale-in, every deploy, every instance refresh, every Spot
interruption, every Karpenter consolidation. Each departure has requests running on it. What happens
to those requests is decided by **deregistration**.

When a target is deregistered — by you, by an Auto Scaling group, or by the AWS Load Balancer
Controller in Kubernetes — it enters the `draining` state. The load balancer **stops sending it new
requests** immediately, but **lets requests already in progress finish**, for up to the target
group's **deregistration delay** (300 seconds by default, 0 to 3,600). If the target has no in-flight
requests and no open connections, deregistration can complete early; otherwise it waits up to the
full delay, then closes what is left. Draining is the mechanism that makes departures invisible to
users — *if* the target stays alive and serving until draining ends.

On an EC2 Auto Scaling group with an attached target group, the group does the ordering for you on
scale-in: it deregisters the instance, waits for draining, and only then terminates it. A
**termination lifecycle hook** adds a pause where your own code can run — flushing logs, uploading
state — before the instance is terminated ([doc 11](11-ec2-auto-scaling-groups-in-depth.md)). The
sequence for a `catalog-search` scale-in:

```mermaid
sequenceDiagram
    participant ASG as rb-catalog-search ASG
    participant TG as Target group
    participant I as Instance i-0c41
    participant H as Hook handler, Lambda
    ASG->>TG: DeregisterTargets i-0c41
    TG->>TG: i-0c41 enters draining, no new requests
    Note over I: in-flight searches finish, p99.9 is 2 s
    TG-->>ASG: draining complete after 30 s delay
    ASG->>I: lifecycle state Terminating Wait
    ASG->>H: EventBridge event, termination hook
    H->>I: run flush-metrics via SSM
    H->>ASG: complete-lifecycle-action CONTINUE
    ASG->>I: terminate
```

### Choosing the deregistration delay

The default 300 seconds is a safe guess for a load balancer that knows nothing about your requests,
and it is far too long for most request/response services. The right value is your **longest normal
request plus margin**. `catalog-search`'s p99.9 is 2 seconds, so Riverbend uses 30 seconds.

Too long costs time on every departure, and departures are routine. Work it out for an instance
refresh of `catalog-search` — replacing every instance with a new launch template — at 14:00, when the
group runs 20 instances and the minimum healthy percentage is 90%:

```
Instances replaced per batch      20 × (100% − 90%) = 2
Batches                           20 ÷ 2 = 10
Launch to healthy (doc 01)        0:45 launch + 1:30 boot + 4:00 index + 0:20 health = 6:35 = 395 s

Per batch with 300 s delay        300 + 395 = 695 s     × 10 = 6,950 s ≈ 1 h 56 min
Per batch with  30 s delay         30 + 395 = 425 s     × 10 = 4,250 s ≈ 1 h 11 min
```

The simplification — instance warm-up and checkpoints add more — does not change the conclusion: the
default delay adds about **45 minutes** to every fleet replacement and nothing to safety. On a
`catalog-search` batch it looks like this:

```mermaid
gantt
    title One instance-refresh batch of catalog-search
    dateFormat mm:ss
    axisFormat %M:%S
    section 300 s delay
    Draining, mostly idle waiting :a1, 00:00, 300s
    Launch to healthy :a2, after a1, 395s
    section 30 s delay
    Draining :b1, 00:00, 30s
    Launch to healthy :b2, after b1, 395s
```

Too short is worse: requests are cut off mid-flight. For Kubernetes the delay must also fit inside
the pod's shutdown window, or the pod exits while the ALB still sends it traffic — `I-01` in
[doc 10](10-load-balancing-on-eks-aws-load-balancer-controller.md) is that race in full.

## Long-lived connections defeat balancing and scaling

Everything so far assumed connections carry many short requests. Some do not. A **WebSocket**
upgrades an HTTP connection into a two-way channel that stays open for as long as the app is open.
A **gRPC stream** or a long **server-sent events** response does the same. Through an ALB, each of
these is pinned to one target for its whole life; through an NLB, every TCP connection is pinned to
one target regardless of protocol (`L-02` and `N-04` in
[doc 04](04-network-and-gateway-load-balancers.md)).

Two consequences follow, and Waypoint has both at scale: about **900,000** persistent WebSockets
from driver and rider apps, spread across 300 targets — 3,000 connections per target.

**Scale-out does not rebalance.** Adding 30 targets does nothing for the 900,000 existing connections;
the new targets only receive *new* connections. Waypoint's apps reconnect naturally — network
changes, app restarts — about every 40 minutes on average, so:

```
New connections per second     900,000 ÷ (40 × 60 s) = 375 /s
Spread over 330 targets        375 ÷ 330 ≈ 1.14 new connections per target per second
Fair share after scale-out     900,000 ÷ 330 = 2,727 connections per target
Time for a new target to fill  2,727 ÷ 1.14 ≈ 2,400 s ≈ 40 minutes
```

**Rebalancing takes about one connection lifetime.** Scaling out to relieve hot targets helps 40
minutes later, which for a spike is never.

**Scale-in and deploys cause reconnect storms.** Deploying in 10% batches closes 30 targets' 90,000
connections at once. If every app reconnects immediately:

```
Reconnects in ~1 second                       90,000
ALB new-connection LCUs for that second       90,000 ÷ 25 = 3,600 LCU
session-service token checks                  90,000/s against a normal 1,500/s = 60×
```

Spread the same 90,000 reconnects over 30 seconds with random jitter and the peak is 3,000 per
second: 120 LCU and twice `session-service`'s normal load. The chart shows both, as new connections
per second over the first 35 seconds after a batch closes:

```mermaid
xychart-beta
    title "Waypoint reconnects per second after a 30-target batch closes"
    x-axis ["0 s", "5 s", "10 s", "15 s", "20 s", "25 s", "30 s", "35 s"]
    y-axis "new connections per second" 0 --> 100000
    bar [90000, 0, 0, 0, 0, 0, 0, 0]
    line [3000, 3000, 3000, 3000, 3000, 3000, 3000, 0]
```

The bars are immediate reconnects; the line is jittered reconnects. The total is the same 90,000; the
peak differs by 30×. `C-04` has the full fix, which combines client jitter with servers that end
connections on purpose.

## Clients that cache DNS

The last connection problem lives in the client. An ALB's DNS name resolves to node addresses, with
a 60-second TTL, and **the set of addresses changes**: AWS adds nodes as traffic grows, replaces nodes
during maintenance, and withdraws a zone's addresses during a zonal shift
([doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)). A client that resolves once and holds
the answer indefinitely is blind to all three. The JVM is the usual case: with a security manager
installed it caches DNS answers forever by default (`networkaddress.cache.ttl` of `-1`), and many
older application-server images install one. Connection pools that never close their connections have
the same effect even when DNS is re-resolved, because an open connection never resolves anything.

## The failure catalogue

### C-01 · Backend keep-alive shorter than the ALB idle timeout → intermittent 502s

**What you see.** A low, steady rate of `502`s on one target group — 0.02% at peak, rising to about
0.3% overnight — with no deploys, healthy targets, and nothing in the application's error log, because
the application never saw those requests.

**Mechanism.** The keep-alive race above: `recommendations-api` closes idle connections at 5 seconds;
the ALB reuses them for up to 60. The rate rises as traffic falls because idle connections are more
common at low traffic.

**Confirm it.** In the access logs, these 502s have a target address but no target status, and they
cluster on targets running the short-timeout server:

```sql
SELECT target_ip, count(*) AS n
FROM alb_logs
WHERE day = '2026/11/19' AND elb_status_code = 502 AND target_status_code = '-'
  AND request_url LIKE '%/api/recommendations%'
GROUP BY target_ip ORDER BY n DESC LIMIT 10;
```

Then check the server's setting: in Node.js, log `server.keepAliveTimeout` at startup.

**Recover.** Raise the application's keep-alive idle timeout above 60 seconds and roll it out; the
502s stop as new pods take traffic.

**Prevent.** Make "target idle timeout > load balancer idle timeout" a platform default in every
service template and test it: a CI check that starts the server and asserts its keep-alive setting.

### C-02 · Target slower than the idle timeout → 504s and retry amplification

**What you see.** Sellers downloading large order exports get `504` after exactly 30 or 60 seconds,
and the export service's CPU shows the same export being generated two or three times.

**Mechanism.** `order-export` builds a CSV in memory and sends nothing until it is complete — 70 to
200 seconds for the largest sellers. CloudFront's origin response timeout (30 seconds by default)
fires first; CloudFront can retry a `GET` against the origin, and the seller's browser retries too.
Each retry starts another full export:

```mermaid
sequenceDiagram
    participant S as Seller browser
    participant CF as CloudFront
    participant A as rb-public-alb
    participant E as order-export
    S->>CF: GET /exports/orders.csv
    CF->>A: attempt 1
    A->>E: attempt 1, export starts
    Note over CF: 30 s, origin response timeout
    CF->>A: attempt 2
    A->>E: attempt 2, second export starts
    Note over CF: 60 s, timeout again
    CF-->>S: 504
    S->>CF: user clicks again
    Note over E: three exports running for one seller, none delivered
```

**Confirm it.** Access logs with `target_processing_time` near the timeout value and `elb_status_code`
504, multiple identical requests from the same client within seconds, and CloudFront logs with
`x-edge-result-type` of `Error`.

**Recover.** Raise CloudFront's origin response timeout on that cache behaviour and disable retries for
it while you fix the design.

**Prevent.** Do not hold a request open for work that takes minutes. Return `202 Accepted` with a job
ID, generate the export asynchronously, and let the client poll or receive a link; or stream the
response so bytes flow continuously. Make the export idempotent per seller and day so a retry joins
the existing job.

### C-03 · Scale-in or a deploy drops in-flight requests

**What you see.** A small burst of `502`s or client-side connection resets at every scale-in and every
rolling deploy — at Riverbend, about 160 failed requests each time a `catalog-search` instance left
the group.

**Mechanism.** The instance stopped serving before its in-flight requests were finished. A team had
set the target group's deregistration delay to 0 "to make deploys faster". With a 0-second delay
there is no draining at all: the group deregistered the instance and terminated it in the same
moment, and the operating system's shutdown stopped the Java service with requests still running. At 169 req/s with about a second of in-flight work per request, roughly 160
requests are running on an instance at any moment.

**Confirm it.** Correlate `502` bursts with ASG scale-in activities or deploy timestamps, and read the
attribute:

```bash
aws elbv2 describe-target-group-attributes --target-group-arn "$TG_ARN" \
  --query "Attributes[?Key=='deregistration_delay.timeout_seconds']"
```

**Recover.** Set the delay to the longest normal request plus margin (30 seconds for `catalog-search`).

**Prevent.** Keep the delay above the p99.9 request duration, keep the application serving until it
receives its termination signal *after* draining, and on EKS follow the preStop and grace-period
ordering in doc 10 (`I-01`).

### C-04 · Long-lived connections do not rebalance; scale-in triggers a reconnect storm (Waypoint)

**What you see.** Two symptoms of one cause. After a scale-out, the old targets stay hot for tens of
minutes while new ones idle. During a deploy or scale-in, `NewConnectionCount` spikes, TLS handshake
CPU and `session-service` load jump, and a fraction of drivers see "reconnecting" in the app.

**Mechanism.** WebSockets are pinned to the target that accepted them. New targets fill only at the
rate of natural reconnects (about 40 minutes to reach fair share), and closing a batch of 30 targets
sends 90,000 clients back simultaneously unless they wait a random interval first.

**Confirm it.** Per-target `ActiveConnectionCount` (or connections reported by the application) that
stays uneven after a scale-out, and `NewConnectionCount` spikes aligned with deploy batches.

**Recover.** Slow the deploy: smaller batches and a pause between them. Temporarily raise
`session-service` capacity before resuming.

**Prevent.** Three changes, all needed:

- **Clients reconnect with jitter and exponential backoff** — a random delay of 0–30 seconds on the
  first attempt, doubling after failures.
- **Servers drain deliberately.** On deregistration, close connections gradually across the draining
  window — for a 120-second delay, about 1/120 of them per second — with a close message that tells
  the client to reconnect, so the load balancer routes them to other targets.
- **Servers impose a maximum connection age** with jitter — Waypoint uses 15 minutes ± 3 — so a
  scale-out rebalances in about 15 minutes instead of 40, and no connection lives through more than a
  few deploys.

### C-05 · Clients cache DNS and pin to old load balancer node addresses

**What you see.** After a large traffic increase, or after AWS replaces load balancer nodes, one
internal client — Riverbend's Java `settlement-batch` job calling the internal ALB — starts failing
with connection timeouts, while everything else is fine. Or, in a load test, all the load lands on two
or three ALB nodes and the test reports a much lower ceiling than production sees.

**Mechanism.** The JVM resolved the ALB's name once and kept the answer for the life of the process.
When the node behind one of those addresses was replaced, the job kept connecting to an address that
no longer served it. In the load-test variant, a few load generators each resolved once and never
saw the nodes the ALB added in response to the load, so the test measured a few nodes, not the ALB.

**Confirm it.** Compare the addresses the client is connected to (`ss -tn dst <port>` on the host, or
the client's own connection metrics) with a fresh `dig +short` of the load balancer name. Check the
JVM setting:

```bash
java -XshowSettings:properties -version 2>&1 | grep -i networkaddress
grep -r networkaddress.cache.ttl $JAVA_HOME/conf/security/java.security
```

**Recover.** Restart the client — it re-resolves on start.

**Prevent.** Set `networkaddress.cache.ttl=60` explicitly in every JVM image. Give HTTP connection
pools a maximum connection lifetime (Riverbend uses 5 minutes) so clients re-resolve and redistribute
regularly. Run load tests from many generators that re-resolve DNS.

### C-06 · The default 300-second deregistration delay makes every deploy and scale-in slow

**What you see.** Instance refreshes take about two hours; rolling deploys on EKS sit for minutes with
pods in `Terminating`; scale-in leaves instances running (and billed) for five minutes after the group
decided to remove them.

**Mechanism.** The arithmetic above: 300 seconds of draining per batch, most of it waiting on
connections that carry no requests. For `catalog-search` the default adds about 45 minutes to a fleet
replacement. It also slows *response* to problems — rolling back a bad release takes as long as
rolling it out.

**Confirm it.** ASG activity history (`Waiting for ELB connection draining`) and the
`deregistration_delay.timeout_seconds` attribute on every target group:

```bash
for tg in $(aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupArn' --output text); do
  printf '%s ' "${tg##*/targetgroup/}"
  aws elbv2 describe-target-group-attributes --target-group-arn "$tg" \
    --query "Attributes[?Key=='deregistration_delay.timeout_seconds'].Value" --output text
done
```

**Recover.** Lower the delay; it applies to subsequent deregistrations.

**Prevent.** Set the delay per target group from measured request duration: 30 seconds for
request/response services, longer only for services with genuinely long requests or with deliberate
connection draining (`C-04`).

### C-07 · Raising the idle timeout to 4,000 seconds to "fix" 504s

**What you see.** After someone raised `rb-public-alb`'s idle timeout from 60 to 4,000 seconds to stop
`order-export`'s `504`s, the exports still fail (CloudFront's 30-second timeout fires first), and two
new problems appear: a hung `checkout-api` pod now holds requests for over an hour instead of a minute,
and `ActiveConnectionCount` quadruples.

**Mechanism.** The idle timeout is one setting for the whole load balancer. Raising it for one slow
route changes it for all 64 routes. Idle client connections that would have closed at 60 seconds now
stay open for up to 4,000, so the active connection count grows — from about 96,000 to over 400,000 —
and every target that hangs now holds its callers far longer before anything gives up. And it did not
help, because the binding timer was CloudFront's, not the ALB's (`C-02`).

**Confirm it.** The attribute history in CloudTrail (`ModifyLoadBalancerAttributes`) and the
`ActiveConnectionCount` step change at that time.

**Recover.** Set it back to 60 seconds.

**Prevent.** Fix slow routes with the asynchronous pattern in `C-02`, not with the load balancer.
Treat the idle timeout as a backstop for dead connections, and keep it short.

### C-08 · NAT gateway port exhaustion when scaled-out targets open connections to one destination

**What you see.** During the evening peak, `shipping-quotes` calls to a carrier's rate API start failing
with connection timeouts, only after the service has scaled out, and the NAT gateway's
`ErrorPortAllocation` metric is non-zero.

**Mechanism.** A NAT gateway can hold about 55,000 simultaneous connections to each unique
destination (address, port and protocol). The carrier's API is a single address. To save cost, a team
had routed all three zones' private subnets through one NAT gateway. `shipping-quotes` scales to 60
pods at peak, and each pod's HTTP client keeps up to 1,000 idle connections to the carrier:

```
60 pods × up to 1,000 pooled connections = 60,000 simultaneous connections to one destination
NAT gateway limit per unique destination  ≈ 55,000
```

Below about 55 pods it works; above it, new connections cannot get a port. Autoscaling *caused* the
failure by adding pods.

**Confirm it.** CloudWatch `ErrorPortAllocation` and `ActiveConnectionCount` on the NAT gateway, and
the pod count at the time the errors began.

**Recover.** Cap the client's per-host pool (for example to 50 connections per pod) and roll it out;
this both frees ports and lowers the carrier's connection load.

**Prevent.** Size per-host connection pools so `max pods × pool size` stays well below 55,000 for any
single destination, run one NAT gateway per zone (which also avoids inter-zone charges and a single
point of failure), and alarm on `ErrorPortAllocation` above zero.

### C-09 · Inner timeouts longer than outer ones, so work continues after the user has gone

**What you see.** A customer double-charge investigation finds two payment authorisations for one
order, 31 seconds apart. Access logs show CloudFront returned `504` to the first request at 30
seconds; the customer retried; both requests eventually reached the payment provider.

**Mechanism.** `checkout-api` called the payment provider with a 45-second timeout, longer than
CloudFront's 30-second origin response timeout. The first request was still waiting on the provider
when CloudFront gave up. The user's retry started a second checkout, and both completed. Rule 1 was
broken — the inner deadline was longer than the outer one — and the operation was not idempotent.

**Confirm it.** For a sample of `504`s, look for the same order or cart ID appearing again within the
next minute, and for `target_processing_time` values that continue past the CloudFront timeout.

**Recover.** Reverse duplicate authorisations; lower the inner timeout immediately.

**Prevent.** Set deadlines decreasing inward (the timeout chain above), propagate the remaining
deadline to downstream calls rather than giving each call its own fixed timeout, cancel downstream
work when the caller disconnects, and protect any operation that moves money with an idempotency key
(Riverbend's [Payments collection](../Payments/03-the-api-and-idempotency.md) covers that design).

## What to take away

1. **An ALB holds two connections per request** — front-end to the client, back-end to the target —
   and it is a client on one and a server on the other. `502` and `504` describe the back-end side.
2. **The accepting side must keep idle connections longer than the opening side.** Behind a 60-second
   ALB idle timeout, set the target's keep-alive idle timeout to at least 65 seconds. Node.js,
   Gunicorn and Apache default to 2–5 seconds.
3. **An error rate that rises when traffic falls is a timer problem**, most often the keep-alive race.
4. **Two orderings govern the timeout chain:** request deadlines shrink as you go deeper, idle
   timeouts grow as you go deeper. Retries multiply across layers — 3 × 3 × 3 = 27 — so retry at one
   layer with a budget.
5. **Draining makes departures invisible only if the target keeps serving until draining ends.** Set
   the deregistration delay from measured request duration — 30 seconds for `catalog-search` — not
   the 300-second default, which adds about 45 minutes to a fleet replacement.
6. **Long-lived connections are pinned to their target.** Scale-out rebalances only as fast as
   connections end (about 40 minutes for Waypoint), and closing a batch at once creates a reconnect
   storm (90,000 in a second, 3,600 LCU). Jitter reconnects, drain gradually, and cap connection age.
7. **Clients must re-resolve and reconnect.** Set `networkaddress.cache.ttl` explicitly and give
   connection pools a maximum lifetime, or clients stay attached to load balancer nodes that have
   moved on.
8. **Scaling out multiplies connections.** Pool size × maximum replicas is a number to check against
   every limit it meets — a NAT gateway's 55,000 per destination, a database's `max_connections`
   (`F-03`).
