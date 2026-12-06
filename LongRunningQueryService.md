# Designing a Service for Long-Running Queries

**The question this answers.** *Design a service that accepts long-running queries without keeping a
client request open for the entire execution. Explain submission, execution, progress and status,
result retrieval, and failure recovery.* It is asked as a 45-minute onsite system design question,
and it is deceptively ordinary: everybody has written an API that returns a job ID, so everybody
thinks they already know the answer. The parts that separate a good answer from an average one are
not the job ID. They are what happens when a worker dies halfway, what happens when it comes back
from the dead after someone else has already redone its work, and how a 12 GB result reaches a
client whose laptop lid closed twenty minutes ago.

**What this document is.** A complete design, built up from a naive version that breaks, with every
number derived in visible steps rather than asserted. It uses one running system throughout —
**Kestrel**, the internal analytics query service at a fictional retailer called Fernhill — so that
every figure is about a specific workload and not about an imaginary one.

---

## How to read this document

The method is the same one used in the other long documents in this repository. Build the naive
thing first. Run it in your head until it breaks. Only then introduce the mechanism that fixes it,
and only after you have felt why it is needed.

There are three ideas that everything else hangs from, and they appear early:

1. **Acceptance and completion are different events**, and a durable identifier is what lets them be
   separated in time. Part 3.
2. **A lease is a promise about time, not about liveness.** When a lease expires you have learned
   something about the clock, not about the worker. Part 7 builds this and Part 8 shows what it
   costs you to forget it.
3. **Retryability is a property of the query, not of the failure.** A timeout does not tell you
   whether it is safe to run the query again. Part 9.

If you are experienced, do not skip Parts 2 and 3. They look elementary. Parts 8, 9 and 13 — the
parts that actually decide interviews — are built directly on them.

Every term is defined the first time it is used. Every number comes from Fernhill's workload in
Part 1 and is re-derived wherever it is used, so you never have to page back.

---

## Index

