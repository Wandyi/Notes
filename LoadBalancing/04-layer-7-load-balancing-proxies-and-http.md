# Layer-7 Load Balancing: Proxies and HTTP

A layer-4 balancer (doc 03) forwards packets and never reads them. A layer-7 balancer does the
opposite: it accepts the client's connection as if it were the server, reads each HTTP request in
full, decides where *that request* should go, and sends it there over a connection of its own. It
can route by URL, rewrite headers, retry a failed request, and spread one long-lived HTTP/2
connection's requests across every backend — none of which a layer-4 balancer can do. It also
holds two connections where there used to be one, parses a protocol that attackers have spent
twenty years finding ambiguities in, and spends roughly eighty times as much CPU per request.

This doc explains what "terminating" a connection means and what follows from it: how the proxy
parses and routes HTTP; why HTTP/1.1 and HTTP/2 balance so differently and why a layer-4 balancer
cannot spread a gRPC client's requests; the headers a proxy adds and how to trust them; buffering
and slow clients; request smuggling; retries; header limits; HTTP/2 toward backends; and what all
of this costs. It uses the twelve HAProxy nodes in each of Larkspur's data centres from
[doc 01](01-the-running-systems-and-their-numbers.md) — 2,500 requests per second and 10,400
connections each — and Larkspur's largest integration customer, Halvorsen.

The central idea, stated in the README as one of the primer's theses:

> **A proxy is two connections, not one. Every timeout, pool, limit, parser and error exists twice,
> and the two sides must be configured to agree — the proxy's power and nearly all of its failure
> modes come from that one fact.**

The scenarios this doc owns are prefixed **`P-`** (layer-7 **p**roxying).

---

## What terminating a connection means

To **terminate** a connection is to be its endpoint. When a Larkspur client connects to
`api.larkspur.example`, the TCP handshake completes with an HAProxy node, the TLS handshake
completes with that HAProxy node (it holds the certificate and private key), and the HTTP request
is read by that HAProxy node. The client's connection ends there. As far as the client's kernel
knows, HAProxy *is* the server.

HAProxy then acts as a **client** toward the backend. It picks a backend for the request, opens (or
reuses) a separate TCP connection to it — from its own address and an ephemeral port, as in doc 02 —
and sends the request over that connection, usually with some headers added. The response comes
back on the backend connection, and HAProxy writes it onto the client connection.

```mermaid
sequenceDiagram
    participant C as Client
    participant H as HAProxy node
    participant S as search-svc VIP
    C->>H: TCP handshake
    C->>H: TLS handshake, ALPN picks h2
    C->>H: HTTP/2 stream 5 — GET /v1/search/docs?q=lease
    Note over H: parse, match host and path, pick be_search
    H->>S: TCP handshake (new conn, option httpclose)
    H->>S: HTTP/1.1 GET /v1/search/docs, adds X-Forwarded-For
    S->>H: 200 OK, 2.2 KB
    H->>S: FIN — HAProxy holds TIME_WAIT
    H->>C: HTTP/2 stream 5 — 200 OK
    Note over C,H: client connection stays open for the next request
    Note over H,S: two connections, two sets of timeouts, two protocols
```

Notice three things in the diagram, because each becomes a section of this doc:

1. **The two sides speak different protocols.** The client spoke HTTP/2 over TLS; the backend
   connection is plain HTTP/1.1. The proxy translates. Translation is where request smuggling
   (`P-02`) lives.
2. **The two sides have different lifetimes.** The client connection lives about 48 seconds (doc
   01) and carries many requests; the backend connection, under Larkspur's old `option httpclose`,
   lives for one request. Pooling, port exhaustion (doc 02 `W-01`) and idle-timeout mismatches
   (doc 08 `C-01`) all come from the two lifetimes being managed separately.
3. **The proxy has seen the whole request before the backend sees any of it.** That is what lets it
   route on content, rewrite headers and retry — and what makes it responsible for buffering
   (`P-04`) and for deciding whether a retry is safe (`P-06`).

