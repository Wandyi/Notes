# The Service Mesh: Sidecars, Mutual TLS and Layer-7 Traffic

A service mesh puts a proxy next to every workload and sends all of the workload's traffic through
it. That one decision buys you encryption between every pair of services, an identity for every
caller, retries and timeouts you can change without redeploying, and a log line for every request.
It also adds two more hops to every call, a second connection where there used to be one, a
control plane that must stay healthy for new pods to start, and a set of error codes that most
engineers have never learned to read.

This doc explains how an Istio sidecar captures traffic, how the control plane programs it, what
mutual TLS checks and when, how the sidecar decides which protocol a port speaks, how to read
Envoy's response flags, what the mesh's retries and timeouts do by default, what a sidecar costs
and how to make it cheaper, how to start and stop pods in the right order, and how certificates
are issued and expire. It ends with the mesh failure catalogue, `M-01` to `M-09`.

The [`LoadBalancing`](../../LoadBalancing/README.md) primer's doc 12,
[client-side and service-mesh load balancing](../../LoadBalancing/12-client-side-and-service-mesh-load-balancing.md),
covers the mesh *as a load balancer* — how Envoy picks an endpoint, look-aside balancing and xDS
in outline. This doc does not repeat that material. It covers the mesh *as a set of hops you
have to debug*.

---

## Why Copperline runs a mesh, and when you should not

Copperline adopted Istio in 2023 for three reasons, in this order:

1. **The PCI audit required encryption in transit between every service that handles payment
   data**, and the security team wanted that encryption to carry an identity ("this caller is
   `checkout-svc`"), not just a network address. Writing mutual TLS into 210 services in four
   languages was not realistic. A sidecar does it for all of them.
2. **Cross-cluster traffic needed a way to work across overlapping pod address ranges.** As doc 01
   explained, all four clusters give pods addresses from `100.64.0.0/16`. Istio's multi-network
   mode routes cross-cluster calls through east-west gateways, so the overlap does not matter.
   Docs 09 to 11 cover this.
3. **Uniform telemetry.** Every request through a sidecar produces the same metrics and the same
   access log format, whatever language the service is written in. Doc 15 builds on this.

Before you copy that decision, notice what was *not* on the list: retries, circuit breaking and
traffic splitting. Most HTTP and gRPC libraries already do those well, and moving them into the
mesh is a reason to adopt a mesh only if you have many languages and no shared client library.

**If you have one cluster, one or two languages, a shared client library, and no regulatory reason
to encrypt every internal call, you probably do not need a mesh.** Use your library's retries and
timeouts, use NetworkPolicy (doc 07) for access control, and use TLS at the edge. A mesh adds
roughly 1–3 ms per hop, a control plane to operate, and every failure mode in this doc. If you need
only encryption and identity, look at Istio's ambient mode, described near the end of this doc,
before you choose sidecars.

---

## How a sidecar captures traffic: two iptables redirects

A pod with an Istio sidecar has two containers you did not write and one you did:

- **`istio-init`**, an init container that runs before anything else, writes iptables rules into
  the pod's network namespace, and exits. (If the cluster runs the **Istio CNI plugin**, the CNI
  plugin writes the same rules during pod network setup instead, and there is no `istio-init`. The
  CNI plugin approach removes the need for every pod to have the `NET_ADMIN` capability, which is
  why Copperline's `use1-pci` cluster uses it.)
- **`istio-proxy`**, the Envoy sidecar, which runs as user ID **1337**.
- Your application container.

The rules `istio-init` writes are in the pod's own `nat` table. Recall from doc 02 that every pod
has its own network namespace, and therefore its own netfilter rules, separate from the node's.
Two redirects matter:

- **Outbound:** every TCP connection the pod *opens*, to any address and any port, is redirected to
  Envoy on **port 15001** — *unless* the process opening it runs as user 1337. That exception is
  what stops Envoy's own outbound connections from being redirected back into Envoy forever.
- **Inbound:** every TCP connection *arriving* at the pod is redirected to Envoy on **port 15006**,
  except connections to Envoy's own ports (15020, 15021, 15090 and a few others).

You can see these rules from the node, by entering the pod's namespace (doc 14 shows how to find
the process ID):

```bash
# on the node that runs checkout-svc-7c9f6d-2xq8n, in use1-prod-a
sudo nsenter -t 48211 -n iptables-save -t nat | grep -E 'ISTIO_(OUTPUT|REDIRECT|IN_REDIRECT)'
```

```
-A ISTIO_OUTPUT -m owner --uid-owner 1337 -j RETURN
-A ISTIO_OUTPUT -j ISTIO_REDIRECT
-A ISTIO_REDIRECT -p tcp -j REDIRECT --to-ports 15001
-A ISTIO_IN_REDIRECT -p tcp -j REDIRECT --to-ports 15006
```

(The real output has more lines — exceptions for localhost, for excluded ports and address ranges,
and for DNS when DNS capture is on. These four lines are the ones that matter for understanding.)

### One call becomes three connections

Now follow `checkout-svc` calling `inventory-svc` at `inventory-svc.inventory:8080`:

1. The application opens a TCP connection to the ClusterIP `172.20.41.17:8080`. The kernel's
   outbound rule redirects it to Envoy on `127.0.0.1:15001`. The application believes it is talking
   to `inventory-svc`; it is talking to its own sidecar. **Connection 1:** application to local
   Envoy, inside the pod.
