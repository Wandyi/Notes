# Services, kube-proxy and eBPF Dataplanes

Pods are temporary. They are created by deploys and autoscalers, destroyed by node replacements and
evictions, and every new one gets a new address. A caller cannot be written against pod addresses.
Kubernetes solves this with the **Service**: a stable name and, usually, a stable virtual address
that always means "one of the pods that currently do this job". This doc explains how that promise is
kept — by a controller that maintains a list of endpoints, and by an agent on every node that turns
the list into kernel rules — and where it is broken: when the list is wrong, when the rules are late,
and when connections outlive both.

The failure catalogue at the end (`S-01` to `S-08`) covers the eight ways Copperline's Services have
misbehaved. Several of them are the same underlying fact seen from different angles: **a Service is a
list that changes over time, copied to many places that each update at their own pace.**

The [`LoadBalancing`](../../LoadBalancing/README.md) primer's doc 12 covers **kube-proxy as a load
balancer** — algorithms, per-connection balancing, topology. This doc covers it as part of the network
you have to debug, and only repeats the balancing material where a failure depends on it.

---

## What a Service is made of

### The object

Here is `inventory-svc` in `use1-prod-a`:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: inventory-svc
  namespace: inventory
spec:
  type: ClusterIP
  clusterIP: 172.20.88.14
  selector:
    app: inventory-svc
  ports:
    - name: http
      port: 8080          # the port callers use on the ClusterIP
      targetPort: http    # the container port, here by name
      protocol: TCP
```

Three pieces define it:

- The **selector**: which pods belong. Every pod with the label `app: inventory-svc` in the `inventory`
namespace.
- The **ClusterIP**: a virtual address from the cluster's Service range (`172.20.0.0/16` on EKS by
default). No interface anywhere has this address. It exists only as rules on every node.
- The **ports**: the port callers connect to (`port`) and the port on the pod that traffic is sent to
(`targetPort`), which can be a number or the *name* of a port declared in the pod's container spec.

### The kinds of Service

| Type | What it adds | Copperline uses it for |
|---|---|---|
| `ClusterIP` | a virtual address reachable inside the cluster | almost every service |
| Headless (`clusterIP: None`) | no virtual address; DNS returns the pod addresses directly | StatefulSets such as `stock-cache`; clients that balance for themselves |
| `NodePort` | also opens the same port (30000–32767) on every node | nothing directly; it underlies `LoadBalancer` with instance targets |
| `LoadBalancer` | also asks the cloud for an external load balancer | the east-west gateways' internal NLBs (doc 11) |
| `ExternalName` | DNS alias to an outside name, no proxying | a few legacy partner names |

### EndpointSlices: the list that changes

The Service object never changes when pods come and go. What changes is the set of **EndpointSlice**
objects that list its current pods. A controller in the control plane (the EndpointSlice controller)
watches pods and Services and keeps them up to date.

```bash
kubectl --context use1-prod-a -n inventory get endpointslices \
  -l kubernetes.io/service-name=inventory-svc
