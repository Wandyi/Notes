# The AWS Application Load Balancer

[Doc 04](04-layer-7-load-balancing-proxies-and-http.md) built a layer-7 proxy from first principles:
it terminates the client's connection, reads each HTTP request, picks a backend for that request,
and forwards it over a second connection that the proxy itself holds. Every timeout, every pool and
every error exists twice. The AWS **Application Load Balancer** (ALB) is exactly that proxy, run by
AWS as a fleet of nodes you never see, configured through an API instead of a config file. This doc
maps the concepts from docs 04–08 onto the ALB's objects and settings, using Larkspur's
`lk-api-alb` (the public front door for `api.larkspur.example`) and `lk-render-int-alb` (the
internal load balancer in front of `render-svc`) throughout.

The reason this doc exists separately from the vendor-neutral ones is that the ALB makes choices
for you. It fails open when every target is unhealthy. It closes idle connections after 60 seconds
on both sides. It returns status codes your application never sent, some of which (`460`, `463`,
`464`, `561`) exist nowhere in the HTTP standard. It bills you for whichever of four dimensions is
largest each hour. None of these is wrong, but each one surprises somebody during an incident, and
most of the ALB incidents in this doc are a default doing precisely what it was designed to do.

The central idea:

> **An ALB is a request-level proxy with opinions. Learn which object owns each opinion — load
> balancer, listener, rule or target group — and which status codes the ALB generates itself, and
> most ALB incidents become a lookup instead of an investigation.**

This doc owns the `A-…` scenarios. For depth beyond what Larkspur needs — LCU reservation planning,
Auto Scaling interaction, EKS ingress — it points to
[`../AWSLoadBalancingAutoscaling/03-application-load-balancer-in-depth.md`](../AWSLoadBalancingAutoscaling/03-application-load-balancer-in-depth.md),
whose scenario IDs are different (when this doc cites one, it names that collection).

---

## The four objects, and which one owns each setting

An ALB is configured as a small tree. Getting the ownership right matters more than it sounds,
because during an incident you will look for a setting, and every setting lives on exactly one
object.

- The **load balancer** owns its subnets (one per Availability Zone it runs in), its security
  groups, whether it is internet-facing or internal, its **idle timeout**, its **HTTP client
  keep-alive duration**, its access-log configuration, and load-balancer-wide HTTP behaviour such
  as how it handles `X-Forwarded-For` and ambiguous requests.
- A **listener** is a port and protocol on which the ALB accepts connections — HTTPS on 443, say.
  It owns the TLS certificates and security policy for that port, and an ordered list of rules.
- A **rule** owns a **priority**, one or more **conditions**, and one or more **actions**. Every
  listener also has a **default rule**, which has no conditions and matches whatever no other rule
  matched.
- A **target group** is the ALB's name for a pool (doc 00). It owns the targets, the protocol and
  protocol version used to talk to them, the **health check**, the **routing algorithm**, **slow
  start**, **stickiness** and the **deregistration delay**.

```mermaid
flowchart LR
    LB["lk-api-alb\nsubnets in use1-az1, az2, az4\nidle timeout 60 s, XFF append,\ndesync defensive, access logs"] --> L443["Listener HTTPS 443\nACM cert, TLS policy"]
    LB --> L80["Listener HTTP 80\ndefault: redirect to 443"]
    L443 --> R1["17 rules,\npriorities 5 to 800"]
    L443 --> RD["Default rule\nforward to auth-svc"]
    R1 --> TG1["TG docs-api\nip targets, round robin,\nhealth /healthz every 10 s"]
    R1 --> TG2["TG docs-api-grpc\nprotocol version GRPC"]
    R1 --> TG3["TG search-svc\nslow start 120 s"]
    R1 --> TG4["TG preview-svc"]
    RD --> TG5["TG auth-svc"]
```

Read the diagram as a map of where to look. "Why did this request go to `auth-svc`?" is a rule
question. "Why does this pod get more traffic than that one?" is a target-group question. "Why did
the connection close after a minute of silence?" is a load-balancer question. Three objects, three
different `describe-*` calls.

---

## Listeners, rules and actions

### How a rule is evaluated

When a request arrives on a listener, the ALB node evaluates the rules **in priority order, lowest
number first, and stops at the first rule whose conditions all match**. Priorities are integers
from 1 to 50,000. There is no "most specific match": a rule for `/v1/*` at priority 5 captures every
`/v1/search/...` request even if a rule for `/v1/search/*` exists at priority 300, because priority 5
is tried first and matches. Doc 04 calls the resulting incident `P-08`; on an ALB it is a one-line
priority change away.

A **condition** tests one property of the request. The ALB supports conditions on the host header,
the path, an arbitrary HTTP header, the HTTP method, the query string, and the source IP address.
A rule can carry several conditions, all of which must match (AWS caps the number of condition
values and wildcards per rule — check the quotas page before designing a rule set around them).

An **action** says what to do with a matching request. There are five:

- **forward** to one target group, or to up to five target groups with weights (used for canaries
  and blue/green releases), optionally with *target-group stickiness* so a client stays on one of
  them;
- **redirect** with a `301` or `302` to another URL, built from parts of the original
  (`#{host}`, `#{path}`, `#{query}`);
- **fixed-response**, which returns a status code, content type and short body without involving
  any target;
- **authenticate-oidc** or **authenticate-cognito**, which makes the ALB itself run an OpenID
  Connect login and only then perform the next action — the ALB becomes a dependency on your
  identity provider.

### Larkspur's 18 rules on `lk-api-alb`, worked through

Doc 01 says `lk-api-alb` has 18 rules on its HTTPS listener and routes by path to four services.
Here is the rule set (17 rules plus the default), because the cost and failure arguments later in
this doc depend on its shape:

| Priority | Conditions | Action |
|---|---|---|
| 5 | source IP in `198.51.100.0/24` (an abusive range) | fixed-response `403` |
| 10 | path `/internal/*` | fixed-response `404` |
| 20 | path `/v0/*` | fixed-response `410` "API v0 retired" |
| 30 | path `/docs` or `/docs/*` | redirect `301` to `https://developers.larkspur.example/` |
| 40 | path `/robots.txt` | fixed-response `200`, `text/plain` |
| 50 | path `/v1/documents/*` **and** header `X-Larkspur-Canary: true` | forward `docs-api-canary` |
| 100 | header `content-type: application/grpc*` **and** path `/larkspur.docs.v1.*` | forward `docs-api-grpc` |
| 110 | gRPC header **and** path `/larkspur.workflow.v1.*` | forward `docs-api-grpc` |
| 120 | gRPC header **and** path `/larkspur.search.v1.*` | forward `search-svc-grpc` |
| 200 | path `/v1/documents/*` | forward `docs-api` |
| 210 | path `/v1/workflows/*` | forward `docs-api` |
| 300 | path `/v1/search/*` | forward `search-svc` |
| 400 | path `/v1/preview/*` | forward `preview-svc` |
| 500 | path `/v1/auth/*` | forward `auth-svc` |
| 600 | path `/v1/admin/*` | authenticate-oidc (staff identity provider), then forward `docs-api` |
| 700 | path `/v1/integrations/*` | forward `docs-api` |
| 800 | path `/status` | fixed-response `200` `{"ok":true}` |
| default | — | forward `auth-svc` |

