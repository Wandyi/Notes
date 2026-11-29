# PostgreSQL, Aurora, DynamoDB, MongoDB, Cassandra, CockroachDB and Spanner — a Principal-Level Comparison

**What this document is for.** You have to decide where a workload's data should live. At principal
level the question is rarely "which database is best?" It is: which data model does this workload
actually need, what consistency does it actually need, how will it grow, who will operate it, what
will it cost at ten times today's size, and how hard will it be to leave? This document compares seven
databases that come up in that conversation — **PostgreSQL**, **Amazon Aurora**, **Amazon DynamoDB**,
**MongoDB**, **Apache Cassandra**, **CockroachDB**, and **Google Cloud Spanner** — on where each fits,
how each works inside, what each promises about consistency, how each scales and fails, how each is
operated, and what each costs.

It is the companion to [`MessagingSystemsComparison.md`](MessagingSystemsComparison.md) and uses the
same method and the same running company, Riverbend.

**Versions in scope** (as of November 2026): PostgreSQL 18 and 19 (19 was released on 19 November
2026), Aurora PostgreSQL-Compatible plus Aurora DSQL, DynamoDB as documented in late 2026, MongoDB 8.x,
Apache Cassandra 5.0 (with 6.0 in pre-release), CockroachDB 26.x, and Spanner with its 2024 editions
model. Prices are rounded list prices (AWS `us-east-1`, Google Cloud regional and multi-region); they
are there to make the arithmetic readable, so check current prices before you reuse a dollar figure.

---

## How to read this document

Database comparisons usually take the form of a feature grid: ACID yes or no, horizontal scaling yes or
no, JSON support yes or no. Every one of these seven databases ticks most of those boxes today. Postgres
stores JSON. MongoDB has multi-document transactions. DynamoDB has transactions. Cassandra is getting
them. Spanner speaks a PostgreSQL dialect. The grid tells you almost nothing, because **the important
differences are not whether a feature exists but what it costs to use, how it behaves when something
fails, and which design it pushes you toward.**

So the method is the same as the messaging document:

1. **Build the mental models first** (Parts 2–9). There are really five families here, and once you

   can see how each one stores and replicates data, most of their trade-offs become predictable.
2. **Compare along one axis at a time** (Parts 10–23): one write traced through all seven, consistency

   and isolation, transactions, data modelling, scaling, performance, availability, durability,
    operations, multi-region, security, ecosystem, cost, and licensing.
3. **Decide** (Parts 24–27), with a reusable decision procedure, and show where it lands for a

   realistic company.

Every comparison uses **one running system** — Riverbend, now with six data workloads of very different
shapes — so every number is derived from something concrete. Where a figure comes from published
guidance or operating experience rather than arithmetic, the document says so and gives a range.
Riverbend's own measurements are illustrative numbers for a fictional company.

---

## Index