```

```
NAME                  ADDRESSTYPE   PORTS   ENDPOINTS                                      AGE
inventory-svc-7x2qk   IPv4          8080    100.64.41.7,100.64.9.33,100.64.77.120 + 97...  41d
inventory-svc-m9c4d   IPv4          8080    100.64.12.5,100.64.66.18 + 18 more...          41d
```

`inventory-svc` runs **120 pods** at the US peak and receives about **12,000 calls per second** per US
cluster (both introduced here), so about 100 calls per second per pod. A slice holds at most 100
endpoints by default, so 120 pods need two slices.

Each endpoint in a slice carries **conditions**:

- `ready` — the pod is passing its readiness probe and is not terminating. Callers should use it.
- `serving` — the pod is passing its readiness probe, whether or not it is terminating.
- `terminating` — the pod has been asked to shut down.

and a **zone** and **node name**, which topology-aware routing uses.

The single most important rule: **a pod is only a ready endpoint while its readiness probe passes.**
A pod that is running but failing readiness is listed with `ready: false` and receives no new traffic
from kube-proxy or the mesh. That is the mechanism that protects callers from starting pods, and the
first thing to check when a Service "has no endpoints".

### Who reads the list

At Copperline, every EndpointSlice change is read by:

- **kube-proxy on every node** of the cluster (150 in each US cluster), which rewrites its rules;
- **CoreDNS**, for headless Services, whose DNS answers are the pod addresses;
- **istiod in every one of the four clusters** — not only the local one — because the mesh is
multi-primary (doc 01). Each istiod recomputes Envoy configuration and pushes it to the sidecars in
its cluster;
- **Cilium** in `use1-pci`, instead of kube-proxy;
- the **AWS Load Balancer Controller**, for Services and Ingresses backed by ALBs or NLBs with IP
targets.

Each reader updates on its own schedule. For a short time after every change, they disagree. Most of
this doc is about that time.

---

## How a ClusterIP becomes a pod address: iptables mode

Copperline's general clusters run kube-proxy in **iptables mode**. Follow a connection from a
`checkout-svc` pod to `inventory-svc`'s ClusterIP, `172.20.88.14:8080`, through the node's `nat` table.
(With the mesh, Envoy usually connects to pod addresses directly — doc 08 — so this path is taken by
pods without sidecars and by anything that does not go through Envoy. It is still the path to
understand first.)

```mermaid
flowchart TD
    P["Packet from pod:\ndst 172.20.88.14:8080"] --> PRE["PREROUTING jumps to\nKUBE-SERVICES"]
    PRE --> SVC{"Destination matches\na Service rule?"}
    SVC -->|"no"| OUT["Routed unchanged"]
    SVC -->|"yes"| KSVC["KUBE-SVC-… chain\nfor inventory-svc"]
    KSVC --> R1{"random,\nprobability 1/120"}
    R1 -->|"chosen"| SEP1["KUBE-SEP-… for\n100.64.41.7"]
    R1 -->|"not chosen"| R2{"random,\nprobability 1/119"}
    R2 -->|"chosen"| SEP2["KUBE-SEP-… for\n100.64.9.33"]
    R2 -->|"not chosen"| MORE["… one rule per\nremaining endpoint"]
    SEP1 --> DNAT["DNAT to the pod address,\nconntrack records it"]
    SEP2 --> DNAT