Three properties of this set are deliberate. The specific canary rule (50) sits *before* the
general documents rule (200), or it would never match. The gRPC rules carry a header condition as
well as a path, so an HTTP/1.1 request that happens to use a gRPC-shaped path is not sent to a gRPC
target group, which would reject it with `464`. And the priorities leave gaps (10, 20, 30 …) so a
team can insert a rule without renumbering.

Now walk two requests through it. A browser sends `GET /v1/search/q?term=nda`:

```
p5    source IP not in 198.51.100.0/24          no
p10   path is not /internal/*                    no
p20   not /v0/*                                  no
p30   not /docs                                  no
p40   not /robots.txt                            no
p50   path is not /v1/documents/*                no
p100  no gRPC content-type                       no
p110  no                                         no
p120  no                                         no
p200  not /v1/documents/*                        no
p210  not /v1/workflows/*                        no
p300  path /v1/search/*                          YES → forward to search-svc
Rules tried before a match:                      12
```

An SDK client sends a gRPC call to `/larkspur.docs.v1.DocumentService/GetDocument`: rules 5 to 50
fail, rule 100 matches on the seventh rule tried, and the call goes to `docs-api-grpc`. A request for
`/favicon.ico` fails all 17 rules and falls to the default, which sends it to `auth-svc` — doc 01's
"everything else" route.

⚠️ Rule 800 is a trap worth naming. An external uptime monitor that polls `/status` receives a `200`
from the ALB itself, without any target being involved. It proves that DNS, the ALB and the
certificate work. It proves nothing about `docs-api`. If your public status page is driven by that
monitor, it will stay green through a total backend outage. Point uptime monitors at a path that
reaches a real target (doc 17 returns to this).

### The rule count is a cost, not just a configuration detail

Doc 01 computed the rule-evaluation dimension of the bill as 60,000 × (18 − 10) ÷ 1,000 = 480 LCU
at peak, using the conservative reading that every request is charged for every rule beyond the
first ten free ones. The worked example above shows that many requests stop well before rule 18. AWS
describes the dimension as rules *processed*, and the `RuleEvaluations` CloudWatch metric reports
what AWS actually counted, so you can test which reading your bill follows: compare the metric's
hourly sum against request count × (rules − 10). The LCU section below does this, and `A-08` shows
when rule evaluations become the dimension you pay for.

---

## Target groups and target types

A target group has a **target type**, fixed when you create it, which says how targets are
identified:

- **`instance`** — you register an EC2 instance ID and a port; the ALB connects to the instance's
  primary private IP. An Auto Scaling group registers and deregisters instances for you. Larkspur
  registers the 54 `render-svc` instances behind `lk-render-int-alb` this way.
- **`ip`** — you register an IP address and port. This is the type for Kubernetes pods and ECS
  tasks that have their own addresses, and for on-premises servers reachable over Direct Connect.
  `docs-api`, `search-svc`, `preview-svc` and `auth-svc` are EKS pods registered by IP, kept in sync
  by the AWS Load Balancer Controller
  ([`../AWSLoadBalancingAutoscaling/10-load-balancing-on-eks-aws-load-balancer-controller.md`](../AWSLoadBalancingAutoscaling/10-load-balancing-on-eks-aws-load-balancer-controller.md)).
- **`lambda`** — the ALB invokes a Lambda function per request. Larkspur uses none.
- **`alb`** — an Application Load Balancer registered as the target of a *Network* Load Balancer's
  target group. This exists only on the NLB side, so that an NLB's static IPs can front an ALB's
  layer-7 routing. [Doc 15](15-aws-network-load-balancer.md) works through when Larkspur would use it.

During the migration, one more property of `ip` targets mattered: an `ip` target group can contain addresses in
Larkspur's data centres, reachable over Direct Connect. That let the team shift a percentage of
`docs-api` traffic from on-premises to EKS with a weighted forward action, one rule, two target
groups.

---

## How the ALB picks a target

The routing algorithm is a target-group attribute, `load_balancing.algorithm.type`, with three
values. Doc 05 explains each algorithm in general; here is what the ALB's versions do and when
Larkspur uses each.

**`round_robin`** (the default) sends requests to the healthy targets in turn. It ignores how busy a
target is. For `docs-api`, where every pod runs about 7.7 requests in flight at a 22 ms mean
(doc 01), round robin and anything cleverer behave almost identically, and round robin has one
advantage the others lack: it is the only algorithm that supports slow start.

**`least_outstanding_requests`** (LOR) sends each request to the target with the fewest requests in
flight. AWS does not document whether ALB nodes share these counts, so assume that each node counts
only the requests it sent itself — a node sees a fraction of the traffic, and its view of "least
busy" is correspondingly partial (doc 05's `B-03`).

**`weighted_random`** picks a target at random in proportion to a per-target weight. On its own it
behaves like a smoother round robin. Its point is **Automatic Target Weights** (⚠ version, November
2023), switched on with `load_balancing.algorithm.anomaly_mitigation = on`: the ALB compares each
target's rate of 5xx responses and connection errors with the rest of the group, marks outliers as
anomalous, and reduces their weight. This is the ALB's version of the passive outlier detection that
doc 07 describes for Envoy and HAProxy. The metrics `AnomalousHostCount` and `MitigatedHostCount`
tell you when it is acting.

### Why `lk-render-int-alb` uses least outstanding requests

`render-svc` is the fleet that defeats round robin, and doc 05's `B-01` derives why in full. The
short version, in its numbers: 54 instances with 16 slots each, a mean render of 1.5 s but a 99th
percentile of 6.5 s, because a 400-page scanned contract takes far longer than a one-page letter.

```
Arrival rate per instance under round robin:   400 renders/s ÷ 54        ≈ 7.4 /s
Mean renders in flight per instance:           7.4 /s × 1.5 s            ≈ 11.1 of 16 slots
One instance that happens to hold 16 long renders (6.5 s each):
  new renders round robin still sends it:      7.4 /s × 6.5 s            ≈ 48 renders
  those 48 queue behind full slots, while the average instance has
  16 − 11.1 ≈ 5 free slots
```

Round robin keeps feeding the instance that is stuck with long jobs, because it does not look. LOR
sees 16 outstanding requests on that instance against about 11 elsewhere and stops sending it work
until it drains. That is the whole case for LOR, and it applies to any fleet whose service times
vary by a large factor.

⚠️ LOR has the opposite failure, and Larkspur accepted it knowingly. A target that fails *fast* —
say a `render-svc` instance whose disk fills and which returns `500` in 3 ms — has almost nothing in
flight, so LOR thinks it is the least busy target and sends it more. By Little's Law it would need
11.1 ÷ 0.003 s ≈ 3,700 renders per second to look as busy as its peers, against 400 per second for
the whole fleet, so it never catches up and keeps winning. That is doc 05's `B-06`. Larkspur's
defence is a health check that tests the instance's own disk and render pool, at the tuned 10-second
interval, because Automatic Target Weights only works with `weighted_random`, and `weighted_random`
does not adapt to heavy-tailed service times the way LOR does. There is no algorithm that does both;
`A-05` describes the trade.

---

## Health checks on the ALB

Doc 07 explains what a health check should test and how long detection takes. The ALB's version is
a target-group setting with five numbers:

