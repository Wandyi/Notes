# What a Load Balancer Is, and Why It Is Harder Than It Looks

A load balancer is usually introduced in one sentence: "it spreads traffic across several servers."
That sentence is true and almost useless, because every interesting question about load balancers
is hidden inside the word *spreads*. Spreads what — packets, connections, or requests? Decided by
whom — a box in the middle, the router, or the client itself? Spread across which servers — all of
them, or only the ones that are healthy, and who decided which ones are healthy, and how long ago?

This doc builds the model the rest of the primer uses. It is deliberately light on products and
heavy on the shape of the problem. By the end you should be able to describe any load balancer —
HAProxy, Envoy, an AWS Application Load Balancer, a Kubernetes Service, a gRPC client — in the same
five or six terms, and predict roughly how it will fail before you have read its documentation.

The model in one sentence, which the rest of this doc derives:

> **A load balancer makes two decisions over and over — which backends are eligible, and which
> eligible backend gets this unit of work — and the unit of work it balances (a packet, a
> connection, or a request) decides almost everything about how it behaves and how it breaks.**

---

## Starting from one server, and adding pieces only when something breaks

The clearest way to understand what each piece of a load-balancing system is *for* is to start
without it and add it only when something fails. Use Larkspur's API from
[doc 01](01-the-running-systems-and-their-numbers.md) as the example, in its first year, when it had
a few hundred customers.

### One server

`api.larkspur.example` is a DNS name with one `A` record pointing at one machine. A **DNS `A`
record** is the entry that maps a name to an IPv4 address; clients look it up, get the address, and
connect to it.

This design is correct for a small product, and you should not apologise for it. It fails in two
ways that you feel immediately:

- **When the machine is down, the product is down.** A kernel patch, a disk failure, a bad deploy —
  each is a full outage, because there is no second copy.
- **When traffic exceeds one machine, everyone gets slower together.** There is no way to add
  capacity without replacing the machine with a bigger one, which has its own ceiling.

### Two servers, and DNS hands out both

The first fix most teams reach for is a second machine and a second `A` record. DNS servers return
both addresses, usually in rotating order, so roughly half of the clients connect to each. This is
called **DNS round robin**. Capacity doubles, and for a while it works. Then it fails in three ways,
and each of these three failures is the reason a separate piece of load-balancing machinery exists:

1. **DNS does not know whether a server is alive.** When one machine dies, DNS keeps handing out its
   address. Half of new clients fail until someone edits the record — and then they keep failing
   until the cached answer expires in every resolver between you and them. That gap is why load
   balancers do **health checking** (doc 07).
2. **You do not control how long clients remember the answer.** DNS answers carry a **TTL**
   (time to live), a number of seconds a resolver may cache the answer. Resolvers and clients often
   keep answers longer than the TTL says. You cannot move traffic quickly by editing DNS. That is
   why load balancers put **one stable address in front of a changing set of servers**, so the
   address clients cache never has to change.
3. **The split is per client, not per request.** Halvorsen, the customer from doc 01 that sends
   6,000 requests per second from three IP addresses, resolves the name a few times and then sends
   all of its traffic to whichever server it got. "Roughly half each" is an average over many
   clients, and the average hides the one client that matters. That is why load balancers make a
   **fresh decision for every connection or every request**, not once per client.

### A load balancer

A load balancer fixes all three by standing in front of the servers. Clients connect to the load
balancer's address; the load balancer decides which server handles each connection or request; and
it probes the servers on a schedule to decide which ones are allowed to receive anything at all.

```mermaid
flowchart LR
    S1["One server\none A record"] -->|"dies, or saturates"| S2["Two servers\nDNS round robin"]
    S2 -->|"DNS cannot see health,\nclients cache answers,\nsplit is per client"| S3["Load balancer\nin front of a pool"]
    S3 -->|"the load balancer is now\na single point of failure"| S4["A redundant\nload-balancer tier"]
    S4 -->|"one site is not enough"| S5["Global load balancing\nacross sites"]
```

