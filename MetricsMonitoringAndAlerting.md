# Designing a Metrics Monitoring and Alerting System

**The question this answers.** *Design a metrics monitoring and alerting system similar to Datadog or
Prometheus. Customers send infrastructure and application metrics such as CPU usage, each carrying
tags such as `env:prod`. They build dashboards that query and aggregate those metrics over any time
range, and they configure threshold alerts such as "CPU above 90% for 5 minutes" that notify
PagerDuty, Slack or email. Plan for at least 10 million data points per second across many customer
organisations, and treat availability of ingestion as more important than consistency.* Before
drawing anything, you are expected to state targets for availability, alert latency, dashboard
latency, retention and storage cost.

It is a hard question for a specific reason. Most of the boxes are familiar — a load balancer, a
queue, a database, a notification service — so it is easy to draw a plausible diagram in ten
minutes. The interviewer is not grading the diagram. They are listening for four things that the
diagram hides: whether you know that the number of *series*, not the number of *points*, is what
costs money; whether your alert rules read the database (they should not); what your system does
when a host stops sending data entirely; and whether you know that you cannot average two p99
latencies.

**What this document is.** A complete design, built up from a naive version that breaks, with every
number derived in visible steps. It uses one running system throughout — **Sextant**, the hosted
monitoring service sold by a fictional cloud company called **Halyard** — so that every figure is
about a specific workload. Three of Sextant's customers appear repeatedly: **Orchard Foods**, a
mid-sized grocery delivery company that is a typical customer; **Pellucid Games**, whose engineers
are about to make a one-line change that tries to create 144 million new series an hour; and
**Brightwater Bank**, the largest customer, which pays for stronger guarantees.

---

## How to read this document

The method is the same one used in the other long documents in this repository. Build the naive
thing first. Run it in your head until it breaks. Only then introduce the mechanism that fixes it,
and only after you have felt why it is needed.

Three ideas carry most of the design, and they appear early:

1. **A series, not a point, is the unit of cost.** Points compress to about 1.4 bytes each and are
   cheap to keep on disk. A series is expensive: it has to be named, indexed, and held in memory
   while it is active. Part 2 derives this from the 10-million-points-per-second figure, and Part 17
   shows what happens when one customer's tag creates series faster than the system can hold them.
2. **Alert rules should read the incoming stream, not the database.** If every rule queried storage
   on a timer, alerting would read twelve times more data than the whole platform writes. Part 12
   works that out and moves rule evaluation onto the stream. Part 13 then shows that the stream needs
   a clock of its own — *event time*, measured by the data — so that a slow pipeline delays alerts
   instead of producing false ones.
3. **You can add histograms; you cannot add percentiles.** The p99 (99th percentile) of a set of
   latencies is the value that only 1% of them exceed. The p99 of a fleet is not the average, the
   maximum, or the median of each host's p99. Part 10 shows the numbers and the data structure
   that gives the right answer.

If you are experienced, do not skip Parts 2 and 3. They look elementary, but Parts 12, 14 and 17 —
the parts that decide this interview — are built directly on the arithmetic in them.

Every term is defined the first time it is used. Every number comes from Sextant's workload in
Part 1 and is re-derived where it is used, so you do not have to page back.

---

## Index

