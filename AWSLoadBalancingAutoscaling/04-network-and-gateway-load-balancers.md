# Network and Gateway Load Balancers — Flows, Fixed Addresses, and Why Connections Do Not Move

The Network Load Balancer is the part of Elastic Load Balancing that people think they understand
because it seems simpler than the ALB. It does not read HTTP, has no rules, and mostly forwards
packets. But "forwards packets" hides the one idea that explains nearly every NLB incident: **an NLB
makes one decision per flow, at the moment the flow starts, and never revisits it.** Every
consequence — targets that never receive traffic after a scale-out, a single target in one zone doing
four times its share, a partner whose first request after a quiet period always fails, a service that
cannot call itself — follows from that idea plus two more: the NLB keeps traffic inside the zone it
arrived in unless told otherwise, and it forgets a flow after a period of silence.

This doc builds those three ideas from the packet up, applies them to Riverbend's partner NLB and
to Lantern's 12,000 log agents, and then covers the Gateway Load Balancer, which uses the same flow
machinery for a very different job — sending traffic through firewall appliances without either end
knowing.

Riverbend's partner NLB, `rb-partner-nlb`, appears throughout: a TLS listener on 443 with three
Elastic IPs that 1,900 seller integrations allowlist, plus a PrivateLink endpoint service through
which three logistics partners hold 1,200 pooled connections carrying 1,500 requests per second. The
sellers add about 1,600 requests per second at peak. The targets are `partner-gateway` pods,
registered by IP.

## A flow, and the flow hash

A **flow** is the NLB's unit of work. For TCP it is one connection. For UDP, which has no
connections, it is the stream of packets that share the same addresses and ports. The NLB identifies
a flow by its headers and chooses a target with a **flow hash**: for TCP, a hash of the protocol,
source IP address, source port, destination IP address, destination port and the TCP sequence
number; for UDP, the same fields without the sequence number. It records the choice in a flow table,
so every later packet with the same headers goes to the same target.

```mermaid
flowchart LR
    P1["SYN from 198.51.100.7:51544\nto 3.218.40.11:443"] --> H["flow hash\n(protocol, src IP, src port,\ndst IP, dst port, TCP seq)"]
    P2["SYN from 198.51.100.7:51545\nto 3.218.40.11:443"] --> H
    P3["SYN from 203.0.113.90:40112\nto 3.218.40.11:443"] --> H
    H -->|"flow A"| T1["partner-gateway 10.40.1.17"]
    H -->|"flow B"| T2["partner-gateway 10.40.1.52"]
    H -->|"flow C"| T1
    FT["flow table:\nA to .17, B to .52, C to .17"] -.-> H
```

The diagram shows the two properties that matter. Two connections from the same client, differing
only in source port, can land on different targets — so balancing is per connection, not per client.
And once a flow is in the table, its target is fixed for the life of the connection; nothing about
the target's load, or about new targets joining, changes it.

Compare that with an ALB, which reads each HTTP request and picks a target per request. A client that
opens one connection and sends 10,000 requests over it puts all 10,000 on one NLB target, but spreads
them across all of an ALB's targets. That single difference is behind `L-02` (gRPC behind an NLB, in
doc 02), `N-04` and `C-04`.

## Pass-through, termination, and who the target thinks is calling

On a **TCP or UDP listener** the NLB passes the flow through. It does not complete a handshake of its
own; the client's SYN is delivered to the target, and the target's SYN-ACK goes back to the client.
On a **TLS listener** the NLB terminates TLS: it holds the certificate (from ACM), completes the TLS
handshake with the client, and opens a separate TCP connection to the target for each client
connection — still one target per client connection, but now the NLB is in the middle.

What the target sees as the source address depends on **client IP preservation**, a target group
attribute (`preserve_client_ip.enabled`). When it is on, the packets the target receives carry the
client's real address; when it is off, they carry an NLB address from the subnet. AWS defaults it on
for instance targets and for UDP, and off for IP targets using TCP or TLS. Riverbend turned it on for
`partner-gateway` so that the pods could log and rate-limit by seller address. With preservation off,
you can still recover the client address by enabling **Proxy Protocol v2** on the target group, a
small header the NLB prepends to each connection that the target must be configured to parse.

