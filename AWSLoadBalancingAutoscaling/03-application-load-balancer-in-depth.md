# The Application Load Balancer in Depth — Rules, Routing Algorithms, Status Codes and How It Scales

Doc 02 drew the ALB as a fleet of AWS-operated proxy nodes, one set per Availability Zone, found by
clients through DNS. This doc opens that box. It covers the objects you configure (listeners,
rules, target groups), the three algorithms an ALB can use to pick a target and the very different
failure each one has, the status codes the ALB generates *itself* and what each one is telling you,
and how an ALB grows — including the uncomfortable fact that AWS does not tell you how fast.

The ALB is the most configured and least understood component in most AWS estates. Teams set it up
once from a module, accept the defaults, and meet its behaviour for the first time during an
incident: a 502 that the application never logged, a new instance that is overwhelmed and starts failing the moment it
joins, a canary that cannot be rolled back, a traffic spike that produces errors before a single
target is busy. Each of those is a default doing exactly what it was designed to do.

All examples use `rb-public-alb`, Riverbend's internet-facing ALB behind CloudFront: 18,000
requests per second at origin peak, 2,100 at trough, 14 KB per request, 64 listener rules, 52
target groups. Doc 01 derives those numbers.

## The objects, and what each one owns

An ALB is configured as a small tree of objects. Getting the ownership right matters because every
setting lives on exactly one of them, and people routinely look for a setting on the wrong one.

- The **load balancer** owns its subnets (and therefore which zones it has nodes in), its security
  groups, its scheme, its idle timeout, its access logs, and load-balancer-wide HTTP behaviour such
  as how it treats `X-Forwarded-For` and malformed headers.
- A **listener** owns a port and protocol (HTTPS on 443), the certificates for that port, the TLS
  security policy, and an ordered list of rules.
- A **rule** owns a **priority** (a number from 1 to 50,000; lower is evaluated first), up to five
  **conditions** (host header, path pattern, HTTP header, method, query string, source IP), and an
  **action**: forward to one or more target groups (with weights), redirect, return a fixed
  response, or authenticate the user with an OpenID Connect provider or Amazon Cognito first. Every
  listener also has a **default rule** that matches anything no other rule matched.
- A **target group** owns the targets, the protocol and protocol version used to talk to them, the
  health check, the routing algorithm, slow start, stickiness and the deregistration delay.
- A **target** is an instance, an IP address or a Lambda function, registered on a port.

```mermaid
flowchart LR
    LB["rb-public-alb\nsubnets, SGs, idle timeout 60 s,\nXFF mode, access logs"] --> L443["Listener HTTPS 443\ncerts, TLS policy"]
    LB --> L80["Listener HTTP 80\nredirect to 443"]
    L443 --> R1["Rule p10\nhost api.riverbend.com\npath /checkout/*"]
    L443 --> R2["Rule p20\npath /api/search/*"]
    L443 --> RN["62 more rules"]
    L443 --> RD["Default rule\nfixed 404"]
    R1 --> TG1["TG checkout-api\nip targets, LOR,\nhealth /healthz"]
    R2 --> TG2["TG catalog-search\ninstance targets,\nround robin + slow start 180 s"]
    TG1 --> P1["12-60 pods"]
    TG2 --> I1["6-45 r7g.2xlarge"]
```

Read the diagram as a list of where to look. "Why did this request go there?" is a rule question.
"Why is this target getting more traffic than that one?" is a target group question. "Why did the
connection close after a minute of silence?" is a load balancer question. Three different objects,
three different `describe-*` calls.

## How rules are evaluated

When a request arrives on a listener, the node evaluates rules **in priority order, lowest number
first, and stops at the first rule whose conditions all match**. There is no "best match" and no
specificity ranking: `/api/*` at priority 5 beats `/api/search/*` at priority 20 for every search
request, because priority 5 is tried first and matches.

```mermaid
flowchart TD
    REQ["GET shop.riverbend.com/api/search/q?term=lamp"] --> P10{"p10: host api.riverbend.com\nAND path /checkout/*"}
    P10 -->|no| P20{"p20: path /api/search/*"}
    P20 -->|"yes — stop here"| TGS["forward to TG catalog-search"]
    P20 -.->|"never reached for\nthis request"| P30{"p30: path /api/*"}
    P30 -.-> TGA["forward to TG storefront-api"]
    P10 -->|yes| TGC["forward to TG checkout-api"]
    P30 -.->|no| DEF["default rule: fixed-response 404"]
```

Two practical consequences. First, **put specific rules at lower priority numbers than general
ones**, and leave gaps (10, 20, 30) so you can insert between them. Second, **the number of rules
matters for cost even when most never match**: AWS bills rule evaluations as the request rate
multiplied by the number of rules beyond the first ten free ones. At Riverbend's peak that is
18,000 × (64 − 10) = 972,000 rule evaluations per second, which at 1,000 per LCU is 972 LCU —
the largest of the four billing dimensions, as the LCU section below derives.