- [Part 0 — What you are actually storing: points, series and tags](#part-0--what-you-are-actually-storing-points-series-and-tags)
- [Part 1 — The running system: Sextant at Halyard](#part-1--the-running-system-sextant-at-halyard)
- [Part 2 — From points per second to bytes per day: the arithmetic that chooses the storage](#part-2--from-points-per-second-to-bytes-per-day-the-arithmetic-that-chooses-the-storage)
- [Part 3 — The naive design, and the four things that break it](#part-3--the-naive-design-and-the-four-things-that-break-it)
- [Part 4 — The shape of the system, and why a log sits in the middle](#part-4--the-shape-of-the-system-and-why-a-log-sits-in-the-middle)
- [Part 5 — Collection: what the agent does before data leaves the host](#part-5--collection-what-the-agent-does-before-data-leaves-the-host)
- [Part 6 — Ingestion: the intake, the log, and what "accepted" means](#part-6--ingestion-the-intake-the-log-and-what-accepted-means)
- [Part 7 — Storing points: the head, chunks, and compression](#part-7--storing-points-the-head-chunks-and-compression)
- [Part 8 — Compaction, downsampling and retention: keeping months of data cheap to read](#part-8--compaction-downsampling-and-retention-keeping-months-of-data-cheap-to-read)
- [Part 9 — Querying: from a dashboard panel to a set of chunks](#part-9--querying-from-a-dashboard-panel-to-a-set-of-chunks)
- [Part 10 — Percentiles across 500 hosts: why you cannot average p99s](#part-10--percentiles-across-500-hosts-why-you-cannot-average-p99s)
- [Part 11 — What "CPU above 90% for 5 minutes" actually means](#part-11--what-cpu-above-90-for-5-minutes-actually-means)
- [Part 12 — Evaluate rules on the stream, not against storage](#part-12--evaluate-rules-on-the-stream-not-against-storage)
- [Part 13 — When is a window complete? Event time, watermarks, and the cost of waiting](#part-13--when-is-a-window-complete-event-time-watermarks-and-the-cost-of-waiting)
- [Part 14 — The host that stops reporting](#part-14--the-host-that-stops-reporting)
- [Part 15 — Flapping: an alert that fires and resolves every minute](#part-15--flapping-an-alert-that-fires-and-resolves-every-minute)
- [Part 16 — Exactly one page: duplicate evaluators, rule changes, and the notifier](#part-16--exactly-one-page-duplicate-evaluators-rule-changes-and-the-notifier)
- [Part 17 — Sharding, tenants, and the cardinality explosion](#part-17--sharding-tenants-and-the-cardinality-explosion)
- [Part 18 — Control plane and data plane: what keeps working when configuration is unavailable](#part-18--control-plane-and-data-plane-what-keeps-working-when-configuration-is-unavailable)
- [Part 19 — Running in several Regions, so that losing one does not stop alerting elsewhere](#part-19--running-in-several-regions-so-that-losing-one-does-not-stop-alerting-elsewhere)
- [Part 20 — Failures, end to end: what happens in each case](#part-20--failures-end-to-end-what-happens-in-each-case)
- [Part 21 — Watching the watcher: the signals that tell you Sextant is sick](#part-21--watching-the-watcher-the-signals-that-tell-you-sextant-is-sick)
- [Part 22 — Capacity and cost, derived](#part-22--capacity-and-cost-derived)
- [Part 23 — When not to build this](#part-23--when-not-to-build-this)
- [Part 24 — Anti-patterns that show up in design reviews](#part-24--anti-patterns-that-show-up-in-design-reviews)
- [Part 25 — How to answer this in a 45-minute interview](#part-25--how-to-answer-this-in-a-45-minute-interview)
- [What to take away](#what-to-take-away)

---

## Part 0 — What you are actually storing: points, series and tags

Before any architecture, get the vocabulary exactly right, because the most expensive mistakes in
this system come from blurring two of these words together.

A **data point** (also called a *sample*) is one measurement: a timestamp and a number. "At 14:00:00
UTC the user-mode CPU on host `web-0142` was 42.0%" is a data point. On its own it is 16 bytes: an
8-byte timestamp and an 8-byte floating-point value.

A **metric name** says what was measured: `system.cpu.user`.

**Tags** (Prometheus calls them *labels*) are `key:value` pairs that say *where* or *of what* the
measurement was taken: `host:web-0142`, `env:prod`, `service:checkout`, `region:us-east-1`.

A **series** (short for *time series*) is a metric name together with **one specific combination of
tag values**. This is the word that matters most:

```
system.cpu.user{host:web-0142, env:prod, service:checkout, region:us-east-1}   ← one series
system.cpu.user{host:web-0143, env:prod, service:checkout, region:us-east-1}   ← a different series
```

Every data point belongs to exactly one series. Storage keeps the points of one series together,
in time order, because that is how they are read: "give me this series between 13:00 and 14:00".

The number of distinct series is called **cardinality**. It is the number you will spend most of
this document worrying about, so it is worth seeing how it grows.

Take Orchard Foods. It runs 720 hosts. Each host reports `system.cpu.user` with the four tags
above. How many series is that? It is tempting to multiply: 720 hosts × 2 environments × 40 services
× 3 regions = 172,800. That is wrong. A given host is in exactly one environment, one service and one
region, so those tags do not vary independently of `host`. The real count is **720 series** — one per
host.

Tags only multiply when they vary independently. Orchard's `http.request.count` metric is tagged
with `service` (40 values), `endpoint` (on average 25 per service, so 1,000 service–endpoint pairs),
`status_code` (5 values seen in practice: 200, 201, 400, 404, 500) and `host`. Each endpoint is served
by an average of 18 hosts. So:

```
1,000 service–endpoint pairs × 5 status codes × 18 hosts per endpoint = 90,000 series
```

That one metric has 125 times as many series as CPU, and it is still a perfectly reasonable metric.

Now suppose an engineer adds a `request_id` tag, whose value is different for every request. Every
request now creates a brand-new series that receives exactly one data point and is never seen
again. The series count is no longer a property of your infrastructure; it is the number of
requests you have ever served. Keep this example in mind. It comes back in Part 17 as Pellucid
Games' incident.

Three more terms:

- **Metric types.** A *gauge* is a current level that can go up or down: CPU percentage, queue depth,
  free memory. A *counter* is a running total that only increases (until the process restarts and it
  resets to zero): requests served since start-up. You almost never graph a counter's raw value; you
  graph its *rate* — how fast it is increasing. A *distribution* (or *histogram*) summarises many
  measurements taken during an interval — for example, the latencies of all 2,000 requests a host
  served in the last 10 seconds — so that you can later ask for a percentile. Part 10 is about why
  distributions need their own data structure.
- **Resolution** is how far apart in time the stored points are: 10 seconds, 5 minutes, 1 hour.
  **Retention** is how long they are kept.
- **Downsampling** (or *rollup*) replaces many fine-grained points with a summary. Thirty 10-second
  CPU readings become one 5-minute summary that records their count, sum, minimum and maximum.
  Part 8 explains why those four numbers and not, for example, the average.

---

## Part 1 — The running system: Sextant at Halyard

Halyard is a cloud company. **Sextant** is its hosted monitoring product. Customers install the
**Sextant agent** — a small program — on each host or Kubernetes node. The agent collects metrics
from the operating system and from the applications running beside it, and sends them to Sextant
over HTTPS. Customers then use Sextant's web application to build dashboards and define alert rules,
and Sextant sends alert notifications to PagerDuty, Slack, email, or a webhook.

### 1.1 The workload, in numbers

Everything in this document is derived from the following figures.

**Tenants.** Sextant has **2,400 customer organisations**. In a multi-tenant system each customer is
called a **tenant**: many tenants share the same machines, and the system must keep each tenant's data
private and each tenant's load from hurting the others.

**Agents.** There are **400,000 agents** reporting at any moment. An average agent reports **250
series** — about 60 operating-system series (CPU per core, memory, disk, network) and about 190 from
the applications on that host.

```
400,000 agents × 250 series per agent = 100,000,000 active series
```

An **active series** is one that has received a point recently (Sextant uses "within the last 15
minutes"). This 100 million is the most important number in the design.

**Reporting interval.** Every agent collects and sends every **10 seconds**. So:

```
100,000,000 series ÷ 10 seconds = 10,000,000 points per second
```

This is the "at least 10 million data points per second" in the question. Notice the direction of
the derivation. The question gives you points per second; you have to choose a reporting interval to
turn it into a series count. If agents reported every 60 seconds instead, the same 10 million points
per second would mean 600 million active series — six times as much memory and index, as Part 2
will show. **Always ask what the interval is**, because it changes the hardest number in the design by
a factor of six.

**Peak.** Load is not flat. At the top of every hour, scheduled jobs start across thousands of
customers at once, and short-lived containers launch, report, and exit. The busiest minute measured
in the last quarter was **1.4 times** the daily average:

```
10,000,000 × 1.4 = 14,000,000 points per second at peak
```

**What is on the wire.** An agent's 10-second report contains its 250 points. Each point travels with
its full metric name and tags, because the agent does not know any server-side identifier for the
series. That is about 150 bytes per point before compression:

```
250 points × 150 bytes = 37,500 bytes ≈ 37.5 KB per report, uncompressed
compressed with zstd (a fast, widely used compression algorithm) at about 8:1
                                   ≈ 4.7 KB per report
400,000 agents ÷ 10 seconds        = 40,000 reports per second
40,000 × 4.7 KB                    ≈ 188 MB per second arriving at Sextant
```

The compression ratio is high because the same tag strings repeat within one report: every point
from `web-0142` carries `host:web-0142`.

**Three tenants you will meet again:**

| Tenant | Agents | Active series | Alert rules | Why it matters |
| --- | --- | --- | --- | --- |
| Orchard Foods | 720 | 180,000 | 410 | A typical tenant. Most examples use its checkout service. |
| Pellucid Games | 4,800 | 1,200,000 | 2,900 | Causes the cardinality incident in Part 17. |
| Brightwater Bank | 28,000 | 7,000,000 | 60,000 | Largest tenant (7% of all series). Pays for the multi-Region guarantee in Part 19. |

**Alert rules.** Across all tenants there are **1.2 million alert rules**. A typical rule selects a
group of series — "CPU on every production checkout host" — and the average rule matches **200
series**. Part 12 uses these two numbers to show why rules must not query storage.

**Dashboards.** At the busiest hour, about **60,000 dashboards** are open in browsers, each with an
average of **12 panels** (charts), each refreshing every **60 seconds**:

```
60,000 dashboards × 12 panels ÷ 60 seconds = 12,000 panel queries per second at peak
```

### 1.2 The clarifying questions, and the answers Sextant uses

The question lists five things you should ask before designing. Ask them, but also give your own
answer to each, because the interviewer usually turns the question back to you. Here are Sextant's
answers and the reason each one changes the design.

**1. Do agents push metrics, or does the service scrape (pull) endpoints on customer hosts?**

*Pull* means the monitoring server connects to each target on a schedule and asks for its current
values; Prometheus works this way. *Push* means the target sends its values to the server.

Sextant uses push from the agent to Sextant, and pull inside the host. The reason is reachability: a
hosted service cannot open connections into 400,000 customer machines that sit behind firewalls and
NAT gateways (network address translation, which lets many private machines share one public
address and blocks incoming connections). But the agent itself scrapes the Prometheus-format
endpoints of applications on the same host, so customers whose applications already expose
`/metrics` change nothing. Part 5 covers what pull gives you without any extra work — knowing that a
target is down — and how Sextant gets the same thing with push.

**2. How long is data kept, and at what resolution once it is old?**

Sextant keeps three tiers:

| Tier | Resolution | Retention | Used for |
| --- | --- | --- | --- |
| Raw | 10 seconds | 15 days | Incident investigation, charts of the last few days |
| 5-minute rollups | 5 minutes | 90 days | Charts of weeks to a quarter |
| 1-hour rollups | 1 hour | 15 months | Capacity planning, year-over-year comparison |

Fifteen months, not twelve, so that a customer can compare this December with last December and still
have a few weeks of margin on either side. Part 2 prices each tier and Part 8 builds them.

**3. Does "CPU above 90% for 5 minutes" mean the 5-minute average is above 90%, or every reading is
above 90%? Is it per host or across the fleet?**

These produce different alerts from the same data, so Sextant makes the customer choose explicitly:
the rule says which aggregation (average, minimum, maximum, sum) is applied over the window, and
which tags it is grouped by. Part 11 shows, with real readings, how far apart the choices are.

**4. How late can data arrive, and should a series that stops reporting raise an alert?**

Points can arrive late because an agent's network was down and it is now sending its buffer. Sextant
stores late points (up to an hour late in the normal path, and older through a backfill path) but
**does not let late points trigger alerts**: an alert is a decision made at a moment in time, and
paging someone today about something that happened forty minutes ago is not useful if it has already
recovered. Silence is a different matter. A series that stops reporting is often the most important
signal there is — a crashed host sends no CPU readings at all. Parts 13 and 14 handle both.

**5. How much delay is acceptable between a breach and the page?**

Sextant's answer is **45 seconds at the 99th percentile**, measured from the timestamp of the reading
that makes the rule true to the moment Sextant hands the notification to PagerDuty, Slack or the
email service. What happens after the handoff — PagerDuty phoning someone — is outside Sextant's
control and is not counted. Part 13 builds the 45 seconds up from its parts.

### 1.3 What Sextant promises

Write the non-functional requirements down as numbers before designing, because every mechanism
later exists to keep one of them.

1. **Ingestion availability: 99.99% of minutes.** In a 30.4-day month that is
   `43,776 minutes × 0.0001 = 4.4 minutes` in which Sextant may refuse writes. During those minutes the
   agent buffers to local disk, so a refusal delays data rather than losing it.
2. **Accepted means durable.** Once Sextant returns success for a report, those points will be
   stored, even if every storage machine restarts.
3. **Freshness: a point is visible on dashboards within 15 seconds (p99)** of the agent sending it.
4. **Alert latency: 45 seconds (p99)**, as defined above. **Alert evaluation availability: 99.99%.**
5. **Dashboard latency: p95 under 1 second** for time ranges up to 24 hours, and **p95 under 3
   seconds** for ranges up to 15 months.
6. **Retention:** the three tiers in the table above.
7. **Cost: under $0.003 per active series per month**, all-in, at design scale. Part 22 derives that
   Sextant lands at about $0.0023.
8. **Isolation:** no tenant can degrade another tenant's ingestion or alerting by anything it sends.

And one promise Sextant explicitly does **not** make: **reads are not strongly consistent.** A dashboard
may be missing the newest few seconds of data, and two people loading the same chart a second apart
may see slightly different right-hand edges. This is what "availability over consistency" means in
practice for a monitoring system. A monitoring system that refuses to accept data because it cannot
guarantee a consistent read is failing at the one job that matters most during an outage.

---

## Part 2 — From points per second to bytes per day: the arithmetic that chooses the storage

The question's first hint is to convert the ingest rate into active series and bytes per day before
choosing storage. Do it, because the result is not what most people expect, and it decides where the
engineering effort goes.

### 2.1 How many points a day, and how many bytes uncompressed

```
10,000,000 points per second × 86,400 seconds per day = 864,000,000,000 points per day
                                                       = 864 billion points per day
```

At 16 bytes per point (8-byte timestamp, 8-byte value), stored with no compression and no overhead:

```
864,000,000,000 × 16 bytes = 13,824,000,000,000 bytes ≈ 13.8 TB per day
```

That is already the best case for an uncompressed store, because it ignores the series identity
entirely. Put the same data in an ordinary relational table, one row per point, and each row costs
far more than 16 bytes. Part 3 works out how much more.

### 2.2 How many bytes compressed

Metric data compresses extremely well, for two reasons that Part 7 explains in detail:

- **Timestamps are regular.** An agent on a 10-second schedule produces timestamps 10 seconds apart,
  so the difference between consecutive gaps is almost always zero, which can be stored in one bit.
- **Values change slowly.** CPU at 42.0% is usually followed by something close to 42.0%, and the
  two numbers share most of their binary representation.

Facebook's Gorilla paper (2015), which introduced the compression scheme most time-series databases
now use, measured an average of **1.37 bytes per point** on production data. Sextant measures about
1.4 bytes on its own mix, so:

```
864,000,000,000 points × 1.4 bytes = 1,209,600,000,000 bytes ≈ 1.21 TB per day
```

That is an 11.4-fold reduction from the 13.8 TB of the bare uncompressed format.

### 2.3 What each retention tier costs to store

**Raw tier, 15 days:**

```
1.21 TB per day × 15 days = 18.1 TB
```

**5-minute tier, 90 days.** Each 5-minute rollup stores four numbers per series — count, sum,
minimum, maximum (Part 8 explains why these four). Rollup values compress less well than raw
readings: the count is nearly constant and costs almost nothing, the minimum and maximum behave like
raw readings at about 1.5 bytes each, and the sum has many changing digits at about 5 bytes. That
averages to roughly 2 bytes per stored value.

```
5-minute windows per day      = 86,400 ÷ 300            = 288
rollups per day               = 100,000,000 series × 288 = 28,800,000,000
bytes per day                 = 28,800,000,000 × 4 values × 2 bytes = 230.4 GB
for 90 days                   = 230.4 GB × 90 = 20.7 TB
```

**1-hour tier, 15 months (456 days):**

```
rollups per day = 100,000,000 × 24 = 2,400,000,000
bytes per day   = 2,400,000,000 × 4 × 2 bytes = 19.2 GB
for 456 days    = 19.2 GB × 456 = 8.76 TB
```

**Total:**

```
18.1 TB + 20.7 TB + 8.76 TB ≈ 47.6 TB
```

Sextant keeps these files in object storage (Amazon S3 in Halyard's case), which costs about $0.023
per GB per month and already stores each object redundantly across several data centres:

```
47,600 GB × $0.023 = $1,095 per month
```

Stop and look at that number. **The entire 15-month history of a 10-million-point-per-second
platform costs about $1,100 a month to store.** Part 22 shows that Sextant's total bill is about
$230,000 a month, so the stored samples are under half a percent of it.

Two things follow. First, storage cost is not why you downsample. If Sextant kept raw 10-second data
for the full 15 months it would hold `1.21 TB × 456 = 552 TB`, which costs `552,000 GB × $0.023 =
$12,700` a month — more, but still small. Part 9 shows that the real reason for downsampling is query
speed: a 13-month chart over raw data has to read 1.7 billion points. Second, if the bytes are cheap,
something else must be expensive. That is the next calculation.

### 2.4 What it costs to keep a series active

Recent data cannot live only in object storage. The newest points have to be appended somewhere
quickly, compressed as they arrive, and be queryable within seconds. So every time-series database
keeps a **head**: an in-memory structure holding the most recent couple of hours of every active
series. Part 7 describes it. Here is what one series costs in the head.

| What the head holds for one series | Approximate bytes |
| --- | --- |
| About 3 hours of compressed points: `1,080 points × 1.4 bytes` | 1,500 |
| The series' tags (shared strings stored once, plus references to them) and its entries in the tag index | 800 |
| The series' own structure, the open chunk being written to, locks, hash-map entries and allocator waste | 1,700 |
| **Live memory per series** | **about 4,000** |

Sextant's storage servers are written in Go, a garbage-collected language. A garbage-collected
program needs spare memory beyond the data it is actually using — with Go's default setting, the
heap is allowed to grow to about twice the live data before the collector reclaims it. So the
planning figure is:

```
4,000 bytes live × 2 for garbage-collector headroom ≈ 8 KB per series
```

Each series is held by **two** storage servers, so that losing one does not make recent data
unreadable (Part 7 explains why two and not three). So:

```
100,000,000 series × 2 copies × 8 KB = 1,600,000,000 KB = 1.6 TB of RAM
```

That 1.6 TB of memory is the hard part of the system, and it scales with one thing only: **how many
series are active.** It does not care how many points each series receives. Double the reporting
interval to 20 seconds and you halve points per second but the head memory barely changes. Add a tag
that doubles the series count and the memory doubles even if the points per second stay the same.

### 2.5 What the arithmetic tells you to design for

Three conclusions come out of the last four sections, and they set the priorities for the rest of the
document:

1. **Samples on disk are cheap.** With good compression, 15 months of history is about 48 TB and
   about $1,100 a month. You do not need an exotic storage system for the old data; you need a sensible
   file format in object storage.
2. **Active series are expensive.** They cost memory (1.6 TB), index work, and — Part 17 — they are
   the thing a misbehaving tenant can multiply by a thousand in a minute.
3. **Therefore the most important limit Sextant enforces is a limit on series, not on points.** A
   points-per-second limit would not even notice the incident in Part 17, because the points per
   second barely change.

---

## Part 3 — The naive design, and the four things that break it

Start with the version a reasonable engineer builds first, because its failures motivate every later
piece.

```sql
CREATE TABLE points (
    series_id  BIGINT           NOT NULL,   -- refers to a series table holding name + tags
    ts         TIMESTAMPTZ      NOT NULL,
    value      DOUBLE PRECISION NOT NULL,
    PRIMARY KEY (series_id, ts)
);
```

Agents `POST` their points to an API server, which inserts them. Dashboards run `SELECT` queries.
Every minute, a scheduled job loops over every alert rule and runs its query, and if the result
crosses the threshold it calls PagerDuty.

This works for one team with fifty hosts. It fails at Sextant's scale in four separate ways, and it is
worth separating them because each one points at a different part of the solution.

### 3.1 It cannot absorb the write rate

Ten million rows per second is ten million index insertions per second into a B-tree (the sorted tree
structure a relational database uses for its primary key). Because `series_id` values arrive in no
useful order, those insertions land on random pages all over the index. A well-tuned PostgreSQL server
using batched `COPY` might sustain around 300,000 rows per second into a table like this. So:

```
10,000,000 ÷ 300,000 ≈ 34 primary database servers, before replicas, at average load
14,000,000 ÷ 300,000 ≈ 47 at peak
```

That is possible to build, but every one of those servers is doing work that a purpose-built format
avoids entirely: maintaining a general-purpose index over data that is only ever appended.

### 3.2 It stores each point at about 60 times the size it needs

Count the bytes in one row. PostgreSQL stores a 23-byte header on every row (padded to 24), plus a
4-byte pointer to it within the page. The data itself is three 8-byte columns, so 24 bytes. The
primary-key index holds another copy of `(series_id, ts)` — 16 bytes plus an 8-byte index-entry
header and a 4-byte pointer, about 32 bytes once you allow for pages not being completely full. In
total:

```
24 + 4 + 24 + 32 ≈ 85 bytes per point
864,000,000,000 points × 85 bytes ≈ 73 TB per day
```

Compare that with the 1.21 TB per day from Part 2.2: the relational table is about 60 times larger,
and it would hold only the raw tier. Fifteen days of it is over a petabyte.

### 3.3 The alert job reads more data than the whole platform writes

This is the failure people do not see coming, and it is the one the interviewer's second hint is
pointing at. Count the reads the alert job makes.

```
1,200,000 rules evaluated once every 60 seconds      = 20,000 queries per second
each reads 5 minutes of data for 200 series:
   200 series × 30 points (5 minutes at 10 seconds)   = 6,000 points per query
20,000 queries × 6,000 points                        = 120,000,000 points read per second
```

The platform writes 10 million points per second. **The alert job reads 120 million — twelve times
as much — and it reads them from the freshest, busiest data, which lives on the same machines that
are absorbing the writes.** For comparison, dashboards generate 12,000 panel queries per second at
peak, so the alerts would be nearly twice the dashboard query load even before you make them fast.

And they need to be fast. Evaluating once a minute means a breach can wait up to 60 seconds before
the job even looks at it, which by itself breaks the 45-second promise. Evaluate every 10 seconds
instead and the load is six times worse:

```
120,000,000 × 6 = 720,000,000 points read per second — 72 times the write rate
```

Part 12 removes this load entirely by asking the question the hint asks: does a rule need to read
storage at all?

### 3.4 One tenant's tag can fill the database

When Pellucid Games adds a `request_id` tag, every request creates a new row in the series table and
a new key range in the points index. At 40,000 requests per second, the series table grows by 144
million rows an hour — more than the entire platform's 100 million active series. Nothing in the naive
design notices, and nothing limits it, until the database runs out of disk or the series table's own
index stops fitting in memory and every insert, for every tenant, slows down. Part 17 contains this.

### 3.5 What about "just run Prometheus"?

The natural objection is that Prometheus already solves most of this, and it is worth being precise
about what it solves and what it does not.

Prometheus is a single server. It scrapes (pulls from) its targets, stores their points in a local
time-series database that is very efficient — the head-plus-blocks design Part 7 describes is
essentially Prometheus's — and evaluates alert rules against that local database, sending firing
alerts to a separate program called Alertmanager, which groups, deduplicates and routes them. A
single Prometheus server comfortably handles a few million active series.

What it does not give Sextant:

- **Scale beyond one machine.** 100 million series do not fit on one server. Prometheus has no
  built-in way to spread one logical database across many machines.
- **Multi-tenancy.** It has no concept of tenants, per-tenant limits, or isolation between them.
- **Reachability.** Pull requires the server to reach the targets; Sextant cannot reach customer hosts.
- **Long retention.** It stores data on local disk. Fifteen months for 100 million series is not a
  local-disk problem.
- **Alerting isolated from storage.** Its rules query its own database, which is fine at one server's
  scale and is exactly the 12-fold read problem from Part 3.3 at Sextant's.

So the honest summary is that **Sextant keeps Prometheus's storage format and query semantics, and
changes almost everything around them**: it cuts the database into shards, puts a durable log in front
of it, moves old data to object storage, and moves rule evaluation off the storage machines. Open-source
systems such as Cortex, Grafana Mimir and Thanos made the same choices for the same reasons, and you
can name them in an interview as evidence that the shape is proven.

---

## Part 4 — The shape of the system, and why a log sits in the middle

Here is the whole design on one page. Every later part zooms into one region of this picture.

```mermaid
flowchart LR
    subgraph HOST["Customer host"]
        APP["Applications<br/>metrics endpoints, StatsD"]
        AG["Sextant agent<br/>collect, aggregate,<br/>buffer, compress"]
        APP --> AG
    end

    subgraph REGION["One Sextant Region"]
        IN["Intake<br/>stateless: authenticate,<br/>validate, limit, shard"]
        LOG[("Log<br/>Kafka, 1,024 partitions,<br/>12 hours retained")]
        ING["Ingesters<br/>64 machines in 32 pairs,<br/>in-memory head"]
        OBJ[("Object storage<br/>immutable blocks")]
        CMP["Compactor<br/>merge, deduplicate,<br/>downsample, expire"]
        SG["Store gateways<br/>read old blocks"]
        QF["Query frontend<br/>split, cache, queue"]
        QR["Queriers"]
        EV["Rule evaluators<br/>two replicas per partition"]
        AS[("Alert state store")]
        NT["Notifier<br/>group, silence,<br/>route, retry"]
        CP["Control plane<br/>tenants, limits, rules,<br/>dashboards, channels"]
    end

    EXT["PagerDuty, Slack,<br/>email, webhooks"]
    UI["Dashboards in<br/>the browser"]

    AG -->|"1 HTTPS report every 10 s"| IN
    IN -->|"2 append, acknowledge after<br/>2 of 3 replicas have it"| LOG
    LOG -->|"3a consume"| ING
    ING -->|"4 upload a block<br/>every 2 hours"| OBJ
    CMP <-->|"5 rewrite blocks"| OBJ
    LOG -->|"3b consume"| EV
    EV -->|"6 state transitions"| AS
    AS -->|"7 committed transitions"| NT
    NT -->|"8 deliver"| EXT
    UI -->|"9 panel query"| QF
    QF --> QR
    QR -->|"10a last 3 hours"| ING
    QR -->|"10b older"| SG
    SG --> OBJ
    CP -.->|"config snapshots"| IN
    CP -.->|"rule changes, through the log"| EV
    CP -.->|"channels, silences"| NT
```

Read the numbered arrows in order:

1. The **agent** sends a compressed report of about 250 points every 10 seconds.
2. The **intake** — a fleet of identical, stateless servers — checks the API key, validates the
   points, enforces the tenant's limits, decides which log partition each series belongs to, and
   appends the points to the **log**. It answers the agent "accepted" only once two of the three copies
   of the log have the data.
3. Two independent groups of programs read the log: the **ingesters**, which build the queryable
   database (3a), and the **rule evaluators**, which decide whether alerts should fire (3b). Neither
   waits for the other.
4. Every two hours each ingester writes what it holds into an immutable file set called a **block** and
   uploads it to **object storage**.
5. The **compactor** later merges small blocks into large ones, removes duplicate copies, builds the
   5-minute and 1-hour rollups, and deletes data past its retention.
6. The evaluators record alert **state transitions** — "this host's CPU rule went from OK to FIRING" —
   in the **alert state store**.
7. and 8. The **notifier** reads committed transitions and delivers them to PagerDuty, Slack, email
   or webhooks, applying grouping, silences and retries.
9. and 10. Dashboard queries go through a **query frontend**, which splits and caches them, to
   **queriers**, which fetch recent data from the ingesters and older data from **store gateways** that
   read blocks in object storage.

The dotted lines are the **control plane** — the part of the system that holds configuration:
tenants, API keys, limits, alert rules, dashboards, notification channels. Everything else is the
**data plane**, which moves and stores the metrics themselves. The dotted lines are dotted for a
reason: the data plane keeps running on its last copy of the configuration if the control plane is
down. Part 18 is about that rule.

### 4.1 Why the log is in the middle

The single most consequential decision in the picture is that the intake writes to a durable log and
not directly to the storage machines. There are four reasons, and each one maps to a requirement.

**It separates "accepted" from "stored".** The question says ingestion availability matters more
than consistency. With a log in the middle, the intake's ability to accept data depends only on the
log being writable. If ingesters are restarting, if object storage is slow, if the compactor is a day
behind, the intake still accepts every report. Storage catches up from the log when it can. Without
the log, the intake would have to wait for the storage machines, and every storage problem would
become an ingestion outage — which is exactly the moment, during an incident, when customers most
need their data accepted.

**It lets alerting and storage consume the same data independently.** Two groups read every point,
for different purposes and at different speeds. If the ingesters fall behind because a heavy query is
using their CPU, the evaluators do not notice. This is what makes Part 12's design possible.

**It is the recovery mechanism.** An ingester that crashes rebuilds its memory by re-reading the log
from the last point it had safely uploaded. It does not need a write-ahead log of its own (a
write-ahead log is a local file a database appends every change to before applying it, so it can
recover after a crash). The shared log already is one.

**It absorbs bursts.** At the 14-million-point peak, consumers that are momentarily slower than the
incoming rate simply fall a few seconds behind and catch up when the burst passes, instead of pushing
back on the agents.

### 4.2 What the log costs you

Be honest about the price, because an interviewer will ask:

- **Another large distributed system to run.** Part 6.6 sizes it at 18 brokers holding 32 TB.
- **Money moving between data centres.** Kafka replicates each write to other availability zones (an
  *availability zone* is one of the separate data centres inside a cloud **Region**, and a Region is a
  geographic area such as us-east-1 in northern Virginia). Part 22 shows that
  this cross-zone traffic costs about as much as the Kafka machines themselves.
- **A few tens of milliseconds of extra write latency.** Irrelevant against a 15-second freshness
  target.
- **The intake can no longer reject a point for a reason only storage knows.** The intake cannot cheaply
  tell whether a series is new — only the ingester holding it knows. Part 17 shows how limits work
  anyway.

Grafana Mimir's newer "ingest storage" architecture places a Kafka-compatible log between its
write front end and its ingesters for these same reasons, which is a useful thing to know if an
interviewer asks whether anyone runs this shape in practice.

---

## Part 5 — Collection: what the agent does before data leaves the host

The agent is part of the system, and a surprising amount of the design's efficiency is decided there.

### 5.1 Push from the agent, pull inside the host

Part 1.2 settled the direction: the agent pushes to Sextant because Sextant cannot reach customer
hosts. Inside the host, the agent pulls — it scrapes applications' Prometheus-format endpoints, reads
operating-system counters from `/proc`, and listens for StatsD packets (a simple text protocol over
UDP that applications use to fire off "increment this counter" messages without waiting for a reply).

There is one real advantage of pull that you must not lose by choosing push. **With pull, the server
knows when a target is down**, because the scrape fails. Prometheus records this as a series called
`up` whose value is 1 when the scrape worked and 0 when it did not. With push, a dead host simply
stops sending, and silence looks exactly like a host with nothing to say.

Sextant recovers this in two ways. The agent sends a heartbeat series, `agent.up`, with the value 1 in
every report, so a host that stops reporting is a series that stops receiving points — something the
evaluators can detect (Part 14). And the agent reports the result of every local scrape as
`sextant.scrape.up{target:...}`, so an application that has crashed on a host that is still alive
shows up as a 0, exactly as it would with Prometheus.

### 5.2 Aggregating locally so that rate does not become volume

Orchard Foods' checkout service increments a StatsD counter, `checkout.items_scanned`, about 5,000
times per second on each host. If each increment became a data point, that one counter would be
5,000 points per second per host. Instead the agent adds up the increments it receives during each
10-second interval and sends one point: "50,000 items scanned between 14:00:00 and 14:00:10".

```
without local aggregation:  5,000 points per second per host
with local aggregation:     1 point per 10 seconds = 0.1 points per second per host
reduction:                  50,000 times
```

The same applies to latency measurements. The checkout service records the duration of each of its
roughly 200 requests per second. The agent does not send 2,000 individual durations every 10 seconds;
it folds them into a compact summary of their distribution, called a **sketch**, and sends one sketch
per 10 seconds. Part 10 explains why the sketch has to be a particular kind of structure, and what it
costs.

This is why "10 million points per second" is a manageable number. The raw event rate on customer
hosts is several orders of magnitude higher; the agent turns events into one point per series per
interval before anything crosses the network.

### 5.3 Stamping time at the source

The agent stamps every point with the time it **collected** the value, not the time it sent the
report, and Sextant never replaces that timestamp with the time the report arrived. Two later
mechanisms depend on this:

- **Retries are harmless** (Part 6.5). A report sent twice contains the same points with the same
  timestamps, so the second copy changes nothing.
- **Alert windows are measured in the data's own time** (Part 13), so a report delayed by a slow
  network still lands in the 10-second interval it describes.

The weakness is that the agent's clock can be wrong. Part 6.2 handles that at the intake.

### 5.4 Buffering, so that a refused write is delayed rather than lost

The agent keeps a disk buffer, 64 MB by default. When Sextant is unreachable or answers with an error,
reports go to the buffer and are sent later. How long does 64 MB last for a typical host?

```
one report ≈ 4.7 KB compressed
64 MB ÷ 4.7 KB ≈ 13,600 reports
13,600 reports × 10 seconds = 136,000 seconds ≈ 38 hours
```

So an agent can survive more than a day and a half of not being able to reach Sextant without losing
anything. In practice the buffer exists for the host's network failing, not Sextant's, and that is the
case that matters for the 99.99% ingestion promise in Part 1.3: Sextant's own 4.4 minutes a month of
allowed refusal costs customers nothing but delay.

### 5.5 Coming back after an outage without overwhelming the intake

Suppose Sextant's intake is unavailable for 10 minutes. When it comes back, 400,000 agents each hold
60 buffered reports. If every agent immediately sent its whole buffer, the intake would receive:

```
backlog = 10 minutes × 60 seconds × 10,000,000 points per second = 6,000,000,000 points
```

on top of the normal 10 million per second, all in the first few seconds. That is a **thundering
herd**: a crowd of clients that were all waiting for the same thing and all rush at it the moment it
becomes available, overwhelming it and often making it fail again. Two rules stop it.

**Newest first.** On reconnecting, the agent sends its live report first and only then works through
the buffer. Live data — the data alerts are evaluated on — resumes within one interval, and history
fills in behind it.

**The server sets the pace of the backlog.** Every intake response carries a header saying how many
buffered reports the agent may send along with its next live one. The intake computes that from its
own spare capacity. Sextant's intake is provisioned for 21 million points per second (Part 22 shows
why) and the ingesters for about 18.7 million, so at average load there are several million points per
second to spare. Sextant grants backlog at 4 million points per second:

```
6,000,000,000 backlog points ÷ 4,000,000 per second = 1,500 seconds = 25 minutes to drain
```

Twenty-five minutes for history to be complete, with live data flowing normally the whole time, is a
much better outcome than a second outage caused by the recovery from the first.

When an agent's connection fails, it retries after a delay that doubles each time (exponential
backoff) and is chosen at random between zero and that doubled value (full jitter). The randomness is
what matters: without it, 400,000 agents that failed at the same second would retry at the same second.

---

## Part 6 — Ingestion: the intake, the log, and what "accepted" means

### 6.1 What the intake does with one report

Follow one report from Orchard Foods' host `web-0142` through an intake server.

1. **Authenticate.** The report carries an API key. The intake looks it up in a local in-memory copy
   of the key table (refreshed from the control plane every 10 seconds) and learns that it belongs to
   tenant `orchard-foods`. No database call happens on this path.
2. **Correct the clock** if the agent's clock is wrong (Part 6.2).
3. **Validate.** Each series may have at most 32 tags, each tag key at most 100 characters, each value
   at most 200, and timestamps must be no more than 10 minutes in the future and no more than 1 hour in
   the past (older points go to the backfill path in Part 7.8). Invalid points are dropped and counted;
   valid points in the same report are still accepted.
4. **Rate-limit.** The intake checks the tenant's points-per-second allowance using a **token bucket**:
   an allowance that refills at a fixed rate (for Orchard, 25,000 points per second) and can hold a
   limited burst (Orchard's: 10 seconds' worth). Each point spends one token; a report that would
   overdraw the bucket is refused with HTTP 429 and the agent buffers it.
5. **Compute the series key and partition** (Part 6.3).
6. **Re-batch** the points by destination partition, compress each batch, and append it to the log.
7. **Acknowledge** once the log confirms (Part 6.4).

Notice what is absent: the intake does not look anything up per series. It never asks "is this series
new?", because answering that would mean a lookup into a table of 100 million series on every point.
That question is answered later, by the ingester that holds the series in memory.

### 6.2 Correcting the agent's clock

Part 13 builds alert evaluation on the timestamps in the data, so a host whose clock is wrong is a real
problem. If `web-0142`'s clock runs 5 minutes slow, every point it sends appears to be 5 minutes old on
arrival, and alerting will treat all of them as late and ignore them. If the clock runs 5 minutes fast,
its points claim to come from the future, which (Part 13.4) could make every other host's points look
late.

The fix borrows the idea behind network time synchronisation. The agent includes, in each report, the
time on its own clock at the moment it sent the report. The intake compares that with its own clock:

```
skew = intake receive time − agent's stated send time
     = 14:05:00.4 − 14:00:00.1 = 300.3 seconds  (the agent's clock is about 5 minutes slow)
```

The network delay is part of that number, but network delay is milliseconds, not minutes. If the
absolute skew exceeds 5 seconds, the intake shifts every timestamp in the report by the skew before
writing it to the log, and records the correction in a series the tenant can see,
`sextant.agent.clock_skew_seconds{host:web-0142}`. The customer's data stays usable and the customer
learns that a host's clock needs fixing.

### 6.3 Choosing a partition: every point of a series must go to the same place

The intake computes a **series key** by hashing the tenant, the metric name, and the tags sorted by key:

```
series_key = hash64("orchard-foods" | "system.cpu.user" |
                    "env:prod,host:web-0142,region:us-east-1,service:checkout")
           = 0x9c41e2a07d3b5f18
```

Sorting matters: an agent that sends `host` before `env` in one report and after it in the next must
still produce the same key, or one series becomes two.

The key then chooses a log partition. A Kafka **partition** is one ordered, append-only sequence of
records; a topic is split into many partitions so that different machines can write and read them in
parallel. Sextant's metrics topic has 1,024 partitions. The rule that cannot be broken is: **all points
of one series always go to the same partition.** The ingester consuming that partition then holds the
complete series, and the evaluator consuming it sees every point the series receives. If a series' points
were spread over partitions, no single machine would have the whole series, and both storage and
alerting would have to reassemble it.

Which partition? Not simply `series_key mod 1,024`, because that would spread every tenant over every
partition, and one tenant's problem would become everyone's. Instead each tenant is assigned its own
small, randomly chosen subset of the partitions — Orchard Foods gets the partitions behind 4 of the 32
ingester pairs — and the series key chooses among only those. This is called **shuffle sharding**, and
Part 17 works out how much protection it buys.

### 6.4 When Sextant says "accepted"

The intake sends the agent its success response only after the log has the batch on **two of its three
replicas**. In Kafka terms, the intake writes with `acks=all`, and the topic is configured with
`min.insync.replicas=2`, which means a write succeeds once the partition's leader and at least one
follower have it.

Why not acknowledge sooner — as soon as the intake has the report in memory? Because the intake is
stateless and can be killed at any moment by a deploy or a crash, and every report it had acknowledged
but not yet written would be lost. That would break promise 2 in Part 1.3.

Why not acknowledge later — after an ingester has stored the points? Because then ingestion
availability would depend on ingester health, which is exactly what the log was introduced to avoid.

What if a partition is temporarily unwritable, for example while Kafka elects a new leader for it after
a broker fails (this normally takes a few seconds)? The intake returns HTTP 503 for the affected
points, and the agent buffers and retries them. The intake must **not** write them to a different
partition to keep things moving, because that would split the series (Part 6.3). A few seconds of delay
is the honest price of keeping each series in one place.

### 6.5 Why duplicate points are harmless

Agents retry. A report can be sent, written to the log, and then the acknowledgement lost on its way
back to the agent, which therefore sends the report again. Now the log contains the same points twice.

This costs nothing, because a data point is identified by its series and its timestamp. When the
ingester appends `(web-0142 CPU, 14:00:00, 42.0)` and it already has a point for that series at
14:00:00 with the value 42.0, it does nothing. The operation is **idempotent**: doing it twice has the
same effect as doing it once.

This works only because the agent stamps the time (Part 5.3). If the intake stamped points with its own
receive time, the retried report would arrive 3 seconds later and produce a second point, at 14:00:03,
with the same value — a real duplicate that would distort averages and counts. It is one of the rare
cases in distributed systems where you get exactly-once results without building any extra mechanism,
simply by choosing where the timestamp comes from.

### 6.6 How big the log is

The intake re-batches points by partition and compresses each batch. Batches for one partition contain
points from many hosts, so they compress less well than an agent's own report; Sextant measures about
25 bytes per point in the log.

```
throughput, average: 10,000,000 points × 25 bytes = 250 MB per second
throughput, peak:    14,000,000 points × 25 bytes = 350 MB per second
per partition:       10,000,000 ÷ 1,024 = 9,766 points per second ≈ 244 KB per second
```

A quarter of a megabyte per second per partition is light; partitions could carry far more. Sextant
uses 1,024 so that work can be spread finely across 32 ingester pairs and many evaluators, and so that
shuffle sharding has many partitions to choose from.

**How long to keep it.** The log is the recovery source for every consumer, so it must hold data for
longer than the longest recovery that replays it. An ingester that has lost its memory replays up to 3
hours (Part 7.7). The bigger risk is slower: if uploads to object storage fail overnight, the ingesters
cannot safely discard anything, and the log is the only other copy. Sextant keeps **12 hours**:

```
250 MB per second × 43,200 seconds = 10.8 TB per copy
× 3 replicas                       = 32.4 TB on disk
```

Spread across 18 brokers (the servers that store Kafka partitions), six in each of three zones, that is
1.8 TB per broker, and at peak each broker writes about `350 MB × 3 ÷ 18 ≈ 58 MB per second`, well within
what a broker with local NVMe disks (fast solid-state drives attached directly to the server) handles.

---

## Part 7 — Storing points: the head, chunks, and compression

### 7.1 What an ingester does with each point

Each ingester consumes 32 of the 1,024 partitions. For each point it reads, it:

1. looks up the series key in an in-memory hash map;
2. if the series is not there, **creates** it: allocates a small integer called the *series reference*,
   stores the tags, and adds the series to the tag index (Part 7.4) — this is the expensive step, and the
   one Part 17's limits guard;
3. appends the timestamp and value to the series' open **chunk**, compressing as it goes.

All of this lives in the **head**, the in-memory part of the database, which holds roughly the last 2 to
3 hours of every active series on that ingester.

### 7.2 How a point becomes 1.4 bytes

Part 2.2 relied on two observations: timestamps are regular and values change slowly. Here is the
compression that exploits them, worked through with real bits. It is the scheme from the Gorilla paper,
which Prometheus and most of its descendants use.

**Timestamps: store the change in the gap.** Here are five CPU readings from `web-0142`, starting at
14:00:00 UTC on 3 December 2026, which is Unix time (seconds since 1 January 1970) 1,796,306,400:

| Reading | Timestamp | Gap since previous | Change in gap |
| --- | --- | --- | --- |
| 1 | 1,796,306,400 | — | — |
| 2 | 1,796,306,410 | 10 | — |
| 3 | 1,796,306,420 | 10 | 0 |
| 4 | 1,796,306,431 | 11 | +1 |
| 5 | 1,796,306,441 | 10 | −1 |

The first timestamp is stored in full and the first gap in a small fixed number of bits. After that,
only the change in the gap is stored, using a code where small numbers take few bits:

- a change of 0 is written as the single bit `0`;
- a change between −63 and +64 is written as `10` followed by 7 bits — 9 bits in total;
- larger changes use progressively longer codes.

So reading 3 costs **1 bit**, and readings 4 and 5, where the host's timer jittered by a second, cost
**9 bits** each. An agent on a steady timer produces a change of 0 almost every time; the Gorilla paper
found that 96% of timestamps compressed to that single bit.

**Values: store only the bits that changed.** A floating-point number is 64 bits: a sign bit, 11
exponent bits, and 52 bits of fraction. Similar numbers share most of those bits. The scheme XORs each
value with the previous one — XOR produces a 1 only in bit positions where the two numbers differ — and
stores only the stretch of bits between the first and last 1.

Take four CPU readings, 42.0, 42.5, 42.5, 43.0, written in hexadecimal:

```
42.0 = 0x4045000000000000
42.5 = 0x4045400000000000
43.0 = 0x4045800000000000
```

- **42.5 after 42.0.** `0x4045000000000000 XOR 0x4045400000000000 = 0x0000400000000000`. That is a
  single 1 bit, at position 46 counting from the right. It has 17 zero bits before it and 46 after it.
  The encoding is: `1` (the value changed), `1` (here is a new position window), 5 bits giving the
  count of leading zeros (17), 6 bits giving the length of the meaningful part (1), and the meaningful
  bit itself. **2 + 5 + 6 + 1 = 14 bits** instead of 64.
- **42.5 after 42.5.** The XOR is zero. Stored as the single bit `0`. **1 bit.**
- **43.0 after 42.5.** `0x4045400000000000 XOR 0x4045800000000000 = 0x0000C00000000000`, two 1 bits at
  positions 47 and 46. The meaningful part now starts one bit further left than the previous window
  allowed, so a new window is written: **2 + 5 + 6 + 2 = 15 bits.** (If it had fitted inside the previous
  window, the encoding would have been `10` plus just the window's bits.)

Add the timestamps and values together and a typical reading costs between a few bits and a couple of
bytes, averaging about 1.4 bytes. Counters, which increase steadily, and gauges that often repeat the
same value (free disk space, a `1` for "up") compress even better than CPU.

### 7.3 Chunks, and why they hold 120 points

The compression above is sequential: to read the 50th value you must decode the 49 before it. So points
are written into **chunks** — independent compressed runs for one series — and a chunk is closed after
120 points, which is 20 minutes at a 10-second interval. Prometheus uses the same number.

The size is a balance. Longer chunks compress slightly better because the fixed header is spread over
more points. Shorter chunks waste less work when a query wants only a few minutes: to read the last 5
minutes of a series, you decode at most one 120-point chunk, not two hours of data.

### 7.4 Finding series by tag: the inverted index

A query such as `avg:system.cpu.user{env:prod,service:checkout}` does not name series; it names tag
values. To find the series it means, the head keeps an **inverted index**: for every `tag:value` pair, a
sorted list of the series references that carry it. These lists are called **postings lists**. (The
metric name is treated as one more tag.)

For a small slice of Orchard's head:

```
__name__:system.cpu.user  → [3, 7, 9, 12, 15, 21, 30]
env:prod                  → [3, 7, 9, 12, 15, 21]
service:checkout          → [7, 12, 30, 41]
```

Finding the series for the query is the intersection of the three lists, which, because they are
sorted, takes one pass through each:

```
[3, 7, 9, 12, 15, 21, 30] ∩ [3, 7, 9, 12, 15, 21] ∩ [7, 12, 30, 41] = [7, 12]
```

Series 7 and 12 are the production checkout hosts' CPU series. This is why index cost grows with the
number of series: every new series adds an entry to the postings list of every one of its tags.

### 7.5 Cutting blocks every two hours

Every two hours, each ingester takes the data for the two hours just finished and writes it as a
**block**: an immutable directory containing that period's chunks, an index for them (the tag strings,
each series' tags and chunk locations, and the postings lists), and a small metadata file. The metadata
records the time range, the tenant, and the log offsets the block covers. Sextant writes one block per
tenant per ingester per two hours, so that each tenant's data can be retained, deleted or exported
separately.

The ingester uploads the block to object storage and only then forgets that time range from memory. If
the upload fails, it keeps the data and retries; that is why the log is retained for 12 hours.

```mermaid
flowchart LR
    LOG[("Log partitions")]
    HEAD["Head, in memory<br/>open chunks, last 2-3 hours"]
    B2["2-hour block<br/>one per tenant per ingester"]
    OBJ[("Object storage")]
    C24["Compacted block<br/>24 hours, duplicates removed"]
    R5["5-minute rollup blocks"]
    R1["1-hour rollup blocks"]
    GONE["Deleted at<br/>end of retention"]

    LOG -->|"consume"| HEAD
    HEAD -->|"cut every 2 hours"| B2
    B2 -->|"upload, then drop from memory"| OBJ
    OBJ -->|"compactor merges 12 blocks<br/>and the twin copy"| C24
    C24 -->|"downsample"| R5
    R5 -->|"downsample"| R1
    C24 -->|"after 15 days"| GONE
    R5 -->|"after 90 days"| GONE
    R1 -->|"after 15 months"| GONE
```

### 7.6 Two copies, built from the same log

Each partition is consumed by **two** ingesters in different availability zones — an *ingester pair*.
Sextant has 64 ingesters in 32 pairs; each pair consumes 32 partitions.

Because both ingesters read exactly the same records in exactly the same order, they build identical
heads and cut identical blocks. A query for recent data can be answered by either one. This is a
significant simplification compared with older designs (the original Cortex, for example) in which the
write front end sent each point to three ingesters directly and needed two to acknowledge. In that
design the copies can genuinely disagree — one ingester missed a write, another got it — so every query
had to fetch all copies and merge them. With a log in front, the copies cannot disagree; they can only be
at different points in the same sequence.

**Why two copies, not three?** Count what each copy protects. Durability — not losing data — is already
provided by the log's three replicas and by object storage. The ingester copies protect only the ability
to *query* the last few hours. With two, losing one ingester makes no difference to queries; losing both
members of one pair at once (a much rarer event) makes the last few hours of 1/32 of the data
unqueryable until one recovers — and alerting is not affected at all, because it reads the log, not the
ingesters. A third copy would cost another `100,000,000 × 8 KB = 0.8 TB` of memory to protect against
that rare double failure. Sextant decided that was not worth it.

### 7.7 Restarting an ingester

When an ingester restarts, it finds the newest block it had uploaded, reads from that block's metadata
the log offsets it covered, and replays the log from there. How long does that take?

```
points per ingester = 32 partitions × 9,766 points per second ≈ 312,500 points per second
worst case to replay = 3 hours (2 hours of head, plus up to an hour waiting to cut and upload)
                     = 312,500 × 10,800 seconds ≈ 3.4 billion points
replay speed ≈ 3 million points per second (no network fan-in, no queries, all cores on decoding)
replay time  = 3,400,000,000 ÷ 3,000,000 ≈ 1,130 seconds ≈ 19 minutes
```

Nineteen minutes is acceptable because the other member of the pair serves queries throughout, but it
leaves that pair with only one copy for longer than necessary. So every 30 minutes each ingester also
writes a snapshot of its head to local disk. After a restart it loads the snapshot (about a minute) and
replays at most 30 minutes of log:

```
312,500 × 1,800 seconds ≈ 560 million points ÷ 3,000,000 per second ≈ 190 seconds
```

About four minutes in total.

### 7.8 Points that arrive out of order

A point is **out of order** if it is older than the newest point the series already has — for example, an
agent sending its buffer after a network outage (Part 5.5). The basic compression in Part 7.2 assumes
time only moves forward, so Sextant handles these points separately:

- **Up to 1 hour older** than the series' newest point: the head keeps a separate out-of-order chunk for
  the series, and merges it into the normal data when the block is cut. Recent versions of Prometheus
  have the same feature.
- **More than 1 hour old:** the intake sends the points to a separate **backfill** topic. A block builder
  reads it, writes ordinary blocks covering the old time range, and uploads them; the compactor merges
  them with the existing blocks for that period.

Neither path affects alerting, which (Part 13) decides what to do with late data on its own terms.
---

## Part 8 — Compaction, downsampling and retention: keeping months of data cheap to read

### 8.1 Why small blocks have to be merged

Count the blocks. Orchard Foods' series are spread over 4 ingester pairs, which is 8 ingesters. Each of
them uploads one Orchard block every two hours:

```
8 ingesters × 12 two-hour periods = 96 blocks per day, for one small tenant
```

Across the platform, each ingester holds data for about 375 tenants (2,400 tenants, on an average of 5
pairs each, so 10 ingesters each, spread over 64 ingesters: `2,400 × 10 ÷ 64 = 375`):

```
64 ingesters × 375 tenants × 12 periods = 288,000 blocks uploaded per day
```

A query over one day of Orchard data would have to open 96 separate indexes, look up the same tags in
each, and merge the results. Half of that work would be wasted, because every block has an identical
twin from the other member of its pair.

The **compactor** fixes this. Once a tenant's day is complete, it reads that day's blocks, merges them
into **one block per tenant per day**, and writes it back to object storage. Tenants larger than 2
million series get their daily block split into several by series-key range — Brightwater's 7 million
series become 4 daily blocks — so that no single compaction job, and no single index, becomes enormous.
Orchard's 96 blocks a day become 1.

### 8.2 Removing the twin copy

When the compactor merges a pair's blocks, it finds that each series appears twice with identical
points. Because both copies were built from the same log records (Part 7.6), they cannot legitimately
disagree, so the compactor keeps one copy of each point, identified by series and timestamp. It also
checks that the two blocks cover the same log offsets; if they do not, one ingester was behind when it
cut the block, and the compactor takes the union of the points rather than either copy alone. This
step is what turns the two ingester copies' 2.42 TB of daily uploads back into the 1.21 TB of Part 2.2.

### 8.3 What a rollup has to keep, and why not the average

A 5-minute rollup replaces the thirty 10-second readings in a window with a summary. Which numbers go
in the summary decides which questions can still be answered. Sextant keeps **count, sum, minimum and
maximum**, and the reason it does not keep the average is the most common rollup mistake.

Suppose two consecutive 5-minute windows of CPU on one host look like this. In the second window the
agent was restarting, so only 3 readings arrived:

| Window | Readings | Average of the window |
| --- | --- | --- |
| 14:00–14:05 | 30 readings, averaging 50% | 50% |
| 14:05–14:10 | 3 readings, averaging 95% | 95% |

What was the average CPU over the 10 minutes? If you stored only averages, the best you can do is
average them:

```
(50 + 95) ÷ 2 = 72.5%
```

The true average gives each reading equal weight:

```
total = (30 × 50) + (3 × 95) = 1,500 + 285 = 1,785
count = 30 + 3 = 33
average = 1,785 ÷ 33 = 54.1%
```

Averaging averages gave a window with three readings the same weight as a window with thirty, and
was off by more than 18 points. Keeping **sum and count** instead lets the query compute the true
average at any coarser resolution: add the sums, add the counts, divide. Minimum and maximum are kept
because "what was the peak?" is one of the most common questions asked of old data, and a peak cannot
be recovered from a sum.

**Counters need one more thing.** Recall that a counter resets to zero when its process restarts.
Suppose a request counter reads 1,000, then 1,600, then — after a restart — 50, then 300, within one
window. Subtracting the first value from the last gives `300 − 1,000 = −700`, which is nonsense. The
real number of requests is:

```
1,600 − 1,000 = 600   (before the restart)
   50 −     0 =  50   (the new process started from zero)
  300 −    50 = 250   (after the restart)
total increase = 900
```

So for counters a rollup stores the **reset-corrected increase** during the window, plus the last raw
value, which lets the next window detect a reset across the boundary. Thanos, which downsamples
Prometheus data, stores a dedicated counter aggregate for the same reason.

**Distributions** (Part 10) are rolled up by merging their sketches. No combination of count, sum,
minimum and maximum can produce a percentile.

### 8.4 When each tier is built

The compactor builds the 5-minute tier from each completed daily raw block, about a day after the day
ends, and builds the 1-hour tier from the 5-minute tier. Because the tiers' retention periods overlap
(raw data is kept for 15 days, long after its 5-minute rollup exists), a query never finds a gap
between tiers: if the rollup for a period has not been built yet, the raw data for it is still there.

### 8.5 Retention by deleting whole blocks

Because each block covers one tenant and one time range, enforcing retention is a matter of deleting
whole objects: when a raw daily block is more than 15 days old, the compactor deletes it. No data is
rewritten. This is also what makes per-tenant retention cheap — Brightwater Bank pays to keep its 1-hour
tier for 25 months instead of 15, which is one different number in its retention rule.

Deleting *some series* inside a block is a different matter, and an expensive one. If a customer asks
for all series with the tag `customer_email:...` to be removed, every block containing them must be
rewritten without them. Sextant supports this, but as a slow background job, and says so in its
documentation rather than promising it in minutes.

### 8.6 The index grows with churn, not with active series

Part 2 counted active series: 100 million at any moment. But series come and go. A Kubernetes pod is
replaced on every deploy, and if its name is a tag, every replacement is a new series. Sextant
measures an average series lifetime of about 2 days, so:

```
new series per day = 100,000,000 active ÷ 2 days ≈ 50,000,000 per day
```

The samples do not care — a series that lived for an hour contributes an hour of points either way.
The index does care: every series that existed at any time in a block needs an index entry in that
block, about 250 bytes each. For a 14-day block of the 1-hour tier:

```
distinct series in 14 days = 100,000,000 + 50,000,000 × 14 = 800,000,000
index size                 = 800,000,000 × 250 bytes = 200 GB
1-hour samples in 14 days  = 19.2 GB × 14 = 269 GB
```

The index is almost as large as the data it indexes. Doing the same sum for every tier, with the block
lengths the compactor uses for each:

```
raw tier, 1-day blocks:        (100M + 50M) × 250 bytes  =  37.5 GB per block × 15 blocks ≈ 0.56 TB
5-minute tier, 7-day blocks:   (100M + 350M) × 250 bytes = 112.5 GB per block × 13 blocks ≈ 1.46 TB
1-hour tier, 14-day blocks:    200 GB per block × 33 blocks (456 days ÷ 14)               ≈ 6.6 TB
total index                                                                               ≈ 8.6 TB
```

That raises Part 2.3's 47.6 TB to about 56 TB, and its $1,095 a month to about $1,300 — still small. The practical lesson is for customers, not for storage: **tags whose values change often,
such as pod names, belong on short-lived debugging metrics, not on metrics kept for 15 months.** Sextant
shows each tenant its series churn rate for exactly this reason.

---

## Part 9 — Querying: from a dashboard panel to a set of chunks

### 9.1 What a query asks for

A dashboard panel in Sextant is a query plus a time range:

```
avg:system.cpu.user{env:prod,service:checkout} by {host}
range: last 24 hours      step: 60 seconds
```

(In PromQL, Prometheus's query language, this is roughly
`avg by (host) (avg_over_time(system_cpu_user{env="prod",service="checkout"}[1m]))`.)

The **step** is the spacing of the points on the chart. A query is evaluated in two stages, and their
order matters:

1. **Time aggregation, per series.** Each series' points are grouped into 60-second steps, and each
   step is reduced to one value (here, the average of the six 10-second readings in it).
2. **Space aggregation, across series.** For each step, the values of all series with the same `host`
   tag are combined (here, averaged) into one line per host.

For counters, the time aggregation must be a **rate**, computed per series before anything is added
across series. Consider `sum:http.request.count{service:checkout}` across 18 hosts. If you summed the
raw counters first and then took the rate of the sum, a single host restarting would make its counter
drop from, say, 1.2 million to zero — and the *sum* would suddenly drop by 1.2 million. The rate
calculation would see that drop as a counter reset of the whole fleet and produce a large false spike.
Taking the rate of each host's counter first handles each reset on its own (Part 8.3), and the per-host
rates then add up correctly.

### 9.2 Choosing which tier to read

A chart is about 1,000 to 1,500 pixels wide. Drawing more points than pixels wastes work and makes the
chart no more accurate. So the query frontend chooses a step from the range, aiming for at most 1,500
points per line, rounded up to a standard step (10 s, 30 s, 1 min, 5 min, 10 min, 30 min, 1 h, 3 h, 12 h,
1 day). Then it reads the **coarsest tier whose resolution is no coarser than the step**:

| Range | Range ÷ 1,500 | Step chosen | Tier read | Points per line |
| --- | --- | --- | --- | --- |
| 1 hour | 2.4 s | 10 s | raw | 360 |
| 24 hours | 57.6 s | 1 min | raw | 1,440 |
| 7 days | 403 s | 10 min | 5-minute | 1,008 |
| 30 days | 1,728 s | 30 min | 5-minute | 1,440 |
| 90 days | 5,184 s | 3 h | 1-hour | 720 |
| 15 months | 26,266 s | 12 h | 1-hour | 912 |

There is one awkward case. Someone looking at a one-hour window from two months ago wants a 10-second
step, but raw data is kept only for 15 days. The frontend falls back to the finest tier that still
covers that period — 5-minute rollups — and the chart says so ("showing 5-minute resolution; raw data is
kept for 15 days"). Silently drawing a smooth 5-minute line as if it were 10-second data would mislead
whoever is investigating.

### 9.3 Why downsampling exists: a 3-month chart in numbers

Take a chart of CPU across Orchard Foods' 500 production hosts over the last 90 days. Pretend for a
moment that raw data were kept that long.

**From raw 10-second data:**

```
points per series = 90 days × 8,640 points per day = 777,600
points in total   = 777,600 × 500 series = 388,800,000
bytes fetched     = 388,800,000 × 1.4 bytes ≈ 544 MB from object storage
decode time       ≈ 388,800,000 ÷ 50,000,000 points per second per core ≈ 7.8 core-seconds
```

**From the 1-hour tier:**

```
rollups per series = 90 days × 24 = 2,160
rollups in total   = 2,160 × 500 = 1,080,000
bytes fetched      = 1,080,000 × 4 values × 2 bytes ≈ 8.6 MB
```

That is 360 times fewer points and 63 times fewer bytes. The raw version cannot meet a 3-second target
without fetching half a gigabyte for one panel; the rollup version is fast without effort. And at 15
months over raw data the numbers become absurd: `395 days × 8,640 × 500 ≈ 1.7 billion points`. This is
the point promised in Part 2.3: **downsampling exists mainly to make long-range queries fast, not to
save disk.**

### 9.4 The path a query takes

```mermaid
sequenceDiagram
    participant B as Browser
    participant F as Query frontend
    participant C as Results cache
    participant Q as Querier
    participant I as Ingesters
    participant G as Store gateway
    participant O as Object storage

    B->>F: panel query, last 24 hours, step 60 s
    F->>F: split into the last hour and the 23 hours before it
    F->>C: look up the 23 older hours
    C-->>F: hit, already computed
    F->>Q: compute only the last hour
    Q->>I: tenant's 4 pairs, one member each, matching series
    I-->>Q: points from the head
    Q->>Q: time aggregation, then space aggregation
    Q-->>F: result for the last hour
    F->>C: store any newly complete hours
    F-->>B: 24 hours of points, one line per host
    Note over Q,G: a query reaching beyond 3 hours ago also asks store gateways
    Q->>G: blocks for older time ranges
    G->>O: index and chunks, only on cache miss
```

Three components do most of the work:

- **The query frontend** splits a long query by day and by tier, looks up the pieces it has already
  computed, sends the rest to queriers, and stitches the results together. It also keeps a queue per
  tenant and takes work from the queues in turn, so that one tenant issuing a thousand heavy queries
  waits behind itself rather than in front of everyone else.
- **Queriers** know, from the tenant's shuffle-shard assignment, which ingester pairs hold the tenant's
  recent data. They ask one member of each pair (either will do; Part 7.6) for the last 3 hours, and
  ask the store gateways for anything older.
- **Store gateways** serve blocks from object storage. Fetching a block's index from object storage on
  every query would be far too slow, so they keep the index's compact header (the table of where
  everything is) on local disk and in memory, and cache postings lists and chunks in a shared memory
  cache (Memcached). Most queries are for recent days, so most reads hit the cache.

### 9.5 Caching works because the past does not change

A dashboard showing the last 24 hours and refreshing every 60 seconds asks almost the same question
every time. Between two refreshes, one new minute has appeared on the right and one old minute has
dropped off the left; the 1,438 minutes in between are identical.

The results cache exploits this, with one caution. Data for the last hour *can* still change, because
late points up to an hour old are accepted (Part 7.8). So results are cached only for periods that ended
more than an hour ago; the most recent hour is always computed fresh, from the ingesters.

```
24-hour panel at a 60-second step = 1,440 steps
recomputed each refresh            = the last 60 steps (one hour)
fraction recomputed                = 60 ÷ 1,440 ≈ 4%
```

Panels with a 1-hour range get no help from the cache, and some queries are seen only once. Across
Sextant's real mix, the cache saves about 85% of query work, which Part 22 uses to size the query tier.

### 9.6 Limits that keep one query from hurting everyone

Without limits, one query can consume a large part of the query tier. Brightwater Bank's
`avg:http.request.count{*} by {endpoint}` over 15 months touches every request-count series it has, which
is millions. Sextant enforces, per query: a maximum of 500,000 series matched, a maximum of 2 million
chunks fetched, and a 60-second timeout; and per tenant, a maximum number of queries running at once
(20 for Orchard, more for larger tenants). A query that hits a limit fails with an error saying which
limit and suggesting how to narrow it, which is far better than succeeding after four minutes and
slowing every other tenant's dashboards while it runs.

### 9.7 Where a sub-second dashboard query spends its time

For a typical 24-hour panel at the 95th percentile:

| Step | Time |
| --- | --- |
| Browser to frontend and back | 60 ms |
| Frontend: split, cache lookups, queueing | 20 ms |
| Querier to ingesters, postings lookups and chunk decoding for the last hour | 150 ms |
| Querier: aggregation and merging | 40 ms |
| Frontend: stitch and return | 10 ms |
| **Total** | **about 280 ms** |

There is room inside the 1-second target for a cache miss that has to go to the store gateways (100 to
300 ms more), which is the case Part 1.3's p95 target is really written for.

---

## Part 10 — Percentiles across 500 hosts: why you cannot average p99s

The question's third follow-up asks how to show a correct p99 request latency across 500 hosts on one
chart. It is one of the best questions in the set, because the obvious answer is wrong, and the
correct answer forces a change in what the agent sends.

### 10.1 The obvious answer, and the numbers that break it

Brightwater Bank's payments API runs on 500 hosts. Each host serves 200 requests per second, so the
fleet serves 100,000. The obvious design: each host computes its own p99 latency every 10 seconds and
sends it as an ordinary number, and the chart averages the 500 numbers.

One morning, 50 of the 500 hosts — the ones in one availability zone — become slow:

| Hosts | Requests per second | p99 on each host | p90 on each host |
| --- | --- | --- | --- |
| 450 healthy hosts | 200 each, 90,000 total | 80 ms | 45 ms |
| 50 degraded hosts | 200 each, 10,000 total | 900 ms | 640 ms |

**What the chart shows:**

```
average of the 500 p99 values = (450 × 80 + 50 × 900) ÷ 500
                              = (36,000 + 45,000) ÷ 500
                              = 162 ms
```

**What is true.** The fleet's p99 is the latency that only 1% of all requests exceed. One percent of
100,000 requests per second is 1,000 requests per second. Where are the slowest 1,000? The degraded
hosts serve 10,000 requests per second, and their p90 is 640 ms, so exactly 10% of their requests — 1,000
per second — take longer than 640 ms. The healthy hosts contribute essentially none above 640 ms: their
p99 is 80 ms. So the slowest 1% of the fleet's requests are the slowest 10% of the degraded hosts'
requests, and:

```
true fleet p99 ≈ 640 ms
```

The chart says 162 ms. The real figure is four times higher, and one customer request in every hundred is
taking at least 640 ms. Nobody looking at the chart would open an incident.

The other obvious summaries are wrong too. The **maximum** of the per-host p99s is 900 ms — too high,
because the degraded hosts carry only 10% of the traffic. The **median** of the per-host p99s is 80 ms,
which hides the problem completely. And averaging is not even wrong in a consistent direction. On a
healthy day, when every host's p99 is 80 ms, suppose one of the 500 hosts is almost idle: it serves 2
requests per second, so each 10-second interval has only 20 requests and its "p99" is simply its slowest
request — say 5 seconds, from one unlucky cold cache. The average of the p99s rises to
`(499 × 80 + 5,000) ÷ 500 = 89.8 ms`, although that host's requests are 0.002% of the traffic and the
fleet's true p99 has not moved from 80 ms.

### 10.2 Why percentiles cannot be combined

A percentile is a statement about a ranked list: "sort all the measurements, and read off the one 99% of
the way along". You cannot rank the combined list from summaries of the parts. A tiny example with
medians makes it obvious:

```
host A latencies: 1, 2, 3            median 2
host B latencies: 4, 5, 6, 7, 8      median 6
average of medians:                  4
combined: 1, 2, 3, 4, 5, 6, 7, 8     median 4.5
```

The information you would need — how many of A's measurements fall above or below each of B's — is
exactly what a single percentile throws away.

### 10.3 What you can add: counts in buckets

A **histogram** records, for a set of fixed ranges called **buckets**, how many measurements fell in
each. Two histograms with the same bucket boundaries can be added bucket by bucket, and the result is
**exactly** the histogram you would have got by measuring both hosts together. That is the property
percentiles lack. Once you have the combined histogram, you find the p99 by walking the buckets from
the fastest upward, adding up counts, until you have passed 99% of the total.

So the fix is to change what the agent sends. Instead of each host's p99, the agent sends each host's
**histogram** for each 10-second interval. The query, for each step, adds the 500 hosts' histograms and
reads the p99 from the sum. The answer is the true fleet p99, up to the precision of the buckets.

### 10.4 Which buckets: fixed ranges or a relative-error sketch

**Fixed buckets** are the classic Prometheus approach: the application declares boundaries in advance,
such as 25, 50, 100, 250, 500, 1,000 and 2,500 ms. The trouble is precision. In the example above, the
true p99 of 640 ms falls in the bucket from 500 to 1,000 ms, and all the histogram can say is that the
p99 is somewhere in that 500 ms-wide range. Interpolating inside the bucket gives a guess, not a
measurement. And in classic Prometheus every bucket is stored as its own series, so a 12-bucket
histogram on 500 hosts and 30 endpoints is `12 × 500 × 30 = 180,000` series — the cardinality problem
again.

**A relative-error sketch** chooses bucket boundaries that grow geometrically, so that every bucket is
narrow *relative to the values in it*. DDSketch, published by Datadog in 2019, is the standard example
(Prometheus's newer "native histograms" use the same idea). With a relative accuracy of 1%, each bucket's
upper boundary is a fixed ratio larger than its lower one:

```
ratio γ = (1 + 0.01) ÷ (1 − 0.01) = 1.01 ÷ 0.99 ≈ 1.0202
```

Any value read from the sketch is then guaranteed to be within 1% of a real measurement. For the
example, that means a reported p99 between about 634 and 646 ms instead of "somewhere between 500 and
1,000".

How many buckets does that take? Enough to cover the range of values, at a ratio of 1.0202 per bucket:

```
from 1 ms to 1 hour (3,600,000 ms):  ln(3,600,000) ÷ ln(1.0202) ≈ 15.10 ÷ 0.0200 ≈ 755 buckets
from 5 ms to 2 s (a ratio of 400):   ln(400) ÷ ln(1.0202)       ≈  5.99 ÷ 0.0200 ≈ 300 buckets
```

Most of these are empty in any 10-second interval. A host serving 200 requests per second records 2,000
latencies per interval, which typically fall into about 150 distinct buckets. Only non-empty buckets are
stored, and the whole sketch is stored as **one** value of **one** series, so it does not multiply the
series count.

### 10.5 What distributions cost

A sketch with 150 non-empty buckets, each stored as a compact bucket index and a count, is about 600 bytes.
A plain number is about 1.4 bytes. So:

```
600 ÷ 1.4 ≈ 430 times the storage of an ordinary point
```

That is the honest cost of correct percentiles, and it is why Sextant treats distributions as their own
metric type with their own price and their own limits, rather than letting every timing become one.
Customers declare which metrics are distributions; the agent builds sketches only for those.

Computing the chart is cheap by comparison. A 1-hour panel at a 10-second step across 500 hosts merges
`360 steps × 500 sketches = 180,000` sketches. At about 150 bucket additions each that is 27 million
additions — tens of milliseconds of CPU. Rollups store merged sketches too: a 5-minute rollup of a
distribution is the sum of its thirty 10-second sketches, so long-range percentile charts stay correct.

**The sentence to say in the interview:** you can add histograms; you cannot add percentiles. Send the
distribution, merge it at query time, and read the percentile last.
---

## Part 11 — What "CPU above 90% for 5 minutes" actually means

The question's own example is ambiguous, and the clarifying question about it is not a formality. The
same sentence produces different alerts from the same data depending on how you read it.

### 11.1 Three readings of one sentence, on the same data

Here are two 5-minute stretches of CPU readings from Orchard Foods' host `web-0142`, 30 readings each,
one every 10 seconds.

**Stretch A — sustained load with one dip.** Twenty-nine readings between 94% and 98%, averaging 96%,
and one reading of 41% at 14:02:30, when a large garbage-collection pause briefly stopped the service.

```
average = (29 × 96 + 41) ÷ 30 = (2,784 + 41) ÷ 30 = 2,825 ÷ 30 = 94.2%
minimum = 41%
```

**Stretch B — oscillating load.** Readings alternate between 99% and 85%: fifteen of each.

```
average = (15 × 99 + 15 × 85) ÷ 30 = (1,485 + 1,275) ÷ 30 = 92.0%
minimum = 85%
```

Now apply three interpretations of "above 90% for 5 minutes":

| Interpretation | How it is computed | Stretch A | Stretch B |
| --- | --- | --- | --- |
| The 5-minute **average** is above 90% | average of the window > 90 | fires (94.2) | fires (92.0) |
| **Every reading** is above 90% | minimum of the window > 90 | does not fire (41) | does not fire (85) |
| Prometheus style: `cpu > 90` with `for: 5m`, checked every 10 seconds | the condition must hold at every check for 5 minutes | does not fire — the dip resets the 5-minute clock | does not fire — every second reading resets it |

Notice that the third interpretation, which is how Prometheus behaves, is in practice the same as the
second: if the condition must be true at every check and the checks happen once per reading, then every
reading must be above 90%, which is the same as saying the minimum is above 90%.

Which one is right depends on what the customer is trying to catch. For CPU saturation, the average is
usually what people mean: in Stretch A the host was saturated for nearly five minutes, and one dip during a
pause should not hide that; in Stretch B the host is at 99% half the time, and its users are feeling it.
The strict reading is better for conditions where any recovery means the problem is over — "free disk
space below 5%" is a good example, where one reading of 6% means someone has cleaned up.

So Sextant does not guess. **Every rule names its window aggregation explicitly** — average, minimum,
maximum, sum or count — and the rule editor defaults to average for gauges like CPU. It also shows a
preview: "on the last 7 days of data, this rule would have fired 3 times, for a total of 41 minutes",
computed by running the rule against stored data. A preview catches a badly chosen rule before it pages
anyone.

Writing every rule as "an aggregation over a window, compared with a threshold" has a second benefit that
Part 12 depends on: aggregations like sum, minimum and maximum can be maintained incrementally as points
arrive, without reading old data back.

### 11.2 A window needs enough readings to mean anything

If an agent was restarting and only 3 readings arrived in the last 5 minutes, the "5-minute average" is an
average of 30 seconds of data. Sextant therefore requires a window to contain at least **80% of its
expected readings** — 24 of 30 — before it is evaluated. A window with fewer is in a state called
*insufficient data*: the rule instance neither fires nor resolves; it keeps its previous state. Part 14
builds on this.

### 11.3 Per host, or across the fleet?

The second half of the clarifying question is about grouping. A rule's **group-by** tags decide how many
separate alerts it can raise. Each distinct combination of group-by values is one **rule instance** with
its own state.

- `group_by: [host]` — one instance per host. Orchard's checkout service runs on 40 hosts, so this rule
  has 40 instances and can raise 40 separate alerts.
- `group_by: []` — one instance for the whole selection: a fleet-level alert.

They catch different problems. Suppose 4 of the 40 checkout hosts are stuck at 99% (a bad load-balancer
weighting sends them extra traffic) while the other 36 sit at 65%:

```
fleet average = (4 × 99 + 36 × 65) ÷ 40 = (396 + 2,340) ÷ 40 = 68.4%
```

The fleet-level rule sees 68.4% and stays quiet, while one in ten checkout requests is landing on a
saturated host. The per-host rule fires four times, which is right. Now the opposite case: a traffic
surge pushes all 40 hosts to 95%. The fleet rule fires once, which is right; the per-host rule fires 40
times, which is noise. Part 16.3 shows how the notifier turns those 40 into one message, which is how
Sextant lets customers group per host without being flooded.

### 11.4 The rule as Sextant stores it

```json
{
  "rule_id": "r_8KQ2M4",
  "tenant": "orchard-foods",
  "version": 7,
  "name": "Checkout host CPU sustained above 90%",
  "query": "system.cpu.user{env:prod,service:checkout}",
  "group_by": ["host"],
  "window": "5m",
  "window_aggregation": "avg",
  "min_coverage": 0.8,
  "trigger":  { "op": ">", "value": 90 },
  "recovery": { "op": "<", "value": 85, "sustain": "5m" },
  "no_data":  { "after": "2m", "action": "treat_as_insufficient" },
  "notify":   ["pagerduty:checkout-oncall", "slack:#checkout-alerts"],
  "group_notifications_by": ["service"]
}
```

The `recovery` block and `no_data` block are explained in Parts 15 and 14. Every field is something the
evaluator or notifier acts on; none of it is free text that needs interpreting.

### 11.5 The life of one rule instance

Each rule instance moves through a small set of states:

```mermaid
stateDiagram-v2
    [*] --> OK
    OK --> FIRING: window value crosses the trigger
    FIRING --> RECOVERING: value falls below the recovery threshold
    RECOVERING --> FIRING: crosses the trigger again, same episode
    RECOVERING --> OK: stays below recovery threshold for the sustain period
    OK --> NO_DATA: no points for the no-data period
    FIRING --> NO_DATA: no points for the no-data period
    NO_DATA --> OK: points arrive again
```

An **episode** is everything from the moment an instance leaves `OK` for `FIRING` to the moment it
returns to `OK`. Notifications are sent per episode — one when it starts and one when it ends — not per
state change. That distinction is what Part 15 uses to stop flapping, and what Part 16 uses to make sure
each episode pages exactly once.

---

## Part 12 — Evaluate rules on the stream, not against storage

### 12.1 What it costs to evaluate rules by querying

Part 3.3 did the arithmetic for the obvious design, in which every rule is a query run on a timer:

```
1,200,000 rules every 60 seconds                = 20,000 queries per second
× 6,000 points each (200 series × 30 points)    = 120,000,000 points read per second
                                                = 12 times the platform's write rate
checked every 10 seconds instead                = 720,000,000 points read per second
```

Those reads land on the ingesters, because the last 5 minutes of data live in their heads. So the
machines that are absorbing 10 million writes a second would also be answering 120 to 720 million reads a
second, on behalf of rules whose answer almost never changes from one check to the next.

There is a correctness problem as well. A query run at 14:05:00 for "the last 5 minutes" sees whatever
the ingesters have received by 14:05:00. Freshness is 15 seconds at the 99th percentile (Part 1.3), so the
last few seconds of the window are often incomplete, and the rule is evaluated on a window that is
silently missing data.

### 12.2 The question the hint asks

The question's second hint asks whether rules need to read storage at all. Look at what a rule actually
needs. Orchard's rule `r_8KQ2M4` needs, for each checkout host, the average of its CPU readings over the
last 5 minutes. Every one of those readings passes through the log on its way to storage, and the
evaluator could see each of them as it goes by. If the evaluator kept a small running summary for each
rule instance and updated it with each reading, it would never need to read anything back.

That is the design. **Rule evaluators are a second consumer of the log** (arrow 3b in Part 4), separate
from the ingesters. They read every point once, as it arrives, and keep only what their rules need.

### 12.3 What an evaluator keeps for one rule instance

For the instance of `r_8KQ2M4` belonging to `web-0142`, the evaluator keeps a ring of 30 slots, one per
10-second **bucket** of the 5-minute window. Each slot holds just what the aggregation needs — for an
average, the sum and the count of readings in that bucket:

```
bucket ending   14:04:30  14:04:40  14:04:50  14:05:00   (… 26 earlier buckets …)
sum                 96.1      95.7      97.0      94.8
count                  1         1         1         1
```

When a bucket is complete (Part 13 defines exactly when that is), the evaluator computes the window's
value from the 30 slots, compares it with the trigger, and moves the instance's state if needed. Then the
oldest slot is reused for the next bucket. For a minimum or maximum rule, each slot holds the bucket's
minimum or maximum instead.

How much memory is that across Sextant?

```
rule instances  = 1,200,000 rules × 200 groups on average = 240,000,000
per instance    ≈ 30 slots × 16 bytes + about 120 bytes of key and state ≈ 600 bytes
total           = 240,000,000 × 600 bytes = 144 GB
```

144 GB, spread over a few machines, replaces 120 million reads per second.

### 12.4 Matching each point to the rules that care about it

Most points match no rule at all; a few match several. For each tenant, the evaluator keeps an index
from metric name to the rules that mention it, and each rule is compiled into a list of tag tests. For
each point:

1. look up `(tenant, metric name)` — usually zero to five candidate rules;
2. for each candidate, test the point's tags against the rule's filters (`env:prod`, `service:checkout`);
3. for each rule that matches, build the group key from the group-by tags (`host:web-0142`) and add the
   value to that instance's current bucket.

This costs a few hundred nanoseconds per point. The larger cost is simply decoding 10 million points per
second from the log, at about 100,000 points per second per core:

```
10,000,000 ÷ 100,000 = 100 cores per complete set of evaluators
```

Sextant runs two complete sets, in different zones, for availability; Part 16 explains how two sets
avoid sending two pages.

### 12.5 Rules whose groups span many partitions

There is a complication. All points of one *series* go to one partition (Part 6.3), but a rule's *group*
can contain many series on many partitions. A fleet-level rule — "average CPU across all checkout hosts
above 80%" — needs readings from 40 hosts whose series are spread across Orchard's partitions. No single
evaluator sees them all.

The answer is to aggregate in two stages, and it only works for aggregations that can be split into
pieces and combined — the same property that made histograms work in Part 10.

```mermaid
flowchart LR
    subgraph S1["Stage 1, each evaluator sees only its own partitions"]
        P1["Evaluator E1<br/>checkout CPU, bucket 14:05:00<br/>sum 1,180.4, count 14"]
        P2["Evaluator E2<br/>same rule, same bucket<br/>sum 1,312.0, count 16"]
        P3["Evaluator E3<br/>same rule, same bucket<br/>sum 812.6, count 10"]
    end
    T[("rule-partials topic<br/>keyed by tenant, rule, group")]
    subgraph S2["Stage 2, combiner"]
        C["Wait until every partition's<br/>watermark has passed 14:05:00,<br/>then add the partials"]
        E["sum 3,305.0, count 40<br/>average 82.6, compare with 80"]
    end
    P1 --> T
    P2 --> T
    P3 --> T
    T --> C --> E
```

In stage 1, each evaluator computes a **partial result** for the group from the points it sees — for an
average, a sum and a count — and publishes it to a second topic, keyed so that all partials for one
`(tenant, rule, group)` reach the same **combiner**. In stage 2 the combiner adds the partials:

```
sum   = 1,180.4 + 1,312.0 + 812.6 = 3,305.0
count = 14 + 16 + 10 = 40
average = 3,305.0 ÷ 40 = 82.6%  → above 80, fires
```

This works for sum, count, minimum and maximum, and therefore average (sum divided by count), and for
percentiles if the partials are sketches. It does **not** work for "the median of the per-host values" or
for an exact count of distinct values; those need a sketch, or the slow path below. The second stage adds
one or two seconds, and Part 13.6 includes it in the latency budget.

### 12.6 What is still evaluated by querying

Not every rule suits a 30-slot ring. A rule over a 30-day window ("the error budget for this service is
more than 50% spent") or one that compares this week with last week needs history the stream no longer
holds. Sextant evaluates rules with windows **up to 1 hour** on the stream, widening the buckets for
longer windows (a 1-hour window uses 30 two-minute buckets), and evaluates the rest by querying, every 5
minutes, against the 5-minute tier. About 4% of rules fall into this group:

```
1,200,000 × 4% = 48,000 rules, every 300 seconds = 160 queries per second
```

That is 160 queries per second against cheap rollup data, instead of 20,000 to 120,000 per second against
the busiest machines in the system.

### 12.7 What this design costs you

Be clear about the price, because there is one:

- **Two implementations of the same arithmetic.** The streaming evaluator and the query engine both
  compute "average over a window". If they disagree, a customer sees a dashboard at 89% and an alert that
  fired at 90%. Sextant shares one aggregation library between them and runs a continuous test that
  replays recorded log data through both and compares their answers.
- **A stateful consumer.** Evaluators hold 144 GB of state that must be rebuilt after a crash. Because
  the state covers at most the last hour, rebuilding means replaying at most an hour of the log for the
  evaluator's partitions — much less for the common 5-minute rules.
- **Rule changes need care.** A rule's state depends on its definition. Part 16.2 handles changes.

---

## Part 13 — When is a window complete? Event time, watermarks, and the cost of waiting

### 13.1 Why "at 14:05:00, evaluate the last five minutes" is wrong

An evaluator that uses its own clock — "it is now 14:05:00, so evaluate 14:00:00 to 14:05:00" — makes two
mistakes, and one of them is dangerous.

The small mistake: at 14:05:00, readings stamped 14:04:58 are still on their way, in an agent's report or
in the network. The window is evaluated with its last bucket partly empty.

The dangerous mistake: suppose the evaluators fall 3 minutes behind the log, because an evaluator machine
was replaced and its replacement is catching up. At 14:05:00 by the clock, the newest data the evaluator
has read is from 14:02:00. If it evaluates by its own clock, it concludes that every series on those
partitions has been silent for 3 minutes. Part 14 shows that this would produce hundreds of thousands of
false "no data" alerts.

### 13.2 Event time and the watermark

There are two clocks in any stream-processing system, and the fix is to choose the right one:

- **Processing time** is the clock of the machine doing the work: when the evaluator happened to read the
  point.
- **Event time** is the timestamp carried by the data: when the agent collected the reading.

Sextant's evaluators use event time. To know when a bucket is complete, each evaluator maintains, for each
partition it reads, a **watermark**: a time `W` with the meaning "I believe I have now seen every point
stamped earlier than `W`". Sextant computes it as:

```
W = (newest timestamp seen on this partition) − allowed lateness
```

with an allowed lateness of 15 seconds (13.3 explains the number). A bucket ending at 14:05:00 is complete
when the partition's watermark passes 14:05:00 — that is, once the evaluator has seen a point stamped
14:05:15 or later on that partition.

Two details make this safe. The intake corrects agent clocks that are wrong by more than 5 seconds
(Part 6.2), so one host with a fast clock cannot push a partition's newest timestamp far into the future.
And the intake writes a tiny heartbeat record into every partition each second carrying its own clock,
so a partition's watermark keeps advancing even in the unusual case where no points arrive on it.

### 13.3 Choosing the allowed lateness from measured delays

The allowed lateness is a trade-off, and it should be chosen from data. Sextant measures, for every
point, the **arrival delay**: the time at which the point became readable in the log minus its own
timestamp.

| Percentile | Arrival delay |
| --- | --- |
| p50 | 1.2 s |
| p99 | 4.1 s |
| p99.9 | 9 s |
| p99.99 | 31 s |

A point that arrives after its bucket has closed is **late**. With a lateness of 15 seconds, only points
delayed more than 15 seconds are late, which is between the p99.9 and p99.99 — about 1 point in 20,000.
A lateness of 5 seconds would have closed buckets about 10 seconds sooner, but left roughly 0.6% of points
late, mostly from agents on slow links, and a rule on a slow-linked host would routinely be evaluated
without its last readings. A lateness of 60 seconds would catch slightly more of the very slowest points
and cost 45 seconds of alert latency on every rule. Beyond 15 seconds, each extra second of waiting
rescues very few additional points, so 15 seconds is where Sextant stops.

### 13.4 What the watermark buys

- **Completeness.** A bucket is evaluated only after essentially all of its points have arrived.
- **Determinism.** Two evaluators reading the same partition see the same records in the same order and
  close each bucket after exactly the same record, because the watermark is computed from the records
  themselves, not from either machine's clock. They therefore compute identical results. Part 16 relies
  on this to send exactly one page.
- **Safety when the pipeline is slow.** If an evaluator falls behind, its watermark falls behind with it,
  and evaluation simply pauses. A slow pipeline **delays** alerts; it never **invents** them. Sextant
  measures, per partition, the gap between the watermark and real time; if it exceeds 30 seconds, Sextant
  pages its own on-call engineers and updates its public status page, because customers' alerts are now
  late and they deserve to know.

For a fleet-level rule whose group spans several partitions (Part 12.5), the combiner treats a bucket as
complete only when the watermarks of *all* those partitions have passed it, so the slowest partition sets
the pace.

### 13.5 What happens to a late point

A late point is still stored — the ingesters accept it (Part 7.8) and it appears on dashboards — but it is
not added to a bucket that has already been evaluated, and Sextant counts it in
`sextant.alerting.late_points{tenant:...}` so the tenant can see how often it happens. Sextant does not
go back and re-evaluate the old window, for a simple reason: a page cannot be taken back, and paging
someone now about a condition that ended several minutes ago, and that the live data already shows is
over, helps nobody. If the condition is still happening, the live data will trigger the alert. The one
thing late points are allowed to do is **end** a no-data alert (Part 14), because their arrival is proof
the host is alive.

### 13.6 The alert latency budget, assembled

Now the 45-second promise from Part 1.2 can be built from its parts. Measure from the timestamp of the
reading that makes the rule true:

| Stage | Worst case |
| --- | --- |
| The reading's 10-second bucket ends | up to 10 s |
| The watermark passes the bucket's end: 15 s of lateness, plus about 1 s for the newest points to arrive | about 16 s |
| Evaluation, and the second stage for fleet-level rules | up to 2 s |
| Recording the state change in the alert state store | under 0.1 s |
| The notifier's grouping wait for a new group (Part 16.3) | 10 s |
| The call to PagerDuty, Slack or the email service | up to 3 s at p99 |
| **Total** | **about 41 s** |

Look at which items are large. Processing — the last points arriving, evaluation, recording the change,
the call to the provider — adds up to about 6 seconds. The other 35 are **deliberate waits**: the bucket
width, the lateness, the grouping wait. Each one buys
something (fewer evaluations, complete windows, fewer notifications) and each can be shortened if a
customer will pay for it in another way. That is a much better position than a design whose latency is
dominated by load.

For comparison, the query-based design checking once a minute would wait up to 60 seconds before even
looking, then evaluate on data up to 15 seconds stale, then group and send — 80 to 90 seconds in the worst
case, and getting worse as load rises.

---

## Part 14 — The host that stops reporting

The first follow-up asks how to alert when a host stops sending metrics entirely. It is the most
important follow-up, because a monitoring system that cannot answer it is blind to the most common
serious failure there is.

### 14.1 Why a threshold rule cannot see a dead host

At 14:02:07, the kernel on Orchard's `web-0142` panics. Its last CPU reading was stamped 14:02:00. What
does rule `r_8KQ2M4` do?

The instance for `web-0142` simply stops receiving readings. Its 5-minute window starts losing slots: at
14:03:00, 24 of the 30 expected readings are present, the minimum coverage, and the window is still
evaluated (and is below 90, so the state is `OK`). From 14:03:10 onward the window has fewer than 24
readings and the instance is in *insufficient data*, which holds its previous state. **The rule stays
`OK` forever.** A threshold rule only reacts to values, and a dead host has no values. To the rule, the
crashed host is indistinguishable from a healthy one.

### 14.2 Detecting absence against the watermark, not the clock

The evaluator records, for every instance, the timestamp of the last point it received. On every bucket
close it checks:

```
if (partition watermark − last point's timestamp) > no-data period  → move to NO_DATA
```

For `web-0142`, with a 2-minute no-data period, the check first succeeds when the watermark passes
14:04:00 — that is, once points stamped 14:04:15 have arrived from other hosts on the same partition,
which shows that the partition is flowing and `web-0142` is not. That happens at about 14:04:16, two
minutes and nine seconds after the crash.

The choice of the watermark here, rather than the clock, is the whole point. Suppose instead the check
used the evaluator's own clock, and one morning the evaluators for partition 417 fall 3 minutes behind
during a machine replacement. Partition 417 carries about one 1,024th of Sextant's rule instances:

```
240,000,000 instances ÷ 1,024 partitions ≈ 234,000 instances on partition 417
```

All of them would appear silent for 3 minutes, and all of them would fire a no-data alert — **234,000
false alerts across several hundred tenants, caused by a routine maintenance operation.** With the
watermark, the gap between "now" and "last point" is measured in the data's own time, the partition's
watermark is 3 minutes behind along with everything else, and not a single instance fires. The only
alert raised is Sextant's own internal "evaluation delayed" page from Part 13.4.

### 14.3 Telling a host that died from a host that was removed

At 22:00 every night, Orchard's autoscaler shuts down 120 of its 720 hosts because evening traffic has
dropped. Every one of those hosts stops reporting. If absence alone triggered an alert, Orchard's on-call
engineer would receive 120 no-data pages every night for a perfectly normal event.

Absence is only alarming if nobody said goodbye. Sextant listens for three kinds of goodbye:

1. **The agent's graceful shutdown.** When a host is shut down normally, the agent receives the operating
   system's shutdown signal and sends a final report marked `shutdown: true`. The evaluator retires that
   host's instances instead of waiting for them to go silent.
2. **The cloud provider's events.** With the customer's permission, Sextant subscribes to their cloud
   account's instance lifecycle events, so "instance i-0a91… terminated by autoscaling group
   checkout-asg" retires the host even if the agent never got to send its final report.
3. **Kubernetes.** Sextant's cluster agent watches for pods being deleted and retires their series.

Only absence **without** one of these signals moves an instance to `NO_DATA`. A kernel panic sends no
goodbye, so `web-0142` alerts; an autoscaled host does, so it does not.

### 14.4 One liveness rule, not a no-data setting on every rule

`web-0142` was matched by 25 of Orchard's rules — CPU, memory, disk, several application metrics. If every
one of them treated silence as an alert, one crash would produce 25 notifications saying the same thing.

So Sextant recommends — and its default rule set creates — one **liveness rule** per tenant, on the
agent's heartbeat series from Part 5.1:

```
agent.up{*} by {host}    no data for 2 minutes → NO_DATA, notify
```

and sets `no_data` on every other rule to `treat_as_insufficient`, which holds state silently. One crash,
one page. The notifier (Part 16.3) also suppresses alerts from any other rule for a host whose liveness
rule is in `NO_DATA`, so that a dying host's last few high readings do not page separately.

### 14.5 Things that should exist but have never reported

Some failures are not a series stopping but a series never starting. Orchard's nightly database backup
increments `backup.completed{job:nightly-db}` once when it succeeds. If the backup job silently stops
running, there is no series to fall silent. The rule therefore declares the series it expects:

```
absent(backup.completed{job:nightly-db}) for 26 hours → FIRING
```

The evaluator creates the instance from the rule itself, before any point has arrived, so its absence can
be detected. The window of 26 hours is longer than the streaming limit of 1 hour, so this rule is one of
the 4% evaluated by querying (Part 12.6), which is fine for a check that only needs to be right once a
day.

### 14.6 Cleaning up after series that are gone for good

With 50 million new series a day (Part 8.6), the evaluators would accumulate state for series that will
never report again. An instance that has had no data for 24 hours is therefore removed. If it was in
`NO_DATA`, its episode is closed with a final notification — "`web-0142` has not reported for 24 hours;
this alert is now closed and will reopen if the host reports again and then stops" — so that the
on-call engineer is not left with an alert that can never resolve.

---

## Part 15 — Flapping: an alert that fires and resolves every minute

The second follow-up describes a metric hovering around its threshold, so the alert fires and resolves
every minute. It is worth working through with real values, because the fixes are simple once you can see
the problem.

### 15.1 The problem, minute by minute

Here is the 5-minute average CPU of Orchard's `web-0145` over 20 minutes, one value per minute (the
evaluator actually computes it every 10 seconds, which makes the problem worse, but one value a minute
is easier to read). The naive rule fires above 90 and resolves at or below 90.

```
minute   1     2     3     4     5     6     7     8     9    10
value  89.4  90.6  90.2  89.7  90.8  91.1  89.9  89.2  90.4  90.9
naive    -   FIRE    -   RES   FIRE    -   RES     -   FIRE    -

minute  11    12    13    14    15    16    17    18    19    20
value  89.6  90.3  89.1  88.7  90.5  91.2  90.0  89.8  90.7  89.5
naive  RES   FIRE  RES     -   FIRE    -   RES     -   FIRE  RES
```

The naive rule fires six times and resolves six times: **12 notifications in 20 minutes** about a host
whose CPU never moved more than 2.5 points. The on-call engineer will mute the channel within the hour,
and then miss the next real alert.

### 15.2 Hysteresis: a lower threshold for recovery

The fix used in every thermostat is to use two thresholds: turn the heating on below 19 °C and off above
21 °C, so that small fluctuations around 20 °C do not switch it on and off constantly. For alerting, this is
called **hysteresis**: the alert fires above the trigger threshold, but resolves only below a lower
**recovery threshold**.

With Orchard's rule — trigger above 90, recover below 85 — the same 20 minutes look like this:

```
minute 2: 90.6 > 90           → FIRING, one notification
minutes 3–20: lowest value is 88.7, never below 85 → stays FIRING
```

**One notification instead of twelve**, and it is the correct one: this host has been running at about
90% for 20 minutes, and somebody should look at it once.

### 15.3 A recovery period

Hysteresis handles noise around the threshold. A **recovery period** handles brief real dips. Orchard's
rule requires the value to stay below the recovery threshold for 5 minutes (the `sustain` field in Part
11.4) before the instance returns to `OK`. During that time the instance is in `RECOVERING`; if the value
crosses the trigger again, it goes back to `FIRING` **within the same episode**, and no new notification
is sent (Part 11.5). Only when the episode finally ends does the "resolved" notification go out.

### 15.4 Flap detection as a last resort

Some metrics swing widely enough to cross even a well-chosen hysteresis band. As a backstop, the notifier
counts episodes per rule instance. If one instance starts **4 or more episodes within an hour**, it is
marked **flapping**: Sextant sends one notification — "`web-0145` CPU is flapping: 4 episodes in the last
hour; individual notifications are paused" — and stops notifying new episodes for that instance until it
has had at most one episode in a full hour. The alert stays open in PagerDuty throughout, so the problem is
still visible and still owned; it simply stops generating new notifications.

### 15.5 Choosing the recovery threshold from the data

How far below the trigger should the recovery threshold be? Far enough that noise cannot cross both. The
rule editor measures the noise of the windowed value over the previous week — for `web-0145`, the 5-minute
average moves up and down by about 1.2 points from minute to minute — and suggests a gap of about three
times that, rounded up: `3 × 1.2 = 3.6`, so 5 points. That is why Orchard's rule recovers below 85.

---

## Part 16 — Exactly one page: duplicate evaluators, rule changes, and the notifier

The question asks you to handle rule updates, late data and duplicate notifications. Late data was Part
13. This part handles the other two, and they turn out to be connected.

### 16.1 Two evaluators, one page

Sextant runs two complete sets of evaluators, in different zones, so that losing an evaluator machine or a
whole zone does not stop alerting. Both sets read the same partitions and evaluate the same rules. So when
`web-0142` crashes, both decide that its liveness instance has moved to `NO_DATA`. How does the on-call
engineer get one page and not two?

Part 13.4 already did most of the work. Because both evaluators use event time and the watermark, they
make **the same decision at the same bucket**. So each can give the episode the same name, computed from
facts they both know:

```
episode_id = hash(tenant, rule_id, group_key, timestamp of the bucket that started the episode)
           = hash("orchard-foods", "r_LIVE01", "host:web-0142", 14:04:00)
           = "ep_5f0c91d2a7e34b18"
```

Both evaluators then try to record the transition in the **alert state store** with a conditional write —
"insert this episode only if no record with this `episode_id` exists". One succeeds; the other's write is
rejected as a duplicate, which is the correct outcome, and it moves on. In the same database transaction
as the state change, the winning write also inserts a row into an **outbox** table: a list of
notifications waiting to be sent. The notifier delivers from the outbox. Because the state change and the
outbox row are written together, there is no moment at which the state says `NO_DATA` but no notification
is queued, or the reverse.

```mermaid
sequenceDiagram
    participant A as Evaluator, zone A
    participant B as Evaluator, zone B
    participant S as Alert state store
    participant N as Notifier
    participant P as PagerDuty

    Note over A,B: both close bucket 14:04:00 after the same log record
    A->>S: insert episode ep_5f0c91d2 if absent, plus outbox row
    S-->>A: inserted
    B->>S: insert episode ep_5f0c91d2 if absent, plus outbox row
    S-->>B: already exists, nothing written
    N->>S: read pending outbox rows
    S-->>N: ep_5f0c91d2, NO_DATA, web-0142
    N->>P: trigger, dedup_key ep_5f0c91d2
    P-->>N: accepted
    N->>S: mark outbox row sent
```

### 16.2 Rule changes have to happen at the same point in the stream

Determinism has one weak spot: rule changes. Suppose Orchard edits a rule at 14:00:03. Evaluator A picks
up the change at 14:00:03.1 and evaluator B at 14:00:04.7. For 1.6 seconds they are evaluating different
rules, can reach different conclusions, and can create two different episodes — two pages.

Sextant removes the gap by sending rule changes **through the log**. When a rule changes, the control
plane writes a small control record into every partition in the tenant's shard set: "from this point,
Orchard's rules are at version 42". Each evaluator applies the change when it reads that record, so both
evaluators switch at exactly the same position in the stream, and remain identical.

What the change does to state depends on what changed:

- **The threshold.** The state — the 30 bucket sums and counts — does not depend on the threshold at all.
  So the new threshold applies at the very next bucket. If Orchard lowers the trigger from 90 to 85 and the
  current window averages 87, the instance fires within 10 seconds, not after a fresh 5 minutes.
- **The query, window or aggregation.** The state no longer means the same thing and must be rebuilt.
  The evaluator runs **one** query against storage for the new window — the last 5 minutes of the matched
  series — to fill the slots, then continues from the stream. Sextant sees about 40,000 rule edits a day,
  so this is `40,000 ÷ 86,400 ≈ 0.5` queries per second. If that query fails, the instance starts empty and
  evaluates once its window reaches 80% coverage, at most 5 minutes later.
- **A new rule** is the same as a changed query.
- **A deleted rule** drops its instances; any open episodes are closed with a "rule deleted" notification.

The rule version is recorded in every transition, so "why did this fire?" can always be answered against
the exact rule that was in force.

### 16.3 The notifier: grouping, silences and suppression

The notifier turns committed transitions into messages people can act on. Three mechanisms matter.

**Grouping.** Orchard's rule says `group_notifications_by: [service]`. When the checkout traffic surge from
Part 11.3 pushes all 40 hosts over the threshold within 6 seconds, the notifier does not send 40 messages.
It waits 10 seconds after the first transition for others in the same group (the **group wait**), then
sends one: "Checkout host CPU sustained above 90% — 40 hosts: web-0142, web-0143, …". Further changes to
the same group are batched and sent at most every 5 minutes, and a still-open alert is re-sent every 4
hours as a reminder. These are the same ideas, and largely the same defaults, as Prometheus's
Alertmanager.

**Silences and maintenance windows.** A customer can silence notifications matching some tags — "service
checkout, 02:00 to 03:00, database migration". Silences are applied in the notifier, not the evaluator.
The evaluator keeps tracking state, so when the silence ends Sextant knows immediately which alerts are
genuinely still firing, instead of waiting for them to re-trigger.

**Suppression.** If a host's liveness rule is in `NO_DATA`, other alerts for that host are held back
(Part 14.4). The general form — "while alert X is firing, suppress alerts matching Y" — lets a customer
express "if the whole data centre is unreachable, do not also page me about each service in it".

### 16.4 Delivering to systems that may fail or repeat

**PagerDuty** has deduplication built in. Its Events API accepts a `dedup_key`; events with the same key
belong to the same incident. Sextant uses the `episode_id` as the `dedup_key`, for both the "trigger" and
the "resolve" events. So if the notifier sends the trigger, crashes before marking the outbox row as sent,
restarts, and sends it again, PagerDuty recognises the second send as part of the same incident and does
not page again. From the on-call engineer's point of view, delivery is exactly once.

**Slack and email** have no such key. The notifier claims an outbox row with a short lease, sends, and
then marks it sent. If it crashes in the instant between sending and marking, the row will be sent again
after the lease expires — a duplicate Slack message. Sextant accepts that small risk, because the
alternative (marking before sending) risks never sending at all, and for alerts a duplicate is far better
than a silence.

**Retries and fallbacks.** Failed deliveries are retried with exponential backoff for up to 5 minutes. If
a channel is still failing after that — Slack is down, say — the notifier sends to the rule's fallback
channel (email or SMS) and records that it did so. Each channel also has a rate limit (Slack allows about
one message per second per channel), so bursts are queued and combined rather than dropped.

**Webhooks** are signed with a per-channel secret so receivers can verify they came from Sextant, have a
5-second timeout, and follow the same retry rules.

On a normal day the notifier sends about 2.1 million notifications, an average of 24 per second. During a
large cloud-provider outage that number has reached 40 times normal for half an hour. Grouping is what
keeps that survivable: tens of thousands of instances changing state in a few minutes become a few
thousand grouped messages.
---

## Part 17 — Sharding, tenants, and the cardinality explosion

The question's last "strong answer" item is sharding, and containing a tenant whose tags cause a
cardinality explosion. Part 2 established that series are the expensive thing. This part shows what one
tenant can do to them in a minute, and the four layers that contain it.

### 17.1 The incident, as it would happen with no limits

At 14:20:00, Pellucid Games deploys a change to its game-session service. An engineer, debugging a
latency problem, has added the request's ID as a tag on the `http.request.duration` metric, so that slow
requests can be found by ID. It looked harmless in testing, where there were a dozen requests.

In production, Pellucid serves 40,000 requests per second. Every request has a new ID, so every request
creates a new series:

```
new series per second = 40,000
new series per hour   = 40,000 × 3,600 = 144,000,000
```

More new series per hour than Sextant's entire 100 million active series.

Now look at what did **not** change much — the point rate. Pellucid normally sends:

```
1,200,000 series ÷ 10 seconds = 120,000 points per second
```

With the new tag, each request contributes one point, so the rate becomes about 160,000 points per second
— an increase of a third. Pellucid's points-per-second allowance is 200,000, so the rate limit does not
fire at all. Compare the rate at which Pellucid normally creates series: with a typical series lifetime
of two days, `1,200,000 ÷ 172,800 seconds ≈ 6.9 new series per second`. The new rate is 40,000:

```
40,000 ÷ 6.9 ≈ 5,800 times the normal rate of series creation
```

**A 33% rise in points and a 5,800-fold rise in new series.** That one comparison is the reason Part 2.5
said the most important limit is on series, not points.

Follow it into the ingesters. Pellucid's series live on 8 ingester pairs (Part 17.5 explains why 8).
Each new series lands on one pair and occupies about 8 KB on both of its members:

```
new series per pair    = 40,000 ÷ 8 = 5,000 per second
memory per ingester    = 5,000 × 8 KB = 40 MB per second
free memory per ingester ≈ 64 GB − 25 GB of head − 9 GB of other use = 30 GB
time to run out        = 30,000 MB ÷ 40 MB per second = 750 seconds ≈ 12.5 minutes
```

At about 14:32, all 16 of Pellucid's ingesters run out of memory and are killed by the operating system.
They restart and replay the log (Part 7.7) — which contains the same 40,000 new series per second — and run
out of memory again. The cause is now stored in the very log used for recovery, so recovery reproduces
the failure. That kind of input, which crashes every process that reads it, is called a **poison pill**.

Those 16 ingesters also hold data for other tenants. Part 17.5 works out that about 70% of Sextant's
tenants share at least one ingester pair with Pellucid. All of them lose recent-data queries for part of
their series. Alerting is not directly affected, because evaluators are separate consumers, and their
state is kept per *group* (per host or per service), not per series — so Pellucid's new series join
existing groups instead of creating new instances. That is a useful property, but it is luck of the rule
design, not a defence. Here is the defence.

### 17.2 Layer 1: a series limit, enforced where series are created

The only component that knows whether a point belongs to a new series is the ingester that holds the
series (Part 6.1). So that is where the series limit is enforced. Two limits matter:

- **A per-tenant active-series limit.** Pellucid's contract allows 1.5 million, 25% above its normal 1.2
  million.
- **A per-metric series limit.** No single metric name may have more than 200,000 active series in one
  tenant, unless the tenant has asked for more for that metric.

Each ingester enforces its share of each limit. Pellucid is spread across 8 pairs, so each pair allows
`200,000 ÷ 8 = 25,000` series per metric and `1,500,000 ÷ 8 = 187,500` series in total for Pellucid, with
10% tolerance because hashing never spreads series perfectly evenly. When an ingester reads a point that
would create a series beyond the limit, it drops the point and counts it. Points for **existing** series
are never dropped.

Replay the incident with limits. `http.request.duration` normally has about 3,000 series, so about 375
per pair. New series arrive at 5,000 per second per pair:

```
time to reach the per-metric limit = (25,000 − 375) ÷ 5,000 per second ≈ 5 seconds
```

By 14:20:05, the ingesters are dropping every new `http.request.duration` series. Memory added in those 5
seconds: about 200,000 series × 8 KB × 2 copies = 3.2 GB across the platform, which nobody notices.

Two details make this robust:

- **The per-metric limit trips before the per-tenant limit.** The tenant limit would have taken
  `(1,500,000 − 1,200,000) ÷ 40,000 = 7.5 seconds` to reach, and when it trips it rejects *every* new
  series for the tenant — including the series of a new host Pellucid's autoscaler just started, which
  would then be invisible. The per-metric limit contains the damage to the one metric that caused it.
  Pellucid's other 1.2 million series, its other dashboards and its alerts keep working normally.
- **The limit is applied in log order, so replay applies it identically.** An ingester replaying the log
  after a restart rejects the same series at the same point. The poison pill no longer poisons anything.

### 17.3 Layer 2: telling the customer exactly what happened

A limit that drops data silently is almost as bad as no limit: the customer's chart just stops making
sense, and nobody knows why. So every rejection is reported, in three places:

1. **A series in the tenant's own account**:
   `sextant.ingest.series_rejected{metric:http.request.duration, reason:per_metric_limit}`, so the
   customer can put it on a dashboard and alert on it like anything else.
2. **A notification** to the tenant's administrators within a minute of the limit first tripping.
3. **A diagnosis**, which is the part that saves hours. When a metric's new-series rate jumps above ten
   times its normal level, the ingesters start estimating, for each tag on that metric, how many distinct
   values it has. They do this with a **HyperLogLog** — a small fixed-size data structure that estimates
   how many distinct values it has seen, using about 3 KB of memory for an error of about 1.6%, however
   many values pass through it. The notification then says:

```
http.request.duration has hit its series limit.
In the last 10 minutes:
    tag request_id   ≈ 24,000,000 distinct values   ← this tag is unbounded
    tag endpoint                86 distinct values
    tag status_code              6 distinct values
    tag host                 4,800 distinct values
```

(`40,000 per second × 600 seconds = 24 million`.) The engineer who made the change knows within minutes
which tag to remove, instead of spending the afternoon wondering why the chart has gone flat.

The sketches are only created for metrics whose series rate has jumped, which keeps their cost
negligible. Keeping one for every tag of every metric of every tenant would cost tens of gigabytes for no
benefit on a normal day.

### 17.4 Layer 3: removing the tag at the intake

The ingester's limit protects memory, but the points still travel through the intake and the log. Once
the diagnosis has identified an unbounded tag, the intake can act on it, because "this point has a tag
with the key `request_id`" is something the intake can check without any lookup. Tenants choose, per
metric or for the whole account, what happens:

- **Strip the tag** (the default for tenants who opt in): the intake removes `request_id` from
  `http.request.duration` points before writing them, so they fall back into their normal 3,000 series.
  Pellucid's latency metric keeps working, without the tag it should never have had.
- **Reject points carrying the tag**, with an error in the intake's response that names it.

Tenants can also configure, ahead of time, which tags each metric may carry; any other tag is stripped on
arrival. Large customers tend to do this for their highest-volume metrics so that an accidental tag never
reaches storage.

### 17.5 Layer 4: shuffle sharding, for what the limits do not cover

Limits protect the resources you know about. Other failures are harder to anticipate: a malformed report
that triggers a bug and crashes the ingester process that reads it, or a query that an ingester handles
pathologically. For those, the question is how many tenants share a machine with the tenant that
triggered the problem.

If every tenant's series were spread across all 32 ingester pairs, the answer would be "all of them": one
tenant's poison pill would crash all 64 ingesters. **Shuffle sharding** gives each tenant a randomly chosen
subset of the pairs, sized to its series count — one pair per 150,000 series, with a minimum of 4:

| Tenant | Active series | Pairs assigned |
| --- | --- | --- |
| Orchard Foods | 180,000 | 4 (the minimum) |
| Pellucid Games | 1,200,000 | `1,200,000 ÷ 150,000 = 8` |
| Brightwater Bank | 7,000,000 | 32 (all of them) |

How much protection does that give? Take a small tenant with 4 pairs, and suppose all 8 of Pellucid's pairs
fail. Count the ways to choose 4 pairs from 32:

```
C(32, 4) = (32 × 31 × 30 × 29) ÷ (4 × 3 × 2 × 1) = 863,040 ÷ 24 = 35,960
```

The small tenant is **completely** affected only if all 4 of its pairs are among Pellucid's 8:

```
C(8, 4) = 70 ways
probability = 70 ÷ 35,960 ≈ 0.19%
across 2,400 tenants: 2,400 × 0.19% ≈ 5 tenants lose all recent data
```

It is **untouched** only if all 4 of its pairs are among the other 24:

```
C(24, 4) = 10,626 ways
probability = 10,626 ÷ 35,960 ≈ 30%
```

So about 70% of tenants lose a part — typically a quarter — of their recent data, about 5 lose all of it, and
about 30% notice nothing. Without shuffle sharding, all 2,400 would lose all of it. That is a large
improvement, but it is not isolation, and it is worth saying so in an interview: **with 32 pairs, shuffle
sharding limits the damage; it does not prevent it.** More, smaller pairs would isolate better and cost
more machines. That is why the series limits come first and shuffle sharding second.

The largest tenants cannot be protected this way at all, because they are on every pair. Brightwater pays
for a stronger arrangement in Part 19, and its configuration changes are rolled out to a single pair first,
watched for an hour, and only then to the rest.

---

## Part 18 — Control plane and data plane: what keeps working when configuration is unavailable

### 18.1 The rule

Part 4 separated the **control plane** — the system that stores and changes configuration: tenants, API
keys, limits, rules, dashboards, notification channels — from the **data plane**, which accepts, stores,
evaluates and notifies. The rule connecting them is called **static stability**: *the data plane keeps
working, with its last known configuration, when the control plane is unavailable.* If the database
holding rules is down, Sextant cannot let customers edit rules, but it must keep evaluating the rules it
already has.

### 18.2 How each piece of configuration reaches the data plane

| Configuration | How it reaches the data plane | If the control plane is down |
| --- | --- | --- |
| API keys, tenant limits, shard assignments | Snapshot pushed to every intake server and ingester every 10 seconds; each keeps the last good copy | Keeps working; newly created API keys are not usable until it recovers |
| Alert rules | Control records written into the log (Part 16.2) | Evaluation continues; edits are refused with a clear error |
| Notification channels | Replicated to the notifier's own store | Delivery continues; channel edits are refused |
| Silences | Stored by the notifier itself, not the control plane | Can still be created and removed |
| Dashboards | Read by the web application from the control plane | Saved dashboards fail to load; ad-hoc queries still work |

Silences deserve their special treatment. The moment when people most need to silence alerts is during an
incident, which is also the moment when an outage of the control-plane database is most likely to be part
of the story. Prometheus's Alertmanager makes the same choice: silences live in the alerting component and
are shared directly between its replicas.

### 18.3 Changing a tenant's shard assignment

When a tenant grows — Pellucid reaches 1.35 million series and is entitled to a ninth pair — its shard
assignment changes. If series were assigned to pairs by `hash mod number_of_pairs`, going from 8 to 9 pairs
would change the answer for about 8 series in every 9, so nearly 90% of Pellucid's series would move.
Sextant instead uses **rendezvous hashing**: each series scores every pair in the tenant's set with a hash
of `(series key, pair)`, and goes to the highest-scoring pair. When a ninth pair is added, a series moves
only if the new pair now has its highest score, which happens for about 1 series in 9 — 11% of them
instead of 89%.

A moved series now has its recent points on its old pair and its new points on its new pair, so for the next
3 hours queriers ask both, using the shard history the control plane keeps. An alert instance whose series
moved loses its window history and spends up to 5 minutes warming up again; Sextant therefore schedules
shard changes for each tenant's quietest hour.

---

## Part 19 — Running in several Regions, so that losing one does not stop alerting elsewhere

The fourth follow-up asks how to run in several regions so that losing one does not stop alerting in the
others. The answer has a cheap part and an expensive part, and the design in Part 12 is what makes the cheap
part possible.

### 19.1 What has to be true

"Losing one Region does not stop alerting in the others" sounds like a property you add at the end. It is
really a list of things that must **not** exist: no component in the alerting path of one Region may depend
on anything in another. A single global alert-state database in us-east-1, a single global authentication
service, a rule store read across Regions — any of these turns the loss of one Region into the loss of
alerting everywhere.

So each Sextant Region is a complete, independent copy of the system in Part 4, with its own intake, log,
ingesters, evaluators, state store, notifier and configuration. Regions share nothing on the **hot
path** — the components that every point, query or alert passes through while the system is running.

### 19.2 The layout

Customers' data must often stay in a legal jurisdiction, so Sextant has two residency zones, each with two
Regions that back each other up:

| Region | Its pair | Share of tenants' series |
| --- | --- | --- |
| us-east-1 | us-west-2 | 45% |
| us-west-2 | us-east-1 | 25% |
| eu-west-1 | eu-central-1 | 18% |
| eu-central-1 | eu-west-1 | 12% |

Every tenant has a **home Region** where its data normally goes and its history is kept. Its configuration —
rules, channels, limits — is replicated asynchronously to the pair Region, typically within 5 seconds.

```mermaid
flowchart LR
    subgraph AGENTS["Orchard Foods agents"]
        A1["agent on web-0142"]
    end
    subgraph HOME["us-east-1, home Region"]
        H1["Intake, log, evaluators,<br/>notifier, ingesters"]
        H2[("History,<br/>15 months")]
        H1 --- H2
    end
    subgraph PAIR["us-west-2, pair Region"]
        P1["Intake, log, evaluators,<br/>notifier, ingesters"]
        P2[("Replicated rules<br/>and channels")]
        P1 --- P2
    end
    EXT["PagerDuty, Slack, email"]
    DMS["External heartbeat watcher"]

    A1 -->|"normally"| H1
    A1 -.->|"after 3 failed attempts in 30 s"| P1
    H1 -->|"notifications"| EXT
    P1 -->|"notifications"| EXT
    H1 -.->|"config, about 5 s behind"| P2
    H1 -->|"heartbeat every minute"| DMS
    P1 -->|"heartbeat every minute"| DMS
```

### 19.3 When a tenant's home Region fails

The agent knows both endpoints. After three failed attempts within 30 seconds, it switches to the pair
Region and sends its live reports there, while continuing to buffer for the home Region in case it returns.

In the pair Region, the evaluators already have Orchard's rules, so they begin evaluating as soon as data
arrives. What they do not have is the last 5 minutes of history, because that history is in the Region that
just failed. So rules with a 5-minute window cannot fire until their windows have filled to 80% coverage,
about 4 minutes after the switch. Add the 30 seconds of failed attempts and **Orchard's alerting has a gap of
about 4.5 minutes**, after which it works normally. State that number openly; it is the honest cost of not
copying every point to two Regions.

Two things that might go wrong do not. The pair Region has never seen Orchard's hosts before, so it cannot
mistake the move for silence and raise no-data alerts. And the home Region, if it is only partly broken —
say its intake is down but its evaluators are running — sees no new records on its partitions, so its
watermarks stop advancing and its evaluation pauses (Part 13.4). It does not decide that every Orchard host
has died.

**Capacity is where the expensive part lies.** If us-east-1 fails, its 45% moves to us-west-2, which
normally carries 25%: us-west-2 must suddenly carry `45 + 25 = 70%`, which is 2.8 times its usual load.
Keeping every tier in every Region ready for that would nearly double Sextant's cost. But the tiers are not
equally expensive, and they are not equally urgent:

- **Intake and evaluators** are what alerting needs. Together they cost about $33,000 a month for the whole
  platform (Part 22). Sextant keeps them sized, in every Region, to carry the pair's load as well as its own,
  for about $33,000 a month extra. Alerting for failed-over tenants works within minutes.
- **Ingesters and the query tier** are what dashboards need, and they are most of the bill. These are scaled
  out after a failover, which takes 20 to 30 minutes; the log holds 12 hours, so the new ingesters catch up
  completely. Until then, failed-over tenants can see alerts but have limited dashboards.

This is the payoff of evaluating rules on the stream. **Because alerting does not depend on storage, making
alerting survive the loss of a Region is cheap, even though making dashboards survive it is expensive.** A
design whose rules query storage would have to fail the whole storage tier over before a single alert could
fire.

### 19.4 Brightwater Bank: no gap at all, for a price

Brightwater cannot accept a 4.5-minute gap. Its agents **send every report to both Regions** all the time.
Both Regions evaluate Brightwater's rules continuously, so if one Region fails, the other already has full
windows and simply continues. Brightwater is 7% of Sextant's series, so this adds about 7% to ingestion,
evaluation and storage — which Brightwater pays for.

Both Regions now send notifications for the same episodes. PagerDuty deduplicates them when both Regions
compute the same `episode_id`, which they usually will, since both see the same points. But they can
occasionally decide at different buckets — one Region received a point late that the other did not — and
produce different IDs. So the pair Region's notifier waits 30 seconds before sending a Brightwater
notification and checks the home Region's delivery log, which is replicated to it. If the home Region has
already sent a matching notification (same rule, same group, start within 30 seconds), it skips it. If the
home Region is unreachable, it sends. When in doubt it sends, because two pages are better than none.

### 19.5 Who monitors the monitoring system?

Sextant cannot be the only thing telling Halyard that Sextant is down, because a Sextant that is down
cannot tell anyone anything. Two outside checks cover this:

- **Each Region's canaries are watched from its pair Region.** Part 21 describes the canaries.
- **An external heartbeat watcher**, run by a separate provider. Every Region's notifier sends it a
  heartbeat every minute. If it receives none from a Region for 3 minutes, it pages Halyard's on-call
  engineers through its own paging system. This is often called a **dead man's switch**, after the handle on
  a train that stops the train if the driver lets go: the alarm is raised by the *absence* of a signal, so it
  still works when the thing being watched cannot speak.

---

## Part 20 — Failures, end to end: what happens in each case

Every mechanism in the earlier parts exists to handle one or more of these. Reading them together is the
best check that nothing has been missed.

| # | Failure | What happens | Data lost? | Alerting affected? |
| --- | --- | --- | --- | --- |
| 1 | One ingester crashes | Its partner serves queries. It restarts from its snapshot and replays up to 30 minutes of log, in about 4 minutes (Part 7.7). | No | No |
| 2 | Both ingesters in one pair fail | The last 3 hours of 1/32 of the data cannot be queried until one returns. | No — it is in the log | No |
| 3 | A whole availability zone fails | Each pair loses at most one member; Kafka still has 2 of 3 replicas, enough for writes; the evaluator set in another zone continues; the intake in the remaining zones was sized for this (Part 22). | No | No |
| 4 | A Kafka broker fails | Its partitions elect new leaders in seconds; meanwhile the intake returns 503 for those partitions and agents retry. | No | Delayed by seconds |
| 5 | Object storage is slow or unavailable | Ingesters keep their blocks locally and retry uploads; queries older than 3 hours fail or come back partial. The 12-hour log is the deadline for fixing it. | No, within 12 hours | No |
| 6 | The compactor stops for a day | More, smaller blocks; long-range queries slow down; the newest day has no rollups yet, so queries use raw data for it (Part 8.4). | No | No |
| 7 | One evaluator machine fails | The other evaluator set continues; a replacement replays at most an hour of its partitions. | No | No |
| 8 | Both evaluator sets fail for some partitions | Rules for the instances on those partitions are not evaluated. The canary alerts for those partitions stop arriving within 3 minutes and Halyard's on-call is paged (Part 21). | No | **Yes**, for that slice |
| 9 | PagerDuty's API is down | Retries for 5 minutes, then the rule's fallback channel (Part 16.4). | No | Delayed, then rerouted |
| 10 | The control-plane database is down | The data plane runs on cached configuration; edits are refused (Part 18). | No | No |
| 11 | An agent's clock is 5 minutes wrong | The intake shifts its timestamps by the measured skew and reports it (Part 6.2). | No | No |
| 12 | A tenant creates series explosively | Per-metric limits trip within seconds; the tenant is told which tag; other tenants are unaffected (Part 17). | Only the rejected series | No |
| 13 | A Region fails | Agents move to the pair Region; alerting resumes in about 4.5 minutes, or with no gap for dual-shipped tenants (Part 19). | Points buffered by agents are delivered when the home Region returns | Gap of about 4.5 minutes |

Two patterns stand out. First, in almost every row the answer to "is data lost?" is no **because of the log**:
it is the copy that survives whatever else fails. Second, the answer to "is alerting affected?" is no in
every row except 8 and 13, **because alerting reads the log, not storage**: storage failures, which are the
most common and the most complex, never reach it.

---

## Part 21 — Watching the watcher: the signals that tell you Sextant is sick

### 21.1 Canary series: measuring freshness and correctness directly

A **canary** is synthetic traffic sent through the real system so that you measure what customers
experience instead of inferring it from internal metrics. In each Region, a canary agent writes one series
into **every** one of the 1,024 partitions every 10 seconds, `sextant.canary.value{partition:417}`, with a
value that increases by one each time. A canary reader queries each of them back continuously and records:

- **freshness**: the time from writing a point to being able to read it, per partition — the direct measure
  of the 15-second promise;
- **correctness**: whether the value read back is the value written, and whether any were skipped.

That is 1,024 series, about one hundred-thousandth of the 100 million real series, and it covers every
partition, so a single
broken partition shows up as a single bad canary.

### 21.2 Canary alerts: measuring alert latency end to end

Each partition also carries a canary **rule**, built so that it fires every two minutes: the canary's value
pattern crosses its threshold on a fixed schedule. The rule notifies an internal webhook, which records
the gap between the timestamp of the reading that should have triggered the alert and the moment the webhook
received it. That is the end-to-end alert latency — the 45-second promise — measured for real, per
partition, every two minutes. If a partition's canary alert does not arrive for 3 minutes, Halyard's
on-call engineers are paged through the external path from Part 19.5, because the thing that would normally
page them may be the thing that is broken.

### 21.3 The signals that matter

| Signal | Why it matters |
| --- | --- |
| Intake acceptance rate, and errors by reason (429, 503, invalid) | The first sign that customers' data is being refused |
| Consumer lag per partition, separately for ingesters and evaluators | Ingester lag means stale dashboards; evaluator lag means late alerts |
| Watermark delay per partition | The direct measure of how late alerts are, and the trigger for the "evaluation delayed" page (Part 13.4) |
| Canary freshness, p99 per Region | The 15-second freshness promise, measured |
| Canary alert latency, p99 per Region | The 45-second alert promise, measured |
| Notification delivery success and latency, by channel | Whether PagerDuty, Slack and email are actually receiving |
| Query latency by range class (up to 24 hours, up to 15 months) | The two dashboard promises |
| The 20 tenants closest to their series limits | Where the next cardinality incident is coming from |

### 21.4 Where Sextant's own metrics live

Sextant's own operational metrics are not stored in the production Sextant they describe. They go to a
small, separate Sextant deployment, in a different Region and a different cloud account. If the production
system fails, the system describing that failure is still running. It is the same principle as the external
heartbeat watcher, applied to everything else.
---

## Part 22 — Capacity and cost, derived

### 22.1 The prices used

Cloud prices vary by provider, Region, instance family and discount, so this part uses round figures and
says what they are. The aim is to get the proportions right, because the proportions are what tell you
where to spend engineering effort.

- A 32-core server with 64 to 128 GB of memory: **about $1,100 a month**.
- A storage-optimised Kafka broker with local NVMe disks: **about $1,500 a month**.
- Data crossing between availability zones: **$0.01 per GB in each direction**, so $0.02 per GB that
  crosses.
- Object storage: **$0.023 per GB per month**, and **$0.0004 per 1,000 read requests**.
- A month is 30.4 days, which is **2,626,560 seconds**.

### 22.2 Tier by tier

**Intake.** Each core parses, validates and re-batches about 50,000 points per second. At the
14-million-point peak:

```
14,000,000 ÷ 50,000 = 280 cores at peak
```

If one of the three zones fails at peak, the remaining two must carry everything, so each zone needs half
the load rather than a third — 1.5 times its normal share:

```
280 × 1.5 = 420 cores → 14 servers with 30 usable cores each → 14 × $1,100 = $15,400
```

That gives the intake a capacity of `14,000,000 × 1.5 = 21 million points per second`, the figure Part 5.5
used for granting backlog.

**Log.** Part 6.6 sized it at 18 brokers: `18 × $1,500 = $27,000`.

**Cross-zone traffic.** Count the bytes that cross zones:

```
intake → partition leader: the leader is in another zone 2 times out of 3
                           = 250 MB/s × 2/3              ≈ 167 MB/s
leader → two followers in other zones = 250 MB/s × 2     = 500 MB/s
consumers: read from a replica in their own zone (Kafka's "follower fetching")  ≈ 0
total                                                    ≈ 667 MB/s
per month: 667 MB/s × 2,626,560 s ≈ 1,752,000 GB
cost:      1,752,000 GB × $0.02   ≈ $35,000
```

**Ingesters.** Part 2.4 gave the memory: 1.6 TB in total. The CPU is the tighter constraint. Every point is
appended twice (once per pair member), and Sextant's measured planning figure is 30,000 appends per second
per core, including decoding:

```
average appends   = 10,000,000 × 2 = 20,000,000 per second
cores at average  = 20,000,000 ÷ 30,000 ≈ 667
at peak (× 1.4)   ≈ 933
plus 40% for answering queries about recent data ≈ 1,307 cores
servers           = 1,307 ÷ 28 usable cores ≈ 47 → 48, fully busy at peak
at a 75% target   = 48 ÷ 0.75 = 64 servers
memory per server = 1.6 TB ÷ 64 = 25 GB of head
cost              = 64 × $1,100 = $70,400
```

The 75% target is what gives the "18.7 million points per second" of ingester capacity mentioned in Part
5.5: `14,000,000 ÷ 0.75 ≈ 18.7 million`.

**Evaluators.** Part 12.4: 100 cores per complete set at average load.

```
per set at peak       = 100 × 1.4 = 140 cores
at a 75% target       = 140 ÷ 0.75 ≈ 187 cores → 6 servers
two sets              = 12 servers, each holding 144 GB ÷ 6 = 24 GB of state
plus combiners and the query-based 4% of rules = 4 servers
total                 = 16 × $1,100 = $17,600
```

**Query tier.** At peak, dashboards ask 12,000 panel queries per second (Part 1.1). The results cache saves
about 85% of the work (Part 9.5), leaving the equivalent of `12,000 × 15% = 1,800` full queries per second.
Sextant's measured CPU cost per query has a median of 15 ms but a mean of 120 ms, because a few long-range,
high-cardinality queries cost far more than the rest:

```
1,800 queries per second × 0.120 seconds = 216 cores busy on average at peak
at a 60% target (this tier serves people waiting at a screen) = 360 cores → 12 queriers
plus 12 store gateways, 8 cache servers, 4 query frontends = 36 servers
cost = 36 × $1,100 = $39,600
```

The 160 queries per second of query-based rules (Part 12.6) and the occasional rule warm-up query (Part
16.2) are included in that load; together they are under 10% of it.

**Compactors.** Six servers, sized so that a day-long backlog can be cleared in about 6 hours while keeping
up with new data: `6 × $1,100 = $6,600`.

**Object storage.** About 56 TB including indexes (Part 8.6), plus reads by the store gateways on cache
misses, about 2,000 per second on average:

```
storage = 56,000 GB × $0.023                      ≈ $1,300
reads   = 2,000 × 2,626,560 ≈ 5.25 billion a month
        = 5,250,000 thousands × $0.0004             ≈ $2,100
total                                              ≈ $3,400
```

**Control plane, notifier, alert state store and their databases:** about $15,000.

### 22.3 The total, and what it means per series

| Tier | Monthly cost | Share |
| --- | --- | --- |
| Ingesters | $70,400 | 30.6% |
| Query tier | $39,600 | 17.2% |
| Cross-zone traffic | $35,000 | 15.2% |
| Log (Kafka brokers) | $27,000 | 11.7% |
| Evaluators | $17,600 | 7.7% |
| Intake | $15,400 | 6.7% |
| Control plane, notifier, databases | $15,000 | 6.5% |
| Compactors | $6,600 | 2.9% |
| Object storage | $3,400 | 1.5% |
| **Total** | **$230,000** | |

```
per active series per month = $230,000 ÷ 100,000,000 = $0.0023
points per month            = 10,000,000 × 2,626,560 ≈ 26.3 trillion
per billion points          = $230,000 ÷ 26,300     ≈ $8.75
```

$0.0023 per series is inside the $0.003 target from Part 1.3, with some room for growth.

Running in four Regions adds the cross-Region failover capacity from Part 19.3: intake and evaluators sized
for the pair Region's load as well, about **$33,000** more (14%). Brightwater's dual-shipping adds about 7%
to ingestion, the log, evaluation, storage and compaction — `7% × $175,400 ≈ $12,300` — which is billed to
Brightwater.

### 22.4 What the bill tells you to work on

Group the table by what each cost is actually paying for:

- **Holding series in memory** (ingesters): 31%. This is set by the active-series count.
- **Moving bytes** (Kafka brokers plus cross-zone traffic): 27%. This is set by the point rate and by how
  well each point is compressed in the log.
- **Answering queries**: 17%.
- **Keeping 15 months of history**: 1.5%.

So the work that matters, in order:

1. **Keep the series count honest.** Limits, tag allow-lists, per-series pricing, the churn report from
   Part 8.6. A 10% reduction in active series saves about $7,000 a month.
2. **Make each point smaller in the log.** Larger batches and better compression that bring 25 bytes per
   point down to 15 would cut both the broker and cross-zone costs by about 40% — about $25,000 a month.
   A more radical option is a Kafka-compatible log that writes directly to object storage instead of
   replicating between zones, which several systems now offer; it removes most of the cross-zone bill in
   exchange for writes taking hundreds of milliseconds to about a second. A metrics pipeline with a
   15-second freshness target can afford that. A payments pipeline could not.
3. **Do not spend engineering time making storage cheaper.** Halving the cost of object storage would save
   $1,700 a month.

---

## Part 23 — When not to build this

Everything above is a real cost: a log, a fleet of ingesters, a second evaluation engine, a compactor, two
kinds of limits, shuffle sharding and a multi-Region failover plan. Do not pay for it unless you have the
problem it solves.

**If you are one organisation with a few million active series or fewer, stop here and run Prometheus.**
Run two identical Prometheus servers scraping the same targets, and let Alertmanager deduplicate their
alerts. Add Thanos or Grafana Mimir if you need retention beyond local disk or a single view across several
clusters, or buy a hosted service. Tenants, per-tenant limits, shuffle sharding and the intake tier all
disappear, because they exist only because Sextant has 2,400 customers who must not hurt each other.

**If you can reach your hosts, pull is simpler.** It gives you the `up` series without any extra work, and Part 5.1's
heartbeat and scrape-status series become unnecessary.

**If alerts can wait a minute, evaluate rules by querying.** The streaming evaluator in Part 12 exists because
Sextant's rules would read 12 times the write rate. Do the same arithmetic for your own system. Orchard Foods,
on its own, has 410 rules matching about 200 series each:

```
410 rules × 200 series × 30 points ÷ 60 seconds = 41,000 points read per second
```

That is trivial for one Prometheus server. A query-based ruler is the right design for Orchard alone; it
becomes the wrong design only at Sextant's scale.

**If nobody looks at data older than two weeks, skip downsampling.** Part 9.3 showed that rollups exist for
long-range queries. Without long-range queries, raw data and a 15-day retention are enough.

**If you never need percentiles across hosts, you can skip sketches** — but almost everyone eventually asks
for a fleet-wide p99, so this is rarely a saving for long.

The pieces that are **always** required, at any scale: a compressed per-series format with a tag index; a
limit on the number of series, not only on points; rules whose window aggregation is stated explicitly;
detection of series that stop reporting; and some way to find out that the monitoring system itself has
stopped working. Everything else should be added when you can point to the property of your workload that
requires it.

---

## Part 24 — Anti-patterns that show up in design reviews

**One row per point in a general-purpose database.** About 85 bytes a point instead of 1.4, and a B-tree
receiving random inserts at the full write rate (Part 3).

**Limiting points per second but not series.** Pellucid's incident raised the point rate by a third and the
series-creation rate 5,800-fold (Part 17.1). A points limit does not notice it.

**Tags with unbounded values.** Request IDs, user IDs, email addresses, full URLs including query strings,
timestamps. Each value is a new series. These belong in logs and traces, which are built to store one record
per event; metrics are built to store one series per *kind* of thing.

**Averaging percentiles, and storing averages in rollups.** The average of 500 per-host p99s said 162 ms
when the truth was 640 ms (Part 10.1); the average of two 5-minute averages said 72.5% when the truth was
54.1% (Part 8.3). Store sums, counts and sketches, and divide or read percentiles last.

**Alert rules as frequent queries against the storage that serves dashboards.** 120 to 720 million points
read per second, on the busiest machines in the system (Part 12.1).

**Deciding that a window is complete by the evaluator's own clock.** It evaluates incomplete windows on a
good day and produces hundreds of thousands of false no-data alerts on a bad one (Parts 13.1 and 14.2).

**A no-data alert on every rule.** One crashed host, 25 pages (Part 14.4). Use one liveness rule per host,
and suppress the rest while it is firing.

**The same threshold for firing and resolving.** Twelve notifications in 20 minutes about a host whose CPU
moved by 2.5 points (Part 15.1).

**Letting the server stamp the time.** It turns every retried report into duplicate points (Part 6.5).

**Sending a series to a different partition when its own is unavailable.** It keeps the intake responsive
for a few seconds and splits the series permanently (Part 6.4).

**A global dependency in the alerting path.** One shared database or authentication service turns the loss
of one Region into the loss of alerting in every Region (Part 19.1).

**Monitoring the monitoring system only with itself.** When it fails, the thing that would tell you is the
thing that failed (Parts 19.5 and 21.4).

**Keeping silences in the control-plane database.** The moment you most need to create one is during an
incident, which may include the control plane (Part 18.2).

---

## Part 25 — How to answer this in a 45-minute interview

A suggested allocation. The common failure in this question is spending 30 minutes on ingestion and
storage and reaching alerting — where the follow-ups are — with five minutes left.

**Minutes 0–5: ask the five questions, answer them yourself, and state the targets.**

- *Push or pull?* Push from an agent that pulls locally, because a hosted service cannot reach customer
  hosts; recover pull's `up` signal with a heartbeat series. (Parts 1.2, 5.1)
- *Retention and resolution?* Raw 10-second data for 15 days, 5-minute rollups for 90 days, 1-hour rollups
  for 15 months. (Part 1.2)
- *Average or every reading; per host or fleet?* Make the rule state its window aggregation and its
  group-by explicitly, and show why with two lines of arithmetic. (Part 11)
- *Late data, and series that stop?* Store late points but do not alert on them; detect silence against the
  watermark. (Parts 13, 14)
- *Acceptable delay?* 45 seconds at p99 to the provider. (Part 13.6)

Then the targets: 99.99% ingestion availability, 15-second freshness, 45-second alerts, dashboards under 1
second for a day and under 3 seconds for 15 months, and a cost per series.

**Minutes 5–10: the arithmetic, because the hint asks for it and it decides everything after.** Ask for the
reporting interval; at 10 seconds, 10 million points per second is 100 million active series. 864 billion
points a day, 13.8 TB uncompressed, 1.21 TB compressed; all three tiers about 48 TB and about $1,100 a month.
Then the head: 8 KB per series, two copies, 1.6 TB of memory. Say the conclusion out loud: the bytes are
cheap and the series are expensive, so the important limit is on series.

**Minutes 10–17: the architecture.** Draw Part 4's picture. Give the four reasons for the log: acceptance
independent of storage health, two independent consumers, recovery by replay, absorbing bursts. Sketch the
storage engine: head, 120-point chunks with delta-of-delta timestamps and XOR values, inverted index,
two-hour blocks in object storage, compaction and downsampling.

**Minutes 17–27: alerting, which is where the question is really decided.** The 12-times read amplification
of rules as queries. Rules as window aggregations maintained on the stream, in a 30-slot ring per instance.
Two-stage aggregation for fleet-level rules, and why it needs mergeable aggregates. Event time and the
watermark: what it buys (completeness, determinism, safety when slow) and the 41-second latency budget,
pointing out that most of it is deliberate waiting.

**Minutes 27–37: the four follow-ups.**

- *A host that stops sending:* threshold rules cannot see it; detect against the watermark, not the clock —
  234,000 false alerts otherwise; listen for goodbyes; one liveness rule per host.
- *Flapping:* twelve notifications become one with hysteresis and a recovery period; flap detection as a
  backstop.
- *p99 across 500 hosts:* 162 ms reported, 640 ms true. Send histograms, merge them, read the percentile
  last; relative-error sketches and what they cost.
- *Several Regions:* independent Regions with no shared hot-path dependency; alerting fails over cheaply
  because it does not depend on storage; a 4.5-minute gap, or dual-shipping for tenants who pay.

**Minutes 37–42: sharding and cardinality.** The `request_id` numbers: points up a third, series creation up
5,800 times. Per-metric limits enforced at the ingester, in log order so replay is safe; telling the customer
which tag; stripping it at the intake; shuffle sharding with its honest numbers.

**Minutes 42–45: cost, and what you would not build.** Ingesters and moving bytes are well over half the bill;
stored samples are 1.5%. Then say what you would drop for a single organisation with a few million series.

**The three sentences to make sure you say**, because they are the ones that separate answers:

> A series, not a point, is the unit of cost — so the limit that matters is on series.

> Alert rules should read the stream, not the database, and event time decides when a window is complete —
> so a slow pipeline delays alerts instead of inventing them.

> You can add histograms; you cannot add percentiles.

---

## What to take away

1. **Turn points per second into series before anything else, and ask for the interval to do it.** Ten
   million points per second is 100 million series at a 10-second interval and 600 million at 60 seconds. The
   question gives you the easy number; the design depends on the hard one.

2. **Compressed samples are cheap; active series are expensive.** Fifteen months of Sextant's history is
   about 56 TB: $1,300 a month to store, $3,400 including the reads, which is 1.5% of the bill. Holding 100
   million series in memory is 31% of it. Spend your effort accordingly.

3. **Put a durable log between acceptance and storage.** It makes ingestion independent of storage health —
   which is what "availability over consistency" means here — and it gives storage and alerting independent
   copies of the same stream, and recovery by replay.

4. **Let the agent stamp the time, and correct its clock at the intake.** Source timestamps make retries
   harmless and alert windows correct; correcting skew keeps one bad clock from distorting everyone's
   watermark.

5. **Downsampling exists for query speed, not disk.** A 90-day chart reads 360 times fewer points from the
   1-hour tier than from raw data. Keep count, sum, minimum and maximum — never averages — and a
   reset-corrected increase for counters.

6. **You can add histograms; you cannot add percentiles.** The average of 500 per-host p99s was a quarter of
   the true fleet p99. Send distributions as relative-error sketches, merge them, and read the percentile
   last — and price them as what they are: values more than 400 times larger than a plain number.

7. **Make every alert rule state its window aggregation and its grouping.** "Above 90% for 5 minutes"
   fired or did not fire on the same data depending on the reading. A rule written as an aggregation over a
   window is also one that can be evaluated incrementally.

8. **Evaluate rules on the stream, not against storage.** Querying would read 12 to 72 times the write rate
   from the busiest machines. A 30-slot ring per rule instance, 144 GB in total, replaces it. Keep the query
   path only for long windows, where it costs 160 queries a second against rollups.

9. **Use event time and a watermark to decide when a window is complete.** It makes windows complete, makes
   duplicate evaluators deterministic, and means a slow pipeline pauses alerting instead of inventing
   234,000 no-data alerts.

10. **Silence is a signal, but only if nobody said goodbye.** Detect absence against the watermark, retire
    series on graceful shutdowns and cloud termination events, and use one liveness rule per host rather than
    a no-data setting on every rule.

11. **Stop flapping with two thresholds and a recovery period, and count episodes as a backstop.** Twelve
    notifications became one, and the one was correct.

12. **Get exactly one page from deterministic episode IDs, conditional writes, an outbox, and the provider's
    deduplication key.** Send rule changes through the log so both evaluators switch at the same record.

13. **Limit series where they are created, per metric before per tenant, and tell the customer which tag
    did it.** The per-metric limit contained Pellucid's incident in 5 seconds without touching its other
    1.2 million series. Shuffle sharding limits what slips past the limits; with 32 pairs it reduces the
    damage rather than preventing it, and it is worth saying so.

14. **Keep the control plane off the hot path, and keep Regions independent.** Because alerting does not
    depend on storage, making it survive the loss of a Region costs about 14% more, while making dashboards
    survive it would nearly double the bill.

15. **Do not rely on the monitoring system to report its own failure.** Canary series and canary alerts
    measure the freshness and alert-latency promises directly, and an external heartbeat watcher pages
    people when the canaries themselves go quiet.