**When not to use layer 7.** If the protocol is not HTTP (Larkspur Sync's custom framed protocol),
if you need the client's own TLS session to reach the backend end to end, or if all you need is to
spread short connections across identical backends, a layer-4 balancer is cheaper and has fewer
failure modes. Larkspur's `sync.larkspur.example` uses a Network Load Balancer for exactly this
reason (doc 15).

---

## Parsing and routing HTTP

Once the proxy has the request, it can match on anything in it. The common keys:

- **Host** — the `Host` header in HTTP/1.1, the `:authority` pseudo-header in HTTP/2. One proxy can
  serve many hostnames, each with its own routing.
- **Path** — exact match, prefix match, or regular expression.
- **Method**, **headers**, **cookies**, **query parameters**, and the client's source address.

Larkspur's HAProxy nodes route by path to four backends, exactly as doc 01's table describes. An
annotated version of the frontend:

```haproxy
defaults
    mode http
    option httplog
    timeout connect          3s
    timeout client          60s   # idle client connection
    timeout http-request    10s   # time allowed to receive complete request headers (P-04)
    timeout http-keep-alive 60s
    timeout server          30s   # time to wait for the backend's response

frontend fe_api
    bind :443 ssl crt /etc/haproxy/certs/api.pem alpn h2,http/1.1

    acl host_api   hdr(host) -i api.larkspur.example
    acl p_search   path_beg /v1/search/
    acl p_preview  path_beg /v1/preview/
    acl p_docs     path_beg /v1/documents/ /v1/workflows/

    # use_backend rules are evaluated top to bottom; the first match wins
    use_backend be_search   if host_api p_search
    use_backend be_preview  if host_api p_preview
    use_backend be_docs     if host_api p_docs
    default_backend be_auth                       # /v1/auth/* and everything else
```

Two properties of rule evaluation cause most routing incidents. Rules are **evaluated in order and
the first match wins** (in HAProxy, in Envoy's route list, in NGINX's prefix locations with their
own precedence rules, and in an ALB's numbered priorities). And **prefix matches are string
prefixes, not path segments**: `path_beg /v1/search` matches `/v1/search/docs` and also
`/v1/search-history`. When the `docs-api` team added a saved-searches endpoint at
`/v1/search-history`, a rule written without the trailing slash sent it to `search-svc`, which
returned `404`. That is `P-08`; the trailing slashes in the configuration above are the fix.

---

## HTTP/1.1, HTTP/2 and what each does to balancing

### HTTP/1.1: one request at a time per connection

In **HTTP/1.1**, a connection carries one request and its response, then the next request, then the
next. **Keep-alive** (the default in HTTP/1.1) means the connection stays open between requests
instead of closing after each. A connection can carry thousands of requests in a row, but only one
at a time: the second request cannot start until the first response has finished. (HTTP/1.1
**pipelining**, sending several requests without waiting, exists in the standard but is disabled by
essentially every browser and many servers, because one slow response blocks every request behind
it.)

That waiting is called **head-of-line blocking**: the request at the head of the line holds up
everything behind it. Browsers work around it by opening about six connections per hostname.
Larkspur's integration clients do the same with **connection pools** — doc 01's roughly 12,000
integration connections are HTTP/1.1 keep-alive pools, each connection carrying one request at a
time.

For balancing, HTTP/1.1 has a convenient property: **concurrency equals connections.** Ten requests
in flight need ten connections, so a layer-4 balancer that spreads connections evenly spreads
in-flight requests evenly too, as long as connections are reasonably short.

### HTTP/2: many requests at once on one connection

**HTTP/2** carries many requests at once on a single connection by splitting each into **frames**
labelled with a **stream** ID. Stream 1, 3 and 5 can all be in progress at the same time, their
frames interleaved on the wire. One connection per client is enough; HTTP/2 clients normally open
exactly one per origin and multiplex everything over it. Headers are compressed with **HPACK**, so
repeated headers (cookies, user agents) cost a few bytes after the first request.

HTTP/2 removes head-of-line blocking at the HTTP level, but not at the TCP level: all streams share
one TCP byte stream, so one lost packet stalls every stream until it is retransmitted. **HTTP/3**
runs over QUIC on UDP, where each stream is delivered independently, and removes that last form of
head-of-line blocking.

**gRPC** is a remote-procedure-call framework that runs over HTTP/2: each call is one HTTP/2
stream, and a client typically holds one long-lived connection (called a **channel**) per server
address and sends every call over it.

For balancing, HTTP/2 breaks the convenient property: **concurrency no longer equals connections.**
A single connection can carry one request per second or thousands. Which brings us to Halvorsen.

---

## Why a layer-4 balancer cannot spread one HTTP/2 connection

### Halvorsen on the gRPC SDK

Recall from doc 01 that Halvorsen sends **6,000 requests per second** from **three** NAT addresses.
Halvorsen's integration uses Larkspur's gRPC SDK and runs six worker processes, each holding one
gRPC channel — one HTTP/2 connection — for hours at a time (introduced here: two workers behind each
NAT address):

```
Halvorsen's connections:          6 (2 per NAT address)
Requests per connection:          6,000 ÷ 6                     = 1,000 req/s
```

### The naive design: an L4 balancer straight to `docs-api`

During AWS planning, someone proposed putting the gRPC SDK endpoint behind a Network Load Balancer
pointed directly at the `docs-api` pods, skipping the Application Load Balancer to save its LCU
charge. A layer-4 balancer places *connections*. Each of Halvorsen's six connections is placed on
one pod when it opens, and every request on it goes to that pod for the connection's lifetime:

```
docs-api rated load (doc 01):              350 req/s per pod at 65% CPU
docs-api absolute ceiling:                 350 ÷ 0.65              ≈ 538 req/s per pod at 100% CPU
A pod holding one Halvorsen connection:    1,000 req/s             ≈ 2.9× rated, 1.9× its ceiling
```

A pod receiving 1,000 requests per second when it can complete at most 538 builds a queue that
grows by about 460 requests every second until requests time out. Six of 120 pods are destroyed
while 114 sit at their normal load, and the fleet's average utilisation looks fine.

It can be worse. The chance that two of the six connections land on the same pod is the birthday
problem with 120 slots:

```
P(all six on different pods) = (120 × 119 × 118 × 117 × 116 × 115) ÷ 120⁶
                             = 1 × 0.9917 × 0.9833 × 0.9750 × 0.9667 × 0.9583
                             ≈ 0.881
P(at least one pod gets two) ≈ 1 − 0.881                       ≈ 12%  → that pod gets 2,000 req/s
```

That is `P-01`. Adding pods does not help: the six connections stay where they are.

### The layer-7 design: HAProxy spreads each request

When Halvorsen's connections terminate at a layer-7 proxy instead, the proxy reads each HTTP/2
stream as a separate request and balances it independently across all 120 pods:

```
Halvorsen's load per docs-api pod through a layer-7 proxy:   6,000 ÷ 120     = 50 req/s
```

Fifty extra requests per second on every pod, rather than a thousand on six of them. This is the
single most important reason gRPC and HTTP/2 traffic needs a layer-7 balancer — or client-side
balancing, where the client opens connections to many backends and spreads calls itself (doc 12).

```mermaid
flowchart LR
    subgraph HV["Halvorsen — 6 gRPC connections, 1,000 req/s each"]
        W["6 workers"]
    end
    W -->|"L4: each connection\npinned to one pod"| L4["NLB, layer 4"]
    L4 --> P1["6 of 120 pods\n1,000 req/s each\n(ceiling 538)"]
    L4 -.->|"no traffic\nfrom Halvorsen"| P2["114 pods idle\nfor Halvorsen"]
    W -->|"L7: each stream\nbalanced separately"| L7["HAProxy, layer 7"]
    L7 --> P3["all 120 pods\n+50 req/s each"]
```

### The residual imbalance one layer up

There is a subtlety that catches people who think layer 7 has solved the problem. In Larkspur's
data centres, the layer-4 tier sits *in front of* the HAProxy nodes. Halvorsen's six connections are
still placed by layer 4 — onto HAProxy nodes. Suppose all of Halvorsen's traffic reaches `dc-east`,
the nearer site, and the other 24,000 requests per second there spread evenly:

```
Other traffic per HAProxy node in dc-east:   (30,000 − 6,000) ÷ 12      = 2,000 req/s
A node holding one Halvorsen connection:     2,000 + 1,000              = 3,000 req/s
A node holding two:                          2,000 + 2,000              = 4,000 req/s
P(some node holds two of the six):
    1 − (12 × 11 × 10 × 9 × 8 × 7) ÷ 12⁶  =  1 − 665,280 ÷ 2,985,984  ≈ 78%
```

More likely than not, one HAProxy node runs at twice its neighbours' request rate. Layer 7 fixed
the backends; the proxies themselves are still balanced by connection. The remedies are the same
ones doc 08 develops for long-lived connections in general: headroom on the proxy tier, and a
maximum connection age after which the proxy sends HTTP/2 **GOAWAY** — a frame telling the client to
finish its streams and open a new connection — so that long-lived connections are periodically
re-placed.

---

## Headers the proxy adds, and how to trust them

### Why headers are needed

A proxy opens its own connection to the backend, so the backend sees the proxy's address as the
peer — the same loss of client identity that full NAT causes at layer 4 (doc 03 `F-01`). At layer 7
the fix is to write the lost facts into the request as headers:

- **`X-Forwarded-For`** (XFF) — the client's IP address. Each proxy that forwards the request
  *appends* the address it received the connection from, giving a comma-separated list:
  `X-Forwarded-For: 198.51.100.7, 10.20.1.17`.
- **`X-Forwarded-Proto`** — the scheme the client used (`https`), so a backend generating redirects
  or cookies with the `Secure` flag knows the client was on TLS even though the backend connection
  is plain HTTP.
- **`X-Forwarded-Host`** / **`X-Forwarded-Port`** — the original host and port.
- **`Forwarded`** — the standardised replacement (RFC 7239) that carries all of these in one header:
  `Forwarded: for=198.51.100.7;proto=https;host=api.larkspur.example`. It is cleaner but less
  widely parsed; most stacks still read the `X-` headers.
- **A request ID** — a unique identifier (often `X-Request-ID`) generated at the first proxy and
  passed to every service the request touches, so that logs across the system can be joined. If a
  trusted upstream already set one, keep it; otherwise generate one.

### Trusting X-Forwarded-For correctly

Here is the trap. `X-Forwarded-For` is a header, and a client can send any header it likes. If a
client sends:

```
X-Forwarded-For: 1.2.3.4
```

and your proxy appends the real peer address, the backend receives:

```
X-Forwarded-For: 1.2.3.4, 198.51.100.7
```

A backend that takes the **leftmost** address as "the client" now believes the request came from
`1.2.3.4`. Larkspur's `auth-svc` applied login rate limits per client IP using the leftmost entry;
an attacker rotating a fake XFF value on every request was never rate-limited at all, and the
e-signature audit trail could be made to record any address the signer chose. That is `P-03`.

The correct rule: **only addresses added by proxies you control are trustworthy.** Read the list
from the right. Each of your own proxies appended exactly one entry. Skip one entry per trusted
proxy hop; the first address you reach that was appended by your outermost proxy is the client's
real address, and everything to its left is unverified client input. Larkspur has one proxy hop
(HAProxy, which sees the real client address thanks to doc 03's direct server return), so the
rightmost entry is the client.

The cleanest implementation is to **strip incoming forwarding headers at the edge** so the list
starts clean:

```haproxy
frontend fe_api
    # Discard anything the client claims; this is the first proxy we control
    http-request del-header X-Forwarded-For
    http-request del-header Forwarded
    option forwardfor                              # add X-Forwarded-For: <real peer address>
    http-request set-header X-Forwarded-Proto https
    unique-id-format %{+X}o\ %ci:%cp_%fi:%fp_%Ts_%rt:%pid
    unique-id-header X-Request-ID                  # generate a request ID and send it to backends
```

Envoy expresses the same trust model with two settings on the HTTP connection manager:

```yaml
- name: envoy.filters.network.http_connection_manager
  typed_config:
    "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
    stat_prefix: ingress_api
    use_remote_address: true      # treat the TCP peer as the client and append it to XFF
    xff_num_trusted_hops: 0       # this Envoy is the edge: trust no XFF entries already present
```

If something you control sits in front of the edge proxy — a CDN, or an AWS ALB in front of Envoy —
the trusted hop count is 1, and the client is the second address from the right.

---

## Buffering and slow clients

### Why a proxy buffers at all

Between a fast backend on the local network and a slow client on a phone, someone has to hold the
bytes that have been produced but not yet delivered. A proxy holds them in **buffers**, and how much
it buffers decides who waits for whom.

On the **response** side, buffering protects backends from slow clients. HAProxy reads a response
into its buffer (`tune.bufsize`, 16 KB by default) and can release the backend connection once the
whole response is in the buffer, even if the client takes seconds to receive it. Larkspur's mean
response is 2.2 KB, so almost every response fits entirely, and `search-svc` is never held hostage
by a slow phone. A 5 MB response does not fit; the backend connection stays occupied until the
client has drained most of it. NGINX buffers responses by default and spills large ones to temporary
files; Envoy streams with flow control, bounded by `per_connection_buffer_limit_bytes` (1 MiB by
default, which Envoy's own edge guidance suggests reducing to tens of kilobytes on internet-facing
listeners).

On the **request** side, buffering protects backends from slow uploads. HAProxy's
`option http-buffer-request` waits for the complete request body before choosing a backend and
connecting, so a client that uploads at a crawl occupies a proxy buffer instead of a backend worker
(NGINX does this by default with `proxy_request_buffering on`).

### The slow-client attack

The proxy's own resources are exposed to the same problem. A **slowloris** attack opens many
connections and sends request headers one byte at a time, slowly enough never to finish and quickly
enough never to look idle. Each such connection holds a connection slot, a TLS session and a
partially filled buffer.

```
Per held connection on an HAProxy node:   40 KB TLS (doc 02) + 16 KB buffer    ≈ 56 KB
HAProxy maxconn per node (introduced here):                                      50,000
Slots the attacker must fill:             50,000 − 10,400 legitimate           = 39,600
Memory held:                              39,600 × 56 KB                      ≈ 2.2 GB
```

The memory is survivable; the slots are not. Once `maxconn` is reached, legitimate clients queue in
the kernel's accept queue and then fail. Across twelve nodes, the attacker needs about 475,000
connections — fewer than ten machines, if each uses its full range of about 64,000 source ports. That is `P-04`.

`timeout http-request` (10 s in the configuration above) bounds how long a client may take to send
complete headers. It does not make the attack impossible; it converts it from holding connections
to *re-opening* them — 39,600 connections every 10 seconds is 3,960 new TLS connections per second
per node — which is visible, rate-limitable per source address, and expensive for the attacker too.
Doc 09 (`T-08`) covers absorbing that at the edge.

---

## Request smuggling: when two parsers disagree

### How HTTP/1.1 marks where a request ends

On a keep-alive HTTP/1.1 connection, requests follow one another with no separator. The receiver
knows where one request's body ends and the next request begins from one of two headers:

- **`Content-Length: 44`** — the body is exactly 44 bytes.
- **`Transfer-Encoding: chunked`** — the body is a series of chunks, each prefixed with its length,
  ending with a zero-length chunk (`0` followed by a blank line).

A request that carries **both** is ambiguous. The standard says `Transfer-Encoding` wins and that
such a request should be treated as an error or normalised — but not every implementation has
always agreed.

### The attack

Suppose the front proxy uses `Content-Length` and the backend uses `Transfer-Encoding` — a **CL.TE**
desync — and the proxy reuses one backend connection for requests from different clients (as every
pooled proxy does). An attacker sends:

```
POST /v1/documents/import HTTP/1.1
Host: api.larkspur.example
Content-Length: <length of everything below this line>
Transfer-Encoding: chunked

0

GET /v1/admin/export-all HTTP/1.1
X-Ignore: x
```

The proxy reads `Content-Length`, considers everything one request, and forwards it. The backend
reads `Transfer-Encoding`, sees the body end at the `0` chunk, and treats the remainder —
`GET /v1/admin/export-all …` — as the **start of the next request** on that connection. When the
proxy forwards the next legitimate user's request over the same backend connection, the backend
glues it onto the attacker's prefix. The victim's request line becomes the value of the attacker's
`X-Ignore` header, the backend executes the attacker's request *with the victim's cookies*, and the
response goes to the victim.

```mermaid
sequenceDiagram
    participant A as Attacker
    participant P as Proxy (uses Content-Length)
    participant B as Backend (uses chunked)
    participant V as Victim
    A->>P: POST with both CL and TE, smuggled GET inside the body
    P->>B: forwards as one request on pooled connection 7
    B->>P: response to the POST
    Note over B: leftover bytes queued — start of a GET
    V->>P: GET /v1/documents with session cookie
    P->>B: forwards on the same pooled connection 7
    Note over B: victim request appended to the leftover GET
    B->>P: response to the attacker's GET, using victim cookie
    P->>V: victim receives the wrong response
```

That is **request smuggling** (`P-02`). The variants — TE.CL, the reverse; TE.TE, where both honour
`Transfer-Encoding` but one can be confused by an obfuscated spelling; and **HTTP/2 downgrade**
variants, where a front end accepts HTTP/2 and rewrites it as HTTP/1.1 for the backend — all share
one cause: **two parsers on the same byte stream disagree about where a request ends.**

### The defences

- **Reject ambiguity at the edge.** Current HAProxy, Envoy and NGINX versions normalise or reject
  requests with both headers, duplicate `Content-Length` values, or malformed chunking. Keep them
  current; most smuggling CVEs have been parser fixes.
- **Use one parser's interpretation end to end.** A proxy that fully parses, re-serialises and
  forwards a normalised request (rather than forwarding the client's bytes verbatim) leaves nothing
  for the backend to disagree about.
- **Speak HTTP/2 to backends**, where frame lengths are explicit — but validate any
  `content-length` against the frames when downgrading.
- **When in doubt, close.** Closing the backend connection after any request the proxy found
  suspicious denies the attacker the shared connection the attack needs.

---

## Retries at the proxy, and idempotency

Because the proxy holds the whole request, it can resend it to a different backend when something
goes wrong. Done carefully, that turns a backend crash into an invisible blip. Done carelessly, it
performs actions twice.

The question is always the same: **could the first backend have acted on the request?**

- **The connection failed before the request was sent** (connection refused, connect timeout).
  Nothing was sent, so nothing happened. Always safe to retry.
- **The backend refused the request explicitly** without processing it (an HTTP/2 `REFUSED_STREAM`,
  or a `503` the proxy itself generated because no backend was available). Safe.
- **The request was sent and no response arrived** (the connection reset mid-response, the response
  timeout expired). The backend may have done the work. Safe only if the request is **idempotent**
  — repeating it has the same effect as doing it once. `GET`, `HEAD`, `PUT` and `DELETE` are
  defined as idempotent; `POST` is not.

Larkspur learned this with `POST /v1/workflows/{id}/send`, which emails signature requests to every
signer. It runs at about 150 requests per second at peak (introduced here). During a slow database
minute, about 2% of those calls exceeded HAProxy's response timeout, and HAProxy had been configured
to retry on `response-timeout`:

```
Send calls timing out and retried:    150 /s × 0.02                 = 3 /s
Duplicate signature-request emails:   3 /s × 60 s                   = 180 per minute
```

Each retry went to another `docs-api` pod, which sent the emails again — while the first pod, merely
slow, finished sending its copy too. That is `P-06`. The safe configuration retries only what could
not have reached a backend:

```haproxy
backend be_docs
    balance leastconn
    http-reuse safe
    retries 2
    retry-on conn-failure                   # never sent: always safe
    http-request disable-l7-retry if METH_POST
```

```yaml
# Envoy route: retry only failures that cannot have reached the application
route:
  cluster: docs_api
  retry_policy:
    retry_on: "connect-failure,refused-stream"
    num_retries: 2
```

The complete fix is in the application: an **idempotency key**, a client-supplied unique ID on each
`POST` that the backend records, so a repeated request with the same key returns the first result
instead of acting again. With idempotency keys, retrying `POST` becomes safe. Retries at several
layers also multiply — three layers retrying three times each is 27 attempts — which doc 08 covers
as `C-07`.

---

## Header size limits

Every HTTP implementation limits how large the request line and headers may be, to bound the memory
an attacker can make it allocate. The limits differ, and when the proxy's limit is larger than a
backend's, a request the proxy accepted is rejected one hop later.

Representative defaults (check your versions — these change):

```
HAProxy:      request line plus all headers must fit in tune.bufsize (16 KB),
              less space reserved for header rewrites
Envoy:        max_request_headers_kb = 60 KB
AWS ALB:      16 KB request line, 16 KB per header, 64 KB in total
NGINX:        large_client_header_buffers 4 × 8 KB (any single header line ≤ 8 KB)
Node.js:      16 KB for all headers
Tomcat:       maxHttpHeaderSize 8 KB
```

The usual cause of growth is **cookies**. When Larkspur added group claims to its single-sign-on
session cookie, users in customer organisations with hundreds of groups got cookies of about 10 KB
(introduced here). HAProxy accepted them (under 16 KB), `docs-api` on Node.js accepted them (under
16 KB), and `search-svc`, a JVM service with an 8 KB limit, rejected them with `400 Bad Request`.
Search failed for exactly the users at the largest customers, and nobody else. That is `P-05`.

The rule is to make the proxy's limit the **smallest** in the chain — so that oversized requests are
rejected once, at the edge, with a clear `431 Request Header Fields Too Large` and a log line — and
to watch cookie sizes as a product metric. In Envoy, `max_request_headers_kb` sets the limit; in
HAProxy, `tune.bufsize` does, and it applies to every buffer, so raising it raises memory per active
request as well.

---

## HTTP/2 to backends, and stream limits

### Why speak HTTP/2 to backends

A proxy can speak HTTP/2 on its backend side too. One connection per backend carries many concurrent
requests, so there are no new connections per request, no ephemeral-port pressure (doc 02 `W-01`),
and no head-of-line blocking at the HTTP level. gRPC backends require it.

### What the stream limit does

Each HTTP/2 endpoint advertises **`SETTINGS_MAX_CONCURRENT_STREAMS`**: the most streams the peer may
have open on this connection at once. A proxy that has reached the limit on a connection must
either open another connection or **queue** the request inside itself until a stream finishes.

In the data centres, `preview-svc` and `docs-api` reach `render-svc` through a small internal Envoy
tier, `render-lb` — the on-premises equivalent of `lk-render-int-alb` (introduced here). The render
team set each instance's `SETTINGS_MAX_CONCURRENT_STREAMS` to 16, one per render slot, intending it
as backpressure. Two outcomes are possible, depending on how the proxy treats the limit:

1. **The proxy opens another connection.** Envoy, when a connection is at its stream limit, opens a
   new connection to the same host, up to its connection limits (check your version's connection-pool
   behaviour). The per-connection cap is then not a
   per-instance cap at all: an instance can receive 32 or 48 concurrent renders on two or three
   connections, and the backpressure the render team designed does nothing.
2. **The proxy is limited to one connection per host.** Then the cap holds — and the excess waits
   in the proxy's pending queue, where `render-svc`'s own metrics cannot see it.

Larkspur configured the second, deliberately, so the cap would hold:

```yaml
clusters:
- name: render_svc
  connect_timeout: 1s
  lb_policy: LEAST_REQUEST
  typed_extension_protocol_options:
    envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
      "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
      explicit_http_config:
        http2_protocol_options:
          max_concurrent_streams: 16          # never more than 16 per connection
  circuit_breakers:
    thresholds:
    - max_pending_requests: 1024              # Envoy's default, shown for clarity
      max_requests: 1024
    per_host_thresholds:
    - max_connections: 1                      # one connection per render instance → 16 per instance
```

### The queue, derived

Recall doc 01's `render-svc` capacity and doc 06's cache-change load:

```
Concurrent render slots:   54 instances × 16                       = 864
Maximum completion rate:   864 ÷ 1.5 s mean                        = 576 renders/s
Arrival rate after the preview-cache change (doc 06, K-02):         792 renders/s
Queue growth in render-lb: 792 − 576                               = 216 requests/s
Time to fill the 1,024 pending slots:   1,024 ÷ 216                ≈ 4.7 s
Added wait for a request at the back of a full queue:
                           1,024 ÷ 576 /s                          ≈ 1.8 s
```

Within five seconds of the change, every render request waits up to 1.8 s in Envoy before reaching
an instance, and then Envoy starts rejecting the overflow with `503` (its access log marks these
with the `UO`, upstream overflow, flag). `render-svc`'s dashboards show 100% slot utilisation and
normal per-render latency, because the waiting happens one hop earlier. That is `P-07`. The queue
did its job — it bounded the damage instead of overloading every instance — but only someone looking
at the proxy's pending-request metrics would know why latency had doubled.

---

## What layer 7 costs, compared with layer 4

Everything above costs CPU. A rough per-node budget for an HAProxy node at doc 01's peak, with the
per-operation costs stated as assumptions (introduced here — measure your own; they vary by a
factor of several with hardware, configuration and logging):

```
Per HAProxy node per second, at peak:

HTTP parse, route, header rewrite, log:   2,500 req × 30 µs             =  75 ms
Kernel TCP work, both connections:        2,500 req × 20 µs             =  50 ms
Backend connect and close (httpclose):    2,500 × 15 µs                 =  38 ms
Client accept and close:                  217 × 15 µs                   =   3 ms
TLS bulk encryption:                      7.5 MB/s at ~1.5 GB/s per core =   5 ms
Full TLS handshakes:                      87 × ~1 ms (RSA-2048, doc 09) =  87 ms
Resumed handshakes:                       130 × ~0.1 ms                 =  13 ms
                                                                          ──────
Total                                                                   ≈ 271 ms of CPU per second
                                                                        ≈ 0.27 cores
Per request:                              271 ms ÷ 2,500                ≈ 108 µs
```

(Resumed handshakes: doc 01's 217 new connections per node × 60% resumption ≈ 130.)

Compare a layer-4 node from doc 03: about 18,900 inbound packets per second for 7,500 requests,
roughly 2.5 packets per request, at about 0.5 µs per packet on an XDP path:

```
Per request at layer 4:      2.5 packets × 0.5 µs                  ≈ 1.3 µs
Ratio:                       108 µs ÷ 1.3 µs                        ≈ 80×
```

Two conclusions, which pull in different directions:

1. **Per request, layer 7 costs about eighty times what layer 4 does,** and the largest single item
   is TLS handshakes — which doc 09 shows can be cut by a factor of about twenty with ECDSA
   certificates. This is why the layer-4 tier goes in front: four cheap L4 nodes can front any
   number of L7 nodes, and L7 capacity can be added without clients noticing.
2. **In absolute terms, both are cheap at Larkspur's scale.** A quarter of a core per HAProxy node
   is not what sized the tier at twelve nodes per site. Failure domains, headroom for a whole-site
   failover (each node would carry 5,000 requests per second and 20,800 connections if one data
   centre took all traffic), reconnect bursts after a node or site failure, and attack absorption
   did. Features you add — compression, Lua scripts, large regex rule sets, WAF inspection — can
   multiply the per-request figure several times over, which is where L7 CPU budgets actually go.

---

## The layer-7 proxying failure catalogue

| Class | Scenarios |
|---|---|
| **Balancing granularity** | `P-01`, `P-07` |
| **Parsing and trust** | `P-02`, `P-03`, `P-05`, `P-08` |
| **Resources and side effects** | `P-04`, `P-06` |

### P-01 · An HTTP/2 or gRPC connection pinned behind a layer-4 balancer

**What you see.** A handful of backends are saturated — CPU at 100%, queues growing, timeouts — while
the rest of the fleet is at normal load. Adding backends does not relieve the hot ones. The hot
backends change only when clients reconnect.

**Mechanism.** A layer-4 balancer places connections; HTTP/2 and gRPC clients send everything over
one long-lived connection. Halvorsen's six connections at 1,000 requests per second each would land
on six `docs-api` pods whose ceiling is 538, with a 12% chance that one pod gets two.

**Confirm it.** Per-backend request rate is wildly uneven while per-backend connection counts are
small and similar. Group requests by client connection (or by source address) and find a few
connections carrying most of a hot backend's load.

**Recover.** Restart the hot backends one at a time to force the clients to reconnect elsewhere —
this moves the problem rather than fixing it. Route the traffic through a layer-7 proxy.

**Prevent.** Put HTTP/2 and gRPC behind a layer-7 balancer, or use client-side balancing that opens
connections to many backends (doc 12); add a maximum connection age with GOAWAY so long-lived
connections are re-placed (doc 08). The cost is layer 7's CPU and its extra connection.

### P-02 · Request smuggling, or front-end/back-end desync

**What you see.** Rarely anything obvious: users receiving responses meant for others, unexplained
requests to internal endpoints in backend logs that never appear in the proxy's logs, or a security
report. Sometimes a spike in `400` responses at the backend for requests the proxy logged as fine.

**Mechanism.** The proxy and the backend disagree about where a request ends — `Content-Length`
versus `Transfer-Encoding`, or an HTTP/2-to-HTTP/1.1 downgrade — so bytes the proxy thought were one
request's body become the start of another request on a shared backend connection.

**Confirm it.** Compare request counts per backend connection between the proxy's and the backend's
logs; a backend that logged more requests than the proxy sent is the signature. Test with a
smuggling scanner against a staging environment that uses the same proxy and backend versions.

**Recover.** Disable backend connection reuse temporarily (one request per connection removes the
shared stream the attack needs, at the cost of doc 02's port arithmetic), and upgrade the proxy.

**Prevent.** Keep proxies current; reject requests with both `Content-Length` and
`Transfer-Encoding`; normalise requests at the edge; prefer HTTP/2 to backends with length
validation.

### P-03 · A spoofed X-Forwarded-For header is trusted

**What you see.** Rate limits that never trigger for an attacker, geolocation or fraud scores that
are nonsense for some requests, or audit records showing addresses like `1.2.3.4` or `127.0.0.1` for
real users.

**Mechanism.** The backend takes the leftmost `X-Forwarded-For` entry, which the client wrote, rather
than the entry appended by the outermost trusted proxy.

**Confirm it.** Send a request with `X-Forwarded-For: 203.0.113.99` and check what the backend logs
or rate-limits on. Search access logs for XFF lists longer than your number of proxy hops.

**Recover.** Strip incoming `X-Forwarded-For` and `Forwarded` at the edge
(`http-request del-header X-Forwarded-For`), or switch backends to reading the correct entry from the
right.

**Prevent.** One documented rule for the whole system — "the client is the address appended by the
edge proxy" — implemented in one shared library, with the trusted hop count configured in the proxy
(`xff_num_trusted_hops` in Envoy). It costs nothing but agreement.

### P-04 · Slow clients and buffering exhaust the proxy (slowloris)

**What you see.** Connection counts on the proxy climb to `maxconn` while request rate stays flat or
falls; legitimate clients time out connecting; proxy memory rises; most open connections are in the
"receiving request headers" state.

**Mechanism.** Each slow connection holds a slot, about 40 KB of TLS state and a 16 KB buffer. Filling
the 39,600 spare slots on one HAProxy node holds 2.2 GB and, more importantly, every slot.

**Confirm it.** HAProxy's stats show current sessions near the limit with a low request rate; logs
show many requests terminated with timeouts during header reception (termination state beginning
`cR`). Group connections by source address to find the senders.

**Recover.** Lower `timeout http-request` (to 5–10 s), block the top source addresses, and enable
per-source connection-rate limits with a stick table.

**Prevent.** Always set a header-receive timeout (`timeout http-request` in HAProxy,
`request_headers_timeout` in Envoy); buffer slow request bodies at the proxy
(`option http-buffer-request`); keep Envoy's per-connection buffer limits small on the edge; size
`maxconn` against memory with headroom. Doc 09's `T-08` covers volumetric versions.

### P-05 · Header-size limits differ between proxy and backend

**What you see.** A specific group of users — at Larkspur, users in large customer organisations —
get `400` or `431` from one service only. Clearing cookies fixes it temporarily. The proxy logs the
requests as forwarded normally.

**Mechanism.** The proxy accepts headers up to its limit (16 KB in HAProxy) and the backend rejects
anything over its own smaller one (8 KB in `search-svc`). Cookie growth — SSO group claims of about
10 KB — pushes some users across the smaller limit.

**Confirm it.** Find the failing requests in the backend's logs (or its framework's rejection
counter) and the proxy's logged request size; compare the largest request header sizes in the proxy's
logs with each backend's configured limit.

**Recover.** Raise the backend's limit, or shrink the cookie (move claims server-side and keep a
reference in the cookie).

**Prevent.** Make the edge proxy's limit the smallest in the chain, so oversized requests fail once,
at the edge, with a clear `431`; monitor request-header size percentiles; review anything that adds
to cookies.

### P-06 · The proxy retries non-idempotent requests and duplicates side effects

**What you see.** Customers report duplicate emails, double charges or duplicate records, clustered in
time around a latency incident. Backend logs show the same request handled by two different pods a
few seconds apart.

**Mechanism.** The proxy retried a request after a response timeout or a mid-response reset, when the
first backend had already acted. Larkspur's 3 retried send calls per second produced 180 duplicate
signature-request emails a minute.

**Confirm it.** Proxy logs show the request with a retry count above zero (HAProxy logs the retry
count in the `retries` field of `option httplog`); match request IDs across backend logs and find the
same ID on two pods.

**Recover.** Restrict retries to connection failures immediately (`retry-on conn-failure`,
`disable-l7-retry` for `POST`); deduplicate the side effects that already happened.

**Prevent.** Retry only what cannot have reached the application; add idempotency keys to every
`POST` with side effects; add a retry budget so retries cannot multiply across layers (doc 08 `C-07`).

### P-07 · HTTP/2 to the backend: requests queue at the stream limit

**What you see.** End-to-end latency rises sharply while the backend reports normal per-request
latency and 100% concurrency; soon after, the proxy returns `503` with an upstream-overflow flag
(`UO` in Envoy's access log).

**Mechanism.** With one HTTP/2 connection per backend and `SETTINGS_MAX_CONCURRENT_STREAMS` at 16,
the 864 render slots are the most that can be in flight; requests beyond that wait in the proxy's
pending queue. At 792 arrivals per second against 576 completions, the queue grows 216 per second,
fills Envoy's 1,024 pending slots in about 4.7 s, and adds up to 1.8 s of wait. (If the proxy is
instead allowed to open more connections per backend, the opposite happens: the stream limit stops
limiting anything and the backends are overloaded.)

**Confirm it.** Envoy's cluster statistics `upstream_rq_pending_active` near the limit and
`upstream_rq_pending_overflow` rising; the backend's in-flight count pinned at exactly
`instances × stream limit`.

**Recover.** Remove the excess load at its source (doc 06 `K-02`); add backends; shed lower-priority
requests at the proxy.

**Prevent.** Decide deliberately whether the stream limit is meant as a per-backend concurrency cap,
and configure the proxy to match (one connection per host, as above, or a separate concurrency
limit); alert on the proxy's pending-queue depth, not just backend metrics; size `max_pending_requests`
to the latency you are willing to add.

### P-08 · Host or path rule ordering sends traffic to the wrong pool

**What you see.** A new endpoint returns `404` (or the wrong content) in production while working in
the service's own tests; or, after a routing change, a slice of traffic for one service appears at
another.

**Mechanism.** Rules are evaluated in order, first match wins, and prefix matches are string
prefixes. `path_beg /v1/search` matched `/v1/search-history`, sending a `docs-api` endpoint to
`search-svc`.

**Confirm it.** Find the backend the proxy chose in its access log (HAProxy logs the backend name);
replay the path against the rule list in order.

**Recover.** Add a more specific rule above the broad one, or add the trailing slash to the prefix.

**Prevent.** Write prefixes with trailing slashes, or match exact paths plus prefixes; keep a routing
test suite that asserts the backend for every documented path and runs on every configuration
change; on ALB, leave gaps between rule priorities and review them (doc 14).

---

## What to take away

1. **A proxy is two connections.** The client side and the backend side have separate protocols,
   lifetimes, timeouts, pools and errors, and nearly every layer-7 failure is the two sides
   disagreeing.
2. **Layer 7 balances requests; layer 4 balances connections.** For HTTP/1.1 these are nearly the
   same; for HTTP/2 and gRPC they are completely different, because one connection can carry
   thousands of requests per second.
3. **Six gRPC connections at 1,000 requests per second each, behind a layer-4 balancer, overload six
   `docs-api` pods to almost twice their ceiling** while 114 pods idle — and adding pods does nothing.
   Through a layer-7 proxy, the same load adds 50 requests per second to every pod.
4. **Layer 7 behind layer 4 still balances the proxies by connection.** Expect one HAProxy node to
   carry twice its neighbours' load from a few large clients, and give connections a maximum age.
5. **Only forwarding headers added by your own proxies are trustworthy.** Strip incoming
   `X-Forwarded-For` at the edge, or read it from the right, skipping one entry per trusted hop.
6. **Set a timeout for receiving request headers.** Without it, slow clients hold connection slots
   indefinitely; with it, a slowloris becomes a connection-rate problem you can see and limit.
7. **Request smuggling comes from two parsers disagreeing about where a request ends.** Keep proxies
   current, reject requests with both `Content-Length` and `Transfer-Encoding`, and normalise at the
   edge.
8. **Retry only what cannot have reached a backend,** unless the request is idempotent or carries an
   idempotency key. A response-timeout retry of a `POST` performs the action twice.
9. **Make the edge proxy's header-size limit the smallest in the chain,** so oversized requests fail
   once, clearly, at the edge.
10. **An HTTP/2 stream limit to backends either caps concurrency and queues invisibly in the proxy,
    or caps nothing because the proxy opens more connections.** Know which one you configured, and
    watch the proxy's pending queue.
11. **Layer 7 costs about eighty times layer 4 per request — about 108 µs against 1.3 µs — and the
    biggest item is TLS handshakes.** At Larkspur's scale both are cheap; the tier is sized for
    failure and attack, not steady-state CPU.

Next: [05-balancing-algorithms.md](05-balancing-algorithms.md), which takes the decision this doc
kept saying "the proxy picks a backend" about, and shows how round robin, least connections, least
outstanding requests and power-of-two choices each make it — and where each one fails.