## Target types, and what changes with each

| Target type | You register | ALB connects to | Typical use | What to know |
|---|---|---|---|---|
| `instance` | EC2 instance ID + port | The instance's primary private IP | ASG fleets such as `catalog-search` | The ASG registers and deregisters instances for you |
| `ip` | An IP address + port | That IP directly | EKS pods, ECS tasks in `awsvpc` mode, on-premises IPs over Direct Connect | Each pod is a separate target, counted against the 1,000-targets-per-ALB quota |
| `lambda` | One Lambda function | Invokes the function | Low-traffic endpoints, webhooks | Request and response bodies limited to 1 MB (`A-07`) |

Riverbend uses `ip` targets for its 51 EKS target groups, which the AWS Load Balancer Controller
keeps in sync with pod IPs (doc 10), and one `instance` target group for `catalog-search`.

## Picking a target: three algorithms and the failure each one has

The routing algorithm is a target group attribute,
`load_balancing.algorithm.type`. There are three choices, and the choice is a trade-off with no
universally right answer — which is exactly why an interviewer asks about it.

**Round robin** (the default) sends requests to targets in turn. It ignores how busy a target is.
It is predictable and it is the only one of the three that supports slow start. Its weakness is
heterogeneity: if some requests take 5 ms and others 5 seconds, or some targets are slower than
others, round robin keeps sending each target the same number of requests, and the slow ones queue.

**Least outstanding requests** (LOR) sends each request to the target with the fewest requests
currently in flight from that ALB node. It adapts automatically to slow targets and expensive
requests — a target that is busy accumulates in-flight requests and receives fewer new ones. Its
weakness is the mirror image: a target that fails *fast* has almost nothing in flight, so it looks
like the least busy target and receives more traffic than anyone else (`A-02`).

**Weighted random** picks a target at random, weighted by a per-target weight. On its own it
behaves like a smoother round robin. Its value is **Automatic Target Weights** (ATW, ⚠ **version**
November 2023), switched on with `load_balancing.algorithm.anomaly_mitigation = on`: the ALB watches
each target's rate of HTTP 5xx responses and connection errors, flags targets whose rates are
anomalous compared with the rest of the group, and reduces their weight. That directly addresses
the gray failure that LOR makes worse.

```mermaid
flowchart TD
    Q["Choosing the routing algorithm"] --> W{"Does a new target need\na gentle ramp?\n(JVM, cold caches)"}
    W -->|yes| RR["Round robin + slow start\n(only combination that allows it)"]
    W -->|no| X{"Are request costs or\ntarget speeds uneven?"}
    X -->|no| RR2["Round robin"]
    X -->|yes| Y{"Is a fast-failing target\na realistic failure here?"}
    Y -->|"yes (shared dependency,\nbad config on one pod)"| WR["Weighted random +\nanomaly mitigation (ATW)"]
    Y -->|no| LOR["Least outstanding requests"]
```

⚠️ **Slow start cannot be combined with least outstanding requests or weighted random.** That makes
the choice a real trade-off for a service like `catalog-search`, which needs a ramp because of JVM
warm-up. Riverbend chose round robin with slow start there, and weighted random with anomaly
mitigation for `checkout-api`, where pods are warm within seconds but a single bad pod is the
failure they have actually had.

## Why least outstanding requests loves a broken target, derived

This is worth deriving because it is counter-intuitive and it is a real incident class.

**Little's law** says the average number of requests in flight at a server equals the arrival rate
multiplied by the time each request spends there: `L = λ × W`. Apply it to `checkout-api` at its
baseline of 640 requests per second across 12 pods:

```
Per pod arrival rate          λ = 640 / 12 ≈ 53 req/s
Normal time per request       W = 45 ms = 0.045 s
In flight on a healthy pod    L = 53 × 0.045 ≈ 2.4 requests
```

Now one pod loses its database connection pool and returns HTTP 500 in 2 ms for every request.
For that pod to look as busy as the others, it would need about 2.4 requests in flight:

```
Required arrival rate at the broken pod   λ = L / W = 2.4 / 0.002 = 1,200 req/s
Total arrival rate available               640 req/s
```

It can never get there — there is not enough traffic in the whole service to keep the broken pod
"busy". So at almost every decision the broken pod has the fewest requests outstanding, and LOR
picks it. In Riverbend's incident the broken pod received 58% of all `checkout-api` requests, and a
fault that should have cost 1 in 12 requests (8%) cost more than half.