```

Here is a trimmed `iptables-save` for a version of the Service with three endpoints, so that the
structure is readable:

```
-A KUBE-SERVICES -d 172.20.88.14/32 -p tcp --dport 8080 -j KUBE-SVC-HV3NFQK2ZP7GKX5M
-A KUBE-SVC-HV3NFQK2ZP7GKX5M -m statistic --mode random --probability 0.33333 -j KUBE-SEP-AAAA
-A KUBE-SVC-HV3NFQK2ZP7GKX5M -m statistic --mode random --probability 0.50000 -j KUBE-SEP-BBBB
-A KUBE-SVC-HV3NFQK2ZP7GKX5M -j KUBE-SEP-CCCC
-A KUBE-SEP-AAAA -s 100.64.41.7/32 -j KUBE-MARK-MASQ
-A KUBE-SEP-AAAA -p tcp -j DNAT --to-destination 100.64.41.7:8080
```

Why those probabilities? The first rule picks endpoint A one time in three. If it did not, the second
rule picks B half the time, which is half of the remaining two-thirds — one third overall. Otherwise
the last rule always picks C. So each endpoint gets one third. With 120 endpoints the chain has 120
such rules, with probabilities 1/120, 1/119, … 1/2, and then a final rule with no condition.

Three facts follow, each of which is a failure scenario later:

1. **The choice is made once per connection, not per request.** Only the first packet is evaluated;

   conntrack applies the same rewrite to the rest. A connection that lasts an hour goes to the same pod
       for an hour. `S-04`.
2. **The** `-s <own address> -j KUBE-MARK-MASQ` **line** handles the case where a pod connects to its own

   Service and is chosen as its own backend. The packet is masqueraded so that the reply comes back
       correctly. That changes the packet's source address, which policy may not allow. `S-07`.
3. **Every node holds every rule.** Doc 01 derived about 28,000 rules per node in each US cluster

   (about 9,000 endpoints × 3, plus about 4 per Service).

### How kube-proxy keeps the rules current

kube-proxy watches Services and EndpointSlices. When one changes, it computes the new rules and loads
them. Since Kubernetes 1.28, iptables mode rewrites only the chains of Services that changed (a
*partial* sync) most of the time, with an occasional full sync, and it batches changes that arrive
close together (at most one sync per `minSyncPeriod`, 1 second by default).

kube-proxy publishes two metrics that tell you how current a node's rules are:

- `kubeproxy_sync_proxy_rules_duration_seconds` — how long one sync takes. Copperline's p99 is
**1.1 seconds** (doc 01).
- `kubeproxy_network_programming_duration_seconds` — the time from a change to the pod or endpoint
in the API to the rules reflecting it on this node. This is the number that matters to a caller,
because it includes waiting for the next sync.

### Why the rule count matters

In iptables mode, a packet to a Service is compared against `KUBE-SERVICES` rules one by one until one
matches. The kernel is fast at this, and for Copperline's 268 Services the per-packet cost is small —
it is paid once per connection, not per packet. The real cost of scale is **writing** the rules:
loading tens of thousands of rules takes CPU and time, iptables writers share one lock (`L-05` in
[02-the-linux-networking-underneath.md](02-the-linux-networking-underneath.md)), and every second of
sync time is a second during which some nodes send traffic to pods that no longer exist.

---

## The alternatives to iptables mode

### IPVS mode

**IPVS** is a load balancer built into the Linux kernel. In IPVS mode, kube-proxy creates one IPVS
virtual server per Service and adds each endpoint as a real server. Lookups are hash-based rather than
linear, and IPVS offers real balancing algorithms (round robin, least connections and others). It
still balances per connection, and it still relies on iptables for a few jobs (masquerade marks,
node ports). The Kubernetes project has moved its attention to nftables mode, and IPVS mode receives
little new development — check its status for your version before choosing it for a new cluster.

### nftables mode

kube-proxy's **nftables mode** became generally available in Kubernetes 1.33. It uses nftables'
**maps**: one lookup in a map keyed by destination address and port decides the Service, and another
map holds each Service's endpoints. Changes are applied as small incremental updates rather than
table rewrites, and there is no global iptables lock. For a cluster of Copperline's size it removes
most of what makes iptables mode slow to update. Copperline plans to move its general clusters to it;
the migration is per node pool, because each node uses one mode or the other.

### Cilium's eBPF replacement, in `use1-pci`

Cilium can replace kube-proxy entirely. It keeps Service and endpoint tables in eBPF maps and
translates in two places:

- **At the socket**, for traffic from pods on the node: when `payments-api` calls `connect()` to
`ledger-svc`'s ClusterIP, a program attached to the socket hook picks a backend and connects the
socket directly to it. No packet ever carries the ClusterIP, so there is no DNAT and no conntrack
entry for the translation on the node.
- **At the interface** (tc and XDP hooks), for traffic arriving from outside the node, such as node
ports or load balancer traffic.

Debugging consequences:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg service list
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg bpf lb list | grep 172.20.31.9
```

The first command lists Services and their backends as this node's Cilium agent sees them — the
equivalent of reading kube-proxy's chains. The second reads the eBPF map itself. `iptables-save` on a
`use1-pci` node shows almost nothing about Services, and that is correct.

### Choosing

| | iptables | IPVS | nftables | Cilium eBPF |
|---|---|---|---|---|
| Per-packet lookup | linear in Services | hash | map | map |
| Applying a change | rewrite chains, global lock | incremental | incremental | incremental map update |
| Balancing | random per connection | algorithms per connection | random per connection | random or Maglev per connection |
| Debug with | `iptables-save`, `conntrack` | `ipvsadm`, `conntrack` | `nft list` | `cilium-dbg`, Hubble |
| Good for | small and medium clusters | large clusters needing algorithms | new clusters | clusters already choosing Cilium |

If you run a few dozen Services on a few dozen nodes, iptables mode is fine and the best understood;
do not change it for its own sake. The case for moving is the one Copperline has: thousands of
endpoints, frequent churn, and a measurable delay between a pod's death and the last node noticing.

---

## The window after a pod dies

This section explains the most common Service failure in practice: errors during rolling deploys
(`S-03`). It is worth understanding step by step, because the fix depends on the order of events.

When a pod is deleted — by a rolling deploy, a scale-in or a node drain — two independent things start
at the same moment:

```mermaid
sequenceDiagram
    participant API as API server
    participant EPC as EndpointSlice controller
    participant KP as kube-proxy on 150 nodes
    participant IST as istiod in 4 clusters
    participant ENV as sidecars of callers
    participant KL as kubelet on the pod's node
    participant APP as inventory-svc container
    API->>EPC: pod marked for deletion
    API->>KL: pod marked for deletion
    EPC->>API: endpoint set to ready false, terminating true
    API->>KP: slice changed
    API->>IST: slice changed
    KL->>APP: run preStop hook, if any
    KL->>APP: send SIGTERM
    KP->>KP: next sync removes the endpoint, p99 1.1 s
    IST->>ENV: push new endpoints, measured p99 1.4 s in use1-prod-b
    APP->>APP: stop accepting, finish in-flight work, exit
```

