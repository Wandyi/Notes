# Ingress, the Gateway API, and North-South Traffic

**North-south traffic** is traffic that crosses the edge of your system: a customer's phone calling
`api.copperline.example`, a store tablet posting a stock count, a courier's app polling for the next
delivery. It is the traffic your customers see, and the traffic whose errors appear on your status
page. It is also the traffic with the longest chain of components you do not fully control: a DNS
service, a cloud load balancer that scales on its own schedule, and a controller that translates
Kubernetes objects into cloud API calls — before the request even reaches a pod.

This doc follows one request from a customer's app to `checkout-svc`, names every component on the
way and what it decides, and then explains the four things that go wrong at this edge far more often
than anything else: **the load balancer and the pods disagree about which pods exist** (during
deploys and scale-in), **the load balancer and the backend disagree about how long an idle
connection lives**, **the health check tests something different from what readiness tests**, and
**the edge is sized for normal traffic and meets failover traffic**. The failure catalogue at the
end, `N-01` to `N-08`, is the detailed version.

The material on load balancers themselves — algorithms, connection handling, ALB and NLB internals —
lives in [`../../LoadBalancing`](../../LoadBalancing/README.md) and
[`../../AWSLoadBalancingAutoscaling`](../../AWSLoadBalancingAutoscaling/README.md). This doc covers
the part those collections do not: what happens where the cloud load balancer meets Kubernetes.

---

## One request from the internet to a pod

A customer in Newark taps "Place order". Here is the path at Copperline, with the component that
owns each step:

```mermaid
flowchart LR
    APP["Customer app"] -->|"1. resolve\napi.copperline.example"| R53["Route 53\nweighted 50/50"]
    APP -->|"2. TLS to ALB node"| ALB["use1-prod-a ALB\nterminates TLS"]
    ALB -->|"3. new TLS connection\nto a pod IP"| GW["istio-ingressgateway pod\none of 24"]
    GW -->|"4. mTLS via mesh"| SC["checkout-svc sidecar"]
    SC -->|"5. localhost"| CK["checkout-svc"]
```

1. **Route 53** answers `api.copperline.example` with the addresses of one of the two US clusters'
   Application Load Balancers, weighted 50/50 (doc 01).
2. The app opens a TLS connection to one **ALB node**. The ALB **terminates** TLS — decrypts the
   request — using a certificate from AWS Certificate Manager, then reads the HTTP request.
3. The ALB picks a **target** from its target group. Copperline uses **IP targets**: the targets are
   the 24 `istio-ingressgateway` pods' own addresses in the `100.64` range, not nodes. The ALB opens
   (or reuses) a separate connection to that pod, encrypted again with TLS because Copperline's
   security policy requires encryption on every hop inside the VPC.
4. The **Istio ingress gateway** — an Envoy proxy running as its own Deployment — matches the request's
   host and path against its routes, picks a `checkout-svc` endpoint, and sends the request over the
   mesh with mutual TLS.
5. The destination pod's **sidecar** decrypts it and passes it to `checkout-svc` on `localhost`.

Notice that there are **three separate connections** on this path: app to ALB, ALB to gateway,
gateway to sidecar (plus a fourth on `localhost`). Each has its own timeouts, its own keep-alive
behaviour and its own idea of which peers exist. Most of the failures in this doc happen where two of
those connections, or the components that manage them, disagree.

### Per-pod load on the gateways

Each US cluster's front door receives 13,500 requests per second at peak (doc 01), spread over 24
gateway pods:

```
Requests per gateway pod, US peak:   13,500 ÷ 24                       = 562.5 per second
Requests per gateway pod, EU peak:    9,000 ÷ 16                       = 562.5 per second
```

The EU cluster was sized to the same per-pod load. Copperline load-tested a gateway pod (2 vCPU
requested) and found it reaches 100% CPU at about **1,125 requests per second** (introduced here) —
exactly twice the peak load. That ratio is not an accident; doc 01's failover derivation explains why
it was chosen, and `N-08` explains why it is not enough.

---

## Three ways to describe the edge: Service, Ingress, Gateway API

Kubernetes has three different objects that can create a north-south entry point. You will meet all
three, often in the same cluster, so it is worth knowing what each one is for.

### A Service of type LoadBalancer