2. Envoy reads the original destination (the kernel records it, and Envoy asks for it with a socket
   option), matches `172.20.41.17:8080` against its listener configuration, recognises it as
   `inventory-svc`, reads the HTTP request, applies routing rules, picks one `inventory-svc` pod —
   say `100.64.18.203` — and opens a **mutual TLS** connection to it on port 8080. Because Envoy
   runs as user 1337, this connection is not redirected. **Connection 2:** source Envoy to
   destination pod, encrypted.
3. On the destination pod, the inbound rule redirects that connection to the destination's Envoy on
   port 15006. That Envoy completes the TLS handshake, checks the caller's certificate, applies
   authorization policy, and opens a plain connection to the `inventory-svc` process on port 8080.
   **Connection 3:** destination Envoy to the application, inside the pod.

```mermaid
flowchart LR
    subgraph SRC["Pod checkout-svc"]
        APP1["checkout-svc process"] -->|"connection 1\nplain, redirected to :15001"| E1["istio-proxy\nuid 1337"]
    end
    subgraph DST["Pod inventory-svc"]
        E2["istio-proxy\n:15006"] -->|"connection 3\nplain"| APP2["inventory-svc process\n:8080"]
    end
    E1 -->|"connection 2\nmutual TLS to 100.64.18.203:8080,\nredirected to :15006 on arrival"| E2
```

This explains three things that confuse people the first time:

- **kube-proxy is mostly bypassed.** Envoy picks the pod itself and connects to the pod address,
  not to the ClusterIP. kube-proxy's rules for the ClusterIP are never used for meshed traffic. So
  an endpoint that has left kube-proxy's rules but is still in Envoy's configuration (or the
  reverse) behaves differently from what doc 04's analysis predicts — the relevant control plane
  for meshed calls is istiod, not kube-proxy.
- **Errors can come from three places.** "Connection reset" in the application's log might have been
  generated by the local Envoy (it gave up on connection 2), by the remote Envoy (it refused
  connection 2, or connection 3 failed), or by the remote application. Envoy's response flags,
  later in this doc, tell you which.
- **The application never sees TLS.** If you capture packets on the destination pod's `eth0`, you
  see encrypted traffic on port 8080. If you capture on `lo`, you see the plaintext connection 3.

---

## istiod and xDS: how the proxies learn what to do

Envoy does not read Kubernetes objects. It is programmed over a set of streaming gRPC APIs known
together as **xDS** ("x Discovery Service", where x is one of several letters). **istiod** is the
server side: it watches the Kubernetes API (and, in Copperline's mesh, three other clusters' APIs
— doc 10), computes configuration for each proxy, and streams it. Each proxy holds one long-lived
connection to istiod on port **15012**.

The configuration comes in five kinds, and each corresponds to a question you will ask while
debugging:

| xDS type | Full name | What it tells Envoy | Debugging question it answers |
|---|---|---|---|
| LDS | Listener Discovery | which ports and addresses to accept connections on, and what to do with each | "does the sidecar even recognise this destination?" |
| RDS | Route Discovery | for HTTP, which route matches which host and path, with timeouts and retries | "which rule did this request match?" |
| CDS | Cluster Discovery | the upstream services ("clusters" in Envoy's vocabulary), with their TLS settings and outlier detection | "how does Envoy connect to this service?" |
| EDS | Endpoint Discovery | the endpoints (addresses and weights) of each cluster, with health and locality | "which pods does Envoy think exist?" |
| SDS | Secret Discovery | certificates and keys | "which certificate is this proxy presenting, and when does it expire?" |

⚠️ An Envoy "cluster" is an upstream service, not a Kubernetes cluster. This primer says
"Envoy cluster" whenever it means the former.

The command that shows each one, for a given pod, is `istioctl proxy-config`:

```bash
istioctl --context use1-prod-a proxy-config listeners checkout-svc-7c9f6d-2xq8n.checkout --port 8080
istioctl --context use1-prod-a proxy-config routes    checkout-svc-7c9f6d-2xq8n.checkout --name 8080
istioctl --context use1-prod-a proxy-config clusters  checkout-svc-7c9f6d-2xq8n.checkout --fqdn inventory-svc.inventory.svc.cluster.local
istioctl --context use1-prod-a proxy-config endpoints checkout-svc-7c9f6d-2xq8n.checkout --cluster "outbound|8080||inventory-svc.inventory.svc.cluster.local"
istioctl --context use1-prod-a proxy-config secret    checkout-svc-7c9f6d-2xq8n.checkout
```

And the command that answers "is every proxy up to date?" is `istioctl proxy-status`. For each
proxy, it shows whether the last configuration istiod sent of each type was acknowledged:

```bash
istioctl --context use1-prod-a proxy-status | grep -v SYNCED | head
```

A healthy mesh prints only the header. A proxy whose row says `STALE` received configuration it has
not acknowledged — usually because Envoy rejected it, or because the proxy is overloaded. A row
saying `NOT SENT` means istiod has nothing for that type, which is normal for some types on some
proxies (a sidecar with no HTTP ports has no routes).

### What changes cause a push

istiod pushes new configuration when anything it watches changes. For Copperline's purposes the
important changes are:

- **Endpoint changes** — a pod becomes ready or stops being ready. These cause an *incremental*
  EDS push: only the changed Envoy cluster's endpoints, only to the proxies that use it.
- **Service, VirtualService, DestinationRule, Sidecar or other mesh configuration changes.** These
  usually cause a *full* push: every proxy that could be affected gets recomputed LDS, RDS and CDS.

istiod waits a short time after a change before pushing, so that a burst of changes (a deployment
rolling 300 pods) becomes a smaller number of pushes. This waiting is called **debouncing**. The
consequence for debugging: there is always a window, typically well under a second and sometimes
several seconds under load, during which some proxies act on the old picture. Doc 04 described the
same kind of window for kube-proxy (`S-03`); the mesh has its own, and they are not synchronised
with each other.

---

## Mutual TLS: what is verified, by whom, and in which mode

In ordinary TLS, only the server presents a certificate. In **mutual TLS**, both sides do, and each
checks the other's. Istio's workload certificates carry the workload's identity in a URI field, in
the **SPIFFE** format (Secure Production Identity Framework For Everyone — a standard for naming
workloads):

```
spiffe://copperline.internal/ns/checkout/sa/checkout-svc
         └── trust domain ──┘   └ namespace ┘  └ service account ┘
```

Two different checks happen in a mesh connection, and they fail differently:

1. **Is the certificate signed by a CA I trust?** Each side checks that the other's certificate
   chains up to a root it holds. In Copperline's mesh that root is the shared offline root (doc 01).
   A failure here is a TLS handshake failure. Across clusters, this is where shared roots matter
   (`T-02`, `X-03`).
2. **Is this the identity I expected?** The *client* checks that the server's identity is one of
   the service accounts that run the destination service — so a misrouted connection to the wrong
   pod fails rather than silently talking to the wrong service. The *server* hands the client's
   identity to **AuthorizationPolicy** rules ("allow `checkout-svc` to call `POST /authorize`"),
   which is how Copperline's `payments-api` accepts calls only from `checkout-svc` and
   `refund-svc`.

### The three modes, and why PERMISSIVE exists

Whether a server-side sidecar *requires* mutual TLS is set by a **PeerAuthentication** resource, at
mesh, namespace or workload level:

| Mode | Server-side sidecar accepts | Used for |
|---|---|---|
| `STRICT` | only mutual TLS | the goal; Copperline's mesh-wide default since 2025 |
| `PERMISSIVE` | both mutual TLS and plaintext, on the same port | migration: lets un-meshed callers keep working while meshed ones switch |
| `DISABLE` | only plaintext | rare exceptions |

On the client side, Istio's **auto mTLS** makes a sidecar use mutual TLS when it knows the
destination has a sidecar, and plaintext otherwise. A **DestinationRule** can override this with an
explicit `tls.mode`.

Copperline migrated by setting `PERMISSIVE` everywhere, watching the
`connection_security_policy` label on the `istio_requests_total` metric until every request to a
namespace showed `mutual_tls`, and then setting that namespace to `STRICT`. That procedure is worth
copying, because the failure it avoids — `M-02` — is quiet: the caller that still speaks plaintext
fails, and nobody else notices.

### Health probes under STRICT

The kubelet runs on the node, has no sidecar and no certificate. Under `STRICT`, it cannot send an
HTTP readiness probe straight to the application's port. Istio solves this by **rewriting probes**
at injection time: the pod's probe is changed to call the sidecar's agent on port 15020, which then
calls the application over localhost. If you look at a meshed pod's spec and see probes pointing at
`:15020/app-health/...`, that is why. ⚠️ A probe you add later by patching the pod spec outside of
injection is not rewritten, and fails under `STRICT`.

---

## How the sidecar decides which protocol a port speaks

Envoy needs to know whether a port carries HTTP/1.1, HTTP/2, gRPC or opaque TCP, because it handles
them completely differently: for HTTP it parses requests, applies routes, retries and per-request
metrics; for TCP it forwards bytes and can do none of those things.

Istio decides, in this order:

1. The Service port's **`appProtocol`** field (`http`, `http2`, `grpc`, `tcp`, `tls`, and others).
2. Otherwise, the Service port's **name prefix**: a port named `http-api` or `grpc-ledger` is HTTP or
   gRPC; `tcp-postgres` is TCP.
3. Otherwise, **automatic detection** ("protocol sniffing"): the client-side sidecar looks at the
   first bytes the client sends to decide whether they are HTTP.

The third option is where things go wrong. Sniffing waits for the *client* to speak first. Some
protocols — MySQL, PostgreSQL's server greeting in some configurations, SMTP, many message brokers'
handshakes — are **server-first**: the client connects and waits for the server to send a greeting.
The client sends nothing; the sidecar waits for bytes to sniff; nothing happens until a timeout.
Depending on the Istio version and settings, the connection either hangs or falls back to TCP after
a delay. That is `M-07`.

Copperline's rule, enforced by a policy check in CI: **every Service port declares `appProtocol`**.
It costs one line per port and removes an entire class of incident.

---

## Reading Envoy's response flags

When a request fails in the mesh, the most useful single piece of information is the **response
flag** in the sidecar's access log (and in the `response_flags` label of the
`istio_requests_total` metric). It is a short code recording *why* Envoy produced or passed on
that response. Learn these, because they turn "503" into a specific hop.

| Flag | Meaning | Which hop failed | Look next at |
|---|---|---|---|
| `UH` | no healthy upstream: the Envoy cluster has no endpoints that Envoy considers healthy | the control plane (EDS is empty) or outlier detection ejected everything | `proxy-config endpoints`; the Service's EndpointSlice (doc 04, `S-01`); `M-08` |
| `NR` | no route: nothing in the listener or route configuration matched | the client sidecar's configuration | the VirtualService host, a Sidecar resource that hides the destination (`M-05`), or the destination not yet known to istiod (doc 10) |
| `UF` | upstream connection failure: Envoy could not open connection 2 | the network between the sidecars, or the destination's sidecar refusing | the `response_code_details` field; TLS errors (`M-02`, `M-09`); NetworkPolicy (doc 07); cross-cluster path (doc 11) |
| `URX` | the request was retried and the retry limit (or connect-attempt limit) was reached | the destination, repeatedly | the underlying failure on each attempt — `URX` hides it; look at the destination's own logs |
| `UC` | upstream connection termination: the destination closed the connection mid-request | the destination sidecar or application | idle timeouts (doc 06, `N-01`), the destination restarting (`M-01`) |
| `UT` | upstream request timeout: the route's timeout expired | the destination is slow, or the timeout is too short | the destination's latency; the route's `timeout` |
| `DC` | downstream connection termination: the *caller* went away before the response | the client gave up first | the caller's own timeout, which is shorter than the mesh's |
| `UO` | upstream overflow: a circuit-breaker limit (connection pool or pending requests) was hit | the client sidecar protecting itself | DestinationRule `connectionPool` settings, and the load that filled them |
| `LR` | local reset: this Envoy reset the connection itself | usually during shutdown or configuration change | `M-01`, drain settings |

