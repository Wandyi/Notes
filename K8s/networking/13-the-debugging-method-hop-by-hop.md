# The Debugging Method, Hop by Hop

Every scenario in this primer — sixty-odd of them, from a full conntrack table to a root certificate
rotated in the wrong order — is an instance of one method. This doc states the method in full, shows
the questions and commands at each hop for flows inside one cluster and across clusters, and works it
through on three of Copperline's incidents. It is the doc to read if you read only one more after 00
and 01, and the doc to keep open during an incident.

Doc 14 explains the commands in depth — what each one shows, where it must run, and what it needs.
Doc 16 is the reverse index: from a symptom to the scenario that most often causes it. This doc sits
between them: it tells you *which question to ask next*, so that you know which command to run and
which scenario to read.

---

## Why a method, and not a list of tricks

Here is how a real investigation at Copperline went wrong before the method existed.

At 19:40 UTC on a weekday, EU checkout started failing for some customers. The on-call engineer saw
`context deadline exceeded` in `checkout-svc`'s logs. The previous month's big incident had been DNS
(five-second stalls, case study `CS-4`), and "deadline exceeded" had been the symptom then too. So she
restarted CoreDNS in `euw1-prod-a`. CoreDNS restarted with an empty cache, and for a few minutes each
CoreDNS pod sent more queries to the VPC resolver than its 1,024-per-second limit allows (doc 01,
`D-06`). Now *everything* in the EU had intermittent DNS failures, not just checkout. Forty minutes
later, someone noticed that the checkout failures were all orders with large baskets. The cause was a
packet-size black hole on the path to `use1-pci` (`X-02`); DNS had never been involved.

Nothing the engineer did was unreasonable on its own. The problem was the *order*: she started from a
remembered cause and acted on it, instead of starting from the failing flow and testing it. The
method below exists to prevent exactly that. It has four steps, and their order matters more than any
command in them:

1. **Write down the flow** — what exactly is failing, from where to where.
2. **Characterise the failure** — how much fails, since when, with which error, at which stage of the
   connection.
3. **Walk the hops in order** and find the first one that is not what you expect.
4. **At that hop, ask what the control plane told it, and when** — then change one thing, in one place,
   and check the other clusters.

---

## Step 1: write down the flow

### The five fields

Doc 00 defined a **flow** as five facts:

| Field | Example |
|---|---|
| Source workload | `checkout-svc` in namespace `checkout` |
| Source cluster | `euw1-prod-a` |
| Destination service | `payments-api` in namespace `payments` |
| Destination cluster | `use1-pci` |
| Port and protocol | TCP 8443, HTTP inside Istio mTLS |

"Checkout is failing in the EU" is a symptom. It could be the customer's request failing at the
ingress gateway, `checkout-svc` failing to reach any of its seven dependencies, or one of those
dependencies failing to reach *its* dependencies. Each of those is a different flow with a different
hop ladder. Until you have filled in all five fields, you do not yet know which ladder to walk.

### Getting the five fields from evidence, not guesses

You rarely start with the flow. You start with an error somewhere, and you fill in the fields from
telemetry. The single most useful source in an Istio mesh is the **caller's sidecar access log** —
one line per request, written by the Envoy next to the caller. Copperline logs it as JSON. A failing
line from `checkout-svc`'s sidecar in `euw1-prod-a` looks like this (fields trimmed):

```json
{
  "start_time": "2026-11-18T19:41:07.212Z",
  "method": "POST",
  "path": "/v1/authorize",
  "response_code": 504,
  "response_flags": "UT",
  "duration": 800,
  "upstream_cluster": "outbound|8443||payments-api.payments.svc.cluster.local",
  "upstream_host": "10.40.3.18:15443",
  "upstream_transport_failure_reason": null,
  "bytes_sent": 0,
  "bytes_received": 18240,
  "downstream_remote_address": "100.64.21.7:51834"
}
```

Read it field by field:

- `upstream_cluster` names the **destination service and port**: `payments-api.payments`, 8443.
- `upstream_host` is the address the sidecar actually connected to. `10.40.3.18:15443` is not a pod: it
  is in `use1-pci`'s node range, on port 15443. So this call went to **`use1-pci`'s east-west
  gateway** — the **destination cluster** is `use1-pci`. A `100.64.x.x` address here would mean a
  local pod.
- `downstream_remote_address` is the application's own address inside the pod; the pod that wrote the
  log is the **source workload**, and its cluster is the **source cluster**.
- `response_flags: UT` and `response_code: 504` say *how* it failed: the route's timeout fired
  (800 ms) before any response arrived, and the sidecar itself answered the application with a 504.
  Step 2 decodes these.
- `bytes_received: 18240` is the request body the sidecar received from the application — 18 KB, a
  large request. Remember it.

Two minutes with one log line gave you all five fields and two clues. If the mesh is not involved
(a pod without a sidecar), the equivalent sources are the application's own logs and traces; if the
failure is at the front door, start with the ingress gateway's access log, which has the same
format.

---

## Step 2: characterise the failure