Read the diagram as a history of problems, not a history of products. Each box exists because the
box before it failed in a specific way. Two of those later boxes get docs of their own: making the
load balancer itself redundant is doc 10, and spreading traffic across whole sites or regions is
doc 11. Notice that each step solves a problem by adding another layer of exactly the same idea —
*something that decides where traffic goes* — which is why load balancing is recursive: the thing
in front of your servers needs something in front of it, and so on, until you reach DNS or the
internet's routing system.

---

## The vocabulary, defined once

The rest of the primer uses these words precisely and without re-explaining them. Products use
different words for the same things; the right-hand column gives the common synonyms so you can map
any documentation onto this model.

| Term | Meaning in this primer | Also called |
|---|---|---|
| **Client** | whatever opens the connection to the load balancer | downstream, user agent |
| **Backend** | a server process that can receive the traffic | target (AWS), upstream (Envoy, NGINX), real server (IPVS), endpoint (Kubernetes), member |
| **Pool** | the set of backends that one routing decision chooses among | target group (AWS), cluster (Envoy), backend (HAProxy), upstream block (NGINX) |
| **Listener** | an address and port on which the load balancer accepts traffic | frontend (HAProxy), virtual server, VIP:port |
| **VIP** | virtual IP — an address that belongs to the service, not to any one machine | service IP, frontend IP |
| **Eligible** | a backend the load balancer is currently willing to send new work to | healthy, in rotation, active |
| **Unit of work** | the thing one balancing decision places: a packet, a flow, a connection, or a request | — |
| **Flow** | all the packets that share the same five-tuple (doc 02) — in practice, one TCP connection | connection |
| **Node** | one machine that implements the load balancer itself | instance, proxy, data-plane node |
| **Data plane** | the part that moves traffic | forwarding plane |
| **Control plane** | the part that decides configuration — which backends exist, which rules apply — and pushes it to the data plane | management plane |

Two rules about words prevent most confusion in incident channels:

- ⚠️ **"Healthy" must always say whose check decided it.** The load balancer's probe, the
  orchestrator's liveness check, the autoscaler's instance check, and your own dashboard can each
  disagree about the same backend at the same moment. Doc 07 is built on that.
- ⚠️ **"Node" means a load-balancer machine; "backend" means a server behind it.** On AWS the
  load balancer's own machines are invisible to you, but they exist, they scale, and they change IP
  addresses — doc 13 explains why that matters.

---

## The two decisions every load balancer makes

Every load balancer, from a kernel module to a cloud service, runs two separate decision loops.

### Decision 1 — which backends are eligible (slow, seconds)

The load balancer maintains a list of backends that may receive new work. Backends join the list
when they are registered and pass health checks; they leave it when they fail checks, are
deregistered, or are marked as draining. This decision is made on a timescale of **seconds to
minutes** — Larkspur's tuned ALB needs up to 20 seconds to remove a dead backend and 30 seconds to
admit a new one (doc 01).

### Decision 2 — which eligible backend gets this unit of work (fast, microseconds)

For each unit of work, the load balancer picks one backend from the eligible list using a
**balancing algorithm** — round robin, least connections, a hash of some key, and so on. This
decision is made **per packet, per connection, or per request**, in microseconds.

```mermaid
flowchart TB
    subgraph D1["Decision 1 — eligibility (seconds)"]
        REG["Registration and\nservice discovery"] --> EL["Eligible list"]
        HC["Active health checks"] -->|"add or remove"| EL
        PASS["Passive detection:\nreal request errors"] -->|"eject"| EL
        DR["Draining on shutdown"] -->|"stop new work"| EL
    end
    subgraph D2["Decision 2 — placement (microseconds)"]
        U["Unit of work arrives"] --> ALG{"Balancing algorithm"}
        ALG --> B1["Backend 1"]
        ALG --> B2["Backend 2"]
        ALG --> B3["Backend 3"]
    end
    EL -->|"choose only from"| ALG
```

The two loops fail differently, and it helps to know which one you are looking at during an
incident:

- When **decision 1** is wrong, traffic goes to backends that cannot serve it (a dead backend still
  eligible), or capacity sits idle (a working backend marked ineligible). The symptom is errors
  concentrated on particular backends, or a sudden capacity drop. Docs 07 and 08 live here.
- When **decision 2** is wrong, every backend is working but the load is uneven — some backends are
  saturated while others idle. The symptom is high latency on a subset of requests with plenty of
  aggregate capacity. Docs 05 and 06 live here.