The oldest and simplest. You create a Service with `type: LoadBalancer`, and a controller creates a
cloud load balancer that forwards to it. On AWS, with the **AWS Load Balancer Controller** (the
controller that turns Kubernetes objects into ALBs and NLBs; "LBC" below), this creates a **Network
Load Balancer** — a layer-4 load balancer that forwards TCP connections without reading HTTP.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: istio-eastwestgateway
  namespace: istio-system
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-type: external
    service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
    service.beta.kubernetes.io/aws-load-balancer-scheme: internal
spec:
  type: LoadBalancer
  selector:
    istio: eastwestgateway
  ports:
    - name: tls
      port: 15443
      targetPort: 15443
```

Copperline uses exactly this for its **east-west** gateways' internal NLBs (doc 11). It knows nothing
about HTTP: no hosts, no paths, no headers.

### An Ingress

An **Ingress** is an HTTP-level object: "requests for this host and path go to this Service". It
needs an **ingress controller** to implement it, chosen with `ingressClassName`. The LBC implements
`ingressClassName: alb` by creating an ALB, listeners, rules and target groups.

Copperline uses one Ingress per general cluster, and only to create the ALB and point all traffic at
the Istio gateway:

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: public-edge
  namespace: istio-ingress
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/backend-protocol: HTTPS
    alb.ingress.kubernetes.io/healthcheck-port: "15021"
    alb.ingress.kubernetes.io/healthcheck-path: /healthz/ready
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "10"
    alb.ingress.kubernetes.io/healthy-threshold-count: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "2"
    alb.ingress.kubernetes.io/target-group-attributes: deregistration_delay.timeout_seconds=30
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: istio-ingressgateway
                port:
                  number: 443
```

Read the annotations: they are where nearly all of this doc's failures are configured. The Ingress
object itself has no standard fields for health checks, timeouts or TLS details, so every controller
invents annotations — which is the main reason the Gateway API exists.

### The Gateway API

The **Gateway API** is the successor to Ingress, a set of objects that are standard across
implementations and split the edge into roles:

- a **GatewayClass** names the implementation (`istio`, or an AWS one);
- a **Gateway** is a listener — an address, a port, a protocol, a certificate — owned by the
  platform team;
- **HTTPRoute** (and `GRPCRoute`, `TLSRoute`, `TCPRoute`) objects attach to a Gateway and say which
  hosts and paths go to which Services. Application teams own these, in their own namespaces.

Copperline uses the Gateway API **inside** the cluster, implemented by Istio, for everything after
the ALB:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: public
  namespace: istio-ingress
spec:
  gatewayClassName: istio
  listeners:
    - name: https
      port: 443
      protocol: HTTPS
      tls:
        certificateRefs:
          - name: gateway-internal-cert
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              copperline.example/edge: "true"
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: checkout
  namespace: checkout
spec:
  parentRefs:
    - name: public
      namespace: istio-ingress
  hostnames: ["api.copperline.example"]
  rules:
    - matches:
        - path: { type: PathPrefix, value: /v1/checkout }
      backendRefs:
        - name: checkout-svc
          port: 8080
```

The split matters for debugging. When a route does not work, the Gateway API reports *why* in the
route's status — whether it was accepted by its parent Gateway, and whether its backend references
resolved — instead of leaving you to read controller logs:

```bash
kubectl --context use1-prod-a -n checkout get httproute checkout \
  -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

`Accepted=False NotAllowedByListeners` means the namespace label is missing; `ResolvedRefs=False
BackendNotFound` means the Service name or port is wrong.

**When to use which.** Use a LoadBalancer Service for TCP or UDP that does not need HTTP routing. Use
the Gateway API for new HTTP routing — it is the direction the ecosystem is moving and it has real
status reporting. Keep Ingress where it already works, or, as Copperline does, where it is simply the
most mature way to ask a specific controller for a specific cloud load balancer.

---

## IP targets versus instance targets

A cloud load balancer can send traffic to a pod in two ways, and the choice changes the path, the
source address and the failure modes.

**Instance targets** (the older default) register **nodes**. The Service gets a **NodePort** — a
port, between 30000 and 32767, that kube-proxy opens on *every* node and forwards to the Service's
pods. The load balancer sends to `node:NodePort`, and kube-proxy on that node forwards to a pod,
which may be on another node. That is two hops of balancing and, usually, a source NAT so that the
reply comes back through the same node.

**IP targets** register **pod addresses** directly. The load balancer sends to `pod-ip:port`, with no
NodePort and no second hop. This requires pod addresses that the load balancer can route to — true
for the AWS VPC CNI, where pod addresses are real VPC addresses (doc 03).