Before walking any hop, answer four questions. Each narrows the ladder.

### How much fails?

Count, do not estimate. "Some checkouts fail" and "0.7% of checkout's calls to inventory fail" lead to
completely different hops, because — as the bisecting section below derives — **a failure fraction is
a fingerprint of the shape of the fault.** One node out of 150 produces a fraction near 1%; one zone
out of three, near 33%; a broken configuration that every request crosses, 100%.

### Since when?

Find the minute the failures started, then list everything that changed in the few minutes before it,
**in every cluster**, not just the one with errors: deploys, mesh configuration pushes, node
rotations, autoscaler activity, CoreDNS restarts, certificate rotations, Terraform applies to the
network. The most common root cause of a networking incident is a change, and the most common way to
miss it is to look only at the cluster where the symptom is.

### Which error, exactly — and who produced it?

Error strings carry more information than they appear to, if you know which component writes each one
and what physically happened. The table is the core reference; it is a genuine comparison, so it is a
table.

| Error | What physically happened | Hops it points at |
|---|---|---|
| `connection refused` | The SYN reached something that answered with a TCP reset: nothing is listening on that port, or a rule rejected it. kube-proxy installs explicit reject rules for Services with no endpoints. | the destination listener (`S-02`), an empty Service (`S-01`), a sidecar not yet listening (`M-01`) |
| `connection reset by peer` | An *established* connection received a reset. Something on the path forgot the connection or closed it hard. | idle timeouts on load balancers (`N-01`, `X-04`), a proxy restart, a lost conntrack entry (`L-01`), a crashed server |
| `connect: connection timed out`, `i/o timeout` on connect | Packets disappeared without any reply. Nothing said no; something silently dropped. | security groups and routes (`P-07`, `X-06`), NetworkPolicy (`F-01`), a full conntrack table (`L-01`), reverse-path filtering (`L-02`) |
| a hang *after* connecting, often size-dependent | The connection works but some packets never arrive. | MTU (`P-04`, `X-02`) |
| `no such host` | DNS answered: the name does not exist. | the name, search lists, cross-cluster name resolution (`D-01`, `G-02`) |
| DNS `i/o timeout`, `server misbehaving` | DNS did not answer in time, or answered with an error. | CoreDNS and its upstream (`D-02`, `D-03`, `D-06`), policy blocking DNS (`D-04`) |
| `x509: certificate signed by unknown authority`, `CERTIFICATE_VERIFY_FAILED` | A TLS peer's chain does not lead to a trusted root. | identity (`M-02`, `X-03`) |
| `certificate has expired or is not yet valid` | A certificate's validity window does not include the checker's clock. | rotation (`M-09`), clock skew (`X-08`) |
| `context deadline exceeded` | **The caller's own timeout fired.** It says *nothing* about where the time went. | none on its own — look one layer down |
| HTTP `403` with body `RBAC: access denied` | The destination sidecar's AuthorizationPolicy rejected the caller's identity. | authorization (doc 08) |