## Fixed addresses, zones and DNS

Each zone an NLB is enabled in has one IP address, which never changes; for an internet-facing NLB
you can supply an Elastic IP per zone. The NLB's DNS name resolves to the addresses of the zones that
currently have healthy targets. Each zone also has its own **zonal DNS name** (the zone name
prefixed to the NLB's name), useful for clients that want to stay in one zone.

By default, **cross-zone load balancing is off** for an NLB: the address in `use1-az1` forwards only
to targets in `use1-az1`. You can turn it on per load balancer or per target group. When it is on,
the NLB spreads flows across targets in all zones — and you pay inter-AZ data transfer for every byte
that crosses (doc 06). When it is off, each zone's share of traffic is decided by how clients choose
among the addresses DNS returns, which is roughly evenly, *regardless of how many targets each zone
has*.

```mermaid
flowchart TD
    DNS["rb-partner-nlb DNS name"] --> Q{"Healthy targets\nin each zone?"}
    Q -->|"all three zones healthy"| A3["returns 3 addresses\nclients spread about 1/3 each"]
    Q -->|"use1-az4 has none healthy"| A2["returns 2 addresses\naz4 removed from DNS"]
    Q -->|"no zone has a healthy target"| FO["fail open: returns all 3\nand routes to all targets"]
    A2 --> NOTE["clients that cached the az4\naddress keep sending there\nuntil they re-resolve"]
```

The bottom-right box is easy to miss. Removing a zone's address from DNS only helps clients that
resolve again. A client that resolved once and caches the result — many JVM-based integrations do —
keeps sending to the removed zone (`C-05` in doc 07).

## The idle timeout: how an NLB forgets a flow

Because an NLB keeps a table of flows, it needs a rule for removing flows that have ended without
anyone telling it — a client that crashed, a NAT device that forgot. That rule is the **idle
timeout**: if no packet passes in either direction for that long, the NLB removes the flow. A packet
that arrives later for a flow the NLB has forgotten gets a TCP reset from the NLB.

The numbers, as of late 2026:

- **TCP listeners:** 350 seconds by default; ⚠ **version** configurable from 60 to 6,000 seconds since
  September 2024 through the listener attribute `tcp.idle_timeout.seconds`. If you raise it above
  350, AWS advises also raising the connection-tracking timeout on the target instances' network
  interfaces (`TcpEstablishedTimeout`) to at least the same value, or the target side may forget the
  connection first (`N-12`).
- **TLS listeners:** **fixed at 350 seconds**, not configurable.
- **UDP:** a fixed, shorter idle timeout for UDP flows (120 seconds at the time of writing — check
  the current documentation).

TCP keepalive packets — empty segments sent periodically to show a connection is still alive —
restart the idle timer. AWS notes that keepalive packets on TLS connections must not carry data.

```mermaid
sequenceDiagram
    participant P as Logistics partner pool
    participant N as rb-partner-nlb (TLS, 350 s)
    participant G as partner-gateway pod
    P->>N: request on pooled connection 1 at 02:10:00
    N->>G: forwarded
    G-->>P: 200 OK
    Note over P,G: quiet night — no packets on connection 1 for 400 s
    Note over N: at 02:15:50 the NLB removes the idle flow
    P->>N: next request on connection 1 at 02:16:40
    N-->>P: TCP RST (flow unknown)
    P->>P: pool reports connection reset, retries on a new connection
    P->>N: new TLS handshake, request succeeds
```

This is `N-02`. The partner sees "connection reset by peer" on the first request after every quiet
spell, which looks to them like Riverbend is unreliable at night.

## Health, and failing open

NLB target groups use TCP, HTTP or HTTPS health checks. A TCP check proves only that the port accepts
a connection; an HTTP check can prove the application responds. Doc 05 covers health checking in
depth; three NLB-specific behaviours belong here.

First, with cross-zone off, **a zone with no healthy targets is removed from DNS**, as the earlier
diagram showed. Second, if **no zone has a healthy target, the NLB fails open**: it routes to all
registered targets regardless of health, on the reasoning that a health check failing everywhere is
more likely to be a broken health check than a dead fleet (`N-05`). Third, when a target becomes
unhealthy, the NLB stops sending it *new* flows, but existing flows to it continue unless you have
enabled `target_health_state.unhealthy.connection_termination.enabled` (and the corresponding behaviour
on deregistration, `N-09`). Long-lived connections to a sick target therefore stay sick until
something closes them.

## Lantern: long-lived connections and a scale-out that did nothing

Lantern, the log platform reused from earlier collections, ingests 10 TB an hour from 12,000 hosts.
Each host runs an agent holding one long-lived TCP connection, through an NLB, to a fleet of
`lantern-ingest` collectors. Before the incident there were 24 collectors.

```
Connections per collector     12,000 / 24 = 500
Bytes per agent               10 TB/h / 12,000 = 0.83 GB/h ≈ 231 KB/s
Bytes per collector           500 × 231 KB/s ≈ 116 MB/s  (~80% CPU)
```

The team added 12 collectors, expecting each to fall to about 67% of the previous load. Nothing
changed: the original 24 stayed at 80% and the new 12 sat idle. The agents' connections had been
hashed to the original 24 when they were opened, and they were never reopened.

How long would it take to rebalance on its own? Agents reconnect only when the host restarts, the
agent is upgraded, or a network error occurs — measured at about 2% of connections per hour.

```
Fair share with 36 collectors        12,000 / 36 = 333 connections each
Fraction reopened after t hours      1 − e^(−0.02 t)
New collectors at 90% of fair share  needs e^(−0.02 t) = 0.1  →  t = ln(10)/0.02 ≈ 115 hours
                                                               ≈ 5 days

After 24 h   reopened 1 − e^(−0.48) = 38%  → 4,573 re-hashed, 1/3 land on new collectors
             new: 1,524 / 12 = 127 each     old: 10,476 / 24 = 437 each
After 5 days reopened 1 − e^(−2.4)  = 91%  → new: 303 each   old: 348 each
```

```mermaid
xychart-beta
    title "Lantern connections per collector after adding 12 (fair share 333)"
    x-axis ["old, at scale-out", "new, at scale-out", "old, +24 h", "new, +24 h", "old, +5 days", "new, +5 days"]
    y-axis "connections" 0 --> 520
    bar [500, 0, 437, 127, 348, 303]
```

The fix is to make connections end on purpose (`N-04`). With a maximum connection age of 30 minutes
plus random jitter, every connection is re-hashed within half an hour, at a cost of
12,000 / 1,800 s ≈ 6.7 new connections per second — trivially small next to the 800 new flows per
second that a single NLCU covers.

## The NLCU, and what an NLB costs

An NLB is billed in **NLCUs** (Network Load Balancer Capacity Units), and like the ALB's LCU you pay
for the largest dimension each hour. The dimensions differ by listener type:

| Listener | New flows or connections per NLCU | Active per NLCU (per minute) | Bytes per NLCU |
|---|---|---|---|
| TCP | 800 /s | 100,000 | 1 GB/h |
| UDP | 400 /s | 50,000 | 1 GB/h |
| TLS | 50 /s | 3,000 | 1 GB/h |

The price in us-east-1 is $0.006 per NLCU-hour plus $0.0225 per load-balancer hour. Two worked
cases show how differently the dimensions behave.

```
rb-partner-nlb, peak hour (TLS listener)
  New TLS connections   210 /s ÷ 50          =  4.2 NLCU
  Active connections    10,200 ÷ 3,000       =  3.4 NLCU   (1,200 pooled + ~9,000 short-lived)
  Bytes                 3,100 req/s × 6 KB = 18.6 MB/s × 3,600 = 67 GB/h  =  67 NLCU  ← billed
  Cost                  67 × $0.006 = $0.40/h   →  about $293/month plus $16 fixed

Lantern ingest NLB (TCP listener)
  New flows             6.7 /s ÷ 800         =  0.008 NLCU
  Active flows          12,000 ÷ 100,000     =  0.12 NLCU
  Bytes                 10 TB/h = 10,000 GB/h =  10,000 NLCU  ← billed
  Cost                  10,000 × $0.006 = $60/h  →  about $43,800/month
```

```mermaid
xychart-beta
    title "Lantern ingest NLB, NLCU by dimension (billed = max)"
    x-axis ["new flows", "active flows", "processed bytes"]
    y-axis "NLCU" 0 --> 10500
    bar [0.008, 0.12, 10000]
```

The Lantern number is large, and it is not the largest Lantern network cost. With cross-zone load
balancing on, about two-thirds of those bytes cross a zone boundary, at $0.01 per GB in each
direction: 6,667 GB/h × $0.02 = $133 an hour, about **$97,300 a month** in inter-AZ charges — more
than twice the NLB itself. Doc 06 (`Z-03`) and doc 18 (`M-02`) work through the zone-aligned design
that removes it.

## PrivateLink: an NLB as a service front door

**AWS PrivateLink** lets another VPC — in another account, owned by another company — reach your
service privately, without VPC peering, transit gateways or the internet. You create a **VPC endpoint
service** backed by an NLB; the consumer creates an **interface endpoint** in their VPC, which places
a network interface in each of their chosen subnets. Their traffic goes from those interfaces through
PrivateLink to your NLB.

```mermaid
flowchart LR
    subgraph PARTNER["Logistics partner VPC (their account)"]
        APP["dispatch service\n400 pooled connections"] --> EP1["interface endpoint ENI\nuse1-az1"]
        APP --> EP2["interface endpoint ENI\nuse1-az2"]
    end
    subgraph RB["Riverbend VPC"]
        NLB["rb-partner-nlb\nendpoint service\nzones az1, az2, az4"]
        G1["partner-gateway pods az1"]
        G2["partner-gateway pods az2"]
        G4["partner-gateway pods az4"]
    end
    EP1 -->|"PrivateLink"| NLB
    EP2 -->|"PrivateLink"| NLB
    NLB --> G1
    NLB --> G2
    NLB --> G4
```

Two properties matter for design. The consumer can only place endpoint interfaces in zones where
your NLB is enabled — matched by **AZ ID**, not by zone name, because the name `us-east-1a` maps to
different physical zones in different accounts (`N-07`, and `Z-04` in doc 06). And PrivateLink
inherits all of the NLB's flow behaviour: the partners' 400-connection pools are 1,200 long-lived
flows, hashed once.

## The Gateway Load Balancer

The **Gateway Load Balancer** uses the same flow-hashing machinery to solve a different problem:
putting a horizontally scaled fleet of network appliances — firewalls, intrusion detection — in the
path of traffic without changing either end. Doc 02 drew Riverbend's egress design: route tables in
the app VPCs send internet-bound traffic to a **GWLB endpoint**; the endpoint delivers it through
PrivateLink to the GWLB; the GWLB wraps each original packet in **GENEVE** (a tunnelling encapsulation
on UDP port 6081) and sends it to an appliance chosen by flow hash; the appliance inspects it and
returns it; the GWLB unwraps it and the packet continues to the NAT gateway.

A stateful firewall must see **both directions of a flow**. The GWLB guarantees that the outbound and
return packets of one flow go to the same appliance (it hashes symmetrically). What it cannot
guarantee is what happens to a flow when its appliance disappears — that is a choice you make, with
the target group attributes `target_failover.on_deregistration` and `target_failover.on_unhealthy`.

```mermaid
stateDiagram-v2
    [*] --> Assigned: first packet hashed to firewall 2
    Assigned --> Assigned: packets in both directions
    Assigned --> Stranded: firewall 2 fails, policy no_rebalance
    Assigned --> Moved: firewall 2 fails, policy rebalance
    Stranded --> [*]: flow times out, client reconnects
    Moved --> Dropped: new firewall has no state for this flow
    Moved --> Continues: appliance supports mid-flow pickup
    Dropped --> [*]: client reconnects
    Continues --> [*]
```

With `no_rebalance` (the default), existing flows keep going to the failed appliance and are lost
until they time out. With `rebalance`, they are re-hashed to a healthy appliance — which helps only if
the appliance can accept a flow it did not see begin. Most stateful firewalls cannot, so `rebalance`
mostly converts "stranded for minutes" into "reset now", which is usually better (`N-10`).

## When an NLB is the wrong choice

Choose an NLB when you need what only it gives: fixed addresses, PrivateLink, non-HTTP protocols,
client source IPs visible on the packet, or very high connection rates with minimal added latency.
Do not choose it for HTTP services merely because it is "faster" — you lose every request-level
signal (`L-06` in doc 02) — and do not put long-lived, multiplexed protocols such as gRPC behind it
unless you also force connections to end. And if both ends of the path are your own services in
one cluster, you probably need neither an NLB nor an ALB (`L-04`).

## The failure catalogue

### N-01 · Cross-zone off plus uneven targets per zone makes one zone hot

**What you see.** One `partner-gateway` pod, in `use1-az4`, runs at 100% CPU with high latency while
the eight others idle at around 30%. Restarting it moves the problem to its replacement.

**Mechanism.** The pod topology spread had been set to `ScheduleAnyway`, and when `use1-az4` was short
of capacity the scheduler placed pods 4 / 4 / 1. With cross-zone off, each zone's NLB address receives
about a third of flows regardless of how many targets sit behind it:

```
Zone share of flows            1/3 each (clients pick among 3 DNS addresses)
use1-az1: 4 pods               33.3% / 4 = 8.3% of traffic per pod
use1-az2: 4 pods               8.3% per pod
use1-az4: 1 pod                33.3% on one pod — 4× the others
At 3,100 req/s                 az4 pod 1,033 req/s, every other pod 258 req/s
```

```mermaid
xychart-beta
    title "partner-gateway requests per pod, cross-zone off, 4/4/1 placement"
    x-axis ["az1 pods each", "az2 pods each", "az4 single pod"]
    y-axis "req/s" 0 --> 1100
    bar [258, 258, 1033]
```

**Confirm it.** Per-zone metrics on the NLB and pod counts per zone:

```bash
kubectl -n partner get pods -l app=partner-gateway \
  -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName --no-headers \
  | while read p n; do kubectl get node "$n" -L topology.kubernetes.io/zone --no-headers | awk '{print $NF}'; done \
  | sort | uniq -c
# zone names as Riverbend's account sees them (us-east-1d is use1-az4 here — see Z-04)
#   4 us-east-1a
#   4 us-east-1b
#   1 us-east-1d
```

**Recover.** Scale `partner-gateway` up until `use1-az4` has a comparable count, or temporarily turn on
cross-zone for the target group (`load_balancing.cross_zone.enabled = true`), accepting the inter-AZ
charge while you fix placement.

**Prevent.** Use `whenUnsatisfiable: DoNotSchedule` on the zone spread for NLB-backed services, alarm
on per-zone healthy host count skew, and decide explicitly whether this NLB runs cross-zone (even load,
inter-AZ cost) or zone-aligned (no cost, must keep per-zone capacity equal).

### N-02 · The TLS listener's fixed 350-second idle timeout drops idle pooled connections

**What you see.** Logistics partners report intermittent `connection reset by peer` errors, almost all
on the first request after a quiet period, clustered at night. The NLB's `TCP_ELB_Reset_Count` rises in
the same periods.

**Mechanism.** The partners' HTTP clients keep idle connections in their pools for up to 10 minutes.
The TLS listener forgets a flow after 350 seconds without packets and cannot be configured otherwise.
A request on a connection idle for longer reaches a flow the NLB no longer knows, and the NLB resets
it (sequence diagram above).

**Confirm it.** `TCP_ELB_Reset_Count` (resets generated by the NLB itself) correlates with low-traffic
hours, while `TCP_Target_Reset_Count` stays flat. The partner's logs show resets only on reused
connections.

**Recover.** Ask the partner to retry once on a reset for idempotent calls; most HTTP clients can be
configured to do this for stale pooled connections.

**Prevent.** Have clients evict pooled connections idle for more than about 300 seconds, or send TCP
keepalives more often than every 350 seconds. Put the number in the integration guide you give
partners, because it is their configuration, not yours, that has to change.

### N-03 · Client IP preservation plus hairpinning breaks self-connections

**What you see.** A webhook self-test in `partner-gateway`, which calls Riverbend's own public partner
endpoint, times out about one time in nine. Calls from outside never fail.

**Mechanism.** The pod connects to the NLB. The flow hash sometimes picks the same pod as the target.
With client IP preservation on, the packet arrives at the pod with *its own address as the source*. The
pod's reply is addressed to itself and never goes back through the NLB, so the handshake never
completes. With nine targets, roughly one call in nine hits itself.

```mermaid
sequenceDiagram
    participant G as partner-gateway pod 10.40.1.17
    participant N as rb-partner-nlb
    G->>N: SYN, source 10.40.1.17, to the NLB address
    N->>N: flow hash picks target 10.40.1.17 (itself)
    N->>G: SYN delivered with source 10.40.1.17 preserved
    G->>G: SYN-ACK addressed to 10.40.1.17 — delivered locally, not via the NLB
    Note over G,N: the original socket never sees a valid SYN-ACK, connect times out
```

**Confirm it.** The failure rate is close to 1 / (number of targets), and failures disappear when you
call the service's internal address instead.

**Recover.** Point the self-test at the internal Kubernetes Service.

**Prevent.** Do not route a service's calls to itself through an NLB with client IP preservation. If a
target genuinely needs to reach the NLB, disable preservation on that target group and use Proxy
Protocol v2 to carry the client address instead.

### N-04 · Long-lived TCP connections never rebalance after scale-out

**What you see.** Lantern adds 12 collectors to 24 because the fleet is at 80% CPU. The new ones receive
no connections; the old ones stay at 80%.

**Mechanism.** Derived above: agents' connections were hashed to the original 24 when opened and are
never reopened. Natural reconnection at 2% per hour takes about five days to bring the new collectors
to 90% of their fair share.

**Confirm it.** NLB `ActiveFlowCount` per target is not available directly, so count on the targets
(`ss -tn state established | wc -l` on each collector) and compare with registration time.

**Recover.** Ask a slice of the oldest connections to reconnect: have the most loaded collectors close a
few percent of their connections per minute (with jitter) so agents reconnect and re-hash. Do not
restart all collectors at once — 12,000 simultaneous reconnects is a reconnect storm (MicroservicesPOF's
`E-15`).

**Prevent.** Give connections a maximum age with jitter (30 minutes ± 5 minutes for Lantern), on the
client or enforced by the server, so balance converges continuously. The cost is about 6.7 new
connections per second.

### N-05 · The NLB fails open when every target is unhealthy

**What you see.** A bad deploy of the health endpoint makes every `partner-gateway` pod fail its check.
Instead of the NLB returning nothing, traffic keeps flowing to all pods — and since the pods are
actually fine, sellers notice nothing. A week later, a genuinely broken release behaves the same way,
and the NLB keeps sending traffic to pods that return errors.

**Mechanism.** When no zone has a healthy target, the NLB routes to all registered targets. This is
deliberate: a health check failing everywhere at once is more often the health check than the fleet.
It means "all unhealthy" never produces a clean outage at the load balancer — and also that the NLB
cannot protect you from a release that breaks everything.

**Confirm it.** `HealthyHostCount` is 0 in every zone while `ProcessedBytes` and `ActiveFlowCount`
continue.

**Recover.** If the targets are really broken, roll back the release; the NLB will not help.

**Prevent.** Alarm on `HealthyHostCount` reaching zero in any zone, and on all-zones-zero as a paging
alert. Keep health checks shallow enough that they fail only for the target's own problems (doc 05,
`H-01`), so that fail-open is the right behaviour when it happens.