Path one removes the pod from every list: the EndpointSlice controller marks it terminating, then
kube-proxy on every node and every istiod pick up the change and update their data planes. Path two
shuts the pod down: the kubelet runs the `preStop` hook, sends SIGTERM, waits up to
`terminationGracePeriodSeconds`, then kills it.

**Nothing makes path two wait for path one.** If the application exits as soon as it receives
SIGTERM, there is a period during which ++some nodes' rules and some sidecars' endpoint lists still
include a pod that is no longer listening++. Connections sent there are refused or reset.

How long is that period? The slowest reader decides. In `use1-prod-b`, istiod's measured push
convergence (`pilot_proxy_convergence_time`, introduced here) has a p99 of **1.4 seconds**, slower
than kube-proxy's 1.1 because every istiod also processes the other three clusters' changes. So:

```
Calls per inventory-svc pod:              12,000 ÷ 120                 = 100 per second
Calls sent to a pod after it stopped,
  if it exits immediately on SIGTERM:     100/s × 1.4 s                = 140
A rolling deploy replaces all 120 pods:   120 × 140                    = 16,800 calls at risk
```

Inside the mesh, many of these are hidden: Envoy's default retry policy retries a failed connection
on another endpoint, so most callers see added latency rather than an error. Callers outside the mesh
see them as errors. And any connection that was *in the middle* of a request when the process exited
is lost either way.

The fix is to make path two wait on purpose: a `preStop` hook that sleeps longer than the slowest
reader's p99, before the application begins shutting down. Kubernetes has a built-in `sleep` action
for `preStop`, so the image does not need a `sleep` binary:

```yaml
spec:
  terminationGracePeriodSeconds: 45
  containers:
    - name: inventory-svc
      lifecycle:
        preStop:
          sleep:
            seconds: 5      # longer than the 1.4 s p99 convergence, with margin
```

During those 5 seconds the pod keeps serving normally while every node and sidecar removes it. Then
SIGTERM arrives, and the application stops accepting new connections, finishes requests in flight,
closes idle keep-alive connections, and exits. `terminationGracePeriodSeconds` must cover the sleep
plus the longest request plus a margin. With a sidecar there is one more ordering problem — the
sidecar must outlive the application — which `M-01` in
[08-service-mesh-mtls-and-l7-traffic.md](08-service-mesh-mtls-and-l7-traffic.md) covers. Behind a
cloud load balancer there is yet another reader, the load balancer's target deregistration — `N-02` in
[06-ingress-gateway-api-and-north-south-traffic.md](06-ingress-gateway-api-and-north-south-traffic.md).

---

## Topology: preferring endpoints in the same zone

By default, kube-proxy picks among all ready endpoints, so with three zones about two-thirds of calls
cross a zone boundary. Doc 01 showed that cross-zone traffic cost Copperline $32,350 a month before it
turned on locality-aware routing *in the mesh*. Kubernetes has its own mechanism for traffic that does
not go through the mesh:

- `spec.trafficDistribution: PreferClose` on a Service (stable since Kubernetes 1.33): prefer
endpoints in the caller's zone if there are any ready ones. Kubernetes 1.34 adds
`PreferSameZone` (a clearer name for the same behaviour) and `PreferSameNode`.
- The older annotation `service.kubernetes.io/topology-mode: Auto` ("topology-aware hints"): the
EndpointSlice controller assigns endpoints to zones in proportion to each zone's CPU capacity, and
refuses to do so when the endpoints are too unevenly spread to make it safe.

The important difference: `PreferClose` **has no load awareness and no safety check.** It sends each
zone's callers to that zone's endpoints regardless of how many callers or endpoints each zone has.
Topology-aware hints try to keep the proportions right but fall back to cluster-wide routing in many
situations, which surprises people in the other direction. `S-06` shows the overload. Cilium honours
the same fields when its service-topology support is enabled.

---

## The Service failure catalogue

### S-01 · The selector matches no ready pods: an empty EndpointSlice