Two habits make the flags useful:

- **Always read both sides.** A request has a log line in the caller's sidecar (`outbound`) and one
  in the destination's sidecar (`inbound`). If the caller logs `UF` and the destination logs
  nothing, connection 2 never reached the destination's sidecar: look at the network, NetworkPolicy
  and the cross-cluster path. If the destination logs the request with a 200 and the caller logs
  `UC`, something between them closed the connection after the response started.
- **Read `response_code_details` as well.** It spells out the reason in words, for example
  `upstream_reset_before_response_started{connection_failure,TLS_error:...CERTIFICATE_VERIFY_FAILED}`.
  That one field often contains the whole diagnosis of `X-03`.

`M-04` is the scenario about misreading these flags — most commonly treating every `503` as "the
destination is down" when the flag says `NR` or `UO`, which are both problems on the caller's side.

---

## Timeouts, retries and outlier detection

### The defaults are not what most people assume

Istio's defaults for HTTP routes, as of 1.28:

- **No request timeout.** A route has no timeout unless a VirtualService sets one. A request to a
  hung destination waits until the *caller's* own timeout fires (and the caller's sidecar then logs
  `DC`).
- **Two retries** (three attempts in total) on connection failures, refused streams, gRPC
  `unavailable` and `cancelled`, and HTTP 503 responses.
- **No outlier detection** unless a DestinationRule configures it. Without it, Envoy keeps sending a
  share of traffic to an endpoint that fails every request, until EDS removes the endpoint — which
  happens only when the pod fails its readiness probe.

Copperline's mesh-wide DestinationRule defaults, applied in every cluster, are:

```yaml
trafficPolicy:
  outlierDetection:
    consecutive5xxErrors: 5        # eject a host after 5 errors in a row
    interval: 10s                  # how often ejection is evaluated
    baseEjectionTime: 30s          # (introduced here) first ejection lasts 30 s, longer on repeats
    maxEjectionPercent: 50         # (introduced here) never eject more than half the hosts
```

The first two values are from doc 01; the last two are introduced here and used again in doc 12.
Note that Envoy counts *locally originated* failures — connection refused, connection timeout — as
5xx errors for this purpose unless configured otherwise, so a destination that cannot be reached at
all is ejected just like one that returns 500.

### Retries multiply at every layer

Retries are added in many places, by many teams, and they compound. Follow one Copperline checkout
authorization through four retrying layers:

1. The **ingress gateway**'s route for `/v1/checkout` retries twice: 3 attempts to `checkout-svc`.
2. `checkout-svc`'s **payment client library** makes up to 3 attempts at `payments-api`.
3. `checkout-svc`'s **sidecar** applies the mesh default: 3 attempts per call it is given.
4. `payments-api`'s **sidecar**, calling `card-vault`, applies the default: 3 attempts.

If `card-vault` starts returning 503 to everything, one customer request becomes:

```
Attempts at checkout-svc:          3                                      (gateway)
Attempts at payments-api:          3 × 3 × 3                    = 27       (gateway × client × sidecar)
Attempts at card-vault:            27 × 3                       = 81
```

US peak is 36 orders per second, each with one authorization at checkout:

```
card-vault calls, normal:          36 /s
card-vault calls, all failing:     36 × 81                      = 2,916 /s   — 81 times the normal load
```

A service that was failing because it was overloaded now receives 81 times its normal load from
retries alone. This is `M-03`, and doc 12 (`R-05`) shows the same multiplication across clusters,
where each extra attempt also crosses an east-west gateway.

The rule Copperline adopted: **retries happen at exactly one layer per call** — the layer closest to
the failure that knows whether the operation is safe to repeat. For calls into `use1-pci`, that is
the application's payment client (which uses idempotency keys); the mesh's retries are set to zero
on those routes.

### Outlier detection and the panic threshold

Outlier detection removes bad hosts. Its counterweight is Envoy's **panic threshold**: if fewer
than **50%** of an Envoy cluster's hosts are healthy, Envoy assumes its health information is wrong
and spreads traffic across *all* hosts, healthy or not. The reasoning is sound — if half your fleet
looks bad at once, the cause is more likely a bad health signal than half the hosts dying — but it
surprises people in two ways that make up `M-08`:

- If more than half of a service's pods really are broken, Envoy stops avoiding them, and the error
  rate jumps from "the share sent to broken pods while ejection catches up" to "half of all
  requests".
- `maxEjectionPercent` caps how many hosts outlier detection will eject. With Copperline's 50%, a
  service with 4 pods of which 3 are failing can have at most 2 ejected; the third failing pod keeps
  receiving traffic.

Doc 12 shows how outlier detection is also the *trigger* for locality failover between clusters, so
a DestinationRule without it means failover never happens (`R-01`).

---

## What a sidecar costs, and how to make it cheaper

### Every sidecar holds the configuration for every service it might call