### N-06 · The NLB was created without security groups and cannot be given any

**What you see.** You want to restrict which sources can reach an internal NLB, and discover that its
security group settings are unavailable.

**Mechanism.** ⚠ **version** NLBs have supported security groups since August 2023, but only if at least
one security group is associated when the NLB is created. An NLB created without them cannot have them
added later; filtering must happen on the targets instead, which with client IP preservation off means
the targets see only NLB addresses and cannot tell clients apart.

**Confirm it.** `aws elbv2 describe-load-balancers --names rb-ledger-internal-nlb --query
'LoadBalancers[0].SecurityGroups'` returns nothing.

**Recover.** Create a replacement NLB with security groups, register the same targets in new target
groups, and move DNS with a weighted record.

**Prevent.** Make security groups mandatory in your NLB module, even if the first rule is permissive.

### N-07 · A PrivateLink consumer cannot use the zone they want

**What you see.** A new logistics partner's endpoint creation fails for one of their subnets, or
succeeds but their traffic crosses zones inside their VPC and their latency is higher than expected.

**Mechanism.** Interface endpoints can only be placed in zones where the provider's NLB is enabled,
matched by AZ ID. The partner's `us-east-1a` is `use1-az6` in their account; Riverbend's NLB is enabled
in `use1-az1`, `use1-az2` and `use1-az4`. The zone names looked the same and were not.