Copperline uses IP targets everywhere. They are simpler to reason about: the load balancer's view of
"which pods exist" is the only one that matters. But that has a consequence. With instance targets,
a pod dying is handled by kube-proxy on the node in about a second. With IP targets, **a pod dying is
handled by the LBC noticing, calling an AWS API, and the ALB's nodes applying the change** — a chain
that takes seconds and that the pod's own shutdown knows nothing about. That chain is `N-02`.

### `externalTrafficPolicy`

For instance targets there is one more setting. A Service's `externalTrafficPolicy` decides what a
node does with traffic arriving on its NodePort:

- **`Cluster`** (default): forward to any ready pod in the cluster, on any node. The node rewrites
  the source address to its own, so the pod sees the node's address, not the client's. Every node is
  a valid target.
- **`Local`**: forward only to pods on *this* node, and keep the client's source address. A node with
  no local pod drops the traffic. Kubernetes then makes the node's health-check port fail on such
  nodes, so that the load balancer stops sending to them.

`Local` exists to preserve the client's address for layer-4 load balancers that cannot add an
`X-Forwarded-For` header. Its cost is that the load balancer must find out, through health checks,
which nodes have pods — and until it does, it sends traffic to nodes that drop it (`N-03`).

---

## How the load balancer learns which pods exist

The ALB does not watch Kubernetes. It has its own list of targets and its own health checks. Two
mechanisms keep that list in step with the pods.

**Registration and deregistration.** The LBC watches the EndpointSlices of `istio-ingressgateway`.
When an endpoint appears and is ready, it calls the AWS API to register the pod's address; when it
disappears, it calls the API to deregister it. The ALB then starts a **deregistration delay** for
that target (Copperline sets 30 seconds; the AWS default is 300): during the delay the ALB sends it
**no new requests** but lets in-flight requests finish.

**Health checks.** Independently, every ALB node probes every target — Copperline's check is HTTPS
`GET /healthz/ready` on port 15021, the Istio gateway's readiness endpoint, every 10 seconds; two
failures mark a target unhealthy and two successes mark it healthy. An unhealthy target receives no
new requests. ⚠️ If **every** target in a target group is unhealthy, the ALB **fails open**: it sends
requests to all of them anyway, on the reasoning that some answer is better than none.

**Pod readiness gates** close the loop in the other direction. With the LBC's readiness gate injected
(a namespace label, `elbv2.k8s.aws/pod-readiness-gate-inject: enabled`), a new gateway pod is not
considered **Ready** by Kubernetes until the ALB reports its target healthy. That stops a rolling
update from deleting old pods faster than the ALB starts sending to new ones — otherwise a rollout
could, for a short time, leave the ALB with no healthy targets.

---

## Pod termination versus deregistration: the race

This is the single most common source of north-south errors in Kubernetes on any cloud, so it is
worth walking through second by second.

When Kubernetes deletes a gateway pod (a rolling update, a scale-in, a node drain), **two things
start at the same moment and do not wait for each other**:

- **Path A, the pod shuts down.** The kubelet runs the pod's `preStop` hook, if any, then sends
  `SIGTERM` to the containers. Envoy, on `SIGTERM`, starts draining: it stops accepting new
  connections and finishes in-flight requests, for up to Istio's `terminationDrainDuration` (default
  5 seconds). After `terminationGracePeriodSeconds` (default 30), the kubelet sends `SIGKILL`.
- **Path B, the world stops sending to it.** The endpoint is marked terminating in the EndpointSlice;
  the LBC notices and calls the AWS deregistration API; the ALB's nodes stop picking the target for
  new requests.

If path A finishes before path B, the ALB sends requests to a pod that is no longer accepting them,
and the customer gets a **502** (the ALB could not get a valid response) or **503**.

```mermaid
sequenceDiagram
    participant K as kubelet
    participant GW as gateway pod
    participant LBC as LB Controller
    participant ALB as ALB nodes
    Note over K,ALB: t = 0 s, pod deletion starts both paths
    K->>GW: SIGTERM, with no preStop hook
    GW->>GW: stops accepting new connections
    LBC->>ALB: DeregisterTargets, about 1 to 2 s later
    ALB->>GW: new requests still arrive until about 3 s, up to 11 s
    GW-->>ALB: connection refused, customer sees 502
    Note over ALB: deregistration applied, new requests go elsewhere
```