A third failure mode is the one that makes load balancing genuinely hard, and it belongs to neither
loop alone: **decision 1 acting on a signal produced by decision 2.** If the algorithm overloads one
backend, its health check starts failing, the load balancer removes it, its load moves to the
others, and they start failing too. Doc 07 calls this the health-check death spiral, and it is why
the default behaviour of good load balancers, when every backend looks unhealthy, is to **send
traffic to all of them anyway** rather than to none.

---

## The unit of work decides almost everything

This is the single most important idea in the primer, so it is worth building slowly.

A load balancer can make its placement decision at three different granularities, and each one is
tied to a layer of the network:

| Balances | Network layer | Sees | Example products |
|---|---|---|---|
| **Packets / flows** | layer 3–4 (IP, TCP, UDP) | addresses, ports, protocol | ECMP in a router, IPVS, Maglev, Katran, AWS NLB, AWS GWLB |
| **Connections** | layer 4 (TCP) | the same, plus connection state | IPVS in NAT mode, HAProxy in `mode tcp`, NGINX `stream` |
| **Requests** | layer 7 (HTTP, gRPC) | URLs, headers, cookies, methods, bodies | HAProxy in `mode http`, Envoy, NGINX `http`, AWS ALB |

The "layer" numbers come from the OSI model, a seven-layer description of networking. You only
need three of its layers here: **layer 3** is IP (addresses that move packets between machines),
**layer 4** is TCP or UDP (ports, and for TCP, reliable ordered connections), and **layer 7** is the
application protocol (HTTP, gRPC, and so on).

Now watch what changes as the unit of work changes.

### A layer-4 load balancer balances connections

A layer-4 load balancer looks at a packet's addresses and ports, picks a backend for the connection
the first time it sees it, and sends every later packet of that connection to the same backend. It
never reads the HTTP inside. That gives it three properties:

- **It is cheap and fast.** It does a small amount of work per packet and keeps a small entry per
  connection. Doc 01's layer-4 nodes each handle 7,500 requests per second while moving only
  6 MB/s, because they never touch the responses.
- **It cannot route on content.** It cannot send `/v1/search` to one pool and `/v1/documents` to
  another, because it never sees the path.
- **Its balance is only as good as the connections are short.** Once a connection is placed, every
  request on it goes to the same backend for the connection's whole life. For Larkspur's browsers,
  whose connections live 48 seconds, that is fine. For Sync agents, whose connections live four
  hours, it means a backend added at 10:00 receives almost nothing until the afternoon.

### A layer-7 load balancer balances requests

A layer-7 load balancer terminates the client's TCP connection (and usually its TLS), reads each
HTTP request, picks a backend for *that request*, and forwards it over a separate connection that
the load balancer itself holds to the backend. That gives it the opposite three properties:

- **It can route on anything in the request** — path, host, header, cookie, method — and rewrite
  the request on the way.
- **It balances each request independently,** so one long-lived HTTP/2 connection carrying
  thousands of requests is spread across every backend.
- **It is two connections, not one.** The client talks to the load balancer; the load balancer
  talks to the backend. Every timeout, every connection pool, every keep-alive setting, and every
  error now exists twice, and the two sides can disagree. Doc 08 shows the classic result: a
  backend that closes idle connections a few seconds before the load balancer does produces a
  steady trickle of `502 Bad Gateway` errors that nobody can reproduce.

The contrast is stated as a thesis because the primer keeps returning to it:

> **Layer 4 balances connections; layer 7 balances requests. Long-lived connections defeat both
> kinds of balancing until you make the connections end.**

The second sentence covers a surprise: even a layer-7 load balancer cannot rebalance a stream that
never ends — a WebSocket, a gRPC server-stream, or a Sync agent's custom protocol is, to a layer-7
proxy, one very long request. Doc 08 covers the only real fix, which is to give connections a
maximum age so they end and reconnect somewhere else.

---

## Where load balancers sit

"The load balancer" is rarely one thing. A request to Larkspur passes through several balancing
decisions, each made by a different component, and knowing which one made a given decision is most
of the work in an incident.