**Confirm it.** Both sides run:

```bash
aws ec2 describe-availability-zones --region us-east-1 \
  --query 'AvailabilityZones[].[ZoneName,ZoneId]' --output table
```

**Recover.** The partner places endpoints in subnets whose AZ IDs match Riverbend's zones.

**Prevent.** Publish your endpoint service's AZ IDs — never zone names — in the integration guide, and
consider enabling the NLB in additional zones if a large consumer cannot match.

### N-08 · A TCP health check passes while the application is broken

**What you see.** A `partner-gateway` release has a configuration error and returns 500 for every
request. All targets stay healthy; the NLB sends them traffic; sellers see errors.

**Mechanism.** The target group used a TCP health check, which succeeds as soon as the port accepts a
connection. The process was up and listening; it was just wrong. An NLB has no HTTP status codes of its
own to notice the errors (`L-06`).

**Confirm it.** `aws elbv2 describe-target-groups --names partner-gateway --query
'TargetGroups[0].HealthCheckProtocol'` returns `TCP`.

**Recover.** Roll back.

**Prevent.** Use an HTTP or HTTPS health check against an endpoint that exercises the target's own
request path (doc 05), and emit request metrics from the application, because the NLB cannot.

### N-09 · Deregistration does not close existing connections

**What you see.** During a rolling update of `partner-gateway`, old pods are deregistered and, after the
deregistration delay, terminated. Logistics partners see a burst of resets and timeouts on their pooled
connections at every deploy.

