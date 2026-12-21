# Consistent Hashing, Affinity, and Stateful Backends

Every algorithm in [doc 05](05-balancing-algorithms.md) is free to send a request to any eligible
backend, and that freedom is what lets it even out load. This doc is about the cases where the load
balancer must give up that freedom, because the backend that receives a request matters: the
backend holds a cached copy of the answer, or the user's session lives in its memory, or it owns a
shard of data that nobody else may write. In those cases the same **key** — a document, a user, a
session, a client address — must keep arriving at the same backend, and the balancing problem turns
into a hashing problem.

Hashing looks like a solved problem: hash the key, take it modulo the number of backends, done. The
catch is what happens when the number of backends changes. Larkspur's `preview-cache` from
[doc 01](01-the-running-systems-and-their-numbers.md) has 12 nodes and a 94% hit ratio; adding a
13th node with naive hashing moves 92.3% of its keys and sends `render-svc` nearly ten times the
renders it can do. Consistent hashing cuts that to 7.7% — and *still* overloads `render-svc` if you
add the node at the wrong time of day. Both numbers are derived below.

> **Hashing is for state. Avoid state behind a load balancer where you can; where you cannot, use a
> consistent hash — and still expect every membership change to move load onto whatever sits
> behind the state.**

This doc owns the `K-` scenarios, `K-01` to `K-08`, catalogued at the end.

---

## When you need affinity at all, and why you should try not to

**Affinity** is any rule that sends the same key to the same backend. There are three legitimate
reasons to want it, and they are worth separating because they tolerate failure differently:

1. **Cache locality.** `preview-cache` stores rendered thumbnails keyed by document, version and

   page. If every `preview-svc` pod sent each lookup to a random cache node, each node would need a
    copy of every thumbnail and the cache would hold a twelfth as many distinct items. Hashing the
    key to one node makes the 12 nodes act as one large cache. Losing affinity here costs *hit
    ratio*, not correctness: a lookup that lands on the wrong node is a miss, and the miss is a
    render.
2. **In-memory session state.** A backend keeps a user's session — a shopping cart, a half-filled

   form — in its own memory. Losing affinity here costs *correctness*: the user is logged out or
    loses work.
3. **Sharded ownership.** Exactly one backend is allowed to own and write a given key — a

   partition, a lock, a document's live-editing session. Losing affinity here can cost *data
    integrity*, because two backends may both believe they own the key.

Every kind of affinity has the same costs. It **overrides the balancing algorithm**, so load
follows the keys instead of the capacity: a popular key makes one backend hot no matter how idle
the rest are. It makes **every membership change move state**, because adding or removing a backend
changes where some keys belong. And it makes **a backend failure lose state** that lived only there.

So the first design question is always whether you can remove the state from the backend.
Sessions can live in a shared store (a database or a replicated cache) so that any backend can
serve any user; that is why Larkspur's `docs-api` is stateless and balanced by round robin. Cache
locality cannot be removed — it *is* the point of the cache — so `preview-cache` is the place this
doc spends most of its time.

If your backends are stateless, **you do not need anything in this doc except the warnings about
sticky sessions and source-IP affinity**, which teams switch on by accident.

---

## Modulo hashing, and why adding one node moves 92.3% of keys

A **hash function** turns a key, such as `doc:81723:v4:p1`, into a large, evenly distributed number.
The simplest way to map that number onto *N* nodes is **modulo hashing**: node = hash(key) mod *N*.
With 12 nodes, a key whose hash is 1,000,003 goes to node 1,000,003 mod 12 = 7. If the hash is good,
each node receives one twelfth of the keys. This works perfectly — until *N* changes.

Add a 13th node. A key stays on the same node only if hash mod 12 equals hash mod 13. Count how
often that happens. The pattern of (hash mod 12, hash mod 13) pairs repeats every 12 × 13 = 156
values, so it is enough to count within 0…155:

```
hash values 0 … 11:     hash mod 12 = hash = hash mod 13           → 12 values stay
hash values 12 … 155:   would need 12a + r = 13b + r, so 12a = 13b,
                        so a must be a multiple of 13 — impossible below 156  → 0 stay

keys that stay:   12 ÷ 156                                           = 1/13 ≈ 7.7%
keys that move:   1 − 1/13 = 12/13                                   ≈ 92.3%
```

The general result is that going from *N* to *N* + 1 nodes keeps only 1/(*N* + 1) of the keys in
place, so *N*/(*N* + 1) of them move — and the bigger the cluster, the closer that is to *all* of
them. Removing a node is just as bad: going from 12 to 11 keeps the 11 values below 11 out of every
132, which is 1/12, so 91.7% of keys move when a single node *fails*.

For a cache, "moved" means "now looked up on a node that does not have it". Doc 01 previewed the
damage, and it is worth re-deriving because it is scenario `K-01`:

```
lookups at peak                                         6,000 /s
hit ratio before                                        94%
keys still on their old node                            1/13 ≈ 7.7%
hit ratio right after:     0.94 × 0.077                 ≈ 7.2%
misses → render-svc:       6,000 × (1 − 0.072)          ≈ 5,570 /s
render-svc maximum (doc 01)                             576 /s
overload:                  5,570 ÷ 576                  ≈ 9.7×
```

Adding one cache node — an action usually taken to *help* — sends `render-svc` nearly ten times its
capacity, and the cache refills only as fast as `render-svc` can produce renders, which it now
cannot. That is the first half of case study `CS-1` in [doc 18](18-case-studies.md).

---