⚠️ The last-but-one row is the one that misleads most often. `context deadline exceeded` is written by
the application (Go's `context` package, in this case) when *it* gives up. It is the symptom of
almost every row above it. Never debug from it; find the lower layer's error.

In a mesh, the lower layer is usually the sidecar, and the sidecar records its own verdict in the
**response flags** of its access log. The ones you will meet most:

| Flag | Name | What it means | First question |
|---|---|---|---|
| `UH` | no healthy upstream | the sidecar's endpoint list for this destination had no usable endpoint — empty, or all ejected | what did the control plane send? (`S-01`, `G-03`, `R-01`) |
| `NR` | no route configured | no route or listener matched the request — configuration, not network | is the destination known to this sidecar at all? (`M-07`, `G-01`) |
| `UF` | upstream connection failure | the sidecar could not establish a connection: refused, timed out, or TLS failed. Read `upstream_transport_failure_reason`. | which of those three? |
| `UC` | upstream connection termination | the connection was closed or reset by the far side after it was established | idle timeouts, restarts (`X-04`) |
| `UT` | upstream request timeout | the route's timeout fired before a response arrived | where did the time go — network or server? |
| `URX` | upstream retry limit exceeded | every retry failed too | look at the individual attempts' errors |
| `UO` | upstream overflow | a circuit breaker (connection or request limit) refused the request locally | is the pool sized for the load? (`R-05`) |
| `DC` | downstream connection termination | the *caller* went away before the response | the caller's own timeout is shorter than this one |

Also check **who produced** an HTTP error. A `503` with the header `server: envoy` and a response
flag was produced by a sidecar; a `503` with no flag and the application's own body was produced by
the destination application, and the network delivered it faithfully. Those are different
investigations.

### At which stage of the connection does it fail?

A TCP connection with TLS and HTTP has stages, and a failure belongs to one of them:

1. **Connect** — the TCP handshake. Failures here are routing, firewalls, policy, missing listeners,
   empty Services.
2. **TLS handshake** — failures here are identity (certificates, trust), SNI routing at a gateway, and
   occasionally packet size (a large certificate chain).
3. **First request on a connection that has been idle** — failures here are idle-timeout mismatches.
4. **A request with a large body or response** — failures here are packet size.
5. **Some requests on a connection that otherwise works** — failures here are layer 7: routes,
   authorization, the application itself.

The sidecar's statistics separate stages 1 and 2 from the rest
(`upstream_cx_connect_fail`, `upstream_cx_connect_timeout`, `ssl.handshake` versus
`upstream_rq_*`), and the access log's `upstream_transport_failure_reason` names TLS failures
directly. Knowing the stage often removes half the ladder before you start.

---

## Step 3: walk the hops in order

### What "a hop" means in practice

A **hop** is a step at which a different component takes responsibility for the request. At each hop
there is a question with a yes-or-no answer, and a command that answers it from evidence rather than
assumption. You walk the hops **in order, from the source**, and stop at the first "no". Everything
after the first "no" is unreliable evidence — a destination that never receives a SYN cannot tell you
anything about its certificates.

Walking in order feels slow. It is faster than the alternative, because each hop takes one or two
commands, and because it guarantees you never spend forty minutes on a hop that is working.

One preparation step makes every hop easier: decide **where each test runs**. Three places matter,
and they answer different questions:

- **An ephemeral debug container inside the source pod** (`kubectl debug -it <pod>
  --image=nicolaka/netshoot`). It shares the pod's network namespace, so it sees the pod's
  `resolv.conf`, routes and interfaces. ⚠️ In a pod with an Istio sidecar, its outbound traffic is
  *also* captured by the sidecar's iptables rules, exactly like the application's. Use it to test the
  path **through** the sidecar.
- **A debug pod without a sidecar, on the same node** (a pod with the annotation
  `sidecar.istio.io/inject: "false"` and a `nodeName`). Its traffic is not captured, so it tests the
  **raw network** from that node: routing, security groups, MTU.
- **The node itself** (`kubectl debug node/<node>`), for conntrack, iptables, routes and node-level
  captures.

Doc 14 gives the exact manifests and commands for all three.

### The ladder inside one cluster

The worked flow: `checkout-svc` → `inventory-svc`, both in `use1-prod-a`, port 8080, HTTP inside
mTLS. Replace the names with yours.

**H1 — Does the name resolve, from inside the source pod, to what you expect?**

```bash
kubectl --context use1-prod-a -n checkout debug -it checkout-svc-58c9d7f4b-7xkqm \
  --image=nicolaka/netshoot -- dig +search +short inventory-svc.inventory
```

You expect `inventory-svc`'s ClusterIP (with Istio DNS proxying, the sidecar answers for mesh
services; for a local Service the answer is still the ClusterIP). No answer, a wrong address or a
slow answer → doc 05. Use `+search` deliberately: it makes `dig` apply the pod's search list the way
the application's resolver does.

**H2 — Does the source sidecar have a route and a cluster for this destination?**

```bash
istioctl --context use1-prod-a proxy-config cluster checkout-svc-58c9d7f4b-7xkqm -n checkout \
  --fqdn inventory-svc.inventory.svc.cluster.local
istioctl --context use1-prod-a proxy-config route checkout-svc-58c9d7f4b-7xkqm -n checkout \
  --name 8080 -o json | jq '.[].virtualHosts[].domains' | grep inventory
```

No cluster or no route → the sidecar does not know the service (scoping in a `Sidecar` resource,
`M-05`; port protocol, `M-07`; a missing export, `G-01`). This is where `NR` comes from.

**H3 — Does the source sidecar's endpoint list match reality?**

```bash
istioctl --context use1-prod-a proxy-config endpoints checkout-svc-58c9d7f4b-7xkqm -n checkout \
  --cluster "outbound|8080||inventory-svc.inventory.svc.cluster.local"
kubectl --context use1-prod-a -n inventory get endpointslices \
  -l kubernetes.io/service-name=inventory-svc -o wide
istioctl --context use1-prod-a proxy-status | grep checkout-svc-58c9d7f4b-7xkqm
```

Three things to compare. The sidecar's list should contain the same ready pod addresses as the
EndpointSlices; the endpoints should be `HEALTHY` and not marked as failing outlier checks; and
`proxy-status` should say `SYNCED` for this proxy. An empty list is `UH`. A list containing pods that
no longer exist means the sidecar is acting on an older truth (`S-03`, `M-06`). Note that **for a
meshed call, the sidecar has already chosen a pod address**, so kube-proxy's ClusterIP rules (H4) do
not apply to it; the sidecar's list is the one that matters.

**H4 — For callers without a sidecar: does the node translate the ClusterIP to live pods?**

```bash
kubectl --context use1-prod-a debug node/ip-10-10-44-12.ec2.internal -it --image=nicolaka/netshoot \
  -- chroot /host sh -c 'iptables-save -t nat | grep -c "inventory/inventory-svc"'
```