**Mechanism.** Deregistration stops *new* flows to a target. Existing flows continue. With the target
group attribute `deregistration_delay.connection_termination.enabled` off (the default for TCP and TLS
target groups), the NLB does not close those flows when the delay ends; they are left to end on their
own. The pooled connections never end on their own, so they are still open when the pod is killed, and
the partner discovers this only on the next request.

**Confirm it.** Resets cluster at deploy times; `TCP_Target_Reset_Count` rises as pods exit.

**Recover.** Nothing to do mid-deploy except slow it down.

**Prevent.** Make the server close idle pooled connections gracefully during shutdown (respond with
`Connection: close`, or close idle connections after the in-flight request), set
`terminationGracePeriodSeconds` longer than the drain, and consider enabling connection termination at
the end of the delay so the cut-off is predictable. Doc 07 (`C-03`) and doc 10 (`I-01`) cover the full
draining sequence.

### N-10 · A Gateway Load Balancer appliance fails and its flows are stranded

**What you see.** One of Riverbend's six egress firewalls crashes. About a sixth of outbound
connections from every service hang until they time out; new connections work.

**Mechanism.** The target group used the default `no_rebalance` failover, so existing flows remained
pinned to the failed appliance. New flows were hashed to the five healthy ones.

**Confirm it.** `UnHealthyHostCount` on the GWLB target group shows one appliance; services' outbound
connection timeouts started at the same second.