```mermaid
xychart-beta
    title "Share of checkout-api requests with one pod failing in 2 ms"
    x-axis ["broken pod", "pod 2", "pod 3", "pod 4", "pod 5", "pods 6-12 each"]
    y-axis "% of requests" 0 --> 60
    bar [58, 3.8, 3.8, 3.8, 3.8, 3.8]
```

The fixes, in order of preference: weighted random with anomaly mitigation, which reduces the weight
of a target producing anomalous errors; making the health check catch the fault quickly (doc 05),
so the target leaves the group; and making failures slow rather than fast is *not* a fix — it
trades one outage for another.

## Slow start: giving a cold target a ramp

**Slow start** (`slow_start.duration_seconds`, 30 to 900 seconds, off by default) tells the ALB to
send a newly healthy target a linearly increasing share of requests over the duration, instead of
its full share immediately. It exists because "healthy" means "answers the health check", not "can
carry a full share at production latency".

`catalog-search` is the case. When an instance first reports ready, its JIT compiler has not yet
compiled the hot paths and its caches are empty. Riverbend measured its capacity at about **120
requests per second** at the moment it reports ready, climbing to **380** over about three minutes as
the hot paths compile and caches fill. At peak the ALB gives every target about 4,560 / 27 ≈ **169
requests per second**:

```
Without slow start, at t = 0 after healthy:
  offered load 169 req/s  ÷  cold capacity 120 req/s  =  141% of what it can carry

With slow start 180 s (linear ramp):
  t = 30 s   share 30/180 × 169 =  28 req/s   (cold capacity 120)  ✓
  t = 90 s   share 90/180 × 169 =  85 req/s   (warming, ~250)      ✓
  t = 180 s  full share       169 req/s   (warm capacity 380)      ✓
```

At 141% of its capacity the cold instance's queue grows without bound, its latency passes the 5-second
health check timeout, the ALB marks it unhealthy, and the next instance meets the same fate
(`A-03`, and the cascade version `F-04` in doc 16).

```mermaid
xychart-beta
    title "catalog-search new instance: offered load vs capacity, req/s"
    x-axis ["0 s", "30 s", "60 s", "90 s", "120 s", "150 s", "180 s"]
    y-axis "requests per second" 0 --> 400
    line [120, 150, 200, 250, 300, 350, 380]
    line [169, 169, 169, 169, 169, 169, 169]
    line [0, 28, 56, 85, 113, 141, 169]
```

The three lines are the instance's capacity as it warms (rising), the full share it would receive
without slow start (flat at 169), and the slow-start share (the ramp from zero). Without slow start,
the flat line sits above the capacity line for the first 40 or so seconds — that is the window in
which the instance's queue builds faster than it drains, latency climbs without limit, and its requests start timing out. With slow start, the ramp stays below capacity throughout.

## Stickiness

**Stickiness** (session affinity) makes the ALB send all requests from one client to the same
target, using a cookie. There are two kinds: **duration-based**, where the ALB issues its own cookie
`AWSALB` with a lifetime you set (default one day), and **application-based**, where the ALB follows
a cookie your application sets. Both are target group attributes (`stickiness.enabled`,
`stickiness.type`).

Stickiness exists for applications that keep session state in a target's memory. The cost is that
it **defeats both load balancing and scaling for existing sessions**: a new target receives only new
sessions, and an overloaded target keeps its users until their sessions end. `A-05` derives how
little relief a scale-out gives when most traffic is pinned. The real fix is to move the state out
(to ElastiCache or DynamoDB) and turn stickiness off.

There is a second, separate stickiness: **target group stickiness** on a forward action that splits
traffic across several target groups by weight. It pins a client to one *target group* — useful
for blue/green and canary releases, and the cause of `A-11`.

## Protocols: HTTP/1.1, HTTP/2 and gRPC

Clients can speak HTTP/1.1 or HTTP/2 to an ALB on an HTTPS listener. Separately, each target group
has a **protocol version** saying how the ALB talks to its targets: `HTTP1` (the default — the ALB
translates HTTP/2 from the client into HTTP/1.1 to the target), `HTTP2`, or `GRPC`. A gRPC target
group only accepts gRPC requests; anything else gets HTTP **464** from the ALB (`A-09`).

The crucial property for gRPC is that the ALB balances **each gRPC call** independently, even when
the client multiplexes thousands of calls over one HTTP/2 connection. That is why an ALB solves the
"new pods get no traffic" problem that an NLB creates for gRPC (`L-02` in doc 02).

## The headers an ALB adds, and which ones you can trust

The ALB adds three headers to every request it forwards. `X-Forwarded-For` carries client
addresses; `X-Forwarded-Proto` says whether the client used HTTP or HTTPS; `X-Forwarded-Port` says
which listener port. It also adds `X-Amzn-Trace-Id`, a request identifier that appears in the access
log, which is how you join an ALB log line to an application log line (doc 17).

