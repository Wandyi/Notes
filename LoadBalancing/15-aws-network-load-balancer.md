# The AWS Network Load Balancer

[Doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md) built a layer-4 load balancer from the
packet up: it looks at addresses and ports, picks a backend when a connection starts, records the
choice in a connection table, and sends every later packet of that connection to the same place.
It never reads the bytes inside. The AWS **Network Load Balancer** (NLB) is that machine, run by AWS
on an internal distributed system you never see. This doc maps docs 03, 07 and 08 onto the NLB,
using Larkspur's `lk-sync-nlb` — the front door for 420,000 Larkspur Sync desktop agents, each
holding one TLS connection for about four hours.

The NLB looks simpler than the ALB: no rules, no HTTP, no status codes. That simplicity is real and
it is the reason to choose an NLB when you need what only it offers — fixed IP addresses, very high
connection rates, non-HTTP protocols, PrivateLink. But almost every NLB incident comes from three
properties that sound harmless until a fleet of long-lived connections meets them:

> **An NLB decides once per flow, at the moment the flow starts, and never revisits that decision;
> it keeps a flow inside the zone it arrived in unless you tell it otherwise; and it forgets a flow
> after a period of silence. For 420,000 four-hour connections, each of those three facts is a
> design decision you have to make on purpose.**

This doc owns the `N-…` scenarios. For depth beyond Larkspur — Gateway Load Balancer, UDP, the
Lantern log-agent fleet — read
[`../AWSLoadBalancingAutoscaling/04-network-and-gateway-load-balancers.md`](../AWSLoadBalancingAutoscaling/04-network-and-gateway-load-balancers.md),
whose `N-…` IDs mean different things (citations to it always name the collection).

---

## How an NLB forwards a flow

A **flow** is the NLB's unit of work. For TCP it is one connection: all the packets sharing one
five-tuple (protocol, source address and port, destination address and port — doc 02). When the
first packet of a new TCP flow arrives, the NLB chooses a target using a **flow hash**: AWS documents
it as a hash of the protocol, source and destination addresses and ports, and the TCP sequence
number. It records the choice, and every later packet of that connection goes to the same target for
the connection's whole life.

Two consequences follow, and both are the same ones doc 03 derived for any layer-4 balancer:

- **Balancing is per connection, not per client and not per request.** Two connections from the same
  laptop, differing only in source port, can land on different `sync-gw` instances. One connection
  carrying a thousand messages puts all thousand on one instance.
- **The choice is never revisited.** Nothing about a target's load, and nothing about new targets
  joining, moves an existing flow. Doc 08's `C-02` is the consequence: a Sync connection opened at
  09:00 is still on the same instance at 13:00.

The NLB is built on **Hyperplane**, AWS's internal distributed flow-tracking system (also behind NAT
gateways and PrivateLink). You cannot see or configure it; what matters for design is that flow state
is held by AWS, scaled by AWS, and that the NLB's capacity for new flows per second is very large —
large enough that Larkspur's 29 new connections per second is irrelevant to it. Doc 13 covers how it
is built.

---

## Static IPs per zone, and why Sync needs Elastic IPs

