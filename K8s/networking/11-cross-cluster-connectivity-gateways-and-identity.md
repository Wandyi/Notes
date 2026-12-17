# Cross-Cluster Connectivity: Gateways, Routing and Identity

Doc 10 explained how a sidecar in one cluster comes to *know about* endpoints in another. Knowing
about an endpoint is not the same as being able to reach it. This doc follows the packets: how a
request from `checkout-svc` in `euw1-prod-a` physically arrives at a `payments-api` pod in
`use1-pci`, which pieces of infrastructure it crosses on the way, why the two clusters can trust
each other's certificates, and what each of those pieces does when it is misconfigured.

Three separate mechanisms must all work for one cross-cluster call to succeed, and they fail
independently:

1. **Routing** — can a packet from the source node reach the destination cluster's east-west
   gateway, and can the reply come back? This is the cloud network: Transit Gateways, route tables,
   security groups, the load balancer in front of the gateway, and the maximum packet size along
   the way.
2. **Forwarding at the gateway** — does the east-west gateway know which pod the connection is
   meant for, without being able to read the request?
3. **Identity** — do the two sidecars at the ends accept each other's certificates?

A cross-cluster call that fails has failed at one of these three, and the first job is always to
find out which. The scenario catalogue at the end of this doc (`X-01` to `X-08`) is organised so that
each scenario names one of them.

---

## Following one call across the Atlantic

Here is the flow this doc uses throughout, written in the five-field form doc 00 introduced:

- **Source workload:** `checkout-svc`, namespace `checkout`
- **Source cluster:** `euw1-prod-a` (eu-west-1)
- **Destination service:** `payments-api`, namespace `payments`
- **Destination cluster:** `use1-pci` (us-east-1)
- **Port and protocol:** TCP 8443, HTTP inside Istio mutual TLS

The application code calls `https://payments-api.payments.svc.cluster.local:8443/v1/authorize`.
What happens next, step by step:

**Step 1 — the name resolves inside the sidecar.** There is no Service called `payments-api` in
`euw1-prod-a`. Copperline turned on Istio's DNS proxying (doc 01), so the sidecar's built-in DNS
server answers the lookup with an automatically allocated virtual address in the `240.240.0.0/16`
range. That address has no meaning outside the pod; it exists only so the application has something
to connect to, and so the sidecar can recognise which service the connection is for. Doc 10 covers
this step and its failure (`G-02`).