## Consistent hashing: a ring where only the neighbours move

**Consistent hashing** changes what is hashed. Instead of mapping keys onto node *numbers*, it maps
keys and nodes onto the same space and lets each key belong to the nearest node.

Picture the hash space, 0 to 2³² − 1, bent into a circle — the **ring**. Hash each node's *name*
(`pc-01`, `pc-02`, …) to a point on the ring. To place a key, hash it to a point and walk clockwise
until you meet a node; that node owns the key. Each node therefore owns the arc between the
previous node and itself.

```mermaid
flowchart LR
    P12["pc-12"] -->|"arc owned by pc-01"| P01["pc-01"]
    P01 -->|"arc owned by pc-02"| P02["pc-02"]
    P02 -->|"arc owned by pc-03"| P03["pc-03"]
    P03 -->|"..."| P11["pc-11"]
    P11 -->|"arc owned by pc-12"| P12
    K["key doc:81723:v4:p1\nhashes between pc-01 and pc-02"] -.->|"walk clockwise"| P02
    N13["pc-13 added between\npc-02 and pc-03"] -.->|"takes only part of\npc-03's arc"| P03
```

Now add `pc-13`. It lands at one point on the ring and takes over only the keys between its
predecessor and itself — keys that previously walked on to the next node. **Every other key stays
exactly where it was.** If node positions are random, the new node's arc is on average 1/13 of the
ring:

```
keys that move when a 13th node joins:      1/13                 ≈ 7.7%
keys that stay:                                                   ≈ 92.3%
```

The two numbers have swapped places with the modulo case. Removing a node is equally gentle: only
the departing node's keys move, to its clockwise neighbour.

### Why consistent hashing still overloads `render-svc` at peak

7.7% sounds harmless. Follow it through to the backend that pays for misses:

```
hit ratio right after:     0.94 × (1 − 1/13) = 0.94 × 0.923    ≈ 86.8%
misses:                    6,000 × (1 − 0.868) = 6,000 × 0.132  ≈ 792 /s
before the change                                                360 /s
extra misses:              792 − 360                            ≈ 432 /s
render-svc maximum                                               576 /s
overload:                  792 ÷ 576                            ≈ 1.4×
(plus the 40 exports/s that also need render-svc, 832 in total)
```

A 7.7% key movement becomes a 120% increase in misses, because the cache was absorbing 94% of
lookups and the moved keys lose that protection all at once. `render-svc` was running at 400 of its
576; it receives 832. Its queues grow by about 832 − 576 = 256 renders every second until the
moved keys refill — and, as doc 05 showed, `render-svc`'s queueing is ugly well before it reaches
100%. This is `K-02`, and it is the core lesson of the doc: **consistent hashing minimises how much
state moves, but "minimal" is measured in keys, and the backend behind the cache feels it in
misses.**

### Add cache nodes at the trough, and check what is behind the cache

Doc 01 gives the daily shape: the trough is 7,500 requests per second against a 60,000 peak, one
eighth. If `preview-svc` keeps its 10% share of traffic at night:

```
preview lookups at the trough:     6,000 × (7,500 ÷ 60,000) = 6,000 ÷ 8   = 750 /s
normal misses at the trough:       750 × 0.06                             = 45 /s
misses right after adding a node:  750 × 0.132                            ≈ 99 /s
exports at the trough:             40 ÷ 8                                 = 5 /s
render-svc demand right after:     99 + 5                                 ≈ 104 /s
against 54 instances' maximum:                                              576 /s → 18%
```

Added at 04:00 UTC, the same node change is invisible to `render-svc` — *if* `render-svc` still
has 54 instances at 04:00. ⚠️ If `render-svc` autoscales to track its own load, it has shrunk too:

```
render demand at the trough:       400 ÷ 8                                = 50 /s
in flight:                         50 × 1.5                               = 75 renders
instances at the 70% target:       75 ÷ (16 × 0.70)                       ≈ 6.7 → 7
maximum of 7 instances:            7 × 16 ÷ 1.5                           ≈ 75 /s
demand right after the cache change                                        ≈ 104 /s → 1.4× again
```

The ratio is the same 1.4× as at peak, because both sides scaled down by the same factor. Adding a
cache node off-peak is safe only if the fleet behind the cache does **not** shrink in proportion —
so pin `render-svc`'s minimum size before the change, or scale it up first.