Copperline measured path B: from pod deletion to the last new request arriving at the pod from the
ALB, a median of **3 seconds**, a 99th percentile of **11 seconds**, and a mean of about **4 seconds**
(all three introduced here). Without a `preStop` hook, a gateway pod's requests during that window
fail:

```
Failed requests per gateway pod termination:   562.5 req/s × 4 s       ≈ 2,250
Rolling all 24 gateway pods:                    2,250 × 24              = 54,000 failed requests
```

Fifty-four thousand errors for one routine upgrade of the gateway, spread over the rollout so that no
single minute looks alarming.

### The fix: make path A wait for path B

The pod must keep serving normally until path B has finished, and only then drain:

```yaml
spec:
  terminationGracePeriodSeconds: 45
  containers:
    - name: istio-proxy
      lifecycle:
        preStop:
          exec:
            command: ["sleep", "15"]
```

Choose each number from the measurement, not from habit:

```
preStop sleep:                   covers path B's p99 of 11 s, with margin      = 15 s
Then Envoy drain (terminationDrainDuration):                                    =  5 s
Longest normal request through the gateway (checkout, with payment calls):     ≈ 10 s
Slack:                                                                          ≈ 15 s
terminationGracePeriodSeconds:   15 + 5 + 10 + 15                               = 45 s
```

During the 15-second sleep, the pod still accepts and serves requests — that is the point. By the
time `SIGTERM` arrives, the ALB has stopped sending new ones.

The ALB's **deregistration delay** of 30 seconds must be at least as long as the time the pod keeps
serving in-flight work after deregistration (here 15 + 5 + 10 = 30 seconds). If the delay is shorter,
the ALB stops tracking requests that are still running; if it is far longer — the 300-second default
— every rollout takes five minutes per batch for no benefit.

The same race exists one level further in, between the gateway's Envoy and the application pods
behind it: Kubernetes removes the endpoint, istiod pushes the change, and the gateway keeps sending
to a pod that is shutting down. That is doc 04's `S-03` and doc 08's `M-01`; the fix has the same
shape.

---

## Idle timeouts: two sides of one connection

A **keep-alive** connection stays open after a request finishes, so that the next request can reuse
it without a new TCP and TLS handshake. Each side has an **idle timeout**: if no request arrives
within it, that side closes the connection.

The ALB's idle timeout is **60 seconds** by default. The danger is a backend whose idle timeout is
*shorter*:

1. The ALB sends a request on a connection to a backend, and the connection goes idle.
2. After the backend's shorter timeout, the backend closes the connection and sends a TCP `FIN`.
3. At almost the same moment, before the `FIN` arrives, the ALB picks that connection — still open as
   far as it knows — for a new request and sends it.
4. The backend, which has closed the connection, answers with a TCP `RST`. The ALB returns **502** to
   the customer.

The rule: **every backend's idle timeout must be longer than the idle timeout of whatever sends to
it**, so that the sender always closes first. Istio's gateway Envoy keeps idle downstream connections
for an hour by default, so Copperline's ALB-to-gateway hop is safe. The risk sits elsewhere, in
`N-01`.

---

## Where the client's address goes

Each proxy on the path opens a new connection, so each hop sees the *previous proxy* as the client:

```
Customer app 203.0.113.45  →  ALB node 10.10.3.77  →  gateway pod 100.64.12.9  →  checkout-svc
                               sees 203.0.113.45      sees 10.10.3.77           sees 100.64.12.9
```

HTTP proxies preserve the original address in the **`X-Forwarded-For`** (XFF) header, each one
appending the address it received the connection from. By the time a request reaches `checkout-svc`,
the header reads `X-Forwarded-For: 203.0.113.45, 10.10.3.77`.

The difficulty is **trust**. A client can send its own `X-Forwarded-For` header with any value it
likes. Only the entries added by proxies *you* run can be trusted. Envoy handles this with a setting
— in Istio, `numTrustedProxies` in the gateway's topology configuration — that says how many proxies
in front of it are trusted. With one ALB in front, it should be **1**: Envoy then takes the client
address from the right-most entry the ALB added, ignoring anything the client invented. Get it wrong
and either the real client is lost (`N-05`), or rate limits and geography checks trust a forged
address.

---

## The north-south failure catalogue

### N-01 · Idle-timeout mismatch: intermittent 502s from the load balancer