By default, istiod sends every sidecar the listeners, Envoy clusters and endpoints for **every
service in the mesh**, because it cannot know which ones the application will call. In a single
small cluster that is harmless. In Copperline's four-cluster mesh it is not.

Count what an unscoped sidecar receives (introduced here: `use1-pci` has **36** Services):

```
Services:    268 (use1-prod-a) + 268 (use1-prod-b) + 268 (euw1-prod-a) + 36 (use1-pci)
             — but the three general clusters run the same services in the same namespaces,
               so the mesh merges them by name (doc 10):  268 + 36       = 304 distinct services
Endpoints:   9,000 + 9,000 + 6,000 + 850                                 = 24,850
```

Envoy's memory grows with both. Copperline measured, on a typical `checkout-svc` sidecar
(introduced here):

```
Sidecar memory, unscoped (every service in the mesh):     ≈ 210 MB
Sidecar memory, scoped to the ~12 services it calls:      ≈  45 MB
Saved per sidecar:                                         210 − 45 = 165 MB
```

Across one US cluster's 9,600 sidecars:

```
Memory saved:        9,600 × 165 MB                           = 1,584,000 MB
In GiB:              1,584,000 MB ÷ 1,073.7 MB per GiB         ≈ 1,475 GiB
In m6i.4xlarge nodes (64 GiB each):   1,475 ÷ 64               ≈ 23 nodes
Share of the cluster:                 23 ÷ 150                 ≈ 15%
```

Before scoping, about fifteen percent of each US cluster's memory went to proxies holding
configuration for services they never called. Memory is only part of it: every endpoint change
anywhere in the mesh had to be pushed to all 26,500 proxies (9,600 + 9,600 + 6,400 + 900), and each
push cost CPU on istiod and on every sidecar. Doc 10 (`G-05`) shows what that does during a large
deployment.

### The Sidecar resource

The fix is the **Sidecar** resource, which tells istiod which services a workload's proxy needs. A
namespace-wide default that allows only the namespace itself, the mesh's system namespace and an
explicit list:

```yaml
apiVersion: networking.istio.io/v1
kind: Sidecar
metadata:
  name: default
  namespace: checkout
spec:
  egress:
  - hosts:
    - "./*"                                   # services in this namespace
    - "istio-system/*"
    - "inventory/inventory-svc.inventory.svc.cluster.local"
    - "pricing/*"
    - "promotions/*"
    - "payments/payments-api.payments.svc.cluster.local"
```

⚠️ The cost of scoping is that the list is now a dependency declaration that must be maintained.
When `checkout-svc` adds a call to `loyalty-svc` and nobody adds it to the Sidecar resource, the
call fails with `NR` — no route — because the sidecar does not know `loyalty-svc` exists (or, with
the outbound traffic policy `ALLOW_ANY`, it passes through as plain TCP with no mTLS and no metrics,
which is worse because nothing fails). Copperline generates each namespace's Sidecar resource from
its service catalogue, where dependencies are already declared, so the list cannot drift silently.
This is part of `M-05`.

A second lever works at the control-plane level: **discovery selectors** (`discoverySelectors` in the
mesh configuration) tell istiod to ignore namespaces entirely — useful for namespaces that run batch
jobs with no sidecars.

---

## Starting and stopping in the right order

A pod with a sidecar has two processes that each assume the other is running. At startup, if the
application starts first and makes a call before Envoy is ready, the outbound redirect sends the
call to port 15001, where nothing is listening yet: connection refused. At shutdown, if Envoy exits
first while the application is still finishing requests, the application's outbound calls fail the
same way, and inbound requests still arriving are refused.

Kubernetes did not originally have a way to say "start this container first and stop it last".
Two mechanisms now exist:

- **Native sidecars.** Since Kubernetes 1.33 the `SidecarContainers` feature is generally available:
  an init container with `restartPolicy: Always` starts before the main containers, keeps running
  alongside them, and is stopped *after* them at termination. Istio can inject `istio-proxy` this
  way. Copperline turned this on in all four clusters in 2026 (check your Istio version's default
  and the `ENABLE_NATIVE_SIDECARS` setting before assuming it is on).
- **`holdApplicationUntilProxyStarts`**, the older Istio option, which makes the application
  container wait until Envoy reports ready. It fixes startup only, not shutdown.

Shutdown has a second half that native sidecars do not fix by themselves: **draining**. When a pod
is terminating, its endpoint is removed from EndpointSlices, but every other cluster's istiod and
every caller's sidecar learn about the removal at slightly different times (the window described
earlier). Callers keep sending new requests for a short while. The destination's Envoy must keep
accepting them during that window. Istio's `terminationDrainDuration` (how long Envoy keeps serving
after shutdown begins) and the application's own `preStop` delay together must be longer than that
window. Doc 06 (`N-02`) derives the same rule for the ALB; for meshed calls the window to cover is
istiod's push time to every caller, including callers in other clusters — which is why cross-cluster
callers see these errors more often. `M-01` is this scenario.

---

## Certificates: issued, renewed and expired

Each sidecar's agent (`pilot-agent`, which runs inside the `istio-proxy` container) generates a
private key, sends a certificate signing request to istiod, and receives a certificate signed by
the cluster's intermediate CA. In Copperline's mesh:

- Workload certificates last **24 hours** (doc 01).
- The agent renews when half the lifetime has passed — after **12 hours** — and pushes the new
  certificate to Envoy over SDS without dropping connections.

This gives a precise answer to a question every staff engineer should be able to answer: **how long
can istiod be down before mutual TLS starts failing?**