- [Part 0 — What you are actually choosing when you choose a database](#part-0--what-you-are-actually-choosing-when-you-choose-a-database)
- [Part 1 — The running system: Riverbend's six data workloads](#part-1--the-running-system-riverbends-six-data-workloads)
- [Part 2 — Five mental models, and the vocabulary they need](#part-2--five-mental-models-and-the-vocabulary-they-need)
- [Part 3 — PostgreSQL: one primary, done very well](#part-3--postgresql-one-primary-done-very-well)
- [Part 4 — Aurora: PostgreSQL with the storage layer replaced](#part-4--aurora-postgresql-with-the-storage-layer-replaced)
- [Part 5 — DynamoDB: a partitioned key-value service you do not operate](#part-5--dynamodb-a-partitioned-key-value-service-you-do-not-operate)
- [Part 6 — MongoDB: documents, replica sets, and shards](#part-6--mongodb-documents-replica-sets-and-shards)
- [Part 7 — Cassandra: a leaderless ring built for writes](#part-7--cassandra-a-leaderless-ring-built-for-writes)
- [Part 8 — CockroachDB: PostgreSQL's interface on a Raft-replicated key-value store](#part-8--cockroachdb-postgresqls-interface-on-a-raft-replicated-key-value-store)
- [Part 9 — Spanner: global consistency from synchronised clocks](#part-9--spanner-global-consistency-from-synchronised-clocks)
- [Part 10 — One write, seven journeys](#part-10--one-write-seven-journeys)
- [Part 11 — Consistency and isolation: what each database lets you see](#part-11--consistency-and-isolation-what-each-database-lets-you-see)
- [Part 12 — Transactions, and the hot-row problem every database shares](#part-12--transactions-and-the-hot-row-problem-every-database-shares)
- [Part 13 — Data modelling: schema-first versus access-pattern-first](#part-13--data-modelling-schema-first-versus-access-pattern-first)
- [Part 14 — Scaling reads, writes, and data size](#part-14--scaling-reads-writes-and-data-size)
- [Part 15 — Performance: latency, throughput, and how to read a benchmark](#part-15--performance-latency-throughput-and-how-to-read-a-benchmark)
- [Part 16 — Availability: what each database does when hardware fails](#part-16--availability-what-each-database-does-when-hardware-fails)
- [Part 17 — Durability, backups, and recovering from your own mistakes](#part-17--durability-backups-and-recovering-from-your-own-mistakes)
- [Part 18 — Day-2 operations: schema changes, upgrades, and maintenance](#part-18--day-2-operations-schema-changes-upgrades-and-maintenance)
- [Part 19 — Multi-region, disaster recovery, and data residency](#part-19--multi-region-disaster-recovery-and-data-residency)
- [Part 20 — Security and multi-tenancy](#part-20--security-and-multi-tenancy)
- [Part 21 — Ecosystem, change data capture, and integration](#part-21--ecosystem-change-data-capture-and-integration)
- [Part 22 — Cost, derived for Riverbend](#part-22--cost-derived-for-riverbend)
- [Part 23 — Licensing, governance, and lock-in](#part-23--licensing-governance-and-lock-in)
- [Part 24 — Where each database is the right answer, and where it is not](#part-24--where-each-database-is-the-right-answer-and-where-it-is-not)
- [Part 25 — A decision procedure you can reuse](#part-25--a-decision-procedure-you-can-reuse)
- [Part 26 — Riverbend's decision, workload by workload](#part-26--riverbends-decision-workload-by-workload)
- [Part 27 — Migrating between these databases](#part-27--migrating-between-these-databases)
- [Part 28 — Anti-patterns that show up in design reviews](#part-28--anti-patterns-that-show-up-in-design-reviews)
- [Part 29 — Questions a principal engineer should be able to answer](#part-29--questions-a-principal-engineer-should-be-able-to-answer)
- [Appendix A — The full comparison table](#appendix-a--the-full-comparison-table)
- [Appendix B — Golden starting configurations](#appendix-b--golden-starting-configurations)
- [What to take away](#what-to-take-away)

---

## Part 0 — What you are actually choosing when you choose a database

The same progression of thinking that applies to messaging systems applies here, and naming it tells
you what to aim for.

- **An early-career engineer asks: SQL or NoSQL?** That question made sense in 2012. Today it mostly
hides the real decisions, because "NoSQL" databases have transactions and secondary indexes, and SQL
databases scale horizontally.
- **A senior engineer asks: which data model fits?** Relational tables with joins, documents, wide
rows keyed by partition, or key-value items. This is a good question and settles many decisions.
- **A staff engineer asks: what consistency does this need, and what happens when it fails?** What can
a reader see while a write is in progress? Can two buyers both purchase the last unit? What happens
to in-flight transactions when the primary dies, or when a region goes dark?
- **A principal engineer asks: how many databases should we run, what will each cost at ten times
today's size, and what does leaving cost?** Every database you add is a separate on-call skill set,
backup regime, upgrade calendar, security review, and data-governance surface. And each one shapes
application code in ways that make it expensive to replace — a DynamoDB single-table design or a
Cassandra query-per-table model does not port to anything else without a rewrite.

Choosing a database bundles six decisions. The seven databases differ on each one independently:

```mermaid
flowchart TD
    D["Choosing a database"] --> M["1. Data model<br/>tables, documents, wide rows, or items"]
    D --> C["2. Consistency model<br/>what readers can see, what<br/>concurrent writers can break"]
    D --> S["3. Scaling model<br/>one primary, shared storage,<br/>partitions, or consensus ranges"]
    D --> O["4. Operating model<br/>who is paged, which skills you hire"]
    D --> K["5. Cost curve<br/>which unit you pay for, how it grows"]
    D --> R["6. Reversibility<br/>how much code assumes this database"]
```

1. **The data model** decides which queries are cheap. A relational model makes any query possible and

   makes you pay for it at query time. A key-value or wide-row model makes the queries you designed for
    very cheap and the ones you did not design for impossible.
2. **The consistency model** decides which bugs are possible. Part 11 shows two buyers buying the same

   last unit under the default settings of several of these databases.
3. **The scaling model** decides what happens at ten times the load: whether you buy a bigger machine,

   add read replicas, add partitions automatically, or redesign your keys.
4. **The operating model** decides your headcount: three of the seven (Aurora, DynamoDB, Spanner) exist

   only as managed services; the others can be self-run or bought managed.
5. **The cost curve** decides when the choice stops being cheap. Request-priced databases (DynamoDB,

   Aurora DSQL) grow linearly with traffic; node-priced databases are mostly fixed until you add nodes.
6. **Reversibility** decides what the first five mistakes cost. Moving from Aurora PostgreSQL to plain

   PostgreSQL is a data copy. Moving from DynamoDB to anything is a rewrite of the data access layer.

The two axes that give the best first sort — how strong are cross-row guarantees, and how far does it
scale writes horizontally — place the seven like this:

```mermaid
quadrantChart
    title Transaction scope versus horizontal write scaling
    x-axis One write node --> Writes scale across many nodes
    y-axis Single-row or single-partition guarantees --> Multi-row ACID across the whole database
    quadrant-1 Distributed SQL
    quadrant-2 Single-writer relational
    quadrant-3 Single-node stores
    quadrant-4 Partitioned NoSQL
    PostgreSQL: [0.12, 0.90]
    Aurora PostgreSQL: [0.22, 0.88]
    CockroachDB: [0.82, 0.86]
    Spanner: [0.90, 0.92]
    MongoDB sharded: [0.70, 0.55]
    DynamoDB: [0.88, 0.40]
    Cassandra: [0.92, 0.18]
```

Read it this way. PostgreSQL and Aurora give you full transactions but one machine accepts writes.
Cassandra and DynamoDB spread writes over many machines but give strong guarantees only within one key
or partition (DynamoDB's transactions sit above the line, with limits). MongoDB sits in between.
CockroachDB and Spanner are the attempt to have both, and Part 12 shows what that costs in latency.

---

## Part 1 — The running system: Riverbend's six data workloads

**Riverbend** is the online marketplace used throughout this repository. It handles about 240,000
orders an hour at average load, runs fulfillment warehouses, and — new for this document — is expanding
from AWS `us-east-1` into Frankfurt (`eu-central-1`) and Singapore (`ap-southeast-1`), with warehouses
in each region. Its data platform team is six engineers.

Riverbend has six data workloads. As in the messaging document, they were chosen because each has a
different shape, and the shape decides the right database.

### D1 — `orders`: the system of record for orders and payments

```
orders per hour (average)          = 240,000  -> 240,000 ÷ 3,600 = 66.7 orders/s
orders per second (evening peak)   = 354      (3,400 order events/s ÷ 9.6 events per order)
rows written per order             ≈ 5 inserts (order, ~3 line items, payment)
                                   + 9.6 status updates over the order's life ≈ 15 row writes
row writes per second, average     ≈ 66.7 × 15 ≈ 1,000
row writes per second, peak        ≈ 354 × 15 ≈ 5,300
reads per second (order history, status pages, back office) = 4,000 average, 18,000 peak
storage per order, with indexes    ≈ 3 KB
storage per day                    = 66.7 × 86,400 × 3 KB ≈ 17.3 GB
storage per year                   ≈ 17.3 GB × 365 ≈ 6.3 TB; two years kept online ≈ 12.6 TB
```

What matters most: **multi-row transactions** (an order, its line items, and its payment are written
together or not at all), **joins and ad-hoc queries** (the support team, finance, and fraud all query
orders in ways nobody predicted), and **strong consistency** (money).

### D2 — `carts and sessions`: high-volume single-key access

```
active carts                = 40 million, each expiring 30 days after last use
average cart size           = 3 KB
reads per second            = 15,000 average, 60,000 peak
writes per second           = 3,000 average, 12,000 peak
flash sales                 = up to 5× normal traffic within two minutes, without warning
storage                     = 40 million × 3 KB = 120 GB
```

Every access is by one key (`cart_id` or `session_id`). No joins, no reporting. A customer must see the
item they just added (read-your-writes), but nothing else needs cross-row consistency. Availability
during a flash sale matters more than anything.

### D3 — `catalog`: 180 million listings with varying shapes

```
listings                    = 180 million
average document size       = 4 KB
distinct attribute names    = 600+ across categories (shoe width, lens mount, voltage, fabric ...)
seller edits                = 1,500/s average, 6,000/s during bulk imports
reads                       = 25,000/s (product pages; full-text search is served by OpenSearch)
storage                     = 180 million × 4 KB = 720 GB, growing about 60% a year
```

A listing is naturally one nested object: core fields, category-specific attributes, an array of
variants (size and colour combinations, each with its own price and image list), and seller-supplied
specifications. Seller tools filter by any attribute. Every change must flow to OpenSearch within a
few seconds. The catalog has run on MongoDB since 2021, and part of the review is whether to keep it
there or consolidate onto PostgreSQL.

### D4 — `activity`: a write-heavy time-ordered stream per user

Every clickstream event (from the messaging document's W2) is also stored per user, to power "recently
viewed", personal recommendations, and seller analytics:

```
writes per second           = 34,000 average, 91,000 peak
stored row size             = 200 bytes (compacted from the 1.19 KB event)
retention                   = 90 days, then expire automatically
rows stored                 = 34,000 × 86,400 s × 90 days ≈ 264 billion
logical data                = 264 billion × 200 B ≈ 52.9 TB
reads                       = 6,000 queries/s, each "the last 50 events for user u_19224817"
```

No transactions, no joins, eventual consistency is fine (a "recently viewed" list that is one second
stale is harmless). The hard parts are write volume, storage volume, and expiry.

### D5 — `global inventory`: strongly consistent counts across three regions

With warehouses in three regions, a buyer in Frankfurt can buy stock that sits in a Singapore
warehouse. Inventory counts must be strongly consistent across regions — **Riverbend must never sell
the last unit twice** — and the system must keep working if a whole region fails.

```
SKU-warehouse rows          = 25 million
reservations                = 300/s average, 1,600/s peak (the reservation flow from the messaging doc's W5)
hot items                   = a flash-sale SKU can receive 2,000 reservation attempts per second
round-trip times between regions (typical):
  us-east-1 <-> eu-central-1      ≈ 90 ms
  eu-central-1 <-> ap-southeast-1 ≈ 160 ms
  us-east-1 <-> ap-southeast-1    ≈ 210 ms
```

Part 12 shows that the hot-item requirement, not the global one, is the hardest part of D5.

### D6 — `seller payouts ledger`: a financial ledger

```
ledger entries per day      = 12 million -> 12,000,000 ÷ 86,400 ≈ 139/s average
entry size with indexes     ≈ 400 bytes
storage per year            = 12 million × 365 × 400 B ≈ 1.75 TB
retention                   = 7 years (regulatory)
```

Double-entry: every transfer writes balanced debit and credit entries that must sum to zero, entries
are never updated or deleted, and month-end reporting joins entries to sellers, orders, and fee
schedules. Correctness and auditability dominate everything; volume is modest.

### The six shapes side by side

| | D1 orders | D2 carts | D3 catalog | D4 activity | D5 global inventory | D6 ledger |
|---|---|---|---|---|---|---|
| Write rate (peak) | ~5,300 rows/s | 12,000/s | 6,000/s | 91,000/s | 1,600/s (2,000/s on one SKU) | ~500/s |
| Read rate (peak) | 18,000/s | 60,000/s | 25,000/s | 6,000 queries/s | 1,600/s | Low, reporting |
| Data size | 12.6 TB | 120 GB | 720 GB | 52.9 TB | ~50 GB | 1.75 TB/year, 7 years |
| Access pattern | Many, unpredictable | One key | By id, by attributes | By user, newest first | By SKU and warehouse | By account, by period |
| Transactions | Multi-row | Single item | Single document, mostly | None | Conditional decrement | Multi-row, balanced |
| Consistency need | Strong | Read-your-writes | Per document | Eventual | Strong, global | Strong, serializable |
| Hard part | Growth on one writer | Spiky load | Shape variety | Volume and expiry | Distance and hot rows | Invariants and audit |

```mermaid
flowchart LR
    subgraph APPS["Riverbend services"]
        CO["checkout-api"]
        CA["cart-service"]
        SE["seller tools"]
        WEB["web and apps"]
        INV["inventory-service"]
        PAY["payouts-service"]
    end
    CO -->|"D1 orders and payments<br/>multi-row transactions"| D1[("orders")]
    CA -->|"D2 single-key reads and writes<br/>60,000/s peak"| D2[("carts and sessions")]
    SE -->|"D3 nested documents<br/>600+ attribute names"| D3[("catalog")]
    WEB -->|"D4 append per user<br/>91,000/s peak, 90-day expiry"| D4[("activity")]
    INV -->|"D5 conditional decrements<br/>3 regions, strong"| D5[("global inventory")]
    PAY -->|"D6 balanced entries<br/>7-year audit"| D6[("payouts ledger")]
```

---

## Part 2 — Five mental models, and the vocabulary they need

Seven databases, but only five ways of building one. Learn the five and you can predict most of each
database's behaviour.

### The vocabulary first

- **Replication** means keeping copies of data on several machines. Three styles matter here:
  - **Primary–replica**: one machine (the primary) accepts writes and ships its changes to replicas.
  Replicas can be **synchronous** (the primary waits for them before confirming a commit) or
  **asynchronous** (it does not wait, so a replica can be slightly behind).
  - **Quorum**: a write goes to several copies and succeeds when a set number of them confirm. If
  there are `N` copies, writes wait for `W` and reads ask `R`, then `R + W > N` guarantees that every
  read set overlaps every write set, so a read sees the latest acknowledged write.
  - **Consensus** (Raft or Paxos): a group of copies elects a leader, and a write is committed when a
  majority has stored it. This gives a single agreed order of writes and tolerates the loss of any
  minority.
- **Partitioning** (also called sharding) means splitting data across machines by key, so that each
machine holds only part of it. Partitioning is what makes *writes* scale; replication alone only
makes *reads* and *availability* scale.
- **A transaction** is a group of reads and writes that succeed or fail together. **ACID** names its
properties: atomic (all or nothing), consistent (constraints hold), isolated (concurrent transactions
do not see each other's partial work, to a degree set by the **isolation level**), and durable
(committed data survives crashes).
- **CAP** says that when a network partition separates machines, a system must choose between staying
**consistent** (refusing some requests) and staying **available** (answering, possibly with stale or
conflicting data). **PACELC** adds the part that matters every day: *even without a partition*, there
is a trade-off between **latency** and **consistency** — waiting for more copies to agree is slower.
This second half explains most of the performance differences in Part 15.

### Model 1 — Single-primary relational: PostgreSQL

One machine holds all the data and accepts all writes. Replicas receive a stream of changes (the
write-ahead log) and serve reads. Transactions of any shape are cheap, because everything is on one
machine. The limit is that one machine: its CPU, memory, disk throughput, and connection count.

### Model 2 — Shared-storage relational: Aurora

Still one machine accepts writes, but the storage is a separate distributed service, replicated six
ways across three availability zones. The writer sends only its log to storage; replicas read the same
storage rather than keeping their own copy. This removes most of the storage and replication pain of
Model 1 while keeping its transaction model — and its single writer.

### Model 3 — Partitioned key-value and wide-row stores: DynamoDB and Cassandra

Data is split by a **partition key** across many machines, and each partition is replicated (DynamoDB
uses a leader per partition with copies in three AZs; Cassandra uses leaderless quorums). Writes
scale with the number of partitions. The cost: you can only query efficiently by the key you
partitioned on, there are no joins, and transactions are absent (Cassandra 5) or limited (DynamoDB).

### Model 4 — Document database with replica sets and shards: MongoDB

Each **replica set** is primary–replica, like Postgres, but with automatic elections built in.
Optionally, many replica sets form a **sharded cluster**, partitioned by a shard key. The data unit is
a nested document, so data that would be spread over several relational tables often lives in one
document, which makes single-document writes atomic without a transaction.

### Model 5 — Distributed SQL: CockroachDB and Spanner

Data is split into many small **ranges** (CockroachDB) or **splits** (Spanner), each replicated by its
own consensus group. A SQL layer on top runs transactions that can span any ranges, using a
distributed commit protocol. You get relational semantics *and* horizontal write scaling, and you pay
in latency: every commit waits for a majority of replicas, which may be in other zones or regions.

```mermaid
flowchart TB
    subgraph M1["1 Single primary: PostgreSQL"]
        P1["primary<br/>all writes"] -->|"WAL stream"| R1["replica"]
        P1 -->|"WAL stream"| R2["replica"]
    end
    subgraph M2["2 Shared storage: Aurora"]
        W2["writer"] -->|"log records only"| ST[("storage: 6 copies, 3 AZs")]
        RD2["readers"] --> ST
    end
    subgraph M3["3 Partitioned: DynamoDB, Cassandra"]
        K1["partition A<br/>3 copies"]
        K2["partition B<br/>3 copies"]
        K3["partition C<br/>3 copies"]
    end
    subgraph M4["4 Replica sets and shards: MongoDB"]
        S1["shard 1<br/>primary + 2 secondaries"]
        S2["shard 2<br/>primary + 2 secondaries"]
    end
    subgraph M5["5 Distributed SQL: CockroachDB, Spanner"]
        SQL["SQL layer: transactions across ranges"] --> RG1["range 1<br/>consensus group"]
        SQL --> RG2["range 2<br/>consensus group"]
        SQL --> RG3["range 3<br/>consensus group"]
    end
```

### Every important property follows from the model

| Property | 1 Postgres | 2 Aurora | 3 DynamoDB / Cassandra | 4 MongoDB | 5 CockroachDB / Spanner |
|---|---|---|---|---|---|
| Who accepts writes | One primary | One writer | Every partition's leader / any replica | One primary per shard | Every range's leader |
| Write scaling | Bigger machine | Bigger machine | Add partitions | Add shards | Add nodes, automatically |
| Transaction scope | Anything | Anything | One item or partition (DynamoDB: up to 100 items) | One document; multi-document with cost | Anything, with latency cost |
| Ad-hoc queries and joins | Full SQL | Full SQL | No joins; query by key | Aggregation pipeline, limited joins | Full SQL |
| Commit latency source | Local disk, optional sync replica | Quorum of 4 of 6 storage copies | Leader plus one more copy / W replicas | Majority of replica set | Majority of the range's replicas |
| What breaks first at scale | The single machine | The single writer | Hot partition keys | Shard key choice | Hot ranges and cross-region latency |

The rest of this document is, in effect, a long elaboration of this table.

---

## Part 3 — PostgreSQL: one primary, done very well

PostgreSQL is the reference point for this whole comparison. It is the most capable general-purpose
database here, the most widely understood, and — for a surprising share of workloads — the right
answer. Its trade-offs all come from one design choice: one machine owns the data.

### How a write works: WAL first, data later

When a transaction commits, PostgreSQL does not immediately rewrite the table's data files. It first
appends a description of the change to the **write-ahead log** (WAL), a sequential file, and `fsync`s
it. Only then does it report success. The changed data pages stay in memory (`shared_buffers`) and are
written to the data files later, in the background, by **checkpoints**. If the machine crashes, the
database replays the WAL from the last checkpoint and recovers every committed transaction. Sequential
log writes are fast; random page writes are deferred and batched.

The WAL is also how replication works: replicas receive the WAL stream and replay it.

### MVCC, and why VACUUM exists

PostgreSQL uses **multi-version concurrency control** (MVCC): an `UPDATE` does not overwrite a row in
place; it writes a new version of the row and marks the old one as dead once no transaction needs it.
Readers see the version that matches their snapshot, so **readers never block writers and writers
never block readers**. That is the main reason PostgreSQL handles mixed read and write workloads well.

The cost is garbage. Dead row versions accumulate until **VACUUM** removes them. The background
**autovacuum** process does this continuously, and when it cannot keep up — a long-running
transaction holds old snapshots open, or a table is updated far faster than autovacuum is tuned for —
tables and indexes **bloat**: they grow on disk, scans get slower, and caches hold less useful data.

Work through D1. Each order is updated 9.6 times over its life:

```
updates per second (average)  = 66.7 orders/s × 9.6 ≈ 640
dead row versions created     = 640 per second ≈ 55 million per day
```

Autovacuum has to clean up 55 million dead versions a day on the orders table alone. That is entirely
manageable with tuning (lower `autovacuum_vacuum_scale_factor` on large hot tables, more autovacuum
workers, and no transactions left open for hours) — but it is a thing someone must understand.
PostgreSQL 19 helps here++: autovacuum can process a table's indexes with parallel workers, and a new
scoring system decides which tables to vacuum first.++

A second, rarer hazard has the same root. PostgreSQL's transaction IDs are 32-bit, so after about two
billion transactions old rows must be "frozen" by vacuum; if freezing falls too far behind, the
database stops accepting writes to protect itself (**transaction ID wraparound**). It is well
monitored on managed services, but it is the reason "we turned autovacuum down because it was using
I/O" is one of the most dangerous sentences in PostgreSQL operations.

### Replication and high availability

- **Streaming replication** ships WAL to replicas continuously. By default it is **asynchronous**: the
primary commits without waiting, so a replica may be milliseconds to seconds behind, and a failover
to it can lose the last few transactions.
- **Synchronous replication** (`synchronous_standby_names`, for example `ANY 1 (replica_a, replica_b)`)
makes each commit wait until at least one replica has the WAL. No committed transaction is lost on
failover, at the cost of one round trip to another AZ on every commit (about 1–2 ms).
- **Failover is not built into PostgreSQL itself.** Self-run clusters use a tool such as Patroni (with
etcd for leader election) to detect failure and promote a replica. On AWS, **RDS Multi-AZ** handles it:
either a hidden synchronous standby with failover in about one to two minutes, or a **Multi-AZ DB
cluster** with two readable standbys and faster failover.
- **Logical replication** sends row-level changes rather than WAL bytes, which allows replicating
between major versions (used for near-zero-downtime upgrades) and into other systems.

### Connections are processes

Each PostgreSQL connection is a separate operating-system process with its own memory. A few hundred
connections are fine; several thousand are not. Applications with many instances (Riverbend runs about
400 checkout pods, each wanting a pool of 10) put a **connection pooler** — PgBouncer, or RDS Proxy on
AWS — in front, so 4,000 application connections share perhaps 200 database connections.

### What PostgreSQL gives you

- Full SQL, joins, window functions, constraints, foreign keys, triggers, and a query planner that
handles questions nobody anticipated when the schema was designed.
- **Serializable isolation** that actually works (Serializable Snapshot Isolation), plus Read Committed
by default and Repeatable Read (snapshot isolation).
- JSONB with indexes, full-text search, and an extension ecosystem nothing else matches: PostGIS for
geography, pgvector for embeddings, TimescaleDB for time series, Citus for sharding, and more.
- The PostgreSQL License, which is as permissive as licenses get, and a community governance model with
no single owning vendor.

### What it costs you

- **One writer.** Write throughput is bounded by one machine. A large modern instance handles tens of
thousands of simple writes per second, which covers most companies for a long time, but there is a
ceiling, and beyond it you shard (Citus, application-level sharding) or move to Model 5.
- **Vertical storage and recovery.** A 12.6 TB database on one machine means a replica rebuild copies
12.6 TB, and a major-version upgrade or restore of that size takes hours.
- **Operational knowledge**: vacuum, bloat, connection pooling, replication lag, failover tooling.

---

## Part 4 — Aurora: PostgreSQL with the storage layer replaced

Aurora PostgreSQL-Compatible runs PostgreSQL's query engine — the same parser, planner, and executor —
on top of storage that AWS built from scratch. Understanding that split explains everything Aurora is
good and bad at.

### "The log is the database"

In standard PostgreSQL, the primary writes WAL *and* eventually writes full data pages, and every
replica does the same on its own disks. Aurora's writer sends **only log records** to a distributed
storage service. The storage nodes apply the log records to pages themselves, in the background.

That storage service keeps **six copies of every piece of data across three AZs** (two per AZ), split
into 10 GB segments spread over many storage nodes. Writes and reads use quorums:

```
copies             = 6 (2 in each of 3 AZs)
write quorum       = 4 of 6
read quorum        = 3 of 6     (4 + 3 = 7 > 6, so every read quorum overlaps every write quorum)

lose a whole AZ    -> 4 copies remain -> writes still reach 4 of 6
lose an AZ and one more node -> 3 copies remain -> reads still possible, data still recoverable
```

```mermaid
flowchart TB
    W["Aurora writer instance<br/>PostgreSQL engine"] -->|"log records only,<br/>commit after 4 of 6 acks"| SV
    R1["reader 1"] -->|"reads pages"| SV
    R2["reader 2 ... up to 15"] -->|"reads pages"| SV
    W -.->|"log stream to update<br/>reader caches"| R1
    subgraph SV["Distributed storage volume, 10 GB segments"]
        subgraph AZA["AZ a"]
            A1[("copy 1")]
            A2[("copy 2")]
        end
        subgraph AZB["AZ b"]
            B1[("copy 3")]
            B2[("copy 4")]
        end
        subgraph AZC["AZ c"]
            C1[("copy 5")]
            C2[("copy 6")]
        end
    end
```

Consequences, each of which follows from the design:

- **Replicas do not copy data.** A reader attaches to the same storage volume. Adding one takes minutes
regardless of database size, and replica lag is usually tens of milliseconds, because readers only
need to update their in-memory caches from the writer's log stream.
- **Failover is fast.** If the writer dies, a reader is promoted; it already sees the storage. Failover
typically completes in well under a minute, and RDS Proxy shortens what clients notice.
- **Storage grows automatically** in 10 GB steps, up to a maximum of 128 TiB per cluster (check current
limits), and you pay only for what you use.
- **No checkpoints or full-page writes on the writer**, which removes a large share of PostgreSQL's
write I/O.
- **Instant clones**: a copy-on-write clone of a 12.6 TB database is available in minutes, which changes
how you test migrations and investigate incidents.

### What does not change: one writer

Aurora PostgreSQL still has exactly one writer instance. Everything in Part 3 about write ceilings,
vacuum, MVCC bloat, and connection limits still applies, because the engine is PostgreSQL. Aurora
removes storage, replication, and failover pain; it does not remove the single-writer limit.

AWS offers three ways around that limit, each a different product with different trade-offs:

- **Aurora Limitless Database** (generally available since late 2024) shards tables across many
Aurora PostgreSQL instances behind one endpoint, with distributed transactions. You choose a shard key,
much as you would with Citus.
- **Aurora DSQL** (generally available since May 2025) is not Aurora's storage with PostgreSQL on top;
it is a new serverless, distributed SQL database with a PostgreSQL-compatible interface, active-active
writes, and multi-Region strong consistency. It uses **optimistic concurrency** — transactions do not
take locks; conflicting transactions are detected at commit and one is rejected and must retry — and it
supports a subset of PostgreSQL features (check the compatibility list). Its multi-Region clusters must
stay within one geographic Region set; cross-continent clusters are not supported.
- **Aurora Global Database** adds read-only secondary clusters in other Regions, replicated at the
storage layer, typically less than a second behind, with managed switchover. Writes still go to one
Region.

### Pricing shapes design

Aurora Standard bills instances, storage ($0.10 per GB-month), and **I/O requests** ($0.20 per million).
**Aurora I/O-Optimized** removes the I/O charge in exchange for higher instance and storage prices. The
guideline AWS gives: if I/O is more than about a quarter of your Aurora bill, I/O-Optimized is
cheaper. Part 22 works this out for D1. **Aurora Serverless v2** scales capacity in fine steps (and can
scale to zero), which suits spiky or development workloads.

### What Aurora gives you, and what it costs

You get PostgreSQL's engine and ecosystem with storage that is more durable, replicas that are faster
to add and less laggy, faster failover, and less to operate. You pay with AWS lock-in at the storage
layer (the engine is PostgreSQL, so leaving is a data copy, not a rewrite), Aurora versions that follow
community PostgreSQL by some months, a price premium over RDS PostgreSQL, I/O billing to understand,
and the same single-writer ceiling.

---

## Part 5 — DynamoDB: a partitioned key-value service you do not operate

DynamoDB is a managed, partitioned key-value and document store. There are no servers, no versions,
and no maintenance windows. You define a table's key, choose a capacity mode, and AWS handles the rest.
The price of that simplicity is that **you must design your data around the queries you will run**,
before you write any code.

### Keys and partitions

Every item has a **primary key**:

- A **partition key** alone (for example, `cart_id`), or
- A **partition key plus a sort key** (for example, `user_id` and `event_time`), which stores all items
with the same partition key together, sorted, so you can query a range ("the latest 50 events for
`u_19224817`").

DynamoDB hashes the partition key to place each item on a **partition** — a slice of storage and
throughput, replicated across three AZs with one leader that handles writes. Each partition can serve
up to **3,000 read capacity units and 1,000 write capacity units per second** and holds about 10 GB.
DynamoDB splits partitions automatically as data or traffic grows.

```mermaid
flowchart LR
    APP["cart-service"] --> RT["request router"]
    RT -->|"hash of cart_id c_8812"| P1
    RT -->|"hash of cart_id c_3301"| P2
    subgraph P1["partition 1"]
        L1["leader, AZ a"] --> F1a["copy, AZ b"]
        L1 --> F1b["copy, AZ c"]
    end
    subgraph P2["partition 2"]
        L2["leader, AZ b"] --> F2a["copy, AZ a"]
        L2 --> F2b["copy, AZ c"]
    end
```

A write is acknowledged once the leader and at least one other copy have it durably. A **strongly
consistent read** goes to the leader; an **eventually consistent read** (the default, half the price)
can go to any copy and may miss a write from the last second.

### Capacity units, and why item size matters

```
1 write capacity unit (WCU / WRU) = one write of up to 1 KB
1 read capacity unit  (RCU / RRU) = one strongly consistent read of up to 4 KB,
                                    or two eventually consistent reads of up to 4 KB
item size limit                   = 400 KB
billable item size                = attribute data + about 100 bytes of per-item overhead
```

Work through a D2 cart write: a 3 KB cart costs **3 write units** every time it changes, even if only
one field changed, because DynamoDB rewrites the whole item. Reading it strongly consistent costs 1 read
unit (3 KB fits in 4 KB). Item size is therefore a cost design decision.

### Capacity modes

- **On-demand**: pay per request ($0.625 per million write units and $0.125 per million read units after
AWS's November 2024 price cut). No capacity planning. A table can instantly handle up to double its
previous peak traffic; growth faster than that can be throttled briefly while DynamoDB adds partitions
(you can pre-warm a table to avoid this).
- **Provisioned**: reserve throughput per second, with auto scaling; much cheaper per request for steady
traffic, with reserved capacity cheaper still. Traffic above what is provisioned is throttled.

### Indexes, transactions, streams, expiry

- **Global secondary indexes** (GSIs) are separate copies of the table keyed differently, maintained
asynchronously. Reads from them are always eventually consistent, and every write to the base table
that touches an indexed attribute costs an extra write per index.
- **Local secondary indexes** share the base table's partition key, must be created with the table, and
cap each partition key's data at 10 GB.
- **Transactions** (`TransactWriteItems`, `TransactGetItems`) cover up to 100 items across tables,
atomically, at **twice the capacity cost** of normal operations.
- **Conditional writes** ("decrement stock only if stock > 0") are atomic on a single item and are the
most important consistency tool in DynamoDB.
- **Streams** provide an ordered change log per item for 24 hours, consumed by Lambda or the Kinesis
adapter.
- **Time to live** (TTL) deletes expired items in the background, **without consuming write capacity**.
- **Point-in-time recovery** restores a table to any second in the last 35 days.

### Global tables

**Global tables** replicate a table to several Regions. The default mode is multi-Region *eventual*
consistency: every Region accepts writes, replication is asynchronous (typically about a second), and
conflicting writes to the same item are resolved by **last writer wins**. Since June 2025, global tables
also offer **multi-Region strong consistency** (MRSC): exactly three Regions (or two plus an AWS-managed
witness), every write synchronously replicated to at least one other Region before it succeeds, zero
recovery point objective — and, at the time of writing, **no transaction API support** on MRSC tables
and Region choices limited to supported Region groupings.

### Single-table design, briefly

Because DynamoDB has no joins and charges per request, experienced DynamoDB users often store several
entity types in one table, with composite keys designed so that one `Query` returns everything a screen
needs. For example, partition key `CUSTOMER#c_77` with sort keys `PROFILE`, `ORDER#2026-11-02#o_19`,
`ORDER#2026-11-14#o_22` returns a customer and their recent orders in one request. It is efficient and
it is deeply tied to today's access patterns: a new query that does not fit the keys needs a new GSI or
a data migration.

### What DynamoDB gives you, and what it costs

You get a database with no servers to run, single-digit-millisecond latency at practically any scale,
**99.99% availability (99.999% for global tables),** automatic partitioning, point-in-time recovery,
streams, TTL, and IAM integration.

You pay with: queries limited to what your keys allow; no joins or ad-hoc analytics (you export to S3 or
stream to an analytics store); per-request pricing that becomes large at high volume; hot partition
keys that throttle regardless of total capacity (Part 14); a 400 KB item limit; and the deepest lock-in
of the seven — a data access layer written for DynamoDB is a rewrite to move anywhere else.

---

## Part 6 — MongoDB: documents, replica sets, and shards

### The document model

MongoDB stores **documents**: nested objects with fields, arrays, and sub-documents, stored in a binary
JSON format (BSON), up to **16 MB** each. Documents in one **collection** do not need the same fields.
A D3 listing fits naturally:

```json
{
  "_id": "lst_40018822",
  "seller_id": "s_5512",
  "category": "footwear/running",
  "title": "Trailrunner 4 GTX",
  "attributes": { "width": "wide", "drop_mm": 8, "waterproof": true },
  "variants": [
    { "sku": "TR4-W-42-BLK", "size_eu": 42, "colour": "black", "price_usd": 139.00, "stock_ref": "inv_88120" },
    { "sku": "TR4-W-43-BLK", "size_eu": 43, "colour": "black", "price_usd": 139.00, "stock_ref": "inv_88121" }
  ],
  "updated_at": "2026-11-21T09:14:03Z"
}
```

In a relational schema this is four or five tables (listings, attributes as key-value rows or a JSONB
column, variants, images). In MongoDB it is one document, and **a write to one document is atomic** —
changing a variant's price and the `updated_at` field happens together without a transaction. That is
the main practical advantage of the document model: data that is read and written together is stored
together.

### Replica sets

A **replica set** is usually three members: one **primary** that accepts writes and two
**secondaries** that replicate the primary's **oplog** (operation log). Members monitor each other; if
the primary disappears for longer than the election timeout (10 seconds by default), the secondaries
elect a new primary using a Raft-like protocol. Elections typically complete within about 12 seconds,
and drivers retry writes automatically during them (retryable writes are on by default).

Two settings decide what "committed" and "read" mean:

- **Write concern** says how many members must acknowledge a write. Since MongoDB 5.0 the default is
`majority` — the write is on at least two of three members before success is reported. With `w: 1`,
only the primary has it, and a failover can **roll back** acknowledged writes that never reached a
secondary.
- **Read concern** says what a read may return. The default, `local`, returns the latest data on the
member you read from — which may be a write that is later rolled back. `majority` returns only data
acknowledged by a majority. `linearizable` additionally confirms the primary is still primary.

You can also read from secondaries (`readPreference: secondary`), accepting staleness.

### Sharding

A **sharded cluster** spreads a collection across several replica sets (**shards**), using a **shard
key**. Documents are grouped into **chunks** by shard-key range (or hashed shard key), and a background
**balancer** moves chunks between shards to even out data. Queries are routed by **mongos** processes;
a query that includes the shard key goes to one shard, and one that does not is broadcast to all shards
(a "scatter-gather" query).

```mermaid
flowchart TB
    APP["seller tools"] --> MS["mongos routers"]
    MS --> CFG["config servers<br/>replica set: chunk map"]
    MS -->|"shard key seller_id = s_5512"| SH1
    MS --> SH2
    MS --> SH3
    subgraph SH1["shard 1: replica set"]
        P1["primary"] --> S1a["secondary"]
        P1 --> S1b["secondary"]
    end
    subgraph SH2["shard 2: replica set"]
        P2["primary"] --> S2a["secondary"]
        P2 --> S2b["secondary"]
    end
    subgraph SH3["shard 3: replica set"]
        P3["primary"] --> S3a["secondary"]
        P3 --> S3b["secondary"]
    end
```

**The shard key is the most important decision in a sharded MongoDB deployment.** A monotonically
increasing key (a timestamp, or an ObjectId) sends every new insert to the same shard. A low-cardinality
key (country) cannot be split finely. A key that does not appear in common queries makes them all
scatter-gather. Since 5.0, MongoDB can **reshard** a live collection to a new key, which removed the
worst version of this risk, but resharding a large collection is still a heavy, hours-long operation.

### Transactions and their costs

MongoDB has supported multi-document transactions since 4.0 (replica sets) and 4.2 (sharded clusters),
with snapshot isolation. They work, but they are not the design centre: transactions have a default
lifetime limit of 60 seconds, transactions across shards use a two-phase commit with extra latency, and
long transactions put pressure on the storage engine's cache. The idiomatic MongoDB design keeps
transactional boundaries inside one document.

### Beyond the core

The **aggregation pipeline** (stages such as `$match`, `$group`, `$lookup` for joins, `$unwind`) gives
substantial query power without SQL. **Change streams** expose an ordered feed of changes, used by D3 to
update OpenSearch. MongoDB Atlas, the managed service, adds *full-text search, vector search*, and
queryable encryption. MongoDB 8.2 (September 2025) was the first minor release available for
self-managed Community and Enterprise editions as well as Atlas.

### What MongoDB gives you, and what it costs

You get a flexible, nested data model that matches application objects; atomic single-document
writes; built-in automatic failover; horizontal scaling by sharding; strong developer ergonomics; and a
managed service on all three major clouds.

You pay with: shard-key decisions that are expensive to get wrong; joins that are possible but awkward
and slower than in a relational database; multi-document transactions that work but are not free;
schema flexibility that becomes schema drift unless you enforce validation; consistency settings
(`w`, read concern) that must be chosen deliberately; and the Server Side Public License (Part 23).

---

## Part 7 — Cassandra: a leaderless ring built for writes

Cassandra descends from Amazon's 2007 Dynamo paper and Google's Bigtable. It is built to take a very
high rate of writes, across many machines and several data centres, and keep accepting them when
machines fail. Everything about it — the data model, the consistency model, the operational work — is
shaped by that goal.

### The ring and token ownership

Nodes form a **ring**. Each partition key is hashed to a **token**, and each node owns ranges of tokens
(by default, 16 virtual ranges per node in Cassandra 4.0 and later). With a **replication factor** of 3,
each partition is stored on the node that owns its token and the next two distinct nodes, chosen so
that the replicas land in different racks (in AWS, different AZs). **There is no leader.** Any replica
can accept a write for its partition.

### The write path: append, then sort later

A write on each replica:

1. Is appended to the **commit log** on disk (for crash recovery).
2. Is inserted into the **memtable**, an in-memory sorted structure.
3. Is acknowledged.

When a memtable fills, it is flushed to an immutable sorted file, an **SSTable**. Background
**compaction** merges SSTables, discarding overwritten values and expired data. This design is a
**log-structured merge tree** (LSM tree): writes are sequential appends, which is why Cassandra writes
are so cheap. Reads are the expensive side — a read may consult the memtable and several SSTables
(Bloom filters skip files that cannot contain the key) — and that is why Cassandra data modelling is
all about making each query read one partition.

### Tunable consistency

The client sends each request to a **coordinator** node, which forwards it to the replicas and waits for
as many as the **consistency level** demands:

```
RF = 3 in each data centre
ONE           -> wait for 1 replica
QUORUM        -> wait for 2 of 3 (a majority across all data centres)
LOCAL_QUORUM  -> wait for 2 of 3 in the local data centre only
ALL           -> wait for all 3

write LOCAL_QUORUM (2) + read LOCAL_QUORUM (2) = 4 > 3  -> reads see the latest acknowledged write
write ONE (1)          + read ONE (1)          = 2 ≤ 3  -> reads can be stale
```

```mermaid
flowchart LR
    C["client, token-aware driver"] --> CO["coordinator node"]
    CO -->|"write"| R1["replica 1, AZ a"]
    CO -->|"write"| R2["replica 2, AZ b"]
    CO -->|"write"| R3["replica 3, AZ c"]
    R1 -->|"ack"| CO
    R2 -->|"ack"| CO
    CO -->|"2 of 3 acks: LOCAL_QUORUM satisfied"| C
    R3 -.->|"late or down: hinted handoff,<br/>read repair, anti-entropy repair"| CO
```

If a replica is down, the coordinator stores a **hint** and replays it when the replica returns (for up
to 3 hours by default). Replicas that are still out of step are reconciled by **read repair** and by
scheduled **anti-entropy repair**, which compares data between replicas using Merkle trees. Conflicting
writes to the same column are resolved by timestamp: **last write wins**.

### Deletes are writes: tombstones and repair

A delete in Cassandra writes a marker, a **tombstone**, which shadows older data. Tombstones are kept
for `gc_grace_seconds` (10 days by default) so that every replica learns about the delete before the
tombstone is purged. If a replica misses the delete and repair does not run within those 10 days, the
deleted data can **come back** ("zombie data"). This is why **regular repair is mandatory**, not
optional, and why queries that scan many tombstones (for example, a queue built on Cassandra, where rows
are constantly inserted and deleted) become slow.

For D4 this matters in a good way: TTL-expired rows become tombstones that compaction drops, and the
**time-window compaction strategy** groups rows written in the same time window into the same SSTables,
so whole files expire and are deleted at once rather than row by row.

### Query-first data modelling

You do not design Cassandra tables around entities; you design **one table per query**. For D4's
"latest 50 events for a user":

```sql
CREATE TABLE activity_by_user_day (
    user_id    text,
    day        date,
    event_time timestamp,
    event_id   timeuuid,
    event_type text,
    listing_id text,
    PRIMARY KEY ((user_id, day), event_time, event_id)
) WITH CLUSTERING ORDER BY (event_time DESC, event_id DESC)
  AND default_time_to_live = 7776000          -- 90 days
  AND compaction = {'class': 'TimeWindowCompactionStrategy',
                    'compaction_window_unit': 'DAYS', 'compaction_window_size': 1};
```

The partition key is `(user_id, day)`, not just `user_id`, so that a very active account (a bot, or a
power seller's scraping tool producing a million events) cannot create an unbounded partition. The
guidance is to keep partitions well under 100 MB. Reading the latest 50 events queries today's partition
and, if it has fewer than 50 rows, yesterday's.

If the product team later wants "all users who viewed listing `lst_40018822`", that is a new table,
written to in parallel. Cassandra 5.0's **storage-attached indexes** (SAI) make some secondary queries
practical, but the design principle remains: one table per access pattern.

### Lightweight transactions, and what is coming

Cassandra offers **lightweight transactions** (`INSERT ... IF NOT EXISTS`, `UPDATE ... IF stock > 0`)
on a single partition, implemented with Paxos. They are correct but cost several round trips between
replicas, so they are used sparingly. **Cassandra 6.0**, in pre-release in 2026, introduces **Accord**,
a leaderless consensus protocol that brings multi-partition ACID transactions; it is opt-in per table
and requires the new cluster metadata service. Treat it as promising and new.

Cassandra 5.0 (September 2024) added storage-attached indexes, the unified compaction strategy, trie-based
memtables and SSTables, and vector search.

### What Cassandra gives you, and what it costs

You get very high, linearly scalable write throughput; no single point of failure; multi-data-centre
replication built into the core (each data centre has its own replicas and `LOCAL_QUORUM` keeps latency
local); predictable performance for designed queries; and an Apache 2.0 license with several compatible
implementations and services (ScyllaDB, Amazon Keyspaces, DataStax Astra).

You pay with: no joins, no ad-hoc queries, and data duplicated per query; eventual consistency unless
you pay for quorums; last-write-wins conflict resolution; mandatory repair and tombstone management;
JVM tuning; and a steep learning curve for both developers and operators.

---

## Part 8 — CockroachDB: PostgreSQL's interface on a Raft-replicated key-value store

CockroachDB looks like PostgreSQL from the outside: it speaks the PostgreSQL wire protocol, and most
PostgreSQL drivers and ORMs work with it. Inside, it is a distributed system built on the ideas of
Google's Spanner, without Spanner's special clocks.

### Ranges, Raft, and leaseholders

All data — tables and indexes — is stored as one large sorted key-value space, split into **ranges** of
up to 512 MiB by default. Each range is replicated, three times by default, and **each range is its own
Raft group**. One replica of each range holds the **lease**; this **leaseholder** serves reads for the
range and coordinates writes to it. Ranges split when they grow or get busy, and they move between nodes
automatically to balance load.

```mermaid
flowchart TB
    APP["inventory-service<br/>PostgreSQL driver"] --> GW["any node: SQL gateway"]
    GW -->|"key /inventory/SKU-88120/WH-FRA"| RA
    GW -->|"key /inventory/SKU-90011/WH-SIN"| RB
    subgraph RA["range 412: Raft group"]
        LA["leaseholder, node 4"] --> FA1["replica, node 7"]
        LA --> FA2["replica, node 9"]
    end
    subgraph RB["range 977: Raft group"]
        LB["leaseholder, node 2"] --> FB1["replica, node 5"]
        LB --> FB2["replica, node 8"]
    end
```

### Transactions across ranges

A transaction that touches several ranges writes **intents** (provisional values) to each range through
Raft, plus a **transaction record**. CockroachDB's **parallel commits** protocol lets the transaction
commit after one round of consensus in the common case rather than two. Timestamps come from **hybrid
logical clocks** — physical time combined with a logical counter — and every value is stored with its
timestamp (MVCC).

**Serializable is the default isolation level**, and it is genuinely serializable. When transactions
conflict, one of them is forced to **retry**: the client receives error code `40001`
(`serialization_failure`) and must re-run the transaction. Applications written for PostgreSQL's default
Read Committed often have no retry loop and fail under contention on CockroachDB until one is added.
Read Committed is also available, for applications that cannot be changed.

### Clocks without atomic clocks

Without Spanner's TrueTime (Part 9), CockroachDB must allow for clock differences between nodes. It
assumes clocks are within a configured **maximum offset** (hundreds of milliseconds by default). When a
read encounters a value with a timestamp slightly in its future — inside the uncertainty window — it may
have to restart at a later timestamp. A node whose clock drifts beyond the allowed offset shuts itself
down rather than risk inconsistency. Good clock synchronisation (Amazon Time Sync Service, chrony)
keeps restarts rare.

### Multi-region SQL

CockroachDB's distinctive feature is that multi-region placement is declared in SQL:

```sql
ALTER DATABASE inventory SET PRIMARY REGION "us-east-1";
ALTER DATABASE inventory ADD REGION "eu-central-1";
ALTER DATABASE inventory ADD REGION "ap-southeast-1";
ALTER DATABASE inventory SURVIVE REGION FAILURE;

-- each row is homed in the region of its warehouse
ALTER TABLE stock SET LOCALITY REGIONAL BY ROW;
-- small, read-everywhere reference data
ALTER TABLE warehouses SET LOCALITY GLOBAL;
```

- **Survival goals**: `SURVIVE ZONE FAILURE` (the default) keeps a row's voting replicas in its home
region, so writes commit within the region but the data is unavailable if the whole region fails.
`SURVIVE REGION FAILURE` spreads voting replicas across regions, so writes must reach another region
before committing (Part 19 derives the latency).
- **Table localities**: `REGIONAL BY ROW` homes each row in a region (stored in a hidden `crdb_region`
column), so local reads and writes are fast. `GLOBAL` tables give fast, consistent reads everywhere at
the cost of slow writes. `REGIONAL BY TABLE` homes a whole table in one region.
- **Follower reads** (`AS OF SYSTEM TIME follower_read_timestamp()`) read slightly stale data from the
nearest replica without contacting the leaseholder.

### What CockroachDB gives you, and what it costs

You get serializable SQL with horizontal write scaling, automatic rebalancing and repair, survival of
node, zone, or region failures by configuration, multi-region placement and data domiciling in SQL,
online schema changes, changefeeds for CDC, and self-hosting on any cloud or on premises.

You pay with: higher per-transaction latency than single-node PostgreSQL (every write is a consensus
round); retry handling in every application; PostgreSQL compatibility that is broad but not complete
(check extensions, some functions, and features your ORM uses); a proprietary license since November
2024, free only for businesses under $10 million in annual revenue and with telemetry required on the
free tier (Part 23); and a smaller pool of experienced operators than PostgreSQL.

---

## Part 9 — Spanner: global consistency from synchronised clocks

Spanner is Google's globally distributed relational database, offered on Google Cloud. Its
architecture is similar to CockroachDB's — data split into ranges (Spanner calls them **splits**), each
replicated by a **Paxos** consensus group — with one difference that changes what is possible:
**TrueTime**.

### TrueTime and commit wait

Every Google data centre has GPS receivers and atomic clocks. The **TrueTime** API does not return "the
time"; it returns an **interval** guaranteed to contain the true time, typically only a few milliseconds
wide or less. When a read-write transaction commits, the Paxos leader picks a commit timestamp at the
top of the current interval and then **waits until TrueTime guarantees that timestamp is in the past**
before making the commit visible. This **commit wait** is usually a few milliseconds.

The consequence: if transaction A commits before transaction B starts, anywhere in the world, B's
timestamp is guaranteed to be later than A's. Spanner calls this **external consistency**; the formal
name is **strict serializability**. It is the strongest isolation guarantee in this document.

```mermaid
sequenceDiagram
    participant C as inventory-service
    participant L as Paxos leader of the split
    participant F as Paxos followers
    participant TT as TrueTime
    C->>L: commit reserve SKU-88120 at WH-FRA
    L->>TT: now
    TT-->>L: interval, earliest to latest
    L->>L: choose commit timestamp s = latest
    L->>F: Paxos accept, timestamp s
    F-->>L: majority accepted
    L->>TT: is s now certainly in the past
    Note over L: commit wait, typically a few ms
    TT-->>L: yes
    L-->>C: committed at s
```

Because timestamps reflect real-time order, Spanner can serve **lock-free read-only transactions** at a
timestamp from any sufficiently up-to-date replica, and **stale reads** (data as of, say, 15 seconds ago)
from the nearest replica with no coordination at all.

### Instances, configurations, and editions

- Capacity is bought in **processing units**: 1,000 processing units equal one node, and instances can
be as small as 100 processing units. Google's published guidance puts a node's capacity at the order
of thousands of writes per second and more reads, depending on schema and configuration.
- A **regional** configuration keeps replicas in three zones of one region (99.99% availability SLA). A
**multi-region** configuration places read-write replicas in two regions and a witness replica in a
third (99.999% availability SLA); writes commit with a quorum anchored in the **leader region**.
- Since September 2024, Spanner is sold in **editions**: Standard (regional, about $0.90 per node-hour),
Enterprise (about $1.23), and Enterprise Plus (about $1.71 regional, with multi-region configurations
priced higher), plus storage.
- Two SQL dialects are available: **GoogleSQL** and a **PostgreSQL interface** (a subset of PostgreSQL,
chosen per database at creation).
- **Interleaved tables** store child rows physically with their parent row (an order's line items next to
the order), so a parent-and-children transaction usually touches one split.

### What Spanner gives you, and what it costs

You get relational SQL with strict serializability, horizontal scaling of reads and writes, automatic
splitting and rebalancing, 99.999% availability in multi-region configurations, no maintenance windows,
and features such as change streams, graph queries, and vector search.

You pay with: Google Cloud only (a cross-cloud dependency if the rest of your stack is on AWS); commit
latency that includes consensus and commit wait, and cross-region round trips for writers outside the
leader region; per-node pricing with a meaningful minimum for multi-region; a PostgreSQL interface that
is a subset; schema-design rules to learn (avoiding monotonically increasing primary keys, which
concentrate writes on one split); and high lock-in.

---

## Part 10 — One write, seven journeys

Follow one operation through each database: **reserve one unit of** `SKU-88120` **at warehouse** `WH-FRA`**,
but only if stock is above zero.** Stock is currently 3. This is a conditional update — the most common
correctness-critical write in commerce — and how each database executes it explains its latency, its
failure behaviour, and its guarantees. All seven run inside one region with three AZs here; Part 19
covers multiple regions.

### PostgreSQL, with one synchronous replica

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant P as primary, AZ a
    participant R as sync replica, AZ b
    A->>P: UPDATE stock SET qty = qty - 1 WHERE sku = SKU-88120 AND wh = WH-FRA AND qty > 0
    P->>P: lock the row, write a new row version with qty 2
    A->>P: COMMIT
    P->>P: append commit to WAL and fsync
    P->>R: stream WAL
    R-->>P: WAL flushed to disk
    P-->>A: COMMIT ok
    Note over P: data pages written later by checkpoint
```

One machine decides; the replica only confirms it holds the log. The row lock is held from the
`UPDATE` until the commit returns — about 1–2 ms with a cross-AZ synchronous replica.

### Aurora PostgreSQL

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant W as writer instance
    participant S as storage, 6 copies in 3 AZs
    participant RD as reader instances
    A->>W: UPDATE ... WHERE qty > 0, then COMMIT
    W->>W: lock the row, new version in buffer cache
    W->>S: send log records to all 6 copies
    S-->>W: 4 of 6 acknowledged
    W-->>A: COMMIT ok
    W-->>RD: log stream, readers refresh cached pages
```

Same engine and locking as PostgreSQL; the commit waits for a storage quorum instead of a local `fsync`
plus a replica. No data pages are ever written by the writer.

### DynamoDB

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant RR as request router
    participant L as partition leader
    participant F as partition copies in other AZs
    A->>RR: UpdateItem key SKU-88120 and WH-FRA, condition qty > 0, set qty = qty - 1
    RR->>L: route by hash of the partition key
    L->>L: evaluate the condition, apply the update
    L->>F: replicate
    F-->>L: at least one copy durable
    L-->>A: 200 OK, returns qty 2
```

One API call, no transaction, no lock visible to you: the condition and the update are atomic on the
single item. If stock had been 0, the call would fail with `ConditionalCheckFailedException`.

### MongoDB, write concern majority

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant P as primary
    participant S as secondaries
    A->>P: updateOne with filter qty > 0 and inc qty by -1, writeConcern majority
    P->>P: match and update the document atomically, write an oplog entry
    S->>P: pull new oplog entries
    S-->>P: applied, report progress
    P-->>A: acknowledged, modifiedCount 1
```

Like DynamoDB, the filter and the update are atomic on one document. With `w: majority`, the
acknowledgement waits until a second member holds the change, so a failover cannot roll it back.

### Cassandra, using a lightweight transaction

A normal Cassandra write cannot be conditional, so a stock decrement needs a lightweight transaction:

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant C as coordinator
    participant R as 3 replicas
    A->>C: UPDATE stock SET qty = 2 WHERE sku = SKU-88120 AND wh = WH-FRA IF qty = 3
    C->>R: Paxos prepare with a ballot
    R-->>C: promises from a quorum
    C->>R: read current qty
    R-->>C: qty 3
    C->>R: propose qty 2
    R-->>C: accepted by a quorum
    C->>R: commit
    C-->>A: applied true
```

Several round trips between replicas instead of one. Correct, but several times slower than a plain
write, and contended updates fail and must be retried by the client. Notice also that Cassandra's
condition is "IF qty = 3", a compare-and-set, rather than an arithmetic decrement.

### CockroachDB

```mermaid
sequenceDiagram
    autonumber
    participant A as inventory-service
    participant G as gateway node
    participant LH as leaseholder of the range
    participant F as Raft followers
    A->>G: UPDATE stock SET qty = qty - 1 WHERE ... AND qty > 0
    G->>LH: route to the leaseholder for this key
    LH->>LH: evaluate, write an intent at the transaction timestamp
    LH->>F: Raft append
    F-->>LH: a majority has it
    LH-->>G: committed, single-range fast path
    G-->>A: UPDATE 1
```

A transaction that touches one range commits in a single consensus round. One that touches several
ranges writes intents to each and uses parallel commits; one that conflicts gets a retry error.

### Spanner

Spanner's path is the sequence diagram in Part 9: the split's Paxos leader takes locks, replicates to a
majority, waits out the TrueTime uncertainty (commit wait), and then reports success.

### The seven paths side by side

| | What decides the commit | Typical in-region commit latency | Atomic conditional update without a transaction |
|---|---|---|---|
| PostgreSQL | Primary's WAL fsync (+ sync replica) | ~0.5 ms async, ~1–2 ms with sync replica | Yes: `UPDATE ... WHERE qty > 0` |
| Aurora | 4 of 6 storage copies | ~1–3 ms | Yes, same SQL |
| DynamoDB | Partition leader + one copy | Single-digit ms | Yes: `ConditionExpression` |
| MongoDB | Majority of the replica set | ~1–5 ms | Yes: filter in `updateOne` |
| Cassandra | Paxos among replicas (LWT) | Several ms; plain writes ~1 ms | Compare-and-set only, via LWT |
| CockroachDB | Raft majority of the range | ~2–5 ms | Yes, same SQL |
| Spanner | Paxos majority + commit wait | ~5–10 ms regional | Yes, via SQL or mutations |

---

## Part 11 — Consistency and isolation: what each database lets you see

"Consistency" means two different things, and mixing them up causes most arguments about databases:

- **Replica consistency**: if I write and then read, possibly from another copy, do I see my write?
(Strong versus eventual consistency.)
- **Transaction isolation**: if two transactions run at the same time, can they interfere in ways that
would be impossible if they had run one after the other?

### The anomalies, with Riverbend examples

- **Stale read**: a customer adds an item to their cart and the next page, served by a replica one
second behind, shows the cart without it.
- **Lost update**: two transactions each read stock = 1, each decide a unit is available, and each write
stock = 0. Two units have been sold; one existed.
- **Write skew**: a rule spans two rows. Riverbend requires every seller to keep at least one active
payout account. Seller `s_5512` has two. Two support agents each deactivate a different one at the
same moment. Each transaction checks "is there another active account?" — yes — and proceeds. Now
there are none. Neither transaction wrote a row the other wrote, so row locks never collided.

The lost update, run under PostgreSQL's default Read Committed with application-side logic:

```mermaid
sequenceDiagram
    participant T1 as checkout in Frankfurt
    participant DB as database, stock = 1
    participant T2 as checkout in Munich
    T1->>DB: SELECT qty, returns 1
    T2->>DB: SELECT qty, returns 1
    T1->>DB: UPDATE stock SET qty = 0, INSERT reservation r1
    T1->>DB: COMMIT
    T2->>DB: UPDATE stock SET qty = 0, INSERT reservation r2
    Note over T2,DB: T2 waits for T1's row lock, then overwrites, qty was never re-checked
    T2->>DB: COMMIT
    Note over DB: two reservations, one unit, both commits succeeded
```

The fixes, in increasing order of generality:

1. **Make the check part of the write**: `UPDATE stock SET qty = qty - 1 WHERE ... AND qty > 0` and check

   the affected-row count. PostgreSQL re-evaluates the `WHERE` clause on the latest row version after
    waiting for the lock, so the second transaction updates zero rows. DynamoDB condition expressions,
    MongoDB update filters, and Cassandra LWTs are the same idea.
2. **Lock what you read**: `SELECT ... FOR UPDATE`.
3. **Use Serializable isolation**, which detects both lost updates and write skew and aborts one

   transaction. Only this fixes write skew without hand-written locking.

### Isolation levels, defined

| Level | Prevents | Allows |
|---|---|---|
| Read Committed | Reading uncommitted data | Lost updates in read-then-write code, write skew, a query seeing different data on re-read |
| Snapshot isolation (PostgreSQL's Repeatable Read) | The above, plus lost updates on the same row | Write skew |
| Serializable | All of the above | Nothing a serial execution could not produce |
| Strict serializable (external consistency) | Everything serializable prevents, plus real-time ordering across clients | Nothing |

### What each database gives you by default, and at most

| | Default | Strongest available | Replica reads |
|---|---|---|---|
| PostgreSQL | Read Committed | Serializable (SSI) | Async replicas are stale; reading from replicas weakens guarantees (see below) |
| Aurora PostgreSQL | Read Committed | Serializable on the writer | Readers lag by tens of ms; read-your-writes means reading from the writer |
| DynamoDB | Eventually consistent reads; atomic single-item writes | Strongly consistent reads on the table; serializable transactions on up to 100 items | GSIs are always eventually consistent |
| MongoDB | `w: majority`, read concern `local` | Snapshot isolation in transactions; `linearizable` reads on one document; causal consistency in sessions | Secondary reads are stale |
| Cassandra | Whatever consistency level you send; `ONE` in many drivers | `QUORUM`/`LOCAL_QUORUM` for reads after writes; LWT is linearizable per partition | Every read is a replica read |
| CockroachDB | Serializable | Serializable | Follower reads are explicitly stale |
| Spanner | Strict serializable | Strict serializable | Stale reads are explicit, by timestamp |

Two findings worth knowing:

- **Replica reads weaken guarantees even in PostgreSQL.** Jepsen's April 2025 analysis of Amazon RDS for
PostgreSQL found that Multi-AZ *DB clusters* (with readable standbys) do not provide snapshot
isolation across the cluster: two readers on different nodes can observe two independent transactions
in different orders (an anomaly called *long fork*). AWS confirmed the behaviour and noted it is
inherent to how community PostgreSQL makes transactions visible on replicas. A single PostgreSQL node
does not show it. The practical lesson: anything that must reason about several recent transactions
together should read from the primary.
- **MongoDB snapshot transactions allow write skew**, as snapshot isolation does everywhere. The payout
account rule needs either both documents written in the transaction (so a write conflict is detected)
or the rule modelled inside one document.

---

## Part 12 — Transactions, and the hot-row problem every database shares

### How far a transaction can reach

| | Transaction scope | Cost |
|---|---|---|
| PostgreSQL | Any rows, any tables | Cheap: local locks and one WAL flush |
| Aurora | Any rows, any tables | Cheap: same engine, one storage quorum |
| DynamoDB | Up to 100 items, 4 MB, across tables in one Region | Twice the capacity of normal writes; not available on MRSC global tables |
| MongoDB | Any documents; cross-shard via two-phase commit | Extra round trips; 60-second default limit; cache pressure |
| Cassandra 5 | One partition, compare-and-set only (LWT) | Several Paxos round trips |
| CockroachDB | Any rows | One consensus round per range written, plus retries on conflict |
| Spanner | Any rows | Paxos per split written, two-phase commit across splits, commit wait |

### The hot-row problem

D5 includes a requirement that looks easy and is not: during a flash sale, one SKU receives **2,000
reservation attempts per second**. Every attempt updates the same row (or item, or document). No
database can apply concurrent updates to one row in parallel: each update must see the previous one's
result. So updates to one row are **serialised**, and each holds the row for roughly its commit latency.
The ceiling follows directly:

```
maximum updates per second on one row ≈ 1 ÷ (time each update holds the row)
```

Apply it to each database, using the in-region commit latencies from Part 10 (and Part 19 for the
cross-region case):

```
PostgreSQL, async commit         ~0.5 ms   -> ~2,000/s   (CPU and lock overhead start to dominate)
PostgreSQL, sync replica         ~2 ms     -> ~500/s
Aurora                           ~2 ms     -> ~500/s
DynamoDB, one item               hard limit of 1,000 write units/s per partition -> ≤ 1,000/s for an item under 1 KB
MongoDB, w majority              ~2–3 ms   -> ~300–500/s
Cassandra LWT                    ~5–10 ms, plus contention failures -> ~100/s
CockroachDB, zone survival       ~3 ms     -> ~330/s
CockroachDB, region survival     ≥ 90 ms (nearest other region) -> ~11/s
Spanner, multi-region, writer in leader region ~10–15 ms -> ~70–100/s
```

The important line is the region-survival one. **If the stock row must survive the loss of a whole
region, every update to it must wait for a replica in another region to confirm, and no amount of
hardware changes the speed of light.** Eleven updates per second is two orders of magnitude short of
2,000.

The fixes are design changes, and they work in every database:

```mermaid
flowchart TD
    HOT["2,000 updates/s on one SKU row"] --> Q{"Must every update be<br/>globally serialised?"}
    Q -->|"no"| SPLIT["Split the counter into N buckets<br/>each update picks a bucket with stock"]
    Q -->|"no"| ALLOC["Pre-allocate stock to regions<br/>each region decrements its own share,<br/>rebalance periodically"]
    Q -->|"yes"| BATCH["Single writer per SKU<br/>queue requests in memory,<br/>commit them in batches"]
    SPLIT --> S1["region survival: 2,000 ÷ 11 ≈ 182 buckets<br/>zone survival: 2,000 ÷ 330 ≈ 7 buckets"]
    ALLOC --> A1["commits stay local,<br/>rare cross-region rebalancing"]
    BATCH --> B1["one 90 ms commit carries<br/>2,000 × 0.09 = 180 reservations"]
```

1. **Split the counter.** Store the SKU's stock in N rows ("buckets"). Each reservation picks a bucket at

   random among those with stock left. Throughput scales with N. Showing the total means summing N rows.
2. **Allocate stock to regions.** Frankfurt owns 60 units, Singapore 25, Virginia 15. Each region

   decrements its own share locally (fast) and a background process rebalances shares. This is how most
    global commerce systems avoid cross-region commits on the hot path.
3. **Batch through a single writer.** The inventory-service from the messaging document's W5 already

   works this way: it holds each SKU's state in memory, serialises requests per SKU, and commits a batch
    of reservations at once. A 90 ms commit carrying 180 reservations sustains 2,000 per second; each
    customer waits one batch interval.

**The principle:** a database's transaction guarantees tell you what is *correct*; the hot-row ceiling
tells you what is *possible*. Design reviews that check only the first approve designs that fail on the
first flash sale.

---

## Part 13 — Data modelling: schema-first versus access-pattern-first

The seven databases split into two design philosophies, and the split matters more than any feature.

- **Schema-first** (PostgreSQL, Aurora, CockroachDB, Spanner, and MongoDB to a degree): you model the
entities and their relationships, normalise, add indexes, and the query planner works out how to answer
whatever is asked — including questions nobody thought of at design time.
- **Access-pattern-first** (DynamoDB, Cassandra): you list every query the application will run, then
design keys and tables so that each query reads one partition. Questions that were not on the list are
expensive or impossible.

```mermaid
flowchart LR
    subgraph SF["Schema-first"]
        E["entities and relationships"] --> N["normalised tables"]
        N --> I["indexes for known hot queries"]
        I --> AQ["any query, planner decides how"]
    end
    subgraph AP["Access-pattern-first"]
        L["list every query"] --> K["design partition and sort keys"]
        K --> T["one table or index per query,<br/>data duplicated"]
        T --> NQ["new query means a new index,<br/>new table, or backfill"]
    end
```

### Four order queries, seven databases

Take four real questions about D1's orders:

- **Q1**: show order `o_19224` with its line items.
- **Q2**: show customer `c_77`'s 20 most recent orders.
- **Q3**: show seller `s_5512`'s paid orders from the last 30 days.
- **Q4**: finance wants revenue by category by day for last quarter.

| | Q1 order + lines | Q2 customer's recent orders | Q3 seller's paid orders | Q4 revenue by category |
|---|---|---|---|---|
| PostgreSQL / Aurora | Join on primary key | Index on `(customer_id, created_at)` | Index on `(seller_id, status, created_at)` | A SQL query; run it on a replica or analytics copy |
| DynamoDB | One `Query`: partition `ORDER#o_19224` holds order and lines | GSI keyed by customer and date | GSI keyed by seller and date, filter on status (filtered items still cost reads) | Not feasible; export to S3 and query with Athena, or stream to an analytics store |
| MongoDB | One document, lines embedded | Index on `{customer_id, created_at}` | Compound index | Aggregation pipeline; heavy, so run on an analytics node |
| Cassandra | Table `orders_by_id` | Table `orders_by_customer` | Table `orders_by_seller_day` | Spark job over the cluster, or export |
| CockroachDB / Spanner | Join (or interleaved table in Spanner) | Secondary index | Secondary index | SQL; distributed scan is expensive on the serving cluster |

Notice that DynamoDB and Cassandra handle Q1–Q3 extremely well **once designed**, and that the D1 team
would have needed to know Q3 existed before launch. Notice too that Q4 is awkward everywhere except the
single-node relational databases — and even there, it should not run on the primary. **Analytics belongs
in an analytics system**, fed by change data capture (Part 21), whichever database you choose.

### Schema evolution

- **PostgreSQL / Aurora**: `ALTER TABLE ... ADD COLUMN` with a default is instant since PostgreSQL 11, but
some changes (changing a column's type, adding a non-null constraint without care, building an index
without `CONCURRENTLY`) take locks or rewrite the table. Online schema changes need discipline (Part 18).
- **DynamoDB and MongoDB**: no enforced schema (MongoDB supports optional JSON Schema validation). Adding a
field is free; the cost moves into application code, which must handle documents of several shapes
until old ones are rewritten. Without validation, a typo in one service (`priceUsd` versus `price_usd`)
silently creates two fields.
- **Cassandra**: adding a column is cheap; changing a primary key means a new table and a backfill.
- **CockroachDB and Spanner**: schema changes run online, in the background, without blocking reads and
writes — one of their quiet operational advantages.

### When the document model wins, and when it does not

The document model is best when **data that is read together is written together and owned by one
entity**: a listing and its variants, a user profile and its preferences. It is worse when data is
**shared between entities and updated independently**: if a seller's display name were copied into every
one of their 40,000 listing documents, renaming the seller would mean 40,000 writes. The test is simple:
embed what belongs to the parent and changes with it; reference what has its own life.

---

## Part 14 — Scaling reads, writes, and data size

### Scaling reads

| | Mechanism | Limit or caveat |
|---|---|---|
| PostgreSQL | Streaming replicas | Each holds a full copy; asynchronous lag; rebuild copies the whole database |
| Aurora | Up to 15 readers on shared storage | Minutes to add; lag usually tens of ms |
| DynamoDB | Automatic per partition; DAX cache in front | Per-partition limit of 3,000 read units/s |
| MongoDB | Secondary reads; more shards | Secondary reads are stale |
| Cassandra | Add nodes; read at `ONE` or `LOCAL_ONE` | Reads cost more than writes; tombstones slow them |
| CockroachDB | Follower reads; more nodes | Fresh reads go to the leaseholder |
| Spanner | Add nodes; read-only replicas; stale reads | Fresh reads may contact the leader |

### Scaling writes: up versus out

PostgreSQL and Aurora scale writes **up**: a bigger writer instance. Everything else here scales writes
**out**. When does D1 outgrow one writer? Riverbend's order volume grows about 40% a year. Suppose load
tests show that this schema sustains about 40,000 row writes per second on the largest practical writer
before latency degrades (an illustrative figure — measure your own):

```
peak row writes today  = 5,300 per second
growth                 = 1.4× per year
years until the limit  = ln(40,000 ÷ 5,300) ÷ ln(1.4) = ln(7.55) ÷ 0.336 = 2.02 ÷ 0.336 ≈ 6 years
```

Six years is a long time. **Most companies that move to a distributed database for write scaling do so
years before they need to.** The more common real limits on a single writer are connection counts (fixed
by pooling), vacuum on hot tables (fixed by tuning and partitioning), and the size of one database for
backups and upgrades — not raw write throughput.

### Data size

- PostgreSQL: tens of terabytes on one node is workable, but every replica rebuild, restore, and
major-version upgrade handles the whole volume. Table partitioning by date (D1 by month) keeps indexes
small and lets old partitions be detached and archived.
- Aurora: storage grows automatically up to its cluster limit; clones and readers do not copy data.
- DynamoDB, Cassandra, CockroachDB, Spanner: data spreads across partitions; size is a cost question more
than a technical one.
- MongoDB: per-shard size is bounded by the replica set's machines; add shards to grow.

### Hot spots: the scaling problem that capacity cannot fix

Every partitioned database fails the same way: **one key, or one range of keys, receives a share of the
traffic that one partition cannot serve**, no matter how much total capacity the cluster has.

Two common causes:

1. **A single popular key.** During a flash sale, every product page reads item `PROMO#2026-11-28`. In

   DynamoDB, one item lives in one partition, which serves at most 3,000 strongly consistent reads per
    second (6,000 eventually consistent). Riverbend's flash-sale page load is 60,000 reads per second:

    The fix is a cache (DAX, or an application cache) or copying the item to N keys and reading a random
    one. The same problem exists in Cassandra (one partition lives on three replicas), MongoDB (one
    document on one primary), and CockroachDB and Spanner (one row in one range).
2. **Monotonically increasing keys.** If the key is a timestamp or an auto-incrementing number, every new

   write lands at the end of the key space — the same range, the same shard, the same split.

```mermaid
flowchart LR
    subgraph SEQ["Sequential keys: order_id 1001, 1002, 1003..."]
        W1["all new writes"] --> HOTR["last range only:<br/>one hot node"]
        COLD1["ranges 1 to 9: idle"]
    end
    subgraph HASH["Hashed or random keys: UUIDv4, hash-sharded index"]
        W2["new writes"] --> RR1["range 1"]
        W2 --> RR2["range 2"]
        W2 --> RR3["range 3 ..."]
    end
```

The fixes are database-specific: random UUIDs (version 4) or hash-sharded indexes in CockroachDB
(`USING HASH`), UUIDs or bit-reversed sequences in Spanner, hashed shard keys in MongoDB, high-cardinality
partition keys in DynamoDB and Cassandra. In single-node PostgreSQL, sequential keys are actually
*better*, because inserts land on the same few B-tree pages that are already in memory — a small example
of how advice from one model is wrong in another. (PostgreSQL 18 added a built-in `uuidv7()`, which is
time-ordered: good for a single PostgreSQL node, bad for a range-partitioned distributed database.)

### Rebalancing when you add capacity

| | How data moves to new capacity |
|---|---|
| PostgreSQL | Not applicable (one node); Citus has a shard rebalancer |
| Aurora | Not applicable for storage; Limitless rebalances shards |
| DynamoDB | Automatic and invisible |
| MongoDB | Balancer migrates chunks to new shards in the background; resharding for a new key |
| Cassandra | New node streams its token ranges from existing replicas; then `nodetool cleanup` on the others |
| CockroachDB | Automatic: ranges rebalance onto new nodes |
| Spanner | Automatic: splits move as nodes are added |

---

## Part 15 — Performance: latency, throughput, and how to read a benchmark

### Where latency comes from

For a single-row read or write inside one region, latency is mostly: network to the database, the time
to reach agreement between copies (if the operation waits for that), disk flushes, and contention.

| | Point read, typical | Point write, typical | What sets the floor |
|---|---|---|---|
| PostgreSQL | Sub-millisecond from memory | ~0.5–2 ms | WAL fsync; sync replica round trip if configured |
| Aurora | Sub-millisecond from cache | ~1–3 ms | Storage quorum across AZs |
| DynamoDB | Single-digit ms | Single-digit ms | HTTPS request, partition leader, replication |
| MongoDB | ~1 ms | ~1–5 ms with `w: majority` | Majority replication |
| Cassandra | ~1–5 ms at `LOCAL_QUORUM` | ~1 ms | Coordinator hop; reads touch several SSTables |
| CockroachDB | ~1–3 ms from the leaseholder | ~2–5 ms | Raft round trip; SQL layer |
| Spanner | ~2–5 ms | ~5–10 ms | Paxos round trip plus commit wait |

The pattern is PACELC from Part 2: **the more copies a write waits for, and the farther apart they are,
the slower it is.** Single-node PostgreSQL is the fastest at small scale because it waits for the fewest
things. Distributed SQL is the slowest per operation because it waits for the most — and the most
scalable because it can run many such operations in parallel.

### Throughput per unit of hardware

Rough orders of magnitude, from published guidance and operating experience, for simple operations on
current hardware: a large PostgreSQL or Aurora writer handles tens of thousands of simple writes per
second and far more reads; a Cassandra node handles tens of thousands of writes per second; a Spanner
node handles on the order of thousands of writes per second; CockroachDB per-node throughput is
typically lower than single-node PostgreSQL on the same hardware, **because each write involves consensus,
and it makes up for it by adding node**s. DynamoDB has no per-node concept; per-partition limits apply.

### Where tail latency comes from

- **PostgreSQL / Aurora**: lock waits on hot rows, checkpoints (PostgreSQL), vacuum I/O, plan changes
when statistics change (PostgreSQL 19's `pg_plan_advice` gives users a way to pin plan guidance),
connection storms.
- **DynamoDB**: throttling when a partition or a table's capacity is exceeded; very large items; scans.
- **MongoDB**: elections, cache eviction under memory pressure, chunk migrations, scatter-gather queries.
- **Cassandra**: JVM garbage collection, compaction falling behind, tombstone-heavy reads, a slow replica
at `QUORUM` (speculative retry helps).
- **CockroachDB**: transaction contention and retries, range splits and lease transfers, clock-uncertainty
restarts.
- **Spanner**: lock contention (read-write transactions use pessimistic locking), hot splits, cross-region
round trips.

### How benchmarks mislead

1. **Unequal durability.** MongoDB with `w: 1`, Cassandra at `ONE`, and PostgreSQL with

   `synchronous_commit = off` are each much faster than their safe settings. Compare like with like.
2. **Data that fits in memory.** A 50 GB benchmark on a 256 GB machine tests the cache, not the database.

   D4's 52.9 TB will never fit.
3. **Uniform keys.** Real traffic is skewed (a few users, products, and sellers get most of it). Use a

   skewed (Zipfian) key distribution, or the benchmark will never find a hot spot.
4. **The wrong workload.** YCSB measures key-value operations; TPC-C measures multi-table OLTP

   transactions. A key-value benchmark says little about D1, and an OLTP benchmark says little about D4.
5. **Short runs and no failures.** Run for hours, through compaction, vacuum, backups, and a node failure.
6. **Averages.** Report p50, p99, p99.9, and the maximum.

### Riverbend's catalog test (illustrative numbers)

Part of the D3 review was whether the catalog could move from MongoDB to PostgreSQL JSONB on Aurora, to
consolidate. Riverbend replayed a recorded bulk import — 6,000 upserts per second of 4 KB listings, with
indexes on seller, category, and attributes — against both for four hours.

| | Sustained rate | p50 | p99 | Side effects |
|---|---|---|---|---|
| MongoDB Atlas, 3 shards | 6,000/s | 4 ms | 18 ms | Balancer moved 41 chunks; no client impact |
| Aurora PostgreSQL, JSONB with a GIN index on attributes, one large writer | 6,000/s | 7 ms | 85 ms | Write volume about 3× MongoDB's; reader lag spikes to 2 s; autovacuum ran continuously on the listings table |

Both kept up. PostgreSQL did so with less headroom and with effects on everything else sharing the
writer — the GIN index on a large, frequently rewritten JSONB column is expensive to maintain, and every
upsert of a 4 KB document creates a new row version. The result did not prove PostgreSQL unsuitable; it
showed that consolidation would need a dedicated cluster and careful index design to absorb catalog
growth of 60% a year. Part 26 shows how that fed the decision.

---

## Part 16 — Availability: what each database does when hardware fails

### Failover, by design

| | One node fails | Typical interruption | Availability SLA (managed) |
|---|---|---|---|
| PostgreSQL self-run | A replica is promoted by Patroni or similar | ~10–30 s | Your design |
| RDS PostgreSQL Multi-AZ | Standby promoted | ~1–2 min (instance); faster with Multi-AZ DB cluster | 99.95% |
| Aurora PostgreSQL | Reader promoted, shares storage | Typically under a minute; less with RDS Proxy | 99.99% |
| DynamoDB | Partition leader replaced invisibly | None visible | 99.99%; 99.999% for global tables |
| MongoDB | Election | ~10–12 s; retryable writes cover it | Atlas publishes its own SLA |
| Cassandra | Nothing to fail over: other replicas answer | None, if the consistency level is still met | Your design |
| CockroachDB | Leases move to surviving replicas | A few seconds for affected ranges | Your design, or Cloud SLA |
| Spanner | Paxos leader moves | Seconds, mostly invisible | 99.99% regional; 99.999% multi-region |

The design pattern is visible: **single-primary systems fail over; quorum and consensus systems keep
going.** Failover means a gap in writes — seconds to minutes — and connections that must reconnect.
Leaderless (Cassandra) and per-range consensus (CockroachDB, Spanner, DynamoDB internally) systems lose
only the in-flight requests on the failed node.

### One availability zone is lost

```mermaid
flowchart TB
    AZ["AZ c is lost"] --> PG["PostgreSQL, primary in AZ c<br/>failover to replica in AZ a or b:<br/>writes pause for the failover"]
    AZ --> AU["Aurora<br/>4 of 6 storage copies remain: writes OK<br/>writer in AZ c: reader promoted"]
    AZ --> DY["DynamoDB<br/>2 of 3 copies remain: invisible"]
    AZ --> MO["MongoDB, 3 members in 3 AZs<br/>2 of 3 remain: majority, election if needed"]
    AZ --> CA["Cassandra RF 3, one replica per AZ<br/>LOCAL_QUORUM still met"]
    AZ --> CR["CockroachDB RF 3<br/>2 of 3 per range: continues"]
    AZ --> SP["Spanner regional<br/>2 of 3 zones: continues"]
```

The capacity rule from the messaging document applies to every self-run cluster here: losing one of three
AZs removes a third of your nodes, so the rest carry 1.5 times their normal load. **Run steady-state
utilisation at or below about 60%**, or an AZ failure during a peak becomes an outage.

### A network partition

- **PostgreSQL with Patroni**: the old primary, cut off from etcd, demotes itself; a replica on the
majority side is promoted. Without a fencing mechanism, two primaries are possible ("split brain") —
which is why HA tooling exists and home-made failover scripts are dangerous.
- **MongoDB**: a primary that cannot see a majority steps down; writes with `w: 1` accepted just before can
be rolled back.
- **Cassandra**: both sides may keep accepting writes at `ONE`; last-write-wins reconciles afterwards,
possibly discarding one side's updates. At `QUORUM`, the minority side refuses.
- **CockroachDB and Spanner**: the minority side cannot reach consensus and refuses writes for its ranges.
- **DynamoDB and Aurora**: handled inside AWS; you see errors or nothing.

### Planned maintenance

PostgreSQL minor upgrades need a restart (a failover on HA setups); RDS and Aurora apply them in
maintenance windows with a short interruption. DynamoDB and Spanner have no maintenance windows.
MongoDB, Cassandra, and CockroachDB do rolling restarts with no full outage.

---

## Part 17 — Durability, backups, and recovering from your own mistakes

### What a commit means for durability

| | A commit is durable once | Default that can surprise you |
|---|---|---|
| PostgreSQL | WAL is fsynced on the primary (and a sync replica if configured) | Async replication: failover can lose the last few transactions. `synchronous_commit = off` loses up to a few hundred ms on a crash |
| Aurora | 4 of 6 storage copies across 3 AZs | None significant |
| DynamoDB | Leader plus at least one more copy, different AZs | None significant |
| MongoDB | Majority of members, journaled (default since 5.0) | `w: 1` writes can be rolled back after failover |
| Cassandra | Written to the commit log and memtable on `W` replicas | The commit log is fsynced **periodically (every 10 s by default)**, not per write; durability relies on several replicas, as with Kafka |
| CockroachDB | Raft log fsynced on a majority | None significant |
| Spanner | Paxos majority, durable | None |

The Cassandra row deserves attention: like Kafka (described in the messaging document), Cassandra by
default acknowledges a write that is in the commit log's buffer but not yet fsynced, relying on the other
replicas to cover a crash. With replicas in different AZs this is usually safe; with replicas on the same
host or rack, a power event can lose acknowledged writes. `commitlog_sync: batch` (or `group`) changes it
at a throughput cost.

### Backups and point-in-time recovery

The most common cause of data loss is not hardware. It is a migration with a bug, a `DELETE` with a wrong
`WHERE` clause, or a service that writes garbage for an hour. Replication copies the mistake to every
replica instantly. Only backups with **point-in-time recovery** (PITR) undo it.

| | Point-in-time recovery | Restoring a large dataset |
|---|---|---|
| PostgreSQL | WAL archiving with pgBackRest or WAL-G; RDS keeps up to 35 days | Restore base backup, replay WAL: hours for many TB |
| Aurora | Continuous backup, up to 35 days; fast clones for investigation | Restores create a new cluster; clones are quicker for looking at old data |
| DynamoDB | PITR to any second in the last 35 days | Restores to a new table; time grows with size |
| MongoDB | Atlas continuous backup; self-managed needs Ops Manager or filesystem snapshots | Sharded restores must be consistent across shards |
| Cassandra | Per-node snapshots plus incremental backups (tools such as Medusa); no native cluster-wide PITR | Hardest of the seven: restoring each node's files consistently |
| CockroachDB | `BACKUP` and `RESTORE`, incremental, with revision history for PITR | Parallel restore across nodes |
| Spanner | Backups plus PITR within the version retention period (up to 7 days) | Restores to a new database |

**Practise the restore.** A backup that has never been restored is a hypothesis. For D1, Riverbend
restores the latest Aurora snapshot to a scratch cluster every month and runs a set of row-count and
checksum queries against it; the measured restore time is the real recovery time objective, not the one
in the design document.

---

## Part 18 — Day-2 operations: schema changes, upgrades, and maintenance

### Schema changes on a live database

This repository's [`DBMigrations/`](DBMigrations/README.md) collection covers live schema changes in
depth; the short version for this comparison:

- **PostgreSQL / Aurora**: most `ALTER TABLE` statements take an `ACCESS EXCLUSIVE` lock, even if only
briefly. The danger is the **lock queue**: if a long-running query holds a weaker lock, the `ALTER`
waits for it, and every new query on the table queues behind the `ALTER`. A two-second `ALTER` becomes
a two-minute outage. Always set `lock_timeout`, build indexes with `CREATE INDEX CONCURRENTLY`, and use
expand-and-contract migrations (add the new column, backfill in batches, switch reads, drop the old).
- **MongoDB / DynamoDB**: there is no `ALTER`. The work moves into code and backfill jobs, which must
handle mixed document shapes for as long as the backfill runs.
- **Cassandra**: adding columns is cheap; anything touching the primary key is a new table plus a
dual-write and backfill.
- **CockroachDB / Spanner**: schema changes run online as background jobs; large backfills still take
time and resources, but do not block traffic.

### Major-version upgrades

| | How | What to watch |
|---|---|---|
| PostgreSQL | `pg_upgrade` (minutes with hard links) or logical replication to a new-version cluster | Extensions must support the new version; planner changes can alter query plans |
| RDS / Aurora | In-place upgrade, or **Blue/Green deployments** (logical replication to a green cluster, then switchover in about a minute) | Same plan-change risk; test on a clone |
| DynamoDB | None | — |
| MongoDB | One major version at a time, rolling, then raise the feature compatibility version | Driver compatibility; deprecated features |
| Cassandra | Rolling, one node at a time, then `upgradesstables` | Mixed-version clusters must not run streaming operations such as repair |
| CockroachDB | Rolling; the upgrade is "finalised" once all nodes run the new version, after which rollback is impossible | Keep the auto-finalisation off until tested |
| Spanner | None | — |

### Routine maintenance, system by system

- **PostgreSQL / Aurora**: autovacuum tuning and bloat monitoring; index maintenance (PostgreSQL 19's
`REPACK ... CONCURRENTLY` rebuilds tables with less disruption); connection pooling; replication lag;
transaction ID age.
- **DynamoDB**: capacity mode decisions; watching for throttling; **GSI back-pressure** — if a global
secondary index cannot keep up with writes, DynamoDB throttles writes to the *base table*; cost
monitoring.
- **MongoDB**: index builds, oplog size (the oplog must hold more history than your longest secondary
outage or change-stream consumer lag), balancer windows, election monitoring.
- **Cassandra**: **repair** on every node at least once per `gc_grace_seconds` (most teams use Cassandra
Reaper; Cassandra 6.0 adds automated repair inside the database); compaction backlog; tombstone
warnings; JVM heap and garbage collection; disk headroom for compaction.
- **CockroachDB**: hot ranges, contention and retry rates, clock synchronisation, range counts per node,
and annual license renewal.
- **Spanner**: CPU utilisation (Google recommends staying under documented thresholds — roughly 65% for
regional and 45% for multi-region instances — so the instance can absorb a zone or region loss), hot
splits, lock contention.

### Operating load at Riverbend (illustrative)

| | Routine hours per month | Main work | Hiring pool |
|---|---|---|---|
| Aurora PostgreSQL (D1) | ~30 | Query and index tuning, vacuum, migrations, Blue/Green upgrades | Very deep |
| RDS PostgreSQL (D6) | ~12 | Same, smaller | Very deep |
| DynamoDB (D2) | ~6 | Capacity mode, alarms, cost review | Deep |
| MongoDB Atlas (D3) | ~20 | Indexes, shard balance, schema validation, upgrades | Moderate to deep |
| Cassandra self-run (D4 option) | ~160 (one engineer) | Repair, compaction, node replacement, JVM, capacity | Moderate, shrinking |
| CockroachDB self-hosted (D5) | ~60 | Multi-region placement, contention, upgrades, clock sync | Shallow |
| Spanner (D5 option) | ~10 | Schema and key design, CPU thresholds | Shallow outside Google Cloud shops |

---

## Part 19 — Multi-region, disaster recovery, and data residency

### Two different goals

People say "multi-region" and mean one of two things:

1. **Disaster recovery**: if a region fails, recover in another one, accepting some data loss (the

   **recovery point objective**, RPO) and some downtime (the **recovery time objective**, RTO).
2. **Active multi-region**: serve reads *and writes* in several regions at once, with low latency for

   local users, and keep working through a region failure.

The second is much harder, and for writes it runs into physics: **a write that must be strongly
consistent across regions must wait for at least one other region to confirm it.**

### What each database offers

| | Multi-region mechanism | Writes | Typical RPO on region loss |
|---|---|---|---|
| PostgreSQL | Cross-region async replica; manual or tooling-driven promotion | One region | Seconds |
| Aurora | **Global Database**: storage-level replication, usually under 1 s behind; managed switchover and failover; write forwarding from secondaries | One region | Typically about 1 s |
| Aurora DSQL | Multi-Region clusters with a witness Region, strongly consistent | Active-active, **same continent only** | Zero |
| DynamoDB | **Global tables**, eventual (last writer wins) or **MRSC** (exactly 3 Regions, no transaction API) | Active-active | ~1 s (eventual); zero (MRSC) |
| MongoDB | Replica set members across regions (for example 2 + 2 + 1); zone sharding to pin data to regions | Primary's region (per shard) | Zero with `w: majority` across regions, at cross-region latency |
| Cassandra | Multiple data centres, each with its own replicas; `LOCAL_QUORUM` | Active-active, last write wins | Seconds of cross-DC replication |
| CockroachDB | Survival goals and table localities in SQL | Active-active, serializable | Zero with region survival |
| Spanner | Multi-region instance configurations (leader region plus others) | Commits anchored in the leader region | Zero |

### D5 worked through: the latency of each option

Riverbend's three regions are Virginia, Frankfurt, and Singapore. Consider a Frankfurt buyer reserving
Frankfurt stock, and a Singapore buyer reserving Singapore stock.

```
Aurora Global Database (writer in Virginia):
  Frankfurt write ≈ 90 ms round trip + ~2 ms commit   ≈ 92 ms
  Singapore write ≈ 210 ms round trip + ~2 ms commit  ≈ 212 ms
  region loss: about 1 s of acknowledged reservations can be lost; failover takes minutes

DynamoDB global tables, eventual consistency:
  local write ≈ 5 ms everywhere
  BUT conditional writes are checked only in the local region: Frankfurt and Singapore can each
  decrement the last unit of a shared SKU, and last-writer-wins keeps one -> oversell. Unsafe for D5.

DynamoDB MRSC / Aurora DSQL multi-Region:
  strongly consistent, but cannot span Virginia, Frankfurt, and Singapore together
  (MRSC needs three Regions from one supported grouping, DSQL does not support cross-continent clusters;
  MRSC also has no transaction API, which D5's rebalancing needs). Not an option as specified.

CockroachDB, REGIONAL BY ROW, SURVIVE REGION FAILURE:
  a write to a Frankfurt-homed row must reach a replica in another region:
  Frankfurt ≈ 90 ms (nearest is Virginia), Virginia ≈ 90 ms, Singapore ≈ 160 ms (nearest is Frankfurt)

CockroachDB, REGIONAL BY ROW, SURVIVE ZONE FAILURE:
  a write to a Frankfurt-homed row commits within Frankfurt ≈ 3 ms
  region loss: rows homed in the failed region are unavailable until it recovers

Spanner multi-region, leader region in the US:
  writers in the leader region: low tens of ms; Frankfurt and Singapore writers add their round trip
  to the leader region (≈ 90 and 210 ms); and Spanner runs on Google Cloud, not AWS
```

```mermaid
flowchart TD
    Q["Global inventory: what does a reservation cost?"] --> AG["Aurora Global<br/>92 ms Frankfurt, 212 ms Singapore<br/>RPO about 1 s"]
    Q --> DE["DynamoDB global, eventual<br/>5 ms, but can oversell"]
    Q --> CR["CockroachDB region survival<br/>90 to 160 ms, RPO 0"]
    Q --> CZ["CockroachDB zone survival<br/>about 3 ms locally,<br/>region loss freezes that region's rows"]
    Q --> SP["Spanner multi-region<br/>fast in leader region,<br/>90 to 210 ms elsewhere, Google Cloud"]
```

The principal-level observation: **the best global inventory design avoids needing global consensus on
every reservation.** Part 12's allocation design gives each region its own share of stock, decremented
locally, with a low-rate background process moving shares between regions. Reservations then need only
regional consistency, and only the rebalancing needs cross-region transactions. Part 26 shows Riverbend
choosing exactly that, with zone survival, accepting that a region outage freezes that region's share
— bounded by policy to about one day of expected sales — rather than slowing every reservation in every
region by 90–160 ms.

### Data residency

Data residency means certain data — typically personal data of EU residents — must be stored only in
specific locations.

- **CockroachDB**: `REGIONAL BY ROW` with `ALTER DATABASE ... PLACEMENT RESTRICTED` keeps a row's replicas
only in its home region ("data domiciling"). It requires zone survival, which makes the trade-off
explicit: data that may not leave a region cannot survive that region's loss.
- **MongoDB**: zone sharding pins shard-key ranges (for example `region: "eu"`) to shards in EU regions.
- **Cassandra**: a keyspace replicated only to the EU data centre.
- **PostgreSQL, Aurora, DynamoDB**: separate clusters or tables per region, with the application
routing by user.
- **Spanner**: separate regional instances, or geo-partitioning where available.

Inventory counts are not personal data, so D5 has no residency constraint. Riverbend's customer profiles
(not in this document) do, and would use CockroachDB data domiciling or per-region Aurora clusters.

---

## Part 20 — Security and multi-tenancy

| | Authentication | Authorisation | Encryption at rest | Audit |
|---|---|---|---|---|
| PostgreSQL | Passwords (SCRAM), certificates, Kerberos, LDAP; IAM on RDS | Roles, grants, **row-level security** | Disk-level; RDS with KMS | `pgaudit` |
| Aurora | Same, plus IAM authentication | Same | KMS, always available | `pgaudit`, Database Activity Streams |
| DynamoDB | IAM | IAM policies, down to individual items and attributes | Always on, AWS-owned or your KMS key | CloudTrail, including data events |
| MongoDB | SCRAM, x.509, LDAP, OIDC | Roles at database and collection level | Encrypted storage engine; Queryable Encryption for fields | Audit log (Enterprise and Atlas) |
| Cassandra | Password authenticator, plugins | Roles and permissions per keyspace and table | Disk-level; enterprise distributions add more | Audit logging (since 4.0) |
| CockroachDB | Passwords, certificates, SSO | PostgreSQL-style roles and grants; row-level security in recent versions | Encryption at rest; customer-managed keys in Cloud | Audit logging |
| Spanner | Google IAM | IAM plus fine-grained access control roles | Always on; customer-managed keys | Cloud Audit Logs |

### Multi-tenancy patterns

Riverbend's seller tools are multi-tenant: 300,000 sellers share the catalog and orders data, and a bug
must never show one seller another's orders.

- **PostgreSQL / Aurora / CockroachDB: row-level security.** Every row carries `seller_id`; a policy
`USING (seller_id = current_setting('app.seller_id'))` filters every query automatically, so a missing
`WHERE` clause in application code cannot leak data. This is the strongest shared-schema protection of
the seven.
- **DynamoDB: tenant in the partition key plus IAM.** With `SELLER#s_5512` as the partition key, an IAM
policy condition on `dynamodb:LeadingKeys` can restrict a seller-scoped role to its own items, enforced
by AWS rather than by your code.
- **MongoDB**: a `seller_id` field enforced in the data access layer, or a database per large tenant.
- **Cassandra**: tenant in the partition key; keyspace-per-tenant does not scale past a few hundred
tenants, because every table has a per-node memory cost.
- **Spanner**: fine-grained access control roles; tenant ID as the first primary-key column.

---

## Part 21 — Ecosystem, change data capture, and integration

### Change data capture: getting changes out

Almost every Riverbend database feeds something else — search, analytics, caches, other services — so
**change data capture** (CDC), a reliable ordered feed of every change, matters as much as the query
interface.

| | CDC mechanism | Notes |
|---|---|---|
| PostgreSQL / Aurora | Logical decoding (`pgoutput`), consumed by Debezium into Kafka | Mature; a stalled consumer makes WAL accumulate on the primary — monitor replication slots |
| DynamoDB | DynamoDB Streams (24-hour retention), Kinesis Data Streams for DynamoDB; zero-ETL integrations | Native and reliable; ordering is per item |
| MongoDB | Change streams, resumable with a token while the oplog still holds the position | D3 uses this to update OpenSearch |
| Cassandra | Commit-log-based CDC directory per node | The weakest of the seven: per-node, duplicated across replicas, needs deduplication |
| CockroachDB | Changefeeds to Kafka, cloud storage, or webhooks | Built in, with resolved timestamps for ordering |
| Spanner | Change streams, read through Dataflow or connectors | Built in |

```mermaid
flowchart LR
    D1[("Aurora: orders")] -->|"Debezium, logical decoding"| K[("Kafka: riverbend-events")]
    D3[("MongoDB: catalog")] -->|"change streams"| OS["OpenSearch"]
    D3 -->|"change streams via connector"| K
    D2[("DynamoDB: carts")] -->|"DynamoDB Streams"| L["Lambda: abandoned-cart emails"]
    D5[("CockroachDB: inventory")] -->|"changefeed"| K
    K --> LH["lakehouse and analytics"]
```

This is where the two documents meet: the Kafka cluster from the messaging comparison is how Riverbend's
databases share changes without querying each other, and how analytics queries (Q4 in Part 13) stay off
the serving databases. It is the outbox pattern's natural partner.

### Drivers, ORMs, and tools

PostgreSQL has the broadest ecosystem of any database: every language, every ORM, every BI tool, every
migration tool. Aurora inherits all of it. CockroachDB and Spanner's PostgreSQL interface inherit most of
it, with gaps you must test. MongoDB has excellent official drivers and ODMs. DynamoDB has the AWS SDKs
and a smaller set of higher-level libraries. Cassandra has mature drivers, fewer higher-level tools, and
a dedicated query language (CQL).

### Vector search, briefly

Every one of the seven now offers or integrates vector search: pgvector on PostgreSQL and Aurora,
MongoDB Atlas Vector Search, Cassandra 5.0's vector type and index, Spanner's vector functions,
CockroachDB's vector type in recent versions, and DynamoDB through zero-ETL integration with OpenSearch.
For most teams this means vector search alone is not a reason to add a database.

---

## Part 22 — Cost, derived for Riverbend

### The unit each database charges for

- **Request-priced**: DynamoDB (per read and write unit, or per provisioned unit-hour) and Aurora DSQL.
Cost grows in a straight line with traffic.
- **Instance-priced plus storage**: PostgreSQL (RDS or self-run), Aurora (plus I/O on Standard),
MongoDB Atlas, CockroachDB, Cassandra. Cost is mostly fixed until you add capacity.
- **Node-hour priced**: Spanner (processing units), plus storage.
- **Plus, for self-run**: cross-AZ and cross-region transfer, backups, and people.

Prices used here (rounded, illustrative; check current lists): Aurora `db.r7g.4xlarge` about $2.20/hour on
Aurora Standard and about 30% more on I/O-Optimized; RDS PostgreSQL `db.r7g.4xlarge` about $1.90/hour;
Aurora storage $0.10/GB-month (Standard) or $0.225 (I/O-Optimized), Aurora I/O $0.20 per million; RDS
`gp3` $0.115/GB-month; DynamoDB on-demand $0.625 per million write units and $0.125 per million read
units, provisioned $0.00065 per write-unit-hour and $0.00013 per read-unit-hour, storage $0.25/GB-month
(Standard) or $0.10 (Standard-IA, with request prices about 25% higher); EC2 `i3en.6xlarge` (15 TB local
NVMe) $2.712/hour ($1,980/month); cross-AZ transfer $0.02 per GB crossing; an engineer at $20,000 per
month fully loaded; 730 hours (2,628,000 seconds) per month.

### D1: Aurora Standard, Aurora I/O-Optimized, or RDS PostgreSQL

One writer and two readers on `r7g.4xlarge`, 12.6 TB:

```
Aurora Standard
  instances  = 3 × $2.20 × 730               = $4,818
  storage    = 12,600 GB × $0.10              = $1,260   (stored once, shared by all instances)
  I/O        ≈ 9,000 I/Os per second (log writes plus cache-miss reads)
             = 9,000 × 2,628,000 = 23.65 billion × $0.20 per million = $4,730
  total                                       ≈ $10,800   (I/O is 44% of it)

Aurora I/O-Optimized
  instances  = $4,818 × 1.3                   = $6,263
  storage    = 12,600 GB × $0.225             = $2,835
  I/O                                         = $0
  total                                       ≈ $9,100

RDS PostgreSQL, Multi-AZ primary plus two read replicas
  instances  = 4 × $1.90 × 730 (primary, standby, 2 replicas) = $5,548
  storage    = 4 copies × 12,600 GB × $0.115  = $5,796   (every instance has its own copy)
  total                                       ≈ $11,300
```

Two results. **I/O-Optimized saves about $1,700 a month** because I/O is well above a quarter of the
Standard bill. And **at multi-terabyte scale with replicas, Aurora is cheaper than RDS**, because RDS
stores a full copy per instance while Aurora stores one shared volume — the opposite of the common
assumption that Aurora is always the premium option. For a small database (D6), RDS is cheaper.

### D2: DynamoDB on-demand, provisioned, or Aurora

```
DynamoDB on-demand
  writes     = 3,000/s × 3 write units (3 KB) = 9,000 units/s × 2,628,000 = 23.65 billion × $0.625/M = $14,783
  reads      = 15,000/s × 1 read unit (strongly consistent, 3 KB) = 39.42 billion × $0.125/M     = $4,928
  storage    = 40 million × 3.1 KB ≈ 124 GB × $0.25                                           = $31
  total                                                                                       ≈ $19,700

DynamoDB provisioned, sized for flash sales (auto scaling reacts in minutes, too slowly for a
2-minute spike, so capacity must sit near the peak)
  writes     = 36,000 units × $0.00065 × 730 = $17,082
  reads      = 60,000 units × $0.00013 × 730 = $5,694
  total                                       ≈ $22,800  -> more than on-demand
```

When does provisioned win? Compare one write unit used continuously for a month:

```
provisioned:  $0.00065 × 730                    = $0.475 per unit-month, whether used or not
on-demand:    2,628,000 writes × $0.625 / 1,000,000 = $1.643 per unit-month if fully used
break-even utilisation = 0.475 ÷ 1.643 ≈ 29%
```

**Provisioned is cheaper only if average use is above about 29% of what you provision.** D2's average is
25% of its normal peak, and flash sales push the required headroom much higher, so on-demand wins.

(MongoDB Atlas for D3 is estimated from three three-member shards of mid-size dedicated Atlas clusters
plus config servers, about $14,000 a month; Atlas prices by cluster tier, so get a quote.)

An Aurora I/O-Optimized cluster could hold D2 for roughly $4,000–5,000 a month — about a quarter of the
DynamoDB bill. Part 26 explains why Riverbend still chose DynamoDB: it prices **availability during a
flash sale**, not just capacity.

### D4: DynamoDB versus Cassandra at 1× and 10×

```
DynamoDB inputs
  writes            = 34,000/s × 2,628,000 = 89.35 billion per month (each ≤ 1 KB = 1 write unit)
  billable storage  = 264 billion items × (200 B + 100 B overhead) = 79,300 GB
  reads             = 6,000/s × 1.5 units (10 KB, eventually consistent: 3 units ÷ 2) = 9,000 units/s

on-demand, Standard     writes $55,845 + storage $19,825 + reads $2,957  ≈ $78,600
provisioned, Standard   writes 50,000 units avg × $0.00065 × 730 = $23,725
                        + storage $19,825 + reads 13,500 units × $0.00013 × 730 = $1,281  ≈ $44,800
provisioned, Standard-IA writes $29,656 + storage $7,930 + reads $1,601           ≈ $39,200
                        plus 0.1 engineer ($2,000)                               ≈ $41,200

Cassandra, self-run on i3en.6xlarge (15 TB NVMe each)
  data on disk     = 52.9 TB × 3 replicas ÷ 2 (compression) ≈ 79.4 TB
  capacity needed  = 79.4 ÷ 0.6 (headroom for compaction and repair) ≈ 132 TB -> 9 nodes by storage
  nodes            = 12 (for CPU headroom at 91,000 writes/s and AZ-loss capacity) × $1,980 = $23,760
  cross-AZ         ≈ $2,000 (replication of 6.8 MB/s of writes, repair, streaming)
  backups to S3    ≈ $700
  people           = 1 engineer = $20,000
  total                                                                          ≈ $46,500
```

At ten times the volume:

```
DynamoDB provisioned Standard-IA: ≈ 10 × $39,200 + 0.2 engineer ≈ $396,000
DynamoDB provisioned Standard with 1-year reserved capacity on ~70% of writes (about 54% off those):
                                  writes ≈ $147,600 + storage $198,300 + reads $12,800 + people ≈ $363,000
Cassandra:                        120 nodes $237,600 + cross-AZ $20,000 + backups $7,000 + 3 engineers $60,000
                                  ≈ $325,000
```

```mermaid
xychart-beta
    title "D4 monthly cost in thousands of USD, at 1x and 10x volume"
    x-axis ["DynamoDB on-demand 1x", "DynamoDB IA 1x", "Cassandra 1x", "DynamoDB IA 10x", "DynamoDB reserved 10x", "Cassandra 10x"]
    y-axis "thousand USD per month" 0 --> 420
    bar [78.6, 41.2, 46.5, 396, 363, 325]
```

What the numbers say:

- **On-demand is the wrong mode for steady, high-volume traffic** — nearly twice the provisioned cost.
- **Storage dominates DynamoDB's bill for D4**, so the Standard-IA table class (cheaper storage, dearer
requests) is the single biggest saving. The 100-byte per-item overhead adds 50% to billable storage
for 200-byte items; small items are expensive to store in DynamoDB.
- **At 1×, DynamoDB is about 11% cheaper** once Cassandra's engineer is counted. **At 10×, Cassandra is
about 10–18% cheaper**, because its people cost grows more slowly than request and storage charges.
- Neither difference is large enough to decide alone. The decision turns on whether Riverbend wants to
build Cassandra operating skills (Part 26).

### D5: CockroachDB versus Spanner

```
CockroachDB self-hosted, 9 × m6i.2xlarge (3 per region), 500 GB gp3 each
  nodes $2,520 + disks $360 + inter-region transfer ≈ $100 + 0.5 engineer $10,000 ≈ $13,000
  plus an Enterprise license (Riverbend's revenue is above the free tier's $10M limit; priced by quote)

Spanner, multi-region Enterprise Plus, 3 nodes (multi-region node-hours cost several times
the regional Standard price; using about $3.70 per node-hour as an illustrative figure)
  3 × $3.70 × 730 ≈ $8,100 + storage + cross-cloud egress from AWS ≈ $150 + 0.1 engineer $2,000
  ≈ $10,300
```

Comparable. Cost does not decide D5 either; latency topology and cloud do (Part 26).

### What Riverbend's database estate costs

| Workload | Choice | Monthly cost (approximate) | Of which people |
|---|---|---|---|
| D1 orders | Aurora PostgreSQL I/O-Optimized | $9,100 + $6,000 | 0.3 engineer |
| D2 carts | DynamoDB on-demand | $19,700 + $1,000 | 0.05 |
| D3 catalog | MongoDB Atlas, 3 shards | ~$14,000 + $4,000 | 0.2 |
| D4 activity | DynamoDB provisioned, Standard-IA | $39,200 + $2,000 | 0.1 |
| D5 inventory | CockroachDB, 3 regions | $13,000 + license | 0.5 (included) |
| D6 ledger | RDS PostgreSQL Multi-AZ | ~$1,200 + $2,400 | 0.12 |

Notice where the money goes: the two largest lines are DynamoDB, priced per request and per gigabyte,
because D2 and D4 are the two highest-volume workloads. Request pricing is the price of not operating
anything, and at high volume it is substantial.

---

## Part 23 — Licensing, governance, and lock-in

| | License | Governance | Compatible alternatives | Cost of leaving |
|---|---|---|---|---|
| PostgreSQL | PostgreSQL License (permissive) | Community; no owning company | Every cloud's managed PostgreSQL, many vendors | Lowest |
| Aurora | Proprietary service | AWS | PostgreSQL itself | Low: dump or logical replication to PostgreSQL |
| DynamoDB | Proprietary service | AWS | ScyllaDB's DynamoDB-compatible API (partial) | **Highest**: data access layer rewrite |
| MongoDB | Server Side Public License (SSPL), not OSI-approved | MongoDB Inc. | Amazon DocumentDB, Azure Cosmos DB for MongoDB, FerretDB — compatibility partial | Medium-high: compatible APIs differ in detail |
| Cassandra | Apache 2.0 | Apache Software Foundation | ScyllaDB, Amazon Keyspaces, DataStax Astra | Low-medium: CQL-compatible options |
| CockroachDB | CockroachDB Enterprise license since Nov 2024; free under $10M revenue, telemetry required on the free tier | Cockroach Labs | PostgreSQL (for the subset you use) | Medium |
| Spanner | Proprietary service | Google | Partial: its PostgreSQL interface eases moving to PostgreSQL | High |

What the license details mean in practice:

- **SSPL** lets you run MongoDB freely for your own applications; it requires anyone offering MongoDB *as a
service* to release the source of their whole service stack. For most companies using it internally, it
is not a practical restriction. It is the reason cloud providers offer MongoDB-*compatible* services
rather than MongoDB.
- **CockroachDB's 2024 change** retired the free self-hosted Core edition. Companies above $10 million in
annual revenue need a paid license to self-host current versions; smaller ones get the Enterprise
features free but must send telemetry (the requirement is waivable on request, and does not apply to
paid licenses or short-lived clusters). Air-gapped and sensitive deployments have found the telemetry
requirement difficult.
- **Lock-in is mostly in the code, not the license.** A DynamoDB single-table design, a Cassandra
query-per-table model, and MongoDB aggregation pipelines all live in application code; moving off them
is a rewrite whatever the license says. SQL with a PostgreSQL dialect is the most portable interface in
this document, which is a large part of why PostgreSQL-compatible systems (Aurora, AlloyDB, CockroachDB,
Spanner's PostgreSQL interface, Aurora DSQL) have multiplied.

The governance lesson from the messaging document applies again: **look at who funds development and who
can change the license**, not only at today's license file. PostgreSQL and Cassandra are governed by
communities and foundations; the others by single companies.

---

## Part 24 — Where each database is the right answer, and where it is not

```mermaid
mindmap
  root((Database choice))
    PostgreSQL
      Default for relational data
      Unpredictable queries and joins
      Strict invariants and ledgers
      Extensions such as PostGIS and pgvector
    Aurora
      PostgreSQL at multi-terabyte scale on AWS
      Fast failover and cheap replicas
      Spiky load with Serverless v2
    DynamoDB
      Known key-based access at any scale
      Spiky traffic and zero operations
      Serverless and event-driven AWS stacks
    MongoDB
      Nested documents that change together
      Varied shapes per record
      Developer speed with flexible schema
    Cassandra
      Very high write volume
      Multi-datacentre and multi-cloud
      Time series and activity data
    CockroachDB
      Serializable SQL that scales out
      Multi-region SQL on any cloud
      Data domiciling by row
    Spanner
      Global strict serializability
      Five nines on Google Cloud
      Very large relational workloads
```

### PostgreSQL

**Choose it when:** the data is relational; queries are many and not all known in advance; you need
multi-row transactions, constraints, or serializable isolation; volume fits one writer (which, as Part 14
showed, is further than most people think); you want the broadest ecosystem and the most portable
interface.

**Avoid it when:** write volume will exceed a single machine within your planning horizon; you need
active-active writes across regions; the team cannot take on vacuum, pooling, and failover tooling and no
managed option is available.

**The disadvantage you will feel first:** operational detail — autovacuum, connection pooling, replication
lag — and the size of one database during restores and upgrades.

### Aurora PostgreSQL

**Choose it when:** you want PostgreSQL on AWS at terabyte scale, with fast failover, replicas that do not
copy data, instant clones, and less operational work; or spiky load (Serverless v2).

**Avoid it when:** the database is small and cost-sensitive (RDS is cheaper); you need the newest
PostgreSQL version the week it ships; you need multi-region writes (look at Aurora DSQL within a continent,
or at Model 5); you want to avoid AWS-specific infrastructure.

**The disadvantage you will feel first:** understanding I/O pricing, and discovering that the single writer
is still a single writer.

### DynamoDB

**Choose it when:** every access is by a known key; traffic is spiky or very large; you want zero
operational work and very high availability; you build on Lambda, Step Functions, and other AWS services.

**Avoid it when:** you need ad-hoc queries, joins, or analytics on the serving store; access patterns are
still changing; you need multi-region strong consistency across continents; items are tiny and numerous
(storage overhead) or larger than 400 KB; you must stay portable.

**The disadvantage you will feel first:** a new query that the keys do not support, followed by the bill
at high steady volume if you stay on on-demand.

### MongoDB

**Choose it when:** each record is a nested object read and written as a unit; records vary in shape;
developers benefit from storing objects as they are; you need horizontal scaling with richer queries than
key-value stores allow.

**Avoid it when:** data is highly relational with many-to-many relationships updated independently; you
need complex multi-entity transactions as the normal case; you need the strictest isolation; the team will
not maintain schema validation.

**The disadvantage you will feel first:** shard-key consequences, and schema drift between services.

### Cassandra

**Choose it when:** write volume is very high and sustained; data is time-ordered or append-mostly;
queries are known and by key; you run multiple data centres or clouds, or on your own hardware; you can
staff (or buy) Cassandra operations.

**Avoid it when:** you need ad-hoc queries, joins, or transactions; data has frequent deletes or
overwrites of the same rows (tombstones); the team is small; a managed key-value store on your cloud would
do.

**The disadvantage you will feel first:** repair and compaction operations, and duplicating data across one
table per query.

### CockroachDB

**Choose it when:** you need serializable SQL with horizontal write scaling or multi-region active-active
writes; you want region-level survival or per-row data domiciling declared in SQL; you must run on AWS,
on-premises, or several clouds.

**Avoid it when:** a single PostgreSQL writer is enough (it is faster per transaction and simpler);
applications cannot add retry handling; you depend on PostgreSQL features or extensions it lacks; the
license terms or telemetry requirement do not fit.

**The disadvantage you will feel first:** retry errors under contention, and higher per-transaction latency
than you are used to.

### Spanner

**Choose it when:** you are on Google Cloud and need strict serializability, horizontal scale, and very
high availability, possibly globally; you have a large relational workload outgrowing single-writer
systems.

**Avoid it when:** the rest of your platform is on another cloud; a regional PostgreSQL would do; latency
for writers far from the leader region matters; you need full PostgreSQL compatibility.

**The disadvantage you will feel first:** schema and key-design rules for hot spots, and the cost floor of
multi-region configurations.

---

## Part 25 — A decision procedure you can reuse

```mermaid
flowchart TD
    START["New data workload"] --> Q1{"Needs multi-row transactions,<br/>joins, or unpredictable queries?"}
    Q1 -->|"yes"| Q2{"Will writes fit one machine<br/>for at least 3 years?"}
    Q2 -->|"yes"| Q3{"On AWS, and large or needing<br/>fast failover and many replicas?"}
    Q3 -->|"yes"| AUR["Aurora PostgreSQL"]
    Q3 -->|"no"| PG["PostgreSQL: RDS, Cloud SQL, or self-run"]
    Q2 -->|"no"| Q4{"Needs strongly consistent writes<br/>in several regions?"}
    Q4 -->|"yes"| Q5{"Platform on Google Cloud?"}
    Q5 -->|"yes"| SPN["Spanner"]
    Q5 -->|"no"| Q5B{"All regions on one continent,<br/>feature subset acceptable?"}
    Q5B -->|"yes"| DSQL["Aurora DSQL, or CockroachDB"]
    Q5B -->|"no"| CRDB["CockroachDB"]
    Q4 -->|"no"| SHARD["Sharded PostgreSQL: Aurora Limitless or Citus,<br/>or CockroachDB"]
    Q1 -->|"no"| Q6{"Is every access by a known key?"}
    Q6 -->|"yes"| Q7{"Very high sustained writes plus multi-cloud,<br/>own hardware, or Cassandra skills?"}
    Q7 -->|"yes"| CAS["Cassandra, or a compatible service"]
    Q7 -->|"no"| DDB["DynamoDB, on AWS"]
    Q6 -->|"no: nested records,<br/>queries on many fields"| Q8{"Already running PostgreSQL well,<br/>and volume moderate?"}
    Q8 -->|"yes"| JSONB["PostgreSQL with JSONB"]
    Q8 -->|"no"| MDB["MongoDB"]
```

Why each question is there:

1. **Transactions, joins, unpredictable queries?** This is the schema-first versus access-pattern-first

   split from Part 13, and it comes first because it is the hardest to change later. If you are not sure
    the queries are known, assume they are not.
2. **Will writes fit one machine for three years?** Part 14's growth arithmetic. Most workloads pass, and

   passing keeps you on the simplest, fastest, most portable family.
3. **Large, or needing fast failover?** The Aurora versus RDS question, which Part 22 showed is partly a

   cost question that flips with size.
4. **Strongly consistent multi-region writes?** Part 19's physics. Ask twice: often the requirement can be

   redesigned (regional allocation) so that it disappears.
5. **Google Cloud? One continent?** Spanner is excellent and lives on Google Cloud; DSQL and DynamoDB MRSC

   are excellent and stay within one geographic Region set.
6. **Every access by a known key?** The condition for DynamoDB and Cassandra to shine.
7. **Very high writes plus multi-cloud or existing skills?** Part 22's D4 arithmetic: at Riverbend's scale

   the cost difference was small, so the operating model decides.
8. **Already running PostgreSQL well?** The marginal-cost lesson from the messaging document applies to

   databases too.

### The rule for adding a database

The same rule as for messaging systems: **prefer a second-best fit on a database you already run well
over a best fit on a new one — unless the mismatch creates a correctness risk or a scaling wall you will
hit within your planning horizon.** Correctness risks look like: a ledger on a store without multi-row
transactions; global inventory on last-writer-wins replication; analytics queries running against the
transactional primary. Count engines by **skill set**, not by product: Aurora and RDS PostgreSQL are one
skill set; CockroachDB is partly the same one; DynamoDB costs little in skills because it has little to
operate.

---

## Part 26 — Riverbend's decision, workload by workload

### D1 `orders` — Aurora PostgreSQL, I/O-Optimized

- **Why:** relational data, multi-row transactions, and unpredictable queries; writes fit one writer for
about six years at current growth (Part 14); at 12.6 TB with two readers, Aurora is cheaper than RDS
(Part 22) and fails over faster; readers attach without copying data.
- **Configuration:** one writer and two readers on `r7g.4xlarge`; RDS Proxy in front of 400 checkout pods;
`orders` partitioned by month; logical decoding through Debezium to Kafka for analytics and search, so
finance's queries never run on the writer; monthly restore test to a scratch cluster.
- **Rejected:** RDS PostgreSQL (more expensive at this size, slower failover); CockroachDB and Spanner
(higher latency per transaction and retry handling, for write scale D1 does not need yet); DynamoDB and
MongoDB (D1's queries are not known in advance, and orders need multi-row transactions).
- **Revisit when:** peak writes reach about half the measured single-writer limit (in roughly four years),
at which point Aurora Limitless, Citus, or CockroachDB are evaluated.

### D2 `carts and sessions` — DynamoDB on-demand

- **Why:** single-key access, spiky traffic, and above all **availability during flash sales**. An Aurora
cluster would cost about a quarter as much, so the decision needed a number:
  ```
  peak orders          = 354 per second
  average order value  = $68
  checkout value at peak ≈ 354 × $68 ≈ $24,000 per second
  a 45-second failover during peak interrupts ≈ 45 × $24,000 ≈ $1.08 million of checkouts
  extra cost of DynamoDB over Aurora ≈ $15,000 per month ≈ $180,000 per year
  ```

  Many interrupted checkouts would be retried, but one failover at peak puts more revenue at risk than a
  year of the price difference. DynamoDB has no failover gap that clients see.
- **Configuration:** on-demand capacity; table pre-warmed before announced sales; TTL on `expires_at`;
strongly consistent reads for the cart page (read-your-writes) and eventually consistent reads
elsewhere; point-in-time recovery on.
- **Rejected:** Aurora (cheaper, but failover gaps and peak sizing); Cassandra and MongoDB (operational
work with no benefit for single-key access).
- **Revisit when:** never on cost alone; only if Riverbend leaves AWS.

### D3 `catalog` — stays on MongoDB Atlas

- **Why:** the question was consolidation onto PostgreSQL. The catalog test (Part 15) showed PostgreSQL
JSONB could carry the load, but only on a dedicated cluster with careful index design — so the
consolidation would not remove a cluster, only a technology — while the migration would cost an
estimated two engineers for two quarters, with no new capability for the catalog. The document model
fits listings, and change streams already feed OpenSearch.
- **Configuration:** shard key `{ _id: "hashed" }`, because product-page lookups by listing ID (25,000
reads per second) dominate, and seller-tool queries by `seller_id` (far fewer) can afford scatter-gather
across three shards; JSON Schema validation on core fields so services cannot drift; `w: majority`;
variants embedded, seller profile referenced (not copied).
- **Rejected:** PostgreSQL JSONB (viable; migration cost not justified by any gain); DynamoDB (seller tools
filter on arbitrary attributes).
- **Revisit when:** a major catalog rewrite happens for other reasons, at which point consolidation is
nearly free.

### D4 `activity` — DynamoDB, provisioned, Standard-IA table class

- **Why:** key-based access (by user, newest first), eventual consistency acceptable, and at today's volume
DynamoDB is about 11% cheaper than Cassandra once Cassandra's operator is counted (Part 22). Riverbend
has no Cassandra operators and no multi-cloud requirement.
- **Configuration:** partition key `USER#u_19224817#2026-11-28` (user plus day, for the same bounded-partition
reason as the Cassandra design), sort key `event_time#event_id`; TTL of 90 days (expiry costs no write
capacity); eventually consistent queries; provisioned capacity with auto scaling; Standard-IA because
storage dominates the bill.
- **Rejected:** Cassandra (cost-equivalent, much more operational work today); PostgreSQL (52.9 TB of
constantly expiring rows means continuous delete-and-vacuum churn); MongoDB (possible with time-series
collections, but no advantage at this volume).
- **Revisit when:** volume reaches about five times today's, or Riverbend adds a second cloud — the point at
which Part 22's numbers favour Cassandra or a CQL-compatible service.

### D5 `global inventory` — CockroachDB across three regions, zone survival, regional allocation

- **Why:** cross-region transactions are needed (moving stock allocation between regions must be atomic),
the platform is on AWS, and the regions span three continents — which rules out DynamoDB MRSC and Aurora
DSQL multi-Region today. Spanner would meet the consistency requirement but would put a Google Cloud
dependency in the checkout path and make Frankfurt and Singapore writers pay a round trip to the leader
region.
- **Design:** each region owns an allocation of each SKU's stock (`stock_allocation`, `REGIONAL BY ROW`,
homed by warehouse region), so a reservation is a local, single-region commit (about 3 ms). A rebalancing
service moves allocation between regions with cross-region transactions every minute. Hot flash-sale SKUs
get seven allocation buckets per region (Part 12). Reference tables (`warehouses`, `skus`) are `GLOBAL`.
- **The deliberate trade-off:** the database uses `SURVIVE ZONE FAILURE`, not region failure. A full region
outage freezes that region's allocation until recovery — bounded by policy to about one day of expected
sales per SKU — instead of adding 90–160 ms to every reservation in every region.
- **Rejected:** Spanner (Google Cloud dependency, leader-region latency); Aurora Global Database (92–212 ms
writes from outside Virginia, about 1 s RPO); DynamoDB global tables with eventual consistency (oversell
under last-writer-wins); MRSC and DSQL (cannot span the three continents; MRSC has no transactions).
- **Revisit when:** AWS's strongly consistent multi-Region options support cross-continent configurations
with transactions — that would remove a self-hosted database and a license.

### D6 `seller payouts ledger` — RDS PostgreSQL, Multi-AZ

- **Why:** modest volume (139 entries per second), strict invariants, serializable transfers, rich
reporting joins, and seven years of audit. This is exactly what single-node PostgreSQL is best at, and
at 1.75 TB per year RDS is cheaper than Aurora.
- **Configuration:** transfers run at `SERIALIZABLE` with a retry loop; a deferred constraint trigger
checks that each transfer's entries sum to zero; the application role has `INSERT` and `SELECT` but no
`UPDATE` or `DELETE` on entries (append-only by permission, not by convention); monthly partitions;
partitions older than two years exported to S3 as Parquet and queried with Athena for audits.
- **Rejected:** everything else, for the same reason: none of them makes a 139-per-second ledger more
correct, and several make it less so.

### The resulting estate

```mermaid
flowchart LR
    subgraph AWSUS["AWS us-east-1"]
        A1[("Aurora PostgreSQL<br/>D1 orders")]
        R6[("RDS PostgreSQL<br/>D6 ledger")]
        DD2[("DynamoDB<br/>D2 carts")]
        DD4[("DynamoDB<br/>D4 activity")]
        MG[("MongoDB Atlas<br/>D3 catalog")]
        K[("Kafka<br/>change data capture")]
    end
    subgraph CRDB["CockroachDB: us-east-1, eu-central-1, ap-southeast-1"]
        INV[("D5 stock_allocation<br/>REGIONAL BY ROW")]
    end
    A1 -->|"Debezium"| K
    MG -->|"change streams"| K
    INV -->|"changefeed"| K
    K --> LAKE["analytics lakehouse"]
```

Count by skill set: **PostgreSQL** (Aurora, RDS, and much of CockroachDB's interface), **DynamoDB**
(little to operate), **MongoDB** (kept because migrating off it has no payoff yet), and **CockroachDB's
distributed operations** (the one genuinely new skill, justified by a correctness requirement no
existing system meets across three continents). Cassandra and Spanner were evaluated seriously and not
chosen, each with a written condition under which that would change.

---

## Part 27 — Migrating between these databases

Every database migration of a live system follows the same skeleton: **backfill the history, stream the
changes, compare, cut over reads, cut over writes, and keep the way back open.**

```mermaid
sequenceDiagram
    participant APP as application
    participant OLD as old database
    participant CDC as CDC stream
    participant NEW as new database
    participant CMP as comparison job
    Note over OLD,NEW: step 1, start CDC from a recorded position, then backfill a snapshot
    OLD->>CDC: changes from the recorded position
    CDC->>NEW: apply changes, idempotently
    Note over APP: step 2, shadow reads: query both, serve the old, log differences
    APP->>OLD: read
    APP->>NEW: same read
    APP->>CMP: differences
    Note over APP: step 3, move reads to the new database, endpoint by endpoint
    Note over APP: step 4, move writes, then reverse CDC so the old database stays current
    APP->>NEW: writes
    NEW->>OLD: reverse CDC, the rollback path
    Note over OLD: step 5, retire the old database after the rollback window
```

Specific paths:

- **PostgreSQL ↔ Aurora PostgreSQL.** The easiest: create an Aurora read replica of an RDS instance and
promote it, or use logical replication; going back is `pg_dump` or logical replication. Hours, not
months.
- **PostgreSQL → CockroachDB.** Schema conversion (check types, sequences, extensions, stored procedures),
then the skeleton above (Cockroach Labs provides migration tooling). The real work is in the application:
**add retry loops for error** `40001`, replace sequential primary keys with UUIDs, and test every query's
plan.
- **MongoDB → PostgreSQL.** Decide per collection: normalised tables, JSONB columns, or both. Rewrite the
data access layer. Change streams feed the backfill and CDC.
- **Anything → DynamoDB.** Design the keys from the access patterns *first* (Part 13); the data migration
is the easy part. Expect to discover queries nobody listed.
- **Cassandra → DynamoDB or Keyspaces.** Cassandra's query-per-table model maps fairly directly onto
DynamoDB keys; Keyspaces speaks CQL, so it is mostly a data move.
- **DynamoDB → anything.** A rewrite of the data access layer; Streams or an export to S3 feed the backfill.

Two cautions apply everywhere. **Compare data, not row counts** — a checksum per key range catches
truncated values, timezone shifts, and encoding changes that counts miss. And **move writes for one
entity at a time**, never splitting an entity's writes between databases, or ordering and constraints
break.

---

## Part 28 — Anti-patterns that show up in design reviews

1. **Choosing a distributed database for scale you will not have for years.** Part 14: six years of

   headroom on one writer is common, and the distributed system costs latency and complexity from the first day.
2. **Running analytics on the transactional primary.** Q4 belongs in an analytics store fed by CDC.
3. **Read-then-write at Read Committed.** The lost update in Part 11; use conditional writes, `FOR UPDATE`,

   or Serializable.
4. **Assuming replicas give the same guarantees as the primary.** Stale reads, and the long-fork anomaly

   on RDS Multi-AZ clusters (Part 11).
5. **Ignoring the hot-row ceiling.** Correct transactions that cannot run fast enough on one row (Part 12).
6. **Sequential keys in a range-partitioned database**, and random keys in a single-node B-tree — opposite

   advice for opposite models (Part 14).
7. **DynamoDB on-demand for steady high volume**, or provisioned for spiky traffic below 29% utilisation

   (Part 22).
8. **Last-writer-wins replication for counters or inventory.** DynamoDB global tables (eventual) and

   Cassandra both silently discard concurrent updates (Part 19).
9. **MongoDB with** `w: 1` **for important data**, or reading with `local` concern and acting as if it cannot

   be rolled back (Part 6).
10. **Cassandra without scheduled repair**, or Cassandra used as a queue (tombstones) (Part 7).
11. **A shard key chosen for today's queries without checking write distribution** (Part 6).
12. **CockroachDB without client retry loops** (Part 8).
13. **"Schemaless" as "no schema".** The schema moves into every reader's code; enforce validation.
14. **Untested backups.** A restore time nobody has measured is not a recovery time objective (Part 17).
15. **Counting databases by product, not by skill set**, in either direction: refusing Aurora because "we

    already have PostgreSQL", or adding a fourth engine because each team chose its favourite.

---

## Part 29 — Questions a principal engineer should be able to answer

**1. A team proposes CockroachDB because "PostgreSQL does not scale". How do you evaluate it?**
Ask for the measured write rate, its growth, and the single-writer limit for their schema; compute the
years of headroom (Part 14). If headroom is years, the proposal trades a future problem for present
latency, retries, and licensing. If the real need is multi-region writes or region survival, the
proposal may be right — for that reason.

**2. Two buyers buy the last unit. Which default settings allow it, and what are the fixes?**
Read-then-write logic at Read Committed (PostgreSQL, Aurora, CockroachDB at Read Committed), last-writer-wins
replication (DynamoDB global tables, Cassandra), or `w: 1` plus rollback (MongoDB). Fixes: conditional
writes, row locks, Serializable, or strongly consistent replication — and for global stock, regional
allocation.

**3. Why can a single row not be updated 2,000 times per second under region survival, and what do you do?**
Each update holds the row for a cross-region consensus round (≥ 90 ms), so the ceiling is about 11 per
second. Split the counter, allocate regionally, or batch through a single writer (Part 12).

**4. When is Aurora cheaper than RDS PostgreSQL?**
When the database is large and has replicas: RDS stores a full copy per instance, Aurora one shared volume.
At 12.6 TB with two readers, Aurora I/O-Optimized was about $9,100 against RDS's $11,300 (Part 22).

**5. When is DynamoDB provisioned capacity cheaper than on-demand?**
When average use exceeds about 29% of provisioned capacity. Spiky workloads stay on-demand; steady ones
move to provisioned, and to reserved capacity for the baseline.

**6. What does "eventually consistent" cost you in DynamoDB, and where is it unavoidable?**
Base-table reads can be strong at double the price; GSI reads are always eventual; global tables in the
default mode are eventual with last-writer-wins.

**7. What happens to deleted data in Cassandra if repair stops?**
After `gc_grace_seconds`, tombstones are purged; a replica that missed the delete still has the data, and
repair or read repair can bring it back.

**8. How does Spanner achieve external consistency, and what does it cost?**
TrueTime intervals plus commit wait: the leader waits until the commit timestamp is certainly past, so
real-time order matches timestamp order. It costs a few milliseconds per commit and needs Google's clock
infrastructure.

**9. What is the most portable database interface, and why does it matter?**
PostgreSQL's SQL dialect and wire protocol: Aurora, CockroachDB, Spanner's PostgreSQL interface, and Aurora
DSQL all speak it to varying degrees, which keeps exits open. Lock-in lives in application code.

**10. How do you choose a MongoDB shard key?**
High cardinality, even write distribution, and present in the most frequent queries; check that new
inserts do not all land on one shard; accept scatter-gather for the less frequent query pattern (D3 chose
hashed `_id` for this reason).

**11. A design needs multi-region writes. What questions do you ask before choosing a database?**
Which data must be strongly consistent across regions, and how often is it written? Can it be partitioned
by region (allocation, homing)? What RPO and RTO are acceptable? What latency can each write afford? Most
designs need global consensus for far less data than first assumed.

**12. How many databases should a 300-engineer company run?**
As few skill sets as possible while every correctness-critical workload runs on a model that fits it
natively: usually a PostgreSQL family, one managed key-value store, and at most one or two specialised
engines — each with a written reason and a condition under which it would be retired.

---

## Appendix A — The full comparison table

| Dimension | PostgreSQL | Aurora PostgreSQL | DynamoDB | MongoDB | Cassandra | CockroachDB | Spanner |
|---|---|---|---|---|---|---|---|
| **Model** | Relational | Relational | Key-value / document | Document | Wide-row | Relational (distributed) | Relational (distributed) |
| **Replication** | WAL streaming, async or sync | 6-way storage quorum | Leader + copies per partition | Replica set (Raft-like) | Leaderless quorum | Raft per range | Paxos per split |
| **Write scaling** | One primary | One writer (Limitless: sharded) | Automatic partitions | Shards | Add nodes | Add nodes | Add nodes |
| **Transactions** | Full | Full | 100 items, 2× cost | Multi-document, with cost | Single-partition LWT (Accord in 6.0) | Full, with retries | Full |
| **Default isolation** | Read Committed | Read Committed | Item-level atomicity | Snapshot in transactions | Per-request consistency level | Serializable | Strict serializable |
| **Strongest isolation** | Serializable | Serializable | Serializable transactions | Snapshot; linearizable single-document reads | Linearizable per partition (LWT) | Serializable | Strict serializable |
| **Query flexibility** | Full SQL | Full SQL | Key and index queries | Rich queries and aggregation | One table per query | Full SQL | Full SQL |
| **Point read latency** | Sub-ms | Sub-ms | Single-digit ms | ~1 ms | ~1–5 ms | ~1–3 ms | ~2–5 ms |
| **Point write latency** | ~0.5–2 ms | ~1–3 ms | Single-digit ms | ~1–5 ms | ~1 ms | ~2–5 ms | ~5–10 ms |
| **Failover** | Promotion, seconds to minutes | Under a minute | Invisible | ~10–12 s election | None needed | Seconds | Seconds |
| **Multi-region writes** | No | No (DSQL: same continent) | Global tables (LWW or MRSC) | Primary region per shard | Yes, LWW | Yes, serializable | Yes, leader-anchored |
| **Data residency** | Separate clusters | Separate clusters | Separate tables | Zone sharding | Keyspace per DC | Per-row domiciling | Separate instances |
| **CDC** | Logical decoding | Logical decoding, zero-ETL | Streams | Change streams | Per-node CDC (weak) | Changefeeds | Change streams |
| **Ops burden** | Medium | Low-medium | Very low | Medium (low on Atlas) | High | Medium-high | Low |
| **Pricing unit** | Instance + storage | Instance + storage (+ I/O) | Requests + storage | Instance or Atlas tier | Instance | Instance + license | Node-hours + storage |
| **License** | PostgreSQL (permissive) | Proprietary service | Proprietary service | SSPL | Apache 2.0 | Proprietary (free < $10M revenue) | Proprietary service |
| **Cost of leaving** | Lowest | Low | Highest | Medium-high | Low-medium | Medium | High |

---

## Appendix B — Golden starting configurations

These are starting points for the workloads above, each setting explained earlier.

**Aurora PostgreSQL for D1 (cluster parameter group, selected):**

```ini
# Part 3: keep autovacuum ahead of 55 million dead row versions a day
autovacuum_vacuum_scale_factor = 0.02
autovacuum_max_workers = 6
# Part 18: never let a migration queue behind a long query for long
lock_timeout = '3s'
statement_timeout = '30s'               # per role; analytics roles go elsewhere
idle_in_transaction_session_timeout = '60s'
# Part 21: logical decoding for Debezium
rds.logical_replication = 1
```

**DynamoDB table for D4, in Terraform:**

```hcl
resource "aws_dynamodb_table" "activity" {
  name         = "activity"
  billing_mode = "PROVISIONED"          # steady traffic, above the 29% break-even (Part 22)
  table_class  = "STANDARD_INFREQUENT_ACCESS"   # storage dominates the bill
  hash_key     = "pk"                   # USER#<user_id>#<day>
  range_key    = "sk"                   # <event_time>#<event_id>
  read_capacity  = 13500
  write_capacity = 50000

  attribute {
    name = "pk"
    type = "S"
  }
  attribute {
    name = "sk"
    type = "S"
  }
  ttl {
    attribute_name = "expires_at"       # 90 days; expiry consumes no write capacity
    enabled        = true
  }
  point_in_time_recovery {
    enabled = true
  }
}
```

**MongoDB for D3:**

```javascript
sh.shardCollection("catalog.listings", { _id: "hashed" });   // product-page reads dominate (Part 26)

db.runCommand({
  collMod: "listings",
  validator: { $jsonSchema: {
    bsonType: "object",
    required: ["seller_id", "category", "title", "variants", "updated_at"],
    properties: {
      seller_id: { bsonType: "string" },
      variants:  { bsonType: "array", minItems: 1 }
    }
  }},
  validationAction: "error"                                   // schema drift is rejected (Part 13)
});
// application default: writeConcern { w: "majority" }, readConcern "majority" for decisions
```

**Cassandra keyspace (if D4 ever moves):**

```sql
CREATE KEYSPACE activity
  WITH replication = {'class': 'NetworkTopologyStrategy', 'us-east-1': 3}
  AND durable_writes = true;
-- table definition in Part 7; repair every node within gc_grace_seconds (10 days)
-- writes at LOCAL_QUORUM, "recently viewed" reads at LOCAL_ONE
```

**CockroachDB for D5:**

```sql
ALTER DATABASE inventory SET PRIMARY REGION "us-east-1";
ALTER DATABASE inventory ADD REGION "eu-central-1";
ALTER DATABASE inventory ADD REGION "ap-southeast-1";
ALTER DATABASE inventory SURVIVE ZONE FAILURE;          -- deliberate: local commits (Part 26)

CREATE TABLE stock_allocation (
    sku        STRING NOT NULL,
    warehouse  STRING NOT NULL,
    bucket     INT2   NOT NULL DEFAULT 0,               -- hot SKUs get 7 buckets (Part 12)
    qty        INT    NOT NULL CHECK (qty >= 0),
    PRIMARY KEY (sku, warehouse, bucket)
) LOCALITY REGIONAL BY ROW;

ALTER TABLE warehouses SET LOCALITY GLOBAL;
-- application: retry on SQLSTATE 40001 with backoff (Part 8)
```

**Spanner DDL (if a Google Cloud workload needed it), showing interleaving and a non-sequential key:**

```sql
CREATE TABLE Orders (
  OrderId   STRING(36) NOT NULL,          -- UUIDv4, never a sequence (Part 14)
  CustomerId STRING(36) NOT NULL,
  CreatedAt TIMESTAMP NOT NULL OPTIONS (allow_commit_timestamp = true),
) PRIMARY KEY (OrderId);

CREATE TABLE OrderLines (
  OrderId  STRING(36) NOT NULL,
  LineNo   INT64 NOT NULL,
  Sku      STRING(64) NOT NULL,
  Qty      INT64 NOT NULL,
) PRIMARY KEY (OrderId, LineNo),
  INTERLEAVE IN PARENT Orders ON DELETE CASCADE;   -- lines stored with their order
```

---

## What to take away

1. **Seven databases, five models.** Single-primary relational, shared-storage relational, partitioned

   key-value and wide-row, document with shards, and distributed SQL. Most behaviour follows from the
    model.
2. **The real split is schema-first versus access-pattern-first.** If you do not know all the queries,

   you want a database with a query planner.
3. **One writer goes further than most people think.** Do the growth arithmetic before buying horizontal

   write scaling; the common single-writer limits are connections, vacuum, and size, not throughput.
4. **Consistency has two meanings — replica freshness and transaction isolation — and defaults are weak in

   both.** Read Committed allows lost updates in read-then-write code; replica reads weaken guarantees;
    last-writer-wins replication discards concurrent updates.
5. **Correct is not the same as possible.** Every database serialises updates to one row; under region

   survival the ceiling is about eleven per second. Design hot rows away.
6. **Strongly consistent multi-region writes cost a round trip to another region**, every time. The best

   global designs partition data by region so most writes stay local.
7. **Single-primary systems fail over; quorum and consensus systems keep going.** Price a failover gap in

   revenue, as D2 did, before deciding it does not matter.
8. **Replication copies your mistakes.** Only tested point-in-time restores undo them.
9. **Request pricing is the price of not operating anything**, and it is substantial at high volume. Know

   the break-evens: provisioned beats on-demand above about 29% utilisation; Aurora beats RDS at large
    size with replicas.
10. **At Riverbend's scale, DynamoDB and Cassandra cost within about 20% of each other**; the operating

    model decides, not the bill.
11. **Lock-in lives in application code.** PostgreSQL's interface is the most portable thing in this

    document; DynamoDB's data access patterns are the least.
12. **The principal decision is how many skill sets, not how many products.** Prefer a second-best fit on

    a database you already run well, unless the mismatch is a correctness risk or a near-term scaling wall
      — and write down the reason, and the exit condition, for every database you keep.