**What you see.** A low, steady rate of 502s from one ALB — Copperline's case was 0.05% of requests
to `storeops.copperline.example` — with no matching errors in the application's own logs, because the
application never received those requests. Errors are worse at low traffic (more connections sit
idle) and disappear in load tests (no connection is ever idle).

**Mechanism.** `storeops-legacy`, the store-tablet backend, is a Node.js service exposed through its
own ALB target group directly, bypassing the mesh. Node.js's HTTP server closes idle keep-alive
connections after **5 seconds** by default (`server.keepAliveTimeout`). The ALB keeps them for 60.
Every time the ALB reuses a connection the server closed a moment earlier, the request receives a
`RST` and the customer a 502.

**Confirm it.** ALB access logs record the reason. Look for entries with `elb_status_code` 502 and
`target_status_code` `-` (the target sent no response), and an `error_reason` of
`TargetResponseError` or a connection reset. CloudWatch's `HTTPCode_ELB_502_Count` rising while
`HTTPCode_Target_5XX_Count` stays flat says the ALB generated the error itself. Then compare the two
timeouts:

```bash
aws elbv2 describe-load-balancer-attributes --load-balancer-arn "$STOREOPS_ALB_ARN" \
  --query "Attributes[?Key=='idle_timeout.timeout_seconds']"
kubectl --context use1-prod-a -n storeops exec deploy/storeops-legacy -- \
  node -e "console.log(require('http').createServer().keepAliveTimeout)"
```

**Recover.** Raise the backend's keep-alive timeout above the ALB's (65 seconds for a 60-second ALB;
for Node.js also raise `headersTimeout` above it), and roll it out.

**Prevent.** Make "backend idle timeout greater than the caller's idle timeout" a checklist item for
every new target (doc 19). Prefer putting services behind the mesh gateway, whose Envoy has a long
idle timeout and retries a request that hit a connection closed before any response bytes (Envoy's
`reset-before-request` retry condition).

### N-02 · Pod termination races target deregistration: errors on every deploy

**What you see.** A burst of 502s and 503s at the edge during every rollout of the ingress gateway,
and during scale-in, node drains and node replacements — in Copperline's measurement, about 2,250
failed requests per gateway pod removed and 54,000 per full gateway rollout. Between deploys, nothing.

**Mechanism.** Pod shutdown (path A) and deregistration (path B) start together. Without a `preStop`
delay, the pod stops accepting connections in under a second, while the ALB keeps sending new
requests for a median of 3 and up to 11 seconds. The mirror image happens at startup if pods become
Ready before the ALB has registered them and a rolling update removes old pods too quickly.

**Confirm it.** Line up the 502 timestamps in the ALB access logs with pod deletion events:

```bash
kubectl --context use1-prod-a -n istio-ingress get events \
  --field-selector reason=Killing --sort-by=.lastTimestamp
```

If the errors cluster in the seconds after each `Killing` event and their target address is the
deleted pod's address, this is the race. Check the pod spec for a `preStop` hook and its
`terminationGracePeriodSeconds`.

**Recover.** Pause the rollout (`kubectl --context use1-prod-a -n istio-ingress rollout pause
deploy/istio-ingressgateway`) until the termination settings are fixed, then resume.

**Prevent.** A `preStop` sleep longer than path B's 99th percentile (15 seconds at Copperline), a
grace period that covers sleep plus drain plus the longest request (45 seconds), a deregistration
delay equal to the time the pod keeps serving after deregistration (30 seconds), and the LBC's pod
readiness gate for startup. Case study `CS-3` in doc 17 is this scenario with a twist: it happened in
one cluster only, because only that cluster's gateway Deployment had lost its `preStop` hook.

### N-03 · `externalTrafficPolicy: Local` with no local pod

**What you see.** Connections through a Network Load Balancer with **instance** targets time out for
a fraction of clients, and the fraction changes as pods move between nodes. Often seen right after
scale-in, a rollout, or enabling `Local` to preserve client addresses.

**Mechanism.** With `Local`, a node forwards NodePort traffic only to pods on itself. A node with no
pod for the Service drops it. Kubernetes exposes a **health-check node port** that returns 503 on such
nodes, and the load balancer must probe it, notice, and stop sending — which takes its health-check
interval times its unhealthy threshold. During that window, and permanently if the load balancer's
health check points at the wrong port, connections to pod-less nodes vanish. With few pods on many
nodes, most nodes have no pod, so the load balancer depends entirely on its health checks being
right.

