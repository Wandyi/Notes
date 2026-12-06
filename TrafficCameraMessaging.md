# Traffic Camera Messaging: Format Priorities, Large Payloads, and Lost Messages

**The question this answers.** *A city runs a messaging system that carries messages from traffic
cameras to back-end services. You are given three situations, and for each one a list of options.
Discuss them as you would with your team: which options you would pick, in what order, and why.*

1. **Format work.** Four pieces of work compete for the team's time: a message format standard,
   version management, error handling, and monitoring. How do you prioritize them, and what does each
   one involve?
2. **Large messages.** Some messages are too large for the current path. You can chunk them, stream
   them, separate the metadata from the payload, or send them off-peak. When does each fit, and what
   do you recommend?
3. **Lost messages.** The system is losing messages. You can add dead-letter queues, add retries,
   change retention settings, or set a time-to-live (TTL). Which of these would actually stop the loss,
   and what do you check first?

It was asked as an Amazon Software Engineer online assessment, in the "work simulation" format. You
read a short scenario, you are shown a set of options, and you rank or choose among them. Four
follow-up questions come with it, and this document answers all four:

- A new message version adds a required field, and some older cameras cannot be updated. How do
  consumers handle both versions? (Part 6.4)
- A camera loses connectivity for hours, then reconnects with a backlog. How does it send the backlog
  without delaying live messages? (Part 15)
- After you add retries, downstream event counts go *up*. What happened, and how do you fix it?
  (Part 22)
- How would you alert on message loss before a consumer team tells you data is missing? (Part 23)

The question looks easy because every option on every list is a real technique that real teams use.
That is the trap. The grader is not checking whether you know what a dead-letter queue is. They are
checking whether you can tell which option solves *this* problem, which ones solve a different
problem, and which ones make this problem worse. A candidate who says "I would do all four" has
given the weakest possible answer, because it shows they could not tell the options apart.

**What this document is.** A complete answer, built from a naive version that breaks, with every
number derived in visible steps. It uses one running system throughout: **Waymark**, the
camera-messaging platform of a fictional city called **Marrowby**. Every figure is about Marrowby's
4,200 cameras and five consumer teams, so that "large", "old" and "lost" always mean something
specific.

---

## How to read this document

The method is the same as in the other long documents in this repository. Build the naive thing
first. Run it in your head until it breaks. Only then introduce the mechanism that fixes it, after
you have seen why it is needed.

Three ideas carry the whole answer, one for each part of the question:

1. **Field devices outlive schemas.** A camera bolted to a pole in 2017 will still be sending
   whatever format it was shipped with in 2030, because changing it means sending a technician up a
   ladder. So the only work that cannot be postponed is the work that has to be *inside the message
   the camera sends*. That decides the priority order in Part A, and it is why a version number and a
   sequence number belong in the very first message any camera ever sends.
2. **A message should carry facts and a pointer to the bytes, not the bytes themselves.** Most of
   what consumers need *right now* from a 10 MB video clip is about 300 bytes: which camera, where,
   when, what kind of incident. The clip can follow a few seconds later through a path built for
   large files. Part B builds this up and shows why it beats the other three options for most of
   Marrowby's large messages.
3. **You cannot fix a loss you have not located.** A message can disappear before it reaches the
   broker, inside the broker, or after a consumer has read it, and each of the four options in Part
   C addresses a different one of those, or none of them. At Marrowby, it turns out that *none* of
   the four options on the list fixes any of the three leaks that were actually causing the loss.
   Part C shows how you would find that out with counting before you change a single setting.

Every term is defined the first time it is used. Every number comes from Marrowby's workload in
Part 1 and is re-derived where it is used, so you do not have to page back.

---

## Index