An ALB's IP addresses change as it scales: it adds and removes nodes and publishes them in DNS
(doc 13's `E-01`). An NLB is different. **Each zone the NLB is enabled in has exactly one IP address,
which does not change for the life of the load balancer**, and for an internet-facing NLB you can
supply an **Elastic IP** (an address you own in your account) for each zone instead of taking one
AWS assigns.

Recall from doc 01 why that is decisive for Sync: many of Larkspur's 9,000 customers run corporate
firewalls that allow outbound connections only to listed IP addresses. Their network teams allowlist
three addresses — one Elastic IP each in `use1-az1`, `use1-az2` and `use1-az4` — and those addresses
must not change. Using Elastic IPs rather than AWS-assigned ones adds one more protection: if
`lk-sync-nlb` ever has to be rebuilt, the replacement can take the same three addresses, and 9,000
firewall change requests are avoided.

```mermaid
flowchart LR
    AG["Sync agent"] -->|"resolve sync.larkspur.example"| DNS["DNS: returns the EIPs of\nzones with healthy targets"]
    AG -->|"TLS to one EIP"| N1["lk-sync-nlb in use1-az1\nEIP 1"]
    AG -.-> N2["lk-sync-nlb in use1-az2\nEIP 2"]
    AG -.-> N4["lk-sync-nlb in use1-az4\nEIP 3"]
    N1 -->|"cross-zone off:\nonly its own zone"| G1["sync-gw x 11\nuse1-az1"]
    N2 --> G2["sync-gw x 11\nuse1-az2"]
    N4 --> G4["sync-gw x 11\nuse1-az4"]
```

The NLB's DNS name returns the addresses of the zones that currently have healthy targets; a zone
with none is removed from the answer. ⚠️ The allowlist is a long-term commitment in the other
direction too. Adding a fourth zone later means a fourth address, and 9,000 customers' firewall teams
must add it before any agent can use it. Choose the zones once.

---

## TLS listener or TCP passthrough for Sync

An NLB listener can be **TCP**, which passes the flow through untouched — the agent's TLS handshake
goes all the way to `sync-gw` — or **TLS**, which terminates TLS on the NLB using a certificate from
AWS Certificate Manager (ACM) and opens a separate TCP connection to the target for each client
connection. Doc 09 explains termination versus passthrough in general. Here is the Sync decision.

### The bill does not decide it

Recall the NLCU arithmetic from doc 01 (us-east-1, late 2026; check current pricing):

```
                       TLS listener                    TCP listener (TLS on sync-gw)
New connections:       29 ÷ 50       ≈ 0.6 NLCU        29 ÷ 800        ≈ 0.04 NLCU
Active connections:    420,000 ÷ 3,000 = 140 NLCU      420,000 ÷ 100,000 = 4.2 NLCU
Processed bytes:       227 GB/h      = 227 NLCU  ←     227 GB/h        = 227 NLCU  ←
Billed:                227 NLCU × $0.006 ≈ $1.36/h     the same, $1.36/h
```

Bytes dominate both, so the bill is identical. It is worth knowing how far that holds. The TLS
listener's active-connection dimension is fixed at 140 NLCU; bytes stay larger only while:

```
Bytes per hour  > 140 GB
420,000 agents × b bytes/s × 3,600 s  > 140,000,000,000
b  > 140,000,000,000 ÷ 1,512,000,000  ≈ 92.6 bytes per second per agent
Today each agent averages 150 B/s, so bytes win with about 38% to spare.
```

If a future protocol change (compressed heartbeats, say) cut per-agent traffic below about 93 bytes
per second, the TLS listener would start costing more than the TCP one, by up to 140 − 4.2 ≈ 136
NLCU-hours per hour. Today it does not, so decide on other grounds.

### The grounds that do decide it

| Question | TLS on the NLB | TCP passthrough, TLS on `sync-gw` |
|---|---|---|
| Who renews the certificate? | ACM, automatically | Larkspur's own tooling on 33 instances (doc 09's `T-01`) |
| CPU for handshakes | on AWS | on `sync-gw` — but only 29 new connections/s, so negligible |
| Can `sync-gw` see a client certificate? | no — the NLB terminates TLS and does not forward the client certificate (check current documentation) | yes |
| Idle timeout | 350 s, not configurable for TLS listeners (check current documentation) | 350 s default, configurable 60–6,000 s ⚠ version (September 2024) |
| NLB access logs | yes — NLB access logs are produced only for TLS listeners | none; you would rely on VPC Flow Logs |
| TLS policy changes | one API call (doc 09's `T-05` still applies) | a fleet rollout |

Larkspur chose the TLS listener, as doc 01 records, for three reasons drawn from that table: Sync
agents authenticate with a token that `sync-gw` checks against `auth-svc`, not with client
certificates, so passthrough buys nothing on identity; automatic renewal removes an expiry incident
class across 33 instances; and access logs give per-connection TLS data (handshake time, protocol,
cipher) for the agent fleet, which matters when a customer's TLS-inspecting proxy breaks
connections. The listener uses ALPN policy `None` (the agent protocol is not HTTP) and a TLS 1.3/1.2
security policy:

```bash
aws elbv2 create-listener --load-balancer-arn "$LK_SYNC_NLB_ARN" \
  --protocol TLS --port 443 \
  --certificates CertificateArn="$SYNC_CERT_ARN" \
  --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06 \
  --alpn-policy None \
  --default-actions Type=forward,TargetGroupArn="$TG_SYNC_GW"
```

Write down the conditions that would reverse the decision, because each is plausible: agents moving
to device certificates (passthrough becomes necessary), a heartbeat interval longer than 350 seconds
(`N-03` — passthrough lets you raise the timeout), or per-agent traffic falling below about 93 bytes
per second (the TLS listener starts costing more).

---

## Who the target thinks is calling: client IP preservation and PROXY protocol v2

Doc 03's `F-01` is the problem: a load balancer that rewrites the source address hides the client
from the backend. An NLB offers two remedies.

**Client IP preservation** (target-group attribute `preserve_client_ip.enabled`) makes the packets
arriving at the target carry the client's real source address. AWS enables it by default for
`instance` targets, and disables it by default for `ip` targets using TCP or TLS; for UDP it is always
on. Check the documentation for the exact matrix for your target type and listener protocol, because
it has changed over the NLB's life. `sync-gw` instances are registered by instance ID, so preservation
is on, and `sync-gw` sees each agent's public address — which it uses to rate-limit reconnects per
customer network.

**PROXY protocol v2** (`proxy_protocol_v2.enabled`) leaves the packet's source address as the NLB's
own, and instead prepends a small binary header to the start of each connection carrying the
original addresses and ports (plus, for PrivateLink traffic, the consumer's VPC endpoint ID). The
target must be configured to read that header before anything else on the connection — doc 03's
`F-06`, and `N-10` below, are what happens when only one side is configured.

Preservation has two costs that catch people:

- **The target's security group now sees client addresses**, not the NLB's. A rule that allows only
  the VPC's CIDR silently drops every agent (`N-05`).
- **A target cannot connect to itself through the NLB.** If the flow hash picks the same target that
  opened the connection, the SYN arrives at the target with its own address as the source; its reply
  is delivered locally instead of back through the NLB, and the connection never completes. AWS
  documents this as NAT loopback (hairpinning) being unsupported with client IP preservation on
  (`N-04`; doc 03's `F-07` is the general form).

```mermaid
sequenceDiagram
    participant G as sync-gw 10.20.1.41 (self-probe)
    participant N as lk-sync-nlb
    G->>N: SYN to EIP 1 from 10.20.1.41
    N->>N: flow hash picks target 10.20.1.41 — itself
    N->>G: SYN delivered with source 10.20.1.41 preserved
    G->>G: SYN-ACK addressed to 10.20.1.41 stays on the host
    Note over G,N: the probe's socket never sees a valid SYN-ACK — connect times out
```

---

## The idle timeout: how an NLB forgets a flow

Because an NLB tracks flows, it needs a rule for removing flows whose endpoints vanished without
closing — a laptop lid shut, a NAT device that forgot. That rule is the **idle timeout**: if no
packet passes in either direction for that long, the NLB removes the flow. A packet that arrives
later for a forgotten flow is answered with a TCP reset from the NLB, counted in
`TCP_ELB_Reset_Count`.

As of late 2026:

- **TCP listeners:** 350 seconds by default, ⚠ version (September 2024) configurable from 60 to
  6,000 seconds with the listener attribute `tcp.idle_timeout.seconds`. If you raise it, AWS advises
  raising the connection-tracking timeout on the targets' network interfaces to match, or the target
  side forgets the connection first.
- **TLS listeners:** 350 seconds, and not configurable at the time of writing — check the current
  documentation before relying on that either way.

Sync heartbeats every 30 seconds, so every flow sees a packet at least every 30 seconds:

```
Heartbeat interval:     30 s
NLB idle timeout:       350 s
Margin:                 350 ÷ 30 ≈ 11 consecutive heartbeats could be lost before the NLB forgets
```

Now change one number. Suppose the desktop team, chasing laptop battery life, proposes moving the
heartbeat to every 10 minutes — further than the 5-minute battery-saver mode that already caused
trouble with customers' firewalls in doc 08's `C-09`. (`sync-gw`'s own 90-second dead-agent timer,
from doc 08, would have to change too; assume it is raised to match.) For an agent that receives no push notification in that time, the
connection now goes silent for longer than the NLB remembers it:

```mermaid
sequenceDiagram
    participant A as Sync agent
    participant N as lk-sync-nlb (TLS, 350 s)
    participant G as sync-gw
    A->>N: heartbeat at t = 0
    N->>G: forwarded
    Note over N: no packets — flow removed at t = 350 s
    G->>N: push notification at t = 400 s
    N-->>G: RST — flow unknown, notification lost
    A->>N: next heartbeat at t = 600 s
    N-->>A: RST
    A->>N: reconnect — new TLS handshake, token check at auth-svc
```

The arithmetic of that proposal:

```
Upper bound — every agent quiet, so every
agent reconnects every 600 s:            420,000 ÷ 600 s          = 700 reconnects/s
  versus today:                                                     29 /s (24× more)
New TLS connections on the NLB:          700 ÷ 50                 = 14 NLCU (still below bytes)
Token checks added to auth-svc:          700 /s on top of 4,000   ≈ +17.5%
Fraction of each cycle the agent is
unknowingly disconnected:                (600 − 350) ÷ 600        ≈ 42%
```

The 42% is the real cost: for nearly half of every ten minutes, a notification for that agent hits a
dead flow and is lost or delayed until the agent reconnects. And because the listener is TLS, the
idle timeout cannot be raised to fix it (`N-03`). The right answer to the battery problem is a TCP
keepalive at the operating-system level every 5 minutes or less — keepalive probes carry no data,
cost almost no battery, and reset the NLB's timer — with the application heartbeat at whatever
interval the product needs.

---

## Health checks on the NLB

NLB target groups support **TCP**, **HTTP** and **HTTPS** health checks. Doc 07 explains what a check
should test; the NLB-specific trap is how little a TCP check tests.

A TCP health check succeeds when the target completes a TCP handshake. On Linux the **kernel**
completes the handshake for any listening socket and places the connection in the accept queue —
whether or not the application ever calls `accept()`. So a `sync-gw` process whose event loop is
deadlocked still passes a TCP check until its accept queue fills (doc 02's `W-03`), while every agent
connection to it hangs. That is `N-07`.

Larkspur runs an HTTP check against `sync-gw`'s health endpoint on a separate port, served by the
**same event loop** that serves agents, so a wedged loop fails the check:

```bash
aws elbv2 modify-target-group --target-group-arn "$TG_SYNC_GW" \
  --health-check-protocol HTTP --health-check-port 8081 --health-check-path /healthz \
  --health-check-interval-seconds 10 --health-check-timeout-seconds 5 \
  --healthy-threshold-count 3 --unhealthy-threshold-count 2 --matcher HttpCode=200
# NLB health-check ranges and defaults have changed over time; check your version's limits.
```

That gives the same detection budget as the tuned ALB: removal within about 20 seconds, admission in
about 30. What removal does to *existing* flows is a separate question. When a target becomes
unhealthy the NLB stops sending it new flows; whether it also closes the flows it already has is
governed by the target-group attribute `target_health_state.unhealthy.connection_termination.enabled`.
Check its default in your version and set it explicitly. For `sync-gw`, Larkspur sets it to `true`:
an instance that fails its check is not serving agents, and an agent whose connection is reset
reconnects to a healthy instance within its jitter window, rather than sitting on a dead connection
until its own heartbeat times out.

Like the ALB, the NLB **fails open**: if no zone has a healthy target, it routes to all registered
targets regardless of health, on the same reasoning (doc 07's `H-07` is the opposite design, fail
closed, and why it is worse).

---

## Cross-zone load balancing and the zone-skew problem

By default, **cross-zone load balancing is off on an NLB**: the node in `use1-az1` forwards only to
targets in `use1-az1`. Each zone's share of traffic is therefore decided by how clients choose among
the addresses DNS returns — not by how many targets each zone has. You can turn cross-zone on for the
whole NLB (`load_balancing.cross_zone.enabled`) or per target group. Unlike the ALB, an NLB's
cross-zone traffic is charged as inter-AZ data transfer.

### The skew from doc 01, and what it means at peak

Recall from doc 01 the first pilot's measured zone shares: `use1-az1` 46%, `use1-az2` 31%,
`use1-az4` 23%, caused by corporate DNS resolvers that cache one answer for a whole building and by
clients that always try the first address. With cross-zone off:

```
use1-az1:   420,000 × 0.46 ÷ 11    ≈ 17,564 connections per instance   (88% of the 20,000 ceiling)
use1-az2:   420,000 × 0.31 ÷ 11    ≈ 11,836
use1-az4:   420,000 × 0.23 ÷ 11    ≈  8,782
```

The fleet was sized (doc 01) so that any two zones could hold all 420,000 connections at 19,091 per
instance. That sizing assumed an even spread. Now fail `use1-az2` at peak.

### Losing `use1-az2` with cross-zone off

The zone's NLB node and its 11 instances are gone. Its 31% of agents — 420,000 × 0.31 = 130,200 —
lose their connections. The NLB's DNS stops returning EIP 2, because the zone has no healthy targets;
when those agents re-resolve, they get EIPs 1 and 3 and reconnect to one of them. How they split
between the two depends on the same resolver behaviour that caused the skew, so compute both a
proportional split (displaced agents follow the existing 46 : 23 ratio) and an even split:

```
Proportional split (46 : 23, i.e. 2/3 : 1/3):
  use1-az1:   46% + 31% × 2/3   = 66.7%  →  420,000 × 0.667 ÷ 11   ≈ 25,455 per instance
  use1-az4:   23% + 31% × 1/3   = 33.3%  →  420,000 × 0.333 ÷ 11   ≈ 12,727 per instance
Even split:
  use1-az1:   46% + 15.5%       = 61.5%  →  420,000 × 0.615 ÷ 11   ≈ 23,482 per instance
  use1-az4:   23% + 15.5%       = 38.5%  →  420,000 × 0.385 ÷ 11   ≈ 14,700 per instance
Ceiling:                                                             20,000
Heartbeat p99 crosses 1 s above about:                               22,000 (doc 01)
```

Either way, `use1-az1` goes past the ceiling and past the point where heartbeat acknowledgements slow
down, while `use1-az4` has room to spare. The zone-survival sizing was correct for the fleet and wrong
for the zone. On top of that, the 130,200 displaced agents reconnect at once: with a 0–30 s jitter,
130,200 ÷ 30 s ≈ 4,340 token checks per second arrive at `auth-svc`, on top of its normal 4,000. That
is why doc 08's `C-03` sizes the agent's jitter for the worst event rather than for one instance:
with its recommended 7-minute window, 130,200 ÷ 420 s ≈ 310 per second.

### Losing `use1-az2` with cross-zone on

With cross-zone on, each NLB node spreads flows across all healthy targets in every zone. In normal
operation that gives 420,000 ÷ 33 ≈ 12,727 per instance whatever the skew. When `use1-az2` fails, the
flows that were on its 11 instances break — one-third of all flows, 140,000, because with cross-zone
on those instances held flows from every entry zone — and reconnect across the remaining 22:

```
After losing use1-az2:   420,000 ÷ 22   ≈ 19,091 per instance   (under the 20,000 ceiling)
```

That is the number the original sizing promised. Cross-zone on is what makes the doc 01 sizing true.

### What cross-zone costs, and the alternatives

With three zones of equal target count, a flow arriving at any zone's node goes to a target in a
different zone two times in three. Every byte of those flows crosses a zone boundary, charged at
about $0.01 per GB in each direction (check current pricing):

```
Sync bytes per hour:                       227 GB
Crossing zones:                            227 × 2/3                ≈ 151 GB/h
Charge:                                    151 GB × $0.02           ≈ $3.03 per hour
Per month:                                 $3.03 × 730 h            ≈ $2,210
For comparison, lk-sync-nlb itself:                                  ≈ $1,010 per month
```

The inter-AZ charge is more than twice the load balancer. Two alternatives keep cross-zone off:

- **Size each zone for the skew.** Using the proportional-split assumption for every possible zone
  failure, the worst case for each zone is: `use1-az1` must hold 280,000 when `use1-az2` fails
  (14 instances); `use1-az2` must hold about 241,100 when `use1-az1` fails (13); `use1-az4` must hold
  about 178,900 when `use1-az1` fails (9). That is 14 + 13 + 9 = **36 instances instead of 33**, and it
  is only as good as the assumption that the skew stays at 46 / 31 / 23.
- **Remove the skew at the source.** Larkspur ships the agent. If the agent shuffles the three
  addresses it resolves and picks one at random, the "first address" half of the skew disappears, and
  per-building resolver caching no longer matters because each laptop chooses independently. The cost
  is an agent release and the months it takes the installed base to upgrade.

Larkspur turned cross-zone on for the `sync-gw` target group immediately (`N-01`), accepted the
$2,210 a month as the price of zone survival, shipped address shuffling in the next agent release,
and plans to revisit cross-zone once the measured skew is close to a third each.

---

## Security groups on an NLB, and on its targets

⚠ version (August 2023). NLBs can have security groups, like ALBs — but AWS required them to be
associated when the NLB is created; an NLB created without one could not have one added later. Check
whether that is still true in your account before relying on it; either way, create every NLB with a
security group, even a permissive one.

The target side matters more, because of client IP preservation. With preservation on, packets reach
`sync-gw` from the agents' public addresses. The instance security group must allow those addresses
on port 443 — for an internet-wide fleet of 9,000 customers that is effectively `0.0.0.0/0` — or, if
the NLB has a security group, reference that security group in the target's inbound rule, which AWS
documents as the way to allow traffic that came through the NLB (confirm the behaviour for your
target type and preservation setting). The health-check port 8081 must also be allowed from the
NLB's subnets. `N-05` is the incident in which only the second rule existed.

---

## Deregistration, draining, and connections that never finish

When a target is deregistered, the NLB stops sending it new flows and waits the **deregistration
delay** (`deregistration_delay.timeout_seconds`, default 300 s) for existing flows to end. For HTTP
behind an ALB that wait is plenty, because requests finish in milliseconds. For Sync it is nearly
useless, because agents reconnect only every four hours on average:

```
Fraction of agents that reconnect on their own in 300 s
(exponential, mean 4 h = 14,400 s):     1 − e^(−300/14,400) ≈ 1 − e^(−0.0208) ≈ 2.1%
Connections that leave on their own:    12,727 × 0.021       ≈ 262
Still open when the delay ends:         12,727 − 262         ≈ 12,465
```

What happens to those 12,465 depends on `deregistration_delay.connection_termination.enabled`. With it
off (the default for TCP and TLS target groups), the NLB does not close them when the delay ends;
they stay open until something else ends them — usually the instance being terminated a moment later,
which drops them all at once. With it on, the NLB resets them at the end of the delay. Either way,
about 12,465 agents reconnect within a couple of seconds — about 6,200 per second at `auth-svc`, the
reconnect storm of doc 08's `C-03` — and the 300-second "drain" did almost nothing (`N-06`).

The fix is to make `sync-gw` drain itself. On shutdown, an instance tells its agents to reconnect,
spread over ten minutes, and only then exits:

```
Self-drain over 600 s:                  12,727 ÷ 600 s       ≈ 21 reconnects/s
Deregistration delay:                   660 s (drain plus margin), connection termination on
                                        for stragglers
Rolling deploy, one instance per zone at a time:
  reconnect rate                        3 × 21               ≈ 64 /s at auth-svc
  waves                                 33 ÷ 3               = 11
  duration                              11 × 11 min          ≈ 2 hours
```

Two hours is slow for a deploy, and it is the honest cost of four-hour connections. The alternative
is a deploy that causes 33 separate reconnect storms.

---

## Long-lived connections and scale-out

Doc 08's `C-02` derives the most important consequence of "decide once per flow": `sync-gw` was
planned at 12,727 connections per instance and observed at 19,800 on the oldest instances, because
connections that move only when agents reconnect accumulate wherever they landed. A scale-out shows
the effect most clearly. Suppose Larkspur adds one instance per zone, 33 → 36, at 15:00 (with cross-zone on). The fair
share becomes 420,000 ÷ 36 ≈ 11,667. Assuming agents reconnect at random with a 4-hour mean:

```
Reconnected after t hours:     1 − e^(−t/4); each reconnect lands on any of 36 instances

After 1 h:   22.1% = 92,904 reconnects
             each new instance:  92,904 ÷ 36                                   ≈ 2,581
             each old instance:  (420,000 − 92,904) ÷ 33 + 2,581              ≈ 12,493
After 4 h:   63.2%  →  new ≈ 7,374     old ≈ 12,057
After 12 h:  95.0%  →  new ≈ 11,086    old ≈ 11,720
```

An hour after a scale-out meant to relieve the fleet, the new instances hold 22% of their fair share
and the old ones have dropped by 2%. If the scale-out was a reaction to an afternoon problem, it did
nothing that afternoon (`N-02`).

The fix is to make connections end: a **maximum connection age** with random jitter, enforced by
`sync-gw`. Doc 08 sets Larkspur's baseline at 6 hours ± 20%, which bounds rebalancing to 7.2 hours
whatever the tail of agent behaviour, for about 19 extra reconnects per second. That fixes "never";
it does not make an afternoon scale-out useful that afternoon. If you need a fleet that converges
within an hour, the age has to be about an hour, and the cost rises accordingly:

```
Reconnects with a 60-minute maximum age:   420,000 ÷ 3,600 s     ≈ 117 /s   (vs 29 today)
New TLS connections on the NLB:            117 ÷ 50              ≈ 2.3 NLCU (bytes still 227)
Extra token checks at auth-svc:            117 − 29              ≈ 88 /s against 4,000
```

Both costs are small next to the NLB's capacity and `auth-svc`'s load; the real price of a short age
is that every agent drops and re-establishes its session once an hour, which the agent must make
invisible to the user. Larkspur keeps the 6-hour age and handles urgent rebalancing with deliberate
shedding from the hottest instances (doc 08's `C-02`, and `N-02` below).

---

## PrivateLink endpoint services

**AWS PrivateLink** lets another VPC — in another account, owned by another company — reach your
service over private addresses, without the internet, peering or transit gateways. You create a
**VPC endpoint service** backed by an NLB; the consumer creates an **interface endpoint** in their
VPC. Larkspur's larger customers with workloads in AWS have asked to reach Sync this way, keeping
their agents' traffic off the internet entirely.

Three properties shape the design. Consumers can only place endpoints in zones where `lk-sync-nlb` is
enabled, matched by **AZ ID** (`use1-az1`), not by zone name, because `us-east-1a` names different
physical zones in different accounts. PrivateLink connections inherit all of the NLB's flow
behaviour — they are long-lived flows, hashed once. And the source address a target sees for
PrivateLink traffic is not the consumer's own address (AWS documents the details; check them for
your configuration), so if `sync-gw` needs to know which customer endpoint a connection came from,
PROXY protocol v2 carries the VPC endpoint ID in its header. The AWS collection's doc 04 walks
through an endpoint service for partner traffic in full.

---

## An NLB in front of an ALB

An NLB target group can have target type `alb`: the NLB forwards TCP flows to an ALB, which then does
layer-7 routing. The combination exists for one reason — to give an ALB's request-level routing a
set of static IP addresses — and it is how you would answer a customer who must allowlist addresses
for an HTTP API.

Larkspur does not need it today, because only Sync customers allowlist. If Halvorsen's network team
demanded fixed addresses for `api.larkspur.example`, the arithmetic of putting an NLB with a TCP
listener in front of `lk-api-alb` is:

```
NLB processed bytes, peak:     648 GB/h → 648 NLCU × $0.006         ≈ $3.89 per hour
NLB processed bytes, average:  281 GB/h → 281 × 730 h × $0.006      ≈ $1,231 per month
Plus the NLB's fixed charge:                                         ≈ $16 per month
```

That is about $1,250 a month — roughly doubling the cost of the API front door — for static
addresses. Constraints to check in the documentation before choosing it: the NLB listener must be TCP
on the same port as the ALB listener, the NLB's health checks target the ALB, and an `alb` target
group holds a single ALB. The alternatives are AWS Global Accelerator, which provides two static
anycast addresses in front of an ALB (doc 11 and
[`../AWSLoadBalancingAutoscaling/09-global-traffic-route53-global-accelerator-cloudfront.md`](../AWSLoadBalancingAutoscaling/09-global-traffic-route53-global-accelerator-cloudfront.md)),
or telling the customer to allowlist by DNS name with a proxy that resolves it — which most corporate
firewalls can now do.

---

## Commands you will use

```bash
# Which addresses does the NLB have, per zone?
aws elbv2 describe-load-balancers --names lk-sync-nlb \
  --query 'LoadBalancers[0].AvailabilityZones[].[ZoneName,LoadBalancerAddresses[0].IpAddress,LoadBalancerAddresses[0].AllocationId]' \
  --output table

# Target-group behaviour for long-lived flows
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_SYNC_GW" --attributes \
  Key=load_balancing.cross_zone.enabled,Value=true \
  Key=deregistration_delay.timeout_seconds,Value=660 \
  Key=deregistration_delay.connection_termination.enabled,Value=true \
  Key=target_health_state.unhealthy.connection_termination.enabled,Value=true
aws elbv2 describe-target-group-attributes --target-group-arn "$TG_SYNC_GW" --output table

# Per-zone flows: is one zone carrying more than its share?
for az in us-east-1a us-east-1b us-east-1d; do   # map names to AZ IDs in your account first
  aws cloudwatch get-metric-statistics --namespace AWS/NetworkELB \
    --metric-name ActiveFlowCount_TLS \
    --dimensions Name=LoadBalancer,Value=net/lk-sync-nlb/8b3e2f1a7c6d5e40 Name=AvailabilityZone,Value=$az \
    --start-time 2026-11-17T15:00:00Z --end-time 2026-11-17T16:00:00Z --period 300 --statistics Average
done

# Who is resetting connections: client, target, or the NLB itself?
for m in TCP_Client_Reset_Count TCP_Target_Reset_Count TCP_ELB_Reset_Count; do
  aws cloudwatch get-metric-statistics --namespace AWS/NetworkELB --metric-name $m \
    --dimensions Name=LoadBalancer,Value=net/lk-sync-nlb/8b3e2f1a7c6d5e40 \
    --start-time 2026-11-17T00:00:00Z --end-time 2026-11-18T00:00:00Z --period 300 --statistics Sum
done

# Connections per sync-gw instance (the NLB does not publish per-target flow counts)
ss -Htn state established '( sport = :443 )' | wc -l
```

---

## The NLB failure catalogue

### N-01 · Zone skew with cross-zone off puts 46% in `use1-az1`

**What you see.** In the pilot, `sync-gw` instances in `use1-az1` run hotter than the rest:
heartbeat-acknowledgement p99 creeps toward a second at peak while `use1-az4` instances idle. The
game-day simulation of losing `use1-az2` pushes `use1-az1` past its ceiling.

**Mechanism.** With cross-zone off, each zone's share is set by clients' choice of DNS address, which
corporate resolver caching and first-address preference skew to 46 / 31 / 23. That is 17,564
connections per `use1-az1` instance in normal operation, and 23,482 to 25,455 after losing
`use1-az2`, against a ceiling of 20,000 (derived above).

**Confirm it.** `ActiveFlowCount_TLS` per `AvailabilityZone` dimension, divided by healthy hosts per
zone; on the instances, `ss` connection counts grouped by zone.

**Recover.** Turn on cross-zone for the `sync-gw` target group. New flows spread immediately; existing
flows stay where they are until they reconnect, so combine it with a gentle shed from the hottest
instances (`N-02`).

**Prevent.** Decide cross-zone explicitly for every NLB: on (even load, inter-AZ charges — `N-08`) or
off with per-zone capacity sized for the measured skew (36 instances instead of 33 for Sync). Remove
the skew at the source by having the agent pick among resolved addresses at random.

### N-02 · Long-lived connections never rebalance after a target is added

**What you see.** Three `sync-gw` instances are added at 15:00 to relieve the fleet. An hour later
they hold about 2,600 connections each while the old instances still hold about 12,500. The incident
the scale-out was meant to fix continues.

**Mechanism.** The NLB places each flow once. Only agents that reconnect are re-placed, and with a
4-hour mean lifetime only 22% do in the first hour (derived above). Doc 08's `C-02` is the general
form, including the 19,800 observed on the oldest instances.

**Confirm it.** Per-instance connection counts against instance launch time; `NewFlowCount_TLS` is
unchanged after the scale-out while `ActiveFlowCount_TLS` per new instance stays low.

**Recover.** Have the most loaded instances shed connections deliberately, with jitter, so agents
re-hash — doc 08's `C-02` uses 2 per second per instance, which adds about 18 reconnects per second
at `auth-svc`. ⚠️ Do not restart the old instances to force a rebalance — each restart is a
12,727-agent reconnect storm (`C-03`).

**Prevent.** A maximum connection age with jitter, enforced by `sync-gw` — 6 hours ± 20% as doc 08's
baseline (about 19 extra reconnects per second), or about an hour if scale-outs must help within the
hour (about 117 reconnects per second, 2.3 NLCU) — and scaling out before instances approach their
ceiling, because capacity added to this fleet arrives hours later.

### N-03 · The idle timeout kills quiet connections

**What you see.** After a release that lengthens the idle-laptop heartbeat interval to 10 minutes, push
notifications arrive minutes late for many users, `TCP_ELB_Reset_Count` rises sharply, and
`auth-svc` token checks jump from about 29 toward the 700 per second derived above as the upper bound.

**Mechanism.** The TLS listener forgets a flow after 350 seconds of silence. With 600-second heartbeats,
every quiet agent's flow is forgotten mid-cycle; notifications sent to it are reset, and the agent
discovers the break only at its next heartbeat (derived above: 700 reconnects per second, agents
unknowingly disconnected for about 42% of each cycle).

**Confirm it.** `TCP_ELB_Reset_Count` — resets the NLB generated itself — rises with the release, while
`TCP_Target_Reset_Count` is flat; agents' reconnect interval clusters at 600 seconds.

**Recover.** Revert the heartbeat interval. Raising the timeout is not available on a TLS listener.

**Prevent.** Keep some packet on every flow more often than the idle timeout: an application heartbeat
under 350 seconds, or an OS-level TCP keepalive every 5 minutes or less if the heartbeat must be long.
On a TCP listener you could raise `tcp.idle_timeout.seconds` instead — and must then raise the target
side's connection-tracking timeout to match. Remember that the NLB is only one stateful device on the
path: doc 08's `C-09` is the same failure caused by customers' own firewalls, which forget idle
connections after as little as 4 minutes and which no NLB setting can change.

### N-04 · Client IP preservation makes self-connections time out

**What you see.** `sync-gw`'s built-in end-to-end probe, which dials `sync.larkspur.example` once a
minute to test the full path, times out about 3% of the time. Probes from outside AWS never fail.

**Mechanism.** With client IP preservation on, a probe whose flow is hashed back to the instance that
sent it never completes its handshake (the sequence diagram above). With cross-zone on, the chance is
1 in 33 per probe; with cross-zone off and the probe choosing among three addresses, it is
1/3 × 1/11 = 1/33 as well — about 3.0% either way.

**Confirm it.** The failure rate is close to 1 ÷ (number of targets), failures are all connect
timeouts, and they vanish when the probe dials an address outside the NLB.

**Recover.** Run the end-to-end probe from outside the target fleet — a small canary instance that is
not a target, or an external synthetic-monitoring service.

**Prevent.** Never route a target's own calls through an NLB that preserves client IPs. If a target
must use the NLB, put it in a target group with preservation off and carry the client address with
PROXY protocol v2.

### N-05 · Target security groups must allow client addresses

**What you see.** On the first day `sync-gw` moves behind `lk-sync-nlb`, every agent connection times
out. All 33 targets are healthy. `NewFlowCount_TLS` shows flows arriving; `sync-gw` logs show no
connections.

**Mechanism.** The `sync-gw` security group was copied from an ALB-era template that allowed port 443
only from the VPC's CIDR, on the assumption that traffic would come from load-balancer addresses. With
client IP preservation on, agent packets arrive from public addresses and are dropped. The health
checks come from the NLB's own addresses inside the VPC, on port 8081, which the template allowed — so
every target stays healthy while no agent can connect.

**Confirm it.** `aws ec2 describe-security-groups --group-ids "$SG_SYNC_GW"` shows 443 allowed only from
`10.20.0.0/16`; VPC Flow Logs on a `sync-gw` interface show `REJECT` for inbound 443 from public
addresses.

**Recover.** Add an inbound rule for 443 from `0.0.0.0/0` (or reference the NLB's security group, if it
has one). Security-group changes apply within seconds.

**Prevent.** Derive target security groups from the preservation setting in the same module that
creates the target group, and include an end-to-end connection test from outside the VPC in the launch
checklist — health checks alone cannot catch this.

### N-06 · Deregistration does not close existing connections, so the drain never finishes

**What you see.** Every `sync-gw` deploy produces a burst of agent disconnections and an `auth-svc`
latency spike at the moment each old instance terminates, even though the target group has a
300-second deregistration delay.

**Mechanism.** In 300 seconds only about 2.1% of an instance's agents reconnect on their own, so about
12,465 connections are still open when the delay ends (derived above). With connection termination off,
the NLB leaves them open; the instance's termination then drops them all at once, and they reconnect as
a storm.

**Confirm it.** Per-instance connection count stays nearly flat through the `draining` period; drops to
zero at instance termination; `TCP_Target_Reset_Count` and `auth-svc` request rate spike at the same
second.

**Recover.** Slow the deploy to one instance at a time with a pause between, so storms do not overlap.

**Prevent.** Make `sync-gw` drain itself on shutdown — ask agents to reconnect, spread over 10 minutes
(about 21 reconnects per second) — with a 660-second deregistration delay and connection termination
on for stragglers. The cost is a two-hour rolling deploy.

### N-07 · A TCP health check is too shallow

**What you see.** A `sync-gw` instance's event loop deadlocks on a lock bug. Its 12,727 agents stop
receiving notifications and their heartbeats go unacknowledged, but the instance stays healthy and the
NLB keeps sending it new agents.

**Mechanism.** A TCP health check succeeds when the kernel completes the handshake, which it does for
any listening socket whether or not the application is processing connections. Only an accept queue
that fills completely would fail the check.

**Confirm it.** `describe-target-groups` shows `HealthCheckProtocol: TCP`; on the instance,
`ss -ltn 'sport = :443'` shows a `Recv-Q` growing toward the backlog, and the process's threads are
blocked.

**Recover.** Deregister or terminate the instance; its agents reconnect elsewhere.

**Prevent.** Use an HTTP health check on an endpoint served by the same event loop that serves agents,
so a wedged loop fails the check. Pair it with an application-level watchdog that exits the process if
the loop stalls for more than a few seconds.

### N-08 · Cross-zone data charges cost more than the load balancer

**What you see.** After turning on cross-zone for `sync-gw`, the monthly AWS bill shows a new
inter-AZ data-transfer line of about $2,200, more than twice the cost of `lk-sync-nlb` itself.

**Mechanism.** With three equal zones, two-thirds of flows go to a target in another zone, and every
byte of them is charged in both directions: 227 GB/h × 2/3 × $0.02 ≈ $3.03 per hour, about $2,210 per
month (derived above). An ALB's cross-zone traffic is not charged this way; an NLB's is.

**Confirm it.** Cost Explorer, usage type for regional data transfer, filtered to the VPC; the step
coincides with the attribute change.

**Recover.** Nothing urgent — it is the price of zone survival, and turning cross-zone off reintroduces
`N-01`.

**Prevent.** Make the decision explicitly, with both numbers in front of you: $2,210 a month for
cross-zone, versus 3 extra instances for zone-sized capacity, versus an agent release that removes the
skew. Revisit when the skew changes.

### N-09 · Flows go to a failed target until detection completes

**What you see.** A `sync-gw` host fails hard (hardware). Its 12,727 agents disconnect, and for about
20 seconds a few hundred of the agents reconnecting elsewhere are sent straight back into the dead
host, where their connection attempts hang until the agent's connect timeout.

**Mechanism.** Until two health checks fail, the NLB still considers the dead host eligible and hashes
new flows to it. The disconnected agents reconnect with 0–30 s jitter, so:

```
Reconnect rate from the lost instance:     12,727 ÷ 30 s            ≈ 424 /s
Reconnects during 20 s of detection:       424 × 20                 ≈ 8,485
Landing on the dead host (1 of 33):        8,485 ÷ 33               ≈ 257 agents
Plus ordinary new agents in that window:   29 /s × 20 s ÷ 33        ≈ 18
```

About 275 agents wait out a connect timeout and retry. If the process had died but the host stayed up,
the kernel would have answered their SYNs with resets and they would have retried immediately.

**Confirm it.** `UnHealthyHostCount` rises about 20 seconds after the instance's last metrics; agent
telemetry shows connect timeouts concentrated in that window.

**Recover.** Nothing to do; detection completes on its own.

**Prevent.** Keep the agent's connect timeout short (a few seconds) with immediate retry to another
resolved address, so the cost of landing on a dead host is seconds, not tens of seconds. Tightening the
health-check interval further trades a few hundred slow reconnects for more health-check traffic and
more false positives (doc 07's `H-05`).

### N-10 · PROXY protocol v2 enabled on the NLB but not in the application

**What you see.** As part of moving `sync-gw` onto EKS, the team creates a new `ip` target group, enables
PROXY protocol v2 on it (because preservation defaults off for `ip` targets), and shifts a few pods
into it. Every agent connection to those pods is closed immediately after the TLS handshake. Health
checks on port 8081 stay green.

**Mechanism.** The NLB prepends the PROXY v2 header to every connection. The `sync-gw` build on those
pods did not yet parse it, so its framed-protocol reader treated the header's binary signature as a
malformed first frame and closed the connection. Whether a health check would have caught it depends
on whether the health-check port parses the header (see the NLB documentation for how health checks
behave with PROXY protocol); here it did not need to, so it passed. Doc 03's `F-06` is the general
mismatch, which fails in the other direction too: an application expecting the header rejects
connections that arrive without it.

**Confirm it.** `describe-target-group-attributes` shows `proxy_protocol_v2.enabled = true`; `sync-gw`
logs show "invalid frame" errors at offset 0; a packet capture on a pod shows the PROXY v2 signature as
the first bytes of each connection.

**Recover.** Disable PROXY protocol v2 on the target group (it applies to new connections) or roll the
pods to the build that parses it.

**Prevent.** Ship header parsing first, in a mode that accepts connections with or without the header,
then enable it on the NLB, then make it mandatory. Add an end-to-end agent connection test to the
target group's rollout, because health checks on a separate port do not exercise the agent path.

---

## What to take away

1. An NLB places each flow once, when it starts, and never moves it. For Sync's four-hour connections
   that means a scale-out helps only as agents reconnect — 22% of fair share after an hour — unless
   `sync-gw` gives connections a maximum age.
2. Static addresses are the reason Sync is on an NLB. Use Elastic IPs so the addresses survive a
   rebuild, and choose the zones once, because every new zone is a firewall change at 9,000 customers.
3. TLS versus TCP for Sync costs the same 227 NLCU either way while agents average more than about
   93 bytes per second; decide on certificates, client identity, idle timeout and access logs instead.
4. Client IP preservation makes target security groups see client addresses and makes
   self-connections through the NLB fail about 1 time in 33. PROXY protocol v2 is the alternative, and
   both ends must agree on it.
5. The NLB forgets a silent flow after 350 seconds, and a TLS listener cannot be told otherwise. Keep a
   packet on every flow more often than that, or the agents spend up to 42% of each cycle
   disconnected without knowing it.
6. A TCP health check proves only that the kernel accepts connections. Check an HTTP endpoint served by
   the same event loop as the real traffic.
7. With cross-zone off, zone shares follow client DNS behaviour, not target counts: 46% in `use1-az1`
   means 17,564 per instance normally and over 23,000 after losing a zone. Cross-zone on restores the
   designed 19,091 — for about $2,210 a month in inter-AZ charges.
8. Deregistration does not end long-lived connections: after 300 seconds, about 12,465 of 12,727 are
   still open. Make the service drain itself, slowly, before it exits.
9. An NLB in front of an ALB buys static addresses for HTTP at the price of a second load balancer —
   about $1,250 a month for Larkspur's API.

Next: [16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md),
which gathers the cross-cutting incidents from every doc into a triage tree and the runbooks that go
with it.
