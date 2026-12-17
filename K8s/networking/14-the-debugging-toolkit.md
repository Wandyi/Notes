# The Debugging Toolkit

Doc 13 taught the method: write down the flow, walk the hops in order, and at the first hop that
is not what you expect, ask what the control plane told it and when. This doc supplies the
commands. It is organised by hop, in the same order as the hop ladder, so that when doc 13 asks
"does the name resolve to the address you expect, from inside the source pod?", you can turn to
the section for that hop and find the command that answers it.

For every tool you get four things:

- **The question it answers** — one yes-or-no question about one hop.
- **The command**, written out in full, with `--context` naming the cluster.
- **How to read the output** — what normal looks like at Copperline, and what the abnormal line
  looks like.
- **The trap** — the way the tool misleads people who use it for the first time.

Read this doc once when nothing is broken, and run each command against a healthy cluster. The
worst time to learn what normal output looks like is when you are trying to spot abnormal output.

---

## Before any command: know which cluster you are talking to

Copperline has four clusters. An engineer's laptop has a kubeconfig with a **context** for each — a
context is a named combination of cluster address, credentials and default namespace. Every
`kubectl` command runs against exactly one context, and if you do not name one, it runs against the
**current context**, which is whichever one was last selected with `kubectl config use-context`,
possibly in a different terminal, possibly yesterday.

That is the most common way a debugging session goes wrong in a multi-cluster system. You run a
command, read the answer, and draw a conclusion — about the wrong cluster. Or worse, you run a
command that *changes* something, in the wrong cluster. Doc 16 calls this `O-02`.

### Name the context on every command

Every command in this primer that touches a cluster names its context explicitly:

```bash
kubectl --context euw1-prod-a -n checkout get pods -o wide
```

This is longer to type. It is also the only form that is correct regardless of what any other
terminal did, and the only form that is still correct when you paste it into an incident channel
and a colleague runs it. Copperline's convention is that **context names are cluster names**, so
`--context use1-pci` cannot be misread.

The same applies to the other tools: `istioctl --context use1-pci ...`, and for Cilium, commands
are run *through* `kubectl --context use1-pci exec ...`, so they inherit it.

⚠️ **Never put `kubectl config use-context` in a script.** It changes the current context for every
terminal that shares the kubeconfig file. A script that loops over four clusters by switching
context leaves your interactive shell pointed at whichever cluster the loop ended on.

### Make the current context visible

Even with explicit contexts, show the current one in your shell prompt, so that a command typed
without `--context` at least goes somewhere you can see. Tools such as `kube-ps1` print the
context and namespace before every prompt:

```
(⎈ use1-prod-b:checkout) $
```

Copperline colours the prompt red for `use1-pci`, because changes there have audit consequences.

### Investigate with read-only credentials

Most debugging is reading. Copperline gives every engineer two sets of contexts:

- `use1-prod-a`, `use1-prod-b`, `euw1-prod-a`, `use1-pci` — bound, through EKS access entries, to a
  read-only role (`AmazonEKSViewPolicy` plus `pods/exec` and `pods/ephemeralcontainers` in
  non-PCI clusters, because you cannot debug a network without getting inside a pod).
- `admin@use1-prod-a` and so on — bound to a role that can change things, and used only when the
  change has been stated in the incident channel.

The point is not security theatre. It is that a mistyped `delete` against a read-only context
fails, and the failure is the moment you notice which context you were in.

### Compare all four clusters at once

The question "is this the same in every cluster?" (doc 13) comes up in almost every incident.
Answer it with a loop that names each context, never one that switches:

```bash
for ctx in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  printf '%-12s ' "$ctx"
  kubectl --context "$ctx" -n kube-system get deploy coredns \
    -o jsonpath='{.spec.replicas}{" replicas, image "}{.spec.template.spec.containers[0].image}{"\n"}'
done
```

```
use1-prod-a  6 replicas, image .../coredns:v1.12.1-eksbuild.2
use1-prod-b  6 replicas, image .../coredns:v1.12.1-eksbuild.2
euw1-prod-a  4 replicas, image .../coredns:v1.12.1-eksbuild.2
use1-pci     2 replicas, image .../coredns:v1.12.1-eksbuild.2
```

Different replica counts are expected here (the clusters differ in size). A different *image* in one
cluster would be a finding.

**The trap:** the four clusters are not built identically on purpose. `use1-pci` has no `aws-node`
DaemonSet and no `kube-proxy`, because Cilium replaces both. A loop that checks the VPC CNI version
will print `NotFound` for `use1-pci`, and that is correct, not a fault. Know which differences are
designed before you go looking for the accidental ones.

---

## Getting inside: debug pods, ephemeral containers and node shells

Almost every hop question must be asked **from the right place**: from inside the source pod's
network namespace, or on the node that hosts it. Application images rarely contain `dig`, `ss` or
`tcpdump`, and Copperline's production images are distroless — they contain the application and
nothing else, not even a shell. So you need a way to bring tools to the pod.

Copperline uses the `nicolaka/netshoot` image, mirrored into each cluster's private registry,
because it contains every tool in this doc: `dig`, `curl`, `ss`, `ip`, `conntrack`, `tcpdump`,
`iptables`, `nft`, `ipvsadm`, `ethtool`, `nsenter`, `tracepath` and `openssl`. In the commands
below it is written as `netshoot`; in practice it is the full registry path.

### A throwaway pod in the same namespace

**Question it answers:** "From an ordinary pod in this namespace and cluster, does the flow work?"

```bash
kubectl --context euw1-prod-a -n checkout run netshoot-dbg --rm -it \
  --image=netshoot --restart=Never -- bash
```

This creates a new pod, with its own network namespace, its own sidecar (if the namespace has
sidecar injection on) and its own address, on whichever node the scheduler picks.

**The trap:** it is a *different pod* on a *different node*. If the problem is specific to one node
(a dead CNI agent, `P-03`; a full conntrack table, `L-01`) or specific to the source pod's identity
(a NetworkPolicy that selects `app=checkout-svc`, `F-01`; an authorization policy on the server that
allows only the `checkout-svc` service account), the throwaway pod will work perfectly and you
will conclude, wrongly, that the network is fine. Use it to answer "does it work from *somewhere*
in this namespace?", never "does it work from the failing pod?".

### An ephemeral container inside the failing pod