**Confirm it.** Compare where the pods are with which targets the load balancer considers healthy:

```bash
kubectl --context use1-prod-a -n partners get pods -l app=partner-webhooks -o wide
kubectl --context use1-prod-a -n partners get svc partner-webhooks \
  -o jsonpath='{.spec.externalTrafficPolicy} {.spec.healthCheckNodePort}{"\n"}'
aws elbv2 describe-target-health --target-group-arn "$PARTNER_TG_ARN"
```

Healthy targets that are nodes without a pod mean the health check is not using the health-check
node port.

**Recover.** Switch the Service to IP targets if the CNI supports them (the AWS VPC CNI does) — the
load balancer then sends to pods directly, and `externalTrafficPolicy` no longer matters for routing.

**Prevent.** Use IP targets on AWS. Where instance targets are unavoidable, configure the health check
on `healthCheckNodePort` and use `Local` only when you need the client address and cannot get it from
a header or the PROXY protocol (a small header that layer-4 load balancers can prepend to a
connection, carrying the original client address).

### N-04 · The health check does not test what readiness tests

**What you see.** Two opposite versions. **Too shallow**: the ALB reports every target healthy while
customers receive 503s from the gateway, because the gateway is up but the service behind it is not.
**Too deep**: one backend's outage marks *every* gateway target unhealthy, the ALB fails open, and
latency and errors spread to routes whose backends were fine.

**Mechanism.** The ALB's health check and Kubernetes' readiness probe are two separate questions
asked by two separate systems. Copperline's ALB checks the gateway's `/healthz/ready` on port 15021,
which answers "is this Envoy running and configured?" — correctly not "is checkout healthy?",
because one gateway serves every route. An engineer once changed the check to
`/v1/catalog/health`, routed *through* the gateway to `catalog-svc`, reasoning that it was a more
realistic test. When `catalog-svc` failed, every gateway target failed its check at once, and the
ALB, with no healthy targets, failed open to all of them — sending traffic to gateways it believed
were broken. The opposite mistake, on a directly exposed service, is a check on `/` that returns 200
while the application is still warming its caches and its readiness probe (correctly) says not
ready.

**Confirm it.** Read the target group's health check and the pod's readiness probe side by side:

```bash
aws elbv2 describe-target-groups --target-group-arns "$PUBLIC_EDGE_TG_ARN" \
  --query 'TargetGroups[0].[HealthCheckPath,HealthCheckPort,HealthCheckIntervalSeconds]'
kubectl --context use1-prod-a -n istio-ingress get deploy istio-ingressgateway \
  -o jsonpath='{.spec.template.spec.containers[0].readinessProbe}'
```

`HealthyHostCount` dropping to zero together with a spike in customer errors means fail-open. Envoy
response flags `NR` (no route) or `UH` (no healthy upstream) at the gateway mean the check is too
shallow for what is happening — but that is the correct trade-off for a shared gateway; the fix
belongs in the backend's own readiness and in mesh outlier detection.

**Recover.** Restore the check to the gateway's own readiness endpoint.

**Prevent.** The rule: **the load balancer's health check tests the thing the load balancer
chooses between** — the gateway pods — and nothing behind them. Readiness of each backend is the
mesh's job. For services exposed directly, point the health check at the same endpoint as the
readiness probe, and use the readiness gate so that the two cannot drift.

### N-05 · The client's address is lost through the ingress chain

**What you see.** Rate limiting by client address treats all customers in a city as one client, or
none as abusive. Fraud checks see every request coming from `10.10.x.x`. Geolocation for store
selection is wrong. Or the reverse: an attacker sets `X-Forwarded-For: 127.0.0.1` and bypasses an
allow-list.

**Mechanism.** Each proxy hop replaces the connection's source address. The only record of the
original client is the `X-Forwarded-For` header, and Envoy must be told how many hops of it to trust.
With `numTrustedProxies` left at 0, the gateway treats the ALB node as the client. With it set too
high, Envoy reads an entry the client wrote itself.

**Confirm it.** Send a request with a forged header and see what the application records:

```bash
curl -s -H 'X-Forwarded-For: 198.51.100.7' https://api.copperline.example/v1/debug/whoami
```

If the response shows `198.51.100.7`, the chain trusts client-supplied entries. If it shows a
`10.10.x.x` address, it trusts too few. Then check the gateway's configuration:

```bash
kubectl --context use1-prod-a -n istio-ingress get deploy istio-ingressgateway \
  -o jsonpath='{.spec.template.metadata.annotations.proxy\.istio\.io/config}'
```