The rule count should match the endpoint count (roughly three rules per endpoint, doc 01). In
`use1-pci`, where Cilium replaced kube-proxy, the equivalent is
`kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg service list`. Stale or
missing entries → `S-05`.

**H5 — Does policy on the source side allow the traffic out?**

```bash
kubectl --context use1-prod-a -n checkout get networkpolicy
```

Any policy selecting `checkout-svc` with an egress section makes egress default-deny for it (`F-01`);
check that `inventory` and DNS are allowed. Calico's flow logs (or, in `use1-pci`, Hubble's `DROPPED`
verdicts) confirm a policy drop directly — doc 14.

**H6 — Does the raw network carry packets between the two nodes?**

From the no-sidecar debug pod on the source node, to a destination pod's address:

```bash
nc -vz -w 3 100.64.88.41 8080            # TCP reachability
ping -c 3 -M do -s 8972 100.64.88.41     # full-size packet inside the VPC: 8,972 + 28 = 9,000
```

A connect timeout here, with H5 passing, points at security groups or routing (`P-07`, `L-02`); a
working small connect with a failing full-size ping points at MTU (`P-04`).

**H7 — Does the destination pod receive the packets?**

```bash
kubectl --context use1-prod-a -n inventory debug -it inventory-svc-6b7f5c9d8-q2wrt \
  --image=nicolaka/netshoot -- tcpdump -ni eth0 'tcp port 8080 and tcp[tcpflags] & tcp-syn != 0'
```

Seeing the SYNs arrive proves every hop before this one. Seeing SYNs and no SYN-ACKs going back means
the problem is in the destination pod or its node (`L-01`, `L-04`). Seeing nothing means it is
between H5 and here.

**H8 — Does the destination sidecar accept the connection and the caller?**

Read the destination sidecar's own (inbound) access log, then check policy:

```bash
kubectl --context use1-prod-a -n inventory logs inventory-svc-6b7f5c9d8-q2wrt -c istio-proxy \
  --since=5m | grep -v '"response_code":200' | tail
istioctl --context use1-prod-a experimental authz check inventory-svc-6b7f5c9d8-q2wrt -n inventory
```

TLS errors here point at identity (`M-02`, `M-09`); a `403` with `rbac_access_denied_matched_policy`
points at an AuthorizationPolicy.

**H9 — Is the destination process listening where the sidecar forwards?**

```bash
kubectl --context use1-prod-a -n inventory debug -it inventory-svc-6b7f5c9d8-q2wrt \
  --image=nicolaka/netshoot -- ss -lntp
```

The application must listen on the port, and on all addresses (`0.0.0.0` or the pod address). ⚠️ An
application listening only on `127.0.0.1` used to work behind an Istio sidecar and no longer does:
since Istio 1.10 the sidecar forwards inbound traffic to the pod's own address, not to localhost.

**H10 — Does the reply come back the same way?**

Capture on the source side and confirm SYN-ACKs and responses arrive. Replies that leave the
destination but never reach the source mean an asymmetric path (`L-02`) or a NAT entry that was lost
(`L-01`).

### The ladder across clusters

The worked flow: `checkout-svc` in `euw1-prod-a` → `payments-api` in `use1-pci`, TCP 8443. H1 and H2
are the same as above. After them, the cross-cluster flow replaces H3–H7 with eight hops of its own,
following the path doc 11 traced:

**C1 — Does the source cluster's control plane know the destination cluster at all?**

```bash
istioctl --context euw1-prod-a remote-clusters
```

Each remote cluster should be listed as synced. A remote cluster whose credentials have expired or
whose API server is unreachable stops updating silently — the last endpoints it sent stay in place
(`T-03`, `G-03`).

**C2 — Does the source sidecar list the remote network's gateway as the endpoint?**

```bash
istioctl --context euw1-prod-a proxy-config endpoints checkout-svc-7c9d8f6b5-x2kfp -n checkout \
  --cluster "outbound|8443||payments-api.payments.svc.cluster.local"
```

You expect `10.40.3.18:15443` (the gateway, one entry with a weight equal to the remote pod count),
not `100.64.x.x:8443`. Remote pod addresses here mean the network labels are wrong and the sidecar
will send packets to addresses that do not exist outside `use1-pci` (`G-04`). An empty list means the
service is not visible across clusters (`G-01`).

**C3 — Can the source node reach the remote gateway's address on 15443?**

From the no-sidecar debug pod on the source node:

```bash
nc -vz -w 3 10.40.3.18 15443
```

A timeout is routing or security groups on the cross-cluster path (`X-06`).

**C4 — Does the path carry full-size packets?**

```bash
ping -c 3 -M do -s 8472 10.40.21.9      # 8,472 + 28 = 8,500, the Transit Gateway limit
ping -c 3 -M do -s 8473 10.40.21.9
```

Silence at 8,473 with replies at 8,472 is a Path MTU black hole (`X-02`). (Use a node in the remote
VPC that answers ICMP; the NLB itself may not.)

**C5 — Does the remote gateway accept this service's SNI?**