**Question it answers:** "From inside *this* pod's network namespace — same address, same node, same
policies, same sidecar — what happens?"

An **ephemeral container** is an extra container added to a running pod, for debugging only. It
shares the pod's network namespace, so it has the pod's address and sees exactly the network the
application sees.

```bash
kubectl --context euw1-prod-a -n checkout debug -it pod/checkout-svc-7c9d4-x2mlp \
  --image=netshoot --profile=netadmin --target=checkout-svc -- bash
```

- `--profile=netadmin` gives the container the `NET_ADMIN` and `NET_RAW` capabilities, which
  `tcpdump`, `conntrack` and `iptables` need.
- `--target=checkout-svc` additionally shares the *process* namespace of the `checkout-svc`
  container, so `ps` shows the application's process and you can read `/proc/<pid>/...` for it. The
  network namespace is shared regardless; `--target` is about processes.

How to read what you find there is covered hop by hop below.

**The traps:**

- **An ephemeral container cannot be removed.** It stays in the pod's spec, stopped, until the pod
  is deleted. That is harmless, but it surprises people who expect `exit` to clean up, and it
  shows up in `kubectl describe`.
- **Admission policies may forbid it.** `use1-pci` rejects ephemeral containers through an
  admission policy, because the PCI audit requires that nothing runs in a payments pod that was
  not in its reviewed spec. In that cluster you use a node shell instead (next section), which
  requires the `admin@use1-pci` context and a ticket.
- **The image must be pullable from that cluster.** If the node cannot reach the registry — which
  may be the very problem you are investigating — the ephemeral container sits in `Waiting` forever.
  Pre-pull the debug image as part of each node's image (Copperline bakes it into the node AMI).

### A shell on the node

**Question it answers:** questions about the node rather than one pod — its conntrack table, its
netfilter rules, its routes, its network interfaces' drop counters — and questions about a pod you
cannot attach an ephemeral container to.

```bash
kubectl --context use1-prod-b debug node/ip-10-20-41-17.ec2.internal -it \
  --image=netshoot --profile=sysadmin
```

This creates a pod on that node that shares the **host's** network, process and IPC namespaces,
runs privileged (because of `--profile=sysadmin`), and mounts the node's root filesystem at
`/host`. You now see the node as the kernel sees it.

**The trap:** this pod is *not* removed when you exit. It stays, `Completed`, until you delete it:

```bash
kubectl --context use1-prod-b get pods -o name | grep node-debugger
kubectl --context admin@use1-prod-b delete pod node-debugger-ip-10-20-41-17.ec2.internal-8kq2v
```

A privileged pod left on a production node is a finding in any security review. Delete it as
soon as you are done.

### Entering one pod's network namespace from the node

Sometimes you need both: the node's privileges and tools, and one pod's network view. For example,
to capture packets inside a `use1-pci` pod that you are not allowed to attach an ephemeral container
to. From the node shell, find the pod's process ID through the container runtime, then enter its
network namespace with `nsenter`.

```bash
# inside the node shell from the previous section
CID=$(chroot /host crictl ps --name payments-api -q | head -1)
PID=$(chroot /host crictl inspect --output go-template --template '{{.info.pid}}' "$CID")
nsenter -t "$PID" -n -- ss -tni
```

- `crictl` is the container runtime's command-line tool; it lives on the node's filesystem, hence
  `chroot /host`.
- `crictl inspect` prints the container's details; `.info.pid` is the process ID of its main
  process, as seen from the host.
- `nsenter -t <pid> -n` runs the following command inside that process's **network** namespace
  only. Your filesystem, and therefore your tools, are still the debug image's.

**The trap:** `crictl ps --name payments-api` matches container names, and every pod of that
Deployment on the node has a container with that name. `head -1` picks one of them, which may not
be the pod you meant. When there is more than one, use `crictl pods --name <pod-name> -q` to get
the pod sandbox ID first, then `crictl ps --pod <sandbox-id> --name payments-api -q`.

---

## Hop 1: name resolution

The first hop of every flow is turning a name into an address, inside the source pod. Doc 05 owns
the failure modes (`D-01` to `D-08`); here are the commands.

### What the pod's resolver is configured to do

**Question:** "Which nameserver, search list and `ndots` value does this pod use?"

```bash
# inside an ephemeral container in the failing pod
cat /etc/resolv.conf
```

At Copperline, a US general-cluster pod in `checkout` shows the search list and `ndots:5` from
doc 01, and `nameserver 172.20.0.10` — the CoreDNS Service's ClusterIP. If the nameserver is
`169.254.20.10`, the pod is using NodeLocal DNSCache. If it is the VPC resolver (`10.20.0.2` in
`use1-prod-b`), the pod has `dnsPolicy: Default` or is a host-network pod with the wrong policy
(`D-08`).

**The trap:** an ephemeral container has its *own* `/etc/resolv.conf`, written by the kubelet from
the pod's DNS policy — so it matches the application's. A throwaway pod in another namespace has a
different search list (its first suffix is its own namespace), so a name that fails in `checkout`
may succeed from there. Always look from the failing pod.

### What the name actually resolves to, step by step

**Question:** "Which names does the resolver try, and which one answers?"

```bash
dig +search +showsearch payments-api.payments
```

`+search` makes `dig` use the search list the way the C library does; `+showsearch` prints every
intermediate attempt, so you see the `NXDOMAIN` answers for `payments-api.payments.checkout.svc.cluster.local`
and so on before the one that succeeds. Count the attempts and you have checked doc 01's 6.4
queries per lookup for yourself.

To time one name with no search expansion at all, add a trailing dot:

```bash
dig payments-api.payments.svc.cluster.local. +stats | grep -E 'ANSWER SECTION|Query time|SERVER' -A1
```

**The traps:**

- **`dig` is not the application's resolver.** `dig` sends one query at a time; the C library
  sends `A` and `AAAA` in parallel from the same socket, which is exactly the pattern that triggers
  the conntrack race (`D-02`). A `dig` that returns in 2 ms does not prove the application's
  lookups are fast. To reproduce what the application does, use `getent ahosts payments-api.payments`
  in a container with the same C library, and time it with `time`.