`X-Forwarded-For` (XFF) is a comma-separated list. By default (`routing.http.xff_header_processing.mode
= append`) the ALB **appends** the address of whoever connected to it. Behind CloudFront, that is a
CloudFront edge server, and CloudFront itself has already appended the viewer's address. So a
request from a shopper at `203.0.113.50` reaches `checkout-api` with:

```
X-Forwarded-For: 203.0.113.50, 130.176.98.21
                 └ added by CloudFront  └ added by the ALB (CloudFront edge IP)
```

If the client sent its own `X-Forwarded-For: 10.0.0.1`, that value sits further left, and anyone
who reads "the first address" gets the attacker's choice (`A-08`). The rule: **count from the
right, skipping one entry per proxy you operate**. With CloudFront and an ALB, the shopper is the
second entry from the right. An XFF list longer than 30 addresses is rejected with **463**.

## The status codes an ALB generates itself

When an ALB returns an error, it is either passing on your target's response or generating one of
its own. The CloudWatch metrics separate them — `HTTPCode_Target_5XX_Count` versus
`HTTPCode_ELB_5XX_Count` — and the access log has both `elb_status_code` and `target_status_code`
(`-` or `-1` when the target never answered). Knowing which codes the ALB generates, and *where in
the request's life* each arises, turns a vague "we are seeing 5xx" into a diagnosis.

```mermaid
sequenceDiagram
    participant C as Client
    participant A as ALB node
    participant T as Target
    C->>A: opens connection, sends nothing for 60 s
    A-->>C: 408 Request Timeout (client too slow to send)
    C->>A: request with 31 X-Forwarded-For entries
    A-->>C: 463 (XFF list too long)
    C->>A: HTTP/1.1 request to a gRPC target group
    A-->>C: 464 (protocol not compatible with target group)
    C->>A: request, but target group has no registered targets
    A-->>C: 503 Service Unavailable
    C->>A: GET /checkout/cart
    A->>T: forwards on pooled connection
    T-->>A: TCP RST or malformed response
    A-->>C: 502 Bad Gateway
    C->>A: GET /orders/export
    A->>T: forwards
    Note over A,T: no response within the 60 s idle timeout
    A-->>C: 504 Gateway Timeout
    C->>A: GET /orders/export, then client gives up and closes
    Note over C,A: logged as 460 — the client left first
```

| Code | Generated when | First question to ask |
|---|---|---|
| 400 | Malformed request, or a header beyond the ALB's size limits | Did a client or a proxy change, or did a cookie grow? |
| 408 | Client did not send a complete request before the idle timeout | Slow clients, or idle timeout too short for uploads? |
| 460 | Client closed the connection before the ALB had a response | Is the client's timeout shorter than the target's latency? |
| 463 | More than 30 addresses in `X-Forwarded-For` | A proxy loop, or a client sending its own XFF |
| 464 | Request protocol incompatible with the target group's protocol version | HTTP/1.1 caller on a gRPC target group |
| 500 | Error inside the ALB, including some authentication-action failures | Recent rule or auth change? |
| 502 | Target reset or closed the connection mid-request, sent a malformed response, or (Lambda) returned an invalid or oversized response | Keep-alive mismatch (`C-01`)? Target crashing? |
| 503 | Target group has no registered targets | Deploy deregistered everything, or a rule points at an empty group |
| 504 | Target did not answer within the idle timeout, or the ALB could not connect within 10 s | Slow target (`C-02`), or security group / port wrong |
| 561 | Identity provider returned an error during an authenticate action | IdP outage or misconfiguration |

⚠️ An ALB returns **503 only when a target group has no registered targets at all**. When targets are
registered but every one of them is unhealthy, the ALB **fails open** — it sends traffic to all of
them anyway — and you see whatever they return. That design choice is the subject of `H-01` and
`F-01`.

## How an ALB scales, and what AWS does and does not promise

An ALB measures its own load and adds capacity — more nodes, larger nodes — in the zones that need
it. New nodes are published through the ALB's DNS name, which has a 60-second TTL, and old nodes
are drained and removed. Clients see the change only when they resolve the name again.

```mermaid
sequenceDiagram
    participant Cl as Clients (CloudFront origins)
    participant DNS as ELB DNS (TTL 60 s)
    participant Old as Existing ALB nodes
    participant New as New ALB nodes
    participant AWS as ELB control plane
    Cl->>Old: traffic rising
    Old->>AWS: utilisation reported
    AWS->>New: provision nodes in each zone (minutes)
    AWS->>DNS: publish new node IPs
    Cl->>DNS: re-resolve after TTL expires
    DNS-->>Cl: new set includes New
    Cl->>New: new connections spread across more nodes
    AWS->>Old: some nodes drained and retired later
```