```
Certificate lifetime:                          24 h
Renewal attempted at:                          50% of lifetime  = 12 h
Remaining life of any certificate, if renewals were working,
  at the moment istiod stops:                  between 12 h and 24 h
First certificates expire:                     12 h after istiod stops
```

So the mesh tolerates about twelve hours of total istiod outage before connections start failing
with certificate errors — far longer than most people guess. But two other things break
immediately, and they are the more common incident (`M-06`):

- **New pods cannot start properly.** A new pod's sidecar needs its first certificate and its first
  configuration from istiod. Without them, the pod never becomes ready. During an autoscaling event
  or a failover — exactly when you need new pods — this is an outage.
- **Pods cannot be created at all in injected namespaces**, if istiod's injection webhook is
  configured to fail closed and istiod is unreachable.

Expiry happens for real when renewal fails *quietly* for one workload or one cluster for longer
than twelve hours — the agent cannot reach istiod, or istiod's intermediate CA has itself expired or
been replaced. That is `M-09`. The cross-cluster version, where one cluster's intermediate is
rotated and other clusters reject the result, is `X-03` in doc 11.

To see a proxy's certificate and its expiry:

```bash
istioctl --context use1-pci proxy-config secret payments-api-5b8d9-k7rtw.payments -o json \
  | jq -r '.dynamicActiveSecrets[0].secret.tlsCertificate.certificateChain.inlineBytes' \
  | base64 -d | openssl x509 -noout -subject -issuer -enddate -ext subjectAltName
```

---

## Ambient mode: when it is the better choice

Istio's **ambient mode** removes the sidecar. A per-node proxy called **ztunnel** captures each
pod's traffic and provides mutual TLS and identity at layer 4, tunnelling between nodes over a
protocol called HBONE on port 15008. Layer-7 features — HTTP routing, retries, per-request
authorization — are provided by optional **waypoint proxies**, deployed per namespace or per
service, only where you need them.

What that buys, against Copperline's numbers:

- **No per-pod proxy memory.** The 45 MB per pod that even scoped sidecars cost becomes one ztunnel
  per node — 150 instead of 9,600 per US cluster.
- **No startup or shutdown ordering problem** (`M-01` mostly disappears), because the proxy is not in
  the pod.
- **No pod restart to upgrade the data plane.**

What it costs:

- **Layer-7 behaviour moves to a different place.** Retries, routing and per-request metrics happen
  at the waypoint, not next to the caller. Debugging changes accordingly: the response flags are in
  the waypoint's logs.
- **A shared per-node proxy is a shared failure domain.** One ztunnel misbehaving affects every pod
  on its node.
- **Maturity for Copperline's shape.** Ambient mode has been generally available for single clusters
  since Istio 1.24; multi-cluster, multi-network ambient deployments were still maturing in the 1.27
  and 1.28 releases. Copperline stayed on sidecars for that reason. Check the current status before
  you decide.

**Choose ambient** for new single-cluster meshes whose main goal is encryption and identity, and
where most services do not need layer-7 policy. **Stay on sidecars** where you need per-caller
layer-7 behaviour everywhere, or where your multi-cluster topology is not yet supported in ambient
mode.

---

## The mesh failure catalogue

### M-01 · Sidecar startup and shutdown ordering breaks calls

**What you see.** A burst of connection errors from a pod during its first second or two of life,
or during its last few seconds — often visible as errors that correlate with every deploy and every
scale-down, and with nothing else. Application logs show `connection refused` to dependencies at
startup; callers show `UC` or `UF` toward pods that are terminating.

**Mechanism.** At startup, the application's first outbound connection is redirected to port 15001
before Envoy is listening. At shutdown, Envoy exits (or stops accepting) while the application is
still working or while callers — including callers in other clusters, whose istiod learns about the
removal later — are still sending requests. Without native sidecars, Kubernetes sends `SIGTERM` to
all containers at the same moment.

**Confirm it.** Compare error timestamps with pod start and termination times:

```bash
kubectl --context use1-prod-b -n checkout get events --field-selector involvedObject.name=checkout-svc-7c9f6d-8kq2m
kubectl --context use1-prod-b -n checkout logs checkout-svc-7c9f6d-8kq2m -c istio-proxy | head -30
```

Check whether `istio-proxy` is injected as a native sidecar (it appears under `initContainers` with
`restartPolicy: Always`) and what `terminationDrainDuration` is set to.

**Recover.** Errors at deploy time stop when the deploy ends; the recovery is to slow or pause the
rollout if the error rate matters.

**Prevent.** Use native sidecars. Set a `preStop` delay on the application and a drain duration on
Envoy that together exceed the time for every caller's sidecar, in every cluster, to stop using the
endpoint. Make clients retry connection failures once, at one layer.

### M-02 · mTLS mode mismatch between client and server

**What you see.** One caller — usually a pod without a sidecar (a CronJob, a pod in a namespace
without injection, a hostNetwork agent) — fails to reach a service that every other caller reaches
fine. Errors look like `connection reset by peer` immediately after connecting, or an HTTP client
receiving TLS bytes it cannot parse.

**Mechanism.** The server's PeerAuthentication is `STRICT`, so its sidecar accepts only mutual TLS.
The client has no sidecar, or has one whose DestinationRule disables TLS for this destination, so it
sends plaintext. The server's sidecar rejects the handshake. The reverse also happens: a
DestinationRule forcing `ISTIO_MUTUAL` toward a destination that has no sidecar sends TLS to an
application that expects plaintext.

**Confirm it.** Check the effective policy for the destination and the client's TLS setting:

```bash
istioctl --context euw1-prod-a x describe pod payments-reconcile-29384710-q8z2k -n finance
istioctl --context euw1-prod-a proxy-config clusters checkout-svc-6f8c7-rr2x9.checkout \
  --fqdn ledger-svc.payments.svc.cluster.local -o json | jq '.[0].transportSocketMatches'
```