| Setting | ALB default | Larkspur tuned (doc 01) |
|---|---|---|
| Interval | 30 s | 10 s |
| Timeout | 5 s | 5 s |
| Healthy threshold (successes to admit) | 5 | 3 |
| Unhealthy threshold (failures to remove) | 2 | 2 |
| Success matcher | `200` | `200` |

Recall from doc 01 what those numbers mean in time and in damage:

```
Defaults:   removal   ≈ 2 × 30 s = up to 60 s      admission ≈ 5 × 30 s = 150 s
Tuned:      removal   ≈ 2 × 10 s = up to 20 s      admission ≈ 3 × 10 s = 30 s
One dead docs-api pod during tuned detection:   350 req/s × 20 s = 7,000 failed requests
```

If the pod hangs instead of refusing connections, each failing probe waits the full 5-second
timeout before counting, which can add up to 5 seconds to removal. The ALB has no passive detection
except Automatic Target Weights, so for `round_robin` and LOR target groups the active health check
is the only thing that removes a broken target — which is why the tuned interval matters.

The matcher accepts a single code, a list or a range (for example `200-299`). For gRPC target groups
it matches gRPC status codes instead of HTTP ones, which is a common way to make every target
unhealthy by mistake.

### What the ALB does when every target is unhealthy

⚠️ **When every registered target in a target group is unhealthy, the ALB fails open: it sends
traffic to all of them anyway.** It does not return `503`. Doc 07 explains the reasoning: a health
check failing on every backend at the same moment is more likely to be a broken health check (or a
shared dependency that the check should not have tested, `H-01`) than a fleet that died all at
once. Failing open turns a broken health check into no outage at all. It also means that when the
fleet really is broken, the ALB keeps sending users to it, and your dashboards show
`HealthyHostCount = 0` while traffic flows (`A-04`).

⚠ version (November 2022). You can move the fail-open point with **target group health** attributes:

- `target_group_health.unhealthy_state_routing.minimum_healthy_targets.count` (or `.percentage`):
  when fewer healthy targets than this remain, the ALB stops trusting health and routes to all
  targets. The default count is 1, which gives the classic "fail open only at zero" behaviour.
- `target_group_health.dns_failover.minimum_healthy_targets.count` (or `.percentage`): when a zone
  falls below this, the ALB's DNS stops handing out that zone's node addresses, if you use Route 53
  alias records that evaluate target health.

The first one is not a cosmetic setting. Work it through for `docs-api`:

```
Suppose a bad config reaches 70 of 120 pods, and they fail health checks.
Classic fail-open (minimum 1):
  ALB routes only to the 50 healthy pods:   42,000 req/s ÷ 50   = 840 req/s each
  each pod is rated for 350 req/s:          840 ÷ 350           = 2.4× capacity
  the 50 overload, start failing their checks, and the fleet collapses (H-02)
Minimum healthy 50%:
  50 ÷ 120 = 41.7% < 50%, so the ALB routes to all 120 pods
  each pod receives                         42,000 ÷ 120        = 350 req/s
  the 70 broken pods fail their share:      70 ÷ 120            ≈ 58% of requests fail
  the 50 working pods stay at capacity, not 2.4× over it
```

Losing 58% of requests is bad; losing 100% because the survivors were crushed is worse, and the
second outcome is what the default produces. Doc 07's `H-02` is the death spiral this prevents.

---

## Slow start, and why it only works with round robin

**Slow start** (`slow_start.duration_seconds`, 30 to 900 seconds, off by default) makes the ALB send
a newly healthy target a linearly increasing share of requests over the duration, instead of a full
share the moment it passes its health check. It exists because "healthy" means "answers `/healthz`",
not "can carry a full share at production latency" (doc 05's `B-05`, doc 07's `H-09`).

`search-svc` is Larkspur's case. A new pod loads index shards from disk and warms its caches after
it reports ready. The search team measured (introduced here) about **80 requests per second** of
capacity at the moment a pod becomes healthy, rising roughly linearly to the warm **200 requests per
second** over 90 seconds. With 41 pods sharing 8,000 requests per second after a scale-out by one:

```
Full share for the new pod:          8,000 ÷ 41                ≈ 195 req/s
Cold capacity at t = 0:                                          80 req/s
Without slow start:                  195 ÷ 80                  ≈ 244% of what it can carry

With slow start 120 s (share = 195 × t ÷ 120):
  t = 30 s    share  49 req/s    capacity 120 req/s   ✓
  t = 60 s    share  98 req/s    capacity 160 req/s   ✓
  t = 90 s    share 146 req/s    capacity 200 req/s   ✓
  t = 120 s   share 195 req/s    capacity 200 req/s   ✓
```

At 244% of its capacity the cold pod's queue grows without limit, its latency passes the 5-second
health-check timeout, the ALB removes it, and the autoscaler sees no relief — `A-07`.

⚠️ **Slow start requires `round_robin`.** It cannot be combined with LOR or weighted random. So
`render-svc`, which needs LOR, cannot have slow start, and `search-svc`, which needs slow start,
cannot have LOR. For `render-svc` the gap is covered by warming each instance before it reports
ready (it renders a fixed set of sample documents at boot). Pick the algorithm by what fails worst
for that fleet.

---

## Stickiness: two cookies and what each one costs

**Stickiness** (session affinity) sends every request from one client to the same target, using a
cookie. Doc 06 explains why to avoid it (`K-06`); here is what the ALB offers when you cannot.

- **Duration-based** (`stickiness.type = lb_cookie`): the ALB issues its own cookie, `AWSALB`,
  which encodes the chosen target. You set its lifetime with
  `stickiness.lb_cookie.duration_seconds`, from 1 second to 7 days, **default one day**. A client
  that keeps sending requests keeps being refreshed, so an active user can stay pinned indefinitely.
- **Application-based** (`stickiness.type = app_cookie`): you name a cookie your application sets
  (`stickiness.app_cookie.cookie_name`); the ALB issues its own companion cookie, `AWSALBAPP`, and
  pins the client for as long as your application keeps its cookie alive. This lets the
  application, not the load balancer, decide when a session ends.

Both cookies only work for clients that keep cookies. Browsers do; most of Larkspur's integration
clients do not, so they are never pinned — which turns out to be the reason `A-06` was survivable.

Stickiness defeats both balancing and scaling for existing sessions. A new target receives only
new sessions; an overloaded target keeps its users. `A-06` derives how much relief a scale-out gives
`docs-api` when interactive users are pinned.

---

## Timeouts and keep-alive: the two-connection rule on the ALB

Doc 08's central lesson is that a proxy holds two connections per request, and each side has its own
idle behaviour. The ALB exposes three numbers.

**The idle timeout** (`idle_timeout.timeout_seconds`, **default 60 s**, range 1 to 4,000 s) is a
load-balancer attribute that applies to **both** connections. On the client side, if no data passes
for 60 seconds, the ALB closes the connection. On the target side, if the ALB has sent a request and
receives no data back for 60 seconds, it gives up and returns `504` to the client. The second use is
the one people forget: the idle timeout is also, in effect, the ALB's maximum time to first byte for
a slow target.