**Recover.** Stranded flows recover as clients time out and reconnect. Shorter client timeouts on
outbound calls shorten the window.

**Prevent.** Choose the failover policy deliberately. With stateful firewalls that cannot pick up a
flow mid-stream, `rebalance` turns a long hang into an immediate reset, which most clients handle
better. Size the fleet so losing one appliance leaves enough capacity, and test appliance failure in a
game day — this path carries all egress.

### N-11 · A handful of UDP flows uses a handful of targets

**What you see.** Lantern's UDP syslog intake, behind its own NLB listener, is overloaded on 6 of 36
collectors while the other 30 receive nothing.

**Mechanism.** The syslog traffic arrives from six relay servers, each sending from one fixed source
port. Six distinct 5-tuples are six flows, so the flow hash can use at most six targets, whatever the
size of the fleet.

**Confirm it.** Count distinct source address and port pairs in a packet capture or in VPC Flow Logs
for the listener port.

**Recover.** Configure the relays to use a range of source ports, or add relays.

**Prevent.** For UDP behind an NLB, design for many distinct flows. If the senders cannot provide that,
move to TCP with many connections, or to a protocol with application-level balancing.

### N-12 · The idle timeout was raised on the NLB but not on the targets

**What you see.** After raising a TCP listener's idle timeout to 1,800 seconds so that a database proxy's
idle connections survive, some of those connections still fail after about 6 minutes idle — now with
timeouts rather than resets.