The destination sidecar's log shows the rejected connection with a TLS-related
`response_code_details`, or nothing at all if the handshake failed before HTTP parsing.

**Recover.** Set the destination's workload-level PeerAuthentication to `PERMISSIVE` temporarily,
or give the caller a sidecar. Do not switch the whole namespace or mesh to `PERMISSIVE`.

**Prevent.** Migrate with `PERMISSIVE` and the `connection_security_policy` metric label, as
described above, and move to `STRICT` only when no plaintext requests remain. Treat "workload
without a sidecar calls a meshed service" as something CI flags.

### M-03 · Retries at every layer multiply load

**What you see.** A dependency that was degraded becomes completely unavailable, with a request rate
many times normal. Callers see `URX`. Upstream services' latency rises as their attempts queue.

**Mechanism.** Each layer — gateway route, application client, client sidecar, intermediate
sidecars — retries independently. Attempts multiply: three layers of three attempts make 27; four
make 81. Copperline's `card-vault` would receive 2,916 calls per second instead of 36 if every layer
kept its defaults.

**Confirm it.** Compare the destination's inbound request rate with its callers' outbound rate, and
look at the retry counters:

```bash
# PromQL: retries issued by sidecars toward card-vault, per second
sum(rate(envoy_cluster_upstream_rq_retry{cluster_name=~"outbound.*card-vault.*"}[1m]))
```

Count the layers by reading each route's retry policy (`proxy-config routes`) and each service's
client configuration.

**Recover.** Set the mesh retries on the affected routes to zero with a VirtualService change, which
takes effect in seconds. Shed load at the edge if the dependency cannot recover under the remaining
load.

**Prevent.** Retry at one layer only, with a retry budget (a cap on retries as a fraction of
requests) rather than a fixed count, and with per-try timeouts. Doc 12 (`R-05`) covers the
cross-cluster case.

### M-04 · Envoy response flags misread

**What you see.** An incident channel full of "service X is returning 503s", and the team that owns
service X finding nothing wrong with it.

**Mechanism.** The `503` was produced by the *caller's* sidecar, not by service X. `NR` means the
caller's sidecar had no route (often a Sidecar resource or a missing service definition). `UO`
means the caller's own circuit breaker overflowed. `UH` means the caller's sidecar believes no
endpoint is healthy. None of those requests reached service X.

**Confirm it.** Find the flag and which side logged it:

```bash
kubectl --context use1-prod-a -n checkout logs deploy/checkout-svc -c istio-proxy --since=5m \
  | grep '" 503 ' | awk '{print $6, $7}' | sort | uniq -c | sort -rn | head
```

(The positions of the flag and details fields depend on the access log format; Copperline's format
puts them sixth and seventh.) Then check whether service X's inbound sidecar logged the same
requests.

**Recover.** Route the investigation to the hop the flag names: configuration (`NR`), endpoints
(`UH`), capacity limits (`UO`), connectivity (`UF`), or the destination (`UC`, `UT`).

**Prevent.** Put the response flag and the reporting side on every error dashboard and alert. Doc 15
shows Copperline's mesh error panel, which splits 5xx by flag first and by service second.

### M-05 · Sidecars carry the whole mesh's configuration

**What you see.** Two forms. *Without scoping:* sidecar memory of hundreds of megabytes, high istiod
CPU, slow configuration pushes, and nodes running out of memory sooner than application requests
predict. *With scoping that has drifted:* a new call to a new dependency fails with `NR`, or
succeeds as plain TCP passthrough with no mTLS and no metrics.

**Mechanism.** By default every sidecar receives every service in the mesh — 304 services and 24,850
endpoints in Copperline's — and every change to any of them. Scoping with a Sidecar resource fixes
this but turns the egress list into a dependency declaration that must stay current.

**Confirm it.** Count the Envoy clusters a sidecar holds, and its memory:

```bash
istioctl --context use1-prod-a proxy-config clusters checkout-svc-7c9f6d-2xq8n.checkout | wc -l
kubectl --context use1-prod-a -n checkout top pod checkout-svc-7c9f6d-2xq8n --containers
```

For a suspected drift, check whether the failing destination appears in the caller's cluster list.

**Recover.** Add the missing host to the Sidecar resource; the change takes effect at the next push,
within seconds.

**Prevent.** Generate Sidecar resources from a dependency catalogue, set the mesh's outbound traffic
policy to `REGISTRY_ONLY` so undeclared calls fail loudly instead of passing through, and alert on
sidecar memory per pod.

### M-06 · istiod is unavailable: stale configuration and no new certificates

**What you see.** Existing traffic keeps flowing. New pods stay `0/2 Ready` with the sidecar waiting
for configuration; pod creation in injected namespaces fails with a webhook error; configuration
changes have no effect. During a scale-out or failover, capacity stops growing.

**Mechanism.** Running proxies keep their last configuration and their current certificates. New
proxies need a first configuration and a first certificate, and the injection webhook needs istiod
to answer. Certificates start expiring about 12 hours after istiod stops (24-hour lifetime, renewal
at half-life).

**Confirm it.**

```bash
kubectl --context use1-prod-b -n istio-system get pods -l app=istiod -o wide
istioctl --context use1-prod-b proxy-status | awk 'NR>1 && $2 !~ /SYNCED/' | head
kubectl --context use1-prod-b -n checkout get events --field-selector reason=FailedCreate | tail
```

**Recover.** Restore istiod first; it is the dependency for everything else. Do not restart
application pods while istiod is down — a restarted pod cannot get a certificate, so a restart turns
a working pod into a broken one.