What AWS publishes: that the ALB scales automatically, that the DNS TTL is 60 seconds, and that each
subnet needs at least eight free IP addresses for the ALB to scale into. What AWS does not publish:
**how fast**. Older guidance for the Classic Load Balancer suggested increasing traffic by no more
than about 50% every five minutes and asking AWS to "pre-warm" ahead of a known event. For this
collection the working assumption — labelled as an assumption, not a published figure — is that an
ALB absorbs a doubling of traffic over several minutes without trouble, and does not absorb a
hundredfold step in ten seconds.

### The LCU: how an ALB's size is measured and billed

A **Load Balancer Capacity Unit** (LCU) is AWS's unit of ALB work. It has four dimensions, and in
each hour you are billed for **the largest** of them:

| Dimension | One LCU equals |
|---|---|
| New connections | 25 new connections per second |
| Active connections | 3,000 active connections, sampled per minute |
| Processed bytes | 1 GB per hour (EC2, IP targets) — 0.4 GB per hour for Lambda targets |
| Rule evaluations | 1,000 rule evaluations per second, where evaluations = request rate × (rules − 10) |

Riverbend's peak hour, dimension by dimension:

```
New connections     1,150 /s ÷ 25                         =  46 LCU
Active connections  96,000 ÷ 3,000                        =  32 LCU
Processed bytes     18,000 req/s × 14 KB = 252 MB/s
                    252 MB/s × 3,600 s = 907 GB/h ÷ 1 GB   = 907 LCU
Rule evaluations    18,000 × (64 − 10) = 972,000 /s ÷ 1,000 = 972 LCU   ← billed
```

```mermaid
xychart-beta
    title "rb-public-alb peak hour, LCU by dimension (billed = max)"
    x-axis ["new connections", "active connections", "processed bytes", "rule evaluations"]
    y-axis "LCU" 0 --> 1000
    bar [46, 32, 907, 972]
```

Two lessons sit in that chart. Connections are tiny because CloudFront keeps long-lived, reused
connections to the origin — browsers connecting directly would make that bar far taller. And the
two big bars are close: cutting rules would make bytes the maximum and save only the difference
(doc 18 works out that cutting from 64 to 26 rules saves about $158 a month, not the $1,000 people
expect).

For Gateline, the LCU arithmetic is the whole problem. If the onsale traffic reached the ALB
directly, about 400,000 browsers each opening about two TLS connections within ten seconds would
mean:

```
New connections   400,000 × 2 / 10 s = 80,000 /s
                  80,000 ÷ 25        = 3,200 LCU — from the new-connection dimension alone
```

against an ALB that was serving 5,000 requests per second a minute earlier.

### LCU reservation: buying capacity ahead of time

⚠ **version** Since November 2024, you can reserve a minimum capacity for an ALB (and an NLB)
instead of asking AWS support to pre-warm it. You state the minimum in LCUs:

```bash
aws elbv2 modify-capacity-reservation \
  --load-balancer-arn "$GL_ONSALE_ALB_ARN" \
  --minimum-load-balancer-capacity CapacityUnits=3500

aws elbv2 describe-capacity-reservation --load-balancer-arn "$GL_ONSALE_ALB_ARN"
# shows the requested minimum and the state of the reservation in each zone
```

Three properties shape how you use it. The reservation **does not cap scaling** — the ALB still grows
above it. It is **not instant**: AWS fulfils requests first come, first served, depending on capacity
in each zone; most complete within an hour and some take a few hours. And you **pay for the reserved
LCUs** whether you use them or not, so you reserve for an event and remove the reservation after.

```mermaid
gantt
    title Gateline onsale — load balancer preparation
    dateFormat HH:mm
    axisFormat %H:%M
    section Day before
    Request LCU reservation 3500 :r1, 09:00, 30m
    Confirm reservation provisioned in all zones :r2, after r1, 3h
    section Onsale day
    Re-check reservation and quotas :c1, 08:00, 30m
    Scheduled scaling seat-service to 180 tasks :c2, 09:30, 30m
    Waiting room opens :c3, 09:45, 15m
    Onsale and admission at 250 users per second :c4, 10:00, 60m
    Remove reservation after traffic settles :c5, after c4, 30m
```

But note what the gantt does not contain: a reservation for 500,000 requests per second. Gateline's
real defence is the waiting room, which keeps the unadmitted crowd at CloudFront and lets only
admitted users — 14,000 requests per second — reach the ALB (`A-01`).

## The failure catalogue

### A-01 · The ALB cannot absorb a step spike

**What you see.** At 10:00:00 Gateline's onsale opens. Within seconds, clients see TLS handshake
timeouts and connection resets; the ALB returns a burst of 5xx; `RejectedConnectionCount` (connections
the ALB refused because it was at its connection capacity) climbs; target metrics show the
`seat-service` tasks mostly *idle*. Ten minutes later, everything is fine and the onsale is over.