- [Part 0 — What "long-running" actually means, and why the number matters](#part-0--what-long-running-actually-means-and-why-the-number-matters)
- [Part 1 — The running system: Kestrel at Fernhill](#part-1--the-running-system-kestrel-at-fernhill)
- [Part 2 — The naive synchronous service, and the four things that kill it](#part-2--the-naive-synchronous-service-and-the-four-things-that-kill-it)
- [Part 3 — The central idea: separate acceptance from completion](#part-3--the-central-idea-separate-acceptance-from-completion)
- [Part 4 — The query record: the state machine and the fields that make it work](#part-4--the-query-record-the-state-machine-and-the-fields-that-make-it-work)
- [Part 5 — Submission: idempotency, admission control, and the fast path](#part-5--submission-idempotency-admission-control-and-the-fast-path)
- [Part 6 — Dispatch: how a worker gets work, and why you may not need a queue](#part-6--dispatch-how-a-worker-gets-work-and-why-you-may-not-need-a-queue)
- [Part 7 — Leases: how the system notices that a worker died](#part-7--leases-how-the-system-notices-that-a-worker-died)
- [Part 8 — The zombie worker: fencing tokens and conditional writes](#part-8--the-zombie-worker-fencing-tokens-and-conditional-writes)
- [Part 9 — Retries: which queries may be run twice at all](#part-9--retries-which-queries-may-be-run-twice-at-all)
- [Part 10 — Status and progress: polling, long-polling, and streams](#part-10--status-and-progress-polling-long-polling-and-streams)
- [Part 11 — Cancellation: a request, not a command](#part-11--cancellation-a-request-not-a-command)
- [Part 12 — Results: where they live and how they are delivered](#part-12--results-where-they-live-and-how-they-are-delivered)
- [Part 13 — Very large results to a client that keeps disconnecting](#part-13--very-large-results-to-a-client-that-keeps-disconnecting)
- [Part 14 — Resource limits and fairness between tenants](#part-14--resource-limits-and-fairness-between-tenants)
- [Part 15 — Failure recovery, end to end: nine failures and what happens](#part-15--failure-recovery-end-to-end-nine-failures-and-what-happens)
- [Part 16 — Retention, deletion, and who is allowed to read a result](#part-16--retention-deletion-and-who-is-allowed-to-read-a-result)
- [Part 17 — Observability: the five signals that tell you this system is sick](#part-17--observability-the-five-signals-that-tell-you-this-system-is-sick)
- [Part 18 — Capacity and cost, derived](#part-18--capacity-and-cost-derived)
- [Part 19 — When not to build this](#part-19--when-not-to-build-this)
- [Part 20 — Anti-patterns that show up in design reviews](#part-20--anti-patterns-that-show-up-in-design-reviews)
- [Part 21 — How to answer this in a 45-minute interview](#part-21--how-to-answer-this-in-a-45-minute-interview)
- [What to take away](#what-to-take-away)

---

## Part 0 — What "long-running" actually means, and why the number matters

"Long-running" is not a property of the query. It is a relationship between how long the query takes
and how long something else in the path is willing to wait. That something else is usually not your
service, which is exactly why this problem surprises people.

Here is the chain a browser request passes through at Fernhill, with the time limit each hop
enforces before it gives up and closes the connection:

| Hop | Default limit before it gives up |
| --- | --- |
| Browser `fetch()` with no explicit timeout | no limit, but the tab can be closed or suspended |
| Corporate forward proxy | 120 s idle |
| AWS Application Load Balancer | 60 s idle |
| Envoy sidecar route timeout | 15 s |
| The coordinator's own HTTP server write timeout | 30 s |

A query is "long-running" the moment it can exceed the smallest number in that chain. At Fernhill
the smallest number is 15 seconds, so **anything that can take more than 15 seconds is long-running
whether you wanted it to be or not**. You do not get to opt out by raising the timeouts, because
there is always one more hop you do not control — a VPN client, a hotel wifi gateway, a mobile
network that drops idle TCP connections after 90 seconds.

This is worth stating plainly at the start of an interview, because it reframes the problem. You are
not building an asynchronous API because asynchronous is more elegant. You are building one because
**the request/response lifetime is owned by infrastructure you do not control, and your query's
lifetime is not.** Once those two lifetimes are decoupled, everything else in this document follows.

There is a second, less obvious reason, and it is the one that actually causes outages. A held
connection is a held *server resource*. Part 2 works out exactly how much.

---

## Part 1 — The running system: Kestrel at Fernhill

Fernhill is an online grocery retailer. **Kestrel** is its internal analytics query service: an HTTP
API that accepts a SQL query against Fernhill's warehouse, runs it, and returns the result. Its
users are internal — 140 teams, through three clients:

- **Lantern**, the internal dashboard web app. A human presses a button and waits, watching a
  spinner. This client cares about latency and about seeing progress.
- **Scheduled Reports**, a service that submits roughly 900 queries a night between 02:00 and 04:00
  and emails the results. No human is waiting. This client cares about never losing a result.
- **The `kestrel` CLI**, used from laptops and notebooks. It is the client most likely to be
  interrupted mid-download, because laptops sleep.

### 1.1 The workload, in numbers

Everything in this document is derived from these seven figures. They are measured over a
representative weekday.

**Volume.** Kestrel accepts **48,000 queries per day**.

**Time of day.** 80% of that volume lands in the nine-hour window 09:00–18:00:

```
38,400 queries ÷ 32,400 seconds = 1.19 queries per second, averaged across the window
```

The busiest single minute ever recorded was **282 submissions in 60 seconds**, which is:

```
282 ÷ 60 = 4.7 queries per second at peak
```

That burst is not random. It happens at 09:02 on Monday, when the weekly planning dashboard loads
for several hundred people at once.

**Duration.** The distribution is extremely skewed, which is the defining feature of this workload:

| Percentile | Duration |
| --- | --- |
| p50 | 1.8 s |
| p90 | 22 s |
| p99 | 310 s |
| max observed | 41 minutes (2,460 s) |

The mean matters for capacity, and it is not the p50. Deriving it from four buckets:

```
24,000 queries (50%) averaging   1.2 s  =    28,800 s
19,200 queries (40%) averaging     9 s  =   172,800 s
 4,320 queries  (9%) averaging    95 s  =   410,400 s
   480 queries  (1%) averaging   640 s  =   307,200 s
                                         -----------
                            total          919,200 s
919,200 s ÷ 48,000 queries = 19.15 s, call it 19 s mean
```

Two things fall out of that arithmetic immediately, and both shape the design:

- **Half of all queries finish in under two seconds.** A design that forces every query through a
  queue, a worker pickup, a status poll and a result fetch has made the common case four round trips
  slower for no benefit. Part 5 fixes this with a fast path.
- **919,200 seconds is 255 hours of query execution per day**, crammed into a day that has 24 hours.
  So you need somewhere between 11 and 90 queries running at once depending on the moment, which
  Part 18 works out exactly.

**Result size.** Also skewed:

| Percentile | Result size |
| --- | --- |
| p50 | 14 KB |
| p90 | 2.1 MB |
| p99 | 380 MB |
| max observed | 12 GB |

**Tenancy.** 140 teams. The busiest single team, Supply Planning, submits 31% of all queries —
nearly 15,000 a day — mostly as large backfills. Part 14 is about what that team does to everyone
else if you let it.

**Safety of re-execution.** This is the question the interviewer wants you to ask, and the answer at
Fernhill is mixed, which is the interesting case:

- 97% of queries are plain `SELECT` statements. Running one twice produces the same answer and
  costs only money.
- 3% are `CREATE TABLE AS SELECT` or `INSERT INTO ... SELECT` statements that write a table into the
  warehouse. Running one of those twice can duplicate rows.

That 3% is 1,440 queries a day. It is small enough to be tempting to ignore and large enough that
ignoring it will corrupt a table within a week. Part 9 is about exactly this.

### 1.2 What the service promises

Write the promises down before designing, because every mechanism later exists to keep one of them:

1. **Accepted means durable.** If Kestrel returns a query ID, that query will eventually reach a
   terminal state, even if every process in the system restarts.
2. **A terminal state is final.** Once a query is `SUCCEEDED`, `FAILED` or `CANCELLED`, it never
   changes again.
3. **At most one result is ever delivered**, even if the query body ran more than once.
4. **A result is readable for 7 days** by anyone the submitter's tenant permits, and by nobody else.
5. **A cancel request means the result will not be delivered.** It does *not* promise that the CPU
   stops immediately. Part 11 explains why that is the only promise you can honestly make.

Promise 3 is the one people forget, and it is the entire content of Part 8.

---

## Part 2 — The naive synchronous service, and the four things that kill it

Start with the version everybody writes first, because its failures are what motivate every later
piece.

```go
func (s *Server) RunQuery(w http.ResponseWriter, r *http.Request) {
    var req QueryRequest
    json.NewDecoder(r.Body).Decode(&req)

    rows, err := s.warehouse.Query(r.Context(), req.SQL)   // blocks until done
    if err != nil {
        http.Error(w, err.Error(), 500)
        return
    }
    json.NewEncoder(w).Encode(rows)                        // writes the whole result
}
```

This is correct. For Fernhill's p50 query it returns 14 KB in 1.8 seconds and everyone is happy. It
fails in four separate ways, and they are worth separating because each one points at a different
part of the solution.

### 2.1 It is killed by a timeout nobody told you about

From Part 0, the Envoy sidecar gives up after 15 seconds. Fernhill's p90 duration is 22 seconds.

```
p90 = 22 s  >  Envoy route timeout = 15 s
```

So **at least 10% of queries fail**, and they fail in the most confusing possible way: the client
sees a 504, the warehouse keeps executing the query to completion, and the result is computed, paid
for, and thrown away. The user presses the button again. Now two copies are running.

That last sentence is the whole problem in miniature. The failure is not that the request timed out.
The failure is that **the client's view and the server's view of the query diverged**, and nothing
in the system can reconcile them, because there is no name for the thing they disagree about.

### 2.2 It holds a server resource for the duration

Each in-flight query holds one goroutine, one TCP connection, one slot in the connection pool to
the warehouse, and — because `json.NewEncoder` is serialising a result the code has already loaded
— a chunk of heap proportional to the result size.

Work out what the p99 case costs. A 380 MB result, materialised in Go as a slice of row structs
before encoding, typically occupies 2–3× its wire size in memory because of per-row and per-string
overhead. Take 2.5×:

```
380 MB × 2.5 = 950 MB of heap, for one request
```

The coordinator pods at Fernhill have a 2 GB memory limit. So **two concurrent p99 queries on one
pod is an OOMKill**. There are 480 p99-sized queries a day. Across four pods, the chance that two
land on the same pod at the same time is not small; it happened three times in Kestrel's first
month.

This matters because it is the failure people do not anticipate. Everyone sees the timeout. Almost
nobody sees that the synchronous design made the coordinator's memory a function of the *result
size of the warehouse*, which is a number the coordinator has no control over.

### 2.3 Deploying restarts it

Fernhill deploys Kestrel about twice a week. A rolling restart drains each pod and then kills
whatever is still running.

What fraction of queries get caught? If restarts happen every 84 hours, the probability that a query
of duration *D* is in flight when one starts is roughly *D* divided by the interval:

```
84 hours = 302,400 seconds

a 1.8 s query:    1.8 ÷ 302,400 = 0.0006%   — about 1 query a year
a 2,460 s query:  2,460 ÷ 302,400 = 0.81%   — about 1 in every 123 long queries
```

Fernhill runs 480 long queries a day, so:

```
480 × 0.81% = 3.9 long queries killed per day by deploys alone
```

Four a day, every day, with no bug anywhere. The synchronous design has made **your deploy cadence
a reliability limit on your longest queries**, and the only levers it gives you are "deploy less" or
"run shorter queries", neither of which is acceptable.

### 2.4 There is nothing to ask about

The client cannot ask "is it still running?", cannot cancel, cannot see progress, and cannot come
back tomorrow for the answer. Every one of those capabilities requires the same missing thing: a
durable name for the query that outlives the connection.

### 2.5 What the four failures have in common

Read them together and a single cause appears. In the synchronous design, **the query exists only as
a stack frame on one process.** When that process's connection dies, or that process restarts, or
that process runs out of memory, the query ceases to exist. Nobody can ask about it because there is
nothing to ask about.

The fix is not "make it asynchronous". The fix is one level deeper: **give the query an identity and
a durable record, and the asynchrony falls out for free.** That is Part 3.

---

## Part 3 — The central idea: separate acceptance from completion

A synchronous API fuses two events that have no reason to be fused:

- **Acceptance** — "I have your query, it is written down, it will be run." This takes about 4
  milliseconds: parse, validate, insert one row.
- **Completion** — "here is the answer." This takes 1.8 seconds or 41 minutes.

Fusing them means the slow one governs. Separating them means **the client's request lifetime is
bounded by acceptance, which you control, instead of by completion, which you do not.**

The mechanism that separates them is a durable identifier. The client gets back a name:

```
POST /v1/queries
    { "sql": "SELECT ...", "idempotency_key": "d3f1c0a2-..." }

202 Accepted
    { "query_id": "q_01JF8K2M7QX", "state": "QUEUED", "poll_after_ms": 500 }
```

That 14-character string is doing a surprising amount of work. It is:

- **a name for the client**, so it can ask about the query later from a different process, a
  different laptop, or a different day;
- **a name for the system**, so the coordinator, the worker, the result store and the audit log are
  all talking about the same thing;
- **a deduplication anchor**, so that a client retrying submission gets the same query rather than a
  second one;
- **an authorisation subject**, so "may this caller read this result" is a question with an answer;
- **a key for the result in object storage**, so the result can be found by a process that was not
  running when the query was submitted.

### 3.1 The shape that falls out

```mermaid
flowchart LR
    C["Client<br/>(Lantern, CLI,<br/>Scheduled Reports)"]
    API["Coordinator API<br/>stateless, 4 pods"]
    DB[("Query Store<br/>Postgres<br/>one row per query")]
    W["Worker pool<br/>22 pods, 6 slots each"]
    WH[("Warehouse<br/>query engine")]
    OS[("Result Store<br/>S3<br/>parts + manifest")]

    C -->|"1 submit"| API
    API -->|"2 insert row, state=QUEUED"| DB
    API -->|"3 return query_id"| C
    W -->|"4 claim a QUEUED row,<br/>take a lease"| DB
    W -->|"5 execute"| WH
    W -->|"6 stream result parts"| OS
    W -->|"7 mark SUCCEEDED,<br/>record manifest"| DB
    C -->|"8 poll status"| API
    API -->|"9 read row"| DB
    C -->|"10 fetch result<br/>presigned, direct"| OS
```

Three properties of that picture are worth saying out loud, because they are the design:

1. **The coordinator is stateless.** It holds nothing about an in-flight query. Any pod can answer
   any status request. You can restart all four during a 41-minute query and nothing notices.
2. **The query store is the single source of truth.** Not the worker's memory, not a queue's
   contents. If the row says `RUNNING`, the query is running, regardless of what any process
   believes.
3. **Result bytes never pass through the coordinator** (arrow 10 goes client-to-S3 directly). This
   is what stops Part 2.2's OOM from being inherited by the new design. Part 12 makes this precise.

### 3.2 What this costs you

Be honest about the price, because an interviewer will probe it:

- **Four round trips instead of one** for a query that would have finished in 1.8 seconds. Part 5's
  fast path recovers most of that.
- **A second storage system** (object storage) and its lifecycle, access control and cost.
- **A state machine that can be wrong.** A synchronous service cannot be in an inconsistent state,
  because it has no state. An asynchronous one can have a row that says `RUNNING` with no worker
  behind it. Parts 7 and 8 are entirely about that failure mode, and it is new — you did not have it
  before.

That last point is the honest summary of this whole design. You are trading a problem you cannot
solve (connections do not live for 41 minutes) for a problem you can solve but must solve carefully
(distributed state can go stale).

---

## Part 4 — The query record: the state machine and the fields that make it work

The query row is the whole system in one table. Get it right and the rest of the design is
bookkeeping. Get it wrong and you will discover it during an incident.

### 4.1 The states

```mermaid
stateDiagram-v2
    [*] --> QUEUED : submitted and written durably
    QUEUED --> RUNNING : a worker claims it and takes a lease
    QUEUED --> CANCELLED : cancelled before anyone started
    RUNNING --> SUCCEEDED : result written, manifest recorded
    RUNNING --> FAILED : engine error or attempts exhausted
    RUNNING --> CANCELLED : cancel observed by the worker
    RUNNING --> QUEUED : lease expired, attempts remain
    SUCCEEDED --> [*]
    FAILED --> [*]
    CANCELLED --> [*]
```

Five states. The one that carries all the subtlety is the arrow from `RUNNING` back to `QUEUED`,
because that is the only arrow in the diagram that the *client* never causes and the *worker* never
causes. It is caused by a clock. Parts 7 and 8 are about that arrow.

Two rules about this machine, both of which should be enforced in SQL and not only in application
code:

**Terminal states are absorbing.** `SUCCEEDED`, `FAILED` and `CANCELLED` have no outgoing arrows. A
late worker arriving with a result for a query that is already `CANCELLED` does not get to change
it. Enforce with a `CHECK` constraint or a trigger, not with an `if` statement in one of three
services.

**Every transition is conditional on the state it is leaving.** Never `UPDATE queries SET state =
'SUCCEEDED' WHERE id = $1`. Always `... WHERE id = $1 AND state = 'RUNNING' AND attempt = $2`, and
always look at the number of rows affected. Zero rows affected is not an error to be logged and
ignored — it is information, and Part 8 is about reading it correctly.

### 4.2 The schema

```sql
CREATE TABLE queries (
    -- identity
    query_id         TEXT PRIMARY KEY,            -- q_01JF8K2M7QX, sortable by time
    tenant_id        TEXT NOT NULL,
    submitted_by     TEXT NOT NULL,               -- the human or service principal
    idempotency_key  TEXT NOT NULL,

    -- the request itself
    sql_text         TEXT NOT NULL,
    sql_fingerprint  TEXT NOT NULL,               -- sha256 of normalised SQL
    has_side_effects BOOLEAN NOT NULL,            -- CREATE TABLE AS / INSERT INTO: see Part 9
    max_runtime_s    INT  NOT NULL DEFAULT 1800,
    priority         SMALLINT NOT NULL DEFAULT 5,

    -- state machine
    state            TEXT NOT NULL,               -- QUEUED|RUNNING|SUCCEEDED|FAILED|CANCELLED
    attempt          INT  NOT NULL DEFAULT 0,     -- the fencing token. See Part 8.
    max_attempts     INT  NOT NULL DEFAULT 3,
    cancel_requested BOOLEAN NOT NULL DEFAULT FALSE,

    -- ownership, only meaningful while state = RUNNING
    worker_id        TEXT,
    lease_expires_at TIMESTAMPTZ,

    -- outcome
    result_manifest  JSONB,                       -- part list, row count, bytes. See Part 12.
    error_code       TEXT,
    error_message    TEXT,

    -- timing
    submitted_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    started_at       TIMESTAMPTZ,
    finished_at      TIMESTAMPTZ,
    expires_at       TIMESTAMPTZ NOT NULL,        -- when the result is deleted. See Part 16.

    CONSTRAINT lease_only_while_running CHECK (
        (state = 'RUNNING') = (lease_expires_at IS NOT NULL)
    )
);

-- deduplicates submissions. See Part 5.
CREATE UNIQUE INDEX queries_idem
    ON queries (tenant_id, idempotency_key);

-- the dispatch index. See Part 6.
CREATE INDEX queries_dispatchable
    ON queries (priority, submitted_at)
    WHERE state = 'QUEUED';

-- the reaper's index. See Part 7.
CREATE INDEX queries_expired_leases
    ON queries (lease_expires_at)
    WHERE state = 'RUNNING';
```

### 4.3 Why these particular fields

Four of them are not obvious and each one earns its place.

**`attempt`.** An integer that increases by one every time a worker is granted the query. It is
never reset. It is the single most important field in the table and Part 8 is entirely about it. In
the literature this is called a *fencing token*: a number that increases monotonically with each
change of ownership, so that a write can be rejected by proving it came from an older owner.

**`sql_fingerprint`.** The SHA-256 of the SQL after normalising whitespace and lowercasing
keywords. It is not used for deduplication — `idempotency_key` does that — but for three other
things: grouping metrics by query shape, finding every tenant running the one expensive query that
is melting the warehouse, and spotting that Supply Planning submitted the same 90-second query 400
times this morning because of a bug in a loop.

**`has_side_effects`.** Computed at submission time by parsing the SQL, not supplied by the client.
A client that says "this is safe to retry" about an `INSERT` is not malicious, just wrong, and you
should not let it be wrong. This single boolean is what makes Part 9 tractable.

**`expires_at`, written at submission.** Not computed at read time from `finished_at`. Writing it
up front means the deletion job is one index scan over a column that never changes after insert, and
means a query that never finishes still eventually gets cleaned up.

### 4.4 Why `queries` is not the only table

One table is enough for the state machine but not for everything. Two things do not belong in it:

**Progress updates** go to Redis, not to Postgres. A worker reports "scanned 4.2 of 11.8 billion
rows" every 2 seconds. At 90 concurrent queries that is 45 writes per second — which Postgres
handles without noticing, so the reason to split is *not* load. The reason is that progress and
state have different durability requirements. Losing the last progress update costs the user two
seconds of spinner accuracy. Losing a state transition costs you a lost query. Storing them together
invites you to treat them the same way, and the row churn from updating the same rows 45 times a
second for the benefit of a spinner is pure cost in a table whose other job is to be correct.

**The result bytes** go to object storage. Part 12.

---

## Part 5 — Submission: idempotency, admission control, and the fast path

Submission is three decisions in about four milliseconds: is this a duplicate, is this allowed, and
should I wait a moment before replying.

### 5.1 Idempotent submission

The client supplies an `idempotency_key` — a UUID it generates once per logical query and reuses on
every retry of the submission. The unique index on `(tenant_id, idempotency_key)` does the work:

```sql
INSERT INTO queries (query_id, tenant_id, idempotency_key, sql_text, ...)
VALUES ($1, $2, $3, $4, ...)
ON CONFLICT (tenant_id, idempotency_key) DO NOTHING
RETURNING query_id;
```

If `RETURNING` gives you a row, this was a new query. If it gives you nothing, a query with that key
already exists: read it and return its current state. The client gets the same `query_id` either
way, and it cannot tell — correctly — whether this was the first submission or the fourth.

Three details that are easy to get wrong:

**Scope the key to the tenant.** Keys are chosen by clients. Two tenants will eventually choose the
same UUID, usually because one of them hard-coded an example from the documentation. A global unique
index turns that into one tenant reading another tenant's query, which is a security incident, not a
bug.

**Check that the SQL matches.** If the stored row's `sql_fingerprint` differs from the one just
submitted, the client has reused a key for a different query. That is a client bug and the honest
response is `409 Conflict` with a message saying so — not silently returning the old query, which
would make the client wait for an answer to a question it did not ask.

**Decide how long a key is honoured.** At Fernhill it is 24 hours, enforced by the retention job.
Longer and the index grows without bound; shorter and a client retrying a submission after a long
network partition creates a duplicate. 24 hours comfortably exceeds the 41-minute maximum query
duration, which is the number that actually matters.

### 5.2 Admission control: say no at the front door

The coordinator rejects, before writing any row:

- **SQL that does not parse**, or that uses a statement type the tenant is not permitted to run.
- **A tenant over its queue quota.** Fernhill allows each tenant 200 queries in non-terminal states.
  Over that, `429 Too Many Requests` with `Retry-After`.
- **A query whose estimated cost exceeds the tenant's ceiling**, where the warehouse can supply an
  estimate cheaply. A plan that says "scan 4 TB" from a tenant whose ceiling is 500 GB is better
  refused in 20 milliseconds than killed 11 minutes in.
- **A total queue depth above the global ceiling.** If 15,000 queries are already queued, accepting
  the 15,001st is a lie. The promise in Part 1.2 was that accepted queries eventually run.

The principle is worth stating because it is the one people skip: **the cheapest query is the one
you refuse to accept.** Every mechanism later in this document — leases, retries, cancellation — is
more expensive than a rejection at submission, and all of them are needed only for the queries you
let in.

### 5.3 The fast path, and why it is not cheating

Half of Fernhill's queries finish in under 1.8 seconds. Forcing them through submit → poll → poll →
fetch adds three round trips to a query whose entire execution is shorter than the dashboard's
render time. Users notice.

So the coordinator offers an optional wait. The client sends `Prefer: wait=2.5`, and the coordinator
holds the request for up to 2.5 seconds, waiting for the query to reach a terminal state:

- If it finishes in time, respond `200 OK` with the result inline **if it is small enough** —
  Fernhill's threshold is 256 KB — or `200 OK` with the result location if it is not.
- If 2.5 seconds elapse, respond `202 Accepted` with the `query_id`, exactly as if no wait had been
  requested.

How much does this recover? From the duration buckets in Part 1.1, the 50% of queries averaging
1.2 s almost all finish inside 2.5 seconds, and some of the 40% averaging 9 s do too. Call it 55%
of queries that return their answer in the submission response, with zero polls.

What does holding those connections cost? In the business-hours window, submissions arrive at 1.19
per second, and each held connection lasts at most 2.5 seconds:

```
1.19 submissions/s × 2.5 s = 3 connections held at any moment, on average
at the 4.7/s peak:  4.7 × 2.5 = 12 connections held
```

Twelve held connections across four coordinator pods is three per pod. That is nothing. The fast
path is cheap precisely because it is bounded — and that bound is the thing that makes it different
from the synchronous design in Part 2. Part 2 held a connection for *the duration of the query*,
which is unbounded. This holds one for 2.5 seconds, which is a number you chose.

Two rules keep the fast path from becoming a trap:

**The wait ceiling must stay well under the tightest hop timeout.** Fernhill's is 15 seconds
(Part 0), so 2.5 seconds has a 6× margin. Do not let someone "tune" it to 14 seconds.

**The contract does not change.** The client must handle `202` on every submission, every time. A
client written against the fast path that breaks when it gets a `202` has made the 2.5-second wait
mandatory, and you are back to Part 2 with a different number.

### 5.4 The submission path, end to end

```mermaid
sequenceDiagram
    autonumber
    participant CL as Client
    participant API as Coordinator
    participant DB as Query Store
    participant W as Worker

    CL->>API: POST /v1/queries, idempotency_key=d3f1c0a2
    API->>API: parse SQL, detect side effects, check quota
    API->>DB: INSERT ... ON CONFLICT DO NOTHING
    alt key already used
        DB-->>API: no row inserted
        API->>DB: SELECT existing query
        DB-->>API: q_01JF8K2M7QX, state=RUNNING
        API-->>CL: 202 Accepted, query_id=q_01JF8K2M7QX
    else new query
        DB-->>API: inserted, state=QUEUED
        Note over API: client asked for Prefer, wait=2.5
        W->>DB: claims the row, state=RUNNING
        W->>DB: finishes, state=SUCCEEDED, 14 KB inline
        API->>DB: poll for terminal state
        DB-->>API: SUCCEEDED
        API-->>CL: 200 OK with result inline
    end
```

---

## Part 6 — Dispatch: how a worker gets work, and why you may not need a queue

The obvious answer is "put the query on a queue". Hold that thought for a moment, because at
Fernhill's volume it is probably the wrong first move, and being able to say why is worth more in an
interview than naming a queueing product.

### 6.1 The database is the queue, until it is not

Postgres can hand out work with `SELECT ... FOR UPDATE SKIP LOCKED`:

```sql
WITH claimed AS (
    SELECT query_id
    FROM queries
    WHERE state = 'QUEUED'
      AND tenant_id NOT IN (SELECT tenant_id FROM tenants_at_concurrency_limit)
    ORDER BY priority, submitted_at
    FOR UPDATE SKIP LOCKED
    LIMIT 1
)
UPDATE queries q
SET state            = 'RUNNING',
    attempt          = q.attempt + 1,
    worker_id        = $1,
    lease_expires_at = now() + interval '45 seconds',
    started_at       = COALESCE(q.started_at, now())
FROM claimed
WHERE q.query_id = claimed.query_id
RETURNING q.query_id, q.attempt, q.sql_text, q.max_runtime_s;
```

`SKIP LOCKED` means a worker takes the first row no other worker has locked, instead of blocking
behind it. That single clause is what turns a table into a work queue.

Does it hold at Fernhill's scale? The dispatch rate equals the submission rate: 1.19 per second
average, 4.7 per second at peak. Add a worker poll every 2 seconds across 22 workers — 11 polls per
second, most finding nothing.

```
~16 dispatch-related queries per second against one index
```

Postgres does tens of thousands of simple indexed operations per second on modest hardware. Sixteen
is not a load. **Introducing Kafka or SQS here buys you nothing and costs you a second system to
operate, a second place state can live, and a new class of bug where the queue and the database
disagree about what is running.**

Say the limits out loud so it does not sound like hand-waving. Switch to a real queue when:

- **Dispatch rate approaches a few thousand per second.** `SKIP LOCKED` contention becomes visible
  somewhere in the low thousands per second depending on row width and index depth. Fernhill is
  three orders of magnitude below that.
- **Workers must be pushed, not pull.** Polling adds up to half the poll interval to the dispatch
  latency. At a 2-second poll, that is up to 1 second — fine next to a 19-second mean, unacceptable
  if you need 50 ms.
- **Workers live outside the database's network**, or there are thousands of them, and you do not
  want each one holding a Postgres connection.

A `LISTEN`/`NOTIFY` on insert removes most of the polling latency without adding a system, and is
the right middle step.

### 6.2 Pull, not push

Workers pull. The coordinator never assigns a query to a named worker. The reason is a direct
consequence of Part 3's rule that the database is the source of truth: if the coordinator assigned
work, it would have to track which workers are alive, which ones accepted, and what to do when an
assignment is sent to a worker that died between the health check and the assignment. Pulling makes
that impossible to get wrong — **a worker only ever has work it successfully claimed in a
transaction**, and claiming is atomic.

Pulling also makes capacity self-regulating. A worker with all 6 slots busy simply does not poll. No
coordinator needs to know how loaded it is.

### 6.3 What the worker does with the claim

```go
func (w *Worker) runOne(ctx context.Context, c Claim) {
    // The lease is 45 s. The query may run for 2,460 s.
    // So the heartbeat must outlive the work, and must stop the moment it ends.
    hbCtx, stopHeartbeat := context.WithCancel(ctx)
    defer stopHeartbeat()
    go w.heartbeat(hbCtx, c.QueryID, c.Attempt)

    // Bound the execution independently of the lease.
    execCtx, cancel := context.WithTimeout(ctx, time.Duration(c.MaxRuntimeS)*time.Second)
    defer cancel()

    manifest, err := w.execute(execCtx, c)      // streams parts to object storage
    if err != nil {
        w.recordFailure(c, err)                  // conditional on attempt. Part 8.
        return
    }
    w.recordSuccess(c, manifest)                 // conditional on attempt. Part 8.
}
```

Two separate clocks appear here and conflating them is a classic bug:

- **The lease** (45 s) answers "does this worker still own the query?" It is refreshed continuously.
- **`max_runtime_s`** (1,800 s by default) answers "has this query run too long to be worth
  finishing?" It is never refreshed.

A query that runs for 41 minutes refreshes its lease 246 times — once every 10 seconds for 2,460
seconds — and never comes close to its runtime ceiling. A query stuck in a warehouse deadlock refreshes its lease forever and is killed by the
runtime ceiling. You need both, and the lease interval must be far smaller than the runtime ceiling,
or the lease stops meaning anything.

---

## Part 7 — Leases: how the system notices that a worker died

A worker pod can disappear without telling anyone: an OOMKill, a node drain, a kernel panic, a
network partition that isolates it. When that happens, a row in the query store says `RUNNING` and
nobody is running it. Without a mechanism, that query sits there forever and a client polls it
forever.

### 7.1 Why a lease and not a heartbeat table

The tempting design is a `workers` table with a `last_seen` column, and a job that marks queries
owned by stale workers as failed. It works, and it has a flaw: it makes **liveness a property of the
worker**, so a worker that is alive but wedged — unable to make progress, still updating
`last_seen` from a healthy background thread — holds its queries forever.

A lease makes liveness **a property of the claim**. The worker must keep proving, per query, that it
is still working on that query. The field is already in the schema:

```
lease_expires_at TIMESTAMPTZ
```

The worker extends it:

```sql
UPDATE queries
SET lease_expires_at = now() + interval '45 seconds'
WHERE query_id = $1
  AND attempt = $2            -- I am still the current owner
  AND state   = 'RUNNING'
  AND worker_id = $3;
```

If that updates zero rows, the worker has lost the query — it was reclaimed, cancelled, or finished
by someone else — and it must stop immediately. A worker that ignores a failed heartbeat is a zombie,
which is Part 8.

### 7.2 Choosing the two numbers

Two parameters: heartbeat interval *H* and lease duration *L*. They are chosen by a single trade-off,
and the arithmetic is short enough to do in an interview.

Fernhill uses **H = 10 s, L = 45 s**. Why:

```
L ÷ H = 45 ÷ 10 = 4.5
```

So the system tolerates **four consecutive missed heartbeats** before declaring the worker gone.
Each heartbeat is one indexed UPDATE; four in a row fail only during a real problem — a Go garbage
collection pause long enough to matter, a brief Postgres failover, a few seconds of packet loss.
A single missed heartbeat from a 300 ms blip must never cost you a reclaim.

What does *L* cost when it is too large? It is the time a dead worker's slot stays occupied:

```
A worker pod OOMKills with 6 slots in use.
With L = 45 s:  6 slots × 45 s = 4.5 slot-minutes idle before reclaim.
With L = 300 s: 6 slots × 300 s = 30 slot-minutes idle before reclaim.
```

At Fernhill's peak demand of 90 concurrent queries, 30 slot-minutes of dead capacity during the
Monday 09:02 burst is roughly a third of a worker pod missing for five minutes. Noticeable.

What does *L* cost when it is too small? Spurious reclaims. A query reclaimed at 44 seconds into a
2,460-second execution has thrown away 1.8% of its work — cheap. But a query reclaimed *because the
database was briefly slow*, while the original worker is perfectly healthy and still executing, is
expensive in a different way: now two copies are running, both consuming a warehouse slot, and one
of them is a zombie. The cost of too-small is paid in correctness risk, not just in wasted CPU, and
that is why you bias upward.

**The rule to carry away:** *L* is set by how long you are willing to leave a slot dead; *H* is set
so that *L*/*H* is at least 3 or 4 so transient blips do not trigger reclaims. Everything else is
taste.

### 7.3 The reaper

One job, running on every coordinator pod every 5 seconds, using the partial index from Part 4.2:

```sql
UPDATE queries
SET state            = CASE WHEN attempt >= max_attempts OR has_side_effects
                            THEN 'FAILED' ELSE 'QUEUED' END,
    error_code       = CASE WHEN attempt >= max_attempts OR has_side_effects
                            THEN 'LEASE_EXPIRED' ELSE NULL END,
    worker_id        = NULL,
    lease_expires_at = NULL
WHERE state = 'RUNNING'
  AND lease_expires_at < now()
RETURNING query_id, attempt, has_side_effects;
```

Three things to notice.

**It is one statement, so it is safe to run on every pod.** Two reapers racing on the same row is
resolved by Postgres row locking; the second one finds the row no longer matches `state = 'RUNNING'
AND lease_expires_at < now()` and does nothing. You do not need a leader election to run a reaper.

**It does not increment `attempt`.** The increment happens when a *new* worker claims the row
(Part 6.1), not when the old claim is released. This matters: `attempt` counts owners, and a row
sitting in `QUEUED` has no owner.

**It consults `has_side_effects`.** A plain `SELECT` goes back to `QUEUED` to be retried. A
`CREATE TABLE AS SELECT` does not — it goes straight to `FAILED`. That is Part 9, and it is the most
important branch in the statement.

---

## Part 8 — The zombie worker: fencing tokens and conditional writes

This is the first follow-up question on the source page, and it is the question that separates
candidates: *what happens when a worker completes after its lease has expired and another worker has
already retried the query?*

### 8.1 Watch it happen

Here is the race with real times. Query `q_01JF8K2M7QX`, a 95-second aggregation, `attempt = 1`,
owned by worker `w-a4`. At `t = 40 s` the node running `w-a4` suffers a network partition: the pod
is alive, the query is still executing against the warehouse, but it cannot reach Postgres.

```mermaid
sequenceDiagram
    autonumber
    participant WA as Worker w-a4
    participant DB as Query Store
    participant R as Reaper
    participant WB as Worker w-b7
    participant OS as Result Store

    Note over WA,DB: t=0s  claim, attempt=1, lease to t=45s
    WA->>DB: heartbeat at t=10s, 20s, 30s — lease now t=75s
    Note over WA: t=40s  network partition starts
    WA--xDB: heartbeat at t=40s fails
    WA--xDB: heartbeat at t=50s, 60s, 70s all fail
    Note over WA: worker keeps executing — it has no idea
    R->>DB: t=76s  lease expired, state back to QUEUED
    WB->>DB: t=78s  claims it, attempt becomes 2
    WB->>OS: writes parts under attempt=2
    WB->>DB: t=170s  SUCCEEDED, manifest for attempt=2
    Note over WA: t=182s  partition heals, query finished
    WA->>OS: about to write parts
    WA->>DB: about to mark SUCCEEDED
```

Without protection, two bad things happen at `t = 182 s`:

1. `w-a4` overwrites the result parts in object storage while a client may be mid-download of
   `w-b7`'s result. The client gets half of one result and half of another — bytes that were never
   a valid answer to anything.
2. `w-a4` sets the row's state and manifest, overwriting `w-b7`'s. If the two executions saw
   different warehouse snapshots, the delivered answer silently changes after it was already read.

And if the query had side effects, `CREATE TABLE AS SELECT` ran twice.

### 8.2 The fix is four characters of SQL

`attempt` is a fencing token: it increases every time ownership changes, so any writer can be
checked against the current owner. Every write a worker makes is conditional on it.

```sql
UPDATE queries
SET state           = 'SUCCEEDED',
    result_manifest = $3,
    finished_at     = now(),
    worker_id       = NULL,
    lease_expires_at = NULL
WHERE query_id = $1
  AND attempt  = $2          -- <-- the entire fix
  AND state    = 'RUNNING';
```

At `t = 182 s`, `w-a4` runs this with `attempt = 1`. The row's `attempt` is 2. **Zero rows
affected.** `w-a4` now knows, from the database rather than from a guess, that it is a zombie. Its
only correct action is to discard its result, delete anything it wrote, log the event, and move on.

The same condition guards the failure path, the heartbeat (Part 7.1), and the progress writes. A
worker makes no unconditional writes about a query, ever.

Note what makes this work: `attempt` is monotonic. It is never reset, never reused, and only ever
incremented inside the same transaction that grants ownership. If you ever find yourself writing
`attempt = 0` outside an `INSERT`, you have broken the one property the whole mechanism rests on.

### 8.3 Fencing the bytes, not just the row

The conditional UPDATE protects the database row. It does not, by itself, protect object storage,
because `w-a4` might write its parts *before* discovering it lost. So the attempt number goes into
the object key:

```
s3://kestrel-results/2026/12/02/q_01JF8K2M7QX/attempt=1/part-00000.parquet
s3://kestrel-results/2026/12/02/q_01JF8K2M7QX/attempt=2/part-00000.parquet
                                              ^^^^^^^^^
```

Now the two attempts cannot collide — they are different keys. A zombie writing its parts is
wasting money, not corrupting data. And because **the manifest in the row names exactly which
attempt's parts are the real ones**, a reader is never ambiguous about which bytes to fetch. Parts
belonging to attempts that never won are deleted by the same lifecycle job that handles expiry
(Part 16).

This generalises to a rule worth remembering: **a fencing token protects only the store that checks
it.** If a worker writes to three places, all three need either the check or a namespace keyed by
the token. People reliably remember the database and forget the bucket.

### 8.4 What this does not fix

Be precise about the limit, because an interviewer will push here and the honest answer is better
than an overclaim.

Fencing guarantees that **at most one result is ever delivered**. It does not guarantee that the
query body ran only once. `w-a4` executed the full 182 seconds of warehouse work; that compute is
spent and billed, and if the query wrote a table, that table was written.

So for a plain `SELECT`, fencing is a complete answer: the duplicate execution cost money and
nothing more. For a statement with side effects, fencing is *not* a complete answer, because the
side effect already happened outside the system that is doing the fencing. That is why `attempt`
alone is not enough and `has_side_effects` exists, which is Part 9.

### 8.5 The shortest version of this answer

If you have thirty seconds in an interview, this is the whole thing:

> Every claim increments a monotonic `attempt` counter on the query row. Every write a worker makes
> — heartbeat, progress, success, failure — is conditional on `attempt` still matching. A worker
> that comes back after losing its lease updates zero rows, learns from that it is no longer the
> owner, and discards its work. The attempt number is also part of the result's object key, so two
> attempts write to different places and cannot interleave. The result of that is at-most-once
> *delivery*. It is not at-most-once *execution*, so queries with side effects are never retried
> automatically at all.

---

## Part 9 — Retries: which queries may be run twice at all

Part 8 established that a lost lease sends a query back to `QUEUED` so another worker can pick it
up. That is only safe for some queries. Deciding which is the second thing an interviewer probes,
and it has a counter-intuitive answer.

### 9.1 The failure does not tell you whether to retry

The instinct is to classify failures: timeouts are retryable, syntax errors are not, connection
resets are retryable. That instinct is wrong, and here is the case that shows it.

Worker `w-a4` submits `INSERT INTO daily_margins SELECT ... FROM orders WHERE day = '2026-12-01'`
to the warehouse. The warehouse executes it for 400 seconds, commits the insert, and then the
network connection drops before the acknowledgement reaches the worker. The worker sees a
`connection reset`.

A connection reset is as retryable as a failure gets. Retrying inserts 2.1 million rows a second
time. The table is now wrong, and nobody finds out until a finance report disagrees with itself
three weeks later.

The failure was retryable. **The operation was not.** Those are different questions, and only the
second one matters:

> Retryability is a property of the operation, not of the failure.

### 9.2 So classify the query, at submission time

This is why `has_side_effects` is computed by parsing the SQL in the coordinator (Part 4.3) and not
taken from the client. The parser sorts every statement into one of three classes:

**Class R — pure read.** `SELECT`, `WITH ... SELECT`, `EXPLAIN`. Running it twice returns the same
answer, or an answer from a slightly later snapshot. Retry freely, up to `max_attempts = 3`.

**Class W — writes, idempotent by construction.** `CREATE TABLE ... AS SELECT` into a table name
that Kestrel itself generates, or `INSERT OVERWRITE` into a partition. Running it twice produces the
same final state, because the second run replaces rather than appends. Retry, but only after
verifying the write target still matches what the first attempt was given.

**Class X — writes, not idempotent.** `INSERT INTO ... SELECT`, anything with a client-chosen target
table, anything calling a user-defined function the system cannot reason about. **Never retried
automatically.** A lease expiry on a class X query goes straight to `FAILED` with
`error_code = LEASE_EXPIRED`, and the error message says explicitly that the query may or may not
have completed and must be checked before resubmitting.

At Fernhill: 97% class R, about 2% class W, about 1% class X — roughly 480 queries a day that are
never auto-retried.

### 9.3 Why "never retried" is the right answer for class X

It feels defeatist. The alternative is worse, and it is worth working through because candidates
often propose it.

The alternative is to make class X queries idempotent by wrapping each one in a transaction that
first records a marker row keyed by `(query_id, attempt)` and skips the work if the marker exists.
This works — it is the standard idempotency-key pattern — but it requires that the marker and the
data be written in **the same transaction in the same system**. Kestrel does not control the
warehouse's transaction boundaries, cannot add a marker table to every tenant's schema, and has no
way to enforce that a user-defined function is replayable.

So the honest design is: the system refuses to make a promise it cannot keep. A class X query gets
exactly one attempt. If that attempt is lost, a human is told, in a message that names the risk:

```json
{
  "state": "FAILED",
  "error_code": "LEASE_EXPIRED",
  "error_message": "The worker running this query became unreachable after 182s. This query writes to orders_enriched and was NOT retried automatically, because re-running it could duplicate rows. Check whether the write completed before resubmitting.",
  "retry_safe": false
}
```

Compare that with the alternative of silently retrying and corrupting a table. One of these wakes a
person up; the other one wakes an auditor up in three weeks.

### 9.4 Backoff, and the retry budget

For class R and W, retries are bounded by `max_attempts = 3` and spaced by backoff. The spacing
matters more than people expect, and for an unusual reason.

A query that failed because the warehouse was overloaded will fail again immediately if retried
immediately — and it now holds a worker slot while doing so. With 132 slots and a warehouse in
trouble, immediate retry turns a degraded warehouse into a tight retry loop that keeps it degraded.
This is the standard retry-storm failure, and the standard fix applies: exponential backoff with
jitter.

```
attempt 1 fails -> wait 2 s  ± up to 2 s of jitter
attempt 2 fails -> wait 8 s  ± up to 8 s
attempt 3 fails -> FAILED
```

Implement the wait as a `not_before` timestamp on the row that the dispatch query respects, not as
a `sleep` in the worker. A sleeping worker is holding a slot for no reason; a row with
`not_before = now() + 8s` holds nothing.

The jitter is not decoration. Without it, 60 queries that failed together when the warehouse
restarted will retry together, in the same millisecond, forever.

### 9.5 The one retry that is always safe

There is a case that is always safe to retry regardless of class: **a query that was never
dispatched.** A row sitting in `QUEUED` whose worker claim failed before `execute()` was called has
had no effect on anything. That is why `attempt` is incremented at claim time rather than at
execution start — it is deliberately pessimistic. A worker that crashes between claiming and
executing burns an attempt it did not need to burn, which costs one retry out of three. The
alternative — incrementing after execution begins — leaves a window in which a worker is executing
with the same attempt number as another, which breaks fencing entirely. Burning an attempt is much
cheaper than breaking Part 8.

---

## Part 10 — Status and progress: polling, long-polling, and streams

The client has a `query_id` and wants to know what is happening. Three mechanisms, in increasing
order of cost, and the right answer is to use all three for different clients.

### 10.1 The status endpoint

```
GET /v1/queries/q_01JF8K2M7QX

200 OK
ETag: "7-RUNNING-0.36"
{
  "query_id":   "q_01JF8K2M7QX",
  "state":      "RUNNING",
  "attempt":    1,
  "submitted_at": "2026-12-02T09:02:14Z",
  "started_at":   "2026-12-02T09:02:15Z",
  "queue_wait_ms": 1_120,
  "running_ms":    94_300,
  "progress": { "rows_scanned": 4_210_000_000, "rows_total_est": 11_800_000_000, "fraction": 0.36 },
  "poll_after_ms": 5000
}
```

Three fields in that response are doing design work, not just reporting:

**`queue_wait_ms` and `running_ms` are separate.** This is the single most useful split in the whole
API. A user complaining that "the query is slow" is complaining about one of two completely
different problems — the warehouse is slow, or the system is full — and these two numbers tell you
which without any investigation. Part 17 builds the alerting on top of this split.

**`poll_after_ms` is advice from the server.** The server knows things the client does not: that
this query has 15 minutes of estimated work left, or that the queue is backed up and polling harder
will not help. Letting the server set the cadence means you can calm down a stampede by changing
one number in one place, instead of waiting for 140 teams to deploy new clients.

**`attempt` is exposed.** A client that sees `attempt` go from 1 to 2 knows its query was
re-dispatched. Hiding this is tempting and wrong: the scheduled-reports service wants to log it, and
a human debugging a slow query wants to know that it has silently restarted twice.

### 10.2 What polling actually costs

Candidates often reach for WebSockets immediately, on the assumption that polling does not scale.
At Fernhill's numbers, work it out instead of assuming.

The client backoff schedule is 250 ms, 500 ms, 1 s, 2 s, then 5 s thereafter, with the server able
to override via `poll_after_ms`.

For a p99 query lasting 310 seconds:

```
first four polls cover 0.25 + 0.5 + 1 + 2 = 3.75 s
remaining 306 s ÷ 5 s = 61 polls
total = 65 polls for one 310-second query
```

For the median 1.8-second query, the client polls at 250 ms, 500 ms, 1 s and lands on the answer at
about 1.75 s — **4 polls**, and under the fast path of Part 5.3 it usually makes **zero**.

Daily total, weighted by the buckets from Part 1.1:

```
24,000 short queries   ×  2 polls =    48,000   (most use the fast path)
19,200 medium queries  ×  6 polls =   115,200
 4,320 long queries    × 22 polls =    95,040
   480 very long       × 65 polls =    31,200
                                     ---------
                                       289,440 polls per day
289,440 ÷ 86,400 s = 3.3 polls per second, averaged
peak, roughly 5× the average = ~17 polls per second
```

Seventeen requests per second, each one a primary-key lookup. Across four coordinator pods that is
four requests per second per pod. **Polling is not a scaling problem at this size, and claiming it
is would be wrong.** Say so in the interview; it demonstrates that you size things rather than
pattern-match.

Two cheap improvements make it cheaper still:

- **`ETag` and `304 Not Modified`.** The ETag is `attempt-state-progressBucket`. A polling client
  sends `If-None-Match` and gets a 20-byte 304 instead of a 600-byte body for the ~90% of polls
  where nothing changed. It saves bandwidth, not database work.
- **Read replicas for status, with one exception.** Status reads can go to a replica. The exception
  is the read immediately following a write by the same client — a client that cancels and then
  polls must not see `RUNNING` because the replica is 40 ms behind. Route reads to the primary for
  5 seconds after any write to that query, keyed in Redis.

### 10.3 When to add long-polling or a stream

Polling has a latency floor equal to the poll interval. At a 5-second cadence, a query that finishes
at `t = 94.1 s` is reported to the user at `t = 99 s`. For the Lantern dashboard, where a human is
watching a spinner, five seconds of staring at a finished query is a real complaint.

**Long-polling** fixes it with no new infrastructure: `GET /v1/queries/{id}?wait=20` holds the
request for up to 20 seconds, returning the moment the state changes. The coordinator implements the
wait with a Postgres `LISTEN` on a channel the worker `NOTIFY`s on transition, falling back to a
500 ms internal poll.

The cost is held connections, so bound it exactly as in Part 5.3. At any moment Fernhill has around
23 queries running on average and 90 at peak. If every one had a long-poll open:

```
90 held connections ÷ 4 coordinator pods = 23 per pod
```

Twenty-three idle held connections per pod is nothing for a Go server, where each costs a goroutine
of a few kilobytes. Long-polling is affordable here. It would not be if there were 50,000
concurrent queries, and the arithmetic is how you know.

**Server-Sent Events** are worth it when you want continuous progress rather than state transitions
— a progress bar that moves smoothly rather than jumping. SSE is one-directional and runs over plain
HTTP, which makes it far less operationally annoying than WebSockets. Use WebSockets only if the
client also needs to *send* things on the same channel, which for a query service it does not.

The ordering to recommend, and the reason for it: **poll first, long-poll when users complain about
staleness, stream only when you need sub-second progress.** Each step adds held connections, and
held connections are the resource that Part 2 taught you not to spend carelessly.

---

## Part 11 — Cancellation: a request, not a command

The user closes the dashboard tab. A 41-minute query is 6 minutes in, holding a warehouse slot that
costs real money. Cancellation needs to work, and the interesting part is being precise about what
"work" means.

### 11.1 You cannot promise to stop the CPU

Cancellation is cooperative at three separate layers, and each layer can refuse:

1. **Kestrel's worker** polls `cancel_requested` and stops. It can only do this at points where it
   checks, which is between result parts or every 2 seconds.
2. **The warehouse** must honour a kill request for the session. Most engines do, eventually. Some
   will not interrupt a running scan until it reaches a boundary.
3. **The underlying storage layer** may have a 4-minute scan in flight that nothing can interrupt.

So the promise in Part 1.2 was carefully worded: **a cancel request means the result will not be
delivered.** That promise you *can* keep unconditionally, and the mechanism for keeping it is one
you already have.

### 11.2 The protocol

```
POST /v1/queries/q_01JF8K2M7QX/cancel

202 Accepted
{ "state": "RUNNING", "cancel_requested": true }
```

`202`, not `200`, and the state still says `RUNNING`. The response is telling the truth: the request
is recorded, the outcome is pending.

```sql
-- step 1: record the request, whatever state the query is in
UPDATE queries
SET cancel_requested = TRUE
WHERE query_id = $1
  AND state IN ('QUEUED', 'RUNNING');

-- step 2: if it had not started, finish it here and now
UPDATE queries
SET state = 'CANCELLED', finished_at = now()
WHERE query_id = $1
  AND state = 'QUEUED';
```

A `QUEUED` query is cancelled synchronously — there is no worker to cooperate with, so the
transition is immediate and complete.

A `RUNNING` query is a request. The worker sees it on its next poll of its own row, which it does on
the same 10-second heartbeat cycle, and then:

```go
func (w *Worker) onCancelObserved(c Claim) {
    w.engine.Kill(c.EngineSessionID)              // ask the warehouse to stop
    w.discardPartialParts(c)                      // delete what we wrote under this attempt
    w.markTerminal(c, "CANCELLED")                // conditional on attempt, as always
}
```

Worst-case latency to actually stop work:

```
up to 10 s   worker notices on its next heartbeat cycle
 +  2-30 s   warehouse honours the kill
= 12-40 s from cancel request to the warehouse slot being released
```

If the user needs faster than that, push cancellation rather than waiting for a poll: the
coordinator `NOTIFY`s on cancel and the worker, already `LISTEN`ing (Part 10.3), reacts in
milliseconds. Fernhill did not bother, because 12–40 seconds against a 19-second mean and a
41-minute maximum is not where the money is.

### 11.3 The guarantee that is actually unconditional

Here is what makes "the result will not be delivered" hold no matter how badly layers 2 and 3
behave. `CANCELLED` is terminal (Part 4.1), and every worker write is conditional on state being
`RUNNING` (Part 8.2). So if a worker finishes a query 90 seconds after it was cancelled and tries to
record success:

```sql
UPDATE queries SET state = 'SUCCEEDED', ...
WHERE query_id = $1 AND attempt = $2 AND state = 'RUNNING';
-- 0 rows: state is CANCELLED
```

Zero rows affected. The result is discarded, exactly as in Part 8. **Cancellation and the zombie
worker are the same mechanism.** That is a satisfying thing to point out in an interview: one
conditional write buys you both at-most-once delivery and an honest cancellation guarantee.

### 11.4 Cancelling a query with side effects

The hard case. A class X query (Part 9.2) that is cancelled 400 seconds into an `INSERT` may have
already written rows. Marking it `CANCELLED` is accurate about Kestrel's state and silent about the
warehouse's.

The design decision is to be loud rather than tidy:

```json
{
  "state": "CANCELLED",
  "side_effects_uncertain": true,
  "message": "Cancellation was requested 400s into execution. This query writes to orders_enriched. Rows may have been written before the engine stopped. Verify the target table before resubmitting."
}
```

Adding a field to an API response to admit uncertainty feels like a failure of design. It is the
opposite. The alternative is a `CANCELLED` state that quietly means two different things, and a user
who trusts it.

---

## Part 12 — Results: where they live and how they are delivered

The rule from Part 3.1, stated as strongly as it deserves: **result bytes never pass through the
coordinator.** Everything in this part is a consequence.

### 12.1 What happens if you ignore the rule

Suppose results are stored in the query store as a `BYTEA` column and served by the coordinator.
Fernhill's daily result volume, from the Part 1.1 size distribution:

```
43,200 queries (90%) averaging 200 KB  =   8.6 GB
 4,320 queries  (9%) averaging 2.1 MB  =   9.1 GB
   480 queries  (1%) averaging 380 MB  = 182.4 GB
                                         --------
                                          200.1 GB per day
```

Two hundred gigabytes a day through four coordinator pods averages 578 KB/s per pod, which sounds
harmless. The average is not the problem. The 12 GB result is the problem. One client on a 80 Mbit/s
office link downloads it at about 10 MB/s:

```
12,288 MB ÷ 10 MB/s = 1,229 seconds = 20.5 minutes
```

For twenty minutes, one coordinator pod is streaming one response. If the implementation buffers
(and the straightforward implementation does), that is 12 GB of heap against a 2 GB limit, which is
an instant OOMKill that also drops the other ~200 requests that pod was serving. You have coupled
the blast radius of the entire control plane to the size of one tenant's result.

And every deploy kills every in-flight download, which is Part 2.3 all over again, having learned
nothing.

### 12.2 The result layout

Workers write results to object storage as they compute them, never buffering a whole result:

```
s3://kestrel-results/2026/12/02/q_01JF8K2M7QX/attempt=2/
    manifest.json
    part-00000.parquet    64 MB   1,048,576 rows
    part-00001.parquet    64 MB   1,052,114 rows
    ...
    part-00191.parquet    41 MB     673,209 rows
```

The manifest is the contract between the writer and every future reader:

```json
{
  "query_id": "q_01JF8K2M7QX",
  "attempt": 2,
  "schema": [
    {"name": "store_id",  "type": "int64"},
    {"name": "sku",       "type": "string"},
    {"name": "margin_pct","type": "double"}
  ],
  "format": "parquet",
  "total_rows": 201_348_992,
  "total_bytes": 12_860_784_640,
  "part_count": 192,
  "parts": [
    {"index": 0, "key": "part-00000.parquet", "bytes": 67_108_864, "rows": 1_048_576,
     "etag": "9a3c...", "first_row": 0},
    {"index": 1, "key": "part-00001.parquet", "bytes": 67_108_864, "rows": 1_052_114,
     "etag": "b71e...", "first_row": 1_048_576}
  ],
  "truncated": false,
  "expires_at": "2026-12-09T09:02:14Z"
}
```

Four properties of this layout do real work:

**Parts are written incrementally**, so the worker's memory is bounded by one part (64 MB), not by
the result (12 GB). A worker producing a 12 GB result and a worker producing a 14 KB result use the
same amount of memory.

**`first_row` on every part** means "give me rows 50,000,000 onward" is answered by arithmetic over
the manifest, with no scan. This is what makes Part 13's resumption cheap.

**The `etag` per part** lets a client verify that the bytes it holds from before its laptop slept
are the same bytes the server still has.

**`truncated`** is honest about limits. Fernhill caps results at 20 GB; a query that would exceed it
is stopped, the parts written so far are kept, and `truncated: true` says so. Silently returning
partial data is the worst available option.

### 12.3 Delivery: presigned URLs

```
GET /v1/queries/q_01JF8K2M7QX/result

200 OK
{
  "manifest": { ...as above... },
  "parts": [
    {"index": 0, "url": "https://kestrel-results.s3.../part-00000.parquet?X-Amz-Expires=900&...",
     "bytes": 67108864},
    {"index": 1, "url": "https://...", "bytes": 67108864}
  ],
  "urls_expire_at": "2026-12-02T09:35:00Z"
}
```

The coordinator checks authorisation (Part 16), reads the manifest, mints presigned URLs, and
returns. It transfers a few kilobytes of JSON and the client fetches gigabytes directly from object
storage. The coordinator's work is now **independent of result size**, which was the entire goal.

Three practical points:

**Short URL expiry, re-mintable.** Fifteen minutes. A client downloading for 20 minutes re-fetches
the result endpoint to get fresh URLs; that is one extra API call, not a failure. Long-lived
presigned URLs are credentials that leak into logs and browser history.

**Small results go inline.** Under 256 KB — which is well over half of Fernhill's results — the
coordinator returns the rows in the response body. A round trip to object storage for 14 KB is
slower than just sending it. The threshold exists so that the common case is fast and the rare case
is safe; both matter.

**The 304 path.** A client that already has the manifest and is just resuming sends
`If-None-Match`; the parts list is stable once the query succeeded, so this is cheap.

---

## Part 13 — Very large results to a client that keeps disconnecting

This is the second follow-up question on the source page: *how would you deliver very large results
to a reconnecting client?* The `kestrel` CLI on a laptop is the case that makes it real — the laptop
sleeps, the VPN drops, the coffee shop wifi changes access points.

### 13.1 What "resume" has to mean

Two clients want two different things from the same 12 GB result, and conflating them produces a
design that serves neither.

**The CLI wants bytes.** It is writing a file. On reconnect it wants to continue from where the file
ended, re-transferring as little as possible.

**The dashboard wants rows.** It is rendering a table 500 rows at a time. On reconnect it wants the
next page, and it does not care about bytes at all.

The part-plus-manifest layout from Part 12.2 serves both, because the manifest carries byte counts
*and* row offsets per part.

### 13.2 Byte resumption, for the CLI

The client is downloading part 141 of 192 when the laptop sleeps. On waking:

1. It re-fetches `/v1/queries/{id}/result` for fresh presigned URLs. The manifest is unchanged — the
   result is immutable once `SUCCEEDED`, which is why this works at all.
2. It compares the manifest's parts with what is on disk. Parts 0–140 are complete and their ETags
   match. Part 141 is 23 MB of an expected 64 MB.
3. It issues `Range: bytes=24117248-` against part 141's URL and continues.

Worst-case waste, if the client cannot resume *within* a part and must restart it:

```
one part = 64 MB
64 MB ÷ 12,288 MB = 0.52% of the result re-transferred
```

Half a percent. That is the entire argument for choosing a part size: **the part size is the amount
of work you are willing to redo after a disconnect.** 64 MB is a reasonable answer here. 1 GB parts
would mean redoing 8% of a download after every dropped connection; 4 MB parts would mean 3,072
parts in the manifest and 3,072 presigned URLs in a response.

Object storage supports `Range` natively and so does every HTTP client library, so this costs you
nothing to implement beyond publishing the manifest.

### 13.3 Row pagination, for the dashboard

```
GET /v1/queries/q_01JF8K2M7QX/rows?cursor=eyJwIjoxNDEsInIiOjI5MDB9&limit=500
```

The cursor is base64 of `{"p": 141, "r": 2900}` — part 141, row 2,900 within it. The coordinator
decodes it, uses `first_row` from the manifest to find the part, reads just that part (64 MB, not
12 GB), slices 500 rows, and returns them with the next cursor.

Why a cursor rather than `?offset=50000000`:

- **It is O(1).** The manifest tells you which part holds row 50,000,000 by arithmetic. No scan.
- **It is stable.** The result is immutable, so a cursor issued today is valid until the result
  expires. A client can store it, close, and resume tomorrow.
- **It is opaque.** Clients cannot construct one, so you can change the encoding — adding a part
  ETag to detect staleness, say — without breaking anyone.

This path *does* read bytes through the coordinator, which seems to contradict Part 12. It does not,
because the amount is bounded by one part and the response by `limit` rows. The invariant that
matters is not "no bytes through the coordinator" but **"the coordinator's work per request is
bounded by a constant you chose, not by a size the user chose."** Serving 500 rows out of a 64 MB
part satisfies that. Streaming a 12 GB download does not.

Cache the decoded part in the coordinator keyed by `(query_id, attempt, part_index)` for a minute or
two, and a dashboard paging through sequentially gets most pages without re-reading from object
storage.

### 13.4 What about streaming results while the query is still running?

The clarifying question from the source page — must clients receive partial results? — has a cost
that is worth knowing.

Streaming partial results is possible: the worker publishes parts as it writes them, and the
manifest gains `complete: false` until the end. The dashboard can show the first 500 rows at
`t = 12 s` instead of `t = 310 s`, which is a real improvement for a human.

The cost is that it breaks the retry story. If the client has already consumed rows from attempt 1
and attempt 1 is then lost to a lease expiry, attempt 2 produces a different sequence — possibly a
different *answer*, from a later warehouse snapshot — and there is no way to splice them.

So the rule Fernhill adopted, and the one worth defending:

**Partial results are visible only for class R queries, only through the row-pagination API, and the
response carries `complete: false` plus the `attempt` number.** A client that sees `attempt` change
must discard what it has and start over. That is acceptable for a dashboard painting a preview. It
is not acceptable for the CLI writing a file, so the CLI simply does not use partial results and
waits for `SUCCEEDED`.

Different clients, different guarantees, stated explicitly. That is a better answer than a single
mechanism that quietly fails one of them.

---

## Part 14 — Resource limits and fairness between tenants

Kestrel has 132 execution slots (Part 18 derives that number) and 140 tenants. Supply Planning
submits 31% of all queries. Without a policy, here is the morning.

### 14.1 The problem, concretely

At 08:40 a Supply Planning engineer starts a backfill loop: 200 queries, each about 90 seconds,
submitted as fast as the API accepts them. With first-in-first-out dispatch, all 132 slots fill with
Supply Planning queries within seconds.

At 09:02 the Monday dashboard burst arrives: 282 queries from about 90 different teams, almost all
of them sub-2-second dashboard queries.

Every one of them queues behind the backfill. How long do they wait? The backlog is 200 queries of
90 seconds each, running 132 at a time:

```
200 queries ÷ 132 slots = 2 waves (the second wave is partial)
wave 1: 132 queries complete at t + 90 s
wave 2:  68 queries complete at t + 180 s
```

So the dashboard queries — which take 1.8 seconds each — wait up to **three minutes** to start.
Ninety teams conclude that Kestrel is broken. It is not broken. It has no fairness policy, which
is a different thing and the one you have to design.

### 14.2 Three limits, each answering a different question

**A per-tenant concurrency cap** answers "how much of the system may one tenant hold at once?"
Fernhill sets 12 slots per tenant:

```
12 slots ÷ 132 total = 9% of the system
```

With the cap, Supply Planning's backfill runs 12 at a time and takes:

```
200 queries × 90 s ÷ 12 slots = 1,500 s = 25 minutes
```

The backfill takes 25 minutes instead of 3, and 120 slots stay free for everyone else. That is the
trade, and it is the right one: the backfill has no human waiting on it, and the dashboard queries
do.

Implement it in the dispatch query from Part 6.1 — the `tenant_id NOT IN (...)` clause — backed by a
small materialised count of running queries per tenant, refreshed every second.

**A per-tenant queue cap** answers "how much may one tenant promise the system?" Fernhill sets 200
non-terminal queries (Part 5.2). Past that, submissions are rejected with `429`. Without this, a
runaway loop queues 400,000 queries overnight and the dispatcher spends the next week working
through them.

**A per-query runtime ceiling** answers "how long before this is not worth finishing?"
`max_runtime_s`, default 1,800 s, raisable to 7,200 s by request. The default is chosen from the
distribution: the max observed query is 2,460 s, so a 1,800 s default kills the genuine long tail
and has to be raised deliberately. That is intentional — it makes "I need an hour-long query" a
conversation rather than a default.

### 14.3 Priority without starvation

Two priority classes, because more than two is a policy nobody can reason about:

- **Interactive** (`priority = 1`): a human is waiting. Lantern and the CLI submit here.
- **Batch** (`priority = 5`): Scheduled Reports and backfills.

Dispatch orders by `(priority, submitted_at)`, which means a batch query waits behind every
interactive query. During the 09:02 burst, batch work stops entirely for the duration of the burst —
which, from Part 18's arithmetic, is about 12 seconds. Acceptable.

What is not acceptable is batch work that *never* runs because interactive work never stops. The
guard is an age escalation: a query that has been `QUEUED` longer than 10 minutes is promoted to
priority 1. One extra clause in the dispatch ordering:

```sql
ORDER BY CASE WHEN now() - submitted_at > interval '10 minutes' THEN 1 ELSE priority END,
         submitted_at
```

This is the cheapest anti-starvation mechanism that works, and it is worth knowing that a strict
priority queue without one will eventually starve something, usually on the night that a backfill
and a dashboard incident coincide.

### 14.4 The limits that protect the warehouse, not Kestrel

Kestrel's slots are not the scarce resource. The warehouse is. 132 concurrent queries against a
warehouse sized for 60 will make every query slow, and Kestrel will cheerfully report that all 132
are `RUNNING` while the user-visible latency triples.

So the slot count must be set from the warehouse's healthy concurrency, not from how many worker
pods you feel like running. At Fernhill the warehouse degrades past about 110 concurrent queries, so
132 slots is already slightly optimistic and is paired with a circuit breaker: if warehouse p50
query latency exceeds 3× its 7-day baseline, dispatch pauses and queries stay `QUEUED`.

Pausing dispatch is a better failure than admitting work the warehouse cannot do. A queued query is
visible, cancellable, and costs nothing. A query running against an overloaded warehouse is
invisible, slow, and making the overload worse.

---

## Part 15 — Failure recovery, end to end: nine failures and what happens

The design is now complete enough to test. Walk every component failure and name the mechanism that
covers it. This table is the fastest way to check an asynchronous design, and it is a good thing to
produce unprompted in an interview.

**1. The client disconnects after submitting.** Nothing happens. The query row is durable; the
query runs; the result sits in object storage for 7 days. This is the entire point of Part 3.

**2. The coordinator pod dies mid-submission, before the INSERT.** The client gets a connection
error and retries with the same `idempotency_key`. No row existed, so a new one is created. Exactly
one query.

**3. The coordinator pod dies after the INSERT, before responding.** The client gets a connection
error and retries with the same key. `ON CONFLICT DO NOTHING` matches the existing row, and the
client receives the `query_id` of the query that is already running. Exactly one query — this is the
case idempotency keys exist for.

**4. The worker dies while executing.** Heartbeats stop. After at most 45 s the reaper sees the
expired lease. Class R and W go back to `QUEUED` and are picked up by another worker, with `attempt`
incremented. Class X goes to `FAILED` with a message saying the write may have happened (Part 9.3).

**5. The worker is partitioned, then returns.** The zombie case. Its heartbeats fail, the reaper
reclaims, a second worker finishes. The first worker's conditional write affects zero rows, so it
discards its result and deletes its `attempt=1` parts. At most one result delivered (Part 8).

**6. The query store fails over.** Postgres promotes a replica in roughly 30 seconds. During that
window: submissions fail with `503` and clients retry — safely, by key. Heartbeats fail, and this is
the dangerous moment: a 30-second outage against a 45-second lease means leases survive by 15
seconds. **That margin is exactly why `L/H = 4.5` was chosen in Part 7.2**, and it is worth
re-deriving when you change either number. After failover, workers resume heartbeating and nothing
was reclaimed.

**7. Object storage is unavailable.** Workers cannot write parts. They fail the query with a
retryable error code and backoff applies. Readers cannot fetch results and get a `503` from the
result endpoint, but their `query_id` and state remain readable, so nothing is lost — only delayed.

**8. The warehouse is overloaded.** The circuit breaker from Part 14.4 pauses dispatch. Queries
accumulate in `QUEUED`, visible and cancellable. Queue wait time rises, which is the signal Part 17
alerts on, and execution time does not — which tells the on-call engineer immediately that this is a
capacity problem and not a slow-query problem.

**9. Everything restarts at once** — a bad deploy of coordinator and workers together. Coordinators
come back stateless and serve status immediately. Workers come back, find rows in `RUNNING` with
expired leases, and the reaper returns them to `QUEUED`. Within 45 seconds plus a dispatch cycle,
every class R and W query is running again. Class X queries are failed and reported. **Nothing is
silently lost**, which is the property promise 1 in Part 1.2 was asking for.

The pattern across all nine is worth naming: every recovery is driven by the state in the query
store plus the passage of time. **No recovery depends on a process remembering something.** That is
what makes the system restartable, and it is the test to apply to any asynchronous design — find the
piece of recovery that depends on in-memory state, because that is the piece that will fail.

---

## Part 16 — Retention, deletion, and who is allowed to read a result

The third clarifying question from the source page: what retention and access rules apply to
completed results? It is easy to skip and it is where the security review will concentrate.

### 16.1 Who may read

Three checks, in order, on every status and result request:

1. **Authentication.** Who is calling — a human through SSO, or a service principal.
2. **Tenant match.** The caller's tenant must equal the query's `tenant_id`. This check alone
   prevents the cross-tenant leak that a global idempotency index would have created (Part 5.1).
3. **Within the tenant, submitter or delegate.** By default the submitter and anyone the tenant has
   granted read access. Fernhill allows an explicit share list on the query row.

The point that matters: **the result inherits the permissions of the query, not of the underlying
tables.** A query that reads `hr.salaries` produces a result file with salaries in it. If
authorisation is checked only at submission, anyone who later obtains the `query_id` reads salaries
without ever having had access to the table. So the check runs on every read, and the presigned URL
expiry is short (15 minutes, Part 12.3) specifically so that a leaked URL stops working quickly.

Make `query_id` unguessable for the same reason — a ULID-style identifier with 80 bits of randomness
rather than a sequence. It is not the security boundary, but it should not be a free one either.

### 16.2 How long results live

Fernhill keeps results for 7 days, and the number comes from asking who needs them:

- The dashboard reads the result within seconds and never comes back.
- The CLI may resume a download across a weekend, so it needs a few days.
- Scheduled Reports attaches results to emails, and people open those emails on Monday after a
  Friday-night run — 3 days.
- Nobody has a legitimate reason to fetch a result from three weeks ago; they should re-run the
  query, because the data has changed anyway.

Seven days covers all of that with margin, and costs very little. From Part 12.1's 200 GB per day:

```
200 GB/day × 7 days = 1,400 GB stored at steady state
1,400 GB × $0.023/GB-month = $32.20 per month
```

Thirty-two dollars. Part 18 puts that next to what the compute costs.

### 16.3 The deletion job

A daily job, driven by the `expires_at` column written at submission (Part 4.3):

```sql
DELETE FROM queries
WHERE expires_at < now()
  AND state IN ('SUCCEEDED', 'FAILED', 'CANCELLED')
RETURNING query_id, result_manifest;
```

Object lifecycle rules handle the bytes, keyed on the date prefix in the object path — which is why
the path starts with `2026/12/02/` rather than with the query ID. A prefix-based lifecycle rule is
one line of bucket configuration and needs no job at all; a per-object rule needs a job that lists
millions of objects.

Two cases the job must handle that are easy to miss:

**Parts from losing attempts.** The `attempt=1` directory of a query whose winning attempt was 2
(Part 8.3) is orphaned. The date-prefix lifecycle rule deletes it on the same schedule without
anyone having to track it, which is a second reason to prefer that layout.

**Queries that never reached a terminal state.** A row stuck in `QUEUED` because dispatch has been
paused for a week is caught by `expires_at` regardless of state — so the `state IN (...)` filter
above is paired with a second sweep that fails any non-terminal query past its expiry, rather than
deleting it silently. A query that disappears without reaching a terminal state violates promise 1
in Part 1.2.

### 16.4 What goes in the audit log

Separate from the query table, append-only, retained for a year because this is the record a
compliance review asks for:

- submission: who, which tenant, the SQL fingerprint, the `query_id`
- every state transition, with `attempt` and `worker_id`
- every result read: who, when, which parts, how many bytes
- every cancellation and who requested it

Note that the SQL *fingerprint* is logged and not the SQL text. The text can contain literals —
customer IDs, email addresses — that you do not want duplicated into a long-retention store. The
fingerprint answers "which query shape" without copying the data, and the full text lives in the
query row and is deleted with it after 7 days.

---

## Part 17 — Observability: the five signals that tell you this system is sick

Most dashboards for a system like this show throughput and error rate, which tell you almost nothing
about whether it is healthy. These five tell you everything, and four of them exist only because of
design choices made earlier.

**1. Queue wait time, separately from execution time.** The split from Part 10.1. Rising queue wait
with flat execution time means you are out of slots. Flat queue wait with rising execution time
means the warehouse is slow. Those have completely different responses — add workers, or go look at
the warehouse — and a single "query latency" metric cannot distinguish them. Alert on p95 queue wait
above 30 seconds.

**2. Lease expiry rate.** Normally near zero: a handful a day from genuine pod evictions. A spike
means workers are dying, or the database is slow enough that heartbeats are failing, or someone
lowered the lease duration. It is the earliest signal that something is wrong with the execution
layer, and it is visible before any user complains, because expired leases are retried silently.
Alert on more than 5 per minute.

**3. Zombie-write rate** — the count of conditional writes that affected zero rows (Part 8.2). This
should be approximately equal to the lease expiry rate, with a delay. If it is much higher,
something is re-dispatching queries that have not actually lost their leases. If it is zero while
lease expiries are not, your conditional writes are not conditional — somebody dropped the
`AND attempt = $2` and you have an undetected correctness bug. **A metric that detects the absence
of a safety mechanism is worth more than one that measures normal operation.**

**4. Age of the oldest non-terminal query.** One number. If it exceeds an hour, something is stuck
that nothing else will catch: a query the dispatcher keeps skipping because of a tenant cap bug, a
row in `RUNNING` whose lease is somehow being refreshed forever. This is the catch-all that finds
bugs you did not predict, and it is cheap:

```sql
SELECT now() - min(submitted_at) FROM queries WHERE state IN ('QUEUED','RUNNING');
```

**5. Slot utilisation, as a distribution over the day.** Not the average. Part 18 shows the average
is about 8%, which if read alone would suggest cutting capacity by ten times and would cause a
45-minute queue every Monday at 09:02. The useful view is the histogram, and the number to watch is
the fraction of minutes spent above 80% utilisation.

Two things deliberately not on this list: queries per second, which nobody acts on, and worker CPU,
which tells you about the warehouse's clients rather than about the warehouse.

---

## Part 18 — Capacity and cost, derived

Every number here comes from Part 1.1.

### 18.1 How many slots

Little's Law — the average number of items in a system equals the arrival rate times the average
time each spends there — gives concurrency directly.

Average during the business window:

```
λ = 1.19 queries/s,  W = 19 s mean duration
L = 1.19 × 19 = 22.6, so about 23 queries running at once
```

During the 09:02 burst:

```
λ = 4.7 queries/s,  W = 19 s
L = 4.7 × 19 = 89.3, so about 90 queries running at once
```

Provisioning exactly 90 slots for a 90-query peak is a trap, because at 100% utilisation the queue
grows without bound on any fluctuation. Target 70% utilisation at peak:

```
90 ÷ 0.70 = 128.6 slots, round to 132
```

Worker pods are 8 vCPU and 32 GB, with a per-slot memory cap of 4 GB:

```
24 GB of slots + 8 GB for the process and OS = 32 GB
32 GB ÷ 4 GB = 6 slots per worker (leaving the 8 GB headroom)
132 slots ÷ 6 = 22 worker pods
```

### 18.2 The uncomfortable utilisation number

```
total execution time per day   = 919,200 s = 255 hours  (Part 1.1)
total slot-hours per day       = 132 slots × 24 h = 3,168 slot-hours
utilisation = 255 ÷ 3,168 = 8.05%
```

Eight percent. You are paying for 22 worker pods around the clock to serve a load that is
concentrated into a few minutes on weekday mornings. That is what provisioning for peak costs, and
pretending otherwise in an interview is worse than owning it.

### 18.3 What happens if you provision for the average instead

Run 6 workers — 36 slots — and see what the 09:02 burst does. During the 60-second burst, 282
queries arrive and the system completes work at:

```
36 slots ÷ 19 s mean = 1.89 completions per second
over 60 s: 113 completions
backlog after the burst = 282 − 113 = 169 queries
```

Then it drains at the completion rate minus the ongoing normal arrival rate:

```
1.89 − 1.19 = 0.70 queries/s of net drain
169 ÷ 0.70 = 241 seconds = 4 minutes to clear
```

So the last dashboard query submitted during the burst — a query that takes 1.8 seconds to run —
starts four minutes after it was submitted. The user experience is a four-minute spinner for a
two-second query, which is the thing Part 14 was also about. Six workers is too few.

### 18.4 Autoscaling is the actual answer

The load is predictable: it spikes at 09:02 on weekdays and at 02:00 nightly. So scale on a
schedule, with a reactive scaler underneath for surprises.

```
08:55–18:00 weekdays:  22 workers  (132 slots)  — covers the burst at 70% utilisation
01:45–04:30 nightly:   10 workers  (60 slots)   — Scheduled Reports, 900 queries, no human waiting
otherwise:              4 workers  (24 slots)   — enough for 23 average concurrency at quiet times
```

Weighted average pods per day:

```
22 × 9.1 h + 10 × 2.75 h + 4 × 12.15 h = 200 + 27.5 + 48.6 = 276 pod-hours/day
276 ÷ 24 = 11.5 pods on average, against 22 provisioned flat
```

Just under half. The scale-up must lead the burst — 08:55, not 09:02 — because a worker pod takes
60–90 seconds to become ready, and a reactive scaler that starts when the queue grows is already
four minutes late by the arithmetic in 18.3.

### 18.5 What it costs

Using AWS `us-east-1` on-demand list prices, rounded; check current prices before reusing these.

**Workers.** `m6i.2xlarge` (8 vCPU, 32 GB) at about $0.384/hour:

```
flat 22 pods:       22 × $0.384 × 730 h = $6,167 / month
autoscaled 11.5:  11.5 × $0.384 × 730 h = $3,224 / month
```

**Query store.** Postgres on `db.r6g.large`, multi-AZ, about $0.48/hour all-in:

```
$0.48 × 730 = $350 / month
```

The workload is 48,000 inserts and a few million small reads per day. This instance is sized for
availability, not for throughput.

**Result store.** From Part 16.2, 1,400 GB at steady state:

PUT count: one manifest per query, plus one part for the 47,000 results that fit in a single part,
plus the extra parts the 182 GB of p99-sized results are split into:

```
manifests:  48,000/day
parts:      48,000 single-part results
          + 182,400 MB ÷ 64 MB = 2,850 extra parts for the large ones
          ≈ 99,000 PUTs/day

storage:  1,400 GB × $0.023                        = $32.20 / month
PUTs:     99,000/day × 30 = 2.97 M × $0.005/1,000  = $14.85 / month
GETs:     ~200,000/day × 30 = 6 M × $0.0004/1,000  =  $2.40 / month
                                             total ≈ $49 / month
```

**Redis, coordinators, and the rest:** roughly $200/month.

```
autoscaled workers   $3,224
query store            $350
result store            $49
everything else        $200
                     -------
                     $3,823 per month
```

### 18.6 The number that should change your priorities

Now put that next to the thing Kestrel exists to schedule. The warehouse executes 255 hours of query
work per day. At a representative $8 per compute-hour:

```
255 h/day × $8 × 30 days = $61,200 per month
```

The entire query service costs about **6% of the compute it schedules**:

```
$3,823 ÷ $61,200 = 6.2%
```

That ratio should redirect where you spend engineering effort. Shaving 20% off the worker fleet
saves $645 a month. Rejecting 5% of queries at admission because they are duplicates of something
already running — which the `sql_fingerprint` from Part 4.3 lets you detect for free — saves:

```
$61,200 × 5% = $3,060 per month
```

Five times more, from a feature that is a lookup on an index you already have. **In a system whose
job is to schedule expensive work, the control plane is not where the money is, and admission
control is worth more than efficiency.** That is the kind of observation that distinguishes a
senior answer from a staff one, and it costs nothing to make — it is just division.

---

## Part 19 — When not to build this

Everything above is a real cost: a second datastore, a state machine, a reaper, a lease protocol, a
fencing discipline, and a client that must handle five states instead of two. Do not pay it unless
you need to.

**If every query finishes in under 5 seconds, stop here.** Make the API synchronous with a hard
server-side deadline below your tightest hop timeout, return `504` past it, and move on. Fernhill
would not have built Kestrel if its p99 were 4 seconds instead of 310.

**If the clients are all servers and never browsers, consider doing less.** A server client can hold
a connection for 10 minutes if you control every hop. The browser, the corporate proxy and the
mobile network are what make Part 0's chain of timeouts unavoidable. A purely internal
service-to-service query API can often get away with a long deadline and a retry.

**If results are always small and always consumed immediately, skip the object store.** Returning
rows inline and keeping them in the query store for an hour is far less machinery. It is Fernhill's
12 GB tail that forces Parts 12 and 13 to exist; without that tail, those two parts are over-design.

**If you are not running untrusted or expensive work, skip the quotas.** Parts 14's caps matter
because one tenant can spend real warehouse money. A single-team internal tool does not need
per-tenant fairness and will be harder to operate with it.

**If nothing has side effects, Part 9 collapses to one line.** `has_side_effects`, the three
classes, the "retry_safe: false" message — all of it exists for 1% of Fernhill's queries. A
read-only query service retries everything, always, and the design gets noticeably simpler.

The honest version of this list: **the only parts that are always required are the durable query
record, the state machine, and the conditional write.** Those three are what make the system
restartable and correct. Everything else is a response to a specific property of a specific
workload, and should be introduced when you can point at the property.

---

## Part 20 — Anti-patterns that show up in design reviews

**Storing results in the query store.** Part 12.1. It makes the control plane's blast radius a
function of the largest result any tenant produces.

**Unconditional writes from workers.** `UPDATE queries SET state = 'SUCCEEDED' WHERE query_id = $1`.
It works in every test and corrupts data the first time a network partition outlives a lease. The
`AND attempt = $2` is the whole of Part 8.

**Deciding retryability from the error.** "It was a timeout, so retry." Part 9.1. Classify the
operation at submission, not the failure at runtime.

**One lease duration for everything, chosen by feel.** If you cannot say what `L/H` is and what it
buys you (Part 7.2), you will eventually pick a lease shorter than your database failover window
and reclaim every running query during a routine failover.

**A `workers` table with `last_seen`.** Part 7.1. It makes liveness a property of the process rather
than of the claim, so a wedged-but-alive worker holds its queries forever.

**Treating cancellation as synchronous.** Returning `200 {"state": "CANCELLED"}` while the warehouse
is still scanning. Part 11 — return `202`, record the request, and let the terminal state be set by
whoever actually gets there.

**Offset pagination over a large result.** `?offset=50000000` on a 192-part result means reading 141
parts to skip them. Part 13.3's cursor is O(1) because the manifest carries row offsets.

**Long-lived presigned URLs.** A 7-day URL is a 7-day credential with no revocation, and it will end
up in a Slack message. Fifteen minutes, re-mintable (Part 12.3).

**No age escalation on a priority queue.** Part 14.3. Strict priority starves the low class
eventually, and it will be on the worst night.

**Reporting one latency number.** Without the queue-wait/execution split (Part 10.1), nobody can
tell a capacity problem from a slow-query problem, and on-call will investigate the wrong system for
the first twenty minutes of every incident.

---

## Part 21 — How to answer this in a 45-minute interview

A suggested allocation, because the failure mode here is spending 30 minutes on the happy path and
never reaching the follow-ups, which are where the signal is.

**Minutes 0–5: ask, then state the numbers you will design against.**

The three clarifying questions the source page names, with the reason each one changes the design:

- *Can queries be retried safely, or do they have side effects?* It decides whether lease expiry can
  trigger an automatic retry at all. (Part 9)
- *Do clients need partial results, progress, or cancellation, or only the final answer?* Partial
  results conflict with retries. (Part 13.4)
- *What retention and access rules apply to completed results?* The result inherits the query's
  permissions, not the table's. (Part 16.1)

Then put a workload on the whiteboard even if the interviewer did not give you one. "Let me assume
50,000 queries a day, p50 under 2 seconds, p99 around 5 minutes, max 40 minutes, results from
kilobytes to about 10 GB, mixed read and write." Everything after this is concrete, and the
interviewer can correct you in one sentence if your assumptions are wrong.

**Minutes 5–12: the core design.** Durable query record, five states, stateless coordinator, pulling
workers, object storage for results. Draw the diagram from Part 3.1. Say explicitly that result
bytes never pass through the coordinator, and give the reason (Part 12.1) rather than just the rule.

**Minutes 12–18: submission and dispatch.** Idempotency key with a unique index. Admission control.
The fast path, with the arithmetic showing it costs about 12 held connections at peak — this is a
good place to show you size things. Dispatch via `FOR UPDATE SKIP LOCKED`, and say why you are *not*
adding a queue at this volume (Part 6.1). Candidates who name a queueing product reflexively are
common; candidates who justify not using one are not.

**Minutes 18–26: failure recovery.** Leases, the `L/H` ratio and what each side of it costs, the
reaper as a single idempotent statement. Then walk two or three rows of Part 15's table.

**Minutes 26–34: the two follow-ups, which is why you saved time.**

*The zombie worker:* the monotonic `attempt` field, every worker write conditional on it, attempt in
the object key so bytes cannot interleave, and the precise statement of what you have bought — at
most once *delivery*, not at most once *execution* (Part 8.4). Then the consequence: that is why
side-effecting queries are never auto-retried.

*Large results to a reconnecting client:* parts plus a manifest with byte and row offsets, presigned
URLs minted per request, HTTP `Range` for byte resumption, an opaque cursor for row pagination, and
the part size justified as "the amount of work I am willing to redo after a disconnect" (Part 13.2).

**Minutes 34–40: limits and operations.** Per-tenant concurrency cap with the three-minutes-versus-
25-minutes trade (Part 14.1). The queue-wait/execution-time split and why it is the most useful
signal you have (Part 17).

**Minutes 40–45: cost and what you would not build.** The 6% ratio from Part 18.6, and the point it
leads to: admission control beats efficiency in a system that schedules expensive work. Then Part
19 — say what you would drop if the p99 were 4 seconds. Knowing when the design is unnecessary is a
stronger signal than knowing how to build it.

**The two sentences to make sure you say**, because they are the ones that separate answers:

> Retryability is a property of the query, not of the failure.

> A lease expiring tells you something about the clock, not about the worker — so every write has to
> be conditional on still owning the query.

---

## What to take away

1. **A query is "long-running" the moment it can outlive the shortest timeout in a chain you do not
   control.** At Fernhill that is a 15-second Envoy route timeout, so a 22-second p90 made the
   service asynchronous whether or not anyone wanted it to be. Find that number before designing.

2. **Separating acceptance from completion is the whole design, and a durable identifier is the
   mechanism.** The query ID is simultaneously the client's handle, the deduplication anchor, the
   authorisation subject, and the result's storage key. Everything else follows from having it.

3. **The query store is the only source of truth, which makes every process restartable.** No
   recovery in Part 15 depends on anything a process remembers. Apply that as a test: find the piece
   of your recovery path that relies on in-memory state, because that is the piece that breaks.

4. **A lease is a statement about time, not about liveness.** `L/H ≥ 4` so that transient blips do
   not reclaim healthy work; `L` small enough that a dead pod does not strand its slots. Fernhill's
   45 s and 10 s survive a 30-second database failover with 15 seconds to spare, which is not a
   coincidence — it is how the numbers were chosen.

5. **Every write a worker makes is conditional on the attempt it was granted.** Four characters of
   SQL, `AND attempt = $2`, turn the zombie-worker race into a no-op. Put the attempt number in the
   object key too, because a fencing token protects only the store that checks it.

6. **That buys at-most-once delivery, not at-most-once execution.** Be precise about the difference.
   It is why `has_side_effects` is computed by parsing the SQL at submission, and why 1% of
   Fernhill's queries are never retried automatically and say so in their error message.

7. **Retryability is a property of the operation, not of the failure.** A connection reset after a
   committed `INSERT` is the most retryable-looking failure there is, and retrying it duplicates 2.1
   million rows.

8. **Result bytes must never be bounded by anything the user chooses.** Parts in object storage, a
   manifest with byte and row offsets, presigned URLs, `Range` for bytes and an opaque cursor for
   rows. The part size is the amount of work you are willing to redo after a disconnect — 64 MB is
   0.5% of a 12 GB result.

9. **Cancellation is a request about delivery, not a command about CPU.** Returning `202` and
   letting the terminal state settle later is the only honest contract, and it costs nothing extra
   because the conditional write that fences zombies also guarantees the cancelled result is never
   delivered.

10. **Size things instead of pattern-matching.** Polling costs 17 requests per second at peak, so
    WebSockets are not needed; dispatch is 16 queries per second, so a message broker is not needed;
    utilisation is 8%, so autoscaling is worth more than tuning. Each of those is one division.

11. **In a system that schedules expensive work, admission control beats efficiency.** Kestrel costs
    6% of the warehouse compute it dispatches, so rejecting 5% of queries at the door saves five
    times more than shrinking the entire worker fleet by a fifth.

12. **Know when not to build it.** Only three pieces are always required: the durable record, the
    state machine, and the conditional write. Leases, fencing, quotas, manifests and cursors are each
    an answer to a specific property of a specific workload. If you cannot point at the property,
    leave the mechanism out.