**Prevent.** Run istiod with replicas spread over zones, a PodDisruptionBudget, and capacity for a
full reconnect of every proxy at once (after an istiod rollout, all 9,600 proxies reconnect). Alert
on certificate age approaching renewal failure, not only on expiry.

### M-07 · Protocol detection is wrong for a port

**What you see.** Connections to a database or message broker through the mesh hang for several
seconds before succeeding or failing; or HTTP traffic to a port shows no per-request metrics,
no retries and no routing because the mesh treats it as TCP.

**Mechanism.** The Service port has neither `appProtocol` nor a recognised name prefix, so the
sidecar sniffs. For a server-first protocol, the client sends nothing and the sidecar waits. For
HTTP on a port named `tcp-...`, the sidecar never parses HTTP.

**Confirm it.** Read the Service's port declaration and the listener's filter chain:

```bash
kubectl --context use1-pci -n payments get svc ledger-db -o jsonpath='{.spec.ports}'
istioctl --context use1-pci proxy-config listeners ledger-svc-6b7d4-2jdxk.payments --port 5432 -o json \
  | jq '.[].filterChains[].filters[].name'
```

**Recover.** Add `appProtocol: tcp` (or the correct protocol) to the Service port; it takes effect at
the next push.

**Prevent.** Require `appProtocol` on every Service port in CI.

### M-08 · Outlier detection ejects too much, or panic mode sends traffic to bad hosts

**What you see.** Either a healthy service whose pods are being ejected one after another (errors
caused by a shared dependency, not by the pods), so capacity shrinks; or a service where more than
half the pods are broken and the error rate suddenly jumps to about half of all requests.

**Mechanism.** Outlier detection judges hosts by the errors they return, including errors that are
not their fault. `maxEjectionPercent` caps how many hosts are ejected, so some bad hosts stay in.
Below 50% healthy hosts, Envoy's panic threshold makes it ignore health entirely.

**Confirm it.**

```bash
kubectl --context use1-prod-a -n checkout exec deploy/checkout-svc -c istio-proxy -- \
  pilot-agent request GET clusters | grep 'inventory-svc' | grep -E 'health_flags|outlier'
```

Also check `envoy_cluster_outlier_detection_ejections_active` and
`envoy_cluster_lb_healthy_panic` for the Envoy cluster.

**Recover.** If ejections are caused by a shared dependency, fix the dependency; ejecting pods does
not help. If panic mode is spreading traffic onto broken pods, remove those pods from the Service
(delete them or fail their readiness) so EDS stops sending them.

**Prevent.** Tune `consecutive5xxErrors` and `maxEjectionPercent` per service size: a 4-pod service
and a 300-pod service need different settings. Alert on panic mode, because it means health
information is no longer being used.

### M-09 · A workload certificate expires or fails to rotate

**What you see.** Calls from or to one workload (or every workload in one cluster) start failing
with `UF` and a `response_code_details` mentioning `CERTIFICATE_VERIFY_FAILED` or
`certificate expired`, often 12 to 24 hours after some change nobody linked to it.

**Mechanism.** The sidecar agent could not renew: it could not reach istiod, istiod could not sign
(its intermediate CA expired or its key material was replaced), or the pod's clock is wrong (see
`X-08`). The old certificate ran out.

**Confirm it.** Read the certificate's dates and issuer (command in the certificates section above),
and the agent's log:

```bash
kubectl --context use1-pci -n payments logs payments-api-5b8d9-k7rtw -c istio-proxy | grep -iE 'cert|sds|csr' | tail
```

**Recover.** Fix the cause of the failed renewal, then restart affected pods so they request new
certificates (restarting before the cause is fixed does nothing).

**Prevent.** Alert when any workload certificate has less than, say, 6 hours left — which is 6 hours
past its renewal point — and when the intermediate CA has less than 30 days left. Doc 11 covers
intermediate and root rotation across clusters.

---

## What to take away

1. **A sidecar turns one connection into three**, using two iptables redirects (outbound to 15001,
   inbound to 15006) and one exception (user 1337). Meshed traffic mostly bypasses kube-proxy, so
   for meshed calls istiod, not kube-proxy, is the control plane that matters.
2. **Read xDS by type.** Listeners and routes answer "does the sidecar recognise this?", clusters
   answer "how does it connect?", endpoints answer "which pods does it think exist?", secrets answer
   "which certificate, until when?". `istioctl proxy-config` shows each, and `proxy-status` shows
   which proxies are behind.
3. **Mutual TLS checks two things**: the chain of trust and the expected identity. Migrate with
   `PERMISSIVE` and the security-policy metric, then move to `STRICT`.
4. **Declare every port's protocol.** Sniffing fails on server-first protocols.
5. **Response flags turn 503 into a hop.** `NR`, `UO` and `UH` are usually the caller's problem;
   `UF` is the path or the handshake; `UC` and `UT` are the destination. Always read both sides'
   logs.
6. **Retries multiply.** Four layers of three attempts turn 36 calls per second into 2,916. Retry at
   one layer only.
7. **Unscoped sidecars are expensive in a multi-cluster mesh.** Copperline's scoping saved 165 MB per
   sidecar — about 23 nodes, 15% of a US cluster — at the cost of maintaining dependency lists.
8. **istiod outage tolerance is about 12 hours for existing traffic and zero for new pods.** The
   second is the one that hurts during a failover.

Next: [09-why-multiple-clusters-and-the-topologies.md](09-why-multiple-clusters-and-the-topologies.md),
which steps outside a single cluster and asks why you would run several, and what each way of
connecting them gives up.