**Recover.** Set `gatewayTopology.numTrustedProxies: 1` for a single ALB in front (2 if a CDN sits in
front of the ALB) and roll the gateway.

**Prevent.** Document the exact chain of proxies for each entry point and derive the trusted-hop
count from it. Make applications read the client address from the header Envoy sets
(`X-Envoy-External-Address`) rather than parsing `X-Forwarded-For` themselves, so the trust decision
is made in one place.

### N-06 · A LoadBalancer Service stuck in `<pending>`

**What you see.** A new Service of type LoadBalancer, or a new Ingress, shows no address for minutes
or forever: `EXTERNAL-IP <pending>` on the Service, or an empty `ADDRESS` on the Ingress. Nothing
receives traffic.

**Mechanism.** Something on the controller's side failed: the LBC is not running or not watching that
namespace or class; its IAM role lacks a permission; it cannot find subnets for the load balancer
(the LBC discovers subnets by tags — `kubernetes.io/role/elb` for internet-facing,
`kubernetes.io/role/internal-elb` for internal); an account quota for load balancers or target groups
is exhausted; a `loadBalancerClass` or `ingressClassName` names a controller that does not exist; or
an annotation is invalid. Kubernetes itself never creates the load balancer, so it never reports why.

**Confirm it.** The reason is in the object's events or the controller's logs:

```bash
kubectl --context euw1-prod-a -n istio-system describe svc istio-eastwestgateway | tail -20
kubectl --context euw1-prod-a -n kube-system logs deploy/aws-load-balancer-controller --since=15m \
  | grep -iE 'error|denied|subnet'
```

**Recover.** Fix the cause named in the event — usually a subnet tag or an IAM permission — and the
controller retries on its own.

**Prevent.** Include subnet tags and the controller's IAM policy in the cluster's infrastructure code,
with a smoke test that creates and deletes a test LoadBalancer Service whenever a cluster is built or
upgraded. Alert on load balancer and target group quotas per account and region.

### N-07 · Certificate or SNI mismatch at the gateway

**What you see.** A new hostname, `pharmacy.copperline.example`, returns certificate errors in
customers' apps ("certificate is not valid for this name"), while `api.copperline.example` works
through the same load balancer. Or, after a certificate renewal, one cluster's edge serves the new
certificate and the other the old one.

**Mechanism.** The ALB chooses the certificate by **SNI** (Server Name Indication — the hostname the
client sends at the start of the TLS handshake). It serves the listener certificate whose names
match; if none match, it serves the **default** certificate, which does not include the new name. The
team had added an HTTPRoute for `pharmacy.copperline.example` — the gateway would have routed it
correctly — but nobody added a certificate covering that name to the ALB listener, so the handshake
failed before HTTP routing was ever reached. The "one cluster serves the old certificate" variant is
the same thing per cluster: each ALB's listener is configured separately, and a manual change was
made to one of them (doc 16, `O-01`).

**Confirm it.** Ask for the certificate with the specific SNI name, against each cluster's ALB
directly:

```bash
for alb in "$USE1A_ALB_DNS" "$USE1B_ALB_DNS"; do
  openssl s_client -connect "$alb:443" -servername pharmacy.copperline.example </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -ext subjectAltName -enddate
done
```

**Recover.** Add the certificate (or a certificate whose names include the host) to the listener —
with the LBC, through the `alb.ingress.kubernetes.io/certificate-arn` annotation, so that the change
lives in the cluster's configuration rather than in the AWS console.

**Prevent.** Tie hostnames to certificates in one place: a check in the deployment pipeline that every
hostname in every HTTPRoute is covered by a certificate on the ALB listener, run against every
cluster. Expiry alerts per listener per cluster, not per certificate.

### N-08 · Ingress gateways sized for normal load meet failover load

**What you see.** When one US cluster fails and Route 53 moves its traffic to the other, the
surviving cluster's edge shows rising latency and then errors *at the gateway* — while the
application pods behind it are still scaling up and not yet the bottleneck. The ALB's
`TargetResponseTime` climbs; the gateway pods are at 100% CPU.

**Mechanism.** Each US gateway pod normally carries 562.5 requests per second and saturates at about
1,125. When `use1-prod-a` fails:

```
Requests per second arriving at use1-prod-b:   27,000
Per gateway pod, 24 pods:                       27,000 ÷ 24          = 1,125 per second
Gateway CPU:                                    1,125 ÷ 1,125        = 100%
```