**What you see.** Right after a deploy of `eta-svc` version 2 in `use1-prod-b`, every call to it fails.
Callers in the mesh get `503` with Envoy's response flag `UH` ("no healthy upstream"); callers outside
the mesh get `connection refused` or a timeout. The new pods are `Running` and `1/1 Ready`.

**Mechanism.** Version 2's chart changed the pod labels to the standard
`app.kubernetes.io/name: eta-svc`, but the Service's selector still says `app: eta-svc`. The
EndpointSlice controller now finds no pods matching the selector, and the slices are empty. Every
reader faithfully removes all endpoints. Nothing is broken in the data plane; it is executing an empty
list.

A second, equally common cause looks identical from outside: the pods match, but none is **ready**,
because the readiness probe fails (a new dependency is unreachable, or the probe path changed). Then
the slices list the pods with `ready: false`.

**Confirm it.**

```bash
kubectl --context use1-prod-b -n eta get endpointslices -l kubernetes.io/service-name=eta-svc -o wide
kubectl --context use1-prod-b -n eta get svc eta-svc -o jsonpath='{.spec.selector}{"\n"}'
kubectl --context use1-prod-b -n eta get pods --show-labels | head -3
```

An empty slice with pods whose labels do not match the selector is the first cause. Endpoints present
but `ready: false` (shown with `-o yaml`) is the second; then read the pods' events for readiness
failures.

**Recover.** Roll back the deploy, or patch the Service selector (or the pod labels) to match. Do not
"restart the pods": restarting does not change labels or fix the probe.

**Prevent.** Render the Service and the workload from the same chart values, so that selector and
labels cannot drift apart. Add a deploy-time check that fails if a Service's slices are empty after
rollout. Alert on Services with zero ready endpoints.

### S-02 · `targetPort` or named-port mismatch

**What you see.** `promo-engine` calls fail with `connection refused` after a change that "only
renamed a port". The EndpointSlice lists all pods as ready.

**Mechanism.** The Service says `targetPort: http`, which refers to a *named* container port. The
change renamed the container's port from `http` to `http-api`, to satisfy Istio's protocol naming
conventions (`M-07` in [08-service-mesh-mtls-and-l7-traffic.md](08-service-mesh-mtls-and-l7-traffic.md)).
Now no container port is called `http`. The EndpointSlice controller still lists the pods, but with no
resolvable port for that Service port, and traffic goes nowhere useful. The numeric variant is the
same failure: `targetPort: 8080` while the process listens on 8081, which gives `connection refused`
from a pod that is otherwise healthy (its readiness probe checks 8081).

**Confirm it.**

```bash
kubectl --context use1-prod-a -n promo get svc promo-engine -o jsonpath='{.spec.ports}{"\n"}'
kubectl --context use1-prod-a -n promo get endpointslices -l kubernetes.io/service-name=promo-engine \
  -o jsonpath='{.items[*].ports}{"\n"}'
kubectl --context use1-prod-a -n promo get pod promo-engine-5c7f9-qt2mz \
  -o jsonpath='{.spec.containers[*].ports}{"\n"}'
```

A slice with no port, or a port number that does not appear in the container's ports, confirms it.
From a debug container, `nc -zv <pod address> <port>` against the pod directly shows whether anything
is listening.

**Recover.** Restore the port name (or set `targetPort` to the new name) and redeploy.

**Prevent.** Treat port names as part of the Service's interface. Validate rendered manifests in
continuous integration: every Service `targetPort` name must exist in the selected pods' containers.

### S-03 · Endpoint propagation lag: errors during rolling deploys

**What you see.** Every deploy of `inventory-svc` produces a burst of errors and slow responses that
lasts as long as the rollout. Mesh callers see a latency spike and a small rate of `503`s with flags
such as `UC` (upstream connection terminated) or `URX` (retry limit exceeded); callers outside the
mesh see `connection refused` and `connection reset`.

**Mechanism.** The window derived above: the pod stops listening before every node and sidecar has
stopped sending to it. At 100 calls per second per pod and a 1.4-second p99 convergence, each pod that
exits immediately on SIGTERM receives about 140 calls it cannot answer, and a full rollout of 120 pods
puts 16,800 calls at risk. Mesh retries hide most of them by trying another endpoint, at the cost of
latency and extra load; the rest become errors.

**Confirm it.** Line up three timestamps for one pod: its deletion, its container's exit, and the last
error to its address. Errors to an address in the second or two after its container exited are this
scenario. Check whether the pod has a `preStop` hook at all:

```bash
kubectl --context use1-prod-b -n inventory get deploy inventory-svc \
  -o jsonpath='{.spec.template.spec.containers[0].lifecycle}{"\n"}'
```

Compare `kubeproxy_network_programming_duration_seconds` and istiod's convergence time during the
deploy with the gap between SIGTERM and exit.

**Recover.** Slow the rollout (smaller `maxSurge` and `maxUnavailable`) to reduce how many pods are in
the window at once, while the real fix is prepared.

**Prevent.** A `preStop` sleep longer than the slowest reader's p99 (5 seconds at Copperline), a
graceful shutdown on SIGTERM, and a grace period that covers both. Measure convergence per cluster:
a cluster whose istiod converges slower needs a longer sleep, which is one way an incident appears "in
one cluster only" (case study `CS-3` in [17-case-studies.md](17-case-studies.md)).

### S-04 · Long-lived connections stay unbalanced after scale-out

**What you see.** `catalog-search` (a gRPC service) is scaled from 10 to 20 pods during a reindex. The
new pods' CPU stays near zero; the old ten stay overloaded. The caller is `search-indexer`, a batch
workload that runs outside the mesh.

**Mechanism.** kube-proxy chooses a backend per *connection*. A gRPC client keeps one HTTP/2
connection per target and sends every request over it. `search-indexer` runs **8 pods**, each with one
connection to the ClusterIP (introduced here):

```
Connections from all clients:         8
Backends that can receive any traffic: at most 8, whatever the replica count
New pods after scale-out:              they receive a connection only when a client reconnects
```

Even before the scale-out, two of the ten pods were idle. After it, at least twelve of twenty are.

The cause is a mismatch of layers. kube-proxy balances at L4, so its unit of balancing is the
*connection*. gRPC multiplexes thousands of requests over one HTTP/2 connection, so its unit of work is
the *request*. A balancer that sees only connections cannot spread requests, and the scale-out makes it
worse: the autoscaler adds pods that no existing connection will ever reach, because a healthy
long-lived connection has no reason to reconnect.
Inside the mesh this does not happen for HTTP and gRPC, because Envoy balances each *request* across
endpoints. It reappears in the mesh when Envoy treats the port as plain TCP — for example because the
port is not named or declared with an application protocol (`M-07`) — because then Envoy, too, can
only balance connections.

**Confirm it.** Count established connections on each server pod and compare with its request rate:

```bash
kubectl --context use1-prod-a -n search debug -it catalog-search-6f4c9-x8w2l \
  --image=nicolaka/netshoot --target=catalog-search -- ss -Htn state established '( sport = :9090 )'
```

**Recover.** Restart the client pods a few at a time so that they reconnect and the new connections
spread over all backends. Restart in small batches: restarting all 8 at once drops every in-flight
request and sends a synchronized reconnect burst at the servers.

**Prevent.** Two changes, one on each side, and neither works well alone:

1. **Client-side balancing over a headless Service.** A headless Service (`clusterIP: None`) makes DNS
   return the pod addresses instead of one virtual IP. A gRPC client with a `round_robin` policy opens
   a connection to *each* address and rotates requests across them, so it balances per request.
   The ClusterIP's per-connection choice is no longer in the path.
2. **A maximum connection age on the server.** For example gRPC's `MAX_CONNECTION_AGE` with a grace
   period (or `maxConnectionDuration` in Envoy; the default in
   [19-golden-defaults-and-checklists.md](19-golden-defaults-and-checklists.md) is 10 minutes). The
   server asks clients to reconnect, and on reconnect the client re-resolves DNS and learns about the
   new pods. Without it, a round-robin client keeps the pod list it resolved at startup, and scale-out
   is invisible to it just as before.

Inside the mesh, make sure ports declare their protocol (`name: grpc-...` or `appProtocol: grpc`) so
that Envoy balances per request. ⚠️ Do not "fix" imbalance by forcing a new connection per request;
that spreads load but pays a TCP and TLS handshake on every call and exhausts ports and conntrack
entries, which trades this problem for `L-01`.

### S-05 · kube-proxy sync falls behind at scale

**What you see.** During a large rollout in `use1-prod-a`, new pods take several seconds to start
receiving traffic from callers outside the mesh, and deleted pods keep receiving connections for
several seconds — on some nodes much more than others. `kubeproxy_sync_proxy_rules_duration_seconds`
p99 rises from 1.1 seconds to about **9 seconds** (measured during the incident, introduced here).