**The HTTP client keep-alive duration** (`client_keep_alive.seconds`, ⚠ version (2024), default
3,600 s) is a different thing: the maximum *total* lifetime of a client connection, however busy it
is. When it expires, the ALB closes the connection gracefully after the current request (for
HTTP/1.1 by sending `Connection: close`; for HTTP/2 with a `GOAWAY` frame). It is a coarse maximum
connection age on the client side, which helps the ALB's own scaling and draining.

**The connect timeout to targets** is fixed: if the ALB cannot open a TCP connection to a target
within 10 seconds, it returns `504`.

### The backend keep-alive rule

The ALB reuses connections to targets: once it has opened a connection to a `docs-api` pod, it
sends many requests over it, which is what makes an ALB far cheaper on backend handshakes than
HAProxy's old `option httpclose` (doc 01). Reuse creates a race. If the *target* closes an idle
connection at the same moment the ALB decides to send a request on it, the request arrives at a
socket that is closing, the target answers with a TCP reset, and the ALB returns `502` to a client
that did nothing wrong.

```mermaid
sequenceDiagram
    participant C as Browser
    participant A as lk-api-alb node
    participant P as docs-api pod (keep-alive 5 s)
    A->>P: request 1 on pooled connection
    P-->>A: 200 OK
    Note over A,P: connection idle for 5 s
    P->>A: FIN — pod closes the idle connection
    C->>A: GET /v1/documents/8812
    A->>P: request 2 sent before the FIN arrived
    P-->>A: RST — socket already closed
    A-->>C: 502 Bad Gateway
```

The rule that removes the race: **the target's keep-alive timeout must be longer than the ALB's idle
timeout**, so that the ALB, not the target, always closes idle connections. The ALB never sends a
request on a connection it is itself closing, so the race disappears. With the 60-second default,
set the target's keep-alive to 65 seconds or more.

Larkspur hit this during the migration (`A-01`, and `CS-2` in [doc 18](18-case-studies.md)). In the
data centres HAProxy opened a new backend connection per request, so the backends' own keep-alive
setting had never mattered. `docs-api` is a Node.js service (doc 08), and Node's `http.Server` closes
idle connections after 5 seconds by default. The first time a load balancer pooled connections to it
was the ALB. Doc 08 derives the rate of the race and why it peaks at low traffic.

---

## Deregistration delay: how long the ALB waits for in-flight requests

When a target is deregistered — a deploy, a scale-in, a manual removal — the ALB stops sending it
*new* requests and waits for requests already in flight to finish. The wait is the
**deregistration delay** (`deregistration_delay.timeout_seconds`, **default 300 s**, range 0 to
3,600 s). The target shows as `draining` during it. When the delay ends, the ALB closes any
connections still open; a request that was still running gets a `502`.

The right value is "a little longer than your longest legitimate request", which is a different
number for every fleet:

```
docs-api:     p99 180 ms; handler deadline 10 s (doc 08)    → 10 s + 5 s margin   = 15 s
render-svc:   p99 6.5 s; longest synchronous request is the
              45 s export (doc 08)                          → 45 s + 15 s margin  = 60 s
AWS default:                                                                         300 s
```

Doc 08 explains why the render number is driven by the longest request and not the 99th
percentile: requests in flight at the moment of deregistration are length-biased, so nearly every
drained `render-svc` instance is holding one slow render. Doc 08's `C-04` and `C-05` cover the full
draining sequence, including the part the ALB cannot do for you: the target must keep serving until
deregistration has propagated to every ALB node, which on EKS means a `preStop` delay (15 seconds for
`docs-api`). `A-09` shows what each wrong value costs.

---

## HTTP/2 and gRPC target groups

Clients may speak HTTP/1.1 or HTTP/2 to an ALB's HTTPS listener. Separately, every target group has
a **protocol version** that says how the ALB speaks to *targets*:

- `HTTP1` (the default) — the ALB translates whatever the client spoke into HTTP/1.1 to the target;
- `HTTP2` — HTTP/2 to the target;
- `GRPC` — HTTP/2 carrying gRPC, with gRPC-aware health checks whose matcher is a gRPC status code.

The property that matters most is the one doc 04 derived as `P-01`: the ALB balances **each request
independently**, including each gRPC call on a single long-lived HTTP/2 connection. Larkspur's SDK
opens one HTTP/2 connection and sends thousands of calls over it; behind an NLB, all of them would
land on whichever pod the connection was hashed to. Behind the ALB, `docs-api-grpc` sees them spread
across every pod.

A gRPC target group accepts only gRPC. Anything else — an HTTP/1.1 request, a plain HTTP/2 request
without the gRPC content type — is rejected by the ALB with `464`. That is why Larkspur's gRPC rules
carry the content-type condition.

---

## The headers the ALB adds

Doc 04 explains why a proxy must tell the backend what it can no longer see on the packet. The ALB
adds:

- **`X-Forwarded-For`** — the client's IP address, appended to any list already present;
- **`X-Forwarded-Proto`** — `http` or `https`, the protocol the client used;
- **`X-Forwarded-Port`** — the listener port the client connected to;
- **`X-Amzn-Trace-Id`** — a request identifier, of the form `Root=1-…`, which also appears in the
  access log. It is how you join one ALB log line to one application log line (doc 17).

How the ALB treats an incoming `X-Forwarded-For` is a load-balancer attribute,
`routing.http.xff_header_processing.mode`:

- `append` (default) — keep what the client sent and append the address the ALB saw;
- `preserve` — pass the header through unchanged and add nothing;
- `remove` — strip the header before forwarding.

Doc 04's `P-03` is the trap: a backend that trusts the *leftmost* address trusts a value any client
can set. For `lk-api-alb`, which has no proxy in front of it, the client's real address is the
**rightmost** entry, the one the ALB appended. Halvorsen's integration traffic arrives with an
`X-Forwarded-For` already set by their corporate proxy, and `docs-api` keys its per-client rate
limit on the rightmost address — one of Halvorsen's three NAT addresses — never on what Halvorsen's
proxy wrote. An `X-Forwarded-For` list longer than 30 addresses is rejected with `463`.

### Desync mitigation mode

Doc 04's `P-02` describes HTTP request smuggling: a request that a proxy and a backend parse
differently (typically conflicting `Content-Length` and `Transfer-Encoding` headers), so the backend
sees a second, hidden request. The ALB classifies every request as *compliant*, *acceptable*,
*ambiguous* or *severe*, and the load-balancer attribute `routing.http.desync_mitigation_mode`
decides what to do with each class:

- `defensive` (default) — blocks severe requests, allows the rest, but for ambiguous requests
  closes the connections afterwards so nothing can be smuggled behind them;
- `strictest` — allows only compliant requests;
- `monitor` — allows everything and only records the classification.

The classification is in the access log (`classification`, `classification_reason`) and in the
metric `DesyncMitigationMode_NonCompliant_Request_Count`. Larkspur runs `defensive`. Before moving
to `strictest`, run a week of access logs through a query for non-compliant classifications: old
integration clients that send slightly malformed requests would start receiving `400`.

---

## Every status code the ALB generates itself

When an ALB returns an error, it is either passing on the target's response or generating one of
its own. CloudWatch separates them — `HTTPCode_Target_5XX_Count` counts what targets sent,
`HTTPCode_ELB_5XX_Count` what the ALB generated — and the access log has both `elb_status_code` and
`target_status_code` (`-` when the target never answered). Knowing *where in a request's life* each
ALB-generated code arises turns "we see 5xx" into a diagnosis.