When the change cannot wait for the trough, stage it. Most ring implementations let you add a node
with only some of its points (the next section explains points). Adding it in *k* steps moves
roughly 1/*k* of the 7.7% at each step:

```
render-svc headroom at peak:       576 − 400                              = 176 /s
extra misses if added in one step                                          ≈ 432 /s
steps needed so each fits:         432 ÷ 176                              ≈ 2.5 → at least 3
with 4 steps:                      432 ÷ 4 = 108 extra → 508 /s per step  (88% of 576)
```

Each step must refill before the next starts, so the change takes several refill periods instead
of one. The alternative is to **warm** the new node before it owns keys: for a period, every
`preview-svc` pod computes both the old and the new owner of each key, reads from the old owner,
and also writes the result to the new one, so by the time the ring changes, the new node already
holds its keys.

```mermaid
flowchart TD
    S["Need a 13th preview-cache node"] --> T{"Is it the trough\n(about 750 lookups/s)?"}
    T -->|"yes"| M{"Is render-svc still\nnear full size?"}
    M -->|"yes"| GO["Add the node in one step\nabout 104 renders/s"]
    M -->|"no, it scaled down"| PIN["Pin render-svc minimum\nor scale it up first"]
    PIN --> GO
    T -->|"no, peak"| W{"Can the new node\nbe warmed first?"}
    W -->|"yes"| WARM["Dual-write to old and new owner,\nthen switch the ring"]
    W -->|"no"| STAGE["Add in at least 3 steps,\nwait for refill between steps"]
```

---

## Virtual nodes, and how many you need

The 1/13 above is an *average*. With one point per node, the arcs are very uneven, because 12
random points do not divide a circle into 12 equal pieces. The arc lengths between *N* random points
behave like *N* exponential random numbers scaled to sum to one, and the longest of them is about
HN = 1 + 1/2 + … + 1/*N* times the average, while the shortest is about 1/*N* of the
average:

```
12 nodes, one point each:
  H₁₂ = 1 + 1/2 + … + 1/12                              ≈ 3.10
  busiest node's share       ≈ 3.10 × average           (simulated: 3.09×)
  emptiest node's share      ≈ average ÷ 12             (simulated: 0.08×)
  at 6,000 lookups/s (500 average):  busiest ≈ 1,550 /s, emptiest ≈ 42 /s
```

One node holds three times its share of keys — and must have three times the memory to keep the
same hit ratio — while another holds almost nothing. **Virtual nodes** fix this: each physical node
is hashed to many points (`pc-01#0`, `pc-01#1`, …), so it owns many small arcs scattered around the
ring instead of one large one. Its share is then the sum of *v* random arcs, and sums of many random
pieces vary much less than one piece does.

The approximation to remember: with *v* points per node, a node's share has a **coefficient of variation** (the
standard deviation divided by the mean) of about 1/√*v*. The busiest of 12 nodes sits roughly 1.63
standard deviations above the mean — the expected largest of 12 values drawn from a bell curve.
These are approximations, checked by simulation:

```
points per node   spread (1/√v, × √(11/12))   busiest of 12 ≈ 1 + 1.63 × spread   simulated busiest / emptiest
      1           (≈ 0.96, but not bell-shaped — use H₁₂)    ≈ 3.10×           3.09× / 0.08×
    100           0.096                         ≈ 1.16×                           1.17× / 0.84×
    200           0.068                         ≈ 1.11×                           1.12× / 0.89×

preview-cache busiest node at 6,000 lookups/s:
  v = 1     ≈ 1,550 /s       v = 100   ≈ 585 /s        v = 200   ≈ 560 /s
```

Going from 1 to 100 points per node removes almost all of the imbalance; going from 100 to 200
buys another five percentage points; the spread shrinks only with the square root, so 10,000 points
would be needed to get within about 2%. Virtual nodes have a second benefit that matters as much:
when a node leaves, its many small arcs are inherited by many *different* neighbours, so its load
spreads across the survivors instead of doubling one successor's load.

They also give you **weights** for free: a node with twice the memory gets twice the points. The
cost is small — 12 nodes × 200 points is a sorted array of 2,400 entries, searched by binary
search. For reference, the classic `ketama` scheme used by memcached clients places 160 points per
server, and Envoy's `RING_HASH` builds a ring of at least `minimum_ring_size` entries, 1,024 by
default, which for 12 hosts is about 85 points each.

Too few points per node is `K-03`. It is easy to hit by accident when a ring has a fixed total size
and the node count grows: a 1,024-entry ring is fine for 12 hosts and gives each of 500 hosts only
two points.

---

## Rendezvous hashing: let every node bid for every key

**Rendezvous hashing**, also called **highest random weight** (HRW), needs no ring at all. For each
key, compute a score for every node by hashing the key and the node name together, and pick the
node with the highest score:

```
key doc:81723:v4:p1
  score(pc-01) = hash("pc-01" + key) = 0.41
  score(pc-02) = hash("pc-02" + key) = 0.87   ← highest: pc-02 owns the key
  score(pc-03) = hash("pc-03" + key) = 0.12
  ... and so on for all 12 nodes
```

Because every node's score for a key is independent of the other nodes, adding `pc-13` changes the
owner only for keys where `pc-13`'s score beats all twelve existing scores — on average 1/13 of
them, the minimum possible. Removing `pc-02` sends each of its keys to whichever node had that key's
*second*-highest score, which is a different node for different keys, so the departed node's load
spreads evenly over all survivors without any virtual nodes. Balance is as even as the hash
function.

The price is lookup cost: one hash per node per key, so O(*N*). For `preview-cache`'s 12 nodes that
is 12 cheap hashes and irrelevant. For a balancer choosing among 10,000 backends per packet it is
too slow, which is where the next scheme comes from.

---

## Maglev hashing: a lookup table built for speed and evenness

Google designed **Maglev hashing** for its layer-4 software load balancers (doc 03), where a
decision has to be made for every new flow at millions of packets per second. It precomputes a
**lookup table** of size *M*, a prime number much larger than the number of backends — 65,537 in
the original paper and in Envoy's default — and each entry names one backend. A lookup is then one
hash and one array index: table[hash(key) mod *M*].

The interesting part is how the table is filled so that it is both even and stable. Each backend
derives its own **preference list** — a permutation of all *M* slots — from two hashes of its name:
an `offset` and a `skip`. Its *j*-th preference is (offset + *j* × skip) mod *M*. Because *M* is
prime, any skip from 1 to *M* − 1 visits every slot exactly once, which is why *M* must be prime.
Then the backends take turns: each in turn claims its most-preferred slot that is still empty,
until the table is full.

A tiny example makes it concrete. Use *M* = 13 and three cache nodes with made-up hash outputs:

```
pc-01: offset 3, skip 4  → preferences 3, 7, 11, 2, 6, 10, 1, 5, 9, 0, 4, 8, 12
pc-02: offset 0, skip 2  → preferences 0, 2, 4, 6, 8, 10, 12, 1, 3, 5, 7, 9, 11
pc-03: offset 7, skip 5  → preferences 7, 12, 4, 9, 1, 6, 11, 3, 8, 0, 5, 10, 2

round 1:  pc-01 takes 3     pc-02 takes 0     pc-03 wants 7 → takes 7
round 2:  pc-01 wants 7 (taken) → 11          pc-02 takes 2     pc-03 takes 12
round 3:  pc-01 wants 2 (taken) → 6           pc-02 takes 4     pc-03 wants 4 (taken) → 9
round 4:  pc-01 takes 10    pc-02 wants 6 (taken) → 8           pc-03 takes 1
round 5:  pc-01 wants 1 (taken) → 5           table full

slot:   0     1     2     3     4     5     6     7     8     9     10    11    12
owner:  pc-02 pc-03 pc-02 pc-01 pc-02 pc-01 pc-01 pc-03 pc-02 pc-03 pc-01 pc-01 pc-03
counts: pc-01 5, pc-02 4, pc-03 4
```

Taking turns guarantees that every backend ends up with either ⌊*M*/*N*⌋ or ⌈*M*/*N*⌉ entries —
balance as even as integer division allows, with no virtual nodes. Now add `pc-04` (offset 5,
skip 3) and rebuild: exactly 3 slots change owner, and all 3 go to `pc-04`. In general Maglev's
disruption is **near**-minimal rather than exactly minimal — a membership change can move a few
entries between surviving backends — and the authors traded that small extra movement for perfect
balance and constant-time lookup. Envoy offers it as `lb_policy: MAGLEV`.

---

## Jump consistent hash: perfect balance, numbered buckets only

**Jump consistent hash** (Lamping and Veach, Google, 2014) is a short function that maps a key and
a bucket count *N* to a bucket number from 0 to *N* − 1, with no table and no ring:

```go
// JumpHash returns a bucket in [0, numBuckets) for key.
func JumpHash(key uint64, numBuckets int32) int32 {
	var b, j int64 = -1, 0
	for j < int64(numBuckets) {
		b = j
		key = key*2862933555777941757 + 1
		j = int64(float64(b+1) * (float64(int64(1)<<31) / float64((key>>33)+1)))
	}
	return int32(b)
}
```

It is perfectly balanced, uses no memory, and when *N* grows to *N* + 1 it moves exactly 1/(*N* + 1)
of the keys, all into the new bucket. Its limitation is that buckets are *numbers*, not names: you
can add or remove only at the end. If bucket 5 of 12 dies, you cannot remove "5" without
renumbering 6 to 11, which moves their keys. Jump hash suits sharded storage where shard numbers
are stable and each shard is itself replicated, so a failed machine is replaced rather than
removed. It does not suit `preview-cache`, where any node can fail.

### The schemes side by side

| Scheme | Keys moved when 12 → 13 | Balance | Lookup cost | Remove an arbitrary node? |
|---|---|---|---|---|
| Modulo | 92.3% | perfect | O(1) | yes, but moves ~92% |
| Ring, 1 point per node | 7.7% on average | busiest ≈ 3.1× | O(log *N*) | yes, all to one successor |
| Ring, 100–200 points per node | ≈ 7.7% | busiest ≈ 1.1–1.2× | O(log *Nv*) | yes, spread over many |
| Rendezvous (HRW) | 7.7% | as even as the hash | O(*N*) | yes, spread evenly |
| Maglev (*M* = 65,537) | ≈ 7.7%, slightly more | ⌊*M*/*N*⌋ or ⌈*M*/*N*⌉ entries | O(1) | yes |
| Jump | 7.7% | perfect | O(log *N*) | no, only the last bucket |

---

## Consistent hashing with bounded loads

Every scheme so far guarantees where a *key* goes, and none guarantees how much *load* a node
receives — that depends on which keys are popular. **Consistent hashing with bounded loads**
(Mirrokni, Thorup and Zadimoghaddam at Google, 2016; implemented in HAProxy by Vimeo as
`hash-balance-factor`) adds a cap. With a balance factor of 1 + ε, no node may hold more than
(1 + ε) times the average current load. A request whose owner is at the cap walks on clockwise to
the next node that has room.

For `preview-cache` with a factor of 125%:

```
average lookups per node:   6,000 ÷ 12                  = 500 /s
cap per node:               1.25 × 500                  = 625 /s
```

Bounded loads protects a node from being overwhelmed. But look at what it does to a *cache*.
Suppose one key becomes hot — a contract that a whole customer company opens at once, its first
page drawing 1,200 lookups per second (introduced here) out of the 6,000. The other 4,800 spread at
400 per node:

```
hot node:                   400 + 1,200                 = 1,600 /s, cap 625
spills onward:              1,600 − 625                 = 975 /s
each successor has room:    625 − 400                   = 225 /s
successors absorbing it:    975 ÷ 225                   ≈ 4.3 → about 5 nodes
```

Which requests spill is decided by timing, not by key, so about 400 ÷ 1,600 = a quarter of the
spilled requests are for the hot node's *ordinary* keys — keys that were hits on their owner and
are misses on a successor that never held them:

```
ordinary-key lookups spilled:  975 × 400 ÷ 1,600        ≈ 244 /s, most of them now misses
render-svc demand:             400 + 244                ≈ 644 /s, against 576
```

The cap kept every cache node under 625 lookups per second and moved the overload to `render-svc`.
A spill can also push a successor to its own cap, so its ordinary keys spill one node further —
the **spillover cascade** of `K-08`. Bounded loads is the right tool where any backend can serve
any key nearly as well — a stateless service using hashing only for locality — and the wrong one
where a miss is expensive. For `preview-cache`, the hot key needs its own treatment.

---

## Hot keys: the load no hashing scheme can split

Every scheme in this doc puts one key on one node. A **hot key** — one whose traffic is a large
share of the total — therefore makes one node hot, regardless of how good the hashing is. In the
example above, the node holding the contract's first page carries 1,600 lookups per second, 3.2
times the average, and no number of virtual nodes changes that. That is `K-04`.

The worse half of a hot key is what happens when it *misses*: at the moment the thumbnail is evicted
or first requested, every one of those 1,200 lookups per second misses and asks `render-svc` for the
same page.

```
renders requested for the same page while the first render runs:
  1,200 lookups/s × 1.5 s mean render                    ≈ 1,800 duplicate renders
render-svc maximum                                       576 /s
```

This is a **cache stampede**. The defences are not in the load balancer:

- **Request coalescing** in `preview-svc`: the first miss for a key starts a render; concurrent
misses for the same key wait for that render instead of starting their own (Go's
`golang.org/x/sync/singleflight` does exactly this within one process). One render instead of
1,800.
- **A small local cache** in each `preview-svc` pod with a TTL of a few seconds, so a hot key is
served from pod memory and only one lookup per pod per TTL reaches `preview-cache`.
- **Key replication** for known-hot keys: store the thumbnail under *R* derived keys (`…#0` to
`…#R−1`), which hash to *R* different nodes, and read a random one. Load per node drops by *R*.

---

## Sticky sessions: affinity by cookie

A **sticky session** pins a client to one backend using a cookie. It exists for reason 2 above —
in-memory session state — and it is the form of affinity most often switched on without anyone
deciding it is needed. There are two flavours, and the difference matters when things fail:

- **Load-balancer cookie (duration-based).** The load balancer sets its own cookie naming the
backend, valid for a fixed duration, and routes on it. HAProxy: `cookie SRV insert`. ALB:
stickiness type `lb_cookie`, cookie `AWSALB`, duration 1 second to 7 days.
- **Application cookie.** The application sets its own session cookie, and the load balancer
follows it — HAProxy with `cookie JSESSIONID prefix`, or the ALB's `app_cookie` type, which
watches a cookie you name and issues its own `AWSALBAPP` cookie alongside. Stickiness then lasts
as long as the application's session, and ends when the application ends the session.

Both make the same promise — "this client keeps reaching the same backend" — and break it in the
same four ways, which together are `K-06`:

1. **The backend dies, and the session dies with it.** The load balancer reroutes the client

   (HAProxy needs `option redispatch` to do so); the session data that lived only in that backend's
    memory is gone, and the user is logged out or loses work. Stickiness did not make the state
    durable; it only hid that it was not.
2. **The backend drains, but sticky clients keep arriving.** ⚠️ In HAProxy, putting a server in

   `drain` state stops *new* sessions but still accepts clients whose cookie names that server —
    by design, so their sessions can finish. A deploy that drains, waits 30 seconds and stops the
    process cuts off every sticky user still pinned there. Use `maint` to stop sticky traffic too,
    or make the drain wait for session expiry (doc 08, `C-04`).
3. **Scale-out does not move existing clients.** New backends receive only *new* sessions; old

   backends keep every existing client until its cookie expires. With a one-day cookie, adding
    capacity at 14:00 does almost nothing for the old backends' load until the next day — `A-06` in
    [doc 14](14-aws-application-load-balancer.md) is the ALB version.
4. **One cookie can carry a whole customer.** Integration clients often share one HTTP client, and

   one cookie jar, across all their worker threads. If `docs-api` had stickiness enabled,
    Halvorsen's integration would receive one cookie and send **all 6,000 requests per second** to
    one pod:

```
Halvorsen through one sticky cookie:   6,000 req/s on one pod
docs-api pod rating (doc 01):          350 req/s
overload:                              6,000 ÷ 350        ≈ 17×
```

```mermaid
sequenceDiagram
    participant H as Halvorsen workers (one cookie jar)
    participant LB as HAProxy, cookie SRV insert
    participant P17 as docs-api-017
    participant P18 as docs-api-018
    H->>LB: first request, no cookie
    LB->>P17: round robin picks docs-api-017
    LB-->>H: Set-Cookie SRV=d017
    H->>LB: next 6,000 requests per second, all with SRV=d017
    LB->>P17: every one of them
    Note over P17: 17× its rated load
    Note over P18: idle, cannot help
```

The prevention for all four is the same: move session state out of the backend's memory into a
shared store, and turn stickiness off. If you must keep it for a while, use the application-cookie
flavour (so stickiness ends when the session does), keep durations short, and drain with `maint`.

---

## Source-IP affinity, and the Halvorsen problem

**Source-IP affinity** hashes the client's IP address to pick a backend: HAProxy `balance source`,
NGINX `ip_hash`, the NLB's `source_ip` stickiness. It needs no cookie, works for any protocol, and
seems to give "the same user reaches the same backend". It actually gives "the same *address*
reaches the same backend", and addresses are not users. Corporate networks put thousands of users
behind a few network address translators, and mobile carriers put millions behind carrier-grade
NAT.

**The setup.** Larkspur is a document-workflow SaaS that runs two data centres, `dc-east` and
`dc-west`, each with a layer-7 tier of 12 HAProxy nodes in front of its backend pods. Its biggest
integration customer, **Halvorsen** (a logistics firm), pushes documents and pulls their status
through the API at **6,000 requests per second**, but all of it leaves Halvorsen's network through
just **three** NAT addresses, so the load balancer sees three client IPs, not thousands of users.
Those requests are document pushes and status pulls, so they all go to `docs-api`, the main
backend fleet. One `docs-api` pod is rated for **350 requests per second**, and `dc-east` runs
**60 pods**. Assume Halvorsen's traffic all lands in `dc-east`, which serves 21,000 `docs-api`
requests per second in total, Halvorsen's included.

**The scenario.** Suppose `dc-east`'s HAProxy tier used `balance source` toward those 60 pods, so
each client IP is hashed to one fixed pod:

```
dc-east docs-api traffic                                 21,000 req/s, Halvorsen's 6,000 included
everyone else per pod:     (21,000 − 6,000) ÷ 60          = 250 req/s
Halvorsen per address:     6,000 ÷ 3                      = 2,000 req/s
a pod that owns one Halvorsen address:  2,000 + 250       = 2,250 req/s
against its 350 rating:    2,250 ÷ 350                    ≈ 6.4×
chance two of the three addresses hash to the same pod:
                           1 − (59/60 × 58/60)            ≈ 4.9%   → that pod: 4,250 req/s, 12×
```

The same arithmetic one tier up shows why layer-4 nodes should never pick an HAProxy node by source
address alone:

```
12 HAProxy nodes in dc-east, average                     30,000 ÷ 12 = 2,500 req/s
a node owning one Halvorsen address:  2,000 + 24,000 ÷ 12 = 4,000 req/s ≈ 1.6× average
chance two addresses share a node:    1 − (11/12 × 10/12) ≈ 23.6%  → 6,000 req/s, 2.4× average
```

Even across all 24 HAProxy nodes of both sites, three addresses can occupy at most three nodes; the
other 21 never see Halvorsen at all, however idle they are. That is `K-05`. Larkspur's layer-4 nodes
hash on the full five-tuple (doc 03), which includes the client's source *port*, so each of
Halvorsen's thousands of connections is placed independently. Five-tuple hashing gives flow
affinity — every packet of a connection reaches the same place, which is required — without
client affinity, which is not.

---

## Hash inputs must agree across every balancer

A hash scheme is a function, and a function only gives the same answer if every caller feeds it
the same inputs. With affinity, "the balancer" is usually many processes — every `preview-svc` pod
computes cache placement for itself, and each of `dc-east`'s four layer-4 nodes picks HAProxy nodes
for itself. They must all agree on five things:

1. **The key bytes.** `doc:81723:v4:p1` and `doc:81723:v4:p01` are different keys. A library upgrade

   that changes key formatting on half the pods splits every key into two copies.
2. **The hash function.** Two client libraries — one using MD5 `ketama`, one using MurmurHash —

   place the same key on different nodes.
3. **The membership list.** During a rollout that adds `pc-13`, some pods have 13 nodes and some

   have 12; for the 7.7% of keys that `pc-13` takes over, the two groups disagree.
4. **Node identity.** If one group hashes node *names* and another hashes node *IP addresses*, the

   rings differ entirely.
5. **Order, for index-based schemes.** Modulo and jump hashing return a *position* in a list, so

   two callers with the same nodes in a different order disagree on almost everything. Ring and
    rendezvous hashing hash node names, so order does not matter. Maglev's table depends on the
    order backends take turns, so its implementations sort the list first.

Disagreement is quiet. Nothing errors; the hit ratio just falls, or worse, writes and reads for the
same key go to different nodes:

```mermaid
sequenceDiagram
    participant A as preview-svc pod A (ring of 13)
    participant B as preview-svc pod B (ring of 12)
    participant N13 as pc-13
    participant N03 as pc-03
    A->>N13: lookup doc:81723:v4:p1 — miss
    A->>N13: store fresh thumbnail
    B->>N03: lookup doc:81723:v4:p1 — hit on the old copy
    Note over A,B: document re-rendered at v4 after a correction
    A->>N13: invalidate — but B keeps reading pc-03
    B->>N03: lookup — stale thumbnail served
```

That is `K-07`. For the layer-4 tier the consequence is sharper: Larkspur's layer-4 nodes use
consistent hashing precisely so that, when ECMP moves a flow from one layer-4 node to another,
the new node computes the *same* HAProxy node and the connection survives. That holds only if all
four have the same HAProxy list; when they briefly disagree, mid-connection resets follow — `F-04`
in [doc 03](03-layer-4-load-balancing-nat-dsr-and-tunnels.md).

The defence is to distribute membership as one versioned object (a service-discovery record with a
version number) and to make membership changes slow enough that every caller has converged before
traffic depends on the new owner: add the node to the list, wait for every caller to report the new
version, then let it take keys.

---

## Configuration for hashing and affinity

**HAProxy** (3.x):

```haproxy
backend preview_cache_http                     # an HTTP-speaking cache tier, hashed by key
    balance hdr(X-Preview-Key)                 # hash a request header; also: balance uri
    hash-type consistent                       # ring with weighted points, not modulo
    hash-balance-factor 125                    # bounded loads: no server above 125% of average
    server pc-01 10.40.0.11:8080 check weight 100

backend docs_api_sticky                        # if you must: LB cookie, short-lived
    balance roundrobin
    cookie SRV insert indirect nocache maxlife 1h
    option redispatch                          # reroute if the pinned server is down
    server docs-api-001 10.20.1.11:8080 check cookie d001

backend legacy_by_source                       # source-IP affinity: avoid (K-05)
    balance source
    hash-type consistent
```

**Envoy** — the hash key is chosen on the route, the algorithm on the cluster:

```yaml
# route
route:
  cluster: preview_cache
  hash_policy:
  - header: { header_name: x-preview-key }
# cluster
- name: preview_cache
  lb_policy: RING_HASH                      # or MAGLEV (table size 65,537 by default)
  ring_hash_lb_config:
    minimum_ring_size: 2400                 # about 200 points for each of 12 hosts
  common_lb_config:
    consistent_hashing_lb_config:
      hash_balance_factor: 125              # bounded loads, minimum 100
```

**NGINX**:

```nginx
upstream preview_cache {
    hash $http_x_preview_key consistent;   # ketama-compatible ring
    server 10.40.0.11:8080;
}
```

**AWS** (doc 14 and doc 15 cover the details):

```bash
# ALB, application-cookie stickiness that ends with the app's session
aws elbv2 modify-target-group-attributes --target-group-arn "$TG_ARN" --attributes \
  Key=stickiness.enabled,Value=true Key=stickiness.type,Value=app_cookie \
  Key=stickiness.app_cookie.cookie_name,Value=LKSESSION \
  Key=stickiness.app_cookie.duration_seconds,Value=3600
# NLB source-IP stickiness: stickiness.type=source_ip — the Halvorsen problem on AWS
```

---

## The hashing and affinity failure catalogue

| Class | Scenarios |
|---|---|
| **Membership changes move state** | `K-01`, `K-02`, `K-07` |
| **Keys are not evenly loaded** | `K-03`, `K-04`, `K-08` |
| **Affinity on the wrong thing** | `K-05`, `K-06` |

### K-01 · Modulo hashing reshuffles 92.3% of keys when a node is added

**What you see.** Immediately after a `preview-cache` node is added (or one fails), the cache hit
ratio collapses from 94% to single digits, `render-svc` queues explode, and preview latency climbs
to timeouts across all users.

**Mechanism.** hash mod 12 equals hash mod 13 for only 1/13 of keys, so 92.3% move; misses go from
360 to about 5,570 per second, 9.7 times `render-svc`'s maximum.

**Confirm it.** Hit ratio per cache node: a modulo reshuffle drops *every* node's hit ratio at once,
including old nodes, whereas a consistent-hash change drops mainly the new node's. Check the client
library's distribution setting (memcached clients call it `distribution` or `ketama`).

**Recover.** ⚠️ Removing the new node does not help much — the keys written since the change are on
their new owners, so going back is a second reshuffle. Shed preview load instead (serve placeholder
thumbnails for cold keys), let the cache refill, and protect `render-svc` with admission control.

**Prevent.** Consistent hashing in every cache client, enforced in a shared library. Cost: none
worth naming.

### K-02 · Consistent hashing still overloads `render-svc` when a node is added at peak

**What you see.** A planned `preview-cache` expansion at 15:00 causes several minutes of `render-svc`
saturation and slow previews, even though only the new node's hit ratio dropped.

**Mechanism.** 7.7% of keys move; hit ratio falls to 86.8%; misses rise from 360 to 792 per second,
plus 40 exports, against a 576 maximum. The same change at the trough produces about 104 renders per
second — unless `render-svc` has autoscaled down to about 7 instances, in which case it is 1.4×
overloaded at night too.

**Confirm it.** Overlay the cache change time on `render-svc` request rate and queue depth; the miss
increase should be concentrated on the new node.

**Recover.** Temporarily scale `render-svc` up; shed or degrade previews for cold keys; do not
remove the new node (that moves the same keys back).

**Prevent.** Change membership at the trough with `render-svc` pinned at size; stage the addition in
at least 3 steps at peak; or warm the new node by dual-writing before it owns keys. Cost: slower,
more deliberate capacity changes.

### K-03 · Too few virtual nodes leave the ring uneven

**What you see.** Cache nodes with identical hardware show persistently different key counts,
memory use and hit ratios — one node evicting heavily while another is half empty.

**Mechanism.** With one point per node the busiest of 12 nodes owns about 3.1 times its share; with
100 points, about 1.17×; with 200, about 1.12×. A fixed total ring size divided among a growing
number of nodes quietly drops points per node.

**Confirm it.** Key count or lookup rate per node; compute the ratio of busiest to average. Inspect
the ring configuration (`minimum_ring_size` in Envoy, points per server in the client library).

**Recover.** Increase points per node. ⚠️ Changing the point count changes the ring, which moves
keys like a membership change — do it at the trough.

**Prevent.** 100–200 points per node, recomputed when node count changes; or Maglev or rendezvous
hashing, which balance without virtual nodes.

### K-04 · A hot key overloads one node regardless of hashing

**What you see.** One cache node far busier than the others (3.2× in the example), and bursts of
identical render requests for one document page.

**Mechanism.** One key lives on one node; 1,200 lookups per second for a single page put 1,600 on
its node. When the key misses, every concurrent lookup misses: about 1,800 duplicate renders during
one 1.5 s render.

**Confirm it.** Top keys by lookup rate (most caches can sample this); duplicate render requests
for the same key in `render-svc` logs.

**Recover.** Add request coalescing or a local TTL cache in `preview-svc` for that key; pre-render
and pin it.

**Prevent.** Coalescing on every miss path, a small per-pod cache, and key replication for known-hot
keys. Cost: a little staleness from the local cache.

### K-05 · Source-IP affinity concentrates Halvorsen's 6,000 requests per second

**What you see.** Three backends (or three HAProxy nodes) persistently far hotter than the rest,
with the heat following one customer's traffic.

**Mechanism.** Three source addresses can occupy at most three backends: 2,250 requests per second
on a pod rated at 350, or 4,000 on an HAProxy node averaging 2,500 — more when two addresses
collide.

**Confirm it.** Requests per source address at the load balancer; per-backend load against the
backends that the top addresses hash to.

**Recover.** Switch the pool's algorithm away from source hashing (HAProxy `balance roundrobin` and
reload); if affinity is truly needed, hash a cookie or header instead.

**Prevent.** Never use source-IP affinity for clients you do not control; hash the five-tuple at
layer 4. Cost: if sessions depended on it, they must move to a shared store first.

### K-06 · Sticky cookies pin users to draining or failed backends, and sessions are lost

**What you see.** Users logged out during deploys or after a backend failure; errors for a subset
of users after a server was "drained"; old backends hot and new ones idle after a scale-out; one
integration's whole load on one backend.

**Mechanism.** Stickiness routes on a cookie, not on capacity or health. Session state lived only in
one backend's memory; HAProxy `drain` still serves sticky clients; new backends get only new
sessions; a shared cookie jar pins 6,000 requests per second to one pod.

**Confirm it.** Requests per backend split by "had a stickiness cookie" versus "new"; for HAProxy,
`show servers state` during a deploy to see which state servers were in.

**Recover.** Use `maint`, not `drain`, for servers that must stop now; shorten the stickiness
duration; for a pinned integration, disable stickiness on its route.

**Prevent.** Externalise session state and disable stickiness. If it must stay: application-cookie
stickiness, short durations, drain that waits for sessions or explicitly moves them.

### K-07 · Balancers hash with different node lists or inputs

**What you see.** Hit ratio drifting down with no change in traffic; stale content served for some
users after invalidation; a burst of resets at the layer-4 tier during a backend-list change.

**Mechanism.** Callers disagree on key bytes, hash function, membership, node identity, or (for
modulo, jump and Maglev) order, so the same key maps to different nodes on different callers.

**Confirm it.** Have each caller report a hash of its membership list and library version; any
disagreement is the bug. For a specific key, compute its owner on two callers and compare.

**Recover.** Roll every caller to one membership version; flush the affected keys.

**Prevent.** One shared client library; versioned membership distributed from one source;
membership changes that wait for all callers to converge before the new node takes keys.

### K-08 · Bounded-load spillover cascades and turns hits into misses

**What you see.** With `hash-balance-factor` enabled, cache nodes all stay near the cap, yet the miss
rate rises sharply when one key gets hot, and `render-svc` saturates.

**Mechanism.** The hot node's excess (975 lookups per second) spills to about five successors. A
quarter of the spilled requests are the hot node's ordinary keys, which miss on the successors:
about 244 extra misses per second, pushing `render-svc` from 400 to about 644 against 576.

**Confirm it.** A rise in misses on nodes adjacent (on the ring) to the hot node; HAProxy logs
showing requests served by a server other than the key's owner.

**Recover.** Raise the balance factor temporarily for the cache pool, or deal with the hot key
directly (`K-04`).

**Prevent.** Use bounded loads for backends where a misplaced request is cheap; for caches backed by
expensive work, handle hot keys explicitly and size nodes for the busiest key.

---

## What to take away

1. Affinity is for state — cache locality, in-memory sessions, sharded ownership — and every form of

   it overrides load balancing, moves state on membership changes, and loses state on failure.
    Remove the state from the backend wherever you can.
2. Modulo hashing keeps only 1/(*N* + 1) of keys in place when a node is added, so going from 12 to

   13 nodes moves 92.3% of them, and one node *failing* moves 91.7%.
3. Consistent hashing moves only about 1/(*N* + 1) — 7.7% for `preview-cache` — but that still more

   than doubles the miss rate (360 to 792 per second) and overloads `render-svc` at peak.
4. Change cache membership at the trough, and check that the fleet behind the cache has not scaled

   down in proportion; otherwise stage the change or warm the new node first.
5. Use 100–200 virtual nodes per physical node; with one point each, the busiest of 12 nodes owns

   about three times its share. Rendezvous and Maglev hashing balance well without virtual nodes.
6. Maglev trades a little extra movement for perfectly even, constant-time lookup; jump hash is

   perfect but only for numbered buckets that are never removed from the middle.
7. No hashing scheme splits a hot key. Coalesce misses, cache hot keys locally, or replicate them.
8. Bounded loads protects cache nodes by moving requests away from their owners, which turns hits

   into misses; use it where a misplaced request is cheap.
9. Sticky sessions and source-IP affinity route on a cookie or an address, not on capacity. One

   cookie jar or three NAT addresses can put a whole customer on one backend.
10. Every caller that hashes must agree on key bytes, hash function, membership, node identity and

    (for index-based schemes) order — disagreement shows up only as a falling hit ratio or stale data.

Next: [07-health-checking-and-outlier-detection.md](07-health-checking-and-outlier-detection.md),
which covers the first decision — which backends are eligible at all — and how long it takes to
notice that one is not.