**Mechanism.** The ALB was sized for 5,000 requests per second. It scales by adding nodes and
publishing them in DNS, which takes minutes and needs clients to re-resolve. A step to 500,000
requests per second in 10 seconds, with 80,000 new TLS connections per second (3,200 LCU of new
connections alone), arrives before any of that can happen. The targets are idle because the requests
never reach them.

```mermaid
flowchart LR
    subgraph BEFORE["Without admission control"]
        U1["1.5M browsers"] -->|"500,000 req/s,\n80,000 new conn/s"| A1["gl-onsale-alb\n(sized for 5,000 req/s)"]
        A1 -->|"a fraction gets through"| S1["seat-service\n(mostly idle)"]
    end
    subgraph AFTER["With the waiting room"]
        U2["1.5M browsers"] -->|"waiting page\nfrom cache"| CF["CloudFront +\nCloudFront Functions"]
        CF -->|"admitted only:\n14,000 req/s"| A2["gl-onsale-alb\n+ LCU reservation"]
        A2 --> S2["seat-service\n180 tasks"]
    end
```

**Confirm it.** ELB-generated errors far exceed target-generated ones, and the target side is quiet:

```bash
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name RejectedConnectionCount --dimensions Name=LoadBalancer,Value=app/gl-onsale-alb/5f1c0a2e9b7d3c41 \
  --start-time 2026-11-07T14:59:00Z --end-time 2026-11-07T15:15:00Z --period 60 --statistics Sum
# Compare with HTTPCode_ELB_5XX_Count vs HTTPCode_Target_5XX_Count, and TargetResponseTime
```

**Recover.** During the event, there is little you can do at the load balancer — it is already
scaling. Shed load upstream: turn on (or tighten) the waiting room's admission rate at CloudFront.

**Prevent.** For any known step event: reserve LCUs at least a day ahead and confirm the reservation
is provisioned; keep unadmitted traffic at the edge with a waiting room so the ALB sees only the rate
your backend can serve; pre-scale every layer behind the ALB (doc 14 for ECS, doc 15 for quotas).
Reactive scaling of anything does not follow a hundredfold step.

### A-02 · Least outstanding requests floods a fast-failing target

**What you see.** One pod of `checkout-api` breaks (its database pool is stuck) and returns 500 in
2 ms. Instead of losing roughly 1 request in 12, the service loses over half. The broken pod's
`RequestCountPerTarget` is many times the others'.

**Mechanism.** Derived above: by Little's law a 2 ms failure keeps the broken pod's in-flight count
near zero, so LOR keeps choosing it. The faster it fails, the more traffic it attracts.

**Confirm it.** In the access logs, group by target and status:

```sql
-- Athena over ALB access logs
SELECT target_ip, elb_status_code, count(*) AS requests
FROM alb_logs
WHERE day = '2026/11/03' AND request_url LIKE '%/checkout/%'
  AND time BETWEEN '2026-11-03T19:40:00' AND '2026-11-03T19:50:00'
GROUP BY target_ip, elb_status_code ORDER BY requests DESC LIMIT 20;
-- one target_ip with tens of thousands of 500s, the rest with ~3,000 200s each
```

**Recover.** Deregister the broken target (`aws elbv2 deregister-targets`), or delete the pod and
let Kubernetes replace it.

**Prevent.** Use weighted random with anomaly mitigation for services where a fast-failing target is
realistic; watch `AnomalousHostCount` and `MitigatedHostCount`. Make the health check exercise the
dependency the pod itself owns (its connection pool), not a shared one (`H-01`), so the bad pod
leaves the group within the unhealthy threshold.

### A-03 · No slow start, so a cold instance gets a full share

**What you see.** Every time `catalog-search` scales out, the newest instance's latency spikes, it
sometimes fails health checks and is removed, and p99 for the whole service rises for a few minutes
— worse, briefly, than before the scale-out.

**Mechanism.** Derived above: the new instance receives 169 requests per second against a cold
capacity of 120. It queues, its latency exceeds the health check timeout, and it is marked unhealthy.

**Confirm it.** Plot `TargetResponseTime` by target (from access logs, `target_processing_time`
grouped by `target_ip`) for the first three minutes after each `InService` event in the ASG activity
history.

**Recover.** Raise the ASG's desired capacity a little further so the per-target share falls, and let
the new instances warm.

**Prevent.** Enable slow start on the target group (Riverbend uses 180 s for `catalog-search`), which
requires round robin. Pair it with an application warm-up step before the instance reports ready —
replaying a few thousand recorded queries locally — so the ramp starts from a warmer point.

### A-04 · One rule change captures every route

**What you see.** Minutes after a change, search, checkout and account pages all start returning
responses from the new `storefront-api-v2` service, mostly 404s.