```mermaid
flowchart TD
    A["Request reaches an ALB node"] --> B{"Request well-formed,\nheaders within limits?"}
    B -->|"no"| E400["400"]
    B -->|"yes"| W{"AWS WAF blocks it?"}
    W -->|"yes"| E403["403"]
    W -->|"no"| X{"XFF longer than 30?"}
    X -->|"yes"| E463["463"]
    X -->|"no"| R{"Matched target group\nhas registered targets?"}
    R -->|"no"| E503["503"]
    R -->|"yes"| P{"Protocol matches\ntarget group version?"}
    P -->|"no"| E464["464"]
    P -->|"yes"| T{"Target connection\nand response"}
    T -->|"no connection in 10 s,\nor no data within idle timeout"| E504["504"]
    T -->|"reset, closed, malformed,\nor drained mid-request"| E502["502"]
    T -->|"client closed first"| E460["460"]
```

| Code | The ALB generates it when | First question to ask |
|---|---|---|
| `400` | the request is malformed, or a header exceeds the ALB's size limits, or the client closed before sending the full request | did a client release or a growing cookie change the request (`P-05`)? |
| `401` | an authenticate action is set to deny unauthenticated requests, or the identity provider denied the user | expected for unauthenticated callers on `/v1/admin/*` |
| `403` | an AWS WAF web ACL blocked the request | which WAF rule, and is it a false positive? |
| `405` | the client used the `TRACE` method | almost always a scanner |
| `408` | the client did not send a complete request within the idle timeout | slow clients, or uploads over a slow link |
| `460` | the client closed the connection before the ALB had a response | is the client's timeout shorter than the target's latency? |
| `463` | `X-Forwarded-For` holds more than 30 addresses | a proxy loop, or a client forging the header |
| `464` | the request's protocol is incompatible with the target group's protocol version | HTTP/1.1 caller on a gRPC target group |
| `500` | an error inside the ALB, including failures running a WAF web ACL and some authenticate-action failures | any recent WAF or auth change? |
| `502` | the target reset or closed the connection with a request outstanding, sent a malformed response, failed the TLS handshake when the ALB re-encrypts, or was still handling the request when its deregistration delay expired | keep-alive race (`A-01`)? crashing target? drain too short (`A-09`)? |
| `503` | the target group has **no registered targets** | did a deploy deregister everything, or does a rule point at an empty group (`A-02`)? |
| `504` | the ALB could not connect to the target within 10 s, or the target sent nothing within the idle timeout | slow target (`A-03`), or a security group or port mistake |
| `561` | the identity provider returned an error during an authenticate action | identity-provider outage or misconfiguration |

⚠️ Three readings of this table prevent most misdiagnoses:

1. **`503` does not mean "all targets unhealthy".** All-unhealthy produces fail-open, so users see
   whatever the broken targets return. `503` means there was nothing registered to send to.
2. **`502` and `504` are generated by the ALB but usually caused by the target.** They count in
   `HTTPCode_ELB_5XX_Count`, so the target's own error metrics stay clean while users suffer —
   doc 16's `O-07`.
3. **`460` is a 4xx that describes a latency problem.** The client gave up waiting. It counts in
   `HTTPCode_ELB_4XX_Count`, which nobody pages on, so a slow `search-svc` can hide inside a "client
   error" metric for weeks (`A-10`).

The ALB returns a few other rare 4xx and 5xx codes in narrow situations (unsupported
`Transfer-Encoding` values, oversized redirect URLs, Lambda-target limits); look them up on the
ALB troubleshooting page when one appears rather than guessing from the HTTP standard.

---

## What `lk-api-alb` costs, computed exactly

Recall from doc 01 the four LCU dimensions and the peak-hour arithmetic (us-east-1 prices as of late
2026; check current pricing before quoting):

```
One LCU = 25 new connections/s, or 3,000 active connections, or 1 GB processed per hour,
          or 1,000 rule evaluations/s (first 10 rules free)

New connections:     5,200 /s ÷ 25                               = 208 LCU
Active connections:  250,000 ÷ 3,000                             ≈  83 LCU
Processed bytes:     648 GB/h ÷ 1 GB                             = 648 LCU   ← largest
Rule evaluations:    60,000 req/s × (18 − 10) ÷ 1,000            = 480 LCU
Billed at peak:      648 LCU × $0.008                            ≈ $5.18 per hour
```

Doc 01 also noted that its monthly figure (≈ $1,657) is an approximation built from the daily
average, because billing takes the largest dimension *each hour*. Here is how to compute it exactly
from CloudWatch, and how to see which dimension drives each hour.

**Start with what AWS says you used.** `ConsumedLCUs` is the number of LCUs AWS charged for. Pull it
hourly for a month and you have the bill without any reconstruction:

```bash
ALB=app/lk-api-alb/4e1a7c0d9b2f3a65
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name ConsumedLCUs --dimensions Name=LoadBalancer,Value=$ALB \
  --start-time 2026-11-01T00:00:00Z --end-time 2026-12-01T00:00:00Z \
  --period 3600 --statistics Average Maximum
# Sum the hourly values and multiply by $0.008 for the month's LCU charge.
# Check the metric's documentation for which statistic matches billing in your account.
```

**Then decompose one hour into dimensions**, to know which one you could reduce. Pull the hourly
sums of the component metrics for the 15:00 UTC peak hour:

```bash
for m in NewConnectionCount ProcessedBytes RuleEvaluations RequestCount; do
  aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
    --metric-name $m --dimensions Name=LoadBalancer,Value=$ALB \
    --start-time 2026-11-17T15:00:00Z --end-time 2026-11-17T16:00:00Z \
    --period 3600 --statistics Sum --query 'Datapoints[0].Sum' --output text
done
```

With Larkspur's doc 01 numbers, the expected values and their conversion are:

```
ProcessedBytes (Sum):     180 MB/s × 3,600 s          = 648,000,000,000 bytes
                          ÷ 1,000,000,000 per LCU-hour = 648 LCU
NewConnectionCount (Sum): 5,200 /s × 3,600 s           = 18,720,000 (client side)
                          ÷ 3,600 s ÷ 25               = 208 LCU
RuleEvaluations (Sum):    60,000 × 8 × 3,600           = 1,728,000,000 if every request
                          is charged 8 rules
                          ÷ 3,600 s ÷ 1,000            = 480 LCU
RequestCount (Sum):       60,000 × 3,600               = 216,000,000
```

Two cautions make the decomposition honest. First, AWS documents `NewConnectionCount` and
`ActiveConnectionCount` as counting connections from clients to the ALB **and from the ALB to
targets**, so the raw sums overstate the client-side billing dimension a little; with pooled backend
connections the target side is small, but do not treat the metric as the billing figure. Second, the
`RuleEvaluations` sum is the experiment suggested earlier: if it comes out well below
`RequestCount × 8`, AWS is charging for rules processed rather than for every rule, and reordering
high-traffic rules earlier would reduce it. If it equals `RequestCount × 8`, ordering does not
matter for cost.

### Riverbend, where rules are the bill

Compare Riverbend's public ALB in the AWS collection: 18,000 requests per second and 64 rules.