**Mechanism.** Each sync must load rules for every changed Service, and in iptables mode some syncs
rewrite far more. Three things combined: a deploy that changed thousands of endpoints in a few
minutes; kube-proxy's CPU limit, which throttled it while it was computing rules; and Calico's Felix
holding the xtables lock for its own updates (`L-05`). Every second of sync time is a second during
which that node's rules are out of date.

**Confirm it.** Compare sync duration and network-programming latency per node; look for lock waits and
CPU throttling:

```bash
kubectl --context use1-prod-a -n kube-system logs ds/kube-proxy --tail=200 | grep -i -E 'xtables|took'
kubectl --context use1-prod-a -n kube-system top pods -l k8s-app=kube-proxy | sort -k2 -h | tail
```

**Recover.** Slow down the source of churn (pause rollouts), and lift kube-proxy's CPU limit so that it is not throttled.

**Prevent.** Give kube-proxy CPU requests sized for its peak work and no CPU limit. Alert on  
network-programming latency per node. Move to nftables mode or an eBPF dataplane once the cluster reaches thousands of endpoints with frequent churn. Keep the `preStop` sleep from `S-03` longer than
the realistic worst case, not just the normal p99.

### S-06 · Topology-aware routing overloads one zone

**What you see.** In `use1-pci`, `risk-score` pods in `use1-az1` run hot and slow while those in the other zones are lightly loaded. The autoscaler, which scales on the *average* CPU of all pods, does not react. It began when `trafficDistribution: PreferClose` was set on the Service to save cross-zone
cost.

**Mechanism.** `PreferClose` sends each zone's callers only to that zone's endpoints, with no regard to
how many callers each zone has. The caller, `payments-api`, has **12 pods**, but the scheduler placed
6 of them in `use1-az1` and 3 in each of the others. `risk-score` has **6 pods**, 2 per zone (both
counts introduced here):

```
Share of calls from use1-az1:                6 ÷ 12                    = 50%
Share of risk-score endpoints in use1-az1:   2 ÷ 6                     = 33.3%
Load per use1-az1 risk-score pod, relative
  to an even spread:                         50% ÷ 33.3%               = 1.5×
Load per pod in each other zone:             25% ÷ 33.3%               = 0.75×
Average across all six pods:                 (2 × 1.5 + 4 × 0.75) ÷ 6  = 1.0×
```

The average is unchanged, so the autoscaler sees nothing. If one of the two `use1-az1` pods fails its
readiness probe, the other receives all of that zone's calls: 3× an even share.

**Confirm it.** Compare per-pod request rates grouped by zone, and check the Service's setting:

```bash
kubectl --context use1-pci -n risk get svc risk-score -o jsonpath='{.spec.trafficDistribution}{"\n"}'
kubectl --context use1-pci -n payments get pods -l app=payments-api -o wide \
  | awk 'NR>1{print $7}' | xargs -I{} kubectl --context use1-pci get node {} \
    -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}' | sort | uniq -c
```

**Recover.** Remove `trafficDistribution` from the Service; traffic spreads across all zones within one
sync.

**Prevent.** Use same-zone preference only when callers *and* endpoints are spread evenly across zones —
enforce both with topology spread constraints — and when each zone has enough endpoints to lose one.
Autoscale on the hottest zone, not the average. For mesh traffic, use the mesh's locality load
balancing with outlier detection, which can move traffic away from overloaded endpoints (doc 12).

### S-07 · Hairpin traffic: a pod calling its own Service fails

**What you see.** `catalog-indexer`, which runs outside the mesh with 4 replicas, hands work between its own pods by calling its own Service. About **one call in four** fails with a timeout. In staging, with 2 replicas, it is one in two. In the platform team's load test with 40 replicas, they never noticed it.

**Mechanism.** When kube-proxy's random choice picks the calling pod itself, the packet would go out
and come straight back to the same pod. kube-proxy marks such packets for masquerade (the
`-s <own address> -j KUBE-MARK-MASQ` rule), so the packet arrives with the *node's* address as its
source rather than the pod's. Copperline's Calico policy for the `catalog` namespace allows ingress only
from pods in namespaces labelled as application namespaces. The node's address is not such a pod, so
the hairpin connection is dropped. The failure rate is exactly the chance of picking yourself:

```
Failure rate:   1 ÷ replicas        4 replicas → 25%     2 → 50%     40 → 2.5%
```

That is why it shrank as the replica count grew, and why a load test at high replica counts hid it.

**Confirm it.** Find the failing calls' chosen backend: they are all to the caller's own address. Calico's
flow logs (or Hubble in `use1-pci`) show the denied flow with the node address as the source.

**Recover.** Add a policy rule that allows the node addresses (or the specific hairpin case) to reach the
pods, or have the application call peers directly rather than through its own Service.

**Prevent.** When writing ingress policy, list the traffic that arrives from node addresses: hairpin,
kubelet probes, and node-port forwarding (`F-07` in
[07-network-policy-and-egress.md](07-network-policy-and-egress.md)). Test policy at the smallest replica
count you run.

### S-08 · Headless Services and client-side caching keep sending to dead pods

**What you see.** After a node replacement in `euw1-prod-a`, `checkout-svc` gets timeouts from
`stock-cache`, a Redis cluster behind a headless Service, for several minutes. The `stock-cache` pods were
rescheduled within a minute and are healthy at their new addresses.

**Mechanism.** A headless Service has no ClusterIP; DNS returns the pod addresses themselves, and
there is no kube-proxy rule to update — the *client* holds the list. `checkout-svc`'s Redis client
resolved the names when it started, learned the cluster's topology (which, for Redis Cluster, also
lists node addresses), and caches both. Nothing tells it that the addresses changed until its
connections fail and it rediscovers — which, with its retry settings, took minutes. In the meantime,
any of the old addresses reused by another pod (`P-05` in
[03-pod-networking-and-the-cni.md](03-pod-networking-and-the-cni.md)) could receive Redis commands
meant for `stock-cache`.

DNS caches add to the delay. CoreDNS gives cluster records a short TTL (5 seconds by default), but
many runtimes cache longer: the JVM caches successful lookups for 30 seconds by default, and some
client libraries resolve once at start-up and never again.

**Confirm it.** Compare the addresses the client is connected to with the current endpoints:

```bash
kubectl --context euw1-prod-a -n stock get endpointslices -l kubernetes.io/service-name=stock-cache -o wide
kubectl --context euw1-prod-a -n checkout debug -it checkout-svc-58d9c-rm4kq \
  --image=nicolaka/netshoot --target=checkout-svc -- ss -Htn state established '( dport = :6379 )'
```

Connections to addresses that are no longer in the slices confirm it.

**Recover.** Restart (gradually) the clients holding stale addresses, or trigger the client's topology
refresh if it has one.

**Prevent.** Configure clients that use headless Services to re-resolve and refresh topology on a timer
and on any connection failure, and to respect DNS TTLs. Use stable DNS names per StatefulSet pod
(`stock-cache-0.stock-cache.stock.svc.cluster.local`) rather than raw addresses wherever the client
supports it.

---

## What to take away

1. **A Service is a stable name over a changing list.** The EndpointSlice is the list; kube-proxy, CoreDNS,

   Cilium, the load balancer controller and every cluster's istiod each keep their own copy.
2. **Readiness decides membership.** A running pod that fails readiness receives no new traffic; an

   empty or all-unready slice is the most common "the Service is down".
3. **kube-proxy chooses per connection.** Long-lived connections stay where they started; scaling out

   does not move them. The mesh balances per request, but only for ports it recognises as HTTP or gRPC.
4. **Every copy of the list updates at its own pace.** Copperline's slowest reader converges in 1.4

   seconds at p99; a pod that exits on SIGTERM without waiting puts about 140 calls at risk each time.
       A `preStop` sleep longer than the slowest reader is the fix.
5. **Rule count matters for updates, not lookups.** At 28,000 rules, the cost is the time to write

   them; nftables mode and eBPF dataplanes remove most of it.
6. **Same-zone preference has no load awareness.** A 6/3/3 caller spread with 2/2/2 endpoints overloads

   one zone by 1.5× while the average looks normal.
7. **Traffic that arrives from a node address** — hairpin, probes, node ports — is invisible to

   pod-selector policy, and fails at a rate of one over the replica count in the hairpin case.

Next: [05-dns-inside-the-cluster.md](05-dns-inside-the-cluster.md), which explains how names become
ClusterIPs, why most of Copperline's DNS queries ask for names that do not exist, and where the
five-second stalls come from.
