# Case Studies — Eight Copperline Incidents, Walked Hop by Hop

The earlier docs explain failure scenarios one at a time: a subnet runs out of prefixes (`P-01`), a
packet is too large for the path (`X-02`), a retry policy multiplies load (`M-03`). Real incidents
are never one scenario. They are two or three scenarios that happen to line up, a symptom that
points somewhere else, and at least one recovery step that seemed reasonable and made things worse.

This doc walks eight incidents at Copperline (the company from
[doc 01](01-the-running-system-and-its-numbers.md)) from the first symptom to the change that
prevents the next one. Each case follows the method of
[doc 13](13-the-debugging-method-hop-by-hop.md):

1. **Write down the flow** — source workload and cluster, destination service and cluster, port and
   protocol.
2. **Walk the hop ladder** — check each hop in order, with a yes-or-no question and a command, until
   one hop is not what you expect.
3. **Ask the control-plane question** — what did the control plane tell that hop, and when?
4. **Fix in one place, verify, then check the other clusters.**

Every case has the same sections: *Context*, *Timeline*, *The flow and the hop ladder*, *The
control-plane question*, *Root cause*, *Recovery* (including what made it worse), *Prevention and
its cost*, and *What a staff engineer would have asked first*. Numbers not already in doc 01 are
derived on the page and marked "(introduced here)".

The idea that connects all eight:

> **In every case the data plane did exactly what it was told. The time went into finding which
> hop had been told something wrong — and in six of the eight, the wrong instruction existed in
> only one cluster, one zone or one namespace, which is why averages and fleet-wide dashboards hid
> it.**

---

## The eight cases at a glance