```mermaid
flowchart LR
    C["Client"] -->|"1. DNS / GSLB\npicks a site"| E["Edge\n(routers, ECMP)"]
    E -->|"2. ECMP picks\nan L4 node"| L4["L4 tier"]
    L4 -->|"3. hash picks\nan L7 node"| L7["L7 proxy tier"]
    L7 -->|"4. algorithm picks\na docs-api pod"| D["docs-api"]
    D -->|"5. client-side or\nsidecar picks a\nsearch-svc pod"| S["search-svc"]
```

Five decisions, five places:

1. **Global** — DNS or anycast decides which data centre or region a client reaches (doc 11).
2. **Edge routing** — the routers use ECMP to spread flows across the load-balancer tier itself
   (doc 10).
3. **Layer 4** — a layer-4 node picks a layer-7 node, usually by consistent hashing so that the
   choice survives node changes (docs 03 and 06).
4. **Layer 7** — the proxy picks a backend per request with a balancing algorithm (docs 04 and 05).
5. **Service to service** — inside the system, the caller itself (a gRPC client, a service-mesh
   sidecar, or the Kubernetes node it runs on) picks a backend for internal calls (doc 12).

On AWS, decisions 2 and 3 disappear inside the managed service — you see a Network or Application
Load Balancer and never see its nodes — but they are still happening, and they still have
behaviour you need to understand (docs 13–15).

---

## Why load balancing is harder than it looks

Load balancers are among the most widely deployed and least examined components in a system,
because most of the time they work. When they fail, the failures share a small number of shapes,
and each shape is a property of the problem, not of any particular product.

### 1. The load balancer is on the path of everything

Every request passes through it. That means its failures are total rather than partial, its
latency is added to every request, and its configuration mistakes are global. It also means it is
the best-placed component to *observe* the system — and it is often the only component whose logs
show the request that never reached a backend.

### 2. It amplifies whatever its health signal says

A load balancer acts on its health checks with complete confidence. If the checks are wrong, it
does the wrong thing to every request. A health check that tests a shared database will mark every
backend unhealthy at the same moment the database blinks — converting a 40-second database failover
into an outage of the entire service. Doc 07 is mostly about asking the health check the right
question.

### 3. It has its own capacity, and its own scaling rate

A load balancer is a server too. It has limits on connections, new connections per second, TLS
handshakes per second, and bytes. A self-operated load balancer has the limits of its machines; a
cloud load balancer scales itself, but at its own rate, which is minutes rather than seconds. A
traffic step faster than that rate overwhelms it no matter how large it is eventually allowed to
become (doc 13 and the Gateline case in doc 18).

### 4. It holds state, even when it claims not to

A layer-4 load balancer keeps a table entry for every connection so that later packets go to the
same backend. A layer-7 load balancer holds two connections per request and pools of connections
to backends. Stickiness keeps per-client state. Every one of those tables can fill up, every one is
lost when a node dies, and every one makes changing the set of backends more disruptive than it
looks. Docs 03, 06 and 08 are largely about this state.

### 5. It must itself be load-balanced

A single load balancer is a single point of failure. So it is replicated — and then something must
decide which replica receives each packet. That something is a router running ECMP, or a pair of
machines sharing a floating address, or DNS, or the internet's anycast routing. Each of those has
its own failure modes, and they are not the same as the load balancer's (doc 10).

### 6. It lies about averages

Every per-backend number in doc 01 — 350 requests per second per pod, 12,727 connections per
`sync-gw` instance — assumes a perfect spread. Real algorithms, real hashing and real DNS do not
spread perfectly. The question to ask of any load-balancing design is not "what is the average
load per backend?" but "what is the load on the *busiest* backend, and why?"

---

## The failure classes used across the primer

Failure scenarios in this primer have stable IDs, and each letter belongs to the doc that owns that
kind of failure. Later docs — especially the operations playbook (doc 16), the case studies
(doc 18), and the interview questions (doc 19) — cite scenarios by ID instead of re-explaining
them.