The gateways are at their limit with **zero** headroom — and that is before two effects that make
the moment worse than the steady-state arithmetic:

1. **Connection surge.** Every client that moves opens new connections. The ALB terminates the
   customers' TLS, but it must also open new TLS connections to the gateway pods to carry the extra
   load, and each new upstream connection costs a handshake on a gateway that is already at 100%.
2. **Slow addition of capacity.** The gateway's autoscaler adds pods, but each new pod must start,
   receive its certificate and configuration from istiod, pass two ALB health checks (2 × 10 s = 20
   seconds; doc 01), and pass its readiness gate before it receives traffic. The ALB itself also has
   to scale its own nodes for the doubled load, which it does on its own schedule.

So for the first minutes of failover the edge, not the application, decides how much traffic is
served — and an overloaded Envoy slows every request, including those whose backends have capacity.

**Confirm it.** During a failover game day, watch the gateway's CPU and the ALB's metrics together:

```bash
kubectl --context use1-prod-b -n istio-ingress top pods -l istio=ingressgateway
kubectl --context use1-prod-b -n istio-ingress get hpa istio-ingressgateway
```

Gateway pods at their CPU request ceiling with the HPA already at a higher desired count than the
current count, while application pods still have headroom, confirms that the edge is the bottleneck.

**Recover.** Raise the gateway Deployment's replica count directly (do not wait for the autoscaler),
and if the surviving cluster still cannot keep up, shed load at the edge deliberately — for example,
reduce Route 53's weight for low-priority clients or return 503 with `Retry-After` for non-critical
routes — rather than letting every route slow down together.

**Prevent.** Size the edge for the failover case, not the normal case: gateway `minReplicas` of 48
per US cluster, not 24, so that each pod carries 562.5 requests per second *during* failover. The
cost:

```
Extra gateway pods per US cluster:      48 − 24                     = 24 pods
Extra CPU:                              24 × 2 vCPU                 = 48 vCPU
In m6i.4xlarge nodes (16 vCPU):         48 ÷ 16                     = 3 nodes
At about $0.768 per node-hour (introduced here; check current pricing):
                                        3 × $0.768 × 730 h          ≈ $1,682 per month per cluster
```

About $3,400 a month for both US clusters, to remove the edge from the list of things that limit a
failover. For the ALB itself, consider AWS's load balancer capacity reservation ahead of planned
events and game days; see
[`../../AWSLoadBalancingAutoscaling`](../../AWSLoadBalancingAutoscaling/README.md). Doc 12 (`R-02`)
covers the same problem for the application tier, and case study `CS-6` in doc 17 shows the edge and
the application failing together.

---

## What to take away

1. **A north-south request crosses three separate connections** — client to load balancer, load
   balancer to gateway, gateway to sidecar — and each has its own timeouts, keep-alives and view of
   which peers exist. Most edge failures are two of these disagreeing.
2. **Use Services for layer 4, the Gateway API for new HTTP routing, and Ingress where it already
   works.** The Gateway API's route status tells you why a route was not accepted, which saves real
   time when debugging.
3. **With IP targets, the load balancer learns about pod deaths through a chain of API calls**, not
   through kube-proxy. Pod shutdown and deregistration race; at Copperline the race cost about 2,250
   errors per gateway pod and 54,000 per rollout, until a 15-second `preStop` sleep made the pod wait.
4. **Derive termination settings from measurement**: `preStop` longer than deregistration's 99th
   percentile, grace period longer than `preStop` plus drain plus the longest request, deregistration
   delay matched to how long the pod keeps serving.
5. **Every backend's idle timeout must be longer than its caller's**, so that the caller always
   closes the connection first.
6. **The load balancer's health check should test exactly what the load balancer chooses between**
   — the gateway pods — and nothing behind them. A deep check turns one backend's outage into a
   fail-open across all of them.
7. **Trust exactly as many `X-Forwarded-For` entries as there are proxies you run.**
8. **Size the edge for failover.** A gateway fleet at 50% CPU in normal operation is at 100% the
   moment the other cluster fails; doubling the minimum costs about $1,700 a month per cluster.

Next: [07-network-policy-and-egress.md](07-network-policy-and-egress.md), which covers the traffic
your cluster refuses — NetworkPolicy — and the traffic that leaves it, through NAT gateways with
limits of their own.