- **The sidecar may answer instead of CoreDNS.** Copperline has Istio DNS proxying on. Inside a pod
  with a sidecar, queries to the nameserver in `resolv.conf` are redirected to the sidecar's DNS
  proxy on port 15053, which answers mesh names itself (doc 10, `G-02`). So a name can resolve in
  a meshed pod and fail in an un-meshed one, and `dig @172.20.0.10` from a meshed pod still goes to
  the sidecar. To ask CoreDNS directly, ask one CoreDNS pod's address, which the redirection rules
  do not capture:

  ```bash
  kubectl --context euw1-prod-a -n kube-system get pods -l k8s-app=kube-dns -o wide
  dig @100.64.18.44 payments-api.payments.svc.cluster.local.
  ```

### What CoreDNS sees

**Question:** "Is CoreDNS receiving the query, and what did it answer?"

CoreDNS logs nothing per query by default. Its `log` plugin turns logging on; edit the `coredns`
ConfigMap in `kube-system` and add, inside the `.:53 { ... }` block:

```
log . {
    class denial error
}
```

`class denial error` logs only `NXDOMAIN`/`NODATA` answers and server errors — not every query.
The `reload` plugin in Copperline's Corefile picks the change up within about 30 to 45 seconds
without restarting anything (restarting CoreDNS empties its cache, which is `D-06`'s trigger).

```bash
kubectl --context euw1-prod-a -n kube-system logs -l k8s-app=kube-dns --since=2m --prefix \
  | grep -v 'cluster.local' | head -50
```

**The traps:**

- **Volume.** A US cluster sends CoreDNS 26,240 queries per second, and 69% of them are
  `NXDOMAIN` (doc 01). Logging `class denial` therefore logs about 18,000 lines per second. Turn it
  on for a few minutes, read what you need, and turn it off.
- **EKS may undo your edit.** CoreDNS is installed as an EKS add-on at Copperline. An add-on update
  with the default conflict-resolution setting overwrites the ConfigMap. Make permanent changes
  through the add-on's configuration values, not by editing the ConfigMap.

### Whether DNS packets are being dropped before CoreDNS answers

**Question:** "Is the node dropping DNS traffic to the VPC resolver because of the per-interface
limit?"

From a node shell on the node that hosts a CoreDNS pod:

```bash
ethtool -S eth0 | grep -E 'allowance_exceeded'
```

```
     bw_in_allowance_exceeded: 0
     bw_out_allowance_exceeded: 0
     pps_allowance_exceeded: 0
     conntrack_allowance_exceeded: 0
     linklocal_allowance_exceeded: 18342
```

These counters come from the AWS network adapter (ENA) driver. `linklocal_allowance_exceeded`
counts packets dropped because the instance exceeded its rate to link-local services — which
include the VPC DNS resolver. A counter that rises while you watch it is `D-06` confirmed.

**The trap:** these are per-interface counters since the interface came up, and CoreDNS pods use
secondary interfaces on VPC CNI nodes. Check every interface (`ethtool -S eth1`, `eth2` and so on),
and compare two readings a minute apart rather than reading one absolute number.

---

## Hop 2: the local proxy (sidecar)

In a meshed pod, the application's connection never leaves the pod as the application sent it. The
sidecar intercepts it, decides where it goes, and opens a new connection of its own. Doc 08 owns
the failure modes (`M-01` to `M-09`). The tool for this hop is `istioctl`, which reads the sidecar's
configuration from the sidecar itself.

### Is this sidecar connected and up to date?

**Question:** "Has this cluster's istiod pushed configuration to this proxy, and has the proxy
accepted it?"

```bash
istioctl --context euw1-prod-a proxy-status
```

```
NAME                                   CLUSTER       CDS     LDS     EDS     RDS     ECDS    ISTIOD                      VERSION
checkout-svc-7c9d4-x2mlp.checkout      euw1-prod-a   SYNCED  SYNCED  SYNCED  SYNCED          istiod-6b9f8-q8z2k          1.28.1
checkout-svc-7c9d4-rk4vd.checkout      euw1-prod-a   SYNCED  SYNCED  STALE   SYNCED          istiod-6b9f8-q8z2k          1.28.1
```

`CDS`, `LDS`, `EDS` and `RDS` are the four main kinds of configuration Envoy receives: clusters
(upstream services), listeners (ports it accepts on), endpoints (addresses behind each cluster) and
routes (HTTP routing rules). `SYNCED` means the proxy acknowledged the latest version istiod sent.
`STALE` means istiod sent something and the proxy has not acknowledged it — either it is still
processing a large update or it rejected it. `NOT SENT` means istiod has nothing to send of that
kind, which is normal for some.

**The trap:** in a multi-primary mesh, each cluster's istiod knows only the proxies connected to it —
the proxies in its own cluster. `istioctl --context euw1-prod-a proxy-status` will never show a
`use1-pci` pod. To see the server side of a cross-cluster flow, ask the server's cluster.

### Where does this sidecar think the service is?

**Question:** "Which upstream cluster does the sidecar route this name to, and which endpoints are
behind it, and are they healthy?"

First the clusters — Envoy's word for "a named group of upstream endpoints", unrelated to
Kubernetes clusters:

```bash
istioctl --context euw1-prod-a proxy-config cluster deploy/checkout-svc -n checkout \
  --fqdn payments-api.payments.svc.cluster.local
```

```
SERVICE FQDN                              PORT     SUBSET     DIRECTION     TYPE     DESTINATION RULE
payments-api.payments.svc.cluster.local   8443     -          outbound      EDS      payments-api.payments
```

Then the endpoints behind it:

```bash
istioctl --context euw1-prod-a proxy-config endpoint deploy/checkout-svc -n checkout \
  --cluster "outbound|8443||payments-api.payments.svc.cluster.local"
```

```
ENDPOINT             STATUS      OUTLIER CHECK     CLUSTER
10.40.7.212:15443    HEALTHY     OK                outbound|8443||payments-api.payments.svc.cluster.local
```

Read this carefully, because it is where multi-network meshes surprise people. `payments-api` has
about 40 pods in `use1-pci`, yet the EU sidecar lists **one** endpoint, and its address is not a
pod address at all: `10.40.7.212:15443` is the internal NLB in front of `use1-pci`'s east-west
gateway (a `10.40` node-range address, port 15443). Because the pods are on a different network,
istiod replaces all of them with the gateway that leads to that network, weighted by how many pods
are behind it. That is correct and expected (doc 10, doc 11).

What would be wrong:

- **Endpoints with `100.64.x.x` addresses for a remote service** — the sidecar would try to reach
  pod addresses that are ambiguous and unrouted across clusters. That is `G-04`: the remote
  cluster's network label is missing or wrong.
- **No endpoints** — the service is not known here at all (`G-01`, `T-03`).
- **`STATUS UNHEALTHY` or `OUTLIER CHECK FAILED`** — the sidecar has ejected the endpoint after
  errors (`M-08`, `R-01`).
- **An endpoint for a cluster that no longer exists** — `G-03`.

### What certificate is this sidecar presenting, and who signed it?

**Question:** "Is the workload certificate valid, and does it chain to the root the other cluster
trusts?"

```bash
istioctl --context use1-pci proxy-config secret deploy/payments-api -n payments
```

```
RESOURCE NAME     TYPE           STATUS     VALID CERT     SERIAL NUMBER        NOT AFTER                NOT BEFORE
default           Cert Chain     ACTIVE     true           6f2a...c91           2026-12-16T09:14:02Z     2026-12-15T09:12:02Z
ROOTCA            CA             ACTIVE     true           1d07...4ae           2035-03-01T00:00:00Z     2025-03-01T00:00:00Z
```

The `default` row is the workload certificate (24 hours, as doc 01 says); `ROOTCA` is the root the
sidecar trusts. To see the whole chain, including the intermediate, decode it:

```bash
istioctl --context use1-pci proxy-config secret deploy/payments-api -n payments -o json \
  | jq -r '.dynamicActiveSecrets[0].secret.tlsCertificate.certificateChain.inlineBytes' \
  | base64 -d \
  | openssl crl2pkcs7 -nocrl -certfile /dev/stdin \
  | openssl pkcs7 -print_certs -noout
```

You should see the workload certificate, then `use1-pci`'s intermediate, issued by the Copperline
root. Run the same command against a client in `euw1-prod-a` and compare the `ROOTCA` serial
numbers: if they differ, the two sidecars do not trust each other (`T-02`, `X-03`).

**The trap:** `VALID CERT true` checks dates only. It does not tell you whether the *other* side
trusts the issuer. Cross-cluster mTLS failures almost always show two individually valid
certificates that chain to different roots.

### A summary of everything that applies to one pod

**Question:** "Which Services, routing rules, destination rules and policies apply to this pod?"

```bash
istioctl --context use1-pci x describe pod payments-api-5f7b9-h2xkq -n payments
istioctl --context use1-pci analyze -n payments
```

`describe pod` lists the Services that select the pod, the effective mTLS mode, and the
`VirtualService` and `DestinationRule` objects that match. `analyze` checks the namespace's Istio
configuration for known mistakes — a `VirtualService` pointing at a subset no `DestinationRule`
defines, a port with no protocol name (`M-07`), a policy referring to a missing service account.

**The trap:** `analyze` checks one cluster's configuration against itself. It cannot tell you that
`use1-prod-a` has a `DestinationRule` that `use1-prod-b` lacks. That is a job for the comparison
loop at the top of this doc.

### Asking Envoy directly

**Question:** "What does Envoy itself report about this upstream — connection failures, request
errors, health, outlier state?"

Every sidecar has an administration interface on `localhost:15000`, reachable only from inside the
pod. Istio's images do not contain `curl`, so use the `pilot-agent` binary in the sidecar, which can
make the request for you:

```bash
kubectl --context euw1-prod-a -n checkout exec deploy/checkout-svc -c istio-proxy -- \
  pilot-agent request GET clusters | grep 'payments-api' | grep -E 'health_flags|cx_connect_fail|rq_error|rq_timeout'
```

```
outbound|8443||payments-api.payments.svc.cluster.local::10.40.7.212:15443::cx_connect_fail::0
outbound|8443||payments-api.payments.svc.cluster.local::10.40.7.212:15443::rq_error::214
outbound|8443||payments-api.payments.svc.cluster.local::10.40.7.212:15443::rq_timeout::209
outbound|8443||payments-api.payments.svc.cluster.local::10.40.7.212:15443::health_flags::healthy
```

Every line is `cluster::endpoint::counter::value`. Here the connection *opens* fine
(`cx_connect_fail` is 0) but 209 requests timed out — so the network path accepts connections and
then something stops. That pattern points away from routing and security groups (which would fail
the connect) and towards something that affects only larger or later packets: MTU (`X-02`), or a
slow server.

Other useful paths: `stats` (with `?filter=<regex>`), `config_dump` (the complete configuration,
very large — pipe it to a file), `certs`, and `logging` (to raise a logger's level temporarily:
`pilot-agent request POST 'logging?connection=debug'`).

**The trap:** Istio trims Envoy's statistics by default to save memory. Per-cluster counters such as
`upstream_rq_retry` or `upstream_cx_connect_fail` for an outbound cluster are usually *not* present
in `stats` unless the pod has a `proxy.istio.io/config` annotation with `proxyStatsMatcher`
including them. The per-host counters in `clusters` are always present. If `stats` returns nothing
for a counter you expect, it is probably not collected, not zero.

### What the access log says about one failed request

**Question:** "For this specific failed request, which upstream host did the sidecar pick, and why
did it fail?"

Copperline enables Envoy access logs through Istio's Telemetry API, for errors only. Each line
includes the **response flags** — short codes Envoy attaches to a request to say what went wrong
from its point of view. Doc 08 (`M-04`) explains them; the ones you meet most often:

| Flag | Meaning, from the sidecar's point of view |
|---|---|
| `UH` | No healthy upstream: every endpoint is ejected or failing health checks |
| `UF` | Upstream connection failure: the TCP or TLS connection to the chosen endpoint failed |
| `UC` | Upstream connection terminated: the connection closed while the request was in flight |
| `UT` | Upstream request timeout: the route's timeout expired |
| `URX` | Upstream retry limit exceeded |
| `UO` | Upstream overflow: a circuit-breaker limit (connections, pending requests) was hit |
| `NR` | No route: no route matched, or no cluster for this destination |
| `DC` | Downstream connection terminated: the *caller* went away first |

```bash
kubectl --context euw1-prod-a -n checkout logs deploy/checkout-svc -c istio-proxy --since=10m \
  | grep 'payments-api' | tail -5
```

Look for the `%RESPONSE_FLAGS%` field, the `%UPSTREAM_HOST%` field (which endpoint was tried) and
`%UPSTREAM_TRANSPORT_FAILURE_REASON%` (for `UF`, the TLS or TCP error, such as
`TLS_error:|268435581:SSL routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED`).

**The trap:** the client sidecar's log describes the request from the client's side. A `UF` on the
client and nothing at all on the server means the connection never reached the server's sidecar —
look between them. A `UF` on the client and a TLS error in the *server's* log means it arrived and
was rejected. Always read both ends; for cross-cluster flows, that means two contexts.

---

## Hop 3: service translation (ClusterIP to pod)

When the application (or, in a mesh, the sidecar for non-mesh traffic) sends to a ClusterIP, the
node's kube-proxy rules or Cilium's eBPF programs rewrite it to a pod address. Doc 04 owns the
failure modes (`S-01` to `S-08`).

### What the API server believes

**Question:** "Which pod addresses back this Service, and which are ready?"

```bash
kubectl --context use1-prod-b -n inventory get endpointslices \
  -l kubernetes.io/service-name=inventory-svc -o wide
kubectl --context use1-prod-b -n inventory get endpointslices \
  -l kubernetes.io/service-name=inventory-svc \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{"  ready="}{.conditions.ready}{"  terminating="}{.conditions.terminating}{"  zone="}{.zone}{"\n"}{end}'
```

This is the control plane's truth. An empty list means `S-01` or `S-02`. Endpoints with
`terminating=true` are pods that are shutting down and should be receiving no new connections.

### What one node's kube-proxy actually programmed (iptables mode)

**Question:** "Has this node's kube-proxy caught up with the EndpointSlice?"

From a node shell on a US general-cluster node:

```bash
iptables-save -t nat | grep -c 'inventory/inventory-svc'
iptables-save -t nat | grep 'inventory/inventory-svc:http' | grep -- '-j KUBE-SEP' | head
iptables-save -t nat | grep -A2 '^-A KUBE-SEP-' | grep -- '--to-destination 100.64.' | head
```

kube-proxy writes a comment containing `namespace/service:port` on its rules, so grepping for the
Service name finds them. The `KUBE-SVC-…` chain for the Service has one rule per ready endpoint,
each jumping to a `KUBE-SEP-…` chain that rewrites the destination to one pod address with
`--to-destination`. Count the endpoints in that chain and compare with the EndpointSlice: if the
node lists a pod address that the EndpointSlice no longer has, this node is behind (`S-05`).

### The same question in nftables or IPVS mode

If a cluster runs kube-proxy in **nftables** mode, the rules live in a table named `kube-proxy`:

```bash
nft list table ip kube-proxy | grep -A3 'inventory/inventory-svc'
```

In **IPVS** mode, the Service is a virtual server in the kernel's load balancer:

```bash
ipvsadm -Ln -t 172.20.81.14:80
```

Each line under the virtual server is a real server (pod address) with its weight and active and
inactive connection counts. Copperline does not run IPVS, but you will meet it elsewhere.

### The same question in Cilium

In `use1-pci`, kube-proxy does not exist, so `iptables-save | grep KUBE-SVC` returns nothing at all —
which is correct, and has sent more than one engineer looking for a broken kube-proxy. Ask the
Cilium agent on the node instead:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list
kubectl --context use1-pci -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf lb list
```

`service list` shows Cilium's view (frontend address, backends, their state); `bpf lb list` shows
what is actually in the eBPF maps the dataplane reads. If the two disagree, the agent has not
written its own decision into the kernel.

**The trap:** `exec ds/cilium` picks *one* Cilium pod — not necessarily the one on the node you care
about. To ask the agent on a specific node, find its pod first:

```bash
kubectl --context use1-pci -n kube-system get pods -l k8s-app=cilium \
  --field-selector spec.nodeName=ip-10-40-18-93.ec2.internal -o name
```

### Connection tracking for this flow

**Question:** "Is there a conntrack entry for this connection, and does it point where it should?"

From a node shell (general clusters):

```bash
conntrack -L -d 172.20.81.14 -p tcp --dport 80 2>/dev/null | head
conntrack -C
cat /proc/sys/net/netfilter/nf_conntrack_max
conntrack -S | awk '{print $1, $5, $6, $7}' | head
```

`conntrack -L` lists entries; each shows the original direction (to the ClusterIP) and the reply
direction (from the pod), so you can see which pod the connection was rewritten to. `conntrack -C`
is the current count; compare it with `nf_conntrack_max` (524,288 on a general node, doc 01).
`conntrack -S` prints per-CPU statistics; non-zero `drop` or `insert_failed` counts are the
signatures of `L-01` and `D-02` respectively.

In `use1-pci`, Cilium keeps its own connection tracking table in eBPF:

```bash
kubectl --context use1-pci -n kube-system exec cilium-4kx7p -c cilium-agent -- \
  cilium-dbg bpf ct list global | grep 8443 | head
```

**The trap:** `conntrack -L` on a busy node prints over a hundred thousand lines and takes seconds,
holding a lock while it does. Always filter (`-d`, `-s`, `-p`, `--dport`) and pipe to `head`.

---

## Hop 4: the pod's own network, and the node's routing

### What the pod's interface and routes look like

**Question:** "Does the pod have an address, a route out, and the MTU you expect?"

Inside the pod (ephemeral container):

```bash
ip -br addr
ip route
ip link show eth0 | grep -o 'mtu [0-9]*'
```

A VPC CNI pod at Copperline has one `100.64` address on `eth0`, a default route via
`169.254.1.1` (a fixed link-local "gateway" the CNI answers for on the node), and MTU 9001. A
Cilium pod in `use1-pci` looks similar but with Cilium's own gateway address. A pod with no
address on `eth0` never got one from IPAM (`P-01`, `P-03`) — but such a pod is normally stuck in
`ContainerCreating` and you could not have attached to it.

### Whether large packets get through

**Question:** "What is the largest packet that reaches the destination without fragmentation?"

`ping` with the "don't fragment" flag, and a payload size chosen so that payload plus 28 bytes of
IP and ICMP headers equals the MTU you are testing:

```bash
ping -M do -c 3 -s 8972 10.40.18.93    # 8,972 + 28 = 9,000: fits a 9,001 VPC MTU
ping -M do -c 3 -s 8472 10.40.18.93    # 8,472 + 28 = 8,500: fits the Transit Gateway
tracepath -n 10.40.18.93
```

From `euw1-prod-a` to a `use1-pci` node: if the 8,472-byte ping succeeds and the 8,972-byte ping
gets no reply *and no error*, packets larger than 8,500 bytes are being dropped silently — no
"fragmentation needed" message comes back. That is `X-02` (doc 11), confirmed in two commands.

**The traps:**

- Ping a **node** address, not the NLB in front of the east-west gateway. Network Load Balancers
  do not answer ICMP echo, so pinging one fails at every size and proves nothing.
- The destination's security group must allow ICMP from the source, or every size fails.
  Copperline's node security groups allow ICMP from the `10.0.0.0/8` range for exactly this
  reason.
- A successful ping proves the path *can* carry that size. It does not prove TCP uses that size:
  TCP picks its segment size from the interfaces at each end when the connection opens, then
  relies on "fragmentation needed" messages to shrink. That is why the black hole hurts TCP and
  not ping.

### Sockets: what the application's connections are doing

**Question:** "Which connections does this pod have open, and are they healthy?"

```bash
ss -tni state established '( dport = :15443 or dport = :8443 )'
ss -ltn
nstat -az TcpExtListenOverflows TcpExtListenDrops TcpRetransSegs
```

`ss -tni` lists TCP connections with internal details: round-trip time (`rtt:76.2/0.4` for a
cross-region connection), retransmissions (`retrans:0/12` — 12 in total), congestion window, and
the segment size in use (`mss:8949`). A cross-region connection with an MSS near 8,949 and climbing
retransmissions is another view of `X-02`.

`ss -ltn` shows listening sockets; for a listener, the `Recv-Q` column is the number of connections
waiting to be accepted and `Send-Q` is the backlog limit. A `Recv-Q` equal to `Send-Q`, and a rising
`TcpExtListenOverflows`, is `L-04`.

**The trap:** in a meshed pod, the application talks to the sidecar over `localhost`, and the
sidecar talks to the world. `ss` inside the pod shows both sets: connections to `127.0.0.1:15001`
(the application's outbound connections, captured by the sidecar) and the sidecar's own connections
to remote endpoints. Read the remote addresses to know which side you are looking at.

### Packets

**Question:** "What is actually on the wire for this flow?"

```bash
tcpdump -i eth0 -nn -s 160 -c 200 'host 10.40.7.212 and tcp port 15443'
tcpdump -i eth0 -nn -s 0 -c 2000 -w /tmp/eu-pay.pcap 'host 10.40.7.212'
```

- `-nn` prevents name and port lookups (which themselves generate DNS traffic and slow the capture).
- `-s 160` captures only the first 160 bytes of each packet: enough for every header, not the
  payload. Payloads in a mesh are encrypted anyway.
- `-c 200` stops after 200 packets, so a forgotten capture cannot fill a disk or burn a CPU.
- `-w` writes to a file you can copy out with `kubectl cp` and open in Wireshark.

**The traps:**

- **In a meshed pod, `eth0` carries only encrypted traffic.** The application's plaintext requests
  go over the loopback interface `lo` to the sidecar. Capture on `lo` (filter on port 15001 or the
  application's port) to see what the application sent; capture on `eth0` to see what left the
  pod. If plaintext appears on `eth0` for a flow you expected to be mTLS, you have found `M-02`.
- **On a node, `-i any` on a busy node is expensive.** A general node carries tens of thousands of
  packets per second. Always filter by host and port, always cap with `-c`.
- **Captures contain data.** Even header-only captures of `use1-pci` traffic are subject to PCI
  handling rules at Copperline; captures there go to an encrypted bucket, not a laptop.

### Netfilter rules inside the pod (mesh redirection)

**Question:** "Is traffic from this pod actually being redirected into the sidecar?"

```bash
iptables-save -t nat | grep -E 'ISTIO_(OUTPUT|REDIRECT|IN_REDIRECT)' | head
```

Run inside the pod's network namespace. Istio installs these rules (through the `istio-init`
container or the Istio CNI plugin) so that outbound traffic goes to port 15001 and inbound traffic
to port 15006. No rules means the pod is not meshed, whatever its annotations say.

---

## Hop 5: the cloud network between nodes and between clusters

Inside one VPC, between VPCs through the Transit Gateway, and out through NAT gateways, the
packet is in AWS's hands. You cannot run `tcpdump` there. You can ask AWS what its configuration
says and what its flow records saw.

### Which prefixes and addresses a node holds

**Question:** "How many /28 prefixes does this node have, and how full is its zone's pod subnet?"

```bash
aws ec2 describe-network-interfaces --region us-east-1 \
  --filters Name=attachment.instance-id,Values=i-0a7c41e9d2f3b8156 \
  --query 'NetworkInterfaces[].{eni:NetworkInterfaceId,subnet:SubnetId,prefixes:Ipv4Prefixes[].Ipv4Prefix}'

aws ec2 describe-subnets --region us-east-1 \
  --filters Name=tag:copperline/cluster,Values=use1-prod-b Name=tag:copperline/role,Values=pods \
  --query 'Subnets[].{az:AvailabilityZoneId,cidr:CidrBlock,free:AvailableIpAddressCount}' --output table
```

A healthy general node shows 5 prefixes (doc 01). For the subnets, compare `free` with what the
cluster needs: a zone at `free` below 80 cannot fit another node.

**The trap:** `AvailableIpAddressCount` counts free *addresses*, not free *prefixes*. A subnet can
show 400 free addresses scattered across partly used /28 blocks and still be unable to hand out a
single whole /28 — prefix fragmentation, `P-02`. When pods fail to get addresses while the subnet
shows free ones, count free whole /28 blocks rather than addresses. Doc 03 describes the fix:
setting aside prefix space with a subnet CIDR reservation, so that nothing else carves up the
blocks the CNI needs.

You can also ask the VPC CNI on a node what it holds. From a node shell on a general-cluster node:

```bash
curl -s http://localhost:61679/v1/enis | jq '.ENIs | to_entries[] | {eni: .key, prefixes: (.value.AvailableIPv4Cidrs | keys)}'
```

Port 61679 is the VPC CNI's local introspection endpoint; it reports the prefixes and addresses
`ipamd` (the CNI's address-management daemon) believes it holds, and which are assigned to pods.

### What the flow records saw

**Question:** "Did packets for this flow cross this interface, and were they accepted or rejected?"

VPC Flow Logs record, per network interface, a summary of each flow over an aggregation window.
Copperline publishes them to S3 in a custom format that includes, beyond the default fields:

| Field | Why you want it |
|---|---|
| `pkt-srcaddr`, `pkt-dstaddr` | the addresses in the packet itself; differ from `srcaddr`/`dstaddr` when the packet passed through a NAT gateway or similar |
| `flow-direction` | `ingress` or `egress` relative to the interface |
| `tcp-flags` | a bitmask of flags seen; `2` (SYN) with no `18` (SYN-ACK) means a connection that never opened |
| `az-id` | the zone, so you can count cross-zone traffic |
| `traffic-path` | a numeric code for the way egress traffic left the VPC (internet gateway, peering connection and so on; AWS's flow-log documentation lists the codes) |
| `action` | `ACCEPT` or `REJECT` by security group or network ACL |

Query them with Athena:

```sql
SELECT srcaddr, dstaddr, dstport, action, tcp_flags, SUM(packets) AS pkts
FROM vpc_flow_logs
WHERE day = '2026/12/14'
  AND interface_id = 'eni-0f3c9a7e1b2d48c55'
  AND dstport = 15443
GROUP BY 1,2,3,4,5
ORDER BY pkts DESC
LIMIT 20;
```

A `REJECT` at the destination interface means a security group or network ACL refused it (`P-07`,
`X-06`). `ACCEPT` at the source and no record at all at the destination means the packet was lost
in between — a route, the Transit Gateway, or (for large packets only) MTU.

**The traps:**

- **Flow logs are summaries, delivered late.** Each record covers a 1-minute (or 10-minute)
  window and appears several minutes after it. They tell you what happened, not what is happening.
- **Some traffic is never logged.** Queries to the VPC's DNS resolver and to the instance metadata
  service do not appear. Flow logs cannot confirm `D-06`; the `ethtool` counters can.
- **Flow logs do not know about NetworkPolicy.** A packet dropped by Calico or Cilium inside the
  node is `ACCEPT`ed by the VPC as far as the VPC knows. For policy drops, use Calico's flow logs
  or Hubble.

### Whether the configuration allows a path at all

**Question:** "Do the route tables, security groups, network ACLs and Transit Gateway attachments
permit a TCP connection from this interface to that one on this port?"

AWS **Reachability Analyzer** reads the network configuration — it sends no packets — and either
shows the path hop by hop or names the component that blocks it.

```bash
aws ec2 create-network-insights-path --region us-east-1 \
  --source eni-0b1e5c3d7a9f20d44 --destination eni-0f3c9a7e1b2d48c55 \
  --protocol tcp --destination-port 15443
aws ec2 start-network-insights-analysis --region us-east-1 \
  --network-insights-path-id nip-04d2a1b9e7c6f3a28
aws ec2 describe-network-insights-analyses --region us-east-1 \
  --network-insights-analysis-ids nia-0c3e8b7d2f1a94e65 \
  --query 'NetworkInsightsAnalyses[0].{reachable:NetworkPathFound,explanations:Explanations[].ExplanationCode}'
```

From a `use1-prod-b` node to `use1-pci`'s east-west gateway NLB interface, this is the fastest way
to prove or rule out `X-06` (a missing route or security-group rule for a new cluster).

**The traps:** it checks configuration, not behaviour. It cannot see MTU, packet rates, NAT port
exhaustion, or anything Kubernetes does on the node. A "reachable" answer means "the configuration
would allow it", nothing more. And it analyses paths within a region; for `euw1-prod-a` to
`use1-pci`, analyse each region's half separately up to its Transit Gateway.

### NAT gateways

**Question:** "Is this NAT gateway refusing new connections because it ran out of ports for a
destination?"

```bash
aws cloudwatch get-metric-statistics --region us-east-1 \
  --namespace AWS/NATGateway --metric-name ErrorPortAllocation \
  --dimensions Name=NatGatewayId,Value=nat-0e2b7f91c4a3d5168 \
  --start-time 2026-12-14T22:30:00Z --end-time 2026-12-14T23:30:00Z \
  --period 60 --statistics Sum
aws ec2 describe-route-tables --region us-east-1 \
  --filters Name=vpc-id,Values=vpc-0c4d2e81a7b9f3065 \
  --query 'RouteTables[].{rt:RouteTableId,subnets:Associations[].SubnetId,nat:Routes[?DestinationCidrBlock==`0.0.0.0/0`].NatGatewayId}'
```

Any non-zero `ErrorPortAllocation` means the gateway could not allocate a source port for a new
connection — `F-05`. The route-table query shows which NAT gateway each subnet's internet traffic
uses; if every subnet in all three zones points at the same one, that gateway carries three zones'
connections, as `F-05` describes.

---

## Hop 6: the destination side, and policy drops on the way

### Was the packet dropped by policy?

**Question:** "Did a NetworkPolicy (or Cilium policy) drop this flow, and which one?"

In `use1-pci`, Hubble records every flow Cilium sees, with a verdict:

```bash
kubectl --context use1-pci -n kube-system exec ds/cilium -c cilium-agent -- \
  hubble observe --namespace payments --verdict DROPPED --last 50
kubectl --context use1-pci -n kube-system exec ds/cilium -c cilium-agent -- \
  cilium-dbg monitor --type drop
```

`hubble observe` prints one line per flow with source and destination identity (namespace and pod
or labels), the verdict and the drop reason, such as `Policy denied`. `cilium-dbg monitor --type
drop` streams drops on that node as they happen, with the reason.

**The trap:** like `exec ds/cilium` above, the `hubble` CLI inside one agent pod sees **only that
node's** flows. For the whole cluster, use Hubble Relay (Copperline exposes it as
`hubble-relay.kube-system:80`) and run `hubble observe --server hubble-relay.kube-system:80 ...` from
a debug pod.

In the general clusters, Calico enforces policy. Its per-node flow logs (shipped to the logging
pipeline) record `action=deny` with the policy name. Without them, the quickest test is to list
which policies select the pod and read them (doc 07):

```bash
kubectl --context euw1-prod-a -n checkout get networkpolicy
kubectl --context euw1-prod-a get globalnetworkpolicies.crd.projectcalico.org
```

Remember that Calico's `GlobalNetworkPolicy` objects are cluster-wide and do not appear in
`kubectl get networkpolicy` for any namespace.

### What the server's sidecar logged

Repeat the access-log and `proxy-config` steps from hop 2 on the server side, **in the server's
cluster**:

```bash
kubectl --context use1-pci -n payments logs deploy/payments-api -c istio-proxy --since=10m | tail -20
istioctl --context use1-pci proxy-config listener deploy/payments-api -n payments --port 15006
```

If the client sidecar logged `UF` with a certificate error and the server logged a TLS handshake
failure naming the client's issuer, you have the two halves of `X-03`.

---

## The east-west gateway and the remote-cluster control plane

Two components belong to no single hop but sit on every cross-cluster flow.

### The east-west gateway

**Question:** "Is the east-west gateway exposing this service, and does it know where to send
it?"

```bash
kubectl --context use1-pci -n istio-system get gateway cross-network-gateway -o yaml | grep -A6 'servers:'
istioctl --context use1-pci proxy-config listener deploy/istio-eastwestgateway -n istio-system --port 15443
istioctl --context use1-pci proxy-config cluster deploy/istio-eastwestgateway -n istio-system \
  --fqdn payments-api.payments.svc.cluster.local
```

The `Gateway` must have a server on port 15443 with TLS mode `AUTO_PASSTHROUGH` (doc 11). The
gateway reads the TLS SNI (Server Name Indication — the hostname the client puts in its TLS
hello) to decide which service the connection is for, without decrypting it. If there is no
listener on 15443, or no cluster for the service, the gateway has nowhere to send the connection
(`X-01`).

### Does each istiod see the other clusters?

**Question:** "Is this cluster's istiod connected to every remote cluster's API server, and is it
in sync?"

```bash
istioctl --context euw1-prod-a remote-clusters
```

```
NAME          SECRET                                          STATUS     ISTIOD
euw1-prod-a                                                   synced     istiod-6b9f8-q8z2k
use1-prod-a   istio-system/istio-remote-secret-use1-prod-a    synced     istiod-6b9f8-q8z2k
use1-prod-b   istio-system/istio-remote-secret-use1-prod-b    synced     istiod-6b9f8-q8z2k
use1-pci      istio-system/istio-remote-secret-use1-pci       timeout    istiod-6b9f8-q8z2k
```

`timeout` or a missing row means istiod is no longer receiving endpoint updates from that cluster.
Its sidecars keep the last endpoints they were given — which may be correct, stale, or for pods
that no longer exist (`T-03`, `G-03`).

**The trap:** `synced` describes this istiod's watch of the remote API server. It says nothing about
whether the *data path* to that cluster works. A cluster can be perfectly synced in the control
plane and unreachable in the data plane, and the reverse.

---

## A one-page map from hop to tool

| Hop | Question | General clusters | `use1-pci` (Cilium) |
|---|---|---|---|
| Context | Which cluster am I talking to? | `--context` on every command; comparison loop | same |
| Name resolution | What does the name resolve to, from this pod? | `cat /etc/resolv.conf`, `dig +search +showsearch`, CoreDNS `log` | same |
| DNS upstream | Are queries to the VPC resolver dropped? | `ethtool -S ethN \| grep allowance` on CoreDNS nodes | same |
| Local proxy | Where does the sidecar send it, and is it healthy? | `istioctl proxy-config cluster/endpoint/secret`, `pilot-agent request GET clusters` | same |
| One request | Why did this request fail? | access log `%RESPONSE_FLAGS%`, both ends | same |
| Service translation | Which pods back the Service, and has this node caught up? | `get endpointslices`, `iptables-save -t nat \| grep` | `cilium-dbg service list`, `cilium-dbg bpf lb list` |
| Connection tracking | Is there an entry, is the table full? | `conntrack -L/-C/-S` | `cilium-dbg bpf ct list global` |
| Pod network | Address, route, MTU, sockets, packets | `ip`, `ss -tni`, `ping -M do`, `tcpdump` | same |
| Policy | Was it dropped by policy? | Calico flow logs, `get networkpolicy`, `globalnetworkpolicies` | `hubble observe --verdict DROPPED`, `cilium-dbg monitor --type drop` |
| Cloud network | Did AWS carry or reject it? | Flow Logs, Reachability Analyzer, `describe-network-interfaces` | same |
| Egress | Did NAT run out of ports? | `ErrorPortAllocation`, route tables | same |
| Cross-cluster | Does the gateway expose it, does istiod see the cluster? | `proxy-config listener` on the east-west gateway, `istioctl remote-clusters` | same |

---

## What to take away

1. **Name the context on every command.** Context names are cluster names, scripts never switch
   context, and investigation uses read-only credentials, so that a mistake fails loudly instead
   of changing the wrong cluster.
2. **Ask each question from the right place.** A throwaway pod answers "does it work from
   somewhere?"; only an ephemeral container in the failing pod, or `nsenter` into its namespace from
   a node shell, answers "does it work from here?".
3. **Know what each tool cannot see.** `dig` is not the application's resolver; Reachability
   Analyzer reads configuration, not packets; flow logs omit DNS and know nothing of NetworkPolicy;
   `iptables-save` shows nothing in a cluster without kube-proxy; Istio trims Envoy's statistics.
4. **In a multi-network mesh, a remote service looks like one endpoint: the remote east-west
   gateway.** Pod addresses for a remote service in `proxy-config endpoint` are the bug, not the
   gateway address.
5. **Read both ends of every failed flow.** The client sidecar's response flags and the server
   sidecar's log together locate the failure; for a cross-cluster flow, that means two contexts.
6. **Bound every capture and listing.** Filter `tcpdump` and `conntrack` by host and port, cap
   with `-c` and `head`, and log CoreDNS denials only for minutes, because a US cluster's normal
   volume would drown you.
7. **Clean up after yourself.** Node debug pods are privileged and stay until deleted; CoreDNS log
   settings stay until removed; ephemeral containers stay until the pod is replaced.

Next: [15-observability-for-kubernetes-networking.md](15-observability-for-kubernetes-networking.md),
which turns the questions in this doc into metrics, dashboards and alerts, so that you know which
hop to start with before you open a shell at all.