**Mechanism.** A team added a rule `path-pattern /api/*` forwarding to their new target group and gave
it priority 5 — lower than every existing rule. Rules are first-match in priority order, so it now
matches every `/api/...` request before the specific rules are tried.

**Confirm it.**

```bash
aws elbv2 describe-rules --listener-arn "$LISTENER_ARN" \
  --query 'sort_by(Rules,&to_number(Priority))[0:5].[Priority,Conditions[0].Values,Actions[0].TargetGroupArn]' \
  --output table
```

**Recover.** Change the rule's priority above the specific rules (`aws elbv2 set-rule-priorities`) or
delete it. Both take effect within seconds.

**Prevent.** Allocate priority bands per team, require a `describe-rules` before/after diff in review,
and lint for any new rule whose path pattern is a superset of an existing rule with a higher priority
number.

### A-05 · Stickiness pins load to old targets after scale-out

**What you see.** `storefront-web`, which keeps carts in memory and uses duration-based stickiness,
scales from 12 to 20 targets at the evening peak. The original 12 stay hot; the 8 new ones are nearly
idle; latency barely improves.

**Mechanism.** Existing sessions stay on the targets they started on. Sessions last about 25 minutes
on average, so the share of traffic from sessions that began before the scale-out decays slowly:

```
Share of traffic still from pre-scale-out sessions after 10 min ≈ e^(−10/25) ≈ 0.67
Traffic on the 12 old targets = 0.67 + 0.33 × 12/20 = 0.67 + 0.20 = 0.87
Per old target:  before 1/12 = 8.3%   after 10 min 0.87/12 = 7.3%   (13% relief)
Per new target:  0.33 × 1/20 = 1.6%
```

Capacity rose 67%; the hottest targets got 13% relief.

**Confirm it.** `RequestCountPerTarget` by target is skewed by registration time; the access logs
show the `AWSALB` cookie on most requests.

**Recover.** Accept the slow decay, or (with care) shorten the cookie duration so sessions re-balance
sooner — at the cost of moving users whose state lives on the old target.

**Prevent.** Move session state out of target memory (ElastiCache or DynamoDB) and disable
stickiness. If you must keep it, scale earlier (predictive or scheduled, doc 12) so capacity is
there before sessions start.

### A-06 · The ALB cannot scale because its subnets are out of IP addresses

**What you see.** During an unusually large peak, latency at the ALB rises and connection errors
appear even though targets are healthy and not busy. Nothing in your configuration changed.

**Mechanism.** The ALB's subnets are the same `/24` subnets the EKS VPC CNI uses for pod IPs. As
pods scaled out, they consumed the subnet's addresses. An ALB needs free addresses in each of its
subnets to add nodes; with only a handful free, it could not grow in that zone.

**Confirm it.**

```bash
aws ec2 describe-subnets --subnet-ids subnet-0a1 subnet-0b2 subnet-0c3 \
  --query 'Subnets[].[SubnetId,AvailabilityZoneId,AvailableIpAddressCount]' --output table
# a single-digit AvailableIpAddressCount in any ALB subnet is the finding
```

**Recover.** Scale down something that holds addresses in those subnets, or (slower) add subnets
and update the ALB's subnet mappings.

**Prevent.** Give load balancers their own dedicated subnets — `/27` is the minimum, larger is better
for a busy ALB — separate from pod subnets. Alarm on `AvailableIpAddressCount` for every subnet an
ALB uses. Doc 10 (`I-05`) covers the pod side of the same exhaustion.

### A-07 · A Lambda target's response exceeds 1 MB

**What you see.** `/orders/export` works for small sellers and returns 502 for large ones. The
Lambda function's own logs show success.

**Mechanism.** When an ALB invokes a Lambda target, the request and response bodies are limited to
1 MB. A larger response is invalid from the ALB's point of view, so it returns 502 — even though the
function completed normally.

**Confirm it.** The access log entry has `target_status_code` of `-` and an `error_reason` naming a
Lambda response problem; the function's duration and success metrics look normal.

**Recover.** Nothing to retry; the response will always be too large.

**Prevent.** Return large payloads by writing them to S3 and responding with a short-lived presigned
URL, or move the endpoint to a container target.

### A-08 · Trusting the leftmost X-Forwarded-For address

**What you see.** The login rate limiter in `accounts-api`, keyed on client IP, fails to slow a
credential-stuffing attack, and also occasionally blocks large numbers of real users at once.

**Mechanism.** The limiter reads the *first* address in `X-Forwarded-For`. Attackers set their own
`X-Forwarded-For` with a random address per request, which the ALB preserves and appends to, so the
limiter sees a new "client" each time. Real users behind one CloudFront edge are sometimes keyed on
the edge address because of a parsing bug, so a single limit covers thousands of them.

**Confirm it.** Log the raw header for a sample of login requests; you will see lists of three or
more entries where you expect two.