- [Part 0 — How a work-simulation question is graded](#part-0--how-a-work-simulation-question-is-graded)
- [Part 1 — The running system: Waymark at Marrowby](#part-1--the-running-system-waymark-at-marrowby)
- [Part 2 — The clarifying questions, and what each answer changes](#part-2--the-clarifying-questions-and-what-each-answer-changes)
- **Section A — Prioritizing the message format work**
  - [Part 3 — What it looks like when there is no standard](#part-3--what-it-looks-like-when-there-is-no-standard)
  - [Part 4 — Why the standard comes first: the cost of changing a camera](#part-4--why-the-standard-comes-first-the-cost-of-changing-a-camera)
  - [Part 5 — What the standard defines: the envelope, identifiers, time, and encoding](#part-5--what-the-standard-defines-the-envelope-identifiers-time-and-encoding)
  - [Part 6 — Version management: how old and new formats live side by side](#part-6--version-management-how-old-and-new-formats-live-side-by-side)
  - [Part 7 — Error handling: what happens to a message that is wrong](#part-7--error-handling-what-happens-to-a-message-that-is-wrong)
  - [Part 8 — Monitoring: what to measure, and why each number is there](#part-8--monitoring-what-to-measure-and-why-each-number-is-there)
  - [Part 9 — The order, and how to say it](#part-9--the-order-and-how-to-say-it)
- **Section B — Transmitting large messages**
  - [Part 10 — What the large messages are and what each consumer needs from them](#part-10--what-the-large-messages-are-and-what-each-consumer-needs-from-them)
  - [Part 11 — Option 1: chunking](#part-11--option-1-chunking)
  - [Part 12 — Option 2: streaming](#part-12--option-2-streaming)
  - [Part 13 — Option 3: separating metadata from payload](#part-13--option-3-separating-metadata-from-payload)
  - [Part 14 — Option 4: off-peak transmission](#part-14--option-4-off-peak-transmission)
  - [Part 15 — The camera that was offline for four hours](#part-15--the-camera-that-was-offline-for-four-hours)
  - [Part 16 — The recommendation, message type by message type, and what it costs](#part-16--the-recommendation-message-type-by-message-type-and-what-it-costs)
- **Section C — Finding and stopping message loss**
  - [Part 17 — What "we are losing messages" looked like at Marrowby](#part-17--what-we-are-losing-messages-looked-like-at-marrowby)
  - [Part 18 — The four places a message can disappear](#part-18--the-four-places-a-message-can-disappear)
  - [Part 19 — Locating the loss by counting at every hop](#part-19--locating-the-loss-by-counting-at-every-hop)
  - [Part 20 — The four options, one at a time](#part-20--the-four-options-one-at-a-time)
  - [Part 21 — Acknowledgments: handing over custody one hop at a time](#part-21--acknowledgments-handing-over-custody-one-hop-at-a-time)
  - [Part 22 — Duplicates: why the counts went up after retries](#part-22--duplicates-why-the-counts-went-up-after-retries)
  - [Part 23 — Alerting on loss before a consumer notices](#part-23--alerting-on-loss-before-a-consumer-notices)
  - [Part 24 — What Marrowby changed, in order](#part-24--what-marrowby-changed-in-order)
- [Part 25 — How the three parts depend on each other](#part-25--how-the-three-parts-depend-on-each-other)
- [Part 26 — When not to build all of this](#part-26--when-not-to-build-all-of-this)
- [Part 27 — Anti-patterns that show up in design reviews](#part-27--anti-patterns-that-show-up-in-design-reviews)
- [Part 28 — How to answer this in the assessment](#part-28--how-to-answer-this-in-the-assessment)
- [What to take away](#what-to-take-away)

---

## Part 0 — How a work-simulation question is graded

A normal system design interview asks you to draw a system. A work-simulation question hands you the
options and asks you to *choose* among them. That changes what a good answer looks like, and it is
worth being clear about this before you look at a single camera.

The grader is looking for four behaviors:

1. **You tie each choice to the situation.** "Retries are good for reliability" is true everywhere
   and therefore says nothing. "Retries help the cameras on cellular links, because their failures
   are short disconnections that succeed on the second attempt" is tied to this system.
2. **You say what each option costs, including the ones you pick.** Every option on these lists has
   a cost. Retries create duplicates. A longer retention period costs disk. A dead-letter queue
   needs someone to read it. If you name only benefits, the grader assumes you have not used the
   thing.
3. **You reject options, and say why.** At least one option in each list is a poor fit, and in Part
   C one of them causes loss rather than preventing it. Rejecting it with a reason scores higher than
   including it to be safe.
4. **You put things in an order and explain the dependencies.** "First X, because Y cannot be built
   without it" is a better answer than an unordered list, even if the list contains the same items.

There is one more behavior that separates strong answers from good ones: **you ask what you need to
know before choosing.** The page that hosts this question lists five clarifying questions. Part 2
goes through each of them, gives Marrowby's answer, and shows how a different answer would change
the design. If you remember one thing from Part 0, make it this: every recommendation in this
document is correct *for Marrowby's answers to those five questions*, and some of them would be
wrong for a city that answered differently.

---

## Part 1 — The running system: Waymark at Marrowby

Marrowby is a mid-sized city of about 900,000 people. Its transport department runs **Waymark**, the
platform that carries messages from the city's traffic cameras to the back-end services that use
them. Waymark is run by a platform team of six engineers. Five other teams consume its messages.

### 1.1 The cameras

Marrowby has **4,200 cameras**, bought in three batches over eight years. The three generations
behave very differently, and almost every hard decision in this document comes from that
difference. Read this table carefully; you will see these generations again in every Part.

| | Gen-A | Gen-B | Gen-C |
| --- | --- | --- | --- |
| Installed | 2017 | 2021 | 2025 |
| Count | 1,400 | 2,000 | 800 |
| Network link | 4G cellular (LTE) | 1,400 on fiber, 600 on LTE | fiber |
| Messaging protocol | MQTT 3.1.1, QoS 0 | MQTT 3.1.1, QoS 1 | MQTT 5, QoS 1 |
| Message format today | JSON, no version field | JSON, different field names from Gen-A | JSON with a `schema` field |
| Local storage for unsent messages | 32 MB flash, overwrites oldest when full | 8 GB SD card | 128 GB SSD |
| How firmware is updated | only by a technician on site | over the air, staged over 6 weeks | over the air, staged over 6 weeks |
| Clock source | battery-backed clock, synced by NTP once a day | NTP every hour | GPS |

Three terms in that table need defining before you go further.

**MQTT** is a lightweight publish/subscribe messaging protocol designed for small devices on
unreliable networks. A device keeps one long-lived TCP connection to an **MQTT broker** and
*publishes* messages to named *topics*, such as `cams/0412/detections`. Other programs *subscribe*
to topics and receive the messages.

**QoS**, short for quality of service, is MQTT's delivery promise, chosen per message:

- **QoS 0, "at most once".** The device sends the message and forgets it. There is no
  acknowledgment. If the cellular link drops while the bytes are in flight, the message is gone, and
  neither side knows.
- **QoS 1, "at least once".** The device keeps the message until the broker replies with an
  acknowledgment packet called `PUBACK`. If no `PUBACK` arrives, the device sends the message again.
  The message can therefore arrive twice, but it is not silently lost on that hop.
- **QoS 2, "exactly once"** between the device and the broker, using a four-step handshake. No
  Marrowby camera uses it, and Part 22 explains why you would not want it to.

Remember that Gen-A uses QoS 0. It was configured that way in 2017 to save cellular data. It is one
of the three leaks Part C finds.

**Over-the-air update (OTA)** means pushing new firmware to a device over its network link. Gen-B and
Gen-C support it. Marrowby's policy is to roll firmware out in stages, 1% of cameras, then 10%, then
50%, then all, with a pause at each stage to watch for problems. A full rollout takes six weeks.
Gen-A does not support it at all: new firmware is loaded by a technician who drives to the site,
raises a lift, and plugs a laptop into the camera.

### 1.2 What the cameras send

Each camera sends some mix of five kinds of data. The numbers below are measured averages over a
normal weekday.

**Vehicle detections.** Every time a vehicle crosses a camera's detection line, the camera emits a
small record: lane, direction, vehicle class, estimated speed. A camera sees on average one vehicle
every two seconds, so 0.5 detections per second. Across the city:

```
4,200 cameras × 0.5 detections per second = 2,100 detections per second, on average
```

The morning rush, 07:30 to 09:00, runs at three times the average:

```
2,100 × 3 = 6,300 detections per second at peak
```

Over a day:

```
2,100 per second × 86,400 seconds = 181,440,000 detections per day
```

Each detection is about 480 bytes as the cameras format it today, in JSON. That gives:

```
181,440,000 × 480 bytes = 87,091,200,000 bytes ≈ 87.1 GB per day
```

**Heartbeats.** Every camera sends a small health record every 30 seconds: uptime, temperature,
storage used, firmware version. Each is about 220 bytes.

```
4,200 cameras ÷ 30 seconds        = 140 heartbeats per second
140 × 86,400                      = 12,096,000 heartbeats per day
12,096,000 × 220 bytes            ≈ 2.66 GB per day
```

**Violation evidence.** 900 of the cameras are *enforcement* cameras: they photograph vehicles that
run a red light, speed, or drive in a bus lane, and the city issues a fine. Of the 900, 300 are
Gen-A, 400 are Gen-B (150 of those on LTE), and 200 are Gen-C. Each enforcement camera captures about
40 violations a day:

```
900 cameras × 40 violations per day = 36,000 violations per day
```

Each violation is a set of three still images (approach, in the intersection, rear plate) plus about
2 KB of metadata. Each JPEG image is about 350 KB:

```
3 images × 350 KB = 1,050 KB of image data
```

Today the cameras put the images *inside* the JSON message. JSON cannot hold raw binary, so the
images are encoded as **base64**, a scheme that represents every 3 bytes of binary as 4 text
characters. That makes them a third larger:

```
1,050 KB × 4/3        = 1,400 KB
1,400 KB + 2 KB       = 1,402 KB ≈ 1.4 MB per violation message
36,000 × 1.402 MB     ≈ 50.5 GB per day
```

The same images without base64 would be 36,000 × 1.05 MB = 37.8 GB a day. So Marrowby pays for about
12.7 GB a day of pure encoding overhead. Keep that in mind for Part B.

**Incident clips.** Cameras run software that detects crashes, stopped vehicles and wrong-way
drivers. When it fires, the camera saves a 20-second video clip. Marrowby sees about 1,800 incidents a
day, most of them false alarms that an operator dismisses in a few seconds. The clip size depends on
the camera:

```
Gen-A and Gen-B, 1080p at 4 megabits per second:
    4,000,000 bits/s × 20 s = 80,000,000 bits = 10,000,000 bytes = 10 MB

Gen-C, 4K at 12 megabits per second:
    12,000,000 bits/s × 20 s = 240,000,000 bits = 30 MB
```

About 1,500 of the daily incidents come from Gen-A and Gen-B cameras and 300 from Gen-C:

```
1,500 × 10 MB + 300 × 30 MB = 15 GB + 9 GB = 24 GB per day
```

Today, **none of these clips travel through Waymark at all.** They are too large. When an operator
wants to see one, they open the camera's management web page over the city's VPN and download it by
hand, which takes about 15 minutes. That is one of the reasons this question exists.

**Live video.** Operators in the Traffic Operations Center can watch any camera live. At most 64
streams are open at once, each at 4 megabits per second. This is a continuous stream, not a series of
messages, and it does not go through Waymark: it goes through a separate media server. Part 12 explains
why that separation is correct and should stay.

### 1.3 The path a message takes today

```mermaid
flowchart LR
    subgraph Field["On the street"]
        A["Gen-A cameras<br/>1,400, LTE, QoS 0"]
        B["Gen-B cameras<br/>2,000, fiber or LTE, QoS 1"]
        C["Gen-C cameras<br/>800, fiber, QoS 1"]
    end
    subgraph Edge["City data center"]
        MQ["MQTT broker cluster<br/>3 nodes"]
        GW["Ingestion gateway<br/>6 pods"]
    end
    subgraph Core["Event log"]
        K["Kafka cluster<br/>6 brokers, 3 copies of every message"]
    end
    subgraph Consumers["Consumer teams"]
        ST["Signal Timing"]
        TOC["Traffic Operations Center"]
        EN["Enforcement"]
        AN["Analytics"]
        FH["Fleet Health"]
    end
    A --> MQ
    B --> MQ
    C --> MQ
    MQ --> GW
    GW --> K
    K --> ST
    K --> TOC
    K --> EN
    K --> AN
    K --> FH
```

A message makes four hops:

1. **Camera to MQTT broker.** Over the camera's own network link. For Gen-B and Gen-C, the broker
   sends `PUBACK` when it has the message. For Gen-A, nothing is acknowledged.
2. **MQTT broker to ingestion gateway.** The gateway is a service written by the platform team. Its
   six copies, called *pods*, all subscribe to every camera topic and share the work between them.
   The gateway parses each message, adds a `received_at` timestamp, and decides which Kafka topic it
   belongs in.
3. **Gateway to Kafka.** **Kafka** is a distributed log: messages are appended to *topics*, each topic
   is split into *partitions*, and each partition is copied to three of the six brokers so that
   losing one machine loses nothing. Consumers read a topic at their own pace and remember how far
   they have read by storing an **offset**, which is simply the position of the last message they
   handled. Kafka deletes old messages after a **retention period**, which at Marrowby is 72 hours on
   every topic.
4. **Kafka to each consumer.** Each consumer team runs its own service, reads the topics it cares
   about, and stores its own offsets.

Two size limits matter for Part B. The MQTT broker rejects any single message larger than its
**maximum packet size**, and Kafka rejects any single message larger than the topic's
`max.message.bytes`. Kafka's default for that is about 1 MB. When violation messages grew to 1.4 MB,
the platform team raised both limits to 2 MB. That is the "current path" the question refers to, and
it is about to stop being big enough.

### 1.4 Who consumes the messages, and how fresh they need them

Every consumer has a different idea of what "on time" and "complete" mean. This table is the most
important one in the document, because almost every trade-off in Parts B and C is a trade between two
rows of it.

| Consumer | What it reads | How fresh it needs it | What it cannot tolerate |
| --- | --- | --- | --- |
| **Signal Timing** — adjusts traffic-light timing at 610 intersections from live counts | detections | within 2 seconds; a detection older than 10 seconds is useless to it | missing minutes of data from one intersection |
| **Traffic Operations Center (TOC)** — operators who watch for incidents and dispatch police or tow trucks | incidents, heartbeats | incident alert within 5 seconds; clip viewable within 60 seconds | missing an incident |
| **Enforcement** — turns violations into fines | violations | within 24 hours; the law requires the fine notice to be mailed within 14 days of the offense | losing a violation, or fining someone twice for the same one |
| **Analytics** — the city's data lake, used for road planning studies | everything | the next morning | gaps or duplicates, because both distort counts |
| **Fleet Health** — notices broken cameras and sends technicians | heartbeats | within 2 minutes | a camera that went silent without anyone noticing |

Read the "How fresh" column next to the "cannot tolerate" column and you can already see the tension.
Signal Timing wants the newest data immediately and does not care about old data. Analytics and
Enforcement care about *every* message and do not mind waiting hours. One system has to serve both.

### 1.5 The numbers in one place

Every later calculation uses these:

| Quantity | Value |
| --- | --- |
| Cameras | 4,200 (1,400 Gen-A, 2,000 Gen-B, 800 Gen-C) |
| Detections | 2,100 per second average, 6,300 at peak, 181.4 million a day, 480 bytes each |
| Heartbeats | 140 per second, every 30 seconds per camera, 220 bytes each |
| Violations | 36,000 a day from 900 enforcement cameras, 1.4 MB each as sent today |
| Incident clips | 1,800 a day, 10 MB (Gen-A/B) or 30 MB (Gen-C), not carried by Waymark today |
| LTE uplink per camera | about 2 megabits per second sustained |
| Fiber uplink per camera | about 100 megabits per second |
| Kafka retention | 72 hours on every topic |
| Size limits today | 2 MB on the Kafka violations topic, 1 MB on other topics; 2 MB at the MQTT broker, raised to 8 MB in late October 2026 (Part 10.2) |

---

## Part 2 — The clarifying questions, and what each answer changes

The question page suggests five things to ask before choosing anything. Each of them is there because
its answer changes a recommendation. Here are Marrowby's answers, and what you would do differently
if the answer were different. In the assessment, asking these out loud (or writing "I am assuming…")
is itself part of the score.

**1. What do the cameras send, and how large is the largest message?**

Marrowby's answer: a mix. Small detection records (480 bytes), small heartbeats (220 bytes), medium
violation evidence (1.4 MB), large incident clips (10–30 MB), and continuous live video.

Why it matters: the four large-message options in Part B fit different sizes and different shapes.
If the cameras sent only small event records, Part B would not exist. If they sent only continuous
video, the answer would be "use a media streaming system and keep it off the message bus entirely."
Because Marrowby sends a mix, the answer is a different path for each kind, which is the most common
real-world situation.

**2. Which consumers depend on the messages, and how fresh must the data be for each?**

Marrowby's answer: the table in Part 1.4.

Why it matters: freshness decides which messages may wait. If every consumer needed everything within
two seconds, off-peak transmission (Part 14) would be useless. Because Enforcement and Analytics can
wait hours, some bytes can travel later. And the fact that Signal Timing finds 10-second-old data
useless is exactly what tempts people to add a TTL — and Part 20 shows why that TTL, placed on the
shared path, would destroy Analytics' data.

**3. Can camera firmware be updated, how fast, and will old and new versions send at the same time?**

Marrowby's answer: Gen-A cannot be updated without a site visit; Gen-B and Gen-C can, over six weeks;
and yes, old and new versions will coexist, for years in Gen-A's case.

Why it matters: this is the single most important answer in the whole question. If every camera
could be updated overnight, version management would be a minor concern and the format standard could
be fixed later. Because Gen-A cannot be updated, **whatever Gen-A sends today, the platform must accept
until the last Gen-A camera is removed**, which Marrowby plans for 2031. That fact decides the priority
order in Part A and forces the gateway to act as a translator in Part B.

**4. What is the cameras' connectivity, and can they buffer locally while the network is down?**

Marrowby's answer: Gen-A is on cellular with only 32 MB of buffer; Gen-B and Gen-C have gigabytes of
buffer; most Gen-B and all Gen-C are on fiber.

Why it matters: buffering decides whether "just send it later" is even possible. A Gen-C camera can
hold days of data and send it off-peak. A Gen-A camera on a busy enforcement intersection fills its
32 MB buffer in about ten hours (Part 15 derives this), after which every new message overwrites an
old one. Connectivity also decides how long large uploads take: a 10 MB clip is under a second on
fiber and 40 seconds on LTE.

**5. Which message broker is in use, and what size limit does it enforce?**

Marrowby's answer: an MQTT broker at the edge and Kafka in the core; 2 MB limits that have already
been raised once.

Why it matters: the broker decides which of the Part C options even exist as settings. Kafka has
retention but no built-in dead-letter queue and no per-message TTL. Amazon SQS has a built-in
dead-letter queue and retention but no per-message TTL. RabbitMQ has per-message TTL and dead-letter
exchanges. Part 20.5 has a table. And the size limit decides how many message types count as "large."

With those answers in hand, you can start choosing.

---

# Section A — Prioritizing the message format work

The first situation: four pieces of work compete for the platform team's time — a message format
standard, version management, error handling, and monitoring. You are asked to put them in order and
say what each involves.

Before ordering anything, look at what happens when none of the four exists. That is roughly where
Marrowby is today.

## Part 3 — What it looks like when there is no standard

Here is the same event — a car crossing lane 2 northbound at 75.6 km/h at 08:14:07 local time on 10
November 2026 — as each generation of camera sends it today.

Gen-A:

```json
{"cam":"MRB-0412","ts":"11/10/2026 08:14:07","ln":2,"dir":"N","cls":3,"spd":47}
```

Gen-B:

```json
{"deviceId":"10.44.18.212","eventTime":1794316447,"laneNo":2,"heading":0,"vehicleType":"car","speedKmh":75.6}
```

Gen-C:

```json
{"schema":"detection","camera":"MRB-C-0090","time":"2026-11-10T13:14:07.412Z",
 "lane":{"index":1,"from":"left"},"class":"PASSENGER_CAR","speed":{"value":75.6,"unit":"km/h"}}
```

These three records describe the same kind of fact, and almost every field disagrees. Go through them
one at a time, because each disagreement has already caused a real bug at Marrowby:

- **Time.** Gen-A sends local time as text with no time zone. Gen-B sends seconds since 1970 in UTC.
  Gen-C sends UTC as text with milliseconds. On Sunday 1 November 2026, clocks in Marrowby went back
  from 02:00 to 01:00 for the end of daylight saving time, so every Gen-A timestamp between 01:00 and
  01:59 happened twice. Analytics' hourly counts for that hour were double the true number, and
  nobody could tell which half of the records came from the first 01:00.
- **Camera identity.** Gen-A sends an asset tag. Gen-B sends its IP address. When the cellular
  carrier reassigned IP addresses to the 600 Gen-B cameras on LTE, three days of their detections
  were attributed to the wrong intersections.
- **Speed units.** Gen-A sends miles per hour without saying so (the 2017 vendor was American). 47
  mph is 75.6 km/h. A Signal Timing engineer read `spd` as km/h, and for two weeks the system believed
  that traffic at every Gen-A intersection was moving 38% slower than it was.
- **Lane numbering.** Gen-A and Gen-B number lanes from 1, starting at the curb. Gen-C numbers them
  from 0, starting from the center line. "Lane 2" in Gen-A and "index 1 from left" in Gen-C are the
  same lane on a three-lane road and different lanes on a four-lane road.
- **Version.** Only Gen-C says what kind of message it is, and none of them say *which version* of
  that kind. When Gen-B firmware 4.1 renamed `vehicleType` values from `"car"` to `"passenger"`, there
  was no field a consumer could check to know which vocabulary a message used.

Now look at the consumer side. Each of the five consumer teams wrote its own parser, and each parser
has three branches, one per generation:

```
5 consumer teams × 3 camera formats = 15 hand-written parsers
```

Those 15 parsers do not agree with each other. Analytics treats a missing speed as zero. Signal Timing
treats it as "no data". Enforcement throws an exception, which crashes its consumer, which restarts,
reads the same message again, and crashes again. (Part 7 has a name for that message.)

This is the naive design: let each producer send what it likes, and let each consumer cope. It works
on the day it is built, because on that day there is one camera model and one consumer. It breaks the
day there are two of either, and Marrowby has three of one and five of the other.

## Part 4 — Why the standard comes first: the cost of changing a camera

The question page offers a hint for this part: *field devices outlive schemas*. To see why that
decides the order, work out what it costs to change what a camera sends, for each generation.

**Gen-A.** Firmware can be changed only by a technician on site. Marrowby calls this a *truck roll*:
sending a crew in a vehicle with a lift, closing a lane for safety, and plugging into the camera.
Each visit costs about $220 in labor, vehicle time and traffic control. A crew can do about six
visits a day, because each one needs a lane closure, and Marrowby has two crews:

```
1,400 cameras × $220                  = $308,000
2 crews × 6 visits per day            = 12 cameras per day
1,400 cameras ÷ 12 per day            ≈ 117 working days ≈ 23 weeks
```

So changing Gen-A's message format costs about $308,000 and nearly six months of both crews doing
nothing else. In practice it will never happen. Gen-A will send its 2017 format until it is removed
in 2031.

**Gen-B and Gen-C.** Firmware is pushed over the air, but the staged rollout takes six weeks. So even
the easy case means **six weeks during which old and new formats arrive at the same time**, and the
back end must accept both for the whole period.

**The back end.** A change to the gateway or to a consumer is deployed in an afternoon.

That gives you a way to rank the four work items. For each one, ask: *how much of it has to be inside
the camera?* Whatever has to be inside the camera is expensive to add later. Whatever lives only on
the server is cheap to add later.

| Work item | Part that lives in the camera | Part that lives on the server | Cost to add after cameras ship |
| --- | --- | --- | --- |
| **Format standard** | the bytes the camera emits | the schema definitions | Gen-A: never. Gen-B/C: six weeks each time. |
| **Version management** | a version field in every message | the compatibility rules, the schema registry, the translators | The field: as expensive as the standard. Everything else: days. |
| **Error handling** | what the camera does when a message is rejected | validation, quarantine, replay | Mostly server-side: days. |
| **Monitoring** | a sequence number in every message, counters in the heartbeat | dashboards, reconciliation, alerts | The sequence number: as expensive as the standard. Everything else: days. |

Read the second column. Every one of the four items has a small piece that must be inside the
message the camera sends:

- version management needs a **version field**, or a consumer can never tell which rules apply;
- error handling needs the camera to **behave correctly when a message is refused**, or a bad message
  is retried forever;
- monitoring needs a **sequence number**, or you can never prove that a message is missing.

Those device-side pieces are *one piece of work*, because they all ship in the same firmware release.
That piece of work is the format standard. **So the standard comes first, and it must include the
device-side hooks that the other three items need**, even though the other three are built later.
If you ship a standard without a sequence number, you have not postponed monitoring; you have made
exact loss detection impossible for the life of those cameras.

Once the standard is fixed, the remaining three are server-side work, and their order follows from
what each one needs:

```mermaid
flowchart TD
    S["1. Format standard<br/>envelope, identifiers, time, encoding<br/>plus version field and sequence number"]
    V["2. Version management<br/>compatibility rules, registry, translation at the gateway"]
    E["3. Error handling<br/>validation per version, quarantine, replay"]
    M["4. Monitoring<br/>per-hop counts, sequence gaps, freshness, rejection rates"]
    S --> V
    S --> E
    V --> E
    S --> M
    E --> M
    M0["Day-one counting<br/>messages per camera per hop"]
    M0 -.-> M
```

- **Version management depends on the standard**, because you can only manage versions of something
  that has been defined.
- **Error handling depends on both**, because "invalid" only means something relative to a schema,
  and a message that is valid in version 1 may be invalid in version 2. A validator has to know which
  version it is checking.
- **Monitoring depends on the standard** for the sequence number, and on error handling for one of
  its most useful numbers: how many messages are rejected, and why.

There is one exception to the strict order, shown as the dotted box. **Start counting on day one**:
how many messages each camera sent through each hop, per minute. That takes an afternoon to build,
and it gives you the "before" numbers you will need to prove that the rest of the work helped.
Without a baseline, you cannot tell whether a change reduced loss.

The rest of Section A describes what each item contains.

## Part 5 — What the standard defines: the envelope, identifiers, time, and encoding

A message format standard has two layers. The **envelope** is the part that is identical for every
kind of message, like the outside of a postal envelope: who sent it, when, what kind of thing is
inside, which version. The **payload** is the part that depends on the kind of message: the details of
a detection, a heartbeat, a violation. Consumers, the gateway and the monitoring all read the
envelope. Only the consumer that cares about a detection reads the detection payload.

Standardizing the envelope matters more than standardizing any single payload, because the envelope
is what lets generic machinery — routing, validation, deduplication, loss detection — work on every
message without understanding its contents.

### 5.1 The envelope fields, and why each one is there

Here is Marrowby's envelope, written in Protocol Buffers (Part 5.4 explains that choice):

```proto
syntax = "proto3";
package waymark.v2;

message Envelope {
  string      camera_id          = 1;   // asset tag, e.g. "MRB-0412" — never an IP address
  uint32      boot_id            = 2;   // increases by 1 every time the camera restarts
  uint64      seq                = 3;   // increases by 1 per message of this type, resets on restart
  MessageType type               = 4;   // DETECTION, HEARTBEAT, VIOLATION, INCIDENT, ...
  uint32      schema_version     = 5;   // version of the payload for this type
  int64       event_time_ms      = 6;   // when the thing happened: UTC milliseconds since 1970-01-01
  int64       sent_at_ms         = 7;   // when this copy was transmitted, same clock and units
  ClockSource clock_source       = 8;   // GPS, NTP, or RTC_ONLY (battery clock, never synced)
  int64       clock_synced_at_ms = 9;   // when the clock was last synchronized
  string      firmware_version   = 10;
  bool        is_backfill        = 11;  // true if this was sent from the camera's local buffer late

  oneof body {
    Detection       detection = 20;
    Heartbeat       heartbeat = 21;
    ViolationNotice violation = 22;   // small notice; the images travel separately (Part 13)
    IncidentNotice  incident  = 23;
  }
}
```

The gateway adds three more fields when it receives the message: `received_at_ms`, `gateway_pod`,
and `normalized_from_version` (Part 6.3). Cameras never set those.

Every field is there because some later Part needs it. Here is the reasoning for the less obvious
ones.

**`camera_id` is an asset tag, not a network address.** Part 3 showed what happens when identity is
an IP address and the carrier reassigns addresses. The asset tag is painted on the camera housing,
recorded in the city's asset registry, and never changes. Everything else about the camera — which
intersection, which approach, how many lanes, which way it faces — is looked up from the registry by
that tag, so the message does not need to carry it and cannot get it wrong.

**`boot_id` and `seq` together identify every message exactly.** Instead of a random identifier, each
message is named by three numbers: which camera, which restart of that camera, and which message
since that restart. For example, `MRB-0412 / boot 77 / detection 188,234`. That naming does three
jobs at once:

1. **It makes loss visible.** If the gateway receives detection 188,234 and then 188,236 from the
   same camera and boot, it knows that 188,235 is missing. A random identifier can never tell you
   that something is missing, only that something arrived. Part 19 builds the whole loss
   investigation on this.
2. **It makes duplicates cheap to detect.** Because the numbers only go up, the gateway needs to
   remember only the highest number it has seen per camera, plus a small window below it. Part 22
   works out that this takes about 11 MB of memory for the whole city, compared with about 15.5 GB to
   remember every random identifier for a day.
3. **It survives restarts without wearing out the camera.** The camera does not have to save `seq` to
   its flash storage after every message. It saves only `boot_id`, once per restart, and starts `seq`
   from zero. Saving `seq` on every message would mean rewriting flash 43,200 times a day per camera
   (one detection every two seconds), which wears out flash memory quickly. Incrementing `boot_id`
   once per restart costs one write.

The sequence is counted **per camera and per message type**, not per camera across all types. That
way each Kafka topic can be checked for gaps on its own, without merging all topics back together.

**Three timestamps, because three different questions get asked.**

- `event_time` — when the vehicle crossed the line. This is what every consumer actually wants.
- `sent_at` — when this copy left the camera. `sent_at − event_time` tells you how long the message
  waited in the camera's buffer, which is how you notice backlogs (Part 15).
- `received_at` (added by the gateway) — when the gateway got it. `received_at − sent_at` should be a
  fraction of a second. If it is minus three minutes, the camera's clock is three minutes fast.

All three are UTC, in milliseconds since 1970. No local time, ever. Local time is a *display* concern,
and Part 3 showed what happens when it leaks into storage: a repeated hour every November.

**`clock_source` and `clock_synced_at` say how much to trust the timestamp.** A Gen-C camera's clock is
set by GPS and is accurate to well under a millisecond. A Gen-A camera's battery clock drifts. A
typical crystal clock drifts by about 20 parts per million:

```
20 / 1,000,000 × 86,400 seconds per day ≈ 1.7 seconds per day
```

With a daily NTP sync, that is fine. But when a Gen-A camera's clock battery dies, the camera boots
with its clock reset to its factory date, 1 January 2017, and if it cannot reach the NTP server it
sends `event_time` values nine years in the past. With `clock_source = RTC_ONLY` and an old
`clock_synced_at`, the gateway can recognize that and correct it (Part 7.3). Without those fields, it
cannot tell a broken clock from a genuinely old buffered message.

**`is_backfill` separates live data from late data.** When a camera reconnects after an outage and
sends hours of buffered messages, consumers like Signal Timing must be able to skip them cheaply.
Part 15 depends on this field.

### 5.2 Payload rules: units, vocabularies, and locations

The envelope is generic. The payloads still need rules, and the rules come straight from the bugs in
Part 3:

- **Units are in the field name, and always SI.** `speed_kmh`, never `speed`. If a field name could
  be read two ways, someone will read it the other way.
- **Enumerations are closed lists with an `UNKNOWN` value at position 0.** `vehicle_class` is one of
  `UNKNOWN`, `PASSENGER_CAR`, `MOTORCYCLE`, `BUS`, `TRUCK`, `BICYCLE`. A camera that sees something it
  cannot classify sends `UNKNOWN`, not a made-up string. Putting `UNKNOWN` first matters in Protocol
  Buffers, because a reader that receives a value it does not recognize treats it as the default,
  and the default should mean "I do not know", not "passenger car".
- **One lane-numbering convention, written down.** Lanes are numbered from 1, starting at the curb,
  in the direction of travel. The standard document has a diagram. It sounds trivial; it took a
  meeting of three teams to agree on.
- **Absent is different from zero.** If a radar fails, the detection carries no speed. It must not
  carry `speed_kmh = 0`, because 0 is a valid speed for a stopped vehicle. In proto3 you mark such
  fields `optional`, which lets a reader tell "not set" from "set to zero".

### 5.3 How a large payload is referenced

Some payloads will not travel inside the message at all, and the standard has to say how they are
referenced. That is the subject of Part B, but the field has to be in the standard from the start:

```proto
message BlobRef {
  string uri          = 1;   // e.g. "s3://waymark-evidence/MRB-0412/77/violation/5521.tar"
  uint64 size_bytes   = 2;
  bytes  sha256       = 3;   // hash of the exact bytes, computed by the camera
  string content_type = 4;   // "application/x-tar", "video/mp4"
  BlobState state     = 5;   // PENDING (upload not finished) or AVAILABLE
}
```

If this message type is defined only after cameras ship, every camera that shipped before has no way
to point at a large file. So it belongs in the first version of the standard, even if nothing uses it
for a few months.

### 5.4 Encoding: JSON, Protocol Buffers, or Avro

The standard has to say how fields become bytes. There are three realistic choices:

- **JSON** is text. Anyone can read it in a log. It repeats every field name in every message, it has
  no binary type (hence base64), and it has no schema unless you add one separately.
- **Protocol Buffers** (protobuf) is a binary format. The schema lives in a `.proto` file like the one
  above. Each field is identified on the wire by its *number*, not its name, which makes messages
  small, and a reader skips any field number it does not recognize, which is what makes adding fields
  safe (Part 6).
- **Avro** is also binary and compact, but a reader needs the exact schema the writer used in order to
  decode a message at all. That is usually solved with a schema registry and a schema ID at the front
  of each message. It is a good fit for data pipelines, and a worse fit for cheap devices that cannot
  reach a registry.

The size difference is large for Marrowby's most common message. A detection in the Gen-A JSON format
is 480 bytes. The same detection in protobuf, measured on the platform team's prototype, is about 110
bytes, because field names are replaced by one-byte field numbers and numbers are packed in binary.
Across the city:

```
JSON:      181,440,000 detections × 480 bytes ≈ 87.1 GB per day
Protobuf:  181,440,000 detections × 110 bytes ≈ 20.0 GB per day
```

That matters most where the bytes travel over cellular. The 600 Gen-B cameras on LTE can be updated to
protobuf, and they send:

```
600 cameras × 0.5 per second × 86,400 seconds = 25,920,000 detections per day
25,920,000 × (480 − 110) bytes saved           ≈ 9.6 GB per day saved
9.6 GB × 30 days                               ≈ 288 GB per month
```

At Marrowby's pooled cellular data rate of $2 per GB, that is about $576 a month, for one firmware
change those cameras will receive anyway.

**Marrowby's decision:** the canonical schema is defined in protobuf. Cameras that can be updated send
binary protobuf. Gen-A keeps sending its 2017 JSON, and the gateway translates it (Part 6.3). The cost
of choosing a binary format is that you can no longer read messages in a log with your eyes, so the
platform team ships a small command-line decoder, `waymark-decode`, and the gateway writes a
JSON rendering of every rejected message to the quarantine topic (Part 7) for humans to read.

When would you *not* choose protobuf? If the producers were web browsers or third-party integrators
you do not control, JSON with a published JSON Schema is easier for them to get right. If you had only
a few hundred messages a minute, the size saving would not matter. Neither is true at Marrowby.

## Part 6 — Version management: how old and new formats live side by side

Version management answers one question: **when the format changes, how do messages in the old
format and messages in the new format both keep working, at the same time, for as long as they both
exist?** At Marrowby "as long as they both exist" means six weeks for every Gen-B and Gen-C change,
and until 2031 for Gen-A.

### 6.1 Two directions of compatibility

Two terms are used constantly here, and they are easy to mix up:

- **Backward compatible** means a *new reader* can read *old messages*. If Enforcement upgrades its
  consumer to understand version 3, it must still read the version 2 messages that Gen-B cameras on
  the old firmware keep sending.
- **Forward compatible** means an *old reader* can read *new messages*. If a camera is upgraded to send
  version 3 before Analytics has upgraded its consumer, Analytics must still read those messages
  without crashing, even if it ignores the new fields.

Marrowby needs both, because cameras and consumers upgrade on different schedules that nobody
coordinates. That requirement is often called **full compatibility**.

### 6.2 The rules that keep a change compatible

Protobuf gives you full compatibility as long as everyone follows a short list of rules. Each rule
exists because breaking it breaks one of the two directions above:

1. **Add fields; never change the meaning, type or number of an existing field.** An old reader that
   sees field 7 will interpret it the way it always has. If you change field 7 from "speed in km/h"
   to "speed in m/s", old readers silently compute wrong answers. This is worse than crashing.
2. **Never reuse a field number.** If you remove field 12, mark it `reserved 12;` in the `.proto`
   file so nobody can accidentally reuse it. Otherwise an old camera still sending the old field 12
   will be read as the new field 12.
3. **New fields are optional, and readers must work when they are missing.** An old camera will never
   send them.
4. **Readers ignore fields they do not recognize.** Protobuf does this automatically. This is what
   lets a camera send version 3 to a reader that only knows version 2.
5. **A change that cannot follow these rules is a new message type**, with a new `type` value and,
   usually, a new topic. You run both side by side until the old one is gone. This is rare, and it
   should feel expensive, because it is.

Rules are only useful if something enforces them. Marrowby keeps every `.proto` file in one
repository, and the build fails if a change breaks compatibility with any version that is still
being sent by at least one camera. This check runs against a **schema registry**, a service that stores
every version of every message type, together with a **version census**: a count, updated hourly from
the heartbeats, of how many cameras are sending each version of each type right now. The census is
also what tells you when a version can be retired. Marrowby's rule is: a version may be dropped only
after the census has shown zero cameras sending it for 30 days.

### 6.3 Translate at the gateway, so consumers see one shape

Even with compatible versions, each consumer would still have to understand every version, and
Gen-A's 2017 JSON is not compatible with anything. Part 3 counted 15 parsers. The fix is to make the
gateway do all the translation, once.

The gateway reads whatever arrives — Gen-A JSON, Gen-B JSON, Gen-C JSON during its transition, protobuf
version 2 or 3 — and converts it to **the newest canonical version** before writing it to Kafka. This is
sometimes called *upcasting*: converting an old representation into the current one. Consumers only
ever see the canonical shape. The gateway records `normalized_from_version` so that anyone debugging a
strange value can see what the camera originally sent, and the original bytes are kept for 7 days in
a raw topic for the same reason.

For the Gen-A detection from Part 3, the translation is:

```
"cam": "MRB-0412"              → camera_id = "MRB-0412"
"ts": "11/10/2026 08:14:07"    → event_time: parse as Marrowby local time, convert to UTC
                                  = 2026-11-10T13:14:07Z
                                  (during the repeated hour each November, see below)
"ln": 2, "dir": "N"            → lane 2 from curb, northbound — same convention, no change
"cls": 3                       → vehicle_class = PASSENGER_CAR (from the vendor's code table)
"spd": 47                      → speed_kmh = 47 × 1.609 = 75.6
(no boot_id, no seq)           → left empty, and flagged: this message cannot take part in
                                  gap detection
```

That last line is an honest limitation. Gen-A messages have no sequence numbers and never will, so
the gateway cannot tell when one is missing. Part 19 shows how Marrowby works around this for the
messages that matter most.

The repeated hour during the end of daylight saving time is also unfixable for Gen-A: a local time of
01:30 on that Sunday really does mean two different instants. The gateway resolves it using
`received_at`: if a Gen-A message arrives within a minute of being sent, the instant closest to
`received_at` is the right one. For buffered Gen-A messages that arrive late, it cannot know, and it
marks the timestamp as ambiguous rather than guessing.

Translating at the gateway has two costs. The gateway must know every format that is still in the
field, so it becomes the most format-aware component in the system and needs careful testing. And
translation can only produce what the original contained, which leads directly to the follow-up
question.

### 6.4 The follow-up: a new required field that old cameras cannot send

> *A new message version adds a required field, but some older cameras cannot be updated. How do
> consumers handle both versions?*

Make it concrete. Marrowby's legal department reports that, under a new city ordinance, every speeding
fine must state the **calibration certificate** of the speed sensor that measured it: an independent
testing lab checks each sensor once a year and issues a certificate with an ID. Version 3 of the
violation payload adds `speed_calibration_id`. Gen-B and Gen-C cameras get it in their next firmware.
Gen-A cameras never will.

There are three things you could do, and the order in which you consider them matters.

**First choice: derive the field from something you already know.** Is the value a property of the
*event*, or a property of the *camera*? The calibration certificate is a property of the camera: it is
the same for every violation that camera captures until the next annual calibration. The lab already
records each certificate in the asset registry when it calibrates a sensor. So the gateway can look up
"which certificate was valid for camera `MRB-0412` at this violation's `event_time`" and fill in the
field itself. It also fills in `speed_calibration_source = REGISTRY`, so that everyone can tell this
value apart from one reported by a camera (`DEVICE`). For Enforcement, a Gen-A violation now looks the
same as a Gen-C violation, and the legal requirement is met by data that is genuinely true.

**Second choice, when the value cannot be derived: mark it absent, and let each consumer decide.**
Suppose instead the new field were a per-event measurement, such as `radar_signal_quality`, that only
the camera can know. Then the gateway must leave it empty. It must not invent a default. Each
consumer then decides what an absent value means *for its own use*:

- Enforcement routes Gen-A speed violations without the field to a human reviewer, who checks the
  images and decides whether the fine can stand. Red-light violations, which do not depend on radar,
  continue automatically.
- Analytics does not use the field and is unaffected.

**What you never do: give the missing field a default value in the consumer.** A fine that states an
invented calibration ID, or an assumed signal quality, is legally void and will be thrown out the
first time someone appeals it. A default value turns "we do not know" into a false statement, and
it does so silently, in every message, for years.

Notice what this follow-up teaches about the word "required". Protobuf's third version deliberately
has no `required` keyword, for exactly this reason: a field that is required by one consumer is
irrelevant to another, and making the *format* reject messages without it would make Analytics lose
Gen-A violations for no benefit. **"Required" is a rule a consumer applies, not a property of the
message.** The standard says what each field means and whether it may be absent; each consumer says
which fields it needs before it will act.

## Part 7 — Error handling: what happens to a message that is wrong

Error handling answers: **when a message is wrong, what happens to it, and to the messages behind
it?** Start with what "wrong" can mean, because each kind needs different treatment.

### 7.1 Six ways a message can be wrong

1. **It cannot be parsed at all.** The bytes are not valid JSON or protobuf. At Marrowby this comes
   from a Gen-B firmware bug that occasionally truncates a message when its internal buffer fills.
2. **It parses, but breaks the schema.** A required envelope field such as `camera_id` is missing, or
   a field has the wrong type.
3. **It matches the schema, but the values are impossible.** A speed of 912 km/h. A lane number of 7
   on a three-lane road. An `event_time` in 2017.
4. **It comes from a camera nobody knows.** The `camera_id` is not in the asset registry, either
   because a new camera was installed before it was registered, or because something is pretending to
   be a camera.
5. **It is a duplicate** of a message already received. Part 22 covers this.
6. **It is too large** for the path. Part B covers this.

### 7.2 Three rules for invalid messages

**Rule 1: never drop a message silently.** Every message the gateway refuses goes to a **quarantine
topic**, `cam.quarantine`, with the original bytes, a reason code such as `SCHEMA_MISSING_CAMERA_ID`,
the camera, the time it was received, and a JSON rendering for humans to read. Quarantine keeps
messages for 30 days. A quarantined message is not lost: it is set aside where someone can find it,
fix whatever was wrong, and send it on. That is very different from a log line that says "invalid
message, skipping", which is a loss with a record of the loss.

**Rule 2: a bad message must never stop the messages behind it.** A message that makes its consumer
fail every time it is processed is called a **poison message**. Part 3 described one: Enforcement's
consumer throws an exception on a missing speed, crashes, restarts, reads the same message, and crashes
again. Because Kafka delivers a partition in order, *every* message behind the poison one is stuck,
including perfectly good violations from other cameras. If it stays stuck for 72 hours, Kafka's
retention deletes those good messages before Enforcement ever reads them. So a single malformed
message, handled badly, can lose thousands of good ones. The rule is: after a bounded number of
attempts, move the bad message aside (to quarantine at the gateway, or to a dead-letter topic at a
consumer, Part 20.2) and continue with the next one.

**Rule 3: tell the camera the truth about whether to try again.** There are two kinds of refusal, and
a camera needs to know which one it got:

- **Try again later.** The gateway is overloaded, or Kafka is briefly unavailable. Sending the same
  message again in a few seconds will probably work.
- **Do not try again.** The message is malformed. It will be malformed on every attempt. Retrying it
  wastes cellular data, fills the camera's buffer, and — on Gen-A's single connection — delays every
  good message queued behind it.

MQTT 5, which Gen-C uses, can say which one it is: the acknowledgment carries a **reason code**, such
as `0x97` "quota exceeded" (try later) or `0x99` "payload format invalid" (do not retry). MQTT 3.1.1,
which Gen-A and Gen-B use, has no reason codes on `PUBACK` at all. So for those cameras, the gateway
**acknowledges malformed messages and quarantines them**. That looks wrong at first — why accept
something invalid? — but the alternative is a camera that resends the same broken message forever.
Accepting it at the transport level means "I have taken responsibility for this message"; it does not
mean "this message is valid".

### 7.3 Repair what can be repaired, and say that you did

Some errors can be corrected with certainty. The clock is the main example. Suppose a Gen-A camera's
clock battery has died and its clock reset to 1 January 2017 when it rebooted. Its messages arrive
like this:

```
event_time  = 2017-01-03T06:12:40Z
sent_at     = 2017-01-03T06:12:41Z
received_at = 2026-11-10T13:14:08Z      (set by the gateway's own, correct clock)
clock_source = RTC_ONLY
```

The camera's clock is wrong, but it is wrong by the same amount for both `event_time` and `sent_at`,
so the *difference* between them is still correct: the vehicle passed one second before the message
was sent. And the network delay between `sent_at` and `received_at` is normally under a second. So:

```
corrected event_time = received_at − (sent_at − event_time)
                     = 13:14:08 − 1 second
                     = 2026-11-10T13:14:07Z
```

The gateway writes the corrected time, sets `event_time_corrected = true`, and keeps the original in
the raw topic. Consumers that need legally exact times, like Enforcement, can choose to send corrected
messages to human review. Everyone else gets a usable timestamp instead of a message from 2017.

This correction only works when the message is sent soon after the event. A message that sat in the
camera's buffer for hours before being sent with a broken clock cannot be corrected this way, because
the gateway cannot tell how long it waited. Those are quarantined with reason `CLOCK_UNTRUSTED`.

When Marrowby first turned on validation, 38 Gen-A cameras were found to have dead clock batteries.
Each sends 0.5 detections a second, so:

```
38 cameras × 0.5 per second × 86,400 seconds = 1,641,600 detections per day with a 2017 timestamp
```

Before validation, Analytics had been loading 1.6 million records a day into the year 2017. Grouping
the quarantine by camera made the cause obvious in minutes, and Fleet Health added "replace clock
battery" to the next maintenance visit for those 38 cameras. That is the first example of something
Part 8 makes systematic: **error handling produces data, and that data is monitoring.**

### 7.4 Validation that depends on the consumer

Some checks are universal: a message without a `camera_id` is useless to everyone. Others depend on
who is reading. A speed of 912 km/h is invalid for Enforcement, which must not fine anyone on that
basis, but Analytics wants to *see* it, because a run of impossible speeds from one camera is how you
find a failing radar. So the gateway applies only universal checks, and **marks** suspicious values
(`speed_plausible = false`) rather than removing them. Each consumer then applies its own stricter
rules.

### 7.5 Replay after a fix

Quarantine is only useful if quarantined messages can come back. When the Gen-B truncation bug is
fixed in the gateway's parser (it turns out the truncated messages can be recovered, because only the
closing brace is missing), the platform team runs a **replay**: it reads the affected messages from
`cam.quarantine`, runs them through the fixed gateway, and writes them to their proper topics. Because
every message keeps its original `camera_id`, `boot_id` and `seq`, any message that somehow made it
through the first time is recognized as a duplicate and dropped (Part 22). Replaying is therefore safe
to do more than once.

## Part 8 — Monitoring: what to measure, and why each number is there

Monitoring answers: **how do you find out that something is wrong before a consumer team tells you?**
A list of metrics is easy to write and hard to justify. Each metric below is paired with the specific
failure it reveals. If you cannot name the failure a metric would reveal, do not collect it.

**1. Messages per camera, per message type, per minute, at every hop.** Count them at the MQTT broker,
at the gateway, in each Kafka topic, and at each consumer. *Reveals:* where messages are disappearing.
This is the day-one counting from Part 4, and Part 19 shows it locating three different leaks.

**2. Sequence gaps per camera.** For each camera and type, the number of sequence numbers that never
arrived. *Reveals:* loss between the camera and the gateway, exactly, and attributed to a single
camera. Grouped by network link, it separates "this camera has a problem" from "this cellular carrier
has a problem".

**3. Freshness: `received_at − event_time`, and `processed_at − event_time` at each consumer.** Track
the median and the 99th percentile, per camera generation. *Reveals:* cameras sending from their
buffer (a backlog after an outage), a slow gateway, a consumer falling behind. For Signal Timing, whose
data is useless after 10 seconds, this is the metric that matters most.

**4. Rejection rate, by reason, by firmware version.** *Reveals:* a bad firmware release, early. This
pairs with the staged rollout: when a new Gen-B firmware reaches the first 1% of cameras (20 cameras),
the rejection rate for those 20 is compared with everyone else's. If it is higher, the rollout stops
before it reaches the other 1,980. Without this metric, the staged rollout only protects you against
cameras that crash, not against cameras that send wrong data.

**5. The version census.** How many cameras send each schema version of each type. *Reveals:* when a
version can be retired (Part 6.2), and whether a rollout actually happened.

**6. Clock offset per camera,** estimated from `received_at − sent_at`. *Reveals:* failing NTP, dead
clock batteries (Part 7.3), and GPS problems, before they corrupt timestamps.

**7. Silence: cameras that have sent no heartbeat for 2 minutes.** *Reveals:* a camera that is dead,
unplugged, or cut off. A camera that sends nothing causes no errors, so this is the one failure that
every error-based metric misses.

**8. Message size, per type, as a distribution.** *Reveals:* messages growing toward a limit before
they hit it. Part 19 finds a leak caused by Gen-C firmware that started sending 4K images. A size
chart would have shown violation messages tripling in size the day that firmware reached its first
cameras.

On the consumer side, two more:

**9. Consumer lag, expressed as time.** Kafka reports lag as a count of unread messages. Convert it to
the age of the oldest unread message. *Reveals:* a consumer that is falling behind, in the unit that
matters, because Kafka deletes data by age.

**10. Time until data loss** = retention period − age of the oldest unread message. *Reveals:* how long
you have before Kafka deletes messages a consumer has not read yet. Part 23 makes this the main alert.

Is this a lot of data? Count it. Per-camera metrics for 4,200 cameras, 5 message types, and 4 hops:

```
4,200 × 5 × 4 = 84,000 time series
```

That is small for any modern metrics system. The per-camera, per-minute counts are also written to a
table, because reconciliation (Part 19) needs exact counts to compare, not graphs.

## Part 9 — The order, and how to say it

Here is the answer to the first situation, in the form you would give it to your team:

> "The format standard comes first, and it has to include the parts of the other three items that
> live inside the camera: a version field, a per-camera sequence number, three timestamps with a
> clock-quality field, and a way to reference a large file. The reason is the cost of change. Our
> 1,400 Gen-A cameras cannot be updated without a site visit — $308,000 and about six months of crew
> time — so whatever they send today, we accept until 2031. Every camera we ship without a sequence
> number is a camera on which we can never detect loss exactly.
>
> Second is version management, because new and old firmware will always send at the same time: for
> six weeks during every rollout, and for years with Gen-A. That means compatibility rules enforced by
> the build, a schema registry, and translation to one canonical shape at the gateway so that five
> consumer teams stop maintaining fifteen parsers.
>
> Third is error handling: validate against the right version, quarantine anything invalid instead of
> dropping it, never let one bad message block a partition, and tell cameras when not to retry.
>
> Fourth is monitoring, built on the sequence numbers from the standard and the rejection data from
> error handling. The one exception to the order is basic counting per camera per hop, which we start
> on the first day because it is an afternoon of work and gives us the baseline to prove the rest
> helped."

That answer does what Part 0 asked for. It gives an order, it names the dependency that justifies the
order, it ties the reasoning to a number specific to this city, and it names the cost of the plan
(a gateway that must understand every format in the field).

---

# Section B — Transmitting large messages

The second situation: some messages are too large for the current path. You can chunk them, stream
them, separate metadata from payload, or send them off-peak. The question asks when each one fits, and
what you recommend.

The question page's hint for this part is *not every large message is urgent*. Before evaluating any
option, separate what each consumer needs immediately from what it can fetch later.

## Part 10 — What the large messages are and what each consumer needs from them

### 10.1 Four kinds of "large"

Marrowby has four kinds of large data, and they differ in more than size:

| Data | Size | Who uses it | What they need immediately | What can wait |
| --- | --- | --- | --- | --- |
| **Violation evidence** | 1.05 MB of images (1.4 MB once base64-encoded). Gen-C's new 4K images: 3 × 1.2 MB = 3.6 MB, or 4.8 MB in base64 | Enforcement | nothing; it has 24 hours | everything, but it must arrive **complete and provably unaltered** |
| **Incident clip** | 10 MB (Gen-A/B), 30 MB (Gen-C) | TOC operators; later, police and insurers | the *fact*: what kind of incident, where, when — within 5 seconds | the clip, within 60 seconds; the full-quality original, within days |
| **Live video** | continuous, 4 megabits per second | TOC operators | now; a frame from 10 seconds ago is worthless | nothing |
| **Bulk recordings** | Analytics wants 24-hour continuous recordings from 40 cameras for a road-planning study | Analytics | nothing | days |

Look at the "What they need immediately" column. For only one of the four — live video — is the large
part itself urgent. For incidents, the urgent part is a few hundred bytes of facts. For violations and
bulk recordings, nothing is urgent at all. That is the hint, *not every large message is urgent*, made
specific. It already suggests the recommendation: send the small urgent facts now, and send the large
bytes by whatever path suits them.

### 10.2 Why "too large" is worse than a rejected message

Two things go wrong with large messages on Marrowby's current path, and only the first is obvious.

**The obvious problem: the message is refused.** In late October 2026, Gen-C firmware 3.2 began its staged
rollout. It captures violation evidence in 4K, so each violation becomes 4.8 MB in base64. To prepare, the
platform team raised the MQTT broker's limit from 2 MB to 8 MB, but the Kafka violations topic stayed at 2
MB. So these messages are accepted by the broker and refused by Kafka. Part 19 shows what happened to them.

**The hidden problem: a large message delays every small message behind it, even when it is accepted.**
Each camera has a *single* MQTT connection, and an MQTT connection delivers messages in order. While a
large message is being transmitted, everything queued behind it on that connection waits. This is called
**head-of-line blocking**: the item at the head of the line holds up everyone behind it, however small
they are.

Work out how long the wait is on a camera with a cellular link, at about 2 megabits per second:

```
One violation, 1.4 MB:
    1.4 MB × 8 bits per byte = 11.2 megabits
    11.2 megabits ÷ 2 megabits per second = 5.6 seconds
```

For 5.6 seconds, no detection from that camera reaches Signal Timing. Signal Timing needs detections
within 2 seconds. So every violation at an LTE enforcement camera makes the traffic lights at that
intersection blind for about 5.6 seconds. At 40 violations a day, that is about 4 minutes a day: a nuisance,
not yet a crisis.

Now imagine someone proposes the obvious fix for incident clips — "raise the limit to 32 MB and send the
clips over MQTT like everything else":

```
One incident clip, 10 MB, on LTE:
    10 MB × 8 = 80 megabits
    80 megabits ÷ 2 megabits per second = 40 seconds
```

For 40 seconds, every detection from that camera arrives too late to be useful to Signal Timing, which
discards anything older than 10 seconds. And notice *when* those 40 seconds happen: immediately after an
incident, which is exactly when the traffic around that intersection most needs its lights adjusted. The
large message does its worst damage at the worst possible moment.

### 10.3 Why not just raise the limit again

"Raise the limit" is not one of the four options, but it is what most people try first, and Marrowby
already did it once (from 1 MB to 2 MB, in 2025). It is worth saying why it does not work, because the
reasons explain what the real options must do.

1. **There is a limit at every hop, not one.** The MQTT broker's maximum packet size, the gateway's memory
   per message, Kafka's topic limit, the Kafka producer's maximum request size, and each consumer's maximum
   fetch size. Raise four and forget one, and messages fail at the fifth.
2. **It does not fix head-of-line blocking.** Part 10.2 showed that the damage happens even when the large
   message is accepted.
3. **Large messages make the log expensive.** Kafka stores every message on three brokers for the full
   retention period. With the 72-hour retention Marrowby uses today, violation evidence alone occupies:

   ```
   50.5 GB per day × 3 days × 3 copies ≈ 454 GB of Kafka disk
   ```

   Part C will recommend a longer retention period. At 7 days, the same evidence would occupy about
   1.06 TB, for images that only one consumer ever looks at.
4. **The data grows again.** The 2 MB limit lasted about eighteen months before 4K firmware broke it.
   Camera resolution goes up every generation. A limit chosen to fit today's largest message is a limit that
   tomorrow's camera will exceed.

So whatever you choose has to do three things: get large bytes past the size limits, stop them from
blocking small messages, and keep them out of a log that copies everything three times. Now evaluate the
four options against those three requirements.

## Part 11 — Option 1: chunking

### 11.1 How it works

**Chunking** means splitting one large payload into several messages, each under the size limit, and
joining them back together at the other end. Take a Gen-C 4K violation: 3.6 MB of images. With a chunk
size of 240 KB, leaving room for the envelope under a 256 KB limit:

```
3,600 KB ÷ 240 KB = 15 chunks
```

Each chunk message carries:

- a `transfer_id` that is the same for all 15 chunks, such as `MRB-C-0090/12/violation/5521`;
- its own position, `chunk_index` from 0 to 14, and the total, `chunk_count = 15`;
- the total size and a hash of the *complete* payload, so the receiver can check the result once it is
  reassembled;
- the 240 KB of bytes.

Some program at the other end collects chunks by `transfer_id`, waits until it has all 15, joins them in
index order, checks the hash, and hands the complete payload to whoever needs it.

### 11.2 What it gets right

Chunking fixes the size limit, obviously. Less obviously, it partly fixes head-of-line blocking, because
the camera can send a detection *between* two chunks. A detection now waits for at most one 240 KB chunk
instead of the whole 3.6 MB payload. On LTE, one chunk takes:

```
240 KB × 8 = 1.92 megabits ÷ 2 megabits per second ≈ 1 second
```

That is within Signal Timing's 2-second need. So chunking is not a bad idea. The problems are all at the
receiving end.

### 11.3 What goes wrong

**One missing chunk loses the whole payload.** If any single chunk does not arrive, the other 14 are
useless. Suppose each message on a flaky cellular link has a 1% chance of being lost. A single 1 MB message
then has a 1% chance of loss. A payload split into 15 chunks arrives intact only if all 15 arrive:

```
probability all 15 arrive = 0.99 ^ 15 ≈ 0.86
```

So 14% of chunked evidence would be lost, against 1% for a single message. Chunking multiplies your
exposure to per-message loss. This is fatal on a link without acknowledgments (Gen-A's QoS 0), and it means
that on any link, every chunk must be acknowledged and resent individually.

**Somebody has to reassemble, and reassembly has state.** The reassembler must keep partial payloads
until the last chunk arrives. That state must survive the reassembler restarting, or every restart loses
every payload that was halfway through. So the partial chunks have to be stored somewhere durable — which
means you are now writing large blobs to durable storage, and you have rebuilt Option 3 in a more complicated form.

**Partial payloads need a timeout.** If chunk 9 never arrives, how long do you wait? Wait too briefly and you
discard payloads from cameras that were just slow. Wait too long and the reassembler fills with
fragments that will never complete. Either way, you need a cleanup process and a rule.

**Chunks must stay together and in order.** In Kafka, all chunks of one payload must go to the same
partition, so they must share a key (the camera ID works). Retried chunks arrive twice, so reassembly
must be idempotent by `(transfer_id, chunk_index)`.

**Every consumer pays for bytes it does not want.** If chunks travel on a shared topic, a consumer that
only wants the notices still reads 3.6 MB of chunk data to skip past them. And the log still stores the
large bytes three times for the whole retention period, so requirement 3 from Part 10.3 is not met.

**Retention can delete half a payload.** Kafka deletes data by age in large blocks called segments. If a
payload's first chunks land in a segment that is deleted before its last chunks are read, the payload is
gone.

### 11.4 When chunking fits

Chunking through the broker is the right choice when **the broker is the only channel the device can
reach**, the payloads are only a few times the limit, and there is exactly one reassembler. Some cellular
networks for devices only allow traffic to a single endpoint, and a device on such a network has no other
option.

Notice, though, that the best part of chunking — split the payload, send and acknowledge each part
separately, resume from the last acknowledged part — is exactly how **resumable uploads** to object
storage work. Amazon S3's *multipart upload*, for example, uploads parts of at least 5 MB (except the
last one) and combines them only when all are present. That is chunking done in the right layer: by a
storage system built for large objects, rather than by a message log built for small ones. Option 3 uses
it.

## Part 12 — Option 2: streaming

"Streaming" means two different things in this context, and it is worth separating them before
evaluating either.

### 12.1 Streaming as live media

The first meaning is **media streaming**: sending video as a continuous flow of frames, using protocols
designed for it. A camera typically offers its video over **RTSP** (Real Time Streaming Protocol), and a
**media server** receives those streams and re-serves them to viewers in browser-friendly forms such as
**WebRTC** (for low delay) or **HLS** (HTTP Live Streaming, for wide compatibility at a few seconds of
delay).

Media streaming is designed around properties that are the *opposite* of what evidence needs:

- **A late frame is worse than a missing frame.** If a packet is lost, the player skips ahead rather than
  waiting. That is right for watching live traffic, and wrong for a fine.
- **Nothing is stored by default.** If the viewer disconnects, those frames are gone. There is no replay
  unless you also record.
- **Quality adapts to the link.** On a weak link, the stream lowers its resolution. A Gen-B camera on LTE,
  with about 2 megabits per second of uplink, cannot send its 4-megabit-per-second stream at all, so
  Marrowby streams LTE cameras at 1 megabit per second, 720p.

So live streaming is exactly right for one of the four kinds of large data: live video. Marrowby already
does this, through a media server that is entirely separate from Waymark, and it should stay separate.
Its capacity requirement is easy to work out:

```
64 concurrent viewers × 4 megabits per second = 256 megabits per second at the media server
```

That is modest, and it would be absurd to push it through Kafka. Kafka would store three copies of every
frame for 72 hours, for viewers who only ever want the latest frame.

Live streaming also helps with incidents in a way that is easy to miss. When the TOC gets an incident
alert, the most useful thing for the operator in the first ten seconds is often not the 20-second clip
of what already happened. It is a live view of what is happening *now*: is the road blocked, is anyone
out of their car? So the incident alert in Part 13 includes a "watch live" link to the media server.
The clip still matters, but as a record.

### 12.2 Streaming as an upload method

The second meaning is **streaming upload**: sending a large file as one continuous HTTP request body,
instead of building the whole thing in memory first. That is not really an alternative to Option 3. It is
one of the ways Option 3 moves bytes. On its own, without something to store the result and something to
announce that it has arrived, it is just a transfer.

### 12.3 When streaming fits

Use media streaming for data that is continuous, watched live, and worthless when late. Do not use it for
discrete objects that must arrive complete and be kept: violation evidence, incident clips that may be
used in court, bulk recordings. For those, an interrupted stream is a lost object, and media protocols
make no attempt to prevent that.

## Part 13 — Option 3: separating metadata from payload

### 13.1 The idea

The third option is to stop putting the large bytes in the message at all. The camera stores the bytes
in a system built for large objects — **object storage**, such as Amazon S3 or a compatible store, which
holds files of any size and is cheap per gigabyte — and then sends a small message that *describes* the
object and says where it is.

This is usually called the **claim-check pattern**, after the ticket you get when you hand in a coat at a
cloakroom. You do not carry the coat around; you carry a small ticket that lets you collect it when you
need it. The message is the ticket. The object store is the cloakroom.

The small message is the `ViolationNotice` or `IncidentNotice` from the envelope in Part 5, carrying the
`BlobRef` from Part 5.3: the object's address, its size, a hash of its exact bytes, its content type, and
whether it is available yet.

### 13.2 How a Gen-C violation travels

```mermaid
sequenceDiagram
    participant Cam as Gen-C camera
    participant Up as Upload service
    participant S3 as Object storage
    participant MQ as MQTT broker and gateway
    participant K as Kafka cam.violations
    participant En as Enforcement

    Cam->>Cam: build evidence bundle, 3 images plus manifest, compute SHA-256, sign hash
    Cam->>Up: request upload URL for MRB-C-0090/12/violation/5521, size 3.6 MB, SHA-256
    Up-->>Cam: presigned URL, valid 15 minutes, for this one object only
    Cam->>S3: HTTPS PUT bundle, with SHA-256 checksum
    S3-->>Cam: 200 OK, checksum verified
    Cam->>MQ: ViolationNotice about 2.5 KB, BlobRef state AVAILABLE
    MQ-->>Cam: PUBACK
    MQ->>K: write notice
    K->>En: notice
    En->>S3: GET bundle
    En->>En: verify size, SHA-256 and camera signature, then process
```

Walk through it step by step:

1. **The camera builds one evidence bundle.** The three images and a small `manifest.json`, which lists
   each image with its own SHA-256 hash, are packed into one file. (**SHA-256** is a hash function: it
   turns any sequence of bytes into a 32-byte fingerprint, and changing even one bit of the input changes
   the fingerprint completely.) The camera computes the SHA-256 of the whole bundle and signs that hash
   with a private key held in a tamper-resistant chip inside the camera. Gen-B and Gen-C cameras have such
   a chip; Gen-A does not (Part 13.5).
2. **The camera asks the upload service for permission to upload.** The upload service checks that this
   camera exists, and returns a **presigned URL**: a URL that grants permission to upload exactly one
   object, at exactly one address, for a limited time — 15 minutes at Marrowby. The URL is signed with the
   upload service's credentials, so the camera never holds any storage credentials of its own. A stolen
   camera cannot read or overwrite anyone else's evidence. The address includes the camera, boot and
   sequence number, so two violations can never collide.
3. **The camera uploads the bundle directly to object storage** over HTTPS, including the SHA-256. Object
   storage computes the hash of what it received and refuses the upload if the two do not match. So a
   bundle corrupted in transit is never stored.
4. **Only after the upload succeeds does the camera publish the notice.** The notice is about 2.5 KB:
   envelope, violation details, the `BlobRef`, and the signature. It travels over MQTT and Kafka like any
   other small message, with no special size limits.
5. **Enforcement reads the notice, fetches the bundle, and verifies it** before acting: the size matches,
   the SHA-256 of the downloaded bytes matches the notice, and the signature on that hash is valid for this
   camera's public key, which is stored in the asset registry. If all three hold, Enforcement knows that
   these are exactly the bytes that this camera produced.

The order of steps 3 and 4 is the most important detail. **Upload first, then announce.** If the camera
announced first and the upload then failed, Enforcement would receive a ticket for a coat that was never
handed in. For violations, nothing is urgent, so this order costs nothing.

### 13.3 Incidents: announce the facts now, the clip when it is ready

Incidents are different, because part of an incident *is* urgent. The TOC needs the facts within 5
seconds, and a 10 MB clip on LTE takes 40 seconds to upload. So an incident is announced twice:

1. **Immediately**, an `IncidentNotice` with `state = PENDING`: the incident type, the camera, the lane,
   the time, a 30 KB thumbnail image, and a "watch live" link to the media server. This fits easily within
   any size limit and reaches the TOC in about a second.
2. **When the upload is verified**, a second notice for the same incident with `state = AVAILABLE` and the
   clip's `BlobRef`. The operator's screen shows a "play clip" button.

The timing, by link:

```
Gen-B on fiber, 10 MB at 100 megabits per second:  80 megabits ÷ 100 = 0.8 seconds
Gen-C on fiber, 30 MB at 100 megabits per second: 240 megabits ÷ 100 = 2.4 seconds
Gen-B on LTE,   10 MB at   2 megabits per second:  80 megabits ÷   2 = 40 seconds
```

All three are inside the 60-second target. And because the clip travels on its own HTTPS connection, not
on the camera's MQTT connection, the camera's detections keep flowing while the clip uploads. The
detection traffic itself is tiny — 0.5 messages a second of 110 bytes is under 0.5 kilobits per second —
so it barely competes for bandwidth. Separating the channels fixes head-of-line blocking completely.

Clips are larger than the 5 MB minimum part size, so cameras upload them as resumable multipart uploads in
5 MB parts. If the LTE link drops at second 30, the camera resumes from the last completed part instead of
starting over.

### 13.4 What can go wrong, and what handles it

**The upload succeeded, but the notice was never sent.** The camera crashed between step 3 and step 4.
Now there is an object in storage that nobody knows about. The fix is on the camera: it keeps a small
local record of each item's progress — captured, uploaded, announced, acknowledged — in its storage. This
is called an **outbox**: a durable list of things that still need to be sent. On restart, the camera scans
the outbox and announces anything that was uploaded but not announced. As a second line of defense, a
daily reconciliation job lists every object stored that day and checks that a notice exists for each one.

**The notice arrived, but the object is not there.** With upload-first ordering, this should only happen
if something deleted the object. The most likely culprit is a storage lifecycle rule — a rule that deletes
objects after a set age — that is shorter than a consumer needs. At Marrowby, a contested fine can go to
appeal for up to three years, and the evidence must exist for the whole appeal. So violation bundles are
kept for three years in write-once storage, which cannot be deleted or overwritten before then, even by
an administrator. Incident clips are kept for 90 days, unless an operator marks one for legal hold. The
same reconciliation job checks this direction too: every notice must point at an object that exists.

**An upload starts and never finishes.** A camera begins a multipart upload and is then unplugged.
Unfinished multipart uploads take up storage invisibly. A lifecycle rule aborts any multipart upload that
has not completed within one day.

**Somebody tampers with the evidence.** The camera's signature on the hash makes that detectable. A
modified image changes the hash, and nobody but the camera can produce a valid signature for the new hash.

**Who can see the images?** Images of license plates are personal data. With the images inside Kafka
messages, every license plate was copied to all six Kafka brokers and readable by any service allowed to
read the violations topic. With the claim check, only services granted read access to the evidence bucket
can fetch the images, and every fetch is logged. This privacy improvement was not the reason for the
change, but it is a real benefit.

### 13.5 Gen-A cannot do any of this, so the gateway does it on its behalf

Gen-A cannot be updated. It cannot request a presigned URL, it cannot make an HTTPS upload, and it has no
signing chip. It will keep sending 1.4 MB violation messages over MQTT until 2031.

So the gateway performs the claim check *for* Gen-A. Gen-A cameras connect to an MQTT listener that keeps
the 2 MB limit. When the gateway receives a Gen-A violation, it decodes the base64 images, builds the same
bundle format a Gen-C camera would, uploads it to object storage, signs the hash with the gateway's own
key, and writes a standard `ViolationNotice` to Kafka with `signed_by = GATEWAY`. From Enforcement's
point of view, a Gen-A violation looks exactly like a Gen-C one, except that the chain of custody starts
at the gateway instead of at the camera. Marrowby's legal department reviewed this and accepted it for the
remaining life of Gen-A.

For Gen-A incident clips, which Gen-A cannot send at all, the gateway goes the other way: it *pulls* the
clip. When a Gen-A `IncidentNotice` arrives, a small clip-fetcher service downloads the clip from the
camera's management web server — the same page operators used by hand — and runs the normal claim-check
steps. The 15-minute manual process becomes a 40-second automatic one, without touching the camera.

The general lesson: **for devices you cannot change, put the adapter at the first point you control.**

### 13.6 What the claim check costs

Work out the storage bill. Violation evidence, now including Gen-C's 4K images:

```
Gen-A and Gen-B:  700 cameras × 40 per day = 28,000 violations × 1.05 MB ≈ 29.4 GB per day
Gen-C:            200 cameras × 40 per day =  8,000 violations × 3.6 MB  ≈ 28.8 GB per day
Total                                                                    ≈ 58.2 GB per day
Kept for 3 years: 58.2 GB × 365 × 3                                       ≈ 63.7 TB
```

At about $0.023 per GB per month for frequently accessed object storage, that would be about $1,470 a
month. But evidence is rarely read after its first month, so it moves to an infrequent-access storage
class at about $0.0125 per GB per month after 30 days:

```
first 30 days:   58.2 GB × 30 ≈ 1.75 TB × $0.023    ≈    $40 per month
the rest:        63.7 − 1.75 ≈ 62 TB    × $0.0125   ≈   $775 per month
```

Incident clips: 24 GB a day, kept 90 days:

```
24 GB × 90 = 2,160 GB × $0.023 ≈ $50 per month
```

Upload requests add only a few dollars a month. The total is roughly **$870 a month** in steady state,
which is reached after three years of accumulation.

On the other side, the Kafka violations topic shrinks from 50.5 GB a day of base64 images to notices
only:

```
36,000 notices × 2.5 KB = 90 MB per day
```

That is about 560 times smaller, which is what will make the longer retention period in Part C cheap.

The other costs are not money:

- **A new service** (the upload service) and a new dependency (object storage) on the critical path for
  evidence.
- **A two-step flow** that can fail between its steps, which is why the outbox and the reconciliation job
  exist.
- **Consumers must fetch** the bytes and must hold permission to do so.
- **Cameras need network access to the storage endpoint.** For the LTE cameras, that meant a change to
  the cellular network's access rules, which took the carrier three weeks.
- **The gateway takes on more work** for Gen-A, which makes it a more important component to test.

## Part 14 — Option 4: off-peak transmission

### 14.1 The idea, and the case where it fits

**Off-peak transmission** means holding large, non-urgent data on the device and sending it when the
network is quiet: at Marrowby, between 01:00 and 05:00. It only fits data that meets three conditions:

1. **Nobody needs it soon.**
2. **The device can hold it until the window opens.**
3. **The data would genuinely compete for capacity during the day.**

Bulk recordings meet all three. Analytics wants 24-hour continuous recordings from 40 cameras for a road
planning study. The size of one camera's day:

```
4 megabits per second × 86,400 seconds = 345,600 megabits = 43.2 GB per camera per day
```

On a fiber camera, at 100 megabits per second:

```
345,600 megabits ÷ 100 megabits per second = 3,456 seconds ≈ 58 minutes
```

That fits comfortably inside the four-hour window, so for one fiber camera, off-peak transmission is the
right answer: the daytime uplink stays free for live video and incident clips, and the recording arrives
by morning. (Part 14.3 shows what changes when it is 40 cameras rather than one.)

### 14.2 Off-peak does not create bandwidth

Now try the same thing on an LTE camera, at 2 megabits per second:

```
345,600 megabits ÷ 2 megabits per second = 172,800 seconds = 48 hours
```

It takes two days of continuous uploading to send one day of recording. No transmission window — off-peak
or otherwise — can keep up with that. Even at a lower quality of 1 megabit per second, a day is 10.8 GB,
which takes 12 hours on LTE, three times the length of the window. Off-peak transmission moves traffic
into a different time; it cannot fit more traffic into a link than the link carries.

So the answer for LTE cameras is different: choose Gen-C cameras, which are on fiber, for the study, or have a technician swap
the SD card. It is a reminder that some data is best moved physically.

### 14.3 What goes wrong with off-peak

**The device has to hold the data until the window.** One day of recording is 43.2 GB. Gen-A's 32 MB
buffer holds about one minute of 4-megabit video, and Gen-B's 8 GB card holds:

```
8 GB ÷ (4 megabits per second ÷ 8 bits per byte) = 8,000 MB ÷ 0.5 MB per second = 16,000 seconds ≈ 4.4 hours
```

So only Gen-C, with 128 GB, can hold a full day and wait for the window. That settles which cameras the
study can use before bandwidth is even considered: Gen-C, which are all on fiber.

**Data that exists only on the device is at risk until it is sent.** A camera that is hit by a truck at
23:00 loses everything it was waiting to send at 01:00. That is acceptable for a traffic study, which can
be re-recorded. It is not acceptable for evidence, and it is the main reason violation evidence is never
sent off-peak, even though Enforcement does not need it for hours.

**Everyone starts at once.** If all 40 study cameras start uploading at exactly 01:00, they send:

```
40 cameras × 100 megabits per second = 4,000 megabits per second = 4 gigabits per second
```

into a data center whose incoming link is 1 gigabit per second. Many devices doing the same thing at the
same instant and overwhelming a shared resource is called a **thundering herd**. The usual first fix is to
give each camera its own start time inside the window, computed from its ID, so that the cameras spread
themselves out without any coordination.

But here, spreading the start times is not enough, and the arithmetic shows why. Work out how much the
window can carry at all:

```
1 gigabit per second × 14,400 seconds (01:00 to 05:00) = 14,400 gigabits = 1,800 GB per night
the study needs: 40 cameras × 43.2 GB              = 1,728 GB per night
```

The study needs 96% of the link for the entire window. That is not a timing problem; it is a capacity
problem, and no arrangement of start times solves it. Marrowby keeps 20% of the night-time link for its
own backups, which leaves 800 megabits per second. So the upload scheduler gives each camera a fixed
rate instead of a start time, and the number of cameras follows from the capacity:

```
800 megabits per second × 14,400 seconds ÷ 8 bits per byte = 1,440 GB per night
1,440 GB ÷ 43.2 GB per camera                                ≈ 33 cameras
```

The study ran on 32 Gen-C cameras, each uploading at 25 megabits per second (32 × 25 = 800), finishing in
under four hours. The lesson is general: **an off-peak window is a fixed amount of capacity. Divide before
you promise.**

**The window can end in the middle of an upload.** Use the same resumable multipart uploads as in Part 13,
so that an upload interrupted at 05:00 continues the next night from its last completed part.

### 14.4 When off-peak fits

For large, non-urgent data, on a device with enough storage, where the data can be regenerated if the
device is lost, and where the link is fast enough that the window is long enough. At Marrowby that means
bulk recordings from Gen-C cameras, firmware diagnostic logs, and similar. It does not mean evidence, and
it does not mean anything from Gen-A.

## Part 15 — The camera that was offline for four hours

> *A camera loses connectivity for hours, then reconnects with a backlog. How does it send the backlog
> without delaying live messages?*

This follow-up belongs in Section B because it is a large-transfer problem: the backlog is large even
though every message in it is small.

### 15.1 Make it concrete

On a Tuesday, the cellular carrier has an outage from 13:00 to 17:00. Every LTE camera loses its link:
1,400 Gen-A and 600 Gen-B, 2,000 cameras in all. Fiber cameras are unaffected.

Each camera keeps capturing while it is offline. In four hours, each one buffers:

```
detections: 0.5 per second × 14,400 seconds = 7,200 detections
violations (enforcement cameras): 40 per day × 4/24 ≈ 7 violations
```

### 15.2 How long can a Gen-A camera last offline?

This decides whether the outage causes loss at all. Take a Gen-A enforcement camera and work out how fast
it fills its 32 MB buffer:

```
detections:  0.5 per second × 3,600 seconds × 480 bytes ≈ 0.86 MB per hour
violations:  40 per day ÷ 24 ≈ 1.67 per hour × 1.4 MB   ≈ 2.33 MB per hour
heartbeats:  120 per hour × 220 bytes                   ≈ 0.03 MB per hour
total                                                   ≈ 3.2 MB per hour

32 MB ÷ 3.2 MB per hour ≈ 10 hours
```

So a four-hour outage loses nothing. But after about ten hours, the buffer is full, and Gen-A's firmware
overwrites the oldest data with the newest. Because violations make up most of the buffer, the oldest
*evidence* is what gets overwritten. A Gen-A camera that is not used for enforcement fills its buffer much
more slowly, at about 0.9 MB per hour, and lasts about 36 hours.

This cannot be fixed for Gen-A, because the firmware cannot change. It can be *measured*: when a Gen-A
camera reconnects, the gateway compares the oldest buffered `event_time` it receives with the time the
camera went silent, and if there is a gap, it records exactly how many hours were overwritten.

### 15.3 What goes wrong if every camera just sends everything

Suppose every camera reconnects at 17:00 and sends its whole backlog as fast as its link allows. One Gen-A
camera's 7,200 detections are:

```
7,200 × 480 bytes = 3.46 MB
3.46 MB × 8 = 27.6 megabits ÷ 2 megabits per second ≈ 14 seconds
```

So 2,000 cameras deliver 14.4 million messages in about 14 seconds:

```
2,000 × 7,200 = 14,400,000 messages ÷ 14 seconds ≈ 1,000,000 messages per second
```

The gateway is sized for 20,000 messages per second, about three times the morning peak of 6,300. A burst
of a million per second overwhelms it, and an overwhelmed gateway slows down for *every* camera,
including the 2,200 fiber cameras that were never offline. Signal Timing loses live data from the whole
city, not just from the 2,000 cameras that had the outage.

There is a second problem even before the backlog: 2,000 cameras opening encrypted connections in the same
second is a thundering herd of its own, and connection setup is expensive for the broker. Cameras should
wait a random delay before reconnecting — Marrowby uses a random value between 0 and 60 seconds — which
spreads 2,000 reconnections to about 33 a second.

### 15.4 Two lanes on the camera

For cameras whose firmware can be changed (Gen-B and Gen-C), the fix is to keep two separate queues on the
camera:

- **The live lane** holds messages created since the connection came back. It is always sent first, with
  no rate limit.
- **The backfill lane** holds everything buffered during the outage. It is sent oldest first, and only at
  a rate the gateway allows. Every message sent from it has `is_backfill = true`.

Within the backfill lane, evidence goes before detections: violation and incident notices first, then
detections. If the buffer ever fills, the camera does not simply delete the oldest data. It first
*summarizes* raw detections into per-minute counts for each lane, which preserves most of their value
for Analytics at a fraction of the size. Over four hours:

```
7,200 raw detections → 240 one-minute summaries (one per minute, per camera, all lanes together)
```

That is 30 times smaller. Only if summarizing is not enough does the camera delete data, and then it
deletes summaries before evidence.

```mermaid
flowchart LR
    subgraph Camera["Gen-B or Gen-C camera after reconnecting"]
        L["Live lane<br/>new messages<br/>sent immediately"]
        F["Backfill lane<br/>buffered messages<br/>evidence first, then detections<br/>is_backfill = true"]
    end
    GW["Gateway<br/>grants backfill rate per camera"]
    LT["cam.detections<br/>live topic"]
    BT["cam.detections.backfill<br/>backfill topic"]
    ST["Signal Timing"]
    AN["Analytics"]
    L --> GW
    F -->|"rate-limited"| GW
    GW --> LT
    GW --> BT
    LT --> ST
    LT --> AN
    BT --> AN
```

### 15.5 On the server: a separate topic and a rate budget

The gateway sends backfill messages to a separate Kafka topic, `cam.detections.backfill`. Signal Timing,
which has no use for old data, never subscribes to it, so it never even sees the backlog. Analytics
reads both topics and puts the records in order by `event_time` and `seq`. Violation and incident
notices go to their normal topics, because Enforcement and the TOC want them however late they are.

Gen-A cameras cannot set `is_backfill`, so the gateway sets it for them: any Gen-A message whose
`event_time` is more than 60 seconds older than `received_at` is treated as backfill.

The rate budget is worked out from spare capacity. At 17:00, live traffic is at about the daily average:

```
gateway capacity                 20,000 messages per second
live traffic, whole city        − 2,100
spare for backfill               17,900 messages per second
```

Gen-B and Gen-C cameras send live data in their own lane, so their backlog does not delay their live data.
They can drain slowly. Give each of the 600 Gen-B cameras 5 messages a second:

```
600 cameras × 5 per second = 3,000 per second
Each camera's net drain rate: 5 − 0.5 (its own new live messages) = 4.5 per second
Time to drain 7,200: 7,200 ÷ 4.5 = 1,600 seconds ≈ 27 minutes
```

Gen-A cameras are different. Their firmware sends buffered messages in arrival order, first in, first
out, with no live lane, so **every live message from a Gen-A camera waits behind its entire backlog.** The
faster a Gen-A camera drains, the sooner Signal Timing gets live data from that intersection again. So
give Gen-A the rest of the spare capacity:

```
spare left for Gen-A: 17,900 − 3,000 = 14,900 per second
per Gen-A camera:     14,900 ÷ 1,400 ≈ 10.6 per second
net drain rate:       10.6 − 0.5 = 10.1 per second
time to drain:        7,200 ÷ 10.1 ≈ 713 seconds ≈ 12 minutes
```

The gateway enforces those rates through the MQTT broker's per-client publish rate limit. For Gen-B and
Gen-C, it also sends the budget to each camera on a control topic, `cams/<camera_id>/control`, so the
camera paces itself rather than being throttled.

That is the principle in this follow-up: **spend spare capacity where the backlog blocks live data.**
Gen-B's backlog blocks nothing, so it goes slowly. Gen-A's backlog blocks its own live data, so it gets
most of the capacity. The honest result is that Signal Timing loses live data from Gen-A intersections
for about 12 minutes after the outage ends, in addition to the four hours of the outage itself. Signal
Timing handles both the same way: it runs those intersections on their fixed backup timing plans until
fresh data arrives.

## Part 16 — The recommendation, message type by message type, and what it costs

### 16.1 The recommendation

No single option is right for all of Marrowby's large data, because the data differs in exactly the
properties the options depend on. So the recommendation is one path per kind of data:

| Data | Path | Why this one |
| --- | --- | --- |
| Detections, heartbeats | inline in the message, as now | already small |
| Violation evidence, Gen-B and Gen-C | **claim check**: upload the signed bundle to object storage, then publish a 2.5 KB notice | must be complete, verifiable and kept for years; nothing is urgent |
| Violation evidence, Gen-A | Gen-A sends as now; **the gateway performs the claim check** for it | Gen-A cannot change |
| Incidents, all cameras | **small notice immediately** with a thumbnail and a live-view link; **clip by claim check** (Gen-A: pulled by the gateway); second notice when the clip is available | the facts are urgent, the clip is not |
| Live video | **media streaming** through the media server, as now | continuous, watched live, worthless when late |
| Bulk recordings | **off-peak**, resumable, rate-paced upload, Gen-C cameras only | huge, not urgent, can be re-recorded |

And the options it rejects, with the reason:

- **Chunking through the broker** is rejected everywhere at Marrowby. It multiplies loss on flaky links,
  needs a stateful reassembler, and still copies large bytes into the log. Its good idea — sending
  separately acknowledged parts — survives inside resumable uploads.
- **Off-peak for evidence** is rejected, because evidence that exists only on a camera is at risk until
  it leaves, and the 14-day legal deadline makes delays costly.
- **Raising the size limit again** is rejected for everything except Gen-A's own MQTT listener.

With the claim check in place, every message on Waymark's main path is under 256 KB, so the MQTT
broker's maximum packet size and every Kafka topic limit go back to 256 KB, except Gen-A's listener,
which stays at 2 MB until 2031.

### 16.2 How completeness and integrity are verified

The question asks specifically how you would know that a large payload arrived whole and unaltered. At
Marrowby, five checks run at different points:

1. **On upload**, object storage checks the SHA-256 the camera sent against the bytes it received, and
   refuses a mismatch. A corrupted transfer is never stored.
2. **In the notice**, the size, SHA-256 and camera signature travel with the reference, through the
   ordinary acknowledged message path.
3. **Before acting**, each consumer checks the downloaded bytes against the size and hash in the notice,
   and checks the signature against the camera's public key from the asset registry.
4. **Inside the bundle**, a manifest lists each file with its own hash, so a bundle that is missing an image
   or contains an extra one is detected even if someone recomputed the outer hash.
5. **Daily**, a reconciliation job checks both directions: every stored object has a notice, and every
   notice has an object.

### 16.3 What it costs

To state the cost plainly, as Part 0 asked:

- About **$870 a month** of object storage at steady state, after three years of evidence have
  accumulated.
- An **upload service** and a **clip-fetcher service** to build and run.
- A **two-step flow** with an outbox on the camera and a reconciliation job, because the two steps can
  fail separately.
- **Firmware changes** for Gen-B and Gen-C (one six-week rollout), and a **cellular network rule change**
  so LTE cameras can reach object storage.
- **More responsibility in the gateway**, which now performs claim checks for Gen-A.

And what it buys:

- Incident clips reach the TOC in under a minute, instead of after a 15-minute manual download.
- Gen-C's 4K evidence works, and the next generation's 8K evidence will too, without touching any limit.
- Large uploads no longer block detections, so Signal Timing is no longer blinded after every violation and
  every incident.
- The Kafka violations topic is about 560 times smaller, which makes the longer retention period in Part C
  cost almost nothing for violations.
- License plate images are no longer copied to every Kafka broker.

---

# Section C — Finding and stopping message loss

The third situation: the system is losing messages. The options on the table are dead-letter queues,
retries, retention settings, and TTL. The question asks which of these would actually stop the loss, and
what you would check first.

The question page's hint is *find where messages disappear*. That is the whole method. Every one of the
four options fixes a particular kind of loss at a particular place, and none of them fixes loss in
general. So before you choose any of them, you have to know where the loss is happening.

## Part 17 — What "we are losing messages" looked like at Marrowby

Nobody at Marrowby saw a message being lost. Loss does not produce an error you can look at; it produces
an absence. Here is how it was noticed.

Every enforcement camera keeps a daily count of the violations it captured. The count exists for a
legal reason: when a camera's calibration is audited, the auditor compares the camera's own count with
the number of fines issued. In November 2026, Enforcement's monthly comparison showed fines running
about 2% below the cameras' capture counts. At 36,000 violations a day, 2% is about 720 a day that were
captured and never turned into a fine or a recorded decision not to fine. Around the same time, Analytics
reported unexplained holes in hourly detection counts at some intersections.

The platform team met. Within ten minutes there was a list on the whiteboard — add a dead-letter queue,
add retries, increase retention, set a TTL — which is the list in the question. Each item was proposed by
someone who had seen it fix message loss somewhere else. That is exactly why it is dangerous: each of
them *did* fix loss somewhere else, for a cause that may not exist here.

The question asks what you would check first. The answer is not one of the four options. **First, find
out where the messages disappear.** The rest of Section C does that, and then evaluates each option
against what was actually found.

## Part 18 — The four places a message can disappear

A message from a camera passes through four hand-overs before it becomes a fine. It can disappear at any
of them, and each place has its own typical causes. The question page groups them as *before the broker,
inside it, or after a consumer reads*. It helps to split "before the broker" into the camera's link and
the gateway's hand-over, because at Marrowby they are separate programs with separate bugs.

```mermaid
flowchart LR
    CAM["Camera"] -->|"1. camera to MQTT broker"| MQ["MQTT broker"]
    MQ -->|"2. gateway hand-over"| GW["Gateway"]
    GW --> K["Kafka"]
    K -->|"4. consumer reads"| C["Consumer"]
    C --> OUT["Fine issued or decision recorded"]

    L1["Loss here:<br/>QoS 0, no acknowledgment<br/>camera buffer overwritten<br/>camera gives up after refusals"]
    L2["Loss here:<br/>gateway acknowledges before Kafka has it<br/>write error caught and logged<br/>broker queue limit or node crash"]
    L3["Loss here, inside Kafka:<br/>retention deletes unread data<br/>write acknowledged by one copy only"]
    L4["Loss here:<br/>offset committed before processing finished<br/>error caught and skipped<br/>group restarts from the newest message"]

    L1 -.- CAM
    L2 -.- GW
    L3 -.- K
    L4 -.- C
```

### 18.1 Place 1: between the camera and the MQTT broker

- **QoS 0 has no acknowledgment, so it has no retry.** If a cellular link drops while a QoS 0 message is
  in flight, the message is gone, and neither side knows. Gen-A uses QoS 0.
- **The camera's buffer is overwritten.** Part 15.2 showed that a Gen-A enforcement camera's buffer fills
  in about ten hours.
- **The camera gives up.** A camera that keeps getting refused may delete the message after some number of
  attempts. Whether it does, and after how many, is a firmware decision that most people never look up.

### 18.2 Place 2: the hand-over from the broker to Kafka

- **The gateway acknowledges too early.** Many MQTT client libraries acknowledge a message to the broker
  automatically, as soon as it arrives, unless you turn on manual acknowledgment. If the gateway pod then
  crashes before its Kafka write completes, the broker has already deleted the message, believing it
  delivered.
- **A write error is caught and logged.** The gateway's Kafka write fails, the code logs a warning and
  moves on, and the message is acknowledged to the broker as if it had succeeded.
- **The broker drops messages.** The broker holds messages for each subscriber in a per-session queue. If
  that queue reaches its configured limit, or if the broker node holding it crashes and the queue was only
  in memory, those messages are gone.

### 18.3 Place 3: inside Kafka

- **Retention deletes data nobody has read yet.** Kafka deletes old data by age, whether or not every
  consumer has read it. If a consumer is down for longer than the retention period — 72 hours at
  Marrowby — the oldest unread messages are deleted before it comes back.
- **A write was acknowledged by only one copy.** A Kafka producer setting called `acks` controls how many
  copies must exist before Kafka confirms a write. With `acks=1`, only the partition's *leader* (the broker
  that currently accepts writes for it) must have the message. If that broker fails before the other copies
  catch up, a new leader is chosen without the message, and an acknowledged write disappears.

Other brokers have more places to lose things inside them — a TTL that expires messages, a queue length
limit that drops the oldest — and Part 20 covers those.

### 18.4 Place 4: after the consumer reads

- **The offset is committed before processing is finished.** A consumer tells Kafka "I have handled
  everything up to here" by committing an offset. If it commits before the work is actually done and then
  crashes, those messages will never be offered to it again.
- **An error is caught and skipped.** The consumer cannot process a message, logs it, and moves on. The
  message counts as consumed; the fine is never issued.
- **The consumer group restarts from the newest message.** When a consumer has no committed offset —
  because it is new, or because its stored offsets have expired after a long outage — Kafka's default
  (`auto.offset.reset = latest`) is to start from the newest message and skip everything before it. No
  error is produced.
- **A filter discards what it does not understand.** A consumer that only knows schema version 2 throws
  away version 3 messages as "invalid". Part 6 exists to prevent this.

Twelve causes, in four places. Each of the four options on the whiteboard addresses at most two or three
of them. That is why you have to know which ones are happening.

## Part 19 — Locating the loss by counting at every hop

### 19.1 What you count with

To find where messages disappear, you need to know how many *should* exist at each hop and compare it
with how many *do*. That needs a trustworthy count at the very start, and this is where the format
standard from Part 5 shows its value:

- **Gen-B and Gen-C** messages carry `boot_id` and `seq`. For each camera, boot and message type, the
  number of messages produced is simply the range of sequence numbers, and any number that never arrives
  is a message lost before the gateway. This is exact.
- **Gen-A** messages carry no sequence numbers, so for most Gen-A data there is no exact count. For
  violations, though, the legal capture counter from Part 17 gives an exact daily count per camera, read
  from the camera's management page.

Then you count the same messages at every later hop: at the MQTT broker (its own statistics), at the
gateway, in the Kafka topic (a small counting consumer reads every message and tallies them by camera),
and at each consumer, both when a message is *read* and when its processing is *finished*. Reading and
finishing are counted separately on purpose. Place 4 in Part 18 is entirely about the difference between
them.

### 19.2 One week of violations, hop by hop

The platform team ran the counts for the week of Monday 9 to Sunday 15 November 2026. Start with the
expected total:

```
900 enforcement cameras × 40 violations per day × 7 days = 252,000 violations captured
```

| Hop | Count | Lost at this hop |
| --- | --- | --- |
| Captured by cameras | 252,000 | — |
| Received by the MQTT broker | 249,480 | 2,520 |
| Written to Kafka `cam.violations` | 247,880 | 1,600 |
| Read by the Enforcement consumer | 247,880 | 0 |
| Finished processing (fine issued, or decision recorded) | 246,680 | 1,200 |

```
total lost: 2,520 + 1,600 + 1,200 = 5,320
5,320 ÷ 252,000 ≈ 2.1%
```

That matches the 2% Enforcement saw. More importantly, the table shows that there is not one leak but
three, at three different hops. Each one needs to be explained.

### 19.3 Leak 1: 2,520 lost between Gen-A cameras and the broker

Split the first gap by camera generation. All of it comes from Gen-A:

```
Gen-A enforcement cameras: 300 × 40 × 7 = 84,000 captured
received from Gen-A:                      81,480
lost:                                      2,520 = 3.0% of Gen-A violations
lost from Gen-B and Gen-C:                     0
```

Gen-B and Gen-C use QoS 1, so a message lost in transit is resent. Gen-A uses QoS 0, so it is not.
Violations are lost at a higher rate than you might expect from occasional link drops because they are
large: each takes 5.6 seconds to send on LTE (Part 10.2), so a link drop is far more likely to happen
during a violation than during a 480-byte detection.

### 19.4 Leak 2: 1,600 lost in the gateway

Split the second gap by camera and firmware version. It all comes from 20 Gen-C cameras, all on firmware
3.2, all starting on Saturday 14 November.

Firmware 3.2 is the release that switched evidence to 4K (Part 10.2). Its staged rollout reached the 10%
stage — 80 of the 800 Gen-C cameras, 20 of them enforcement cameras — that Saturday. As Part 10.2 described, the
platform team had raised the MQTT broker's limit to 8 MB, but nobody raised the Kafka topic's limit from 2
MB. So the broker accepted each 4.8 MB message, and Kafka refused it. The gateway's code caught the
error, logged a warning, and acknowledged the message to the broker anyway. Every one was lost:

```
20 cameras × 40 violations per day × 2 days (Saturday and Sunday) = 1,600
```

This leak illustrates two earlier Parts at once. Part 10.3 warned that there is a limit at every hop, and
raising some of them moves the failure to the next one. And Part 8 described a metric — rejection rate by
firmware version, compared during staged rollouts — that would have stopped this rollout on its first
day. It did not exist yet.

### 19.5 Leak 3: 1,200 read but never processed

The third gap is between "read" and "finished", inside Enforcement's consumer. Enforcement's code reads a
batch of messages from Kafka, hands them to a pool of worker threads, and immediately reads the next batch.
Its Kafka client is set to commit offsets automatically every few seconds, and the automatic commit records
everything the consumer has *read*, including messages still waiting in the worker pool's in-memory queue.

That week, Enforcement's consumer was killed three times for running out of memory. The cause is worth
noticing: each violation message carried 1.4 MB of base64 images, and a batch of 500 of them is about 700
MB of memory before any processing starts. Each time the process was killed, the messages waiting in the
worker queue — about 400 — had already been committed, so Kafka never offered them again:

```
3 out-of-memory kills × about 400 queued messages = about 1,200 lost
```

So this leak, too, was caused partly by large messages.

### 19.6 What the counts ruled out

The counts are as useful for what they exclude. Several suspected causes were not happening:

- **Retention.** Enforcement's largest lag that week was 40 minutes, far below the 72-hour retention. No
  unread data was deleted.
- **Kafka replication.** The gateway writes with `acks=all`, and the topic count matched the gateway's
  write count exactly.
- **The broker's queue limits.** The gateway's subscription queue never held more than 2,000 messages,
  well below its limit.

That matters for the four options on the whiteboard, because one of them — retention — targets a cause
that was not happening.

### 19.7 Which option fixes which leak

| Leak | Retries | Dead-letter queue | Retention | TTL | What actually fixes it |
| --- | --- | --- | --- | --- | --- |
| 1. Gen-A QoS 0 | Yes, but only by switching to QoS 1, which *is* retrying with acknowledgments | No | No | No | QoS 1, and keep each message in the camera's buffer until it is acknowledged |
| 2. Oversized message dropped in the gateway | No: a message that is too large fails on every attempt | It would have made the loss *visible*, but not delivered the messages | No | No | Never acknowledge after a failed write; the claim check from Part B |
| 3. Offset committed before processing | No | No | No | No | Commit only offsets whose processing has finished |

This is the honest answer to "which of these would actually stop the loss": **at Marrowby, retries stop
one of the three leaks, a dead-letter queue would have exposed another, and nothing on the list touches the
third.** Retention would protect against a fourth kind of loss that is not currently happening, and TTL,
as Part 20.4 shows, would add a new one.

## Part 20 — The four options, one at a time

Now that the actual leaks are known, evaluate each option in general: what it does, which loss causes it
addresses, and how it can itself cause loss. The last point is part of the question — *which of these
settings can themselves cause loss* — and the answer is surprising: all four can.

### 20.1 Retries

**What it does.** When a send or a processing step fails, try it again.

**Which loss it addresses.** Transient failures at a hop where the sender *knows* the attempt failed: a
dropped cellular link, a Kafka broker briefly unavailable, a downstream service that timed out. The
condition is important. A sender can only retry if it has some signal that the first attempt did not
succeed, and that signal is an acknowledgment that did not arrive. With QoS 0 there is no acknowledgment
to miss, which is why "add retries" for Gen-A really means "switch to QoS 1".

**Where retries already exist.** The Kafka producer retries failed writes automatically, until a time limit
called `delivery.timeout.ms` (two minutes by default) runs out. Then it reports a failure to the
application. Retries cannot help an application that ignores that report, which is exactly what Leak 2
was.

**What retries cost.**

- **Duplicates.** If the first attempt actually succeeded but its acknowledgment was lost, the retry
  delivers the message a second time. Part 22 is entirely about this.
- **Retry storms.** If 2,000 cameras fail at the same moment and all retry after exactly one second, they
  all retry at the same moment again. The standard fix is **exponential backoff with jitter**: wait 1
  second, then 2, then 4, up to a ceiling, and add a random amount to each wait so that clients drift
  apart.
- **Wasted effort on permanent failures.** A message that is malformed or too large fails on every
  attempt. Retrying it only delays everything behind it.

**How retries can cause loss.** A consumer that retries a poison message forever, in place, stops its whole
partition. Part 7.2 showed where that ends: the good messages behind it wait until retention deletes them.
So consumer retries must be bounded — Marrowby uses five attempts over about a minute — and a message that
still fails goes to a dead-letter queue.

### 20.2 Dead-letter queues

**What it does.** A **dead-letter queue** (DLQ) is a separate queue or topic where a message is moved after
it has failed processing a set number of times. The point is to get the message out of the way, so it
stops blocking others, and to keep it, so a person can look at it.

**Which loss it addresses.** Poison messages. Without a DLQ, a poison message is either skipped silently
(lost) or retried forever (blocking, and eventually causing retention loss). With a DLQ, it is set aside
where it can be found. Notice what a DLQ does *not* do: it does not deliver the message. It converts an
invisible loss into a visible pile of messages that still need a decision.

Kafka does not have built-in DLQs. A consumer implements one by writing the failed message, with the error
and the number of attempts, to its own topic, such as `enforcement.dlq`, and then committing the original
offset. Amazon SQS has one built in: a *redrive policy* moves a message to the DLQ after it has been
received a configured number of times, `maxReceiveCount`, without being deleted.

**What a DLQ needs in order to be useful.** An owner, an alert when anything arrives in it, a tool to send
messages back to the main queue once the cause is fixed (often called *redrive*), and a retention period
longer than the time it takes someone to investigate. Without those, a DLQ is the same loss, slower.

**How a DLQ can cause loss.** Three ways, all real:

1. **Its retention is shorter than the time before anyone looks.** In Amazon SQS standard queues, a message
   moved to a DLQ keeps its *original* enqueue time, so its age keeps counting from when it first entered
   the source queue. A message that spent three days failing in a source queue, then moved to a DLQ with a
   four-day retention period, is deleted one day later. AWS recommends that a DLQ's retention be longer than
   its source queue's for this reason.
2. **Messages are sent there that were never broken.** In SQS, after a consumer receives a message, the
   message is hidden from other consumers for a *visibility timeout* (30 seconds by default). If processing
   takes longer than that, the message reappears and is received again, and its receive count goes up. If
   Enforcement's processing took 45 seconds per violation with a 30-second visibility timeout and a
   `maxReceiveCount` of 3, perfectly good violations would be moved to the DLQ simply for being slow.
3. **Transient failures are sent there.** If the license-plate lookup service is down for five minutes and
   every failure goes straight to the DLQ, then every violation in those five minutes is set aside:

   ```
   0.42 violations per second × 300 seconds ≈ 125 violations
   ```

   They are not technically lost, but unless someone redrives them, the effect is the same. Transient
   failures should be retried with backoff. Only failures that will happen again on every attempt belong
   in a DLQ.

**At Marrowby,** none of the three leaks was a poison-message problem, so a DLQ would not have stopped any of
them. But Enforcement had been "logging and skipping" violations whose license plate could not be read,
and counting them as processed. Those now go to `enforcement.dlq`, where a human reviewer looks at the
images — which is, in fact, what the law requires before a fine can be dismissed.

### 20.3 Retention settings

**What it does.** Retention decides how long the broker keeps a message, whether or not it has been read.

**Which loss it addresses.** One cause only: a consumer that falls further behind than the retention period,
so that data is deleted before it is read. That happens when a consumer is down for a long time and
nobody notices.

Work out how long that can be at Marrowby. Suppose Enforcement deploys a broken release at 17:00 on the
Friday before a holiday Monday, and nobody looks until 09:00 on Tuesday:

```
Friday 17:00 to Tuesday 09:00 = 7 hours + 24 + 24 + 24 + 9 hours = 88 hours
```

With the current 72-hour retention, the oldest 16 hours of that backlog would be deleted before anyone
started fixing the consumer. After the fix, the consumer also needs time to catch up. At an average of 0.42
violations per second, the backlog is:

```
0.42 × 88 × 3,600 ≈ 133,000 violations
at 20 per second when catching up: 133,000 ÷ 20 ≈ 6,650 seconds ≈ 1.8 hours
```

So the retention period needs to be at least about 90 hours. Marrowby chose **7 days** (168 hours), which
covers that case with more than three days of margin.

**What it costs.** Disk, in proportion to message size. And here the work in Sections A and B makes a large difference:

```
cam.violations, notices only (after Part B):  90 MB per day × 7 days × 3 copies ≈ 1.9 GB
cam.violations, with base64 images (before):  50.5 GB per day × 7 × 3          ≈ 1.06 TB
cam.detections, protobuf (after Part A):      20 GB per day × 7 × 3             = 420 GB
cam.detections, JSON (before):                87.1 GB per day × 7 × 3           ≈ 1.83 TB
```

A longer retention period is cheap *because* the messages were made small first. On the old formats, these
two topics alone would need about 2.9 TB of Kafka disk at 7 days, against about 422 GB now.

**How retention can cause loss.** By being too short, as above. And through a less obvious setting: Kafka
also expires the *committed offsets* of a consumer group that has been inactive for a while — seven days by
default (`offsets.retention.minutes`). A consumer that comes back after more than seven days has no
committed offset, and with the default `auto.offset.reset = latest`, it starts at the newest message and
silently skips the entire backlog. Consumers that must see every message, like Enforcement and Analytics,
set `auto.offset.reset = earliest`, so that a missing offset means "start from the oldest message still
kept" rather than "skip everything".

**What retention cannot do.** It cannot help a message that never reached Kafka (Leaks 1 and 2), and it
cannot help a message that was read and committed without being processed (Leak 3). Retention only protects
data that is sitting in the broker, unread.

### 20.4 TTL (time-to-live)

**What it does.** A **TTL** is a time limit on a message: if it has not been consumed within that time, the
broker deletes it (or, in some brokers, moves it to a dead-letter queue).

**Which loss it addresses.** None. A TTL never prevents loss. It *is* loss, deliberately scheduled. This is
the option to reject in Part C, and saying so plainly is part of a strong answer.

**When TTL is correct.** When a message becomes worthless, or even harmful, after a certain time, *for every
reader*. Marrowby has one good example: commands sent *to* cameras. If the TOC tells a camera "switch to
night mode" and the camera is offline for six hours, executing that command at dawn when it reconnects
would be wrong. So commands are sent with an MQTT 5 *message expiry interval* of 5 minutes, and an expired
command is never delivered.

**The TTL that was proposed at Marrowby, and why it is wrong.** Signal Timing asked for a 10-second TTL on
detections, because detections older than 10 seconds are useless to *it*. But detections are read by
Analytics too, and Analytics wants every detection, however late. A 10-second TTL on the shared path would
delete every detection delayed by more than 10 seconds, for everyone. During the four-hour carrier outage
in Part 15, that is every buffered message:

```
2,000 cameras × 7,200 detections = 14,400,000 detections deleted on arrival
```

Kafka has no per-message TTL. The closest setting, `retention.ms = 10000` on the topic, deletes by whole
segments, would not behave precisely, and would still delete data for every consumer.

**The right place for a freshness rule is the consumer that has it.** Signal Timing applies the rule to its
own reading: if `now − event_time > 10 seconds`, skip the message. The separate backfill topic from Part 15
already keeps nearly all old data away from it. Each consumer decides what is too old *for itself*, and
nobody else's data is deleted.

**How TTL causes loss:** by working exactly as designed, on a message that some reader still needed.

### 20.5 The same four settings in other brokers

The question does not name a broker, and the details differ. This table gives the equivalent settings in
four common systems, along with the default behavior in each that most often causes silent loss.

| | Kafka | Amazon SQS | RabbitMQ | MQTT 5 |
| --- | --- | --- | --- | --- |
| **Retention** | `retention.ms`, default 7 days; deleted in whole segments | `MessageRetentionPeriod`, default 4 days, maximum 14 days | classic queues keep messages until consumed, unless a TTL or length limit is set; streams use `max-age` | the broker keeps queued messages for a persistent session until the session expires |
| **TTL** | none per message | none per message | per queue (`x-message-ttl`) or per message (`expiration`) | message expiry interval, per message |
| **Dead-letter** | not built in; the consumer writes to its own DLQ topic | redrive policy with `maxReceiveCount` | a dead-letter exchange receives rejected, expired and overflowed messages | none |
| **Retries** | producer retries until `delivery.timeout.ms` (default 2 minutes); consumer retries are application code | redelivery after the visibility timeout (default 30 seconds) | consumer rejects with requeue | QoS 1 and 2 resend until acknowledged |
| **Silent-loss default to check** | `auto.offset.reset = latest` when offsets are missing | DLQ retention not longer than the source queue's | when a length limit is set, the default overflow behavior drops the oldest messages | QoS 0 |

## Part 21 — Acknowledgments: handing over custody one hop at a time

Leaks 1, 2 and 3 have something in common. In each case, some component said "I have this message" — or
said nothing at all — before the message was actually safe at the next hop. The general fix is a single
rule:

> **A hop acknowledges a message only after the next hop has durably accepted it.**

Think of it as a hand-over of custody. At every moment, exactly one component is responsible for the
message, and it does not let go until the next component has signed for it. If anything fails in between,
the message is still held by someone who knows it has not been handed over yet.

```mermaid
sequenceDiagram
    participant Cam as Camera
    participant MQ as MQTT broker
    participant GW as Gateway
    participant K as Kafka
    participant En as Enforcement
    participant DB as Fines database

    Cam->>MQ: PUBLISH QoS 1, message kept in camera buffer
    MQ->>MQ: store in gateway session queue, persisted
    MQ-->>Cam: PUBACK, camera may now delete its copy
    MQ->>GW: deliver
    GW->>K: produce with acks=all
    K->>K: written to at least 2 of 3 copies
    K-->>GW: acknowledged
    GW-->>MQ: PUBACK, manual and only now, broker may delete
    K->>En: poll
    En->>DB: create fine and record message key, one transaction
    DB-->>En: committed
    En->>K: commit offset, only after the database commit
```

Go through each hand-over:

1. **Camera to broker.** With QoS 1, the camera keeps the message in its buffer until the broker sends
   `PUBACK`. The broker sends `PUBACK` only after it has stored the message in the gateway's session
   queue, which at Marrowby is persisted to disk on two of the three broker nodes. This closes Leak 1, once
   Gen-A is switched to QoS 1. Gen-A's firmware cannot be replaced, but its QoS level is a setting on its
   management page, and changing it on 1,400 cameras took a script two days.
2. **Broker to Kafka, through the gateway.** The gateway turns off automatic acknowledgment in its MQTT
   client. It writes to Kafka with `acks=all`, which means the partition leader waits for every copy that
   is currently in sync, and with `min.insync.replicas=2` Kafka refuses the write unless at least two
   copies have it. Only when Kafka confirms does the gateway send `PUBACK` to the broker. If the gateway
   crashes first, the broker still has the message and redelivers it to another gateway pod.
3. **What the gateway does when Kafka refuses permanently.** If a write fails in a way that will never
   succeed — a message that is too large, for example — the gateway must still not drop it. It writes the
   message to quarantine (Part 7) and only then acknowledges. A message too large for Kafka is also too large
   for the Kafka quarantine topic, so its bytes go to an object-storage quarantine bucket and a small record
   pointing at them goes to `cam.quarantine`. This closes Leak 2 at once, even before the claim check is
   built.
4. **Kafka to the consumer.** Enforcement commits an offset only after the fine (or the decision not to fine)
   is committed in its own database. This closes Leak 3.

### 21.1 Committing offsets with a worker pool

Leak 3 happened because Enforcement processes messages in parallel. You can keep the parallelism and still
commit correctly. The rule is: **commit only up to the first message that has not finished.**

A Kafka offset commit means "the next message I need is at this position", so committing 102 means "I have
finished everything before 102". Suppose the consumer has handed messages 100 to 104 from one partition to
its workers, and workers have finished 100, 101 and 103 so far:

```
offset:     100   101   102   103   104
finished:   yes   yes   no    yes   no
safe to commit: 102  (everything before 102 is finished)
```

The consumer commits 102, not 105. Message 103 is finished but not yet covered by the commit. If the process
dies now, 102, 103 and 104 are offered again, and 103 is processed twice. That is a duplicate, not a loss,
and Part 22 deals with duplicates.

Since the claim check, the out-of-memory kills have also stopped: a batch of 500 violation notices is about
1.25 MB, not 700 MB, because the images are fetched one at a time by the worker that needs them.

### 21.2 What custody costs

`acks=all` adds a few milliseconds to each write, because Kafka waits for a second copy. At Marrowby's 2,100
messages a second, that is irrelevant. Manual acknowledgment in the gateway means the broker holds each
message slightly longer, which at Marrowby's rates is a few hundred messages at any moment. And every hop
that can now retry can now produce duplicates, which is the next Part.

## Part 22 — Duplicates: why the counts went up after retries

> *After you add retries, downstream event counts go up. What happened, and how do you fix it?*

### 22.1 What happened

A week after Gen-A was switched to QoS 1, Analytics reported that daily detection counts from Gen-A cameras
had risen by about 2.5%. Two things were happening at once, and it is worth separating them:

- **About 1.6% was messages that used to be lost and now arrive.** That is the fix working. (This is also
  the first time anyone could measure how much Gen-A *detection* data QoS 0 had been losing, because
  detections, unlike violations, have no on-camera counter.)
- **About 0.9% was the same message arriving twice.** That is the cost of the fix.

The duplicates come from the window between "the message arrived" and "the sender learned that it arrived":

1. **The acknowledgment is lost, not the message.** A Gen-A camera sends a detection, the broker stores it
   and sends `PUBACK`, and the cellular link drops before the `PUBACK` reaches the camera. The camera
   resends. The broker now has two copies.
2. **A gateway pod crashes after writing to Kafka but before acknowledging to the broker.** The broker
   redelivers to another pod, which writes the message to Kafka again.
3. **A consumer crashes after processing but before committing.** On restart it processes the same
   messages again (Part 21.1).

In numbers, for Gen-A detections:

```
Gen-A detections per day: 1,400 × 0.5 × 86,400 = 60,480,000
duplicates at 0.9%:        60,480,000 × 0.009   ≈ 544,000 per day
```

This is what "at-least-once delivery" means: every message arrives, *at least* once, and some arrive more
than once. Duplicates are not a bug in the retry logic. They are the price of not losing messages.

### 22.2 Why not "exactly once"?

You might ask for exactly-once delivery instead. It exists only within individual hops. MQTT's QoS 2 gives
exactly-once delivery between the camera and the broker, using a four-step handshake that costs twice the
round trips of QoS 1 on every message, over cellular. Kafka's transactions give exactly-once processing
between Kafka topics. But nothing gives exactly-once delivery across the whole path, from a camera on a
pole to a row in the fines database, because the hops are separate systems that cannot share one
transaction.

So the practical goal is different: **at-least-once delivery, plus processing that gives the same result
however many times it runs.** Processing with that property is called **idempotent**. A fine-issuing step
that checks "have I already issued a fine for this violation?" before issuing one is idempotent. A counter
that adds 1 every time it sees a message is not.

### 22.3 Where to remove duplicates

**At the gateway, as a first filter.** For Gen-B and Gen-C, the envelope makes this cheap. For each camera,
message type and boot, the gateway remembers the highest `seq` it has seen, plus a bitmap — one bit per
sequence number — of which of the last 4,096 numbers have arrived. A message whose number is already marked
is a duplicate. The memory needed:

```
per camera and message type: 8 bytes (boot_id) + 8 bytes (highest seq) + 4,096 bits (512 bytes) = 528 bytes
4,200 cameras × 5 message types × 528 bytes ≈ 11 MB for the whole city
```

Compare that with remembering every message ID for a day. Across all message types, Marrowby has about 194
million messages a day; at roughly 80 bytes per remembered ID, counting the overhead of the lookup table:

```
194,000,000 × 80 bytes ≈ 15.5 GB
```

The sequence-number design is about 1,400 times smaller, because it relies on the fact that the numbers
only go up. To keep each camera's state in one place, the gateway assigns each camera to one pod by a hash
of its ID, rather than letting any pod receive any camera's messages, and it saves the state every few
seconds to a Kafka topic so that a restarted pod can reload it.

**Gen-A has no sequence numbers, so the gateway uses a weaker check.** A QoS 1 resend is a byte-for-byte
copy of the original. So for each Gen-A camera, the gateway keeps a short list of hashes of its most
recent 1,024 messages, and drops a message whose bytes exactly match one on the list. That costs about 11
MB for 1,400 cameras. It has one known flaw: Gen-A timestamps have one-second resolution, so two genuinely
different vehicles of the same class, in the same lane, at the same speed, in the same second, would look
identical. That is rare enough to accept, and documenting it is part of the answer.

**At each consumer, as the guarantee.** The gateway cannot catch duplicates that are created after it — a
consumer that reprocesses after a crash, for example. So every consumer that must not double-count has to
be idempotent itself:

- **Enforcement** stores each violation's key (`camera_id`, `boot_id`, `seq`) in the fines database with a
  uniqueness constraint, in the same transaction that creates the fine. A second attempt to create a fine
  for the same violation fails the constraint and is recorded as a duplicate. Fining someone twice is now
  impossible, not just unlikely.
- **Analytics** loads each night's data with a merge on the message key, so a message that arrived twice is
  stored once.
- **Signal Timing** keeps the latest `seq` per camera and ignores anything at or below it. A duplicate would
  only inflate one second's count slightly, but the check costs nothing.

### 22.4 Ordering

Retries can also deliver messages out of order: message 5 is resent after message 6 has already arrived.
Three things keep this under control:

- The gateway writes with the camera ID as the Kafka *key*, so every message from one camera goes to the same
  partition, and Kafka keeps a partition in order.
- The Kafka producer's **idempotence** setting, which has been on by default since Kafka 3.0, stops the
  producer's own retries from creating duplicates or reordering messages within a partition.
- Consumers that care about order use `event_time` and `seq`, not arrival order, because backfill (Part 15)
  is deliberately delivered on a different topic, at a different time, from live data.

## Part 23 — Alerting on loss before a consumer notices

> *How would you alert on message loss before a consumer team reports missing data?*

At Marrowby, the loss in Part 17 was found by a monthly legal comparison. That means it could have run for
up to a month. The goal is to find it within an hour. Loss is an absence, so you cannot alert on it as an
error; you have to alert on *counts that do not match what they should be*. Here are the alerts, each with
the leak it would have caught.

**1. Sequence-gap rate, by group.** For Gen-B and Gen-C, the fraction of sequence numbers that never arrived,
over 15 minutes. Alerting per camera would be noisy — at 4,200 cameras, a few always have a bad link — so the
alert is on *groups*: by network link, by cellular carrier, by firmware version, by gateway pod. Alert when
any group of at least 20 cameras has a gap rate above 0.1%. A whole carrier losing messages, or a whole
firmware version, is then visible within 15 minutes.

**2. Hop reconciliation, every hour.** For each topic, compare the counts at each hop for the hour that ended
10 minutes ago (the delay lets slow messages arrive). They must match to within 0.01%. *Would have caught*
Leak 2 within an hour of the first 4K violation: the broker's count and Kafka's count for violations would
have diverged immediately.

**3. Read versus finished, at each consumer.** The same comparison inside each consumer: messages read and
messages whose processing finished. *Would have caught* Leak 3 at the first out-of-memory kill.

**4. Canary messages, end to end.** A **canary** is a synthetic message sent on purpose so that you can check
it arrives. Marrowby keeps two real test cameras at its maintenance depot — one Gen-A on LTE and one Gen-C on
fiber — and each sends a canary message every 10 seconds through the whole path. Every consumer has a small
check that records the last canary it finished processing. Alert if any consumer's last canary is more than
2 minutes old. Canaries catch total failures quickly, including on the Gen-A path, where there are no
sequence numbers. The Gen-A test camera also photographs a test vehicle every 10 minutes, producing a
canary *violation* of full size. At Leak 1's 3% loss rate, about 4 of its 144 daily canary violations would
never have arrived:

```
144 canary violations per day × 0.03 ≈ 4 missing per day
```

*Would have caught* Leak 1 within a day.

**5. Time until data loss.** For each consumer and topic:

```
time until data loss = retention period − age of the oldest unread message
```

With a 7-day retention, this starts at 168 hours. Marrowby alerts at 96 hours (a ticket for the owning team)
and at 48 hours (a page to whoever is on call). This alert is what makes the holiday-weekend outage in Part
20.3 impossible to miss: the page fires 4 days and 2 hours before anything is deleted.

**6. Dead-letter and quarantine queues.** Alert when anything arrives in a DLQ, and when the oldest message in
one is more than 24 hours old. Track quarantine rate by reason and firmware version.

**7. Rejection rate during staged rollouts.** During each stage of a firmware rollout, compare the cameras
on the new firmware with the rest. If their rejection rate, sequence-gap rate or size distribution differs
significantly, the rollout stops automatically. *Would have caught* Leak 2 on the day it started, and stopped
the rollout at its first stage that included enforcement cameras.

**8. Silent cameras.** Any camera with no heartbeat for 2 minutes. A silent camera produces no errors and no
gaps — its sequence numbers simply stop — so only this alert sees it.

| Leak | First alert that would have fired | How soon |
| --- | --- | --- |
| 1. Gen-A QoS 0 | canaries from the Gen-A test camera | within a day |
| 2. Oversized messages dropped in the gateway | rollout comparison, and hop reconciliation | within an hour |
| 3. Offsets committed before processing | read versus finished | at the first crash |

## Part 24 — What Marrowby changed, in order

This is the full answer to "what would you check first, and what would you do", in the order Marrowby did
it:

1. **Count at every hop** (week 1). Sequence numbers for Gen-B and Gen-C, the legal capture counter for Gen-A
   violations, per-hop counts everywhere. This found the three leaks and ruled out retention, replication and
   broker queues.
2. **Fix the gateway's hand-over** (days). Manual acknowledgment, `PUBACK` only after Kafka confirms, and
   quarantine — including the object-storage quarantine for oversized messages — instead of
   catch-and-log. This closed Leak 2 immediately, before the claim check existed.
3. **Fix Enforcement's offset commits** (days). Commit only up to the first unfinished message. This closed
   Leak 3.
4. **Switch Gen-A to QoS 1** (two days of scripted configuration). This closed Leak 1 and, as expected,
   started producing duplicates.
5. **Make every consumer idempotent, and filter duplicates at the gateway** (weeks). Uniqueness constraint
   on violation keys, merge on load for Analytics, sequence-based filtering at the gateway.
6. **Retention from 72 hours to 7 days,** with `auto.offset.reset = earliest` for Enforcement and Analytics,
   and the time-until-loss alert (a day). This protects against a cause that was not happening yet.
7. **A dead-letter topic for Enforcement,** with an owner, an alert, a redrive tool and 30-day retention, for
   permanent failures only.
8. **Reject the TTL.** Signal Timing filters stale data itself, and the backfill topic keeps nearly all old
   data away from it in the first place.
9. **The claim check from Part B,** over the following two months, which also removed the out-of-memory
   problem behind Leak 3 and the size problem behind Leak 2 for good.

The month after these changes, the reconciliation for violations read:

```
captured:   900 × 40 × 30 = 1,080,000
processed:                  1,079,995
missing:                            5
```

The five missing violations were overwritten in the buffer of a single Gen-A camera that was without a link
for 13 hours after a power cut damaged its cellular modem — three hours longer than the buffer lasts (Part
15.2). The gateway's buffer-overwrite measurement recorded exactly which hours were missing, so Enforcement
knew precisely what it had not received, rather than suspecting that something might be missing. That is
what a solved loss problem looks like: not zero, but fully explained.

---

## Part 25 — How the three parts depend on each other

The question presents three separate situations, but the answers are connected, and pointing out the
connections is a sign that you have understood the system rather than three exercises.

- **The format standard is what makes loss measurable.** Part 19 located all three leaks by counting, and
  for Gen-B and Gen-C the count came from sequence numbers that exist only because Part 5 put them in the
  envelope. For Gen-A, which has none, detection loss could not be measured at all until after it was fixed.
- **The claim check fixed two of the three leaks' underlying causes.** Leak 2 was a size problem. Leak 3
  was made much worse by out-of-memory kills caused by 1.4 MB messages. Moving images out of the messages
  removed both.
- **Small messages make long retention cheap.** The 7-day retention in Part 20.3 costs about 1.9 GB for
  violations instead of about 1.06 TB, because Part B moved the images out and Part A shrank detections.
- **The gateway's quarantine is a dead-letter queue.** Part 7's rules for invalid messages — never drop,
  never block, keep enough to replay — are the same rules Part 20.2 gives for DLQs.
- **`is_backfill` removed the reason for the TTL.** Signal Timing asked for a TTL because old data reached
  it. The backfill flag and topic from Parts 5 and 15 keep old data away from it, which makes the TTL
  unnecessary as well as harmful.
- **Staged rollouts need format monitoring.** The rollout policy from Part 1 protected Marrowby against
  cameras that crash, but not against cameras that send data the platform cannot accept. Part 8's
  rejection-by-firmware metric is what turns a staged rollout into a real safety check.

The order of the three situations in the question is therefore also a reasonable order of work: the standard
makes large payloads expressible (`BlobRef`) and loss measurable (`seq`), and the large-payload design removes
two of the causes of loss.

## Part 26 — When not to build all of this

Everything in this document is sized for 4,200 cameras of three generations, five consumers, and evidence
that must stand up in court. Smaller or simpler situations need less, and saying where you would stop is part
of a good answer.

**A town with 60 cameras, all the same model, all on fiber, one consumer.** Skip Kafka, the MQTT tier, the
schema registry and the gateway translation. Cameras send HTTPS requests to one service that writes to a
database table and stores images in object storage. Keep three things even here, because they cost almost
nothing to include now and are impossible to add later: **a version field, a per-camera sequence number,
and an idempotency key** on every message.

**Every camera can be updated overnight.** Then version management drops in priority. You still need
compatibility rules, but the coexistence window is a day, not six years, and the gateway does not need to
translate old formats for long.

**No large payloads.** If the cameras send only event records, Section B disappears. Do not build a claim-check
path for data that fits in a message.

**One consumer that processes synchronously.** If the only consumer handles each message as it arrives and
never falls behind, retention barely matters. Measure lag anyway, because "never falls behind" tends to stop
being true on a holiday weekend.

The test, as in the other documents in this repository: **if you cannot point at the property of the workload
that a mechanism protects against, leave the mechanism out.**

## Part 27 — Anti-patterns that show up in design reviews

1. **"Let's do all four."** In every list in this question, at least one option does not fit. Choosing all
   of them shows that you could not tell them apart.
2. **Raising the size limit.** It moves the failure to the next hop (Leak 2), does nothing about head-of-line
   blocking, and lasts until the next camera generation.
3. **Base64 images inside JSON.** A third more bytes, in a log that keeps three copies of everything, for a
   consumer that could have fetched the original.
4. **Acknowledging before the next hop has the message.** The common cause behind Leaks 1, 2 and 3.
5. **Catch, log, continue.** A logged failure that is acknowledged as a success is a loss with a record of the
   loss.
6. **A TTL on a shared path to satisfy one consumer's freshness need.** It deletes everyone else's data.
   Put the freshness rule in the consumer that has it.
7. **A dead-letter queue with no owner, no alert, and a short retention.** It delays the loss without
   preventing it.
8. **Retries without idempotency.** Every retry that succeeds twice produces a duplicate; without
   idempotent consumers, that becomes a second fine.
9. **Local time and IP addresses in messages.** Local time repeats once a year; IP addresses change. Use UTC
   and a permanent asset ID.
10. **Defaulting a missing required field.** It turns "unknown" into a false statement in every message, for
    years.
11. **Treating "no errors" as "no loss".** Loss produces absences, not errors. Only counts reveal it.
12. **Changing settings before measuring.** Retention was the most popular suggestion at Marrowby and
    targeted a cause that was not happening.

## Part 28 — How to answer this in the assessment

The work-simulation format usually gives you a few minutes per situation, and sometimes asks you to rank
options rather than discuss them. Either way, the shape of a strong answer is the same: an order, a reason
tied to the situation, a cost for each choice, and an explicit rejection.

**Situation 1 — format work.** Rank: standard, then version management, then error handling, then
monitoring. Say why in one sentence: *devices in the field cannot be changed cheaply, so everything that has
to be inside the message — the version field, the sequence number, the timestamps, the reference to large
payloads — ships first, as part of the standard.* Add the one exception: start basic counting on day one for
a baseline. Name the cost: a gateway that must understand every format still in the field.

**Situation 2 — large messages.** Rank: separate metadata from payload first, for evidence and clips;
streaming for live video only; off-peak for bulk data that is not urgent, on devices that can hold it;
chunking last, only when the broker is the device's only channel. Say why: *not every large message is
urgent; send the urgent facts now in a small message, and the bytes through a path built for large
objects.* Name the costs: object storage, a two-step flow, and an outbox and reconciliation because the two
steps can fail separately.

**Situation 3 — lost messages.** First, say that you would locate the loss by counting at every hop before
changing any setting. Then rank: retries, with acknowledgments and idempotent consumers, first, because they
fix transient loss at a hop and their cost (duplicates) is manageable; retention second, sized to the longest
plausible unnoticed outage, because it protects against a specific, common cause; dead-letter queues third,
because they make poison messages visible but do not deliver them; TTL last, because it does not stop loss
and can cause it. Mention the custody rule — acknowledge only after the next hop has the message — because
it is the fix for the most common causes, and none of the four options states it.

If the format allows discussion, mention the follow-ups before you are asked: the required-field case
(derive the value or mark it absent, never default it), the reconnect backlog (separate live and backfill
lanes, rate-limit the backfill), the duplicates after retries (idempotency keyed on the sequence number), and
alerting (per-hop reconciliation, canaries, time until data loss).

---

## What to take away

1. **In a work-simulation question, choosing is the skill.** Every option on every list is a real technique.
   The score comes from tying each choice to the situation, naming its cost, and rejecting the ones that do
   not fit.

2. **Field devices outlive schemas, so the format standard comes first.** Changing Gen-A's format would cost
   $308,000 and about six months of crew time, so in practice it never changes. Whatever a device must put
   inside its messages has to be in the first version of the standard.

3. **The standard carries the device-side parts of the other three work items.** A version field for version
   management, correct refusal behavior for error handling, and a per-camera sequence number for monitoring.
   Leaving the sequence number out does not postpone loss detection; it makes it impossible for the life of
   those devices.

4. **"Required" is a rule a consumer applies, not a property of the message.** When an old device cannot send
   a new field, derive it from something you already know, or mark it absent and let each consumer decide.
   Never invent a default.

5. **Invalid messages are set aside, never dropped and never allowed to block.** A quarantine with the
   original bytes and a reason turns a failure into data. That is how 38 cameras with dead clock batteries
   were found in minutes.

6. **Not every large message is urgent.** The urgent part of a 10 MB incident clip is about 300 bytes of
   facts. Send those immediately and the bytes through a path built for large objects. That is the
   claim-check pattern, and it fits most large data.

7. **Large messages harm small ones even when they are accepted.** On one ordered connection, a 10 MB clip on
   LTE blocks detections for 40 seconds, right after an incident, when the traffic lights need them most.
   Separate channels, not larger limits, fix this.

8. **Chunking is a good idea in the wrong layer.** Through a broker it multiplies loss and needs a stateful
   reassembler. Inside a resumable upload protocol, the same idea is how large objects are moved reliably.

9. **An off-peak window is a fixed amount of capacity.** It cannot make a slow link faster, and 40 cameras
   can need 96% of a link for the whole night. Divide before you promise.

10. **Find where messages disappear before changing anything.** At Marrowby, counting at every hop found three
    leaks at three different hops, and none of the four options on the whiteboard fixed the third. One
    popular option, retention, targeted a cause that was not happening.

11. **All four options can cause loss.** Unbounded retries block partitions until retention deletes data. A
    dead-letter queue with a short retention deletes what it was meant to keep. A short retention deletes
    unread data. A TTL deletes data by design. Knowing how each one fails is the difference between using it
    and adding it.

12. **Acknowledge only after the next hop has the message, and accept the duplicates.** That rule fixes the most
    common causes of loss. It produces at-least-once delivery, so every consumer that must not double-count
    has to be idempotent, keyed on the camera, boot and sequence number. A solved loss problem is not zero
    loss; it is loss that is fully counted and explained.