| Prefix | Doc | Class |
|---|---|---|
| `W-nn` | [02](02-the-network-underneath-packets-connections-and-tuples.md) | the **w**ire: packets, connection tables, ports, MTU |
| `F-nn` | [03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md) | layer-4 **f**orwarding: NAT, DSR, tunnels, connection tracking |
| `P-nn` | [04](04-layer-7-load-balancing-proxies-and-http.md) | layer-7 **p**roxying: HTTP parsing, headers, HTTP/2, buffering |
| `B-nn` | [05](05-balancing-algorithms.md) | **b**alancing algorithms |
| `K-nn` | [06](06-consistent-hashing-affinity-and-stateful-backends.md) | **k**eys: hashing, affinity, stickiness |
| `H-nn` | [07](07-health-checking-and-outlier-detection.md) | **h**ealth checking and outlier detection |
| `C-nn` | [08](08-connections-timeouts-keepalive-and-draining.md) | **c**onnections, timeouts, keep-alive, draining |
| `T-nn` | [09](09-tls-termination-and-security-at-the-load-balancer.md) | **T**LS and security at the load balancer |
| `R-nn` | [10](10-high-availability-of-the-load-balancer-tier.md) | **r**edundancy of the load-balancer tier itself |
| `G-nn` | [11](11-global-load-balancing-dns-anycast-and-gslb.md) | **g**lobal load balancing |
| `M-nn` | [12](12-client-side-and-service-mesh-load-balancing.md) | client-side, **m**esh and Kubernetes balancing |
| `E-nn` | [13](13-aws-elastic-load-balancing-the-family-and-how-it-is-built.md) | AWS **E**lastic Load Balancing as a family |
| `A-nn` | [14](14-aws-application-load-balancer.md) | AWS **A**pplication Load Balancer |
| `N-nn` | [15](15-aws-network-load-balancer.md) | AWS **N**etwork Load Balancer |
| `O-nn` | [16](16-failure-modes-and-the-operations-playbook.md) | **o**perating load balancers: cross-cutting incidents |

Case studies are `CS-1` … `CS-8` in [doc 18](18-case-studies.md).

⚠️ Some letters are also used in
[`../AWSLoadBalancingAutoscaling`](../AWSLoadBalancingAutoscaling/README.md), and some mean
different things there — in that collection `E-nn` is an EC2 Auto Scaling scenario and `K-nn` a
Kubernetes autoscaling one. Citations across collections therefore always name the collection.

---

## Seven questions to ask of any load-balancing design

These are the questions this primer teaches you to answer. They are also, almost word for word,
the follow-up questions a strong interviewer asks after you draw a box labelled "LB".

1. **What is the unit of work** — packet, connection, or request — and how long does one last?
2. **Who decides eligibility, on what signal, and how long does a dead backend keep receiving
   traffic?** Give the number in seconds and in failed requests.
3. **What happens when every backend looks unhealthy?** Does it fail open or fail closed?
4. **What state does the load balancer hold**, and what happens to it when a node dies or a backend
   is added?
5. **What are the timeouts on each side**, and which side closes an idle connection first?
6. **What is in front of the load balancer**, and what happens when one load-balancer node fails?
7. **What is the load on the busiest backend**, not the average one — and what makes it busier than
   the average?

---

## What to take away

1. **Every load balancer makes two decisions:** which backends are eligible (seconds, driven by
   health) and which eligible backend gets this unit of work (microseconds, driven by an
   algorithm). Know which one is wrong before you change anything.
2. **The unit of work decides the behaviour.** Layer 4 balances connections, is cheap and
   content-blind, and balances only as well as connections are short. Layer 7 balances requests,
   can route on content, and is two connections with two sets of timeouts.
3. **Long-lived connections defeat both layers** until you give them a maximum age.
4. **Each piece of load-balancing machinery exists because DNS round robin failed in a specific
   way:** it cannot see health, it cannot move clients quickly, and it splits per client.
5. **Load balancing is recursive.** The load balancer needs something in front of it — ECMP, a
   floating address, DNS, anycast — and that layer has failure modes of its own.
6. **A load balancer amplifies its health signal.** If the check asks the wrong question, it does
   the wrong thing to every request with complete confidence.
7. **Always ask about the busiest backend, not the average one.**

Next: [01-the-running-systems-and-their-numbers.md](01-the-running-systems-and-their-numbers.md),
which derives every number this primer uses.