```
Riverbend rule evaluations:   18,000 × (64 − 10) ÷ 1,000      = 972 LCU   ← billed
Riverbend processed bytes:    18,000 × 14 KB × 3,600 s        ≈ 907 GB/h = 907 LCU
```

Riverbend pays for rules; Larkspur pays for bytes. The same ALB product, with request rates a factor
of three apart, is billed on different dimensions because of one configuration choice. `A-08` works
out when Larkspur would cross over.

### LCU capacity reservation

⚠ version (November 2024). You can reserve a minimum number of LCUs for an ALB instead of asking AWS
support to pre-warm it. The reservation does not cap scaling, takes time to provision (AWS fulfils
requests as capacity allows; plan on hours, not minutes), and is billed whether or not you use it:

```bash
aws elbv2 modify-capacity-reservation --load-balancer-arn "$LK_API_ALB_ARN" \
  --minimum-load-balancer-capacity CapacityUnits=700
aws elbv2 describe-capacity-reservation --load-balancer-arn "$LK_API_ALB_ARN"
```

Larkspur does **not** reserve capacity for `lk-api-alb`. Its traffic rises from 7,500 to 60,000
requests per second over hours every weekday, which is the kind of growth an ALB's own scaling
follows comfortably. A reservation is for steps — a migration cutover that moves all traffic in one
DNS change, or an event like Gateline's onsale (`CS-7` in [doc 18](18-case-studies.md)). For the
cutover from the data centres, Larkspur reserved 700 LCU (the 648 peak plus about 8% margin) for
the week of the switch and removed it afterwards. The AWS collection's doc 03 covers reservation
sizing in depth.

---

## Commands you will use

```bash
# Where does a request go? Rules in priority order.
aws elbv2 describe-rules --listener-arn "$LK_API_443" \
  --query 'sort_by(Rules,&(to_number(Priority) || `99999`))[].[Priority,Conditions[0].Values,Actions[0].Type]' \
  --output table

# What does the ALB think of each target, and why?
aws elbv2 describe-target-health --target-group-arn "$TG_DOCS_API" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table

# Tuned health check
aws elbv2 modify-target-group --target-group-arn "$TG_DOCS_API" \
  --health-check-path /healthz --health-check-interval-seconds 10 \
  --health-check-timeout-seconds 5 --healthy-threshold-count 3 \
  --unhealthy-threshold-count 2 --matcher HttpCode=200

# Target-group behaviour: algorithm, drain, fail-open threshold
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_RENDER" --attributes \
  Key=load_balancing.algorithm.type,Value=least_outstanding_requests \
  Key=deregistration_delay.timeout_seconds,Value=60 \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50

aws elbv2 modify-target-group-attributes --target-group-arn "$TG_DOCS_API" --attributes \
  Key=deregistration_delay.timeout_seconds,Value=15 \
  Key=target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage,Value=50

aws elbv2 modify-target-group-attributes --target-group-arn "$TG_SEARCH" --attributes \
  Key=load_balancing.algorithm.type,Value=round_robin \
  Key=slow_start.duration_seconds,Value=120

# Load-balancer behaviour: timeouts, desync, XFF
# (the A-03 stopgap: idle timeout above the longest synchronous render)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$LK_RENDER_INT_ALB_ARN" \
  --attributes Key=idle_timeout.timeout_seconds,Value=150
aws elbv2 describe-load-balancer-attributes --load-balancer-arn "$LK_API_ALB_ARN" \
  --query 'Attributes[?starts_with(Key,`routing.http`) || starts_with(Key,`idle`)]' --output table
```

---

## The ALB failure catalogue

### A-01 · Intermittent 502s from a keep-alive mismatch

**What you see.** After `docs-api` moves behind `lk-api-alb`, a low, steady trickle of `502` appears
— worse at night than at peak, never reproducible on demand, never in `docs-api`'s own logs. Retrying
the same request always works.