| Case | First symptom | Where it really was | Scenarios |
|---|---|---|---|
| [`CS-1`](#cs-1--promo-night-failover-one-zone-runs-out-of-pod-addresses) | Pods stuck in `ContainerCreating` during a failover | one zone's pod subnet in `use1-prod-b` | `P-01`, `P-02`, `R-02`, `N-08` |
| [`CS-2`](#cs-2--the-eu-checkout-that-hung-only-for-large-baskets) | Some EU checkouts time out; small baskets fine | the 8,500-byte limit of the Transit Gateway path | `X-02`, `P-04` |
| [`CS-3`](#cs-3--errors-on-every-deploy-in-one-cluster-only) | A burst of `503`s every time anything deploys in `use1-prod-b` | a policy that existed only in `use1-prod-a` | `N-02`, `S-03`, `M-01`, `O-01` |
| [`CS-4`](#cs-4--the-five-second-dns-stalls) | Courier ETAs occasionally take exactly 5 seconds longer | parallel DNS queries racing in conntrack | `D-01`, `D-02`, `D-06`, `L-01` (ruled out) |
| [`CS-5`](#cs-5--an-intermediate-ca-rotation-in-use1-pci) | Payment authorizations fail from one US cluster only | a trust bundle that never reached `use1-prod-b` | `X-03`, `M-09`, `T-02` |
| [`CS-6`](#cs-6--the-failover-that-made-things-worse) | Moving traffic away from a sick cluster takes down the healthy one | retries at several layers on a cluster with 83% headroom | `R-05`, `M-03`, `N-08`, `R-02` |
| [`CS-7`](#cs-7--the-deleted-cluster-that-kept-receiving-traffic) | A failover game day sends a third of the failed-over calls into timeouts | a decommissioned cluster still present in every istiod | `G-03`, `T-03`, `R-06` |
| [`CS-8`](#cs-8--default-deny-breaks-dns-in-one-namespace-of-one-cluster) | Coupons stop being applied in the EU; dashboards show no errors | a default-deny policy without DNS or metrics rules | `F-01`, `D-04`, `F-07`, `O-01` |

Scenario links: [`P-…`](03-pod-networking-and-the-cni.md),
[`S-…`](04-services-kube-proxy-and-ebpf-dataplanes.md), [`D-…`](05-dns-inside-the-cluster.md),
[`N-…`](06-ingress-gateway-api-and-north-south-traffic.md),
[`F-…`](07-network-policy-and-egress.md), [`M-…`](08-service-mesh-mtls-and-l7-traffic.md),
[`T-…`](09-why-multiple-clusters-and-the-topologies.md),
[`G-…`](10-cross-cluster-service-discovery.md),
[`X-…`](11-cross-cluster-connectivity-gateways-and-identity.md),
[`R-…`](12-multi-cluster-traffic-failover-and-locality.md),
[`L-…`](02-the-linux-networking-underneath.md),
[`O-…`](16-failure-modes-and-the-operations-playbook.md).

---

## CS-1 · Promo-night failover: one zone runs out of pod addresses

**Scenarios:** [`P-01`](03-pod-networking-and-the-cni.md),
[`P-02`](03-pod-networking-and-the-cni.md),
[`R-02`](12-multi-cluster-traffic-failover-and-locality.md),
[`N-08`](06-ingress-gateway-api-and-north-south-traffic.md).

### Context

A Friday evening promotion ("free delivery on every order over $30") was expected to push US traffic
to its normal peak of **27,000 requests/s** a little earlier than usual. At 22:41 UTC a change to
`use1-prod-a`'s ingress gateway configuration referenced a TLS certificate secret that did not exist
in that cluster (scenario `N-07` — the same change had been tested in `use1-prod-b`, where the
secret did exist). Every gateway pod in `use1-prod-a` started failing the ALB's health check.

The playbook said: when one US cluster's front door is broken, set its Route 53 weight to zero and
let the other cluster carry all of the US. Doc 01 had derived what that means for `use1-prod-b`:
its pods can absorb 22,500 of the 27,000 requests per second immediately (83%), and autoscaling
needs about four minutes to double the fleet from 150 to 300 nodes. Nobody had derived what the
doubling does to pod addresses at full peak — the 2026 game day had been run at 60% of peak.

### Timeline

| Time (UTC) | Event |
|---|---|
| 22:41 | Gateway configuration change applied to `use1-prod-a`; gateway pods begin failing health checks |
| 22:42 | ALB health checks fail; `use1-prod-a` requests start returning `503` from the ALB |
| 22:43 | Route 53 marks `use1-prod-a` unhealthy (3 × 10 s); on-call also sets its weight to 0 |
| 22:44 | `use1-prod-b` CPU at about 100% on the busiest services; HPAs raise replica counts |
| 22:46 | Karpenter launches nodes; they join and turn `Ready` |
| 22:48 | Pod count rising; error rate at the edge falling as new pods become ready |
| 22:51 | Error rate stops falling at about 2%; around 2,000 pods still `ContainerCreating` |
| 22:58 | On-call cordons and deletes the stuck nodes "to force Karpenter to try again" |
| 23:03 | Replacement nodes come up — in `use1-az4` again; pending pods rise further |
| 23:09 | Platform engineer identifies the `use1-az4` pod subnet as full |
| 23:14 | Gateway secret fixed in `use1-prod-a`; its weight restored to 50 |
| 23:19 | Load halves on `use1-prod-b`; pending pods are no longer needed; errors at baseline |

### The flow and the hop ladder

The failing "flow" here was not a request — it was a pod starting. The doc 13 method still applies:
write down what should happen and check each step.

**Flow:** a new `checkout-svc` pod, scheduled on node `ip-10-20-147-9` in `use1-prod-b`, zone
`use1-az4`, should get an address from the pod subnet for `use1-az4`, start its sidecar and app,
pass readiness, and join the EndpointSlice.

| Hop | Question | What it showed |
|---|---|---|
| Scheduling | Was the pod assigned a node? | Yes — `kubectl get pod -o wide` shows a node |
| Node health | Is the node `Ready`? | Yes |
| Sandbox creation | Did the pod's network namespace get set up? | **No** — events: `failed to setup network for sandbox ... failed to assign an IP address to container` |
| CNI agent | Is `aws-node` running on that node? | Yes, running, not restarting (rules out `P-03`) |
| IPAM | Does the node have prefixes? | **No** — `ipamd` log: `InsufficientCidrBlocks` when allocating a prefix |

```bash
kubectl --context use1-prod-b -n checkout describe pod checkout-svc-7c9f8-xk2lp | tail -5
kubectl --context use1-prod-b -n kube-system logs ds/aws-node -c aws-node --tail=50 | grep -i -E 'insufficient|prefix'
aws ec2 describe-subnets --region us-east-1 \
  --filters Name=tag:copperline/pod-subnet,Values=use1-prod-b \
  --query 'Subnets[].{az:AvailabilityZoneId,cidr:CidrBlock,free:AvailableIpAddressCount}' --output table
```

The last command was the turning point. It showed three pod subnets, one per zone, and two of them
had thousands of free addresses. The `use1-az4` subnet reported **38 free addresses** — and fewer
than 16 of them were contiguous and aligned, so not one more /28 prefix could be carved out.

The hop ladder diverged at **sandbox creation on nodes in one zone**. Every hop before it was
healthy; every node in the other two zones was healthy.

### The control-plane question

*What told the CNI on these nodes that there would be addresses?* Nothing did — and that was the
point. The scheduler, Karpenter and the HPA are each control planes, and none of them knows that
pod addresses are a per-zone resource:

- The **HPA** decided how many pods were needed (correctly).
- **Karpenter** decided where to launch nodes based on price and instance availability. Spot capacity
  was cheapest in `use1-az4`, so it put **45%** of the new nodes there — the same skew doc 01 recorded
  from the game day.
- The **scheduler** placed pods on `Ready` nodes with free CPU and memory. A node with no addresses
  has plenty of free CPU and memory, so it looked like the best target of all.

The arithmetic, from doc 01:

```
Nodes after doubling:                 300
Nodes in use1-az4 (45%):              300 × 0.45                      = 135
Prefixes per node:                    4 for 64 pods + 1 warm          = 5
Prefixes needed in use1-az4:          135 × 5                         = 675
Usable prefixes in a /19:                                               510
Nodes the zone can serve:             510 ÷ 5                         = 102
Nodes with no addresses:              135 − 102                       = 33
Pods that cannot start:               33 × 64                         ≈ 2,100
```

### Root cause

Two things combined. First, the per-zone address budget (`P-01`): the /19 per zone was sized for
normal peak (49% full) and was 98% full even with a perfectly even failover. Second, the zone skew
of Karpenter's placement turned "98% full" into "132% needed" in one zone (675 ÷ 510).

There was a third, smaller factor that explained why the subnet reported 38 free addresses rather
than zero: **fragmentation** (`P-02`). An earlier, non-prefix node group had left individual secondary
addresses scattered through the subnet. Each one stranded the /28 it sat in. The team later counted
**six** stranded prefixes (introduced here) — another 6 × 16 = 96 addresses that existed but could
not be handed out as prefixes.

The capacity effect follows from doc 01's failover numbers (`R-02`). Of the 300 nodes needed, 267
were usable:

```
Usable pods:            267 nodes × 64                              = 17,088
Pods needed:            300 × 64                                    = 19,200
Share of capacity:      17,088 ÷ 19,200                             ≈ 89%
```

An 89% fleet at a 60% CPU target is not, by itself, fatal — the running pods would sit at about
60% ÷ 0.89 ≈ 67% CPU. What made it hurt was *where* the missing pods were. The services that scaled
last — including the 24-pod `istio-ingressgateway` (`N-08`), whose HPA added gateway pods after the
application pods — had a large share of their new pods on the address-less nodes, so the gateway
tier stayed near saturation and returned errors at the front door.

### Recovery, and what made it worse

At 22:58 on-call cordoned and deleted the 33 stuck nodes, reasoning that Karpenter would replace
them "somewhere healthier". **It replaced them in `use1-az4` again**, because nothing in Karpenter's
decision had changed: that zone was still the cheapest. Worse, the deleted nodes had also been running
a few hundred pods that *had* started earlier (before the subnet filled), and those were rescheduled
— onto the new address-less nodes. Pending pods rose from about 2,100 to about 2,400.

What would have worked within minutes, in order of speed:

1. **Restore the failed cluster.** Fixing the secret in `use1-prod-a` halved the load, which is what
   actually ended the incident at 23:19.
2. **Release the warm prefixes.** Shrinking the CNI's warm pool so that a node stops holding a
   spare prefix frees one prefix on every node in the zone. (In the VPC CNI the `WARM_IP_TARGET` and
   `MINIMUM_IP_TARGET` settings override `WARM_PREFIX_TARGET`; check the CNI documentation for the
   combination that holds no spare prefix in your version, and test it before you need it.) If each
   node keeps only the 4 prefixes its 64 pods use:

   ```
   Prefixes freed in use1-az4:   102 nodes × 1                     = 102
   Prefixes per node afterwards: 4
   Nodes the zone can serve:     510 ÷ 4                           = 127
   Still without addresses:      135 − 127                         = 8
   ```

   ⚠️ Changing the DaemonSet's environment restarts `aws-node` on every node. Running pods keep
   their networking, but new pods cannot be set up on a node while its agent restarts. Roll it with
   a small `maxUnavailable`, not all at once.
3. **Stop new nodes going to that zone.** Adding a requirement to the Karpenter NodePool that
   excludes `use1-az4` for the rest of the incident sends the remaining scale-out to the two zones
   with free prefixes.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| New pod subnets: a /18 per zone from a second secondary range (`100.65.0.0/16`), new ENIConfigs | 1,022 usable prefixes per zone → 204 nodes per zone at 5 prefixes; a 45% skew of 300 nodes (135) fits with 69 nodes to spare | an afternoon of work and a node-group roll; addresses are free |
| Zone topology spread on every Deployment (`topologySpreadConstraints`, `maxSkew: 1` on `topology.kubernetes.io/zone`, `whenUnsatisfiable: ScheduleAnyway`) | Karpenter launches nodes to satisfy the spread, so new nodes follow pods across zones | some scale-out lands on more expensive capacity |
| An alert on **free prefixes per zone** (not free addresses per cluster), at 70% | the warning arrives on the first game day instead of the first outage | one CloudWatch metric math expression per subnet |
| Failover game days run **at peak** load, quarterly | finds the next per-zone limit before customers do | about four minutes of reduced capacity per test, on purpose |

The /18 arithmetic: a /18 holds 16,384 addresses, which is 1,024 prefixes of 16, minus the two that
contain reserved addresses — **1,022 usable** — and 1,022 ÷ 5 = 204 nodes per zone.

### What a staff engineer would have asked first

> "Which zone are the stuck pods in?"

The moment the answer is "one zone", the search space collapses from "the CNI is broken" to
"something per-zone ran out", and the per-zone resources are a short list: subnet addresses,
capacity of an instance type, a zonal load balancer node. The question that would have prevented
the incident is the one doc 01 asks: *"does the address plan survive a doubling with the measured
zone skew, not the ideal one?"*

---

## CS-2 · The EU checkout that hung only for large baskets

**Scenarios:** [`X-02`](11-cross-cluster-connectivity-gateways-and-identity.md),
[`P-04`](03-pod-networking-and-the-cni.md).

### Context

Doc 01 recorded two numbers that had been true since the clusters were built: every node and pod in
a Copperline VPC uses an MTU of **9,001 bytes**, and traffic crossing a Transit Gateway can carry at
most **8,500 bytes** per packet. For a year this did not matter, because the only steady
cross-region flow was EU checkout calling `payments-api` in `use1-pci`, and those calls are small:
about 6 KB for request and response together, so no single packet came close to 8,500 bytes.

Doc 01 also recorded that `catalog-read` — product listings with no personal data — is one of the few
EU services allowed to fail over to the US.

### Timeline

| Time (UTC) | Event |
|---|---|
| 17:40 | `catalog-read` deploy in `euw1-prod-a` ships a bad cache configuration; pods return `500` |
| 17:41 | Callers' outlier detection ejects the EU `catalog-read` endpoints (5 consecutive errors) |
| 17:41 | Istio locality failover sends EU `catalog-read` calls to `use1-prod-a` and `use1-prod-b` |
| 17:42 | EU checkout timeouts begin: `checkout-svc` → `catalog-read` returns `504`, flag `UT` |
| 17:55 | On-call notices the errors only affect checkouts with many items |
| 18:20 | Packet capture shows a large segment retransmitted repeatedly and never acknowledged |
| 18:24 | `catalog-read` rolled back in the EU; calls stay local; timeouts stop |
| next day | MTU fix rolled to all four clusters |

### The flow and the hop ladder

**Flow:** `checkout-svc` in `euw1-prod-a` → `catalog-read` (failed over to `use1-prod-a`), TCP 8080
inside mTLS, through `use1-prod-a`'s east-west gateway on port 15443. The checkout step "re-price the
basket" sends the basket's SKUs and receives a priced line for each.

The first useful observation came from the access logs, not from a command: the failures were not
random. Checkouts with fewer than about 55 items succeeded; larger ones timed out after the route's
15-second timeout. Doc 13 calls this a **discriminating attribute** — a property of the request
that perfectly separates failures from successes — and size-dependent failure is the classic
signature of an MTU problem.

| Hop | Question | What it showed |
|---|---|---|
| Name resolution | Does `catalog-read.catalog.svc.cluster.local` resolve in the EU pod? | Yes (sidecar DNS proxy) |
| Local sidecar | Does the client's Envoy have US endpoints for `catalog-read`? | Yes — two remote networks, via their east-west gateways |
| Connection | Does the TCP and mTLS handshake to the US gateway complete? | **Yes** — even for failing requests |
| Request | Does the request reach the US `catalog-read` pod? | **Yes** — the US pod logs a `200` in 9 ms |
| Response | Does the response reach the EU sidecar? | **No**, for large responses — retransmissions, then the 15 s timeout |

```bash
# On the EU client's node, inside the checkout pod's network namespace (doc 14 shows how to enter it)
tcpdump -ni eth0 'host 10.10.64.21 and tcp port 15443' -c 200
```

The capture showed the handshake completing with large MSS values on both sides (each end advertised
8,949 bytes, which is 9,001 minus 52 bytes of IP and TCP headers with timestamps). Small responses
arrived as single packets well under 8,500 bytes. Large responses showed the US side sending a
9,001-byte packet, never acknowledged, retransmitted with exponential backoff until the EU side gave
up — and **no ICMP "fragmentation needed" message arrived**.

### Confirm it: measure the path

From a node in `euw1-prod-a` to a node in `use1-prod-a` (both have security groups allowing ICMP
echo from the other VPC's node range):

```bash
ping -M do -s 8472 -c 3 10.10.64.21     # 8,472 + 28 bytes of headers = 8,500: replies
ping -M do -s 8473 -c 3 10.10.64.21     # 8,501 bytes: 100% loss, and no "Frag needed" message
```

`-M do` sets the "don't fragment" bit; `-s` is the payload size, and 28 bytes of IP and ICMP headers
are added. The largest packet that crossed was exactly **8,500 bytes**, and the larger one vanished
silently. That is a Path MTU black hole: the path is smaller than the endpoints believe, and the
message that would tell them is not arriving.

Why only large baskets, in numbers. Each priced line in the response is about 150 bytes (introduced
here, from sampled responses), plus about 400 bytes of headers and envelope:

```
Largest TCP payload in a packet that fits 8,500 bytes:   8,500 − 52    = 8,448 bytes
Lines that fit:                     (8,448 − 400) ÷ 150               ≈ 53 lines
```

A basket with more than about 53 lines produced a response that the sender put into at least one
full-sized 9,001-byte packet, and that packet could not cross. That matched the "about 55 items"
boundary on-call had seen in the logs (the exact figure moves with TLS record overhead and SKU name
lengths).

### The control-plane question

*What told the sender its packets could be 9,001 bytes?* The interface MTU, set by the VPC CNI on
every pod and node interface — a choice that is correct inside one VPC and wrong for any path that
leaves it. *What should have corrected it?* Path MTU Discovery, which depends on an ICMP message that
never arrived. No component in the path was misconfigured in isolation; the defaults of three
different systems (the CNI's 9,001, the Transit Gateway's 8,500, and the absence of a returned ICMP
message) disagreed.

### Root cause

A Path MTU black hole on the inter-region path (`X-02`), the cross-cluster form of the in-cluster MTU
mismatch (`P-04`). It had existed since the Transit Gateway peering was built. It surfaced only when
a failover put a flow with large responses onto that path for the first time — which is why the
payments flow, with its small messages, had never shown it.

### Recovery

Rolling back the EU `catalog-read` deploy stopped the failover, which stopped the large responses
from crossing the Atlantic. That was the right first move: it removed the trigger without touching
the network during the incident (`O-05`).

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| Set the pod and node MTU to **8,500** in all three VPC CNI clusters (`AWS_VPC_ENI_MTU=8500`) and the equivalent `mtu` setting in Cilium for `use1-pci` | every packet fits every Copperline path; no reliance on ICMP | 501 bytes less per full packet: about 0.06 percentage points of extra header overhead, which nobody can measure |
| As a belt-and-braces measure, allow inbound ICMP type 3 code 4 ("fragmentation needed") in every node security group | Path MTU Discovery works wherever a device does send the message | one security-group rule per cluster |
| A synthetic check that sends a 12 KB request and receives a 12 KB response across every cross-cluster pair, every minute | the next path with a smaller MTU is found by a probe, not by customers | 12 probe pairs |
| Add "maximum packet size end to end" to the new-cross-cluster-flow checklist (doc 19) | the question is asked at design time | none |

The overhead arithmetic: a 9,001-byte packet carries 8,949 bytes of payload behind 52 bytes of
headers (0.58% overhead); an 8,500-byte packet carries 8,448 behind the same 52 (0.61%). The
difference is about 0.03 percentage points on each side of the connection — far below anything
measurable.

### What a staff engineer would have asked first

> "Do the failures depend on the size of the request or the response?"

Size-dependent failure has a very short list of causes — MTU, a body-size limit in a proxy, or a
buffer limit — and only MTU produces a *hang* rather than an error. The second question, "when did
this flow start crossing a new network path?", points straight at the failover.

---

## CS-3 · Errors on every deploy, in one cluster only

**Scenarios:** [`N-02`](06-ingress-gateway-api-and-north-south-traffic.md),
[`S-03`](04-services-kube-proxy-and-ebpf-dataplanes.md),
[`M-01`](08-service-mesh-mtls-and-l7-traffic.md),
[`O-01`](16-failure-modes-and-the-operations-playbook.md).

### Context

Copperline's deploy dashboard showed a small, regular pattern: every rolling deploy of a busy service
in `use1-prod-b` produced a burst of `503`s at that service's callers, lasting about as long as the
deploy. The same deploy of the same image in `use1-prod-a`, minutes earlier, produced none. Teams had
learned to ignore it ("prod-b is just noisier"). It became an incident when a `catalog-svc` deploy
coincided with peak traffic and the burst tripped the checkout error-rate alert.

### Timeline

| Time (UTC) | Event |
|---|---|
| 23:02 | `catalog-svc` rolling deploy starts in `use1-prod-a`; no errors |
| 23:09 | Same deploy starts in `use1-prod-b` |
| 23:09–23:16 | Callers of `catalog-svc` in `use1-prod-b` see `503` with flags `UF` and `URX`; checkout alert fires |
| 23:30 | Deploy diff between clusters shows identical manifests in Git |
| 23:52 | Comparing the *live* pods shows a `preStop` hook in `use1-prod-a` that is not in Git |
| next week | Source of the hook found: a cluster-wide mutation policy applied by hand to `use1-prod-a` five months earlier |

### The flow and the hop ladder

**Flow:** `checkout-svc` in `use1-prod-b` → `catalog-svc` in `use1-prod-b`, HTTP on port 8080, mTLS
between sidecars, during a rolling deploy of `catalog-svc`.

`catalog-svc` runs **180 pods** in each US cluster and receives about **9,000 calls/s** from its
callers (both introduced here), so each pod receives:

```
Calls per pod:      9,000 ÷ 180                                       = 50 /s
```

The deploy uses `maxSurge: 25%`, so batches of 45 pods are replaced at a time.

| Hop | Question | What it showed |
|---|---|---|
| Caller's sidecar | What does the caller's Envoy say about the failures? | `503`, flags `UF` (upstream connection failure) and `URX` (retry limit reached) |
| Endpoints | When a pod terminates, how quickly does it leave the caller's endpoint list? | 2–4 s after `SIGTERM` (EndpointSlice update, then istiod push) |
| Dying pod | What does the pod do in those 2–4 s? | **`use1-prod-b`: refuses connections immediately. `use1-prod-a`: keeps serving for 10 s.** |

The divergence was at the destination pod's behaviour during termination — and it differed between
clusters even though the manifests in Git were identical.

```bash
for c in use1-prod-a use1-prod-b; do
  echo "== $c"
  kubectl --context $c -n catalog get pod -l app=catalog-svc -o jsonpath='{.items[0].spec.containers[?(@.name=="catalog-svc")].lifecycle}'; echo
done
```

In `use1-prod-a` the live pod had `preStop: exec: sleep 10`. In `use1-prod-b` it had nothing.

### The mechanism, in order

When Kubernetes deletes a pod, two things start **at the same moment** and run independently
(`S-03`):

1. The kubelet runs the `preStop` hook, if any, then sends `SIGTERM` to the containers.
2. The EndpointSlice controller marks the endpoint as terminating; kube-proxy on every node and
   istiod (and from it, every sidecar in all four clusters) remove it from their lists.

Step 2 takes time to reach every caller — Copperline measured **2 to 4 seconds** for the sidecars to
stop sending new requests. In `use1-prod-b`, with no `preStop` hook, `catalog-svc` (a Go service
that calls `server.Shutdown` on `SIGTERM`) closed its listener within milliseconds, while callers
were still sending it new requests for about 3 more seconds. The sidecar's inbound side forwarded
those requests to a closed port and they failed (`M-01` covers the related ordering problem between
the sidecar and the application).

How many requests that affects per deploy:

```
Requests sent to one dying pod after it closed:   50 /s × 3 s                    = 150
Envoy's default retries (2) rescue most of them. A retry fails only if it also
lands on a dying pod. With 45 of 180 pods terminating, that chance is 25%:
Both retries also fail:                            0.25 × 0.25                    ≈ 6%
Failed requests per dying pod:                     150 × 0.06                     ≈ 9
Failed requests per deploy:                        180 pods × 9                   ≈ 1,600
```

At peak that is enough to cross the checkout alert threshold. The same deploy also replaced pods of
the `istio-ingressgateway` on other days; there, without a `preStop` delay, the gateway pod exited
before the ALB stopped sending it requests, producing `502`s at the front door (`N-02`).

### The control-plane question

*Who told the `use1-prod-a` pods to sleep 10 seconds before stopping?* Not their Deployment. The team
found a Kyverno `ClusterPolicy` named `add-prestop-sleep` in `use1-prod-a` only, which mutated every
new pod to add the hook. It had been applied with `kubectl apply` during an incident five months
earlier, "to be added to the GitOps repository later". It never was.

```bash
for c in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  echo "== $c"; kubectl --context $c get clusterpolicy -o name
done
```

### Root cause

A fix applied to one cluster only (`O-01`). The underlying mechanism — endpoint removal is
asynchronous to process shutdown (`S-03`) — is present in every cluster; one cluster had a mitigation
and three did not.

### Recovery

None was needed beyond waiting for the deploy to finish; the errors stop when the rollout does. The
useful action during the incident was to **pause the rollout** (`kubectl --context use1-prod-b -n
catalog rollout pause deploy/catalog-svc`), which stops new batches of dying pods.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| Put the mutation policy in Git and apply it to all four clusters | the same shutdown behaviour everywhere | adds 10 s to every pod's termination; `terminationGracePeriodSeconds` must exceed 10 s plus the app's drain time |
| Better still, implement the delay in the applications' shutdown code: on `SIGTERM`, keep serving for 10 s, then stop accepting, then drain | correct even without the policy | a change in each service's framework library — Copperline has four languages |
| A nightly job that compares cluster-scoped objects (policies, webhooks, mesh configuration) across all four clusters and reports differences | the next one-cluster fix is found in a day, not five months | one CronJob and a diff report |
| Treat "prod-b is noisier" as a finding, not a fact | — | — |

The deploy-time arithmetic after the fix: the endpoint is gone from every caller after 4 s at
worst, and the pod keeps serving until 10 s, so the number of requests sent to a closed port drops
to zero, with 6 s of margin.

### What a staff engineer would have asked first

> "What is different about the live objects in the two clusters — not the Git repository, the live
> pods?"

When the same change behaves differently in two clusters, the difference is in the clusters. Compare
what is running, including everything that mutates it on the way in (admission webhooks, policies,
mesh injection templates).

---

## CS-4 · The five-second DNS stalls

**Scenarios:** [`D-01`](05-dns-inside-the-cluster.md), [`D-02`](05-dns-inside-the-cluster.md),
[`D-06`](05-dns-inside-the-cluster.md), [`L-01`](02-the-linux-networking-underneath.md) (ruled out),
and [`O-03`](16-failure-modes-and-the-operations-playbook.md) during recovery.

### Context

The courier app shows an estimated arrival time for every job, computed by `eta-svc`, which calls the
external partner `api.partner-maps.example` **2,400 times per second** per US cluster at peak (doc
01). For months, `eta-svc`'s HTTP client reused connections, so it resolved the partner's name about
once per connection — a handful of lookups per second.

A library upgrade changed that. The new HTTP client version, with its default settings, closed each
connection after the response, so **every call opened a new connection and performed a new DNS
lookup**: 2,400 lookups per second from `eta-svc` alone.

### Timeline

| Time (UTC) | Event |
|---|---|
| Tue 15:00 | `eta-svc` with the upgraded library deployed to both US clusters |
| Tue 23:00 | US peak; courier ETA p99 jumps from 260 ms to **5.2 s**; p50 unchanged |
| Tue 23:20 | Latency histogram shows a sharp cluster of requests at just over 5 seconds |
| Tue 23:35 | On-call restarts CoreDNS in all three general clusters "to clear DNS" |
| Tue 23:36–23:37 | External names fail in all three clusters (`SERVFAIL`); SQS consumers error |
| Tue 23:38 | Restart complete; failures stop; 5-second stalls continue |
| Wed 10:00 | Root cause found from `conntrack -S` counters |

### The flow and the hop ladder

**Flow:** `eta-svc` in `use1-prod-a` → `api.partner-maps.example` (external), first a DNS lookup
through the sidecar's DNS proxy and CoreDNS, then HTTPS through the NAT gateway.

The shape of the latency was the first clue. A stall of **exactly** 5 seconds (plus the normal call
time) is not congestion — congestion produces a smear of latencies. A fixed 5 seconds is a timer, and
5 seconds is the default DNS timeout of the C library resolver (`options timeout:5`, unchanged in
Copperline's pods).

| Hop | Question | What it showed |
|---|---|---|
| Partner API | Is the partner slow? | No — partner-side latency (from the sidecar's upstream timing) is 180 ms throughout |
| Connection | Are new connections slow to open? | No — TCP connect is under 2 ms to the NAT gateway |
| DNS lookup | How long do lookups take from inside the pod? | Usually under 2 ms; about 1 lookup in 100 takes 5.0 s |
| CoreDNS | Is CoreDNS slow or failing? | No — CoreDNS's own request-duration histogram shows no 5 s entries |
| Node conntrack | Is the conntrack table full (`L-01`)? | **No** — 31% full on the busiest node; ruled out |
| Node conntrack statistics | Is conntrack failing to insert entries? | **Yes** — `insert_failed` climbing on nodes running `eta-svc` |

```bash
# Node debugging: a privileged debug pod on the node, sharing the host's network namespace
kubectl --context use1-prod-a debug node/ip-10-10-88-14 -it --image=nicolaka/netshoot -- \
  sh -c 'conntrack -S | awk "{print \$1, \$6, \$7}"; cat /proc/sys/net/netfilter/nf_conntrack_count'
```

The divergence was between the client and CoreDNS: the query left the pod, and in a small fraction
of cases never reached CoreDNS — while CoreDNS itself never saw a slow request. Lost packets with a
rising `insert_failed` counter is the signature of the **conntrack race on parallel UDP queries**
(`D-02`).

### The mechanism

The C library resolver sends the `A` and `AAAA` queries for a name **at the same time, from the same
socket** — so both packets have the same source address and port and the same destination (the
CoreDNS ClusterIP). On the node, kube-proxy's rules rewrite the ClusterIP to a CoreDNS pod address,
and conntrack must create an entry for the "connection". When two packets of a new, identical flow
arrive at almost the same instant on different CPUs, both try to create the entry; one wins, and the
other packet is **dropped** with `insert_failed`. The resolver waits its full 5-second timeout for the
missing answer, then retries.

`ndots:5` (`D-01`) multiplied the exposure. `api.partner-maps.example` has two dots, so each lookup
tries four search suffixes before the real name — **five** pairs of parallel `A`/`AAAA` queries, each
a chance to lose the race. From the conntrack counters, Copperline measured a loss rate of about
**0.2% per pair** on `eta-svc`'s nodes at peak (introduced here). So:

```
Chance that one lookup stalls:        5 pairs × 0.002                  ≈ 1%
Lookups per second, after upgrade:                                       2,400
Stalled lookups per second:           2,400 × 0.01                     ≈ 24
```

One percent of calls stalled — exactly the shape seen: p50 unaffected, p99 at 5 seconds. Before the
upgrade the same race existed, but `eta-svc` made only a few lookups per second, so a stall happened
a few times an hour and disappeared into the noise.

### Recovery, and what made it worse

At 23:35 on-call ran a rolling restart of CoreDNS in all three general clusters at once (`O-03`). This
could not help — CoreDNS was not the failing hop — and it caused a separate failure: every restarted
CoreDNS pod started with an empty cache, so for the first seconds every external name and every
doomed `…ec2.internal` search attempt went upstream. Doc 01 derived what that does to the VPC
resolver's per-interface limit (`D-06`):

```
Upstream queries per CoreDNS pod, cache empty:   6,560 ÷ 6             ≈ 1,093 /s
Limit per network interface:                                              1,024 /s
```

— and that was *before* `eta-svc`'s extra 2,400 lookups per second, each adding four upstream queries
until the partner's name was cached. For about a minute the VPC resolver dropped the excess, external
names returned `SERVFAIL`, and services that call SQS and DynamoDB logged errors in all three
clusters. The stalls themselves continued unchanged.

The right recovery during the incident was to roll back `eta-svc` to the previous library version,
which restored connection reuse and brought `eta-svc`'s lookups back to a few per second.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| Configure the HTTP client explicitly: keep-alive on, pool size set, idle timeout 90 s | lookups return to a few per second; also 2,400 fewer TLS handshakes per second to the partner | a code change, and a lint rule that flags unconfigured HTTP clients |
| `dnsConfig` on all pods: `ndots: 2`, and `single-request-reopen` | one pair per external lookup instead of five; A and AAAA from different sockets, so they never race in conntrack | names with two or more dots are no longer tried with search suffixes — teams must use full names for cross-namespace calls with 2+ dots (rare at Copperline) |
| NodeLocal DNSCache on every node | queries go to a cache on the node's own link-local address, with conntrack disabled for that traffic; the race disappears; upstream load is spread over 150 caches instead of 6 CoreDNS pods | one small DaemonSet per cluster; another component to monitor (`D-07`) |
| Alert on `insert_failed` rate per node | the next race is visible as a number, not as a latency mystery | one node-exporter or eBPF metric |
| Restart shared components one cluster at a time, never all at once | a mistaken restart affects one cluster, not three | slower recovery actions, by design |

The effect of `ndots: 2` alone on the stall rate:

```
Pairs per lookup:                    1 (the name has 2 dots, so it is tried as written first)
Stall chance per lookup:             1 × 0.002                         = 0.2%
```

Combined with `single-request-reopen` or NodeLocal DNSCache, the race no longer applies at all.

### What a staff engineer would have asked first

> "Is the extra latency a fixed amount?"

A fixed delay is a timer, and the request path has only a few timers: DNS timeout (5 s),
TCP SYN retransmission (1 s, then 3 s), and whatever timeouts the application and mesh set. The
second question — "what changed this week in the services that stall?" — finds the library upgrade.

---

## CS-5 · An intermediate CA rotation in `use1-pci`

**Scenarios:** [`X-03`](11-cross-cluster-connectivity-gateways-and-identity.md),
[`M-09`](08-service-mesh-mtls-and-l7-traffic.md),
[`T-02`](09-why-multiple-clusters-and-the-topologies.md), with
[`O-01`](16-failure-modes-and-the-operations-playbook.md) as the reason it reached production.

### Context

Doc 01 describes Copperline's certificate chain: one offline **root** in AWS Private CA signs one
**intermediate** per cluster; each cluster's istiod uses its intermediate to sign **24-hour** workload
certificates. Every sidecar trusts the root, so any workload can verify any other.

The root was approaching the end of its planned life, so the security team planned a root rotation in
three steps, in the order doc 11 recommends:

1. Distribute a **trust bundle containing both the old and the new root** to all four clusters.
2. Once every cluster trusts both, replace each cluster's intermediate with one signed by the **new**
   root, one cluster at a time.
3. After every workload certificate signed under the old root has expired (24 hours after the last
   step 2), remove the old root from the bundle.

Step 1 was a change in the GitOps repository, applied by each cluster's pipeline. `use1-pci` was the
first cluster scheduled for step 2.

### Timeline

| Time (UTC) | Event |
|---|---|
| Mon 14:00 | Step 1 merged; pipelines apply the dual-root bundle |
| Mon 14:06 | `use1-prod-a`, `euw1-prod-a`, `use1-pci` pipelines succeed. `use1-prod-b`'s fails on an unrelated validation error; the failure notification goes to a channel nobody watches |
| Tue 09:30 | Step 2 in `use1-pci`: new intermediate (signed by the new root) installed; istiod restarted |
| Tue 09:31 | New `use1-pci` workloads get certificates under the new root; existing ones keep old certificates until renewal |
| Tue 10:05 | `payments-api` deploy in `use1-pci` replaces all its pods — every pod now presents a new-root certificate |
| Tue 10:05 | Payment authorizations from `use1-prod-b` fail 100%; from `use1-prod-a` and the EU, 0% |
| Tue 10:12 | On-call sets `use1-prod-b`'s Route 53 weight to 0 |
| Tue 10:24 | Trust bundle applied to `use1-prod-b` by hand; istiod restarted there |
| Tue 10:31 | Sidecars in `use1-prod-b` have the dual-root bundle; authorizations succeed; weight restored |

### The flow and the hop ladder

**Flow:** `checkout-svc` in `use1-prod-b` → `payments-api` in `use1-pci`, port 8443, mTLS between
sidecars, through `use1-pci`'s east-west gateway on 15443.

The first observation was the discriminating attribute: **one source cluster** failed completely;
the others did not fail at all. That rules out anything in `use1-pci` alone and anything about the
destination's health.

| Hop | Question | What it showed |
|---|---|---|
| Name and endpoints | Does the `use1-prod-b` sidecar have `payments-api` endpoints? | Yes, via `use1-pci`'s gateway |
| Network | Does TCP reach the east-west gateway? | Yes — connection established |
| TLS handshake | Does the mTLS handshake complete? | **No** — the client sidecar rejects the server's certificate |

The client sidecar's access log carried the reason:

```
"POST /v1/authorize HTTP/1.1" 503 UF upstream_reset_before_response_started{connection_failure,
TLS_error:|268435581:SSL_routines:OPENSSL_internal:CERTIFICATE_VERIFY_FAILED:TLS_error_end}
```

Then the trust each side holds, compared directly:

```bash
istioctl --context use1-prod-b proxy-config secret deploy/checkout-svc -n checkout -o json \
  | jq -r '.dynamicActiveSecrets[] | select(.name=="ROOTCA")
           | .secret.validationContext.trustedCa.inlineBytes' \
  | base64 -d | grep -c 'BEGIN CERTIFICATE'
```

In `use1-prod-a` this printed `2` (both roots). In `use1-prod-b` it printed `1` (the old root only).

### The control-plane question

*What told `use1-prod-b`'s sidecars which roots to trust, and when?* istiod in `use1-prod-b`, from
the `cacerts` secret its pipeline maintains. The pipeline had failed on Monday, so `use1-prod-b`'s
istiod was still distributing the single old root — and nothing in the rotation runbook checked that
step 1 had actually reached every cluster before step 2 started.

### Root cause

A cross-cluster trust mismatch (`T-02`) created mid-rotation (`X-03`): `use1-pci`'s workloads moved to
certificates under the new root while one client cluster did not yet trust it. The failure appeared
not when the intermediate was replaced but when `payments-api`'s pods were *replaced* 35 minutes
later, because workload certificates change only on renewal or pod start (`M-09`). Had there been no
deploy, the failures would have grown gradually over the next 24 hours as certificates renewed — and
been much harder to recognise.

The impact, using a 10:00 UTC order rate of **5 orders/s** across the US (introduced here; 05:00 on
the US east coast):

```
Orders through use1-prod-b:        5 /s × 50%                       = 2.5 /s
Minutes until traffic moved:       10:05 → 10:12                    = 7 min
Failed checkouts:                  2.5 × 7 × 60                     ≈ 1,050
```

### Recovery

Moving `use1-prod-b`'s front-door traffic to `use1-prod-a` stopped the customer impact within the
Route 53 detection and TTL window. At 05:00 local time the load was well within one cluster's
capacity, so the failover itself was safe — a check on-call made explicitly before doing it, because
the same action at peak would have triggered `CS-6`'s problems. Then the missing bundle was applied.

⚠️ The tempting alternative — rolling `use1-pci` back to the old intermediate — would also have
worked for `use1-prod-b`, but `use1-pci`'s newly issued certificates would have stayed valid for up
to 24 hours under a root the rollback had just abandoned. Fixing the client side was the smaller
change.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| A gate in the rotation runbook: before step 2, query every cluster's sidecars for their trusted roots and require both | step 2 cannot start until step 1 is verified, not merely merged | one script, run by the person doing the rotation |
| Pipeline failures for cluster-scoped security configuration page the platform on-call | a failed apply is noticed in minutes | a little more paging |
| A continuous cross-cluster mTLS probe from every cluster to every other, alerting on handshake failure | mismatched trust is detected before a deploy turns it into an outage | 12 probe pairs, shared with `CS-2`'s size probe |
| Alert on the expiry of every intermediate and on the root-bundle fingerprint differing between clusters | the next difference is visible as a number | two metrics |

### What a staff engineer would have asked first

> "Which source clusters fail, and what is different about their trust bundle?"

Total failure from one source cluster and none from the others means the problem lives in the
relationship between that cluster and the destination. For mTLS, that relationship is exactly two
things: the server's certificate chain and the client's trusted roots.

---

## CS-6 · The failover that made things worse

**Scenarios:** [`R-05`](12-multi-cluster-traffic-failover-and-locality.md),
[`M-03`](08-service-mesh-mtls-and-l7-traffic.md),
[`N-08`](06-ingress-gateway-api-and-north-south-traffic.md),
[`R-02`](12-multi-cluster-traffic-failover-and-locality.md), with
[`R-03`](12-multi-cluster-traffic-failover-and-locality.md) during recovery.

### Context

`pricing-svc` computes the price of every item shown to a customer, including promotions. Each US
cluster runs **90 pods**, each rated for **150 calls/s** at 100% CPU, and at peak each cluster's
`pricing-svc` receives **9,000 calls/s** — 100 per pod, about two-thirds of capacity (all introduced
here):

```
pricing-svc capacity per cluster:   90 pods × 150 calls/s             = 13,500 calls/s
Normal peak demand per cluster:                                          9,000 calls/s
```

`pricing-svc` depends on a Redis cache in each cluster. Its route has Istio's default retry policy (2
retries, retrying on `503` among other conditions), and the main callers' own HTTP clients also retry
`503`s up to 2 times.

### Timeline

| Time (UTC) | Event |
|---|---|
| 23:04 | `use1-prod-a`'s Redis for pricing starts failing over between replicas; `pricing-svc` in `use1-prod-a` returns `503` on cache errors |
| 23:05 | Callers in `use1-prod-a` eject local `pricing-svc` endpoints (outlier detection); locality failover sends `use1-prod-a`'s pricing calls to `use1-prod-b` through the east-west gateways |
| 23:05 | `use1-prod-b`'s `pricing-svc` receives its own 9,000 calls/s plus `use1-prod-a`'s 9,000 |
| 23:06 | `use1-prod-b`'s `pricing-svc` saturates; returns `503`; retries multiply load |
| 23:07 | `use1-prod-a`'s Route 53 health check, which calls a deep endpoint that touches pricing, fails; front-door traffic moves to `use1-prod-b` |
| 23:08 | `use1-prod-b` now receives all US edge traffic **and** is already overloaded; its ingress gateways saturate |
| 23:09 | US-wide error rate 38% |
| 23:13 | On-call restores `use1-prod-a`'s weight to 50 "to spread the load"; `use1-prod-a`'s health check flips again |
| 23:13–23:21 | Traffic moves back and forth as health checks pass and fail |
| 23:21 | Redis in `use1-prod-a` stabilises; local endpoints return after ejection expires; errors fall |
| 23:27 | Error rate at baseline |

### The flow and the hop ladder

**Flow 1:** `catalog-svc` in `use1-prod-a` → `pricing-svc` (failed over to `use1-prod-b`), HTTP 8080,
through `use1-prod-b`'s east-west gateway. **Flow 2:** customers → `use1-prod-b` ALB → ingress gateway
→ `catalog-svc` in `use1-prod-b` → `pricing-svc` in `use1-prod-b`.

The investigation, done after the fact from metrics, walked the ladder for flow 2 and found every hop
healthy *except* `pricing-svc` in `use1-prod-b`, which was saturated. The question was why a service
with 50% spare capacity (13,500 versus 9,000) saturated.

### The mechanism, in three layers

**Layer 1 — the mesh moved one cluster's load to the other (`R-02`).** Locality failover worked
exactly as configured: when all local endpoints were ejected, it sent `use1-prod-a`'s calls to the
next locality, which was `use1-prod-b`. Nothing limited *how much* to send.

```
Demand on use1-prod-b's pricing-svc:   9,000 + 9,000                  = 18,000 calls/s
Capacity:                                                                13,500 calls/s
First-attempt rejection rate:           1 − 13,500 ÷ 18,000             = 25%
```

**Layer 2 — retries multiplied it (`R-05`, `M-03`).** Every rejected call is retried. With up to 2
retries at the sidecar, a fraction *r* rejected on each attempt produces a total load of
demand × (1 + r + r²). But the retries themselves raise the load, which raises *r*. Solving for the
point where the two agree:

```
Try load 24,000:  r = 1 − 13,500/24,000 = 0.44   →  18,000 × (1 + 0.44 + 0.19) ≈ 29,300
Try load 29,300:  r = 0.54                       →  18,000 × (1 + 0.54 + 0.29) ≈ 32,900
Try load 32,900:  r = 0.59                       →  18,000 × (1 + 0.59 + 0.35) ≈ 34,900
Try load 34,900:  r = 0.61                       →  18,000 × (1 + 0.61 + 0.38) ≈ 35,800
Settles near:                                                              ≈ 36,000 calls/s
```

Measured offered load peaked at about **34,000 calls/s** — close to the estimate (some callers had
given up). And this counts only the sidecar's retries; the callers' own client retries sit on top,
multiplying again whenever the sidecar gives up. An overloaded server also slows down, so its real
capacity under overload falls below 13,500 — the feedback that keeps the system overloaded after the
trigger is gone.

**Layer 3 — the front door moved too (`N-08`).** `use1-prod-a`'s Route 53 health check called a deep
endpoint that depended on pricing. When pricing failed there, the health check failed, and DNS moved
all US edge traffic to `use1-prod-b` — the cluster that was already overloaded. Its 24 ingress gateway
pods, sized for 13,500 requests/s, now received up to 27,000 plus client retries.

### Recovery, and what made it worse

At 23:13 on-call restored `use1-prod-a`'s weight to 50%, intending to spread load. But `use1-prod-a`'s
pricing was still failing, so its health check failed again, Route 53 moved traffic away again, and
the two clusters flapped for eight minutes (`R-03`). Each move also reset connection pools and TLS
sessions, adding handshake load on both clusters' gateways.

What would have helped, in order:

1. **Shed load at the overloaded service instead of moving more load to it.** Lower the retry attempts
   on the `pricing-svc` route to 0 for the duration (a single `VirtualService` change, applied to both
   clusters). This alone takes the load from about 36,000 back toward 18,000.
2. **Stop the cross-cluster failover for pricing**, so `use1-prod-a`'s callers fail fast and show a
   degraded page (prices from a stale cache) rather than overloading `use1-prod-b`.
3. **Leave DNS alone** while the back-end cause is unknown.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| Retries in one layer only: the sidecar, at most 1 retry, with a per-try timeout; application clients stop retrying `503` | worst-case multiplication of 2 instead of 9 | some transient failures that two layers of retries used to hide now reach users |
| Envoy retry budget (an `EnvoyFilter` setting `retry_budget` to 20% of active requests) on high-fan-in routes | retries can never exceed 20% extra load, whatever the error rate | an `EnvoyFilter` to maintain across Istio upgrades |
| Cross-cluster failover for `pricing-svc` limited to the share the other cluster can absorb — or disabled, with a degraded mode instead | one sick cluster cannot overload the healthy one | a product decision about stale prices |
| Shallow Route 53 health checks (does the ingress gateway answer?) rather than deep ones | DNS moves traffic only when the front door itself is down | a sick back end no longer triggers DNS failover — mesh failover must handle it |
| Size each US cluster's ingress gateways and `pricing-svc` for 27,000 edge requests/s at a 60% target, not 13,500 | true N+1 for the front door | double the gateway pods: 48 instead of 24 per cluster — a few nodes |

### What a staff engineer would have asked first

> "How much load does the healthy cluster receive after failover, including retries — and is that more
> than it can serve?"

Every failover is a capacity decision. If the answer is "more than it can serve", the right action is
to shed load, not to move it.

---

## CS-7 · The deleted cluster that kept receiving traffic

**Scenarios:** [`G-03`](10-cross-cluster-service-discovery.md),
[`T-03`](09-why-multiple-clusters-and-the-topologies.md),
[`R-06`](12-multi-cluster-traffic-failover-and-locality.md).

### Context

Until October 2026, Copperline ran a third US cluster, `use1-prod-c` (node range `10.50.0.0/16`,
introduced here), which carried a third of US traffic. It was decommissioned to save cost. The
decommissioning runbook:

1. Set its Route 53 weight to 0. *(Done.)*
2. Wait a week. *(Done.)*
3. Delete the EKS cluster, its VPC and its Transit Gateway attachment. *(Done.)*
4. Remove its remote secret from the other clusters' `istio-system` namespaces. *(Not done — the step
   was on a different team's checklist.)*

Because Route 53 no longer sent traffic to `use1-prod-c`, and its workloads had been receiving only
mesh traffic from the other clusters when their own endpoints failed, nothing appeared to break. The
problem was found eight weeks later, during a failover game day.

### Timeline

| Time (UTC) | Event |
|---|---|
| Oct 14 | `use1-prod-c` deleted; remote secrets remain in the other three clusters |
| Dec 9, 15:00 | Game day: inject a fault into `eta-svc` in `use1-prod-a` so that its callers eject every local endpoint |
| Dec 9, 15:01 | Expected: calls fail over to `use1-prod-b`. Observed: about one call in three times out after 10 s |
| Dec 9, 15:20 | Client sidecar's endpoint list for `eta-svc` shows endpoints on **two** remote networks: `net-use1-prod-b` and `net-use1-prod-c` |
| Dec 9, 15:35 | `net-use1-prod-c`'s gateway address is in `10.50.0.0/16` — a range with no route |
| Dec 9, 15:50 | Remote secret for `use1-prod-c` deleted from all three clusters; endpoints disappear |

### The flow and the hop ladder

**Flow:** `courier-gw` in `use1-prod-a` → `eta-svc` (failed over), HTTP 8080, through a remote
east-west gateway.

| Hop | Question | What it showed |
|---|---|---|
| Endpoints | Which endpoints does the client sidecar have? | Local ones (ejected), `use1-prod-b`'s (via its gateway) — **and `use1-prod-c`'s** (via `10.50.12.40:15443`) |
| Routing | Is `10.50.12.40` reachable? | **No** — no route in the Transit Gateway; connect attempts time out |
| Outlier detection | Is the dead gateway being ejected? | Yes, after 5 failures; then re-admitted after the ejection time, and the cycle repeats |

```bash
istioctl --context use1-prod-a proxy-config endpoints deploy/courier-gw -n courier \
  --cluster 'outbound|8080||eta-svc.eta.svc.cluster.local'
istioctl --context use1-prod-a remote-clusters
kubectl --context use1-prod-a -n istio-system get secrets -l istio/multiCluster=true
```

`istioctl remote-clusters` listed `use1-prod-c` with a sync status that was not `synced`, and the
istiod logs repeated an error resolving the deleted cluster's API server name.

### The control-plane question

*Who told `use1-prod-a`'s sidecars that `use1-prod-c` had `eta-svc` endpoints?* `use1-prod-a`'s
istiod, from the **last state it had seen** of `use1-prod-c` before its API server disappeared. In
the Istio versions Copperline ran, when istiod loses its watch on a remote cluster it keeps serving
the endpoints it last knew about rather than removing them (`G-03`), because removing all of a
cluster's endpoints on a temporary network blip would be worse. The same freeze happens to a **live**
cluster whose remote-secret credentials expire (`T-03`): istiod can no longer watch it, and its
endpoints stop changing — pods that die stay listed, and new pods never appear.

### Root cause

A decommissioned cluster was removed from the DNS layer of failover but not from the mesh layer
(`R-06`): the two layers disagreed about which clusters exist. In normal operation this was invisible,
because locality preference kept traffic local. It appeared only when traffic failed over, which is
exactly when a wrong endpoint list does the most harm.

How large the effect was. With local endpoints ejected, Istio spread failed-over calls across the
remaining localities — two networks of roughly equal weight:

```
Share of failed-over calls sent to use1-prod-c:   1 of 2 remote networks           ≈ 50% at first
```

Outlier detection then ejected the dead gateway after 5 consecutive failures, but re-admitted it after
its ejection time (30 s, growing with each ejection), and each readmission cost another 5 calls of 10
seconds each per client sidecar. Averaged over the game day's 20 minutes, about a third of failed-over
calls timed out — matching what was observed.

### Recovery

Deleting the remote secret from every cluster:

```bash
for c in use1-prod-a use1-prod-b euw1-prod-a use1-pci; do
  kubectl --context $c -n istio-system delete secret istio-remote-secret-use1-prod-c --ignore-not-found
done
```

istiod drops the cluster's endpoints within seconds of the secret's deletion, and pushes the change to
every sidecar.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| One decommissioning runbook owned by one team, with "remove from the mesh" **before** "delete the cluster" | the mesh never holds a frozen picture of a cluster | — |
| Alert when any remote cluster's sync status is not `synced` for more than 5 minutes (istiod exports per-remote-cluster metrics) | a lost watch — deleted cluster or expired token — becomes a page | one alert |
| Remote-secret tokens with a known expiry, rotated by automation, with an alert 14 days before expiry | `T-03` cannot happen silently; the review found `euw1-prod-a`'s token for `use1-pci` expiring in 9 days | a rotation job |
| Monthly failover game day per service tier | the next frozen or wrong endpoint list is found by a test | engineering time |

### What a staff engineer would have asked first

> "Which clusters does the mesh believe exist, and does that match the list DNS and the cloud account
> believe?"

There are at least three inventories of clusters — DNS records, cloud resources and mesh remote
secrets — and failover uses all three. If they disagree, one of the failover layers is wrong.

---

## CS-8 · Default-deny breaks DNS in one namespace of one cluster

**Scenarios:** [`F-01`](07-network-policy-and-egress.md), [`D-04`](05-dns-inside-the-cluster.md),
[`F-07`](07-network-policy-and-egress.md),
[`O-01`](16-failure-modes-and-the-operations-playbook.md), with
[`O-06`](16-failure-modes-and-the-operations-playbook.md) explaining the slow detection.

### Context

The security team began rolling out **default-deny NetworkPolicies** — "deny all traffic to and from
these pods except what is listed" — one namespace at a time, starting in `euw1-prod-a` as a canary.
The first namespace was `promotions`, which runs `promotions-svc`: it applies coupon codes during
checkout (synchronous, through the mesh) and consumes coupon-redemption events from an SQS queue
(asynchronous, to the AWS SQS endpoint over HTTPS).

The policy allowed ingress from the ingress gateway and from `checkout`, and egress to the `checkout`,
`catalog` and `istio-system` namespaces. It did not allow egress to CoreDNS in `kube-system`, and it
did not allow ingress from the `monitoring` namespace where Prometheus runs.

### Timeline

| Time (UTC) | Event |
|---|---|
| 10:20 | Default-deny policies applied to `promotions` in `euw1-prod-a` |
| 10:20 | Coupon application during checkout continues to work |
| 10:21 | `promotions-svc` SQS consumers start failing; redemption events accumulate |
| 10:21 | Prometheus scrapes of `promotions` pods start failing; their series go stale |
| 10:21–11:05 | Dashboards for `promotions` show **zero errors** in `euw1-prod-a` |
| 11:05 | Customer support reports EU customers whose coupons show "pending" |
| 11:07 | SQS queue-age metric (from CloudWatch, not Prometheus) shows a 46-minute backlog |
| 11:20 | Pod logs show `dial tcp: lookup sqs.eu-west-1.amazonaws.com: i/o timeout` |
| 11:24 | DNS egress rule added; backlog drains in about 4 minutes |

### The flow and the hop ladder

**Flow:** `promotions-svc` in `euw1-prod-a` → `sqs.eu-west-1.amazonaws.com` (external), DNS first,
then HTTPS through the NAT gateway.

| Hop | Question | What it showed |
|---|---|---|
| Application | What error does the client report? | DNS lookup `i/o timeout` for the SQS name |
| Sidecar DNS proxy | Does the sidecar answer mesh names? | **Yes** — `checkout-svc.checkout.svc.cluster.local` resolves |
| Sidecar to CoreDNS | Do non-mesh names, which the proxy forwards to CoreDNS, get answers? | **No** — every forwarded query times out |
| Policy | Is any policy selecting these pods, and does it allow UDP and TCP 53 to `kube-system`? | Policies select them; no rule allows DNS (`F-01`, `D-04`) |

```bash
kubectl --context euw1-prod-a -n promotions get networkpolicy
kubectl --context euw1-prod-a -n promotions exec deploy/promotions-svc -c istio-proxy -- \
  curl -s -o /dev/null -w '%{http_code}\n' --max-time 3 https://sqs.eu-west-1.amazonaws.com/
```

The partial failure is what made this confusing. Istio's DNS proxy, running inside the sidecar,
answers names of mesh services *from its own table* — so in-mesh calls kept working. Only names the
proxy does not know (anything outside the mesh) are forwarded to CoreDNS, and that forwarding is
traffic from the pod to `kube-system`, which the new policy denied.

### Why nobody saw it for 45 minutes

The same policy also denied ingress from the `monitoring` namespace (`F-07`). Prometheus could no
longer scrape the `promotions` pods' metrics, so the error counters simply stopped being collected.
A rate calculated over series that have stopped updating is not "high"; it is absent — and the
dashboard showed absent as zero. The fleet-wide dashboard summed all three general clusters, so the
loss of `euw1-prod-a`'s series lowered the totals slightly and raised no alarm (`O-06`). The
alert that eventually caught it came from CloudWatch's SQS metrics, which the policy could not block.

Backlog arithmetic. `promotions-svc` in the EU receives about **18 redemption events/s** at 10:30 UTC
(6 orders/s × 3 events per order, both introduced here), and drained them at **230 events/s** once
fixed (introduced here, the consumer's measured maximum):

```
Backlog at 11:24:      18 /s × 63 min × 60 s                          ≈ 68,000 events
Drain rate, net:       230 − 18                                       = 212 /s
Time to drain:         68,000 ÷ 212                                   ≈ 320 s, about 5 minutes
```

(The observed drain was about 4 minutes, because the arrival rate fell as the morning went on.)

### The control-plane question

*What told the CNI to drop this pod's DNS traffic?* Calico, programming the NetworkPolicy faithfully.
The instruction was wrong: the policy template the security team used had been written for
namespaces *without* the mesh, where the team had tested it — and in those namespaces they had also
missed DNS, but those services happened not to call external names.

### Root cause

The first policy that selects a pod flips it from "everything allowed" to "only what is listed"
(`F-01`). DNS and metrics scraping were not listed (`D-04`, `F-07`). The canary design — one namespace
in one cluster — was correct and limited the blast radius (`O-01` would have applied if the change had
then been copied by hand); what failed was that the canary's health was judged by metrics the canary
itself had switched off.

### Recovery

Adding one egress rule to the namespace's policy:

```yaml
- to:
  - namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: kube-system
    podSelector:
      matchLabels:
        k8s-app: kube-dns
  ports:
  - protocol: UDP
    port: 53
  - protocol: TCP
    port: 53
```

Note that the `namespaceSelector` and `podSelector` sit in the **same** list item, which means *both*
must match (`F-02`): CoreDNS pods, in `kube-system`. Written as two separate items, it would allow
egress to every pod in `kube-system` and to CoreDNS-labelled pods in every namespace.

### Prevention and its cost

| Change | What it buys | Cost |
|---|---|---|
| A base policy applied with every default-deny: DNS egress to CoreDNS (UDP and TCP 53, plus NodeLocal DNSCache's address if used), ingress from `monitoring` on metrics ports, ingress from the node range for probes where the CNI requires it | the common omissions cannot recur | one template, maintained centrally |
| Canary health judged by signals the change cannot switch off: CloudWatch queue age, black-box probes from another namespace, and an alert on **missing** series (`absent()`) | a canary that blinds its own metrics fails loudly | a few alert rules |
| Per-cluster panels on every dashboard, not only fleet-wide sums | one cluster going silent is visible | wider dashboards |
| Test each new policy with a connectivity check run as part of the rollout (resolve an external name, resolve a mesh name, scrape the metrics port) | the failure is caught in seconds by the pipeline | a short test job per namespace |

### What a staff engineer would have asked first

> "What changed in this namespace in this cluster in the last hour — and are we sure the dashboards
> are still receiving data from it?"

The second half is the one that is easy to forget. When a change can affect connectivity, it can
affect the connectivity your monitoring depends on.

---

## Patterns across the eight cases

Reading the cases side by side, five patterns repeat.

**1. The discriminating attribute found the cause faster than any tool.** Large baskets (`CS-2`), one
source cluster (`CS-5`), one zone (`CS-1`), one cluster (`CS-3`), a fixed 5-second delay (`CS-4`). Each
time, the property that separated failures from successes pointed at a short list of mechanisms. Ask
"what do the failing requests have in common that the succeeding ones do not?" before running any
command.

**2. The difference was in one place.** Six of the eight involved something present in one cluster,
zone or namespace and absent elsewhere: a subnet, a policy, a trust bundle, a stale remote secret, a
NetworkPolicy. Fleet-wide averages and summed dashboards hid every one of them.

**3. The trigger and the cause were different events, often months apart.** The MTU black hole
existed for a year before a failover exposed it; the stale remote secret for eight weeks; the
one-cluster policy for five months. When something breaks, ask both "what changed just now?" and
"what has been wrong for a long time that just became visible?"

**4. At least one recovery step made things worse.** Deleting nodes that Karpenter replaced in the same
zone (`CS-1`); restarting CoreDNS everywhere (`CS-4`); restoring DNS weight to a still-sick cluster
(`CS-6`). Each was a broad action taken before the failing hop was known. The doc 13 method — find the
hop first, then act there — is slower for the first five minutes and faster for the next fifty.

**5. Failover is where untested limits meet.** Four of the eight cases (`CS-1`, `CS-2`, `CS-6`, `CS-7`)
appeared only when traffic moved between clusters. A failover that has never been tested at peak is a
set of assumptions, not a capability.

---

## What to take away

1. **Write down the flow and walk the hops** — every case here was solved at the first hop that did
   not match expectation, and none was solved by reasoning from the error message alone.
2. **Look for the discriminating attribute first.** Size, source cluster, zone, a fixed delay: the
   property that separates failures from successes names the mechanism.
3. **Compare live state across clusters, not Git.** Policies applied by hand, pipelines that failed
   quietly and remote secrets left behind exist only in the live clusters.
4. **Per-zone and per-cluster limits are invisible in fleet averages.** Alert on free prefixes per
   zone, missing metric series per cluster, and cross-cluster probes per pair.
5. **In an incident, prefer actions that shed or remove load over actions that move it** — and never
   restart a shared component in every cluster at once.
6. **Rotations and decommissions are multi-cluster changes with ordering requirements.** Verify each
   step in every cluster before starting the next.
7. **Test failover at peak.** Four of these eight incidents were failover-only, and each would have
   been found by one game day run at full load.

Next: [18-staff-interview-questions.md](18-staff-interview-questions.md), which turns these cases and
the scenarios behind them into interview questions with model answers.