```bash
GW=$(kubectl --context use1-pci -n istio-system get pod -l istio=eastwestgateway \
      -o jsonpath='{.items[0].metadata.name}')
istioctl --context use1-pci proxy-config listener "$GW" -n istio-system --port 15443 -o json \
  | jq -r '.[].filterChains[].filterChainMatch.serverNames[]?' | grep payments-api
```

No match means the gateway closes the connection during the handshake (`X-01`).

**C6 — Does the gateway reach a healthy destination pod?**

```bash
istioctl --context use1-pci proxy-config endpoints "$GW" -n istio-system \
  | grep 'payments-api'
kubectl --context use1-pci -n istio-system logs "$GW" --since=5m | grep payments-api | tail
```

The gateway's access log shows the SNI, the pod it chose, and how the connection ended.

**C7 — Do the two sidecars trust each other's certificates?**

Compare the chain each presents with the roots the other trusts, with
`istioctl proxy-config secret` on both sides (doc 11, `X-03`). Certificates outside their validity
window on one node only point at that node's clock (`X-08`).

**C8 — Does the destination's authorization allow the source's identity?**

Same as H8, in `use1-pci`. Remember that the source identity across clusters is the same SPIFFE
identity as in the source's own cluster — the policy cannot tell clusters apart by principal (doc 12).

Then **H9** and **H10** as before, in the destination cluster.

```mermaid
flowchart TD
    H1["H1 name resolves\ninside source pod?"] --> H2["H2 source sidecar has\nroute and cluster?"]
    H2 --> Q{"Destination in\nanother cluster?"}
    Q -->|"no"| H3["H3 sidecar endpoints\nmatch EndpointSlices?"]
    H3 --> H4["H4 node rules, for\ncallers without sidecar"]
    H4 --> H5["H5 source policy\nallows egress?"]
    H5 --> H6["H6 raw network\nnode to node?"]
    H6 --> H7["H7 destination pod\nsees the SYN?"]
    H7 --> H8["H8 destination sidecar\naccepts caller?"]
    Q -->|"yes"| C1["C1 control plane knows\nremote cluster?"]
    C1 --> C2["C2 endpoint is the\nremote gateway?"]
    C2 --> C3["C3 node reaches\ngateway on 15443?"]
    C3 --> C4["C4 path carries\nfull-size packets?"]
    C4 --> C5["C5 gateway accepts\nthe SNI?"]
    C5 --> C6["C6 gateway reaches\na healthy pod?"]
    C6 --> C7["C7 sidecars trust\neach other?"]
    C7 --> C8["C8 authorization\nallows the caller?"]
    C8 --> H9["H9 process listening\non the right address?"]
    H8 --> H9
    H9 --> H10["H10 replies\ncome back?"]
```

---

## Step 4: at the first wrong hop, ask what the control plane said, and when

### Two kinds of root cause

When you find the first hop that is wrong, the cause is almost always one of two kinds:

- **Wrong or stale instructions.** The hop's data plane is doing exactly what it was told, and what it
  was told is wrong (a selector that matches nothing, a gateway host list that omits a service) or out
  of date (endpoints of a deleted pod, a remote cluster's last-known endpoints, an old trust bundle).
  This is the larger class by far, and doc 00 explained why.
- **An exhausted resource.** The hop's instructions are right, but it has run out of something it
  needs: conntrack entries, pod addresses, NAT ports, DNS packets per second, CPU. These are the
  "per something" limits of doc 00.

The question "what did the control plane tell this hop, and when?" separates them in one step. If the
hop's instructions are current and correct, look for an exhausted resource; if they are not, find the
control plane that should have updated them and ask why it did not.

### Where each hop gets its instructions, and how to see them

| Hop | Control plane that instructs it | How to see what it said, and when |
|---|---|---|
| H1 name | CoreDNS (watching Services); Istio's DNS proxy (pushed by istiod) | CoreDNS answers and logs; `istioctl proxy-status` for the proxy's last push |
| H2, H3 sidecar routes and endpoints | EndpointSlice controller → istiod → sidecar | EndpointSlice contents and timestamps; `proxy-status` (`SYNCED`, `STALE`, `NOT SENT`); istiod's `pilot_proxy_convergence_time` |
| H4 node rules | EndpointSlice controller → kube-proxy (or Cilium) | `kubeproxy_sync_proxy_rules_last_timestamp_seconds`; rule counts on the node |
| H5 policy | NetworkPolicy objects → Calico or Cilium agent | the policy objects; the agent's status and logs on that node |
| H6, C3, C4 network | cloud APIs: route tables, security groups, Transit Gateway | AWS CloudTrail for changes in the time window; Reachability Analyzer |
| C1, C2 remote endpoints | remote secrets → istiod's watch of each remote API server | `istioctl remote-clusters`; istiod logs for the remote cluster |
| C5, C6 gateway | `Gateway` resource and EndpointSlices in the destination cluster → its istiod | the gateway's listeners and endpoints via `proxy-config` |
| C7 identity | the `cacerts` secret → istiod → each sidecar's certificate and trust bundle | `proxy-config secret`, certificate dates, trust-bundle contents |

Think of every hop's state as having a **version and a timestamp**. A healthy system has every hop at
the latest version within a few seconds of a change. An incident is very often one hop — or one
cluster's copy of a hop — stuck at an older version. "The pod was deleted at 14:02:10, the
EndpointSlice changed at 14:02:10, istiod pushed at 14:02:11, and 37 sidecars on one node still show
the old endpoint at 14:02:40" is a complete diagnosis, and it tells you exactly which component to
look at next (those 37 sidecars' connection to istiod).

---

## Bisecting: a failure fraction is a fingerprint

When the failure is partial, split the failing requests along every dimension you can label them by,
and see where they concentrate. The dimensions, roughly in the order worth trying:

1. **Cluster** — `source_cluster` and `destination_cluster` in the mesh metrics.
2. **Zone** — the destination pod's zone, or the source's.
3. **Node** — the node of the destination pod (from `upstream_host`) or of the source pod.
4. **Pod** — individual `upstream_host` values.
5. **Version** — the image tag, sidecar version, CNI version, node image.
6. **Caller** — which source workloads see it.
7. **Size and time** — request size, time since the connection opened, time of day.

The fraction of requests that fail, before you split anything, already suggests which dimension to try
first. Derive a few, for Copperline's US clusters:

**One bad node out of 150.** If the bad node breaks every call that *arrives* at a pod on it, and pods
are spread evenly:

```
Share of destination pods on that node:       1 ÷ 150                  ≈ 0.67%
```

If it also breaks calls that *leave* from pods on it, a call is affected when either end is there:

```
Share of calls touching the node:  1 − (149 ÷ 150)²                    ≈ 1.33%
```

So a steady failure rate near **0.7% or 1.3%** says "look for one node".

**One bad zone out of three:** about **33%**, or `1 − (2/3)² ≈ 56%` if both ends matter.

**One bad east-west gateway pod out of four:** **25% of cross-cluster connections**. Because
connections are long-lived and carry many requests, the share of *requests* can be very different from
25%, and it changes whenever connections are re-established — a fraction that drifts after gateway
restarts is a gateway fingerprint.

**One bad CoreDNS replica out of six.** Each query goes to a random replica, so one query in six is
lost. But one application lookup makes **6.4 queries** on average (doc 01), and the lookup is delayed if
*any* of them is lost:

```
Chance a lookup avoids the bad replica:   (5 ÷ 6) ^ 6.4                ≈ 0.31
Share of lookups that hit it:             1 − 0.31                     ≈ 69%
```

One bad replica out of six delays more than two-thirds of lookups. The query multiplication of
`ndots:5` turns a small fault into a large one — and a "large fraction" here does *not* mean "a
global configuration problem". Know your multipliers before reading a fraction.

**100%** of a flow: something every request crosses is wrong — a rule, a listener, a certificate, a
route, a policy. Look for a recent change to a single object.

**A fraction that depends on size or time** — large requests, first request after idle, every 30
seconds — points at MTU, idle timeouts, or a periodic process (sync loops, cache TTLs, cron jobs).

The query to bisect by destination node, from the sidecar access logs Copperline ships to its log
store, takes this shape (the field names are the access-log fields above; the node comes from a lookup
of `upstream_host` to pod to node):

```
response_flags != "-" AND upstream_cluster = "outbound|8080||inventory-svc.inventory.svc.cluster.local"
| stats count() by upstream_node
```

---

## Intermittent failures

Intermittent failures are where unstructured debugging wastes the most time, because a test that
passes proves almost nothing.

### How many attempts a test needs

If 0.67% of calls fail, a test of 5 calls will usually pass. How many attempts do you need to see at
least one failure with 95% confidence? The chance that all `n` attempts succeed is `(1 − p)^n`; set
that to 5%:

```
(1 − 0.0067)^n = 0.05
n = ln(0.05) ÷ ln(0.9933)                = −2.996 ÷ −0.00672           ≈ 446 attempts
```

So test with **500 attempts, not 5**, and count outcomes rather than eyeballing them:

```bash
for i in $(seq 1 500); do
  curl -s -o /dev/null -m 3 -w '%{http_code} %{time_total}\n' \
    http://inventory-svc.inventory:8080/healthz
done | awk '{print $1}' | sort | uniq -c
```

Each `curl` invocation opens a new connection, so this tests **connection-level** behaviour (connect,
handshake, endpoint choice). To test **request-level** behaviour on one connection, give `curl` many
URLs in one invocation, or use a load tool that keeps connections open. Running both and comparing the
failure rates tells you which stage of the connection is failing.

### Patterns in time

Lay the failures on a timeline and look for these shapes:

- **Every N seconds** — a sync loop or a TTL (kube-proxy resyncs, DNS cache expiry, a health-check
  interval).
- **On the minute or the hour** — a CronJob or a scheduled process.
- **After quiet periods** — idle timeouts (`N-01`, `X-04`); the overnight pattern of doc 11.
- **During deploys or scaling** — endpoint propagation (`S-03`), sidecar ordering (`M-01`),
  termination races (`N-02`).
- **During failover or at peak** — an exhausted resource: conntrack, addresses, NAT ports, DNS
  packets per second.

### Capturing an event you cannot predict

When a failure is too rare to catch by hand, leave a capture running with a ring buffer and stop it
after the event:

```bash
# on the suspect node: 5 files of 100 MB, overwritten in rotation
tcpdump -ni any -C 100 -W 5 -w /tmp/inv.pcap 'tcp port 8080'
```

Then use the failing request's timestamp from the access log to find it in the capture.

---

## Change one thing, in one place

### Before changing anything, write down what you expect

When you have found the first wrong hop and a likely cause, write down — in the incident channel, in
one sentence — the hypothesis and the observation that will confirm it: "The EndpointSlice for
`inventory-svc` in `use1-prod-b` is empty because the selector no longer matches; after fixing the
labels, the sidecar's endpoint list will show 40 endpoints and `UH` will stop." If the observation does
not follow, the hypothesis was wrong, and you know it within minutes rather than hours.

### One change, one cluster, then check the same hop

Make one change, in one cluster, at the hop you identified. Then re-ask that hop's question with the
same command. Then watch the failure fraction. Two changes at once make it impossible to know which one
worked — or which one made things worse.

### The other clusters

Multi-cluster adds two obligations:

- **Ask whether the same thing is wrong elsewhere.** If `inventory-svc`'s selector was wrong in
  `use1-prod-b` because a chart change reached it first, the same change is queued for the other
  clusters. Find where it is and stop it.
- **Record the difference you just created.** A fix applied by hand to one cluster is a new
  difference between clusters. Copperline keeps an incident "difference ledger" — cluster, object,
  change, reason, and whether it must be made permanent or reverted — and closes an incident only when
  every line is resolved through the normal change process. A manual fix that the next GitOps sync
  silently reverts, or that never reaches the other three clusters, is the next incident (`O-01`).

⚠️ Two temptations to resist. Do not apply an untested fix to all four clusters at once "to be safe" —
if it is wrong, you have widened a one-cluster incident into a four-cluster one (`O-04`, `O-05`). And
always name the cluster in the command: every command in this primer uses `--context` explicitly
because a correct command run against the wrong cluster is its own incident (`O-02`).

### When to mitigate before debugging

The method is for finding causes. It is not always the first thing to do. If errors started within
minutes of a change, **roll the change back first** and debug afterwards. If one cluster is clearly
worse than its sibling and the sibling can absorb the load, **drain the bad cluster first** (doc 12,
`R-07`). Customers first, diagnosis second — but write down what you rolled back or drained, so the
diagnosis can still be done.

---

## Three worked examples

### Example 1 — 0.7% of `checkout-svc`'s calls to `inventory-svc` time out in `use1-prod-a`

**Flow.** `checkout-svc` (`use1-prod-a`) → `inventory-svc` (`use1-prod-a`), 8080, mTLS. The access log
shows `response_flags: UF` with `upstream_transport_failure_reason: delayed connect error: 110` —
connection timeouts — on 0.7% of calls.

**Characterise.** Started at 19:05 UTC, near the US peak; no deploys in the window. Connect-stage
failures. 0.7% is close to 0.67%: the fingerprint of one node.

**Bisect.** Grouping failures by the destination pod's node: every failing `upstream_host` is a pod on
`ip-10-10-44-12`. Callers on every node are affected, so it is the destination side.

**Walk the hops.** H1–H3 pass: the name resolves and the sidecar's endpoints match the EndpointSlices.
H6 from a no-sidecar pod on another node: `nc` to an `inventory-svc` pod on `ip-10-10-44-12` succeeds
sometimes and times out sometimes. H7 on that node: SYNs arrive at the node, but not all of them reach
the pod.

**Ask the control plane.** The node's instructions are current — its rules were synced seconds ago. So
this is the other kind of cause: an exhausted resource. On the node:

```bash
kubectl --context use1-prod-a debug node/ip-10-10-44-12.ec2.internal -it --image=nicolaka/netshoot \
  -- chroot /host sh -c 'sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max;
                         dmesg | grep -i conntrack | tail -3'
```

`nf_conntrack_count` equals `nf_conntrack_max` (524,288), and `dmesg` says `nf_conntrack: table full,
dropping packet`. The conntrack table is full (`L-01`); doc 02 explains what filled it.

**Change one thing.** Cordon and drain the node, confirm the failures stop, then investigate the cause
on the drained node without customer traffic on it. Check the other 149 nodes' conntrack counts — and
the other clusters' — before closing.

### Example 2 — `inventory-svc` returns `503 UH` in `use1-prod-b` only

**Flow.** Every caller → `inventory-svc` in `use1-prod-b`. Response flag `UH`: no healthy upstream.

**Characterise.** 100% of calls, in one cluster only, starting at 10:32 UTC. 100% says "one object
every request crosses"; "one cluster" says "a difference between clusters".

**Walk the hops.** H1 and H2 pass. H3: the sidecar's endpoint list for `inventory-svc` is empty, and so
is the EndpointSlice. The Service's selector is `app.kubernetes.io/name: inventory-svc`; the pods carry
`app: inventory-svc`.

**Ask the control plane.** The EndpointSlice controller did exactly what it was told: select pods with
a label no pod has. What changed at 10:31? A new version of the shared service chart, which renamed the
selector labels, was rolled out to `use1-prod-b` first as the canary cluster. The pods were still
running from the old template because the Deployment's selector is immutable and the rollout had
failed — so the Service changed and the pods did not (`S-01`).

**Change one thing.** Roll the chart back in `use1-prod-b` (mitigation first: it was caused by a change).
Then stop the same chart version from reaching `use1-prod-a` and `euw1-prod-a`, where it was queued —
the "other clusters" step prevented a second, larger incident.

### Example 3 — EU checkouts hang, but only some

**Flow.** `checkout-svc` (`euw1-prod-a`) → `payments-api` (`use1-pci`), 8443, mTLS — from the access-log
line in Step 1. `UT` after 800 ms, with an 18 KB request body.

**Characterise.** About 6% of EU checkouts fail. Bisecting by request size: every failure has a request
body above about 8 KB; no failure is below it. Size-dependent failure at a fixed threshold is the
fingerprint of packet size, not of DNS, not of capacity.

**Walk the hops.** H1, H2 pass. C1, C2 pass: the remote cluster is synced and the endpoint is
`10.40.3.18:15443`. C3 passes: `nc` connects. C4 fails: replies at `-s 8472`, silence at `-s 8473`.

**Ask the control plane.** Nothing is stale; the path's maximum packet size is smaller than the
interfaces' and no "fragmentation needed" message comes back (`X-02`). Case study `CS-2` tells the rest,
including why a CoreDNS restart made the first forty minutes worse.

---

## A symptom-to-first-hop triage tree

Use this to choose the first hop to test. Doc 16 has the fuller tree from symptom to scenario.

```mermaid
flowchart TD
    S["Calls failing or slow"] --> F["Write the flow from the\ncaller sidecar's access log"]
    F --> N{"Name resolves inside\nthe source pod?"}
    N -->|"no or slow"| DNS["DNS: doc 05,\nG-02 if cross-cluster"]
    N -->|"yes"| E{"What does the\ncaller see?"}
    E -->|"UH or NR"| CP["Control plane: sidecar\nendpoints and routes,\nH2, H3, C1, C2"]
    E -->|"refused"| L["Listener or empty Service:\nH3, H9, S-01, S-02"]
    E -->|"connect timeout"| NET["Silent drops: policy,\nsecurity groups, conntrack,\nH5, H6, C3"]
    E -->|"TLS or certificate error"| ID["Identity: H8, C7,\nM-02, X-03, X-08"]
    E -->|"reset after idle"| IT["Idle timeouts:\nN-01, X-04"]
    E -->|"hang on large requests"| MTU["Packet size:\nH6, C4, P-04, X-02"]
    E -->|"403 RBAC"| AZ["Authorization:\nH8, C8"]
    E -->|"deadline exceeded only"| DOWN["Find the lower layer's\nerror first"]
    DOWN --> E
```

---

## What to take away

1. **Follow the four steps in order**: write the flow, characterise the failure, walk the hops, then ask
   what the control plane said and when. Acting on a remembered cause before testing the flow is how a
   one-service incident becomes a whole-region one.
2. **The caller's sidecar access log gives you the flow.** `upstream_cluster` names the destination,
   `upstream_host` tells you whether it is a local pod or a remote gateway, and `response_flags` say how
   it failed.
3. **Read errors for what physically happened.** Refused means something answered no; reset means
   something forgot or closed a connection; timeout means something dropped silently; `context deadline
   exceeded` means only that the caller gave up.
4. **Walk the hops from the source and stop at the first "no".** Everything after it is unreliable
   evidence. Inside a cluster that is ten hops; across clusters, eight more: control-plane knowledge of
   the remote cluster, the gateway endpoint, reachability, packet size, SNI, the gateway's upstream,
   trust, and authorization.
5. **Root causes come in two kinds**: wrong or stale instructions, and exhausted resources. Asking
   whether the failing hop's instructions are current tells you which.
6. **A failure fraction is a fingerprint** — 0.67% for one node in 150, 33% for one zone — but know the
   multipliers: one bad CoreDNS replica in six delays about 69% of lookups because each lookup makes 6.4
   queries.
7. **Test intermittent failures with enough attempts** — about 450 to see a 0.67% failure with 95%
   confidence — and separate connection-level from request-level tests.
8. **Change one thing, in one cluster, and re-check that hop.** Then ask whether the other clusters have
   the same fault, and record the difference you created.

Next: [14-the-debugging-toolkit.md](14-the-debugging-toolkit.md), which explains each command used above
— what it shows, where it must run, and what it needs to work in each of Copperline's clusters.