**Mechanism.** The ALB pools connections to targets and closes idle ones after 60 seconds.
`docs-api`'s server closes idle connections after 5 seconds. Whenever the ALB picks a pooled
connection in the instant after the pod has closed it, the request meets a reset and the ALB
generates `502` (the sequence diagram above; doc 08's `C-01`). The rate is worse at night because
at low traffic more pooled connections sit idle past 5 seconds, so there are more closes to race
against.

**Confirm it.** `HTTPCode_ELB_502_Count` rises while `HTTPCode_Target_5XX_Count` stays flat. In the
access logs the signature is `elb_status_code = 502`, `target_status_code = -`, a real `target:port`,
`request_processing_time` near zero and `target_processing_time = -1`:

```sql
SELECT target_ip, count(*) AS bad_gateway
FROM lk_api_alb_logs
WHERE day = '2026/11/17' AND elb_status_code = 502 AND target_status_code = '-'
  AND target_processing_time = -1
GROUP BY target_ip ORDER BY bad_gateway DESC LIMIT 20;
-- spread thinly across all docs-api pods, not concentrated on one: a race, not a sick pod
```

**Recover.** Raise `docs-api`'s keep-alive timeout above 60 seconds and roll it out — in Node.js,
`server.keepAliveTimeout = 65_000` with `headersTimeout = 66_000`, as doc 08 shows. ⚠️ Lowering the
ALB's idle timeout below 5 seconds would also stop the race, but it would close every idle browser
connection after 5 seconds, multiply new connections and TLS handshakes, and cut off any response
that pauses for more than 5 seconds.

**Prevent.** Make "target keep-alive > ALB idle timeout" a checked item for every service behind an
ALB ([doc 20](20-golden-defaults-and-checklists.md)). Any time you raise the ALB idle timeout (for
example to 150 s on `lk-render-int-alb` in `A-03`), raise every target's keep-alive with it. Cost: idle
connections are held a little longer on the targets, which is negligible.

### A-02 · 503 because a target group has no registered targets

**What you see.** Requests carrying `X-Larkspur-Canary: true` — the internal QA team's traffic —
return `503` instantly. Everything else works. `docs-api-canary` shows zero healthy and zero
unhealthy hosts.

**Mechanism.** After a canary finished, its deployment was scaled to zero, so the AWS Load Balancer
Controller deregistered every target from `docs-api-canary`. Rule 50 still forwards canary-header
traffic there. A target group with no registered targets is the one case in which the ALB returns
`503`; it does not fall through to the next rule.

**Confirm it.** `aws elbv2 describe-target-health --target-group-arn "$TG_DOCS_CANARY"` returns an
empty list; access-log lines show `elb_status_code = 503`, `target:port = -`, and
`matched_rule_priority = 50`.

**Recover.** Delete rule 50 or point it at `docs-api`. Changes take effect within seconds.

**Prevent.** Make canary rules part of the canary's lifecycle — created and deleted with it — and
alarm on `HealthyHostCount + UnHealthyHostCount = 0` for any target group referenced by a rule. Watch
for the same `503` during deploys that replace every target at once.

### A-03 · 504 because long requests exceed the idle timeout

**What you see.** Larkspur launches a "whole-workflow bundle" export, which renders every document in
a workflow into one PDF. Bundles for large workflows fail with `504` after exactly 60 seconds;
ordinary exports (up to 45 seconds, doc 08) still work. `render-svc` logs show the large bundles
completing successfully at 80–120 seconds — after the user had already received an error.

**Mechanism.** The idle timeout applies to the target side: if `render-svc` sends no bytes for 60
seconds while rendering, `lk-render-int-alb` returns `504` to `docs-api`, and `docs-api`, itself
behind `lk-api-alb`'s 60-second idle timeout, passes the failure on. Every bundle longer than 60
seconds is guaranteed to fail, and its render work is thrown away — then the user retries, and it
fails again, costing `render-svc` the same slots a second time.

**Confirm it.** Access logs on `lk-render-int-alb` show `elb_status_code = 504`,
`target_status_code = -`, and `target_processing_time = -1`, with request durations clustered at 60
seconds and all on the bundle path; `HTTPCode_ELB_504_Count` correlates with bundle volume.

**Recover.** As a stopgap, raise the idle timeout on `lk-render-int-alb` above the longest bundle seen
(150 seconds) — and, per `A-01`, raise `render-svc`'s keep-alive above 150 seconds at the same time.
`lk-api-alb`'s idle timeout would have to rise too, which affects every client connection, so do not
leave it there.

**Prevent.** Make long work asynchronous: `docs-api` accepts the export, returns `202 Accepted` with a
job ID, and the client polls — the move doc 08's `C-04` describes for exports. Then no synchronous
request lasts more than seconds, the idle timeout can return to 60 seconds, and the deregistration
delay can come down with it. Doc 08's `C-06` covers ordering the whole timeout chain.

### A-04 · Fail-open sends traffic to broken targets

**What you see.** A bad `docs-api` release breaks every pod. Dashboards show `HealthyHostCount = 0`
and `UnHealthyHostCount = 120` — and yet the ALB keeps sending all traffic to the pods, users get
`500`s from the application, and the on-call engineer's expectation of a clean `503` "maintenance"
state never materialises.

**Mechanism.** When every target is unhealthy, the ALB routes to all of them. That is deliberate
(a health check failing everywhere is usually the check's fault), and it means the ALB cannot protect
you from a release that breaks everything. With the default fail-open threshold of one healthy
target, a *partial* failure is worse still: the survivors receive everything and collapse (derived
above: 840 requests per second per pod against a rating of 350).

**Confirm it.** `HealthyHostCount` is zero while `RequestCount` and `HTTPCode_Target_5XX_Count` stay
high. `describe-target-health` shows every target `unhealthy` with reason
`Target.ResponseCodeMismatch`.

**Recover.** Roll back the release. ⚠️ Do not deregister the "unhealthy" targets to force a `503` —
that turns a partial outage into a total one, and the rollback then has to wait for new targets to
pass their health checks (30 seconds at the tuned settings).

**Prevent.** Set `target_group_health.unhealthy_state_routing.minimum_healthy_targets.percentage` to
about 50 so a partial failure spreads load across all targets instead of crushing the survivors; keep
health checks shallow enough that "all unhealthy" really means the targets (doc 07's `H-01`); and
gate releases with a canary so a bad build never reaches all 120 pods.

### A-05 · Round robin on `render-svc`, and the switch to least outstanding requests

**What you see.** `render-svc`'s average utilisation is 69%, yet render p99 latency is several times
the 6.5 s that load testing measured, and a few instances at any moment have long queues while others
have free slots.

**Mechanism.** Round robin gives every instance about 7.4 renders per second regardless of how many
long renders it already holds. An instance stuck with 16 long renders keeps receiving work it queues
(about 48 renders over 6.5 s, derived above). Doc 05's `B-01` is the general case.

**Confirm it.** From access logs, group `target_processing_time` by `target_ip` per minute: the p99
spread between instances is wide, and the slow instances change from minute to minute (load, not a
bad host).

**Recover.** Switch the target group to `least_outstanding_requests`. The change applies to new
requests immediately, with no restart.

**Prevent.** Choose the algorithm by service-time variance: LOR when request cost varies by a large
factor. ⚠️ Then defend LOR's weakness explicitly — a fast-failing instance attracts traffic (`B-06`)
— with a health check that tests the instance's own render pool and disk at a 10-second interval,
and an alarm on per-target error rate from access logs. The cost is losing slow start, which you
replace with warm-up at boot.

### A-06 · Stickiness pins users after scale-out

**What you see.** During the migration a team enables duration-based stickiness on `docs-api`,
because the old HAProxy configuration inserted a server cookie for an in-memory draft cache
(introduced here). Weeks later, `docs-api` scales from 120 to 150 pods during an unusually busy
afternoon. The new pods sit at under half the load of the old ones, and p99 barely moves.

**Mechanism.** Browsers keep the `AWSALB` cookie and stay on their original pod; integration clients,
which keep no cookies, are spread evenly. Work it through with stated assumptions: the interactive
share of `docs-api` traffic equals the overall interactive share, 37,200 ÷ 60,000 = 62%, and in the
first hour after the scale-out 20% of interactive traffic comes from sessions that started after it.

```
docs-api traffic:                          42,000 req/s
  sticky (interactive, 62%):               26,040 req/s
  not sticky (integrations):               15,960 req/s

Each old pod:   15,960 ÷ 150  +  26,040 × 0.8 ÷ 120  +  26,040 × 0.2 ÷ 150
              = 106.4         +  173.6               +  34.7                 ≈ 315 req/s
Each new pod:   106.4 + 34.7                                                 ≈ 141 req/s
Check:          120 × 314.7 + 30 × 141.1 = 37,764 + 4,233                    ≈ 42,000 ✓
Without stickiness, every pod:             42,000 ÷ 150                      = 280 req/s
```

A 25% capacity increase gave the old pods 10% relief (350 → 315) instead of 20% (350 → 280).

**Confirm it.** `RequestCountPerTarget` cannot show this (it is a target-group average); access logs
grouped by `target_ip` and pod creation time can, and request headers show `AWSALB` on most browser
requests.

**Recover.** Accept slow convergence, or shorten `stickiness.lb_cookie.duration_seconds` so pins
expire sooner — at the cost of losing drafts held in the old pod's memory.

**Prevent.** Move the draft cache out of pod memory (into Redis) and turn stickiness off. If you must
keep it, prefer `app_cookie`, so the application ends sessions deliberately, and scale before the
peak rather than during it. Doc 06's `K-06` covers what stickiness does on failure.

### A-07 · Slow start not enabled

**What you see.** Each time `search-svc` scales out, the newest pod's latency spikes, it often fails
health checks and is removed, and search p99 gets briefly *worse* than before the scale-out.

**Mechanism.** The new pod receives its full share of about 195 requests per second against a cold
capacity of 80 — 244% (derived above). It queues, its health check times out, it is removed, and the
next new pod meets the same fate. Doc 05's `B-05`.

**Confirm it.** Access-log p99 `target_processing_time` for the new pod's `target_ip` in its first
two minutes, compared with its peers; `describe-target-health` showing the pod cycling between
`healthy` and `unhealthy` with `Target.Timeout`.

**Recover.** Enable `slow_start.duration_seconds = 120` on `search-svc` (it uses round robin, so
this is allowed). It applies to targets that become healthy after the change.

**Prevent.** Measure each fleet's cold-to-warm capacity curve and set slow start longer than the warm
time; pair it with an application warm-up before readiness. The cost: a new pod contributes less than
its full share for two minutes, so scale-out must begin a little earlier.

### A-08 · Rule evaluations become the dimension you pay for

**What you see.** Three teams each add a rule to `lk-api-alb` in a quarter (a new `/v2/` route, a
partner path, a header-based experiment). The monthly LCU charge rises more than the traffic did,
and `ConsumedLCUs` no longer tracks `ProcessedBytes`.

**Mechanism.** Rule evaluations and bytes both scale with request rate, so the crossover depends only
on the rule count. Under doc 01's conservative reading, rule evaluations exceed bytes when:

```
60,000 × (R − 10) ÷ 1,000  >  648
R − 10                     >  10.8
R                          >  20.8   → at 21 rules, rule evaluations become the largest dimension
At 21 rules:   60,000 × 11 ÷ 1,000 = 660 LCU  >  648 LCU of bytes
```

The ratio is the same at the 26,000 requests-per-second average, so once crossed it is crossed all
day. Every rule after that adds, per month:

```
26,000 req/s × 1 rule ÷ 1,000 = 26 LCU on average
26 LCU × 730 h × $0.008                          ≈ $152 per month per rule
```

Riverbend, at 64 rules, is the extreme: 972 LCU from rules against 907 from bytes.

**Confirm it.** Compare hourly `RuleEvaluations` (converted to LCU as above) with `ProcessedBytes`
for the same hour; the larger one is your bill.

**Recover.** Nothing urgent; it is cost, not availability.

**Prevent.** Consolidate rules — one rule can match several path values; move rarely used routes
(redirects, fixed responses for retired versions) to a separate listener or hostname served by a
cheaper path; and require a cost line in reviews for every new rule once the count approaches 20.
The AWS collection's doc 18 works through how much consolidation actually saves when two dimensions
are close.

### A-09 · Deregistration delay wrong in either direction

**What you see.** Two complaints in the same month. `docs-api` deploys take over 20 minutes and
engineers want them faster. And after someone "fixed" that by setting the delay to 5 seconds on
every target group, `render-svc` scale-ins produce bursts of `502` on exports.

**Mechanism.** Too long: `docs-api`'s rolling update replaces 25% of 120 pods per wave, and each wave
waits the full delay for in-flight requests that finish in milliseconds.

```
docs-api deploy, 4 waves:
  default delay      4 × 300 s = 1,200 s = 20 min spent draining
  delay 15 s         4 × 15 s  =    60 s =  1 min
```

Too short: a `render-svc` instance being scaled in holds about 11 renders in flight, and doc 08
derives that, because in-flight requests are length-biased, about 0.9 of them on average are slow
renders of 12 seconds or more — up to the 45-second export. When the 5-second delay expires, the ALB
closes their connections and returns `502` for each. Nearly every scale-in cuts off at least one
export.

**Confirm it.** For the slow case, `describe-target-health` shows targets in `draining` for the full
300 seconds with no requests in their access-log lines after the first second. For the short case,
`502` with `target_status_code = -` clustered at scale-in times, on instances in `draining`, all on
slow paths.

**Recover.** Set each target group's delay separately: 15 seconds for `docs-api` (10-second handler
deadline plus margin), 60 seconds for `render-svc` (45-second export plus margin).

**Prevent.** Derive the delay per fleet from its longest legitimate request, and make the target's
shutdown sequence wait for deregistration to propagate before it stops accepting work (doc 08's
`C-04`, `C-05`). AWS documents that a draining target with no in-flight requests and no active
connections finishes deregistering immediately, but pooled keep-alive connections often keep a busy
fleet's targets draining for the full delay — which is what happened to `docs-api`. Size the delay
assuming you will wait all of it.

### A-10 · 460, 463 and other ALB-generated codes misread

**What you see.** A dashboard of `HTTPCode_ELB_4XX_Count` on `lk-api-alb` doubles over a week, and
the team files it as "clients sending bad requests". Separately, Halvorsen reports that a fraction of
their calls fail with a status code, `463`, that their developers cannot find in any HTTP reference.

**Mechanism.** Most of the 4xx increase is `460`: Larkspur's mobile app has a 10-second timeout, and
`search-svc`'s p99 crept above it after an index grew. The client closed the connection, and the ALB
logged that as `460`. It is a latency regression on a target, filed under client errors. The `463`
is Halvorsen's proxies: a misconfigured pair of their forward proxies appended to
`X-Forwarded-For` in a loop until it exceeded 30 entries.

**Confirm it.** Split the 4xx by `elb_status_code` in the access logs, and for `460` group by path and
look at the target's latency on the same path:

```sql
SELECT elb_status_code, url_extract_path(request_url) AS path, count(*) AS n
FROM lk_api_alb_logs
WHERE day = '2026/11/17' AND elb_status_code IN (460, 463, 464)
GROUP BY 1, 2 ORDER BY n DESC LIMIT 20;
```

**Recover.** For `460`, fix the latency (here, re-shard the index) or raise the client timeout. For
`463`, give Halvorsen the request IDs and the header length; it is their proxy loop.

**Prevent.** Alarm on `460` as a latency signal, not as client noise, and keep a short internal
reference of the ALB-only codes (`460`, `463`, `464`, `561`) next to the dashboards. Doc 17 shows a
dashboard panel that separates ALB-generated codes from target-generated ones.

---

## What to take away

1. Every ALB setting lives on exactly one object. Idle timeout and header handling are on the load
   balancer; certificates on the listener; routing on rules; health, algorithm, slow start,
   stickiness and draining on the target group. Knowing the owner tells you where to look.
2. Rules are first-match by priority, not best-match. Put specific rules at lower numbers, leave
   gaps, and treat every rule beyond the tenth as a recurring cost: Larkspur crosses from bytes to
   rule evaluations at 21 rules, and each rule after that costs about $152 a month.
3. Choose the routing algorithm per target group by service-time variance. Round robin is right for
   `docs-api` and is the only algorithm with slow start; LOR is right for `render-svc` and attracts
   traffic to fast-failing targets; weighted random with Automatic Target Weights is the ALB's only
   passive outlier detection.
4. The ALB fails open when every target is unhealthy, and with the default threshold of one, a
   partial failure crushes the survivors (840 requests per second against a rating of 350). Set the
   minimum-healthy percentage so partial failures spread instead.
5. The idle timeout (60 s) applies to both connections and is also the slowest response the ALB will
   wait for. Targets must keep idle connections open longer than it, or you get the `502` race.
6. `503` means no registered targets, not all-unhealthy. `502` and `504` are counted as ALB errors
   but usually caused by targets. `460` is a latency problem filed as a client error.
7. Size the deregistration delay from each fleet's longest request: 15 seconds for `docs-api`
   saves 19 minutes per deploy over the default, and 60 seconds for `render-svc` prevents export
   failures at scale-in.
8. `lk-api-alb` is billed on processed bytes (648 LCU at peak); Riverbend's ALB on rule evaluations
   (972 LCU). Read `ConsumedLCUs` for the bill and the component metrics to learn which dimension
   you can reduce.
9. Reserve LCUs for steps (a cutover, an event), not for daily growth that the ALB follows on its
   own.

Next: [15-aws-network-load-balancer.md](15-aws-network-load-balancer.md), which does the same for the
Network Load Balancer in front of Larkspur's 420,000 Sync agents, where the unit of work is a flow
that lasts four hours.