**Step 2 — the sidecar intercepts the connection.** iptables rules inside the pod's network namespace
redirect the outgoing connection to the sidecar's outbound listener. The sidecar looks up the Envoy
**cluster** (Envoy's word for "a named group of upstream endpoints") called
`outbound|8443||payments-api.payments.svc.cluster.local`.

**Step 3 — the endpoint list contains a gateway, not pods.** istiod in `euw1-prod-a` watches
`use1-pci`'s API server and knows the 6 `payments-api` pods there (**introduced here**). But those pods have `100.64`
addresses, and `100.64` is ambiguous across Copperline's clusters (doc 09, `T-01`). istiod knows
the pods are on network `net-use1-pci` and the caller is on network `net-euw1-prod-a`, so instead of
the six pod addresses it gives the sidecar **one endpoint: the address of `use1-pci`'s east-west
gateway, port 15443**, with a weight of 6 (one per pod it stands in for). If that substitution goes
wrong, the sidecar sends packets straight to unroutable pod addresses — that is `G-04`, in doc 10.

**Step 4 — the sidecar opens mutual TLS through the gateway.** The sidecar opens a TCP connection to
the gateway's address and starts a TLS handshake. In the TLS ClientHello it sets the **SNI** field
(Server Name Indication — the plaintext field in which a TLS client names the server it wants, so
that one address can serve many names) to a specially formatted string:

```
outbound_.8443_._.payments-api.payments.svc.cluster.local
```

Read it as: direction `outbound`, port `8443`, no subset (`_`), service
`payments-api.payments.svc.cluster.local`. The rest of the TLS handshake is end-to-end between
`checkout-svc`'s sidecar and a `payments-api` pod's sidecar. **The gateway never decrypts the
traffic.** It reads only the SNI.

**Step 5 — the packet leaves the node with the node's address.** The packet's source is the
`checkout-svc` pod's address, say `100.64.21.7`. The destination is the gateway's load balancer in
`use1-pci`'s VPC, say `10.40.3.18`. That destination is outside `euw1-prod-a`'s VPC ranges (`10.30.0.0/16`
and `100.64.0.0/16`), so the AWS VPC CNI applies **source NAT** — it rewrites the source address to
the node's own primary address, say `10.30.12.44`. This is deliberate: a `100.64` source address
would be meaningless (and unroutable for the reply) anywhere else. Remember this rewrite; it is why
the far side cannot tell which pod a connection came from by looking at addresses (doc 07, `F-04`,
`F-08`).

**Step 6 — two Transit Gateways carry it across.** The node's subnet route table sends
`10.40.0.0/16` to the eu-west-1 Transit Gateway, whose route table sends it to the peering
attachment, across to the us-east-1 Transit Gateway, whose route table sends it to `use1-pci`'s VPC
attachment.

**Step 7 — an internal Network Load Balancer picks a gateway pod.** `10.40.3.18` is one of the
internal NLB's addresses. The NLB forwards the TCP flow, unchanged, to one of the three
`istio-eastwestgateway` pods (IP targets).

**Step 8 — the gateway routes by SNI.** The east-west gateway's listener on port 15443 is configured
in **`AUTO_PASSTHROUGH`** mode: for each incoming connection it reads the SNI, parses the
`outbound_.8443_._.payments-api…` string, looks up the local endpoints of that service, picks one
`payments-api` pod, opens a TCP connection to it, and from then on copies bytes in both directions.

**Step 9 — the destination sidecar checks identity.** The `payments-api` pod's sidecar completes the
TLS handshake. It presents its own certificate (identity
`spiffe://copperline.internal/ns/payments/sa/payments-api`) and verifies the client's certificate
(`spiffe://copperline.internal/ns/checkout/sa/checkout-svc`) against its trust bundle. Then it
evaluates `use1-pci`'s AuthorizationPolicies, which allow `POST /v1/authorize` only from the
`checkout-svc` identity.

**Step 10 — the reply retraces the path.** The reply goes back through the gateway pod, the NLB, the
two Transit Gateways, to `10.30.12.44`, where the VPC CNI's connection-tracking entry reverses the
source NAT and delivers it to `100.64.21.7`.

```mermaid
sequenceDiagram
    participant APP as checkout-svc app
    participant SC as checkout sidecar
    participant NODE as euw1 node, SNAT
    participant TGW as Transit Gateways
    participant NLB as use1-pci internal NLB
    participant EW as east-west gateway
    participant PS as payments-api sidecar
    APP->>SC: connect to 240.240.x.x:8443, intercepted
    SC->>NODE: TCP SYN to 10.40.3.18:15443 from 100.64.21.7
    NODE->>TGW: source rewritten to 10.30.12.44
    TGW->>NLB: across the peering, 76 ms round trip
    NLB->>EW: flow forwarded to one gateway pod
    SC->>EW: TLS ClientHello, SNI outbound_.8443_._.payments-api...
    EW->>PS: new TCP connection to one payments-api pod, bytes copied
    PS-->>SC: TLS handshake completes end to end, identities verified
    SC->>PS: POST /v1/authorize, encrypted
    PS-->>SC: 200 OK
```

Notice which steps belong to which of the three mechanisms. Steps 5, 6, 7 and 10 are **routing**.
Step 8 is **forwarding at the gateway**. Steps 4 and 9 are **identity**. Steps 1 to 3 are discovery,
which doc 10 owns. When you debug a failed cross-cluster call, you will check them in roughly that
order, because a routing failure makes the identity checks impossible to observe.

---

## The east-west gateway: a router that cannot read the mail

### Why the gateway passes TLS through instead of terminating it

You could build a cross-cluster gateway that terminates TLS: decrypt the request, look at the HTTP
host header, re-encrypt towards the destination. Istio does not, by default, for three reasons that
are worth understanding because they shape what can and cannot go wrong.

- **Identity stays end-to-end.** With passthrough, the destination sidecar sees the *client's own*
  certificate, so an AuthorizationPolicy in `use1-pci` can say "only `checkout-svc` may call
  `/v1/authorize`". A terminating gateway would present its own certificate, and every remote caller
  would look like "the east-west gateway".
- **The gateway holds no keys for other workloads.** If an attacker took over the gateway pod, they
  would see encrypted bytes and SNI strings, not payment requests. For a PCI cluster this matters a
  great deal.
- **It is cheap.** Reading SNI from the first packet and then copying bytes costs a small fraction
  of what decrypting and re-encrypting every byte would.

The cost of passthrough is that the gateway is nearly blind. It cannot retry, it cannot return a
meaningful HTTP error, and its access logs show only TCP-level facts: SNI, bytes, duration, the
upstream pod it chose. When something fails inside the TLS session, you have to look at the
sidecars at the two ends.

### What has to be configured for passthrough to work

Three objects in the destination cluster make an east-west gateway work. All three must exist, and
each produces a different failure if it does not:

1. **The gateway Deployment and Service** — `istio-eastwestgateway` in `istio-system`, with a
   Service of type LoadBalancer that exposes port 15443 (and 15021 for health, 15012 and 15017 if
   remote control planes need to reach istiod — Copperline's multi-primary setup does not). The
   Service and the namespace carry the label `topology.istio.io/network: net-use1-pci`, which is
   how every istiod in the mesh learns "this is the gateway for that network".
2. **An Istio `Gateway` resource that opens 15443 in `AUTO_PASSTHROUGH` mode:**

```yaml
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: cross-network-gateway
  namespace: istio-system
spec:
  selector:
    istio: eastwestgateway
  servers:
    - port:
        number: 15443
        name: tls
        protocol: TLS
      tls:
        mode: AUTO_PASSTHROUGH
      hosts:
        - "*.local"
```

3. **The load balancer address in the Service's status**, which istiod reads and distributes to every
   sidecar in the other three clusters as "the address of network `net-use1-pci`". For an AWS NLB
   this is a hostname; istiod resolves it to addresses itself and keeps them up to date.

The `hosts: "*.local"` line is a quiet foot-gun. ⚠️ It exposes **every** service in the cluster to
every other network that can reach the gateway, as far as routing goes. Copperline's `use1-pci`
replaces it with the narrower DNS-name pattern `*.payments.svc.cluster.local`, so that `card-vault`
and `ledger-svc` (in their own namespaces) are never reachable from another cluster at all — their
SNI matches no filter chain on the gateway. Authorization policies are the second line of defence;
not exposing the service through the gateway is the first. Narrowing this field is also the most
common way to create `X-01`: someone adds a new service that *should* be reachable, and forgets the
gateway's host list.

### Where the gateway pods sit, and how many there are

`use1-pci` runs **three** gateway pods, one per zone, behind an internal NLB with **IP targets** and
cross-zone load balancing **on**. Each general cluster runs **four**. The gateway pods sit on the
same nodes as everything else; they are not special hardware.

At Copperline's scale the gateways are not busy. The heaviest cross-cluster flow is the payments
traffic: at most **250 calls per second** into `use1-pci` (doc 01). Even if every call were a new
connection, three Envoy pods would barely notice. The gateways matter not because of load but
because **every** cross-cluster call goes through them, so one misconfigured gateway is a failure
of every flow into its cluster. During a US failover, though, the US clusters' east-west gateways
can carry a large share of a whole cluster's internal traffic — doc 12 covers that.

---

## The load balancer in front of the gateway

### Why there is a load balancer at all

The east-west gateway pods have `100.64` addresses, which no other VPC can route to. Something with a
`10.40` address has to receive the traffic. An **internal NLB** is the natural choice: it has stable
addresses inside the VPC's node range, it forwards TCP without terminating it (so the SNI reaches the
gateway pod intact), and the AWS Load Balancer Controller creates and updates it automatically from
the gateway's Service.

### What the NLB adds, and what it can break

An NLB is a layer-4 device: it picks a target for each new TCP flow and forwards that flow's packets
until the flow ends. Three of its behaviours matter for east-west traffic.

**The idle timeout.** An NLB remembers each TCP flow only while it is active. If no packet crosses a
flow for **350 seconds** (the default for TCP listeners; AWS made it configurable in 2024 — verify
your listener's value with `aws elbv2 describe-listener-attributes`), the NLB forgets it. If either end
later sends a packet on that forgotten flow, the NLB answers with a TCP reset. Envoy keeps upstream
connections pooled for reuse, and Istio's default idle timeout for those pooled connections is **one
hour** — far longer than 350 seconds. So a pooled connection from a sidecar to a remote gateway can
sit idle past the NLB's limit, and the next request sent on it is reset. That is `X-04`.

**The health check.** The NLB decides which gateway pods are healthy. The right check is an HTTP check
on port **15021**, path `/healthz/ready` — Envoy's readiness endpoint, which starts failing the moment
the gateway begins draining. A plain TCP check on 15443 succeeds for as long as Envoy is still
accepting connections, including during its shutdown drain, so new flows keep arriving at a pod that
is about to disappear.

**Cross-zone balancing.** With cross-zone off (the NLB default), each NLB node sends only to targets in
its own zone. With three gateway pods, one per zone, a single unhealthy pod leaves one zone's NLB
address with no targets. AWS then removes that address from the NLB's DNS answer — but istiod has
already resolved the hostname, and sidecars connect to addresses, not names. Until istiod
re-resolves and pushes, sidecars keep trying an address that leads nowhere. Copperline turns
cross-zone on for every east-west NLB: the per-gigabyte cross-zone charge is small at 250 calls per
second, and the alternative is a failure mode that depends on DNS timing.

---

## Routing between clusters

### Only node ranges are routed

The Transit Gateway route tables carry exactly four destinations between Copperline's VPCs:

```
10.10.0.0/16   →  use1-prod-a VPC attachment
10.20.0.0/16   →  use1-prod-b VPC attachment
10.30.0.0/16   →  peering attachment to eu-west-1     (in the us-east-1 Transit Gateway)
10.40.0.0/16   →  use1-pci VPC attachment
```

and the mirror image in eu-west-1. `100.64.0.0/16` appears in none of them, because it exists in all
four VPCs and a route to it would be meaningless.

Two details of AWS Transit Gateway routing catch people out:

- **Peering attachments do not propagate routes.** Within a region, a VPC attachment can
  *propagate* its range into a Transit Gateway route table automatically. Across a peering
  attachment, routes must be added **statically**, in both regions. A new cluster's range is
  therefore reachable inside its region immediately and across the Atlantic only after someone adds
  two static routes.
- **Return routes are separate from forward routes.** A SYN from `10.30.12.44` to `10.40.3.18` needs a
  route to `10.40.0.0/16` in eu-west-1. The SYN-ACK back needs a route to `10.30.0.0/16` in us-east-1.
  A missing return route produces a connection that times out even though, on the far side, the SYN
  visibly arrived and was accepted.

### Security groups, at three places

A packet from `euw1-prod-a` to `use1-pci`'s gateway passes three sets of security rules:

1. **The source node's security group** (outbound) — Copperline allows all outbound traffic, which is
   the common choice.
2. **The NLB's security group** (inbound) — NLBs have supported security groups since 2023. `use1-pci`'s
   east-west NLB allows TCP 15443 from `10.10.0.0/16`, `10.20.0.0/16` and `10.30.0.0/16`, and nothing
   else.
3. **The gateway pods' security group** (inbound) — in `use1-pci`, Cilium in ENI mode places pods on
   ENIs with the node's security groups. They must allow 15443 and 15021 from the NLB's security
   group.

Missing any of these produces the same symptom: SYNs that vanish, so connections time out. Doc 07
covers security groups as policy; here the point is that **a cross-cluster path has more firewalls on
it than an in-cluster path, and each is owned by a different change process** (the cluster's
Terraform, the NLB's Service annotations, the network team's Transit Gateway module).

### The NAT on the way out changes what the far side sees

Step 5 above rewrote the source from the pod's `100.64.21.7` to the node's `10.30.12.44`. Two
consequences:

- **Network-level rules on the far side see nodes, not pods.** A Cilium policy in `use1-pci` that tries
  to allow "pods with label `app=checkout-svc` in `euw1-prod-a`" by address cannot work: the
  address is a node, shared by up to 64 pods. Cross-cluster authorization has to use the **mTLS
  identity**, at the destination sidecar, not addresses. Doc 07, `F-08`.
- **Flow logs show nodes.** VPC Flow Logs in `use1-pci` record `10.30.12.44 → 10.40.3.18:15443`. To
  know which pod sent it, you need the source node's conntrack table, or the source sidecar's access
  log. Doc 14 shows both.

---

## The packet-size problem

### Why one path can carry smaller packets than both ends assume

Every network interface has an **MTU** — maximum transmission unit, the largest IP packet it will
send in one piece. Inside an AWS VPC, interfaces can use **jumbo frames** of up to **9,001 bytes**,
and every Copperline node and pod uses that MTU (doc 01). Traffic through a **Transit Gateway** can
be at most **8,500 bytes** per packet.

When a TCP connection opens, each side tells the other the largest segment it is willing to receive
— the **MSS**, maximum segment size, which is the MTU minus the 20-byte IP header and the 20-byte TCP
header:

```
MSS advertised by a 9,001-MTU interface:   9,001 − 20 − 20          = 8,961 bytes
MSS that would fit the Transit Gateway:    8,500 − 20 − 20          = 8,460 bytes
```

Neither end knows about the Transit Gateway in the middle. Both advertise 8,961. So whenever either
side has more than 8,460 bytes of data ready to send, it can build a packet larger than the path
carries.

### How the sender is supposed to learn, and why it sometimes does not

TCP over IPv4 sets the **Don't Fragment** flag on its packets. A router that receives a
Don't-Fragment packet too large for the next link must drop it and send the sender an ICMP message,
"destination unreachable, fragmentation needed" (ICMP **type 3, code 4**), which includes the MTU
that would fit. The sender's kernel records that smaller size for that destination and resends. This
is **Path MTU Discovery**.

It depends on that ICMP message reaching the sender. If anything on the way back drops it — a
security group that does not allow inbound ICMP type 3 code 4, a firewall appliance, a device that
does not generate it — the sender never learns. It retransmits the same oversize packet, which is
dropped again, until the connection times out. This is called a **PMTUD black hole**: small packets
pass, large ones disappear, and nothing reports an error.

In Copperline's setup, no "fragmentation needed" message came back across the Transit Gateway path.
(Whether a given AWS path generates it, and whether your security groups admit it, is exactly what
you should test rather than assume — the test is below.)

### Why the black hole hits large baskets and not small ones

A cross-cluster TLS handshake fits in packets well under 8,460 bytes: a ClientHello is a few hundred
bytes, and the server's certificate chain is a few kilobytes. So connections open, handshakes
complete, small requests and responses flow. Only when one side has a burst of data larger than
8,460 bytes to send does it build a too-large packet.

Copperline's `POST /v1/authorize` carries the basket's line items, which `risk-score` uses for fraud
scoring. A typical basket of 20 items produces a request body of about 3 KB. A large basket — a
weekly shop of 120 items — produces one of about 18 KB (**introduced here**: roughly 150 bytes of
JSON per line item):

```
20 items  × 150 bytes  ≈  3,000 bytes   → fits in one packet below 8,460
120 items × 150 bytes  ≈ 18,000 bytes   → first segment 8,961 bytes → dropped
```

The large basket's request never arrives. The client's sidecar waits for a response until its timeout
fires. To the customer, checkout hangs — but only for big orders. That is `X-02` and case study
`CS-2`.

### Testing the path's real packet size

From a debug container in a source pod (so you test the pod's own interface and route), send pings
with Don't Fragment set and a chosen payload size. The ICMP payload plus 8 bytes of ICMP header plus
20 bytes of IP header is the packet size:

```
Largest packet the path should carry:  8,500 bytes
ICMP payload to test it:               8,500 − 20 − 8                 = 8,472 bytes
One byte larger:                                                         8,473 bytes
```

```bash
kubectl --context euw1-prod-a -n checkout debug -it checkout-svc-7c9d8f6b5-x2kfp \
  --image=nicolaka/netshoot -- bash

# inside the debug container, against use1-pci's east-west NLB address:
ping -c 3 -M do -s 8472 10.40.3.18     # expected: replies (if ICMP echo is allowed)
ping -c 3 -M do -s 8473 10.40.3.18     # expected: "message too long" from the local kernel
                                       # if PMTUD works, or silence if it is a black hole
```

If the NLB's security group does not allow ICMP echo, use a host that does (any node in `use1-pci`
whose security group allows ICMP from `10.30.0.0/16`). The interpretation is the same: if 8,472
gets replies and 8,473 gets *silence* — not an error, silence — the path drops oversize packets
without telling you.

### The three fixes, and what each costs

1. **Clamp the MSS.** Rewrite the MSS option in SYN packets that leave for other VPCs, so both ends
   agree to segments that fit: an iptables rule on the nodes, or a per-route MTU. The cleanest form
   is a route-specific MTU on each node, so only cross-VPC traffic is affected:

   ```bash
   ip route add 10.40.0.0/16 via 10.30.0.1 dev eth0 mtu 8500
   ```

   Why this works even though the pods' own interfaces still say 9,001: the pod's packets are
   forwarded by its node, so the *node* is now the first router that cannot send them onward. It
   drops the oversize packet and sends the "fragmentation needed" message to the pod itself — a
   local delivery that no security group can block — and the pod's kernel shrinks its packets for
   that destination. It must be applied on **both** sides, because responses from `use1-pci` to the
   EU are just as likely to be large.

   Cost: one more node-level setting that must be applied by the node image or a DaemonSet, in every
   cluster, for every remote range. Inside the VPC, packets stay at 9,001.
2. **Lower the pod and node MTU to 8,500 everywhere.** Simple and uniform. Cost: about 5.6% more
   packets for bulk transfers inside the VPC (`9,001 ÷ 8,500 ≈ 1.059`), which almost never matters
   for microservice traffic of 4 KB per call.
3. **Allow ICMP type 3 code 4 inbound on every security group along the path**, so PMTUD works where
   AWS generates the message. Cost: almost nothing — but it fixes the problem only on paths where the
   ICMP message is actually generated, so on its own it is not enough. Do it anyway; it is correct.

Copperline chose (2) for simplicity in the general clusters and (1) in `use1-pci`, where the PCI
team did not want to change the pod MTU of an audited cluster. Both, plus (3) everywhere.

---

## Cross-region latency and keeping connections warm

### The budget, from doc 01

The round trip between `euw1-prod-a` and `use1-pci` is **76 ms**. An EU checkout makes two payment
calls in sequence. Doc 01 derived:

```
Warm connection:  2 calls × 76 ms                                     = 152 ms
Cold connection:  (1 TCP + 1 TLS + 1 request) × 76 ms + 1 × 76 ms     = 304 ms
```

Notice where the 3 round trips of a cold call happen. The TCP handshake is between the source
sidecar and the **gateway pod** (the NLB passes the handshake through; the gateway's Envoy accepts
it). The TLS handshake is between the two **sidecars**, through the gateway, so it also crosses the
Atlantic. The gateway's own connection to the `payments-api` pod is inside `use1-pci` and costs well
under a millisecond. So all three expensive round trips are on the 76 ms leg.

### What makes connections cold

A connection is warm if it is open and idle in the sidecar's pool when the request arrives. Three
things close pooled connections:

- **Envoy's own idle timeout** — Istio's default is one hour for upstream HTTP connections.
- **The NLB's idle timeout** — 350 seconds, after which the next packet is reset rather than
  carried (`X-04`). This one does not close the connection cleanly: the sidecar still thinks it is
  open.
- **Pod restarts and gateway restarts** — every deploy of `checkout-svc` starts sidecars with empty
  pools; every restart of `use1-pci`'s gateway pods resets every connection through them.

How often is each pool used? Envoy keeps a separate pool per worker thread, and Istio sidecars run
**2 worker threads** by default. Suppose `euw1-prod-a` runs **40 `checkout-svc` pods** (**introduced
here**: sized from the EU's 14 orders per second at peak). Each pod has 2 workers, each with its own
pool to `use1-pci`'s gateway:

```
Pools to use1-pci:                       40 pods × 2 workers           = 80 pools
Checkout calls to payments at EU peak:   14 orders/s × 2 calls         = 28 calls/s
Calls per pool at peak:                  28 ÷ 80                       = 0.35 /s
Average gap between uses of one pool:    1 ÷ 0.35                      ≈ 2.9 s
```

At peak, every pool is used every few seconds: always warm. Now take 03:00 in Europe, when EU orders
fall to about **0.1 per second** (**introduced here**, from Copperline's overnight order curve):

```
Calls per second overnight:              0.1 × 2                       = 0.2 /s
Calls per pool:                          0.2 ÷ 80                      = 0.0025 /s
Average gap between uses of one pool:    1 ÷ 0.0025                    = 400 s
```

400 seconds is longer than the NLB's 350-second idle timeout. Overnight, a typical pooled connection
has been forgotten by the NLB by the time it is used again. With Envoy's one-hour idle timeout, the
sidecar does not know, sends the request on the dead connection, receives a reset, and the call fails
or must be retried. A night-shift customer's checkout either errors or pays the full cold-connection
cost — after a failed attempt.

### Keeping cross-region connections warm, or failing cleanly

You have two consistent choices; the inconsistent one (Envoy's timeout longer than the NLB's) is the
one you get by default.

**Option A — close before the NLB forgets.** Set the sidecar's idle timeout for this destination below
350 seconds. A connection idle for 300 seconds is closed cleanly by Envoy, and the next call opens a
new one: it pays 304 ms instead of 152 ms, but it never fails.

```yaml
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata:
  name: payments-api
  namespace: payments
spec:
  host: payments-api.payments.svc.cluster.local
  trafficPolicy:
    connectionPool:
      http:
        idleTimeout: 300s
      tcp:
        tcpKeepalive:
          time: 120s
          interval: 30s
          probes: 3
```

**Option B — keep the NLB from forgetting.** The `tcpKeepalive` block above makes the kernel send a TCP
keepalive probe after 120 seconds of silence and every 30 seconds after that. Keepalive probes are
packets, so they reset the NLB's idle timer, and the flow is never forgotten while the connection is
open. With both settings, a connection idle for less than 300 seconds is kept alive by probes and
reused warm; one idle longer is closed cleanly by Envoy. Copperline applies both to every
cross-region destination.

The second lever is in the application: **fewer sequential cross-region calls.** Merging "authorize"
and "confirm the hold" into one call would cut the warm cost from 152 ms to 76 ms — more than any
network setting can save. Copperline's payments team has this on their roadmap; until it ships, the
network settings protect the 152 ms.

### Timeouts must be set with the round trip in mind

A per-try timeout that works inside a region can be wrong across one. Copperline's mesh-wide default
per-try timeout of 250 ms (**introduced here**) leaves, for a cold cross-region call:

```
Cold call network cost:                   3 × 76 ms                    = 228 ms
payments-api processing, median:          120 ms
Total, cold, median:                      228 + 120                    = 348 ms  > 250 ms
```

Every cold call would time out and be retried — on another cold connection. The cross-region
destination needs its own, longer per-try timeout (Copperline uses 800 ms for `payments-api`), and
retries across the Atlantic should be limited to calls that are safe to repeat. `POST /v1/authorize`
carries an idempotency key for exactly this reason (see
[`../../Payments`](../../Payments/README.md) for why payment calls need one).

---

## Identity across clusters: one root, four intermediates

### How a sidecar decides to trust a certificate from another cluster

When `checkout-svc`'s sidecar receives `payments-api`'s certificate, it checks that the certificate
chains up to a root it trusts. The chain Copperline uses:

```
Copperline Root CA          (offline, in AWS Private CA, valid 10 years)
  └─ use1-pci intermediate  (in use1-pci's istiod "cacerts" secret, valid 1 year — introduced here)
       └─ payments-api workload certificate   (24 hours)
```

`euw1-prod-a`'s sidecars hold the **Copperline Root CA** in their trust bundle, so they accept any
certificate whose chain leads to it — including ones issued by `use1-pci`'s intermediate. Each
istiod receives its intermediate through the **plug-in CA** mechanism: a Kubernetes secret called
`cacerts` in `istio-system` with four files:

| File | Contains |
|---|---|
| `ca-cert.pem` | this cluster's intermediate certificate |
| `ca-key.pem` | its private key |
| `cert-chain.pem` | the intermediate followed by the root — sent with every workload certificate |
| `root-cert.pem` | the root (or roots) this cluster's workloads trust |

The `root-cert.pem` file is the one that matters most for cross-cluster traffic: istiod distributes it
to every sidecar as the trust bundle. **What a sidecar trusts is whatever its own cluster's
`root-cert.pem` says — not what the other cluster's says.**

### Why per-cluster intermediates instead of one shared CA

You could share one intermediate key across all four istiods. Copperline does not, for two reasons:

- **Blast radius of a key compromise.** If one cluster's intermediate key leaks, Copperline revokes
  that intermediate and reissues one cluster's workloads, not all four.
- **Independent rotation.** Each intermediate expires and is replaced on its own schedule, so a
  rotation mistake affects one cluster at a time — provided the root is unchanged.

The second point carries a condition. Rotating an **intermediate** under the same root is safe for
cross-cluster traffic, because every other cluster already trusts the root. Rotating the **root** is
not, unless every cluster is told about the new root first.

### Rotating safely: trust first, issue second, remove last

The order of a root rotation is the whole technique. Written as steps, with the waiting periods
derived from the certificate lifetimes:

1. **Create the new root**, and a new intermediate for each cluster signed by it.
2. **Distribute trust in both roots, everywhere.** Replace `root-cert.pem` in all four clusters with a
   bundle containing the old root *and* the new root. Restart istiod in each cluster and confirm that
   sidecars have received the combined bundle (doc 14 shows `istioctl proxy-config secret`). Nothing
   is issued by the new root yet, so nothing can break.
3. **Wait until every sidecar trusts both.** Trust bundles propagate within minutes for running
   sidecars, but pods that cannot reach istiod (`M-06`) will not get them. Check, do not assume.
4. **Switch issuing, one cluster at a time.** Put the new intermediate into `ca-cert.pem` and
   `ca-key.pem` in `use1-pci` only. New workload certificates there now chain to the new root. Every
   other cluster accepts them, because step 2 taught them the new root.
5. **Wait for old workload certificates to age out.** Workload certificates last 24 hours, so after
   24 hours plus a margin — or after a rolling restart — no certificate in `use1-pci` chains to the old
   root. Repeat steps 4 and 5 for the other three clusters.
6. **Only then remove the old root** from every `root-cert.pem`.

The total takes at least four cluster-days of waiting, plus margin. The two shortcuts that cause
`X-03` are skipping step 2 (switching issuing in one cluster before the others trust the new root) and
doing step 6 early (removing the old root while some workload somewhere still presents a certificate
chained to it).

### Clocks matter to certificates

A certificate is valid from its **NotBefore** time to its **NotAfter** time, and each side checks
those against its own clock. If the node running a client sidecar has a clock five minutes behind
the istiod that issued the server's certificate, a certificate issued "now" looks, to that client,
as if it becomes valid five minutes in the future — and is rejected. Many certificate authorities
backdate NotBefore by a small margin to tolerate this; check what yours does, and how large the
margin is, rather than relying on it. EC2 instances synchronise to the Amazon Time Sync Service
through `chrony`, so clock skew at Copperline means a node where time synchronisation has stopped —
usually after a custom node image disabled or misconfigured `chronyd`. That is `X-08`.

---

## What cross-cluster traffic costs

### The charges on a cross-cluster byte

A byte that crosses from one Copperline cluster to another can pick up several separate charges. As
of late 2026, in AWS's published us-east-1 pricing (verify current prices and the exact rules for
your path before quoting them):

- **Transit Gateway data processing**, about **$0.02 per GB** processed by a Transit Gateway.
- **Inter-region data transfer**, about **$0.02 per GB** for traffic from us-east-1 to eu-west-1,
  in addition to processing.
- **Cross-zone data transfer**, **$0.01 per GB in each direction** (doc 01), wherever a hop crosses
  an Availability Zone — for example, an NLB with cross-zone on sending a flow to a gateway pod in
  another zone.

For Copperline's steady flows these are small. The payments flow from the EU moves about 0.4 MB/s
(doc 01):

```
EU → use1-pci per month:   0.4 MB/s × 2,592,000 s ÷ 1,000             ≈ 1,037 GB
At ~$0.04 per GB (processing + inter-region):   1,037 × $0.04         ≈ $41 per month
```

The point of computing it is not the $41. It is that the same per-gigabyte charges apply to any flow
that crosses clusters, and some flows cross clusters by accident.

### How a missing setting moves a large flow across clusters

Doc 12 explains in full why Istio does not prefer local endpoints unless outlier detection is
configured (`R-01`). Here is what that costs when it happens to a large service.

Take `catalog-read`, which receives about **12,000** of `use1-prod-a`'s 87,750 internal calls per
second (**introduced here**). Its pods run in both US clusters and in the EU. Without locality
preference, a sidecar spreads calls across all of the mesh's `catalog-read` endpoints in proportion
to their number. The two US clusters run equal fleets, and the EU fleet is two-thirds of one US fleet
(doc 01):

```
Share of endpoints in each cluster:  use1-prod-a 9,600 : use1-prod-b 9,600 : euw1-prod-a 6,400
                                     = 37.5% : 37.5% : 25%
Calls from use1-prod-a that leave the cluster:   100% − 37.5%           = 62.5%
  to use1-prod-b (same region):       12,000 × 37.5%                    = 4,500 calls/s
  to euw1-prod-a (other region):      12,000 × 25%                      = 3,000 calls/s
```

At 4 KB per call:

```
To use1-prod-b:  4,500 × 4 KB = 18 MB/s → × 2,592,000 s ÷ 1,000 ≈ 46,700 GB/month
                 Transit Gateway processing at $0.02               ≈ $934 per month
To euw1-prod-a:  3,000 × 4 KB = 12 MB/s →                           ≈ 31,100 GB/month
                 processing + inter-region at $0.04                ≈ $1,244 per month
```

About **$2,180 a month** for one service in one cluster — and the money is the smaller problem. Every
call sent to the EU adds at least 76 ms, and a quarter of `catalog-read`'s calls from `use1-prod-a`
now carry that. A page that calls `catalog-read` three times in sequence becomes visibly slower for
US customers, with no error anywhere. That is `X-07`.

---

## When not to build any of this

Everything in this doc is the cost of putting cross-cluster calls *on the request path*. If your
clusters are replicas that never call each other — each serving its own customers, each with its own
data — you need none of it: no east-west gateways, no shared root, no Transit Gateway routes between
pod-carrying VPCs. Put the clusters behind DNS-level failover and let each be self-contained.

Copperline has cross-cluster calls because of the PCI cluster and because it wants per-service
failover between the US clusters. If it built `euw1-pci` (on the roadmap), the transatlantic payment
path — and with it the MTU, latency and idle-timeout problems in this doc — would disappear for the
EU. Removing a cross-region dependency is often a better fix than tuning it.

---

## The cross-cluster connectivity failure catalogue

### X-01 · The east-west gateway does not expose the service

**What you see.** Calls from other clusters to one service fail immediately, every time, while the
same service works for callers in its own cluster. The caller's sidecar logs `503` with response flag
`UF` (upstream connection failure) or `UC` (upstream connection termination), and
`upstream_transport_failure_reason` mentions the connection being closed during the TLS handshake.
Other services in the same destination cluster are reachable from the same caller.

**Mechanism.** The caller's sidecar sent a TLS ClientHello with SNI
`outbound_.8443_._.ledger-svc.ledger.svc.cluster.local` to the remote east-west gateway. The gateway's
15443 listener has a filter chain per allowed host pattern; no pattern matches this SNI, so the
gateway closes the connection. The usual cause is the `hosts` list on the `cross-network-gateway`
resource: it was narrowed (as `use1-pci`'s is, to `*.payments.svc.cluster.local`) and a service that
should be reachable from other clusters was not added. Less often, the `Gateway` resource is missing
entirely in a newly built cluster, or its `selector` does not match the gateway pods' labels.

**Confirm it.** Look at the remote gateway's listener for port 15443 and the server names it accepts:

```bash
GW=$(kubectl --context use1-pci -n istio-system get pod -l istio=eastwestgateway \
      -o jsonpath='{.items[0].metadata.name}')
istioctl --context use1-pci proxy-config listener "$GW" -n istio-system --port 15443 -o json \
  | jq -r '.[].filterChains[].filterChainMatch.serverNames[]?' | sort -u | head
kubectl --context use1-pci -n istio-system get gateway cross-network-gateway -o yaml
```

If the service's SNI pattern is absent, this is the cause. The gateway's access log will show the
connection with no upstream host and a duration of a few milliseconds.

**Recover.** Add the service's host pattern to the `Gateway` resource's `hosts` list, through the
normal change process for that cluster. The gateway picks it up within seconds of istiod pushing.

**Prevent.** Keep the list of cross-cluster services in one place (a values file that generates both
the `hosts` list and the AuthorizationPolicies), and add a synthetic check for each cross-cluster
flow: a probe in each calling cluster that calls each remote service it depends on through the real
path every minute.

### X-02 · A Path MTU black hole across the inter-region link

**What you see.** Cross-region calls hang and then time out — but only some of them, and the ones that
fail are the ones with large request or response bodies. Connections open, TLS handshakes complete,
health checks pass, small calls succeed. At Copperline: EU checkouts with large baskets hang at
"authorizing payment"; small baskets complete normally (`CS-2`).

**Mechanism.** Both ends advertise an MSS of 8,961 bytes (from their 9,001-byte MTU). The Transit
Gateway path carries at most 8,500 bytes per packet. When a sender has more than 8,460 bytes queued, it
sends a full-size segment with Don't Fragment set; the path drops it. No ICMP "fragmentation needed"
reaches the sender — it was never generated or a security group dropped it — so the sender retransmits
the same oversize segment until it gives up or the caller's timeout fires.

**Confirm it.** From a debug container in a source pod, find the size where pings stop:

```bash
kubectl --context euw1-prod-a -n checkout debug -it checkout-svc-7c9d8f6b5-x2kfp \
  --image=nicolaka/netshoot -- bash
ping -c 3 -M do -s 8472 10.40.21.9    # a use1-pci node that allows ICMP from 10.30.0.0/16
ping -c 3 -M do -s 8473 10.40.21.9
```

Replies at 8,472 and silence at 8,473 confirm a black hole at 8,500. A packet capture on the source
node shows the same large segment retransmitted with growing gaps and never acknowledged:

```bash
tcpdump -ni eth0 'host 10.40.3.18 and tcp port 15443 and greater 8500'
```

**Recover.** Lower the MTU of the route to remote ranges on the affected nodes (`ip route ... mtu
8500`), or apply an MSS-clamping rule, through a DaemonSet so every node gets it. New connections then
negotiate a smaller MSS. Existing connections keep their old MSS; restart the calling pods (a few at a
time) or wait for connections to recycle.

**Prevent.** Choose one MTU policy for traffic that leaves the VPC — a route-level MTU or a uniform
8,500-byte pod MTU — and make it part of every cluster's node bootstrap. Allow inbound ICMP type 3
code 4 in every security group on the path. Add a large-payload synthetic check (a request body of
16 KB) to each cross-region flow, because small-payload checks cannot detect this.

### X-03 · Intermediate or root rotation breaks cross-cluster mTLS

**What you see.** Immediately after a certificate change in one cluster, calls *into* that cluster from
other clusters fail, or calls *out of* it to other clusters fail, while calls inside the cluster keep
working. The failing sidecar's access log shows `503 UF` with
`upstream_transport_failure_reason` containing `CERTIFICATE_VERIFY_FAILED`, or the server side logs TLS
handshake errors such as `tls: unknown certificate authority`.

**Mechanism.** One of two shortcuts in the rotation order. Either the cluster began issuing workload
certificates from a new intermediate signed by a **new root** that the other clusters' `root-cert.pem`
does not contain (step 2 skipped), so their sidecars reject the new server certificates; or an **old
root was removed** from some cluster's trust bundle while workloads elsewhere still present 24-hour
certificates chained to it (step 6 done early). Inside the changed cluster everything works, because
its own trust bundle was updated with its own issuing chain — which is why the change looks safe when
you test it locally.

**Confirm it.** Compare what each side presents and what each side trusts:

```bash
# the chain the destination workload is presenting right now
istioctl --context use1-pci proxy-config secret payments-api-5d8c7b9f4-qm2lz -n payments -o json \
  | jq -r '.dynamicActiveSecrets[] | select(.name=="default")
           | .secret.tlsCertificate.certificateChain.inlineBytes' \
  | base64 -d | openssl crl2pkcs7 -nocrl -certfile /dev/stdin | openssl pkcs7 -print_certs -noout

# the roots the calling workload trusts
istioctl --context euw1-prod-a proxy-config secret checkout-svc-7c9d8f6b5-x2kfp -n checkout -o json \
  | jq -r '.dynamicActiveSecrets[] | select(.name=="ROOTCA")
           | .secret.validationContext.trustedCa.inlineBytes' \
  | base64 -d | openssl crl2pkcs7 -nocrl -certfile /dev/stdin | openssl pkcs7 -print_certs -noout
```

If the presented chain's top issuer is not among the caller's trusted roots, this is the cause.

**Recover.** The fastest safe recovery is to *add* trust, not to roll back issuing: put the missing root
into `root-cert.pem` in every cluster that lacks it and restart istiod there, so sidecars receive the
combined bundle. ⚠️ Rolling back the issuing intermediate instead leaves a mix of workload certificates
from both chains in the changed cluster for up to 24 hours, which breaks traffic in the other
direction.

**Prevent.** Make rotation a scripted procedure with the six steps and explicit checks between them,
run in a staging mesh with the same four-cluster shape first. Alert on the earliest `NotAfter` of any
intermediate (at 60 days) and on any sidecar whose trust bundle differs from the mesh's expected
bundle.

### X-04 · The load balancer in front of the east-west gateway misbehaves

**What you see.** Intermittent cross-cluster failures that cluster at particular times: the first call
after a quiet period fails with `503 UC` ("upstream connection termination") or a connection reset,
and an immediate retry succeeds. At Copperline the failures concentrate between 01:00 and 05:00 in
Europe, on the EU-to-`use1-pci` flow, and almost vanish at peak. Variants: errors for a minute after
each rolling restart of the remote gateway pods; or one remote gateway pod with most of the
connections while the others are idle.

**Mechanism.** The main variant is the idle-timeout mismatch derived above. The NLB forgets a TCP flow
after 350 seconds without packets; Envoy keeps pooled connections for an hour. Overnight, the average
gap between uses of one pool is 400 seconds, so a typical pool's connection has been forgotten by the
NLB; the next request on it is answered with a reset. The restart variant comes from an NLB health
check on TCP 15443 rather than HTTP 15021, so draining gateway pods keep receiving new flows. The
imbalance variant is the long-lived-connection problem (`S-04`): after a gateway rollout, pooled
connections stay on whichever pods were up first.

**Confirm it.** Compare the NLB listener's idle timeout with the DestinationRule's idle timeout and
keepalive settings, then check whether the failures follow idle gaps:

```bash
aws elbv2 describe-listener-attributes --region us-east-1 \
  --listener-arn "$(aws elbv2 describe-listeners --region us-east-1 \
      --load-balancer-arn "$EW_NLB_ARN" --query 'Listeners[0].ListenerArn' --output text)"
kubectl --context euw1-prod-a -n payments get destinationrule payments-api -o yaml
```

In the caller's sidecar stats, `upstream_cx_destroy_remote_with_active_rq` rising overnight for the
`outbound|8443||payments-api…` cluster shows connections closed by the far side while a request was
on them. For the health-check variant, check the target group: `aws elbv2 describe-target-groups`
showing protocol `TCP` on port 15443 confirms it.

**Recover.** Apply the DestinationRule with `idleTimeout: 300s` and TCP keepalive to the affected
destination. For the health-check variant, change the target group's health check to HTTP on 15021,
path `/healthz/ready`.

**Prevent.** Make "idle timeout below the load balancer's, plus keepalive" part of the default
DestinationRule for every cross-cluster destination. Set the gateway Service's annotations for the
health check (`service.beta.kubernetes.io/aws-load-balancer-healthcheck-protocol: http`, port 15021,
path `/healthz/ready`) in the shared gateway chart so every cluster gets them.

### X-05 · Cross-region latency multiplied by sequential calls and cold connections

**What you see.** No errors, but a cross-region user journey is slower than its budget, and the
slowness is uneven: some requests take about twice as long as others for the same operation. EU
checkout's "place order" step takes about 150 ms longer than in the US on most requests and about
300 ms longer on some.

**Mechanism.** Each sequential cross-region call costs at least one 76 ms round trip; each call on a new
connection costs three. Two sequential calls cost 152 ms warm and 304 ms cold. Cold connections come
from deploys (new sidecars), gateway restarts, idle closes and connection-pool churn. Retries across
the region multiply it again, and a per-try timeout tuned for in-region calls (250 ms) converts every
cold call into a timeout and a retry.

**Confirm it.** In the caller sidecar's access log for the `payments-api` cluster, compare `duration`
with `upstream_service_time` and look at whether the slow requests are the first on their connection.
In traces, count the sequential cross-region spans per user request. The sidecar statistic
`upstream_cx_total` rising quickly relative to `upstream_rq_total` means many new connections per
request.

**Recover.** Raise the per-try timeout for the cross-region destination above the cold-call cost
(at least 3 × 76 ms plus processing). Make sure retries are limited to idempotent calls.

**Prevent.** Count cross-region round trips per user action in design review, the way you would count
database round trips. Merge sequential cross-region calls where the API allows, keep connections warm
(`X-04`'s settings), and prefer removing the cross-region dependency altogether when the business case
allows.

### X-06 · A route or security group is missing for a new cluster

**What you see.** A newly connected cluster (or an old one after a network change) cannot reach a
remote cluster at all: every call times out after the connect timeout, never fails fast. The sidecar
logs `503 UF` with `delayed connect error: 110` (connection timed out). Other clusters reach the same
remote gateway fine. Sometimes the problem is in one direction only.

**Mechanism.** One of the cloud-network pieces that only the cross-cluster path uses is missing: a static
route on a Transit Gateway peering attachment (peering does not propagate), a return route in the
remote region, the NLB's security group not admitting the new cluster's node range, or the gateway
pods' security group not admitting the NLB. Each silently drops the SYN or the SYN-ACK; nothing sends a
rejection, so the client waits for its connect timeout.

**Confirm it.** First test raw reachability from a source pod, without the mesh:

```bash
kubectl --context euw1-prod-a -n checkout debug -it checkout-svc-7c9d8f6b5-x2kfp \
  --image=nicolaka/netshoot -- nc -vz -w 3 10.40.3.18 15443
```

A timeout here means routing or security groups. Then look at the destination VPC's flow logs for the
source node's address: `REJECT` records point at a security group or network ACL; `ACCEPT` records
inbound with no reply reaching the source point at a missing return route. AWS **Reachability
Analyzer**, run from the source node's network interface to the NLB's, names the first blocking
component directly.

**Recover.** Add the missing route or security-group rule. Because these belong to different change
processes (network team, cluster Terraform, Service annotations), confirm which one owns it before
editing anything by hand during the incident — a hand edit that the next Terraform run reverts is
`O-01` waiting to happen.

**Prevent.** Generate cross-cluster routes and security-group rules from one list of clusters and their
node ranges, so adding a cluster updates every place at once. Run the `nc` reachability check from
every cluster to every other cluster's east-west gateway as a continuous synthetic test.

### X-07 · Cross-zone and cross-region data-transfer cost explodes

**What you see.** The monthly bill for Transit Gateway data processing or inter-region transfer jumps,
with no matching increase in customer traffic. Sometimes, before anyone looks at the bill, a service's
latency rises slightly in one cluster for no visible reason.

**Mechanism.** A large flow that should stay inside its cluster or zone is crossing boundaries. The
classic cause at Copperline is a DestinationRule without outlier detection, which leaves Istio's
locality preference inactive, so sidecars spread calls across the whole mesh in proportion to endpoint
counts: 62.5% of `catalog-read`'s calls from `use1-prod-a` left the cluster, a quarter of them to the
EU, for about $2,180 a month and 76 ms per EU-bound call. Other causes: a new service deployed to only
one cluster but called from all three; an NLB with cross-zone on in front of a heavy flow.

**Confirm it.** For a suspected service, look at where the caller's sidecar actually sends traffic — the
endpoints, their localities and their weights:

```bash
istioctl --context use1-prod-a proxy-config endpoints catalog-web-6f7d9c8b5-p4kx2 -n catalog \
  --cluster "outbound|8080||catalog-read.catalog.svc.cluster.local" -o json \
  | jq -r '.[].hostStatuses[] | [.address.socketAddress.address, .locality.zone // "-",
           .priority // 0, .weight] | @tsv'
```

Endpoints that are east-west gateway addresses at priority 0 (the same priority as local pods) mean
remote clusters are being used as if they were local. Cost Explorer grouped by usage type
(`TransitGateway-Bytes`, `DataTransfer-Regional-Bytes`, `DataTransfer-Out-Bytes` to the other region)
shows the money.

**Recover.** Add outlier detection and an explicit failover priority to the DestinationRule (doc 12),
which immediately returns the flow to local endpoints.

**Prevent.** A mesh-wide default DestinationRule (or a policy check in CI) that requires outlier
detection on every service called across clusters; a dashboard of bytes through each east-west gateway,
which should be close to the known cross-cluster flows and nothing else; a budget alert on the
Transit Gateway and inter-region usage types.

### X-08 · Clock skew breaks certificate validation

**What you see.** TLS handshakes fail for workloads on one or a few nodes, often right after their
certificates are renewed, with errors such as `certificate has expired or is not yet valid`. Restarting
the pod sometimes helps, briefly, if it lands on another node. Also: JWT validation failures (`Jwt
issued at future` or `Jwt is expired`) in RequestAuthentication, on the same nodes.

**Mechanism.** The node's clock has drifted because time synchronisation stopped. A certificate issued by
an istiod with a correct clock is checked against the wrong local time: a skewed-behind node sees new
certificates as not yet valid; a skewed-ahead node sees certificates near the end of their 24 hours as
already expired. Across clusters, the issuing istiod and the checking sidecar are on different machines
in different regions, so the two clocks are entirely independent.

**Confirm it.** Check the node's clock against a reference, and the synchronisation daemon's state:

```bash
kubectl --context use1-pci debug node/ip-10-40-21-9.ec2.internal -it --image=nicolaka/netshoot \
  -- chroot /host chronyc tracking
```

A large `System time` offset, or `Leap status: Not synchronised`, confirms it. Compare the certificate's
`notBefore` (from `istioctl proxy-config secret`) with `date -u` on that node.

**Recover.** Restart or repair `chronyd` on the node; if the node image is the cause, cordon and drain
the affected nodes and replace them.

**Prevent.** Monitor clock offset per node (node-exporter's `node_timex_offset_seconds` and
`node_timex_sync_status`) and alert on any node more than one second off or not synchronised. Keep time
synchronisation in the node image's tested configuration rather than in a customisation that can be
dropped.

---

## What to take away

1. **A cross-cluster call needs three independent mechanisms to work**: routing (the cloud network
   carries packets to the remote gateway and back), forwarding (the gateway knows where the
   connection goes), and identity (both sidecars trust each other's certificates). Find out which one
   failed before changing anything.
2. **The east-west gateway passes TLS through and routes by SNI.** It keeps identity end-to-end and
   holds no keys, but it is nearly blind: errors inside the TLS session show up only in the sidecars at
   the two ends.
3. **Source NAT makes the far side see nodes, not pods.** Cross-cluster authorization must use mTLS
   identity at the destination sidecar, not addresses.
4. **Transit Gateway paths carry 8,500-byte packets while pods send up to 9,001.** Without working Path
   MTU Discovery, small requests succeed and large ones vanish. Test with `ping -M do -s 8472` and
   `8473`, and fix the MTU for traffic leaving the VPC.
5. **Cross-region round trips are the latency budget.** Two sequential calls cost 152 ms warm and 304 ms
   cold; overnight, pooled connections go cold because the NLB forgets flows after 350 seconds. Set the
   sidecar's idle timeout below the load balancer's, add TCP keepalive, and set cross-region timeouts
   with three round trips in mind.
6. **Rotate roots in the order trust, issue, remove.** Every cluster must trust the new root before any
   cluster issues from it, and the old root stays until the last 24-hour certificate chained to it has
   expired.
7. **Cross-cluster bytes cost money and latency.** A missing outlier-detection setting sent 62.5% of a
   large service's calls out of its cluster; watch the bytes through each east-west gateway.

Next: [12-multi-cluster-traffic-failover-and-locality.md](12-multi-cluster-traffic-failover-and-locality.md),
which explains how the mesh decides between local and remote endpoints, and what happens when one
cluster must suddenly carry another's load.