**Recover.** Switch the limiter to the correct position and block at AWS WAF using a forwarded-IP
configuration that reads the right header (doc 08, `T-04`).

**Prevent.** Count from the right, skipping one entry per proxy you operate (two behind CloudFront
and an ALB). Consider `routing.http.xff_header_processing.mode = remove` on paths where no
upstream proxy should be supplying the header.

### A-09 · Protocol version mismatch — 464s and unhealthy gRPC targets

**What you see.** After moving `inventory-rpc` to a gRPC target group, internal HTTP/1.1 health
probes and one legacy caller get 464. A week later, a change to the health check makes every target
unhealthy, and the ALB fails open.

**Mechanism.** A gRPC target group accepts only gRPC; HTTP/1.1 requests are incompatible (464). Its
health check is a gRPC call whose success is a gRPC status code, not an HTTP code. The team pointed
the check at the standard gRPC health service, which returns status 0 (`OK`), but left the success
matcher at the value used for the ALB's default health check path, so every successful check
counted as a failure.

**Confirm it.** `aws elbv2 describe-target-groups --names inventory-rpc --query
'TargetGroups[0].[ProtocolVersion,HealthCheckPath,Matcher]'` and `describe-target-health` showing
`Target.ResponseCodeMismatch`.

**Recover.** Correct the matcher (`aws elbv2 modify-target-group --matcher GrpcCode=0`).

**Prevent.** Test the health check configuration in staging with a deliberately failing target and a
deliberately passing one; check both states, not only the passing one.

### A-10 · A canary cannot be rolled back because of target group stickiness

**What you see.** A canary of `checkout-api` receives 5% of traffic through a weighted forward action.
It misbehaves; you set its weight to 0; errors continue for an hour.

**Mechanism.** The forward action had target group stickiness enabled for one hour so that users
would not bounce between versions mid-checkout. Clients already assigned to the canary target group
keep going there until their stickiness expires, regardless of the new weight.

**Confirm it.** `aws elbv2 describe-rules` shows `TargetGroupStickinessConfig` with `Enabled: true,
DurationSeconds: 3600` on the rule's forward action.

**Recover.** Deregister the canary's targets or point the rule only at the stable target group (a
single-target-group forward ignores the stickiness to the other group); sticky clients are then sent
to the remaining group.

**Prevent.** Keep target group stickiness short (minutes, not hours) for canaries, and make the
rollback runbook "remove the canary target group from the action", not "set weight to 0".

### A-11 · An identity provider outage breaks every authenticated route

**What you see.** Riverbend's internal admin tools, protected by an `authenticate-oidc` action in front
of each rule, return 561 to anyone who is not already logged in.

**Mechanism.** The ALB performs the OpenID Connect login itself, calling the identity provider's
endpoints. When the provider is unavailable or returns errors, the ALB generates 561. Users with a
valid session cookie (`AWSELBAuthSessionCookie`) continue to work until their session expires, which
is why the outage looks partial.

**Confirm it.** `HTTPCode_ELB_5XX_Count` rises on the admin listener only; access logs show
`elb_status_code` 561 on authentication redirects.

**Recover.** Wait for the provider, or, if an emergency path is pre-approved, switch the rule to a
break-glass action (for example a source-IP condition for the incident team's VPN range).

**Prevent.** Decide in advance whether authentication at the load balancer is acceptable as a
dependency for each tool, set the session timeout deliberately, and include the identity provider in
the dependency map for any service that uses an authenticate action.

## What to take away

1. Every ALB setting lives on exactly one object — load balancer, listener, rule or target group.
   Knowing which object owns a behaviour tells you where to look during an incident.
2. Rules are first match in priority order, not best match, and every rule beyond ten costs rule
   evaluations on every request. At Riverbend's peak, 64 rules are the largest LCU dimension.
3. Round robin, least outstanding requests and weighted random each fail differently. LOR adapts to
   slow targets but sends most traffic to a fast-failing one; weighted random with anomaly mitigation
   is the defence; only round robin allows slow start.
4. Slow start exists because healthy is not the same as warm. A `catalog-search` instance at 141% of
   its cold capacity is overwhelmed and its requests time out; a 180-second linear ramp keeps it below capacity throughout.
5. Stickiness defeats scaling for existing sessions — a 67% capacity increase gave the hottest
   targets 13% relief. Move the state out instead.
6. Learn which status codes the ALB itself generates. 503 means no registered targets; all-unhealthy
   targets produce fail-open, not 503; 460 means the client left first; 502 and 504 point at the
   target connection.
7. An ALB scales by adding DNS-published nodes at a rate AWS does not publish. For a known step event,
   reserve LCUs a day ahead and, more importantly, keep the crowd at the edge with admission control
   so the ALB only sees what your backend can serve.