**Mechanism.** The NLB now keeps the flow for 30 minutes, but the target instance's network interface
tracks connections for a shorter time and forgets the flow first. Packets for the forgotten flow are
dropped at the target side, so the client waits rather than getting a reset.

**Confirm it.** Failures begin at the target ENI's connection-tracking timeout, not at the NLB's idle
timeout.

**Recover.** Lower the NLB idle timeout back to 350 seconds and rely on keepalives.

**Prevent.** When raising `tcp.idle_timeout.seconds` above 350, raise the targets' `TcpEstablishedTimeout`
to at least the same value, as AWS advises — or keep the default and send keepalives, which is usually
simpler.

## What to take away

1. An NLB decides once per flow, when the flow starts, by hashing its headers, and never revisits the
   decision. Load is spread by connection count, not by load, and existing connections never move.
2. Long-lived connections defeat scale-out: Lantern's 12 new collectors would need about five days to
   reach 90% of their fair share by natural reconnection. Give connections a maximum age with jitter so
   balance converges in minutes.
3. With cross-zone off, each zone receives about a third of the traffic regardless of how many targets
   it has, so uneven placement makes single targets hot (one pod at 4× its peers in `N-01`). Either keep
   per-zone capacity equal or turn cross-zone on and pay for it.
4. The NLB forgets idle flows: 350 seconds by default for TCP (configurable 60–6,000), fixed 350 for TLS.
   Clients that pool connections must evict or keep alive inside that window.
5. Client IP preservation makes the client's address visible on the packet — and makes hairpinning
   fail. Proxy Protocol v2 is the alternative when you need both.
6. The NLB fails open when every target is unhealthy and does not close existing flows on deregistration
   by default. Design health checks and shutdown so those defaults do the right thing.
7. NLB cost is usually bytes. Lantern's ingest NLB is about $43,800 a month in NLCUs, and cross-zone
   inter-AZ transfer would add about $97,300 more.
8. A GWLB puts appliances in the path of everything routed through it; decide in advance what happens
   to a failed appliance's flows, because the default leaves them stranded.
