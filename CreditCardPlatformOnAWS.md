# A Credit Card Transaction Platform on AWS — Designed for Stripe and Capital One Scale

**What this document is for.** You have been asked to design the system that moves card payments for
a company the size of Stripe or Capital One: billions of authorizations a year, trillions of dollars of
volume, several continents, regulators in each of them, and a requirement that the platform keeps
approving purchases while an entire AWS Region is down. This document designs that system on AWS,
component by component. For every technology it chooses, it explains what the technology is, which of
its features matter for card payments, what it costs you, and what the alternatives were. Where AWS
has no sensible option — the private circuits to Visa and Mastercard, a 3-D Secure server, a credit
bureau — it says so and picks something else.

**What "Stripe and Capital One scale" means here.** Stripe and Capital One sit on opposite sides of a
card payment. Stripe is on the **acquiring** side: it lets merchants accept cards (Stripe reported
$1.9 trillion of total payment volume for 2025). Capital One is on the **issuing** side: it gives
cardholders cards and a credit line, and decides whether each purchase is approved. A card payment
crosses both sides, and the hardest engineering problems are different on each side. So the running
company in this document, **Corvane**, does both:

- **Corvane Payments** — the acquiring business. 2.8 million merchants accept cards through it.
- **Corvane Card** — the issuing business. 64 million cardholder accounts carry 96 million cards.

Corvane is fictional. Its numbers are chosen to sit in the same order of magnitude as the largest real
players, and every figure in this document is derived from a handful of starting assumptions in
Part 1, so you can change an assumption and re-derive.

**Versions and facts in scope** (as of November 2026). Several AWS services that an older design would
have used are retired or closed to new customers, and the design avoids them deliberately:

| Service | Status | What this design uses instead |
|---|---|---|
| Amazon QLDB (ledger database) | End of support 31 July 2025 | Aurora PostgreSQL with a hash chain and S3 Object Lock (Part 12) |
| Amazon Fraud Detector | Closed to new customers 7 November 2025 | SageMaker AI models plus an in-house rules engine (Part 16) |
| AWS App Mesh | End of support 30 September 2026 | VPC Lattice between accounts, mutual TLS inside clusters (Part 15) |
| Amazon Pinpoint | End of support 30 October 2026 | AWS End User Messaging for SMS and push, Amazon SES for email (Part 22) |
| AWS Systems Manager Incident Manager | Closed to new customers 7 November 2025 | PagerDuty, a non-AWS tool (Part 31) |
| Amazon Connect Voice ID | End of support announced May 2025 | Push-notification and one-time-code verification (Part 22) |

And several capabilities that make this design possible are recent: DynamoDB global tables with
**multi-Region strong consistency** (generally available 30 June 2025), **Aurora DSQL** (generally
available May 2025), MSK **Express brokers** (November 2024), ARC **Region switch** (August 2025),
MemoryDB **Multi-Region** (December 2024), and multi-Region key replication in **AWS Payment
Cryptography**. Prices quoted are rounded list prices in `us-east-1` and exist to make arithmetic
readable; check the current price before you reuse a dollar figure. Latencies between Regions are
approximate; measure your own.

**Companion documents in this repository.** [`Payments/`](Payments/README.md) goes deep on the
acquiring side's correctness problems (idempotency, the timeout problem, the ledger). The
[`TransactionPipeline/`](TransactionPipeline/README.md) collection covers an issuer's analytical data
pipeline. [`FraudDetection/`](FraudDetection/00-what-fraud-detection-actually-is.md) covers fraud modelling.
[`DatabaseSystemsComparison.md`](DatabaseSystemsComparison.md) and
[`MessagingSystemsComparison.md`](MessagingSystemsComparison.md) compare the storage and messaging
systems this design picks from, and [`AWSLoadBalancingAutoscaling/`](AWSLoadBalancingAutoscaling/README.md)
covers the load-balancing layer in more detail. This document is the one that puts all of it together
on AWS, at the largest scale, across Regions.

---

## How to read this document

The document moves from the outside in, and then from the happy path to the failures.

1. **Parts 0–2** explain what a card payment system actually does, set out Corvane's numbers, and turn
   them into requirements. Read these first even if you know payments: every later decision is
   justified by a number from Part 1.
2. **Parts 3–8** lay out the architecture: the overall shape, the Regions, the cells, the AWS account
   and network foundation, the edge, and the compute layer.
3. **Parts 9–16** follow money through the real-time path: an acquiring authorization, an issuing
   authorization, the store that holds money-critical state, the ledger, the event backbone, the card
   vault, keys, and fraud.
4. **Parts 17–23** cover everything that happens after the purchase: clearing and settlement,
   reconciliation, the issuing and acquiring back offices, disputes, customer channels, and the data
   platform.
5. **Parts 24–30** cover operating it: identity, security and compliance, resilience, failure
   walkthroughs, observability, delivery, and cost.
6. **Parts 31–34** step back: what is not AWS and why, what was deliberately left out, how to build it
   in phases, and the questions a reviewer will ask.
7. **Appendix A** is the catalogue the request asked for: every AWS service in the design, what it is
   used for, the features that mattered, and its trade-offs. **Appendix B** has starting
   configurations, and **Appendix C** is a glossary.

Every new term is defined the first time it appears. If you meet one you do not know, the glossary in
Appendix C has it too.

---

## Index

- [Part 0 — What a credit card transaction system actually does](#part-0--what-a-credit-card-transaction-system-actually-does)
- [Part 1 — The running system: Corvane and its numbers](#part-1--the-running-system-corvane-and-its-numbers)
- [Part 2 — Requirements, service tiers, and what "available" has to mean](#part-2--requirements-service-tiers-and-what-available-has-to-mean)
- [Part 3 — The architecture on one page](#part-3--the-architecture-on-one-page)
- [Part 4 — Regions: where Corvane runs and why the speed of light decides it](#part-4--regions-where-corvane-runs-and-why-the-speed-of-light-decides-it)
- [Part 5 — Cells: limiting the damage your own changes can do](#part-5--cells-limiting-the-damage-your-own-changes-can-do)
- [Part 6 — The AWS foundation: accounts, networks, and the private links to the card networks](#part-6--the-aws-foundation-accounts-networks-and-the-private-links-to-the-card-networks)
- [Part 7 — The edge: how a request reaches Corvane](#part-7--the-edge-how-a-request-reaches-corvane)
- [Part 8 — Compute: where the code runs](#part-8--compute-where-the-code-runs)
- [Part 9 — The acquiring authorization path, step by step](#part-9--the-acquiring-authorization-path-step-by-step)
- [Part 10 — The issuing authorization path, step by step](#part-10--the-issuing-authorization-path-step-by-step)
- [Part 11 — Choosing the store for money-critical state](#part-11--choosing-the-store-for-money-critical-state)
- [Part 12 — The ledger: double-entry bookkeeping on Aurora PostgreSQL](#part-12--the-ledger-double-entry-bookkeeping-on-aurora-postgresql)
- [Part 13 — The event backbone: MSK, the outbox, and everything that listens](#part-13--the-event-backbone-msk-the-outbox-and-everything-that-listens)
- [Part 14 — The card vault and the PCI boundary](#part-14--the-card-vault-and-the-pci-boundary)
- [Part 15 — Cryptography and keys: KMS, CloudHSM, and Payment Cryptography](#part-15--cryptography-and-keys-kms-cloudhsm-and-payment-cryptography)
- [Part 16 — Fraud and risk decisions inside the latency budget](#part-16--fraud-and-risk-decisions-inside-the-latency-budget)
- [Part 17 — Clearing, settlement, and funding: the batch half of card payments](#part-17--clearing-settlement-and-funding-the-batch-half-of-card-payments)
- [Part 18 — Reconciliation: proving the money is where the ledger says](#part-18--reconciliation-proving-the-money-is-where-the-ledger-says)
- [Part 19 — The issuing back office: statements, interest, payments, rewards, and credit decisions](#part-19--the-issuing-back-office-statements-interest-payments-rewards-and-credit-decisions)
- [Part 20 — The acquiring back office: onboarding, webhooks, reporting, and search](#part-20--the-acquiring-back-office-onboarding-webhooks-reporting-and-search)
- [Part 21 — Disputes and chargebacks on both sides](#part-21--disputes-and-chargebacks-on-both-sides)
- [Part 22 — Cardholder and merchant channels: apps, notifications, and the contact centre](#part-22--cardholder-and-merchant-channels-apps-notifications-and-the-contact-centre)
- [Part 23 — The data platform: lake, warehouse, search, and machine learning](#part-23--the-data-platform-lake-warehouse-search-and-machine-learning)
- [Part 24 — Identity and access for customers, merchants, and employees](#part-24--identity-and-access-for-customers-merchants-and-employees)
- [Part 25 — Security operations and compliance mapped to AWS services](#part-25--security-operations-and-compliance-mapped-to-aws-services)
- [Part 26 — Resilience engineering: failure domains, static stability, and failover](#part-26--resilience-engineering-failure-domains-static-stability-and-failover)
- [Part 27 — Failure walkthroughs: what happens when things go wrong](#part-27--failure-walkthroughs-what-happens-when-things-go-wrong)
- [Part 28 — Observability: measuring money, not just servers](#part-28--observability-measuring-money-not-just-servers)
- [Part 29 — Delivering change safely: pipelines, waves, and kill switches](#part-29--delivering-change-safely-pipelines-waves-and-kill-switches)
- [Part 30 — Capacity and cost, derived](#part-30--capacity-and-cost-derived)
- [Part 31 — The parts that are not AWS, and why](#part-31--the-parts-that-are-not-aws-and-why)
- [Part 32 — Services deliberately not used](#part-32--services-deliberately-not-used)
- [Part 33 — How to build it in phases, and what breaks at ten times the volume](#part-33--how-to-build-it-in-phases-and-what-breaks-at-ten-times-the-volume)
- [Part 34 — Questions a principal engineer should be able to answer](#part-34--questions-a-principal-engineer-should-be-able-to-answer)
- [Appendix A — Every AWS service in the design: use cases, features, and trade-offs](#appendix-a--every-aws-service-in-the-design-use-cases-features-and-trade-offs)
- [Appendix B — Golden starting configurations](#appendix-b--golden-starting-configurations)
- [Appendix C — Glossary](#appendix-c--glossary)
- [What to take away](#what-to-take-away)

---

## Part 0 — What a credit card transaction system actually does

Before any AWS service appears, you need a precise picture of what happens when someone pays with a
card, because almost every hard design problem later in this document comes from one fact about that
picture: **the parties involved do not share a database, and the money moves days after the decision
to approve the purchase.**

### The five parties in a card payment

Follow one purchase. Priya Raman buys a rain jacket for **$129.00** from an online shop called
**Lindqvist Outdoor**, paying with a Corvane Card credit card. Five kinds of party take part:

- **The cardholder** (Priya) owns the card and owes the money eventually.
- **The merchant** (Lindqvist Outdoor) sells the jacket and wants to be paid.
- **The acquirer** is the financial institution that signs up merchants to accept cards and is
  responsible to the card network for them. A **payment service provider (PSP)** such as Stripe sits in
  front of, or acts as, the acquirer and gives the merchant an API. In this example the merchant uses
  **Corvane Payments**.
- **The card network** (also called the **scheme**) — Visa, Mastercard, American Express, Discover, or
  domestic networks such as RuPay in India — runs the switching system that carries messages between
  acquirers and issuers, sets the rules, and calculates who owes whom each day.
- **The issuer** is the bank that gave the cardholder the card and the credit line, and decides
  whether to approve each purchase. Here that is **Corvane Card**. Capital One is an issuer; since it
  acquired Discover in 2025 it also owns a network, which Part 33 discusses.

The name "four-party model" counts cardholder, merchant, acquirer and issuer; the network is the switch
between the two banks.

```mermaid
flowchart LR
    CH["Cardholder<br/>Priya Raman"] -->|"taps or types card"| M["Merchant<br/>Lindqvist Outdoor"]
    M -->|"payment API call"| ACQ["Acquirer / PSP<br/>Corvane Payments"]
    ACQ -->|"ISO 8583 authorization request"| NET["Card network<br/>Visa, Mastercard, RuPay"]
    NET -->|"routes by card number prefix"| ISS["Issuer<br/>Corvane Card"]
    ISS -->|"approve or decline"| NET
    NET --> ACQ
    ACQ --> M
    ISS -. "monthly statement, payment due" .-> CH
```

In this example both the acquirer and the issuer are Corvane. A transaction where one company is both
is called **on-us**. Even then, Corvane sends it through the network like any other purchase, so the
two halves of Corvane are designed exactly as if they were separate companies. (Part 33 discusses the
optimisation of short-circuiting on-us payments and why Corvane does not do it yet.)

### The four stages: authorization, clearing, settlement, funding

A card payment happens in four stages, and only the first one is in real time.

1. **Authorization** (seconds). The merchant asks, through the acquirer and the network, whether the
   issuer will approve $129.00. The issuer checks the card, the available credit and the fraud risk, and
   answers within a fraction of a second. If it approves, it places a **hold** on Priya's available
   credit. No money has moved. The approval is a promise, not a payment.
2. **Clearing** (hours). Once the jacket ships, the merchant **captures** the payment, which tells the
   acquirer the final amount. The acquirer batches captured payments into **clearing files** and sends
   them to the network several times a day. The network forwards each record to the issuer, which now
   **posts** the purchase to Priya's account: the hold becomes a real balance.
3. **Settlement** (the next business day). The network adds up, for each bank, everything it owes and
   is owed, and moves the net amounts between the banks' settlement accounts, typically by central-bank
   wire. Corvane Card pays the network roughly $129.00 minus its fee; the network pays Corvane Payments.
4. **Funding** (one to two days). Corvane Payments pays Lindqvist Outdoor, minus its fee, by bank
   transfer. Separately, up to a month later, Priya receives a statement and pays Corvane Card.

```mermaid
sequenceDiagram
    autonumber
    participant P as Priya
    participant L as Lindqvist Outdoor
    participant A as Corvane Payments
    participant N as Card network
    participant I as Corvane Card
    Note over P,I: Day 0, 14:02 — authorization, about 0.4 seconds end to end
    P->>L: Pays 129.00 with card
    L->>A: Create and confirm payment
    A->>N: Authorization request
    N->>I: Authorization request
    I-->>N: Approved, hold placed on 129.00
    N-->>A: Approved
    A-->>L: Payment authorized
    Note over L,I: Day 0, 18:30 — capture and clearing
    L->>A: Capture 129.00 after shipping
    A->>N: Clearing file with the capture record
    N->>I: Clearing file, hold becomes a posted balance
    Note over A,I: Day 1 — settlement between banks
    I->>N: Net settlement payment
    N->>A: Net settlement payment
    Note over L,A: Day 2 — funding
    A->>L: Payout 124.96 after fees
    Note over P,I: Day 18 — statement, Day 43 — payment due
```

### Where the $129.00 goes

Every party takes a fee, and the fees are why the system exists commercially. The figures below are
illustrative but realistic for a US consumer credit card bought online:

- **Interchange** is the fee the issuer earns, set by the network, paid by the acquirer side. Assume
  1.80% plus $0.10: 0.018 × 129.00 = $2.32, plus $0.10, is **$2.42**.
- **Network fees** are what the network charges both banks. Assume 0.14% on the acquiring side:
  0.0014 × 129.00 = **$0.18**.
- **The PSP's price to the merchant** is a single blended rate. Assume 2.9% plus $0.30:
  0.029 × 129.00 = $3.74, plus $0.30, is **$4.04**.

So Lindqvist Outdoor receives 129.00 − 4.04 = **$124.96**. Corvane Payments keeps
4.04 − 2.42 − 0.18 = **$1.44**, about 1.1% of the ticket. Corvane Card earns the $2.42 interchange,
plus interest if Priya carries a balance.

Notice the scale of these amounts against the cost of the infrastructure. Part 30 derives that the
whole platform costs well under a tenth of a cent per authorization. That single comparison drives a
theme of the whole design: **at this scale the infrastructure bill is not the binding constraint;
availability and correctness are.** Spending 50% more on capacity to survive a Region outage is cheap
compared to one hour of declined purchases.

### What is real time and what is batch

The system has two halves with very different needs.

| | Real-time half | Batch half |
|---|---|---|
| What it does | Authorization, card controls, fraud scoring, 3-D Secure | Capture, clearing, settlement, payouts, statements, disputes, reconciliation |
| Latency need | Tens of milliseconds inside Corvane | Hours, but with hard deadlines (network cut-off times) |
| Failure cost | A declined purchase, immediately visible | A late or wrong file, discovered hours or days later |
| Correctness risk | Approving twice, approving over the limit | Losing a record, posting twice, paying a merchant twice |
| Typical AWS shape | Always-on services on EKS, DynamoDB, in-memory features | S3 file arrivals, Step Functions, EMR or AWS Batch, Aurora |

A common mistake in early designs is to treat the batch half as an afterthought. In practice the batch
half is where most of the money-losing bugs live, because its mistakes are silent: a missed clearing
record does not raise an error, it just never gets paid. Parts 17 and 18 spend as much space on the
batch half as Parts 9 and 10 spend on the real-time half.

### Why the parties' separate databases shape everything

Corvane Payments, the network and Corvane Card each keep their own records. There is no shared
transaction coordinator, and there never will be. Three consequences follow, and you will meet them
repeatedly:

1. **Ambiguity is a normal state, not an error.** If Corvane Payments sends an authorization and the
   network connection drops before the answer arrives, Corvane Payments does not know whether the issuer
   approved. It must record that the payment is in an *unknown* state and resolve it later, by sending a
   reversal or by asking. (Part 9 designs this.)
2. **The external record is the final truth.** Corvane can be internally consistent and still wrong:
   if a bug drops one capture from a clearing file, every internal table agrees with every other one,
   and the merchant is still never paid. Only comparing against the network's and the bank's records
   reveals it. (Part 18 designs this.)
3. **Balances are calculations over a history.** Because records arrive late, out of order and
   sometimes twice, the only safe representation of money is an append-only record of every movement,
   with balances computed from it. (Part 12 designs this.)

---

## Part 1 — The running system: Corvane and its numbers

Every capacity, latency, cost and failure figure in this document is derived from the assumptions in
this part. They are stated once here, with their arithmetic, and reused everywhere else.

### Corvane Payments (the acquiring side)

**Starting assumptions:** 2.8 million active merchants; **108 million authorization requests per day**
on average; 86% of requests approved; an average approved ticket of $54; 95% of approvals captured.

Derivations:

- Requests per second on average: 108,000,000 ÷ 86,400 seconds per day = **1,250 per second**.
- Requests per year: 108,000,000 × 365 = **39.42 billion**.
- Approved per year: 39.42 billion × 0.86 = **33.90 billion**.
- Volume: 33.90 billion × $54 = **$1.83 trillion** a year. This is the acquiring business's total
  payment volume, in the same range as Stripe's.
- Captured per year: 33.90 billion × 0.95 = **32.21 billion**, which is 32.21 billion ÷ 365 =
  **88.2 million captures per day**. Each one becomes a record in a clearing file.
- Refunds at 2.5% of captures: 32.21 billion × 0.025 = **805 million a year**.
- Disputes at 0.07% of captures: 32.21 billion × 0.0007 = **22.5 million a year**, about
  **61,800 a day**.

The approval rate is well below 100% because the requests include declines for insufficient funds,
suspected fraud, expired cards, and merchant retries of earlier declines.

### Corvane Card (the issuing side)

**Starting assumptions:** 64 million open accounts carrying 96 million cards (1.5 cards per account,
because of authorized users and replacement cards); **43.2 million authorization requests per day**
arriving from the networks; 93% approved; an average approved ticket of $47; 97% of approvals later
cleared and posted.

Derivations:

- Requests per second on average: 43,200,000 ÷ 86,400 = **500 per second**.
- Requests per year: 43,200,000 × 365 = **15.77 billion**.
- Approved per year: 15.77 billion × 0.93 = **14.66 billion**.
- Purchase volume: 14.66 billion × $47 = **$689 billion** a year, in the same range as Capital One's
  card purchase volume.
- Posted per year: 14.66 billion × 0.97 = **14.22 billion**, about **39.0 million postings a day**.
  The other 3% of approvals expire unused or are reversed (a hotel pre-authorization that is released,
  for example).
- Disputes at 0.09% of postings: 14.22 billion × 0.0009 = **12.8 million a year**.

The issuer's approval rate is higher than the acquirer's because an issuer sees only requests that
reached it; many of the acquirer's declines happen before the request leaves the acquirer (invalid
card numbers, merchant-level fraud blocks).

### Peaks: why the design point is twelve times the average

Averages do not size systems; peaks do. Two multipliers produce Corvane's peak:

- **Black Friday's volume is 2.4 times an average day.** This is the busiest day of the year in the
  US and Europe.
- **The busiest minute of Black Friday runs at 2.5 times that day's average rate.** Demand is not
  flat across the day; it peaks when the largest promotions open.

Multiplying: 2.4 × 2.5 = **6.0 times the annual average rate** at the busiest minute. That gives:

- Acquiring peak: 1,250 × 6 = **7,500 authorizations per second**.
- Issuing peak: 500 × 6 = **3,000 per second**.
- Combined: **10,500 per second**.

A peak-to-average ratio of 6 is low compared with a small payment company, where one merchant's flash
sale can be hundreds of times the average (the `Payments/` collection's Northwind Pay has a ratio of
237). At Corvane's size, millions of merchants' traffic averages out. The exception is a single very
large merchant, which Part 5 handles separately.

Corvane then sets a **design point** of twice today's peak. Payment volume at this scale grows around
40% a year, and two years of that growth is 1.4 × 1.4 = 1.96, roughly 2. You do not want to re-architect
every year, so you build for two years ahead. The design point is therefore 6 × 2 = **12 times the
annual average** — 21,000 authorizations per second for the whole platform.

### Where the traffic is

Corvane operates in three **geographies** — groups of AWS Regions that share a legal jurisdiction and
data-residency rules:

| Geography | Acquiring share | Issuing share | Why it is a separate geography |
|---|---|---|---|
| United States | 62% | 100% | Largest market; Corvane Card issues only in the US |
| European Union | 28% | — | GDPR and payment regulation keep EU cardholder data processed under EU rules; DORA governs operational resilience |
| India | 10% | — | The Reserve Bank of India requires payment system data to be stored only in India |

Applying the shares to the peaks:

| Geography | Acquiring average | Acquiring peak (×6) | Issuing peak | Combined peak | Design point (×2) |
|---|---|---|---|---|---|
| United States | 775/s | 4,650/s | 3,000/s | 7,650/s | **15,300/s** |
| European Union | 350/s | 2,100/s | — | 2,100/s | **4,200/s** |
| India | 125/s | 750/s | — | 750/s | **1,500/s** |
| Total | 1,250/s | 7,500/s | 3,000/s | 10,500/s | **21,000/s** |

(Applying the same 6× peak to each geography separately is conservative, because the US and EU peaks
do not happen in the same minute. Being conservative here costs little.)

### The latency budgets

There are two different budgets, because the two businesses are measured differently.

**The acquiring budget.** A merchant's payment call takes, end to end, the time Corvane spends plus the
time the network and the issuer take. Corvane cannot control the issuer's part, which is typically
250 milliseconds at the median and can approach a second at the 99th percentile. Corvane's own
processing — everything except the round trip to the network — gets a budget of **150 milliseconds at
the 99th percentile**. (The 99th percentile, written p99, is the latency that 99% of requests beat.)

**The issuing budget.** When a network sends Corvane Card an authorization request, Corvane must answer
quickly. Networks wait a few seconds before they give up and answer on the issuer's behalf (called
**stand-in processing**, described in Part 10), but a slow issuer makes every checkout slow, so Corvane
sets its own budget at **100 milliseconds at p99**, from the moment the request enters Corvane's network
to the moment the answer leaves it.

Parts 9 and 10 break each budget into its components.

### The ledger's write rate

Every movement of money is recorded as **ledger entries** (Part 12 explains double-entry bookkeeping;
for now, an entry is one line that moves an amount into or out of one account, and entries come in
balanced groups).

- An acquiring payment produces about **8 entries** over its life: two when captured, two for Corvane's
  fee, two when the network settles, two when the merchant is paid out. 32.21 billion captures × 8 =
  **257.6 billion entries a year**, which is 257.6 billion ÷ 31,536,000 seconds = **8,170 per second**.
- An issuing purchase produces about **6 entries**: two to post the purchase, two for interchange income,
  two for rewards points. 14.22 billion postings × 6 = **85.3 billion a year**, or **2,706 per second**.
- Total: about **343 billion ledger entries a year**, **10,876 per second** on average. At roughly
  400 bytes per entry including indexes, that is 343 billion × 400 bytes ≈ **137 TB a year** of ledger.

No single relational database writer should take that load, and Part 5 uses this number to decide how
many pieces to split the platform into.

### The event stream

Every state change is also published as an event (Part 13). Counting roughly six events per acquiring
request, five per issuing request, and one per ledger entry:

- 1,250 × 6 + 500 × 5 + 10,876 = 7,500 + 2,500 + 10,876 ≈ **21,000 events per second** on average.
- At about 1.2 KB each: 21,000 × 1.2 KB ≈ **25 MB per second** on average, 150 MB/s at peak, and
  300 MB/s at the design point.
- Per day: 25 MB/s × 86,400 ≈ **2.2 TB of raw events**, which compresses to about 360 GB in columnar
  format (Part 23).

### The numbers on one card

| Quantity | Value | Where it is used |
|---|---|---|
| Authorizations, average | 1,750/s (1,250 acquiring + 500 issuing) | Everywhere |
| Authorizations, peak | 10,500/s | Capacity |
| Authorizations, design point | 21,000/s | Capacity, Part 30 |
| Authorizations per year | 55.19 billion | Error budget, cost per transaction |
| Acquiring volume | $1.83 trillion a year | Business context |
| Issuing purchase volume | $689 billion a year | Business context |
| Captures per day | 88.2 million | Clearing files, Part 17 |
| Issuing postings per day | 39.0 million | Clearing files, Part 17 |
| Ledger entries | 10,876/s average, 343 billion a year | Ledger sizing, Part 12 |
| Events | 21,000/s average, 25 MB/s | Event backbone, Part 13 |
| Acquiring p99 budget (Corvane's part) | 150 ms | Part 9 |
| Issuing p99 budget | 100 ms | Part 10 |
| Accounts / cards | 64 million / 96 million | Part 19 |
| Merchants | 2.8 million | Part 20 |
| Disputes | 22.5 million acquiring + 12.8 million issuing a year | Part 21 |

---

## Part 2 — Requirements, service tiers, and what "available" has to mean

### What the platform must do

The request asks for an enumeration of the use cases, so here they are, grouped by the business that
needs them. Each is designed in a later part.

**Corvane Payments (acquiring):**

1. Accept online card payments through an API and through browser and mobile SDKs, including 3-D
   Secure authentication where regulation requires it (Parts 9, 14, 16).
2. Accept in-person payments through card terminals, including chip, contactless and PIN (Part 15).
3. Store cards for later use, and keep stored cards current when banks reissue them (Part 14).
4. Authorize, capture (in full or in part), void, and refund; support incremental authorizations for
   hotels and car rental (Part 9).
5. Score every payment for fraud and let merchants write their own rules (Part 16).
6. Submit clearing files to the networks and reconcile settlement (Parts 17, 18).
7. Pay merchants out daily or instantly, in local currency, minus fees and reserves (Part 20).
8. Notify merchants of every event through signed webhooks (Part 20).
9. Handle disputes: notify the merchant, collect evidence, respond to the network on time (Part 21).
10. Onboard merchants with identity and business verification and sanctions screening (Part 20).
11. Give merchants a dashboard, search, and reports (Parts 20, 23).

**Corvane Card (issuing):**

1. Decide every authorization in real time: card status, controls, available credit, fraud (Part 10).
2. Verify card security: chip cryptograms, CVV codes, PINs (Part 15).
3. Respond to network tokenization requests when a card is added to a phone wallet (Part 14).
4. Post cleared transactions, maintain balances, and compute interest and fees (Parts 17, 19).
5. Produce monthly statements and accept payments by bank transfer and autopay (Part 19).
6. Accrue and redeem rewards (Part 19).
7. Approve applications and manage credit lines (Part 19).
8. Let cardholders lock cards, set spending controls, get instant notifications, and dispute
   purchases from an app (Parts 21, 22).
9. Run a contact centre for lost cards, disputes and collections (Part 22).
10. Report to regulators and keep auditable records for seven years or more (Parts 23, 25).

**Both:** keep a correct double-entry ledger, reconcile every day against external records, and meet
PCI DSS, banking and privacy regulation in every geography.

### Not everything needs the same availability

It is tempting to say "the whole platform must be 99.999% available". That is both unaffordable and
unnecessary. A merchant dashboard that is down for ten minutes is annoying; an authorization path that
is down for ten minutes declines roughly 1,750 × 600 = 1.05 million purchases. So Corvane assigns every
component to one of four **tiers**, and each tier has its own targets.

| Tier | What is in it | Availability target | RPO for money state | RTO | Deployment shape |
|---|---|---|---|---|---|
| **Tier 0** | Authorization (both sides), card controls lookup, vault detokenization, fraud scoring, payment cryptography, 3-D Secure | 99.999% | Zero | Under 1 minute, automatic | Active-active in every Region of the geography |
| **Tier 1** | Capture, refunds, ledger posting, clearing, settlement, payouts, dispute deadlines | 99.99% | Zero, by replay from the event log | 15 minutes | Active-active or fast failover; deadline-driven |
| **Tier 2** | Merchant dashboard and API reads, cardholder app, webhooks, statements, notifications | 99.95% | Seconds | 1 hour | Active-active where cheap, otherwise failover |
| **Tier 3** | Analytics, model training, internal reporting | 99.9% | Hours | 24 hours | Single Region with backups |

Two terms in that table need definitions:

- **RPO (recovery point objective)** is how much recent data you can afford to lose in a disaster,
  measured in time. An RPO of zero means no acknowledged write may ever be lost.
- **RTO (recovery time objective)** is how long the service can be unavailable before it is restored.

### What 99.999% actually allows

"Five nines" sounds like a slogan, so convert it into numbers you can design against.

- In time: a year has 525,600 minutes. 0.001% of that is 525,600 × 0.00001 = **5.3 minutes of
  unavailability a year**.
- In requests: Corvane handles 55.19 billion authorizations a year (39.42 billion acquiring plus
  15.77 billion issuing). 0.001% of that is **551,880 failed authorizations a year** — Corvane's
  **error budget**, the number of failures it can spend before missing the target.

Two conclusions follow directly.

First, **no process that involves a human can be part of Tier 0's recovery.** A person who is paged,
opens a laptop, reads a runbook and runs a failover command needs at least ten minutes. Ten minutes at
the average rate is 1,750 × 600 = 1.05 million failed authorizations, roughly twice the entire year's
error budget. Every Tier 0 recovery must therefore be automatic, and Part 26 shows how.

Second, **the error budget is measured across the whole platform, and partial failures count.** If one
cell of 56 (Part 5) is down for an hour, it fails about 1/56 of the traffic, which is
1,750 × 3,600 ÷ 56 ≈ 112,500 requests — about a fifth of the year's budget. Cells make failures smaller;
they do not make them free.

### The non-functional requirements, stated precisely

| Requirement | Target | Derived from |
|---|---|---|
| Authorization throughput | 21,000/s at the design point; survive the loss of one Region at that load | Part 1 |
| Acquiring latency (Corvane's part) | p99 under 150 ms | Part 1 |
| Issuing latency | p99 under 100 ms in normal operation; under 150 ms while a Region is lost | Part 1, Part 4 |
| Double approvals | Zero: the same payment must never be authorized twice | Correctness |
| Over-limit approvals | Zero in normal operation; bounded and measured during stand-in | Part 27 |
| Ledger | Every entry balanced, immutable, traceable to a source event | Part 12 |
| Reconciliation | Every external record matched or explained by 10:00 the next business day | Part 18 |
| Data residency | EU data processed and stored in the EU; India payment data stored only in India | Part 4 |
| PCI DSS scope | Card numbers visible to fewer than 10 of roughly 400 services | Part 14 |
| Audit retention | Ledger and decisions retained at least 7 years, tamper-evident | Parts 12, 23 |

### The design principles that come out of these requirements

Five principles recur throughout the document. Each is a consequence of the numbers above, not a
preference.

1. **Regions protect you from infrastructure failure; cells protect you from your own mistakes.** A
   Region outage is rare and affects everything in that Region. A bad deployment, a bad configuration,
   a corrupted record or one runaway merchant is far more common and should affect only a small slice
   of customers. You need both kinds of isolation, and they are different mechanisms (Parts 4 and 5).
2. **Every piece of money-critical state has exactly one strongly consistent home, and the synchronous
   path writes only that.** Strongly consistent writes across Regions cost tens of milliseconds, so the
   authorization path makes as few of them as possible — one on the issuing side, two on the acquiring
   side — and everything else is derived afterwards (Parts 9–11).
3. **The event log is the record of what happened; every other store is a view that can be rebuilt
   from it.** This is what makes a non-zero replication lag survivable for everything except the few
   items in principle 2 (Part 13).
4. **Recovery uses only capacity that is already running and actions that do not depend on a control
   plane.** A control plane is the part of a service that creates and configures resources; a data
   plane is the part that serves requests. Control planes are less available than data planes, so
   failover must not need one. This is called **static stability** (Part 26).
5. **Card numbers are replaced by tokens at the edge**, so that almost all of the platform never sees
   one and is out of PCI DSS scope (Part 14).

---

## Part 3 — The architecture on one page

This part shows the whole system at once, so that each later part has somewhere to fit. Do not try to
memorise the diagram; come back to it as each component is explained.

### The layers, from the outside in

A request passes through up to ten layers. Each layer has one job.

1. **The edge** accepts connections from merchants, browsers, phones and partners, terminates TLS,
   filters attacks, and sends each request to a healthy Region. (Route 53, Global Accelerator,
   CloudFront, AWS WAF, Shield Advanced, Application Load Balancer. Part 7.)
2. **The API gateway and cell router** authenticate the caller, apply rate limits, and send the request
   to the **cell** that owns that merchant or cardholder. A cell is a complete, independent copy of the
   application stack that serves a fixed subset of customers (Part 5).
3. **Tier 0 services inside the cell** do the authorization work: payment state, card state, controls,
   fraud scoring, routing to the network. (Amazon EKS on Graviton instances. Parts 8–10.)
4. **The money-state store** holds the few items that must be strongly consistent across Regions:
   idempotency records, payment state and available credit. (DynamoDB global tables with multi-Region
   strong consistency. Part 11.)
5. **The card data environment (CDE)** is a separate set of AWS accounts containing everything that can
   see a full card number: the vault, the network adapters, and the cryptographic services. (Nitro
   Enclaves, KMS, AWS Payment Cryptography. Parts 14–15.)
6. **The network gateways** hold the long-lived connections to Visa, Mastercard and the other networks,
   through private circuits from colocation facilities. (EC2, Network Load Balancer, AWS Direct
   Connect. Parts 6, 9, 10.)
7. **The event backbone** carries every state change as an event to everything that needs it. (Amazon
   MSK. Part 13.)
8. **The ledger and the batch half** turn events and files into ledger entries, clearing files,
   settlements, payouts and statements. (Aurora PostgreSQL, Step Functions, AWS Batch, EMR, AWS
   Transfer Family. Parts 12, 17–21.)
9. **The data platform** stores history for analytics, reporting, model training and regulators. (S3,
   S3 Tables, Glue, Lake Formation, Athena, Redshift, SageMaker AI. Part 23.)
10. **The control plane** — Corvane's own, not AWS's — decides configuration: which customer is in
    which cell, which features are on, which code is deployed, which Region is taking traffic. (AWS
    AppConfig, deployment pipelines, ARC. Parts 26, 29.)

```mermaid
flowchart TB
    subgraph EXT["Outside Corvane"]
        MER["Merchants' servers<br/>and browsers"]
        APP["Cardholder mobile app"]
        NETS["Visa, Mastercard,<br/>Amex, Discover, RuPay"]
        BANKS["Sponsor and<br/>settlement banks"]
    end

    subgraph EDGE["Edge — global"]
        GA["Global Accelerator<br/>static anycast IPs"]
        CF["CloudFront<br/>SDKs, hosted fields, dashboard"]
        WAF["AWS WAF + Shield Advanced"]
    end

    subgraph REGION["One Region, for example us-east-1 — every Region looks like this"]
        ALB["Application Load Balancer"]
        GW["API gateway + cell router<br/>Envoy on EKS"]
        subgraph CELLS["Cells — 56 across the platform"]
            C1["Cell acq-us-13<br/>payments, fraud, routing"]
            C2["Cell iss-us-07<br/>card auth, controls, OTB"]
        end
        subgraph CDE["Card data environment — separate accounts"]
            VAULT["Vault in Nitro Enclaves"]
            NA["Network adapters<br/>ISO 8583"]
            APC["AWS Payment Cryptography"]
        end
        DDB[("DynamoDB global tables<br/>multi-Region strong consistency")]
        MSK[["Amazon MSK<br/>event backbone"]]
        LEDGER[("Aurora PostgreSQL<br/>ledger, one cluster per cell")]
        BATCH["Step Functions, AWS Batch, EMR<br/>clearing, settlement, statements"]
    end

    subgraph COLO["Colocation facilities"]
        NETEQ["Network access equipment<br/>and Corvane routers"]
    end

    subgraph DATA["Data platform — per geography"]
        LAKE[("S3 Tables, Iceberg")]
        RS["Redshift, Athena,<br/>SageMaker AI"]
    end

    MER --> GA --> WAF --> ALB --> GW
    MER --> CF
    APP --> GA
    GW --> C1
    GW --> C2
    C1 --> DDB
    C2 --> DDB
    C1 --> VAULT
    C1 --> NA
    C2 --> APC
    NA <-->|"Direct Connect"| NETEQ
    NETEQ <--> NETS
    C1 --> MSK
    C2 --> MSK
    MSK --> LEDGER
    MSK --> BATCH
    MSK --> LAKE
    LAKE --> RS
    BATCH <-->|"files over SFTP"| BANKS
    BATCH <-->|"clearing files"| NETEQ
```

### The control plane governs the data plane

The most useful single distinction in this design is between the **data plane** — the components that
handle each payment — and the **control plane** — the components that decide how the data plane is
configured. Corvane's own control plane is small and deliberately slow-moving.

| Control plane (decides) | Data plane (does) |
|---|---|
| Cell assignment: which merchant or account lives in which cell | Routing each request to its cell using a cached copy of the assignment |
| Feature flags, fraud rules, rate limits, kill switches (AWS AppConfig) | Applying the cached configuration to each request |
| Deployments: which version runs in which cell (pipelines, Argo CD) | Running the deployed version |
| Region and zone traffic weights (ARC, Global Accelerator dials) | Health-checked routing that shifts traffic on its own |
| Key creation and rotation (KMS, Payment Cryptography control planes) | Cryptographic operations with existing keys |

The rule that ties them together: **the data plane must keep working, with its last known
configuration, when the control plane is unavailable.** Every data-plane component caches what it
needs from the control plane and keeps serving if it cannot refresh. A payment must never fail because
a configuration service is slow. The same rule applies to AWS's own services: Corvane's failover never
calls an AWS control-plane API (Part 26).

### What happens to one purchase, in one paragraph

Priya's $129.00 jacket purchase, at the level of this diagram: Lindqvist Outdoor's checkout page loads
Corvane's card-entry fields from CloudFront; Priya's card number goes straight to the vault, which
returns a token. Lindqvist Outdoor's server calls `POST /v1/payments` with that token; Global
Accelerator delivers the call to the nearest US Region; the gateway routes it to cell `acq-us-13`; the
payment service records an idempotency fence in DynamoDB, scores the payment for fraud, asks the vault's
network adapter to send an ISO 8583 message to Visa through Direct Connect, and records the outcome.
Visa routes the request to Corvane Card, whose gateway receives it over a different Direct Connect
circuit, routes it to cell `iss-us-07`, verifies the card's security code with AWS Payment
Cryptography, checks controls and fraud, and decrements Priya's available credit with one conditional
write. The approval travels back. Every step publishes events to MSK, from which the ledger, the
notifications, the webhooks and the data lake are updated. That evening the capture goes out in a
clearing file; the next day the networks settle; the day after, Lindqvist Outdoor is paid.

### The AWS services by layer

Appendix A lists every service with its use cases and trade-offs. This table is the short version.

| Layer | Primary AWS services | Main reason for the choice |
|---|---|---|
| Edge | Route 53, Global Accelerator, CloudFront, WAF, Shield Advanced | Static IPs for merchants' firewalls, fast failover without DNS caching delays, layer-7 filtering |
| Load balancing | ALB (public API), NLB (network gateways, PrivateLink) | HTTP routing and WAF on ALB; long-lived TCP and static private IPs on NLB |
| Compute | EKS on Graviton with Karpenter, EC2 for network gateways, Lambda for glue | Predictable latency, in-memory caches, long-lived connections |
| Money state | DynamoDB global tables, multi-Region strong consistency | Zero data loss across Regions with one conditional write |
| Documents | DynamoDB global tables, eventual consistency | Cheap, scalable, replicated payment and card records |
| Ledger | Aurora PostgreSQL I/O-Optimized with Global Database | SQL, multi-row transactions, constraints, mature tooling |
| Events | Amazon MSK Express brokers, MSK Replicator, MSK Connect | Ordered, replayable log with a large ecosystem |
| Work queues and fan-out | SQS (including fair queues), SNS, EventBridge | Per-merchant webhook isolation, timers, cross-account events |
| Card data | Nitro Enclaves, KMS, AWS Payment Cryptography, CloudHSM where needed | PCI-validated payment HSM operations; enclaves keep card numbers out of the host |
| Workflows and batch | Step Functions, AWS Batch, EMR, Transfer Family | Long-running deadline-driven workflows and large file processing |
| Data platform | S3, S3 Tables, Glue, Lake Formation, Athena, Redshift, OpenSearch | Open table format, fine-grained access, separate stores per query shape |
| Machine learning | SageMaker AI, Bedrock (off the payment path) | Model hosting, training pipelines, generative AI for analysts |
| Security | Organizations, Control Tower, IAM, GuardDuty, Security Hub, Macie, Config, CloudTrail | Multi-account isolation, detective controls, PCI evidence |
| Resilience | ARC (zonal shift, routing controls, Region switch), FIS, AWS Backup, Resilience Hub | Automatic zone and Region evacuation, tested by fault injection |
| Observability | CloudWatch, X-Ray with OpenTelemetry, Managed Prometheus and Grafana, Synthetics | Per-cell SLOs, synthetic test payments, masked logs |

---

## Part 4 — Regions: where Corvane runs and why the speed of light decides it

### Why one Region is not enough

An AWS **Region** is a geographic area containing several **Availability Zones (AZs)** — groups of
data centres with independent power, cooling and networking, a few kilometres to tens of kilometres
apart and connected by low-latency links. Spreading a service across three AZs protects it from the
loss of a data centre. It does not protect it from a failure of the Region's shared software: the
regional endpoints of AWS services, their control planes, or a faulty deployment by AWS. Such events
are rare but real: in October 2025, a fault in the automation that manages DynamoDB's DNS records in
`us-east-1` cascaded into many dependent AWS services in that Region for most of a day.

Run the arithmetic from Part 2. If Corvane ran only in `us-east-1`, a four-hour regional impairment at
the US average rate would fail (775 + 500) × 14,400 ≈ **18.4 million authorizations** — more than
thirty times the year's error budget. Multi-AZ alone cannot meet 99.999%. Corvane must run in several
Regions, and every Region must be able to serve any customer of its geography.

### The choice that matters most: which Regions, given their distance

Here is the constraint that shapes the whole design. Part 2 said that money-critical state needs one
strongly consistent home. If that home spans several Regions, then every write to it must be
acknowledged by more than one Region before it counts — otherwise a Region failure could lose an
acknowledged write. **A write's latency is therefore at least the round-trip time to the nearest other
Region that must acknowledge it**, and round-trip time is set by distance and the speed of light in
fibre (about 200 km per millisecond, so roughly 1 ms of round trip per 100 km of fibre path).

Approximate round-trip times between the Regions Corvane considers (measure your own; these move with
network paths):

| Region pair | Approximate round trip |
|---|---|
| `us-east-1` (N. Virginia) ↔ `us-east-2` (Ohio) | 12 ms |
| `us-east-2` (Ohio) ↔ `us-west-2` (Oregon) | 50 ms |
| `us-east-1` (N. Virginia) ↔ `us-west-2` (Oregon) | 65 ms |
| `eu-central-1` (Frankfurt) ↔ `eu-west-3` (Paris) | 10 ms |
| `eu-west-1` (Ireland) ↔ `eu-west-3` (Paris) | 18 ms |
| `eu-west-1` (Ireland) ↔ `eu-central-1` (Frankfurt) | 25 ms |
| `ap-south-1` (Mumbai) ↔ `ap-south-2` (Hyderabad) | 20 ms |

Read the US rows against the issuing budget of 100 ms. If an issuing write must wait for Oregon, it
spends 50–65 ms of the 100 ms just crossing the continent. If it waits only for the other eastern
Region, it spends about 12 ms. So the US deployment is a **triangle with one short side**:

- `us-east-1` and `us-east-2` are the **primary pair**. They are close enough that a write
  acknowledged by both costs about 12 ms of round trip, plus processing.
- `us-west-2` is the **third member**. It holds a full copy of every table, serves acquiring traffic
  from western merchants, and takes over issuing traffic if one of the eastern Regions is lost. When
  that happens, writes must be acknowledged by the west, and issuing latency rises by roughly 50 ms —
  inside the 150 ms degraded target Part 2 set for exactly this case.

Why have a third Region at all, rather than just the eastern pair? Because a strongly consistent store
needs a **majority** of its members to accept a write. With two members, losing one leaves one, which is
not a majority of two, so writes stop. With three members, losing any one leaves two of three, which is
a majority, so writes continue. Three is the smallest number of members that survives the loss of one.

```mermaid
flowchart LR
    subgraph US["United States geography"]
        E1["us-east-1<br/>N. Virginia<br/>acquiring + issuing"]
        E2["us-east-2<br/>Ohio<br/>acquiring + issuing"]
        W2["us-west-2<br/>Oregon<br/>acquiring, issuing standby"]
        E1 <-->|"about 12 ms"| E2
        E2 <-->|"about 50 ms"| W2
        E1 <-->|"about 65 ms"| W2
    end
    subgraph EU["European Union geography"]
        IE["eu-west-1<br/>Ireland<br/>full replica"]
        FR["eu-central-1<br/>Frankfurt<br/>full replica"]
        PA["eu-west-3<br/>Paris<br/>witness only"]
        IE <-->|"about 25 ms"| FR
        FR <-->|"about 10 ms"| PA
        IE <-->|"about 18 ms"| PA
    end
    subgraph IN["India geography"]
        MU["ap-south-1<br/>Mumbai"]
        HY["ap-south-2<br/>Hyderabad"]
        MU <-->|"about 20 ms"| HY
    end
```

### The European Union: two full Regions and a witness

In the EU, Corvane serves traffic from Ireland and Frankfurt. Both hold full replicas. The third
member is a **witness** in Paris. A witness, in DynamoDB's multi-Region strong consistency mode,
participates in deciding whether a write has a majority but holds no readable data, cannot be read
from or written to, and is not charged for storage or writes. It costs far less than a third full
Region, and it gives the EU deployment the same "survive the loss of one member" property as the US.
Paris is chosen because it is close to both serving Regions (10 ms and 18 ms), so a write from either
can reach a majority quickly. All three are EU Regions, so EU data, including the witness's transient
replication log, stays in the EU.

### India: two Regions, no third member, and a different design

The Reserve Bank of India requires payment system data to be stored only in India. AWS has two Indian
Regions, Mumbai and Hyderabad. A three-member strongly consistent store would need a member outside
India, which the rule does not allow. So India cannot use the same multi-Region strongly consistent
design, and Corvane uses a different one there:

- Each Indian cell's money state lives in **Aurora PostgreSQL** with a writer in one Region and an
  **Aurora Global Database** secondary in the other. Replication is asynchronous, typically under one
  second.
- Half the Indian cells have their writer in Mumbai and half in Hyderabad, so both Regions serve
  traffic all the time. This is **active-active at the Region level and active-passive at the cell
  level.**
- If a Region fails, its cells fail over to the other Region. Writes acknowledged in the last second or
  so before the failure may be missing on the new writer. Corvane accepts this for India and closes the
  gap with the reconciliation process in Part 18: a payment whose outcome is missing after failover is
  treated as *unknown* and resolved against the network's records, and a reversal is sent if needed.

This is the general lesson of the India case: **a legal constraint can remove an architecture option,
and the system has to be designed to survive the weaker option.** Part 11 compares the two designs
directly.

### How much capacity each Region needs

Static stability (principle 4) means a Region must already have the capacity to absorb a failed
Region's traffic, because scaling up during an outage depends on control planes and takes minutes.

- **United States, three Regions.** If any one fails, the other two must carry the whole US design
  point of 15,300 per second, so each Region is provisioned for 15,300 ÷ 2 = **7,650 per second**. In
  total, 3 × 7,650 = 22,950 per second is running for a design load of 15,300: **1.5 times** what is
  needed.
- **European Union, two serving Regions.** If one fails, the other carries all 4,200 per second, so
  each is provisioned for 4,200: **2 times** what is needed.
- **India, two Regions.** Each is provisioned for 1,500 per second: **2 times**.

In general, with N serving Regions each provisioned to survive one failure, you run N ÷ (N − 1) times
the load. Three Regions cost 1.5×, two cost 2×, four would cost 1.33×. This is a real reason to prefer
three serving Regions where geography allows: the redundancy is cheaper.

### Getting traffic to the right Region

Three kinds of traffic reach Corvane, and each is steered differently.

| Traffic | How it enters | How it is steered | What happens when a Region fails |
|---|---|---|---|
| Merchant API calls | Global Accelerator, one accelerator per geography (`api.corvane.com`, `api.eu.corvane.com`, `api.in.corvane.com`) | To the nearest healthy Region in that geography's endpoint group | Accelerator health checks stop sending to the failed Region within about 30 seconds, with no DNS change |
| Browser and app assets, hosted card fields | CloudFront | Origin groups with failover between Regions | CloudFront retries the secondary origin |
| Card network authorization traffic | Direct Connect circuits from colocation facilities | The networks' own equipment distributes across Corvane's endpoints in two or more Regions | The networks stop sending to endpoints that stop answering heartbeat messages |

A merchant is bound to one geography at onboarding: an EU merchant's API key works only against the EU
accelerator. This makes residency a property of the routing, not something each service has to check.

### Which components are active-active

| Component | US | EU | India |
|---|---|---|---|
| Acquiring authorization | All three Regions | Both Regions | Both Regions, cell writers split |
| Issuing authorization | Eastern pair, west on standby with full capacity | Not applicable | Not applicable |
| Money-state store | Multi-Region strong consistency, three replicas | Multi-Region strong consistency, two replicas and a witness | Aurora Global Database per cell |
| Ledger writers | One per cell, spread across all three Regions | One per cell, spread across both | One per cell, spread across both |
| Event backbone | One MSK cluster per Region, replicated | Same | Same |
| Batch (clearing, settlement) | Runs in a primary Region per job, fails over | Same | Same |
| Data lake | One per geography, primary Region with replication | Same | Same |

### Enforcing residency with policy, not just intention

Residency is enforced at the AWS account level. Every account that holds EU data has a **service
control policy** (SCP) — a policy attached in AWS Organizations that limits what any identity in the
account can do — that denies all actions outside the three EU Regions. India accounts deny everything
outside Mumbai and Hyderabad. The witness Region is included in the EU allow list; nothing else is. An
engineer cannot accidentally create a backup copy or a replica in the wrong jurisdiction, because the
API call is refused. Appendix B shows the policy.

---

## Part 5 — Cells: limiting the damage your own changes can do

### The failures Regions do not contain

Multi-Region deployment protects Corvane from AWS infrastructure failures. It does nothing about the
most common cause of outages in practice: **Corvane's own changes.** A faulty release deployed to all
three US Regions breaks all three. A malformed fraud rule pushed to every Region declines every
purchase everywhere. A merchant sending a sudden flood of traffic slows every other merchant sharing
the same database. These failures are *logical*, not physical, and copying the system into more Regions
copies the fault too.

The answer is to split the platform into **cells**. A cell is a complete, independent instance of the
application — its own services, its own database tables, its own ledger — serving a fixed subset of
customers. Cells share as little as possible with each other. A change is deployed to one cell at a
time, a bad record corrupts one cell's data, and a flooding merchant saturates one cell. AWS publishes
guidance on this pattern under the name **cell-based architecture**; it is how many AWS services
contain their own failures.

The two kinds of isolation are perpendicular. Every cell runs in every Region of its geography, and
every Region contains every cell of its geography:

```mermaid
flowchart TB
    R["Cell router<br/>merchant or account to cell"] --> CA
    R --> CB
    R --> CC
    subgraph CA["Cell acq-us-01"]
        A1["us-east-1 copy"]
        A2["us-east-2 copy"]
        A3["us-west-2 copy"]
    end
    subgraph CB["Cell acq-us-02"]
        B1["us-east-1 copy"]
        B2["us-east-2 copy"]
        B3["us-west-2 copy"]
    end
    subgraph CC["Cell iss-us-07"]
        D1["us-east-1 copy"]
        D2["us-east-2 copy"]
        D3["us-west-2 copy"]
    end
```

A Region failure removes one column of copies from every cell; each cell keeps running in the other
Regions. A cell failure removes one cell in every Region; every other cell is unaffected.

### How many cells, derived

Corvane sizes cells with two rules.

**Rule 1 — blast radius.** No cell may carry more than 2% of the platform's design-point authorizations.
2% of 21,000 per second is **420 per second**. If a cell fails completely, at most about 2% of purchases
fail.

**Rule 2 — ledger writer load.** Each cell has one ledger database writer (Part 12). No writer may need
more than **3,000 ledger entries per second** at the design point, which keeps a mid-sized Aurora
instance comfortably below saturation.

Applying both rules to each product line and geography, using the design-point numbers from Part 1
(design point = 12 × average):

| Product line and geography | Design-point authorizations | Cells needed by rule 1 (÷ 420) | Design-point ledger entries | Cells needed by rule 2 (÷ 3,000) | Cells chosen |
|---|---|---|---|---|---|
| Acquiring, US | 775 × 12 = 9,300/s | 22.1 → 23 | 5,065 × 12 = 60,785/s | 20.3 → 21 | **24** |
| Issuing, US | 500 × 12 = 6,000/s | 14.3 → 15 | 2,706 × 12 = 32,472/s | 10.8 → 11 | **16** |
| Acquiring, EU | 350 × 12 = 4,200/s | 10 | 2,288 × 12 = 27,451/s | 9.2 → 10 | **12** |
| Acquiring, India | 125 × 12 = 1,500/s | 3.6 → 4 | 817 × 12 = 9,804/s | 3.3 → 4 | **4** |
| **Total** | | | | | **56** |

The ledger column uses the acquiring ledger rate of 8,170 entries per second split by geography share
(62%, 28%, 10%), and the issuing rate of 2,706. The chosen counts round up so that ledger writers divide
evenly across Regions: 24 US acquiring cells put 8 writers in each US Region; 16 issuing cells put 8 in
each eastern Region; 12 EU cells put 6 in each EU Region; 4 Indian cells put 2 in each.

Checking the chosen sizes: a US acquiring cell carries 9,300 ÷ 24 = 388 authorizations per second and
60,785 ÷ 24 = 2,533 ledger entries per second at the design point. An issuing cell carries 375 and 2,030.
All below the limits.

Every geography also has one **canary cell** (`acq-us-00`, `iss-us-00`, `acq-eu-00`, `acq-in-00`)
holding Corvane's own test merchants, employees' cards, and a small set of merchants who have agreed to
receive changes first. Every deployment starts there (Part 29).

### What a cell contains, and what it shares

A cell owns everything whose failure should stay inside it:

| Owned by each cell | AWS resource |
|---|---|
| Application services | A Kubernetes namespace and its own Karpenter node pool (so cells do not share EC2 instances) in a regional EKS cluster |
| Money state | Its own DynamoDB tables (multi-Region strong consistency) |
| Payment, card and account documents | Its own DynamoDB tables (multi-Region eventual consistency) |
| Ledger | Its own Aurora PostgreSQL cluster with a Global Database secondary |
| Rate limits and fraud feature counters | Its own key space in the regional MemoryDB cluster |
| Configuration | Its own AppConfig environment, so a configuration change can target one cell |

Some things are shared, because duplicating them per cell costs more than the isolation is worth. Each
shared component is a way for one failure to reach many cells, so each gets its own protection:

| Shared component | Why it is shared | How its failure is contained |
|---|---|---|
| Edge (Global Accelerator, ALB, WAF) | Merchants need one hostname | Stateless; deployed in waves by Region |
| Regional EKS clusters, each hosting up to 8 cells | 168 clusters (56 cells × 3 Regions) would be costly to operate | Cluster upgrades are a deployment wave of their own; a cluster holds at most 8 of 56 cells (14%) |
| MSK cluster per Region | Kafka clusters are expensive and benefit from scale | Authorization does not depend on MSK being up (Part 13) |
| Vault and network adapters in the CDE | PCI scope must be minimal | Internally sharded into 8 vault cells per Region by token |
| Cell router | It is what finds the cell | Stateless, small, changed rarely, and works from a local cache |

### Finding the cell: the router

Every request must reach its customer's cell. Looking up "which cell owns merchant X" in a database on
every request would put that database in the path of every payment. Instead, Corvane puts the answer in
the identifier itself, and keeps a small table for exceptions.

- When a merchant or account is created, it is placed in a cell, and its identifier encodes that cell:
  merchant `mer_13_7Hk29PqA` lives in cell 13. The router reads the cell from the identifier without
  any lookup.
- When a merchant is later moved to another cell (to rebalance, or because it outgrew its cell), its
  identifier cannot change — merchants have stored it. The move is recorded in a small **override
  table**, a DynamoDB global table that every router pod caches entirely in memory. Even with tens of
  thousands of moves, the table is a few megabytes.
- Routing is therefore: check the override cache; if absent, use the cell in the identifier.

The issuing side is different, because a card network's request identifies the card only by its
number, which cannot encode anything. The issuing gateway in the CDE computes a keyed hash of the card
number (Part 14), looks it up in the `card_index` table, and gets the card, the account and the cell in
one read of about 3 ms. It needs that record anyway, so the routing lookup costs nothing extra.

### Placing customers, and the very large ones

New merchants and accounts go to the cell with the most spare capacity. Most merchants are small: of 2.8
million, the median processes a few payments a day.

A few merchants are very large. Suppose a marketplace merchant, **Aurelia Sneakers**, processes 1.5% of
US acquiring volume on average and runs product launches at which its traffic jumps to 2,400
authorizations per second for three minutes. A normal US acquiring cell is sized for about 388 per
second at the design point. Aurelia would overwhelm any normal cell and every merchant in it.

So the largest merchants get **dedicated cells**, sized for their own peak, with no other tenants. If
Aurelia's launch overloads its cell, only Aurelia is affected. Corvane has six such dedicated cells in
the US (not counted in the 56, which are the shared cells), each sized individually.

### Moving a customer between cells

Moving a merchant is the riskiest routine operation in a cellular system, because for a short time two
cells could both believe they own it. Corvane's procedure makes ownership change at a single instant:

```mermaid
sequenceDiagram
    autonumber
    participant OP as Migration controller
    participant OLD as Cell 13
    participant NEW as Cell 21
    participant OV as Override table
    participant RT as Router pods
    OP->>NEW: Copy merchant's configuration, customers, stored tokens
    OP->>NEW: Copy open payments, keep copying changes
    Note over OP,NEW: Most data is copied while the merchant keeps working in cell 13
    OP->>OLD: Pause new requests for this merchant, at most 2 seconds
    OLD-->>OP: In-flight requests drained
    OP->>NEW: Copy the final changes, verify counts and checksums
    OP->>OV: Write merchant to cell 21, conditional on version
    OV-->>RT: Replicated, routers refresh within 1 second
    OP->>OLD: Resume, cell 13 now forwards stray requests to cell 21
    Note over OLD,NEW: Ledger balances move by a pair of transfer entries, not by copying rows
```

Two details matter. First, the pause is short because almost everything was copied beforehand; only
the final changes are copied during the pause. Second, the merchant's balance is never copied as a
number. Cell 13's ledger records a transfer out and cell 21's ledger records a transfer in, so both
ledgers stay balanced and the history explains the move.

### Shuffle sharding for shared worker pools

Some work does not fit inside cells, because it is driven by merchants' own systems. Webhook delivery
(Part 20) is the main example: if one merchant's webhook endpoint becomes slow, delivery workers waiting
on it are tied up. If all merchants shared one pool of workers, one slow merchant could delay everyone's
webhooks.

**Shuffle sharding** assigns each merchant to a small random combination of worker groups. Corvane runs
64 webhook worker groups per Region and assigns each merchant 2 of them. A merchant with a broken
endpoint can exhaust at most its own 2 groups. Another merchant is fully blocked only if it was assigned
exactly the same 2 groups, and the number of possible pairs is 64 × 63 ÷ 2 = 2,016. So about 1 merchant
in 2,016 shares the broken merchant's exact pair, and every other merchant still has at least one
healthy group. Compare that with a single shared pool, where everyone is affected.

### When cells are not worth it

Cells add real cost: 56 sets of database tables, 56 ledgers, per-cell dashboards, a migration tool,
and routing logic that every engineer must understand. A payment company processing a few hundred
transactions per second, with one engineering team, should not build this. Multi-AZ deployment, careful
staged rollouts, and per-merchant rate limits will serve it better. Cells pay off when two things are
both true: a single failure would cost more than the error budget allows, and the organisation is large
enough that changes happen many times a day. Corvane is past both thresholds; most companies are not.

---

## Part 6 — The AWS foundation: accounts, networks, and the private links to the card networks

### Why Corvane uses many AWS accounts

An **AWS account** is the strongest isolation boundary AWS offers. Identities in one account cannot act
in another unless a policy explicitly allows it; each account has its own service quotas, so one
workload cannot exhaust another's limits; and costs are reported per account. For a payment company the
account boundary also does a fourth job: it is the cleanest way to draw the **PCI DSS scope** boundary
(Part 14). An assessor can be shown that the accounts outside the card data environment have no network
route and no IAM permission into it.

So Corvane uses **AWS Organizations** — the service that groups accounts, applies policies to groups of
them, and consolidates billing — with **AWS Control Tower** to set up and govern the multi-account
structure (called a **landing zone**). Accounts are created through Control Tower's Account Factory, so
every new account starts with the same logging, security tooling and guardrails.

### The organisation structure

Accounts are grouped into **organizational units (OUs)**, and policies attach to OUs:

```mermaid
flowchart TB
    ROOT["Organization root<br/>management account: billing only"] --> SEC["Security OU"]
    ROOT --> INF["Infrastructure OU"]
    ROOT --> PROD["Production OU"]
    ROOT --> NP["Non-production OU"]
    ROOT --> SBX["Sandbox OU"]
    SEC --> LOG["log-archive<br/>CloudTrail, Config, VPC flow logs"]
    SEC --> TOOL["security-tooling<br/>GuardDuty, Security Hub, Detective admin"]
    SEC --> EVID["evidence-vault<br/>Object Lock ledger digests"]
    INF --> NETUS["network-us, network-eu, network-in<br/>Cloud WAN, Direct Connect, inspection"]
    INF --> SHARED["shared-services<br/>CI/CD, ECR, DNS"]
    PROD --> PUS["Production US OU"]
    PROD --> PEU["Production EU OU<br/>SCP: EU Regions only"]
    PROD --> PIN["Production India OU<br/>SCP: Indian Regions only"]
    PUS --> CDEUS["CDE OU<br/>vault, network adapters, issuing gateway"]
    PUS --> COREUS["Core OU<br/>acquiring cells, issuing cells"]
    PUS --> DATAUS["Data OU<br/>lake, warehouse, ML"]
```

Within each geography, production is split by function into roughly 20 accounts: separate accounts for
the vault, the network adapters, the issuing gateway, acquiring cells (grouped eight cells per account),
issuing cells, ledgers, batch, data and machine learning. Across three geographies plus shared and
security accounts, Corvane runs about 70 production accounts and a similar number of non-production
ones. That sounds like a lot; it is normal at this scale, and Account Factory makes each one cheap.

### Guardrails that apply to every account

Corvane uses three kinds of organisation-wide policy. Each blocks a category of mistake or attack
regardless of what IAM permissions someone has been given inside an account.

- **Service control policies (SCPs)** limit what principals *in* an account can do. Corvane's SCPs deny:
  any action outside the account's allowed Regions (residency); disabling or modifying CloudTrail,
  GuardDuty, Config or Security Hub; creating IAM users with long-term access keys; leaving the
  organisation; deleting KMS keys without a 30-day waiting period; and creating any resource without
  encryption where the service supports it.
- **Resource control policies (RCPs)** limit what can be done *to* an account's resources, by anyone.
  Corvane's RCPs deny access to S3 buckets, KMS keys, Secrets Manager secrets, SQS queues and STS role
  assumption by any principal outside the Corvane organisation. This closes a common data-leak path: a
  bucket policy accidentally granting access to an external account.
- **Declarative policies** enforce a configuration across the organisation: Corvane uses them to require
  the EC2 instance metadata service version 2 (which blocks a class of credential-theft attacks), and to
  block public sharing of machine images and snapshots and public access to VPCs.

Appendix B contains the Region-restriction SCP.

### The network inside each Region

Every workload account has one **VPC** (virtual private cloud — a private network) per Region it uses,
spanning three Availability Zones. Address ranges are allocated by **Amazon VPC IP Address Manager
(IPAM)** from a single plan, so no two VPCs that might ever need to connect overlap.

The rules for workload VPCs are strict:

- **No internet gateway.** No workload can be reached from, or reach, the internet directly.
- **Outbound internet traffic goes through a central inspection VPC** per Region, where **AWS Network
  Firewall** allows only named destinations (a partner's API host, a bank's SFTP server) and blocks
  everything else. The inspection VPC's NAT gateways have fixed Elastic IP addresses, which Corvane
  publishes so that merchants can allow Corvane's webhook traffic through their firewalls.
- **AWS services are reached through VPC endpoints** (AWS PrivateLink), so calls to DynamoDB, KMS,
  Payment Cryptography, S3 and the others never leave the AWS network and can be restricted by endpoint
  policies.
- **DNS queries pass through Route 53 Resolver DNS Firewall**, which blocks lookups of domains not on an
  allow list. This closes a technique attackers use to smuggle data out inside DNS queries.

### Connecting accounts and Regions: three mechanisms for three jobs

Services in different accounts and Regions need to talk. Corvane uses three different AWS mechanisms,
each for the job it fits best:

| Mechanism | What it is | What Corvane uses it for | Why this one |
|---|---|---|---|
| **AWS Cloud WAN** | A managed global network with a central policy that defines **segments** (isolated routing domains) across Regions | Region-to-Region and account-to-account routing for the non-CDE estate; carrying Direct Connect traffic to the right VPCs | One policy document for seven Regions, instead of hand-managed peering between transit gateways |
| **AWS PrivateLink** | Exposes one service, behind an NLB, to consumers in other VPCs, without routing between the networks | Every call from the core accounts into the CDE: core services reach the vault and the network adapters only through PrivateLink endpoints | It is one-directional and exposes exactly one service. There is no IP route from core to CDE at all, which is the easiest boundary to prove to a PCI assessor |
| **Amazon VPC Lattice** | An application-layer service network across accounts, with IAM-based authorization on each call | Service-to-service calls between non-CDE platform services (notifications, configuration, identity) | Authorization by caller identity rather than by IP address; replaces the role AWS App Mesh used to play |

The CDE gets its own Cloud WAN segment that has no route to any other segment except the network
gateways' connection to the colocation facilities. The only way into the CDE from the rest of Corvane is
a PrivateLink endpoint.

### The private circuits to the card networks

Card networks do not accept authorization traffic over the public internet. Each network installs its
own access equipment — Mastercard calls its device the Mastercard Interface Processor; Visa provides
its own access points — at the member's site, and the member's systems connect to that equipment. AWS
does not let a card network install hardware in its data centres, so **this is a place where AWS has no
option and Corvane uses something else**: cages in two carrier-neutral **colocation facilities** per
geography, near the AWS Regions.

In each US colocation cage:

- The networks' access equipment, provided and managed by each network.
- Corvane's own routers and firewalls (non-AWS hardware).
- **AWS Direct Connect** dedicated connections — physical fibre links from the cage into the AWS
  network. Each cage has two 10 Gbps connections on separate AWS devices, encrypted with **MACsec**
  (link-layer encryption supported on dedicated 10 and 100 Gbps connections).

The Direct Connect connections terminate on a **Direct Connect gateway**, which makes them reachable
from all three US Regions, and attach to the CDE segment of Cloud WAN.

```mermaid
flowchart LR
    subgraph NETW["Card networks"]
        VISA["Visa"]
        MC["Mastercard"]
    end
    subgraph COLO1["Colocation cage, Virginia"]
        V1["Visa access equipment"]
        M1["Mastercard Interface Processor"]
        R1["Corvane routers and firewalls"]
    end
    subgraph COLO2["Colocation cage, Ohio area"]
        V2["Visa access equipment"]
        M2["Mastercard Interface Processor"]
        R2["Corvane routers and firewalls"]
    end
    VISA --- V1
    VISA --- V2
    MC --- M1
    MC --- M2
    V1 --- R1
    M1 --- R1
    V2 --- R2
    M2 --- R2
    R1 ==>|"2 x 10 Gbps, MACsec"| DXG["Direct Connect gateway"]
    R2 ==>|"2 x 10 Gbps, MACsec"| DXG
    DXG --> WAN["Cloud WAN, CDE segment"]
    WAN --> G1["Network gateway VPC<br/>us-east-1"]
    WAN --> G2["Network gateway VPC<br/>us-east-2"]
    WAN --> G3["Network gateway VPC<br/>us-west-2"]
```

The bandwidth is far larger than needed. An authorization message is under 1 KB; even 7,650
authorizations per second in each direction is under 8 MB per second, about 0.6% of a single 10 Gbps
link. The capacity is there for clearing files and for headroom; the second connection per cage is
there for redundancy. What matters is not bandwidth but **path diversity**: two facilities, two
connections each, on separate AWS devices, so that no single fibre cut, device failure or facility
outage disconnects Corvane from a network.

Two smaller decisions are worth stating:

- **The networks need fixed IP addresses** for Corvane's endpoints. The network gateways sit behind
  internal Network Load Balancers, which have a fixed private IP address in each subnet.
- **The western Region has no colocation cage of its own.** Traffic between `us-west-2` and the networks
  travels over the AWS backbone to the eastern cages, adding about 60 ms. That is acceptable because the
  west carries only a share of acquiring traffic and is standby for issuing. When western volume grows
  enough to justify a third cage, one can be added without changing any software.

Banks are connected differently: sponsor and settlement banks exchange files over SFTP with PGP
encryption (Part 17) and expose APIs over the internet with mutual TLS. Neither needs a private circuit,
although some banks offer one.

---

## Part 7 — The edge: how a request reaches Corvane

### The path of one merchant API call

```mermaid
flowchart LR
    M["Merchant server"] -->|"DNS lookup api.corvane.com"| R53["Route 53"]
    R53 -->|"two static anycast IPs"| M
    M -->|"TCP + TLS"| GA["Global Accelerator<br/>nearest AWS edge location"]
    GA -->|"AWS backbone"| ALB["ALB in nearest<br/>healthy US Region"]
    ALB -->|"AWS WAF rules evaluated"| ENV["Envoy API gateway<br/>authenticate, rate limit"]
    ENV -->|"cell from merchant ID"| CELL["Payment service<br/>in cell acq-us-13"]
```

Each step exists for a reason, and each one is a place where a design could differ.

### Route 53: DNS that is answered by a data plane

**Amazon Route 53** is AWS's DNS service. It answers `api.corvane.com` with the two static IP addresses
of Corvane's US Global Accelerator. That answer never changes, so DNS caching by merchants' resolvers
cannot delay a failover. Route 53 is also used for internal names (private hosted zones), for the
dashboard's latency-based routing, and for health checks.

An important property: Route 53 answering queries and evaluating health checks is a **data plane**
designed for very high availability, while *changing* a DNS record goes through a **control plane**
hosted in `us-east-1`. Corvane's failover never depends on changing a record (Part 26).

### Global Accelerator: static IPs and failover without DNS

**AWS Global Accelerator** gives Corvane two static **anycast** IP addresses — addresses announced from
many AWS edge locations at once, so a merchant's packets enter the AWS network at the nearest edge
location — and then carries the traffic over AWS's backbone to an endpoint in one of Corvane's Regions.

The features that decided the choice:

| Feature | Why it matters to Corvane |
|---|---|
| Two static IPs that never change | Many merchants allow outbound traffic only to listed IP addresses. Static IPs mean a merchant configures Corvane once. CloudFront's addresses change unless you buy its static-IP option, and a load balancer's public addresses can change. |
| Health-checked endpoint groups per Region | When a Region's load balancer fails health checks, Global Accelerator stops sending new connections there, typically within about 30 seconds, with no DNS change. |
| Traffic dials | Corvane can shift a percentage of traffic away from a Region deliberately (for example, during a risky deployment). |
| Client IP preservation to the ALB | Fraud scoring and rate limiting need the merchant's real address. |
| TCP termination at the edge | The handshake happens near the merchant, saving round trips for merchants far from the Region. |

The trade-offs: Global Accelerator charges per hour and per GB on top of normal data transfer;
changing its configuration is a control-plane operation (hosted in `us-west-2`), so it is never part of
an emergency procedure; and it works at layers 3 and 4 only, so HTTP-level features come from the ALB
behind it.

### CloudFront: everything a browser loads

**Amazon CloudFront** is AWS's content delivery network. Corvane uses it for four things:

1. The JavaScript SDK (`js.corvane.com`) that merchants embed in their checkout pages.
2. The **hosted card fields** — small frames on the merchant's page into which the cardholder types the
   card number. The frames are served by Corvane, so the card number never touches the merchant's page or
   servers (Part 14). This distribution is inside PCI DSS scope and is managed as part of the CDE.
3. The merchant dashboard and the cardholder web app, as static single-page applications in S3.
4. Downloads of statements and reports through **signed URLs** — links that expire after a few minutes
   and work only for the person who requested them.

CloudFront Functions add security headers (Content Security Policy, HSTS) to every response. The
Content Security Policy matters for PCI DSS 4.0, which requires that payment pages control and monitor
the scripts they load.

### AWS WAF and Shield Advanced: filtering what arrives

**AWS WAF** is a web application firewall attached to the ALBs and CloudFront distributions. It
evaluates rules against each HTTP request before it reaches Corvane's code. **AWS Shield Advanced** adds
DDoS (distributed denial of service) protection with automatic application-layer mitigation, access to
the AWS Shield Response Team during an attack, and cost protection for scaling charges caused by an
attack. Corvane uses the following rules, in this order:

| Rule | What it blocks | Example threshold |
|---|---|---|
| AWS managed IP reputation lists | Known malicious addresses and anonymising proxies | — |
| AWS managed core rule set and known-bad-inputs | Injection attempts, malformed requests | — |
| Rate-based rule on the API, per source IP | Floods from a single source | 6,000 requests per 5 minutes per IP, excluding allow-listed merchant IPs |
| Rate-based rule on the hosted card fields, per IP and per session | **Card testing**: criminals using stolen card lists to check which cards work, through small payments | 20 card submissions per 5 minutes per IP |
| WAF Bot Control (targeted) | Automated browsers on the hosted fields and login pages | — |
| WAF Fraud Control account takeover prevention | Credential-stuffing attacks on dashboard and app logins | — |
| WAF Fraud Control account creation fraud prevention | Fake sign-ups for merchant and cardholder accounts | — |

Card testing deserves its own sentence because it is the attack most specific to a payment company: an
attacker with ten thousand stolen card numbers submits tiny payments through some poorly protected
merchant's checkout and watches which ones are approved. Stopping it needs layers: WAF limits at the
edge, then velocity rules in the fraud layer (Part 16), then per-merchant anomaly detection. The WAF
layer stops the crude versions cheaply.

### The API gateway: API Gateway or something else?

The obvious AWS answer for a public API is **Amazon API Gateway**. Corvane uses it, but not for the
core payment API. Here is the comparison that decided it:

| Concern | Amazon API Gateway | ALB plus an Envoy-based gateway on EKS |
|---|---|---|
| Operating effort | None: fully managed | Corvane runs and upgrades the Envoy fleet |
| Per-merchant rate limits with Corvane's own logic (per endpoint, per cell, burst credits) | Usage plans and API keys cover simple cases | Arbitrary logic in Envoy's rate-limit service |
| Routing to a cell computed from the merchant ID | Possible with a Lambda authorizer and mapping, at extra latency and cost | A small Envoy filter, in process, under 1 ms |
| Default throughput quota | 10,000 requests per second per Region per account, raisable | Bounded only by the fleet Corvane runs |
| Cost at Corvane's volume (several billion requests a month) | Per-request pricing, a few thousand dollars a month on HTTP APIs, more on REST APIs | The cost of the pods, which are needed anyway |
| Built-in features | Request validation, usage plans, caching, Lambda integrations | Must be built or configured |
| Failure isolation | A shared regional service | Deployed per Region and canaried like any other service |

Corvane's core API is its product. It needs routing and rate-limiting logic specific to Corvane, and it
must be deployed through the same cell-by-cell process as everything else. So the core API uses an ALB
(for TLS, HTTP routing and WAF) in front of an Envoy-based gateway. **API Gateway is used where its
managed features fit better**: partner-facing APIs with low volume (bank callbacks, network tokenization
service callbacks, internal administrative APIs), where usage plans, Lambda authorizers and mutual TLS
with a trust store are exactly what is needed and running a fleet would be wasteful.

### TLS and mutual TLS

All external connections require TLS 1.2 or later; TLS 1.3 is preferred. Older versions are refused,
as PCI DSS requires. Certificates for public names come from **AWS Certificate Manager (ACM)** and renew
automatically. For partners that authenticate with client certificates — banks and some large
merchants — the ALB runs in mutual TLS verify mode against a trust store, and the partner certificates
Corvane issues come from **AWS Private Certificate Authority**.

### Rate limiting, layered

Rate limits exist at four layers, each protecting a different thing:

1. **WAF**, per IP address: protects the edge from floods.
2. **Envoy, per merchant and endpoint**: protects Corvane from one merchant's runaway integration. Each
   Envoy pod enforces a local token bucket, and a global rate-limit service backed by **ElastiCache for
   Valkey** keeps the per-merchant count consistent across pods within a Region.
3. **Per cell**: if a cell's in-flight requests exceed its capacity, the gateway sheds the lowest
   priority requests first (Part 26).
4. **Per downstream dependency**: each service limits concurrent calls to the network adapters, the
   vault and the money-state store, so that a slow dependency fills a bounded queue rather than every
   thread.

---

## Part 8 — Compute: where the code runs

### Amazon EKS for almost all services

Corvane runs about 400 services. Most are run on **Amazon Elastic Kubernetes Service (EKS)**, AWS's
managed Kubernetes. Kubernetes is chosen for three reasons that have nothing to do with fashion: a
single deployment model across 400 services and many teams; a large ecosystem for deployment, policy
and observability; and portability of skills. EKS is chosen over running Kubernetes directly because AWS
operates the control plane across three AZs and integrates it with IAM (through **EKS Pod Identity**,
which gives each pod its own IAM role), VPC networking, and load balancers.

Choices within EKS:

| Choice | Decision | Trade-off |
|---|---|---|
| Node provisioning | **Karpenter**, configured by Corvane | EKS Auto Mode manages Karpenter, the node OS and add-on upgrades for you. Corvane prefers to control node-pool definitions per cell and the timing of node replacement around peak season. A smaller company should start with Auto Mode. |
| Processor | **AWS Graviton** (Arm-based) instances such as `m7g`, `c7g` and their successors | Better price-performance than comparable x86 instances for Java and Go services; requires Arm builds of every image and native library |
| Node operating system | **Bottlerocket**, a minimal container OS | Smaller attack surface and image-based updates; fewer debugging tools on the host |
| Isolation | One Karpenter node pool per cell | Cells never share an EC2 instance, so a noisy cell cannot starve another's CPU |
| Cluster count | Up to 8 cells per cluster | Fewer clusters to upgrade; a cluster upgrade is a deployment wave touching at most 14% of cells |

### Static stability inside Kubernetes

Kubernetes makes it easy to rely on autoscaling. Corvane deliberately does not rely on it for Tier 0
failover, because adding nodes requires the EC2 control plane, and adding pods takes tens of seconds to
minutes — which, at 1,750 authorizations per second on average and five times that at peak, is far too
long.

So for every Tier 0 service:

- The **minimum replica count is set to the failover capacity**: enough pods to carry this Region's
  share of the design point after another Region has failed — 7,650 authorizations per second in each
  US Region. Autoscaling may add more, never fewer.
- Pods are spread evenly across the three AZs with topology spread constraints, and each AZ's share is
  sized to survive the loss of another AZ. That is static stability at the zone level, layered inside
  the regional one.
- **Pod disruption budgets** stop node maintenance from removing too many replicas at once.
- **Readiness** is reported only after the pod has loaded its in-memory data: the card BIN table (which
  maps card number prefixes to issuer, country and card type), the cell override map, the active fraud
  rules and models, and the routing tables. A pod that is not ready receives no traffic.

### How much compute, roughly

Corvane measures that one authorization consumes about 40 ms of CPU across all the services it touches
(gateway, payment or card service, fraud, vault, network adapter). Each US Region must handle 7,650
authorizations per second in a failover, so it needs 7,650 × 0.040 = **306 CPU cores fully busy**.
Running CPUs at 50% utilisation at that load (to absorb bursts and keep latency stable) means about
**612 vCPUs** for the Tier 0 path per US Region. Everything else — back office, events, batch — roughly
doubles that again, so each US Region runs on the order of 1,800–2,000 vCPUs. Part 30 turns this into
cost.

### Amazon EC2 directly, for the network gateways

The ISO 8583 gateways — the processes that hold the connections to the card networks' equipment — run
on plain **EC2** instances in an Auto Scaling group with a fixed size, rather than on EKS. The Auto
Scaling group exists only to replace a failed instance, not to scale. The reasons:

- The connections are **long-lived TCP sessions** that the networks expect to remain open for days,
  with periodic heartbeat messages. Kubernetes' habit of rescheduling pods breaks them.
- The networks register Corvane's endpoint addresses. The gateways sit behind internal NLBs with fixed
  private IPs, and the instances themselves are few (two per AZ per Region) and change rarely.
- The gateways run inside the CDE and have the smallest possible software footprint, which simplifies
  the PCI assessment.

Network-optimised instances (`c7gn` and successors) are used because they offer higher packet rates.

### AWS Lambda for glue, not for the authorization path

**AWS Lambda** runs code in response to events without servers to manage. Corvane uses it widely for
work that is event-driven and not latency-critical:

- Validating a clearing or bank file as soon as it lands in S3.
- Tasks inside Step Functions workflows (parsing one dispute document, rendering one notification).
- Small scheduled jobs, AWS Config custom rules, Secrets Manager rotation functions, Cognito sign-up
  triggers, CloudWatch Logs subscription processing.

Lambda is not used on the Tier 0 authorization path. The reasons are specific:

1. **Billing is by wall-clock time, and authorization is mostly waiting.** An acquiring authorization
   spends about 450 ms waiting for the network and the issuer. In Lambda, each waiting request occupies
   one execution environment for those 450 ms and is billed for it. At the US acquiring design point of
   9,300 per second, that is 9,300 × 0.45 ≈ **4,200 concurrent executions**. In an EKS service, one pod
   can wait on thousands of outstanding network calls while using almost no CPU.
2. **Scaling during failover.** When a Region fails and the others absorb 50% more traffic, Lambda must
   create new execution environments, and a function's concurrency can grow only by a fixed amount per
   interval (1,000 every 10 seconds). Avoiding that requires **provisioned concurrency**, which is paid
   for continuously and removes most of Lambda's cost advantage.
3. **In-memory state.** Each new execution environment must load the BIN table, rules and models before
   serving. On EKS that happens once per pod, before the pod receives traffic.

The trade-off is real in the other direction: for spiky, low-volume, event-driven work, Lambda is
cheaper and needs no capacity planning, which is exactly why the back office uses it.

### AWS Step Functions, AWS Batch, and Amazon EMR for the batch half

| Service | What it is | Corvane's use |
|---|---|---|
| **AWS Step Functions** (Standard workflows) | Durable, auditable state machines that can run for up to a year, with retries, timeouts and waits | Disputes (deadlines up to months away), merchant onboarding, clearing-file pipelines, settlement, payouts, statement runs, cell migration |
| **Step Functions Express workflows** | High-rate, short-lived workflows (up to 5 minutes) priced per request | Per-record processing inside large files, such as validating each record of a bank file |
| **Step Functions Distributed Map** | Runs a step over millions of items from S3 in parallel | Statement generation: one item per account in the billing cycle |
| **AWS Batch** | Runs container jobs on managed EC2 or Fargate capacity, including Spot | Rendering 2.3 million statement PDFs a day on Spot instances (Part 19) |
| **Amazon EMR** (and EMR Serverless) | Managed Spark and other big-data engines | Building outgoing clearing files from tens of millions of captures; parsing incoming clearing files; large reconciliation joins |
| **Amazon EventBridge Scheduler** | Managed timers at any scale, one-off or recurring | Hold expiry sweeps, dispute deadline reminders, cut-off-time triggers |

**Spot Instances** — spare EC2 capacity sold at a deep discount that AWS can reclaim with two minutes'
notice — are used only for batch jobs that checkpoint their progress, never for Tier 0 or Tier 1 services.

---

## Part 9 — The acquiring authorization path, step by step

This part follows Lindqvist Outdoor's request for Priya's $129.00 through Corvane Payments, from the
moment it reaches the payment service in cell `acq-us-13` to the moment the answer goes back. The
`Payments/` collection's documents on idempotency, the state machine and the timeout problem go deeper
into the theory; this part shows how the theory lands on AWS at Corvane's scale.

### The request

```http
POST /v1/payments HTTP/1.1
Host: api.corvane.com
Authorization: Bearer sk_live_...
Idempotency-Key: order-88123-attempt-1

{
  "amount": 12900,
  "currency": "usd",
  "payment_method": "tok_use1_4Fq9ZkL2mT8",
  "capture_method": "automatic_delayed",
  "metadata": { "order_id": "88123" }
}
```

Three details in this request matter for the design:

- **`amount` is an integer number of cents.** Money is never a floating-point number anywhere in
  Corvane, because binary floating point cannot represent 0.10 exactly.
- **`payment_method` is a token, not a card number.** The card number went from Priya's browser
  directly to the vault (Part 14). Lindqvist Outdoor's servers never saw it. The token's prefix
  `tok_use1_` records the Region where it was created, which helps when a token is used in another Region
  before replication finishes.
- **`Idempotency-Key`** is chosen by the merchant and identifies this payment attempt. If the merchant's
  server times out and retries, it sends the same key, and Corvane must not charge Priya twice.

### The payment's states

A payment moves through a fixed set of states. Every transition is recorded, and no transition can be
skipped. The state that surprises people is **unknown**: it exists because, as Part 0 explained,
Corvane sometimes cannot know what the network and the issuer decided.

```mermaid
stateDiagram-v2
    [*] --> received
    received --> authorizing: fence written, request about to go to network
    received --> declined: Corvane's own fraud rules decline
    authorizing --> authorized: issuer approves
    authorizing --> declined: issuer declines
    authorizing --> unknown: network timeout or lost connection
    unknown --> reversed: reversal accepted by network
    unknown --> authorized: late approval confirmed
    unknown --> declined: late decline confirmed
    authorized --> captured: merchant captures
    authorized --> voided: merchant cancels
    authorized --> expired: hold validity ends
    captured --> cleared: sent in clearing file
    cleared --> settled: network settles
    settled --> paid_out: merchant paid
    settled --> refunded: full refund
    settled --> disputed: chargeback received
    paid_out --> refunded: full refund
    paid_out --> disputed: chargeback received
```

### Idempotency: the first write

**The problem.** Lindqvist Outdoor's server sends the request, Corvane approves it, and the response is
lost on the way back. The merchant's server retries with the same idempotency key. Without protection,
Corvane would authorize a second $129.00.

**The naive solution, and why it fails.** "Look up the idempotency key; if it does not exist, create the
payment." Two copies of the same request arriving at the same moment — in two pods, or in two Regions,
because the merchant's retry was routed to a different Region — both look, both find nothing, both
create a payment. The check and the creation must be a single atomic operation.

**The solution.** The first thing the payment service does is a **conditional write** to the **fence
table** — a DynamoDB global table in multi-Region strong consistency mode (Part 11). The write succeeds
only if no item with that key exists:

```json
{
  "pk": "IDEM#mer_13_7Hk29PqA#order-88123-attempt-1",
  "payment_id": "pay_13_Qx81Rz7Lw2",
  "request_hash": "sha256:9f2c...e1",
  "state": "authorizing",
  "network": "visa",
  "network_trace": { "stan": "418822", "transmitted_at": "2026-11-27T19:02:11.208Z" },
  "created_at": "2026-11-27T19:02:11.171Z",
  "version": 1
}
```

The write uses the condition `attribute_not_exists(pk)`. Because the table is strongly consistent across
Regions, exactly one write can succeed, even if the two copies of the request arrived in `us-east-1` and
`us-west-2`. The loser of the race receives a condition failure, reads the item with a strongly
consistent read, and then:

- If `request_hash` differs, the merchant reused a key for a different request. Corvane returns an error
  instead of guessing.
- If the state is final (`authorized`, `declined`), Corvane returns the stored result.
- If the state is still `authorizing`, Corvane returns "in progress" and the merchant receives the final
  result by webhook or by polling.

### The write-ahead rule

Notice that the fence item is written with state `authorizing` and the network trace number **before**
the request is sent to the network. This is the most important ordering rule on the acquiring side:

> Record that you are about to do something irreversible before you do it.

If the payment service crashes after sending the request but before recording the answer, the record
shows a payment in `authorizing` with a known trace number. A recovery process (running every few
seconds in each cell) finds payments stuck in `authorizing` for longer than the network timeout, marks
them `unknown`, and sends a **reversal** — an ISO 8583 message (type 0400) asking the network to cancel
that trace number's authorization. Without the write-ahead record, the crash would leave a hold on
Priya's card that Corvane did not know about.

### The path, end to end

```mermaid
sequenceDiagram
    autonumber
    participant M as Lindqvist Outdoor
    participant G as Envoy gateway
    participant P as Payment service, cell acq-us-13
    participant F as Fence table, strong consistency
    participant R as Fraud service
    participant V as Vault and network adapter, CDE
    participant N as Visa
    M->>G: POST /v1/payments with idempotency key
    G->>P: Authenticated request, merchant 13
    par Fence and document
        P->>F: Conditional put, state authorizing, trace 418822
        F-->>P: Accepted
    and
        P->>P: Write payment document, eventual consistency table
    end
    P->>R: Score payment, token, amount, device, merchant
    R-->>P: Score 0.07, allow
    P->>V: Authorize token for 129.00 via PrivateLink
    V->>V: Detokenize inside enclave, build ISO 8583 0100
    V->>N: 0100 over Direct Connect
    N-->>V: 0110 approved, auth code 61HJ2K
    V-->>P: Approved, auth code, network transaction ID
    P->>F: Update state authorized, conditional on version 1
    F-->>P: Accepted
    P-->>G: 200 payment authorized
    G-->>M: 200 payment authorized
    Note over P,F: The fence table's stream carries the change to MSK for ledger, webhooks, lake
```

### The latency budget

Corvane's own processing has 150 ms at p99. A first version of the path made three strongly consistent
writes: create the fence, then mark it "sent to network", then record the outcome. Here is that budget:

| Step | p99 budget, first version | p99 budget, final version |
|---|---|---|
| Global Accelerator, ALB, TLS on a reused connection, Envoy | 8 ms | 8 ms |
| Authentication and request validation | 3 ms | 3 ms |
| Cell routing | 1 ms | 1 ms |
| Create fence (strongly consistent write) | 25 ms | 25 ms, with state `authorizing` in the same write |
| Mark "sent to network" (strongly consistent write) | 25 ms | removed |
| Fraud scoring | 30 ms | 30 ms |
| Vault detokenization and ISO message build | 10 ms | 10 ms |
| Routing decision and message authentication | 5 ms | 5 ms |
| Record outcome (strongly consistent write) | 25 ms | 25 ms |
| Spare | 18 ms | 43 ms |
| **Total** | **150 ms** | **150 ms** |

The first version fits, but with only 18 ms spare, and the three strongly consistent writes consume half
the budget. The improvement is to notice that "fence created" and "about to send" can be the same fact:
the fence is written with state `authorizing` and the trace number already allocated, so one write does
both jobs. That recovers 25 ms. The payment document (the larger, 4 KB record with metadata) is written
in parallel with the fence to a table with eventual consistency, which costs about 5 ms locally and adds
nothing to the critical path.

For a merchant whose request lands in `us-west-2`, each strongly consistent write costs about 55 ms
instead of 25 ms, because the nearest other replica is 50 ms away (Part 4). Two such writes add 60 ms
and the budget is exceeded. Corvane accepts this for the roughly 15% of US traffic that enters in the
west, rather than sending western merchants' traffic east (which would add a cross-country round trip to
every request anyway). The SLO is measured separately for western traffic.

### When the network does not answer: the timeout problem

The network adapter waits for the network's response for up to the network's own timeout (several
seconds). If the timeout expires, or the connection drops after the request was sent:

1. The adapter returns "no response" to the payment service.
2. The payment service updates the fence to `unknown`, and returns a response telling the merchant the
   outcome is pending.
3. The adapter sends a **reversal** for the trace number. If the issuer had approved, the reversal
   releases the hold; if the issuer never received the request, the reversal is harmless.
4. When the reversal is acknowledged, the payment moves to `reversed` and the merchant receives a
   webhook. The merchant can retry with a new idempotency key.

Why not just retry the authorization? Because if the first request did reach the issuer and was
approved, a retry creates a second hold on Priya's card. The reversal-first approach always leaves
Priya with at most one hold.

At Corvane's scale, timeouts are not rare. If 0.02% of authorizations time out, that is
108,000,000 × 0.0002 = **21,600 unknown payments a day** on the acquiring side, each of which must be
resolved automatically.

### Routing a payment to a network

Most cards belong to exactly one network, identified from the card's **BIN** (bank identification
number — the first six to eight digits) using the BIN table every pod holds in memory. Three cases need
real routing decisions:

- **US debit cards** must, by regulation, be usable on at least two unaffiliated networks. The
  merchant's acquirer may choose which, so Corvane routes each eligible debit payment to the network with
  the lowest cost that supports the transaction type, subject to an approval-rate floor per network.
- **Network tokens.** If the stored card also has a network token (a token issued by Visa or Mastercard
  that replaces the card number in transactions, Part 14), Corvane sends the token, because issuers
  approve token transactions at a higher rate and the token stays valid when the physical card is
  reissued.
- **Retries after soft declines.** Some declines ("try again later") may be retried; others ("stolen
  card") must not be. Networks cap how often a merchant may retry the same card, and Corvane enforces the
  cap centrally.

### In-person payments

Card terminals add two cryptographic steps, both performed in the network adapter with **AWS Payment
Cryptography** (Part 15): the terminal encrypts card data with a key unique to each transaction (a
scheme called DUKPT), which the adapter decrypts; and if the cardholder enters a PIN, the encrypted PIN
block is **translated** from the terminal's key to the key Corvane shares with the network, without the
PIN ever appearing in clear text outside the hardware security module.

### 3-D Secure and the paused payment

In the EU, the second Payment Services Directive (PSD2) requires **strong customer authentication** for
most online payments: the cardholder must prove who they are, typically in their bank's app. The
protocol for this is **EMV 3-D Secure**. When it applies, the payment pauses in a state
`requires_action`, the cardholder's browser is sent to the issuer's authentication page, and the payment
resumes when the result comes back — possibly minutes later, possibly never. The 3-D Secure server that
speaks this protocol is bought from a specialist vendor (Part 31), because it must be certified by
EMVCo and every network. On AWS, the paused payment is just another state in the fence and document
tables, and an EventBridge Scheduler timer cancels it if the cardholder never returns.

---

## Part 10 — The issuing authorization path, step by step

Now the same $129.00 arrives at the other side of Corvane: Visa has routed it to Corvane Card, because
Priya's card number starts with one of Corvane Card's BINs.

### What arrives: an ISO 8583 message

Networks send authorization requests as **ISO 8583** messages — a compact binary format from the 1980s
where each message has a type and a set of numbered **data elements**. The ones that matter for the
decision:

| Data element | Name | Example in Priya's purchase | Used for |
|---|---|---|---|
| MTI | Message type indicator | `0100` (authorization request) | Which handler runs |
| DE 2 | Primary account number (PAN) | Priya's card number | Finding the card |
| DE 3 | Processing code | Purchase | Transaction type |
| DE 4 | Amount | 000000012900 | Amount in cents |
| DE 11 | System trace audit number | 418822 | Matching responses and reversals |
| DE 14 | Expiry date | 2911 | Card validity |
| DE 18 | Merchant category code (MCC) | 5699 (clothing) | Controls, fraud, rewards |
| DE 22 | Point-of-service entry mode | E-commerce | Which checks apply |
| DE 37 | Retrieval reference number | 633119418822 | Later matching with clearing |
| DE 43 | Merchant name and location | LINDQVIST OUTDOOR, PORTLAND OR | Statements, notifications, fraud |
| DE 48 or network-specific field | Additional data, including the card security code (CVV2) | Encrypted CVV2 | Card-not-present verification |
| DE 52 | PIN block | (absent online) | PIN verification at ATMs and terminals |
| DE 55 | Chip data, including the **ARQC** | (absent online) | Chip card authentication |

Two of these need definitions. The **CVV2** is the three-digit code printed on the card; Corvane Card
verifies it by recomputing it from the card number and expiry under a secret key. The **ARQC**
(authorization request cryptogram) is a value the chip on a physical card computes for each transaction
using a key only the chip and the issuer know; verifying it proves the physical card was present.

### The path, end to end

```mermaid
sequenceDiagram
    autonumber
    participant N as Visa equipment in colocation
    participant GW as Issuing gateway, EC2, CDE
    participant CI as card_index table
    participant APC as AWS Payment Cryptography
    participant D as Decision service, cell iss-us-07
    participant FR as Fraud service
    participant OTB as Account table, strong consistency
    N->>GW: 0100 over Direct Connect, via NLB
    GW->>GW: Parse, compute keyed hash of PAN
    GW->>CI: Get card by hash
    CI-->>GW: card c_77K2, account a_07_5520, cell iss-us-07
    GW->>APC: Verify CVV2 for this card
    APC-->>GW: Valid
    GW->>D: Decide, card token, account, amount, MCC, merchant, no PAN
    D->>D: Card status, cardholder controls, product rules
    D->>FR: Score
    FR-->>D: 0.03, allow
    D->>OTB: Conditional update, hold 129.00 if available is enough
    OTB-->>D: Accepted, available now 3962.50
    D-->>GW: Approve, response code 00
    GW-->>N: 0110 approved, auth code 61HJ2K
    Note over D,OTB: The account table's stream publishes the hold to MSK for notifications, ledger, lake
```

Notice where the card number goes. It enters the issuing gateway, which runs in the CDE. The gateway
does everything that needs the card number itself — the lookup by keyed hash, and the cryptographic
verification — and then sends the decision service only the card's internal identifier. The decision
service, which holds all the business logic and changes most often, is outside PCI DSS scope.

### The budget

| Step | p99 budget |
|---|---|
| ISO 8583 parse and validation | 1 ms |
| Card lookup by keyed hash (DynamoDB, local Region, eventually consistent read) | 5 ms |
| Card security verification (CVV2, or ARQC plus generating the response cryptogram) | 10 ms |
| Card status, controls, product rules (all in memory or from the cached card record) | 3 ms |
| Fraud scoring | 30 ms |
| Available-credit conditional update (strongly consistent write, eastern pair) | 25 ms |
| Response build and send | 1 ms |
| Spare | 25 ms |
| **Total** | **100 ms** |

When one eastern Region is lost, the strongly consistent write must be acknowledged by `us-west-2`, and
its cost rises from about 25 ms to about 75 ms. The total rises to about 150 ms, which is the degraded
target Part 2 set. This is the price of losing a Region, and it is paid in latency rather than in
declined purchases.

### The available-credit item, and one write that does everything

Priya's **open-to-buy** — the credit still available to spend — is the account's credit limit minus its posted balance
minus the holds for authorizations not yet posted. Corvane Card keeps all three in a single item in the
strongly consistent account table:

```json
{
  "pk": "ACCT#a_07_5520",
  "credit_limit_cents": 800000,
  "posted_balance_cents": 387650,
  "available_cents": 409150,
  "holds": {
    "visa:633118100245": { "amount_cents": 3200, "mcc": "5814", "expires": "2026-12-03T08:15:40Z" }
  },
  "version": 4821
}
```

This is the item just before the jacket purchase. The arithmetic: a limit of $8,000.00, minus a posted
balance of $3,876.50, minus one open hold of $32.00 from a lunch yesterday, leaves $4,091.50 available.

The authorization is one `UpdateItem` call:

- **Update:** `SET available_cents = available_cents - :amt, holds.#auth = :hold, version = version + :one`
- **Condition:** `available_cents >= :amt AND attribute_not_exists(holds.#auth)`

After the write, `available_cents` is 396250 ($3,962.50), the holds map has a second entry keyed
`visa:633119418822` for $129.00, and the version is 4822.

That single write does three jobs atomically. It checks that Priya has enough credit; it places the
hold; and it is **idempotent**, because the hold is keyed by the network's identifier for this
authorization (`visa:` plus the retrieval reference number). If Visa resends the same request — which
networks do when they suspect a message was lost — the condition `attribute_not_exists(holds.#auth)`
fails, and the decision service reads the item and returns the same approval instead of placing a second
hold.

Why keep holds inside the account item rather than as separate items? Because the strongly consistent
table does not support transactions across items (Part 11). Placing a hold and reducing the available
amount must happen together, so they must be in the same item. A consumer account rarely has more than a
few dozen open holds, and each is about 120 bytes, far below DynamoDB's 400 KB item limit.

### The other message types

Authorization requests are only one of the messages an issuer must handle. Each has its own rule for the
account item:

| Message | What it means | Effect on the account item |
|---|---|---|
| `0100` authorization request | Approve or decline this purchase | Conditional hold, as above |
| `0100` incremental authorization | A hotel or car rental increases an existing hold | Add to the existing hold, conditional on available credit |
| `0100` account verification (zero amount) | A merchant checks the card is valid before storing it | No hold; card checks only |
| `0120` authorization advice | The network approved on Corvane's behalf while Corvane was unreachable (stand-in) | Apply the hold **unconditionally**, even if available goes negative — the network has already approved, and the purchase happened |
| `0400` / `0420` reversal | Cancel an earlier authorization, fully or partly | Remove or reduce the hold, idempotently |
| Token provisioning request | Priya is adding the card to a phone wallet | Approve, decline or require extra verification |
| `0800` network management | Sign-on, heartbeat echo, key exchange | Handled by the gateway, never reaches a cell |

### Holds that expire

A hold that is never followed by a clearing record must eventually be released, or Priya's available
credit shrinks forever. Network rules set how long an authorization stays valid — commonly about a week,
longer for hotels and car rental. Because the strongly consistent table cannot expire items
automatically (Part 11), each issuing cell runs a **hold sweeper** every hour. It reads an index of holds
by expiry date (kept in a separate, eventually consistent table written from the account table's
stream) and releases expired holds with the same conditional, idempotent update. With 39 million
postings a day and roughly 3% of approvals never cleared, the sweeper releases about
43.2 million × 0.93 × 0.03 ≈ **1.2 million holds a day**, about 50,000 an hour across 16 cells.

### Stand-in processing

If Corvane Card does not answer within the network's time limit, or if its connections are down, the
network itself decides, using parameters Corvane Card has configured with the network in advance (for
example: approve purchases up to $250 for cards in good standing; decline cash withdrawals). This is
called **stand-in processing**. Visa's version is known as STIP. Afterwards, the network sends an advice
(`0120`) for every stand-in decision, and Corvane Card applies them unconditionally, as in the table
above.

Stand-in is the last line of defence, and it is not free: its decisions are cruder than Corvane's own,
so it approves some fraud and declines some good customers. Part 27 compares it with Corvane's own
fallback mode and derives the exposure.

### The hard case: one account shared by thousands of cards

Consumer accounts receive at most a few authorizations a minute. Commercial programmes are different.
Imagine a freight company, **Brightline Freight**, with 4,000 fuel cards sharing one $2,000,000 account
limit. At 06:00, when trucks fuel up, the account receives 300 authorizations per second. Every one of
them conditionally updates the same item. Writes to a single item are serialised, and each takes about
25 ms of cross-Region coordination, so the item cannot accept anywhere near 300 conditional writes per
second; requests queue, latency climbs, and the account becomes a bottleneck.

The solution is to split the account's available credit into **buckets**: 16 items, each holding a
sixteenth of the available amount. An authorization picks a bucket by hashing the card number, so each
bucket sees about 300 ÷ 16 ≈ 19 writes per second. When a bucket runs low, a rebalancer moves credit
from fuller buckets. Because the table has no transactions, a move is recorded in a separate transfer
item first, then applied to the two buckets, each step conditional and idempotent, so a crash mid-move
never creates or destroys credit. The cost is that an authorization can be declined by an empty bucket
while other buckets still have credit; the rebalancer and a retry against a second bucket make that rare.
Only accounts that need it are bucketed — about 3,000 commercial accounts out of 64 million.

---

## Part 11 — Choosing the store for money-critical state

### What must be strongly consistent, and what need not be

Very little of Corvane's data needs strong consistency across Regions. The rule is simple: **state needs
strong consistency if two Regions acting on stale copies of it could each make a decision that is
individually correct and jointly wrong.**

| State | Two Regions acting on stale copies could… | Needs cross-Region strong consistency? |
|---|---|---|
| Idempotency fences | …both authorize the same payment | **Yes** |
| Payment state (authorizing, authorized, captured) | …both capture, or capture and void | **Yes** |
| Available credit and holds | …both approve against the same remaining credit | **Yes** |
| Card status (active, locked) | …approve on a card locked one second ago | No: one second of lag is acceptable risk |
| Payment documents (metadata, descriptions) | …show slightly old metadata | No |
| Fraud features (counts of recent transactions) | …score with a count one or two lower | No: features are approximations anyway |
| Merchant configuration | …apply a setting a second late | No |

### What goes wrong with eventual consistency

Take Priya's available credit of $4,091.50 and two authorizations of $3,000 arriving at the same instant —
one routed to `us-east-1`, one to `us-east-2`. (This happens: a cloned card used in two places, or two
large legitimate purchases.)

With an **eventually consistent** global table, each Region reads $4,091.50, each sees enough credit,
each approves, and each writes $1,091.50. Replication later reconciles the two writes by keeping the most
recent one (**last writer wins**), and the account shows $1,091.50 available. But $6,000 was approved
against $4,091.50 of credit: $1,908.50 of over-limit exposure, and no record anywhere that it happened.

With a **strongly consistent** table, both conditional writes cannot succeed. One wins; the other's
condition fails on the updated value ($1,091.50 is less than $3,000), and that authorization is declined.

### The options

| | A. Aurora PostgreSQL, home Region per cell, Global Database | B. Aurora DSQL, multi-Region | C. DynamoDB global tables, multi-Region strong consistency (MRSC) | D. Asynchronous active-active (DynamoDB eventual consistency, MemoryDB Multi-Region) | E. CockroachDB on EC2 (non-AWS) |
|---|---|---|---|---|---|
| Consistency across Regions | Strong within the writer Region; asynchronous to the secondary | Strong | Strong | Eventual, last writer wins | Strong |
| Data loss when a Region fails | Up to replication lag (typically under 1 s) | None | None | Up to replication lag | None |
| Write latency (US eastern pair) | Local, about 3–5 ms | At least two cross-Region round trips at commit | At least one cross-Region round trip | Local | At least one cross-Region round trip |
| Behaviour when the writer's Region fails | Failover promotes the secondary; seconds to a minute | Survivors keep writing | Survivors keep writing | Survivors keep writing | Survivors keep writing |
| Multi-row transactions | Yes | Yes, optimistic concurrency | **No** — single-item conditional writes only | Within one Region only | Yes |
| Members required | 2 Regions | 2 Regions plus a witness | Exactly 3 (3 replicas, or 2 and a witness) | 2 or more | 3 or more |
| Operating effort | Medium | Low | Low | Low | High: Corvane runs it |
| Fits India's two-Region constraint | **Yes** | No | No | Yes, but unsafe for money | Only with a third Indian site |

### How multi-Region strong consistency behaves, and its limits

**DynamoDB multi-Region strong consistency** (generally available since June 2025) replicates each
write synchronously to at least one other Region before acknowledging it, so a strongly consistent read
in any Region returns the latest acknowledged value. The members must be exactly three Regions from the
same Region set: three full replicas, or two replicas and a witness. If a Region becomes isolated, it can
still serve eventually consistent reads, but its writes fail — which is precisely the behaviour you want
for money: an isolated Region refuses to approve against credit it cannot coordinate.

The limitations shape Corvane's data model directly:

| Limitation | Consequence in Corvane's design |
|---|---|
| No transactions (`TransactWriteItems` is rejected) | Every atomic decision fits in one item: the fence, the account with its holds, the bucket (Part 10) |
| No time-to-live expiry | Hold sweeper and fence clean-up jobs (Part 10) |
| Consistency mode cannot be changed after creation, and a non-empty table cannot be converted | Tables are created in this mode from day one; changing the model means a new table and a migration |
| No replication-latency metric | Corvane measures write latency per Region pair itself and alarms on it |
| Streams are optional on each replica and each replica produces identical records | The event relay must read from exactly one replica per cell, or downstream must deduplicate (Part 13) |

### How the write latency was measured

Published guidance tells you the shape of the latency; only measurement tells you the number. Corvane
ran a two-week test of single-item conditional updates against each option from application pods in each
Region. The results below are Corvane's illustrative measurements, not AWS figures; the point is their
relative size, which follows directly from the round-trip times in Part 4.

| Option and origin Region | p50 | p99 |
|---|---|---|
| DynamoDB MRSC, from `us-east-1` | 14 ms | 22 ms |
| DynamoDB MRSC, from `us-east-2` | 14 ms | 23 ms |
| DynamoDB MRSC, from `us-west-2` | 52 ms | 61 ms |
| DynamoDB MRSC, from `us-east-1` with `us-east-2` unavailable | 69 ms | 78 ms |
| Aurora DSQL single-row commit, from `us-east-1` | 25 ms | 36 ms |
| Aurora PostgreSQL local commit (option A, writer Region) | 3 ms | 5 ms |
| DynamoDB eventual-consistency table, local write | 4 ms | 7 ms |

### The decision

- **United States and European Union: option C, DynamoDB MRSC.** It gives zero data loss across Regions
  and keeps writing when any one Region fails, with the lowest strongly consistent write latency. Its
  missing transactions are acceptable because every money-critical decision in Corvane was designed to be
  a single-item conditional write.
- **India: option A, Aurora PostgreSQL with Global Database,** because the residency rule leaves only two
  Regions. The non-zero data-loss window is closed by reconciliation, as Part 4 described.
- **Option B, Aurora DSQL, is the documented alternative.** If Corvane needed a hold and a ledger entry
  written atomically, or any other multi-row invariant across Regions, DSQL would be the choice, at the
  cost of a slower commit and of retries when concurrent transactions conflict on a busy account.
- **Option D is ruled out for money state** for the reason shown above, and **option E** is ruled out
  because it adds a distributed database for Corvane to operate when an AWS-managed equivalent exists.
  Option D's technologies are still used — for fraud features and rate limits, which tolerate lag.

The general method, which you can reuse:

```mermaid
flowchart TD
    Q1{"Can two Regions acting on<br/>stale copies make a jointly<br/>wrong money decision?"} -->|No| EC["Eventually consistent global table<br/>or regional store with replication"]
    Q1 -->|Yes| Q2{"Does the jurisdiction allow<br/>three Regions, or two plus<br/>a witness, inside it?"}
    Q2 -->|No| HR["Home Region per cell,<br/>Aurora Global Database,<br/>reconcile the failover gap"]
    Q2 -->|Yes| Q3{"Does the decision need<br/>several rows changed atomically?"}
    Q3 -->|No| MRSC["DynamoDB multi-Region<br/>strong consistency,<br/>one conditional write"]
    Q3 -->|Yes| DSQL["Aurora DSQL multi-Region,<br/>optimistic transactions"]
```

---

## Part 12 — The ledger: double-entry bookkeeping on Aurora PostgreSQL

### What a ledger is, and why balances are not stored as numbers

A **ledger** is the authoritative record of every movement of money. Corvane's ledger uses
**double-entry bookkeeping**, the method accountants have used for centuries, because it makes a whole
class of errors impossible to hide:

- Money is held in **ledger accounts** — not customer accounts, but named buckets such as "Lindqvist
  Outdoor's balance", "Corvane's fee revenue", "amount owed to us by Visa", "Priya's card balance".
- Every movement is a **journal transaction** made of two or more **entries**. Each entry adds an amount
  to one ledger account as a **debit** or a **credit**.
- **In every journal transaction, total debits equal total credits.** Money is never created or
  destroyed; it only moves between accounts. If a bug writes one side of a movement and not the other,
  the books no longer balance, and the imbalance is detectable by a simple sum.

Here is the capture of Priya's jacket in Corvane Payments' ledger (cell `acq-us-13`):

| Journal transaction | Ledger account | Debit | Credit |
|---|---|---|---|
| `jt_capture_pay_13_Qx81Rz7Lw2` | Receivable from Visa | 129.00 | |
| | Lindqvist Outdoor — pending balance | | 124.96 |
| | Corvane fee revenue | | 4.04 |
| `jt_cost_pay_13_Qx81Rz7Lw2` | Interchange and network fee expense | 2.60 | |
| | Receivable from Visa | | 2.60 |

Debits 129.00 + 2.60 = 131.60; credits 124.96 + 4.04 + 2.60 = 131.60. Balanced. (The second journal
transaction records that Visa will pay Corvane $2.60 less than the ticket — the $2.42 interchange plus
$0.18 of network fees from Part 0 — so the receivable from Visa nets to $126.40.)

A **balance** is not a stored number that gets updated. It is the sum of all entries in an account. In
practice a stored balance is kept for speed, but it is a **projection** — a value calculated from the
entries — that can always be recomputed and checked.

### Why Aurora PostgreSQL

The ledger has different needs from the authorization state:

| Need | Why | What it rules in or out |
|---|---|---|
| Multi-row atomic writes | A journal transaction's entries must all be written or none | Rules out DynamoDB MRSC (no transactions) |
| Database-enforced invariants | Debits must equal credits; entries must reference real accounts | Favours a relational database with constraints |
| SQL for reconciliation and audit | Finance and auditors query the ledger in SQL | Favours PostgreSQL |
| Not on the synchronous authorization path | Postings come from events, seconds later | Cross-Region synchronous writes are not needed |
| Seven-year retention and tamper evidence | Regulation and audit | Needs immutability and a verifiable history |

The ledger is written from the event log, not from the authorization path, so it does not need
cross-Region strong consistency. It needs a single correct writer per cell, fast local commits, and a
way to recover cleanly after a Region failure. That is **Amazon Aurora PostgreSQL**:

- Aurora replaces PostgreSQL's storage layer with a distributed one that keeps six copies of the data
  across three AZs, so the loss of an AZ costs no data and little time.
- **Aurora I/O-Optimized** pricing charges more for instances and storage but nothing per I/O
  operation. A ledger is write-heavy, and I/O charges on the standard configuration would dominate the
  bill; Corvane's measurements put the break-even well below its I/O rate.
- **Aurora Global Database** replicates each cell's ledger to a secondary cluster in another Region of
  the geography, typically with under one second of lag, and supports both a planned **switchover** (no
  data loss) and an unplanned **failover**.

**Amazon QLDB** was once the obvious AWS answer for a ledger. It reached end of support on 31 July 2025,
and AWS's own migration guidance points to Aurora PostgreSQL. Corvane rebuilds the one property QLDB
provided that PostgreSQL does not — cryptographic verification of history — as described below.

### The schema

```sql
CREATE TABLE ledger_account (
    account_id      text PRIMARY KEY,           -- 'mer_13_7Hk29PqA:pending'
    owner_type      text NOT NULL,              -- merchant, cardholder, corvane, network
    currency        char(3) NOT NULL,
    normal_side     text NOT NULL CHECK (normal_side IN ('debit','credit')),
    created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE journal_transaction (
    jt_id           text PRIMARY KEY,           -- 'jt_capture_pay_13_Qx81Rz7Lw2'
    source_event_id text NOT NULL,              -- the MSK event that caused it
    posting_rule    text NOT NULL,              -- 'acq.capture.v3'
    effective_date  date NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    prev_hash       bytea NOT NULL,
    row_hash        bytea NOT NULL,
    UNIQUE (source_event_id, posting_rule)      -- idempotent posting
);

CREATE TABLE entry (
    jt_id           text NOT NULL REFERENCES journal_transaction,
    line_no         smallint NOT NULL,
    account_id      text NOT NULL REFERENCES ledger_account,
    side            text NOT NULL CHECK (side IN ('debit','credit')),
    amount_minor    bigint NOT NULL CHECK (amount_minor > 0),
    PRIMARY KEY (jt_id, line_no)
) PARTITION BY RANGE (effective_date);         -- monthly partitions
```

Four design choices in this schema carry most of the correctness:

1. **`amount_minor bigint`.** Amounts are integers in the currency's smallest unit. A `bigint` holds
   over 92 quadrillion cents, so overflow is not a concern.
2. **`UNIQUE (source_event_id, posting_rule)`.** The ledger poster consumes events at least once —
   sometimes twice, after a retry or a failover. The second attempt to post the same event under the same
   rule fails on this constraint and is treated as "already done". Posting is therefore **idempotent**,
   which is what allows the ledger to be rebuilt by replaying events.
3. **Balanced transactions are enforced in the database.** A deferred constraint trigger, run at commit,
   sums each journal transaction's entries by side and rejects the commit if debits differ from credits.
   The application also checks, but the database is the last line of defence.
4. **No updates or deletes.** The application's database role is granted `INSERT` and `SELECT` only.
   A mistake is corrected by a new, reversing journal transaction, so the history shows both the mistake
   and its correction.

### Making history tamper-evident

An append-only grant stops the application from changing history. It does not stop a database
administrator, or an attacker with administrator credentials, from editing rows directly. Regulators and
auditors want evidence that history has not been altered. Corvane provides it with a **hash chain**:

- Each journal transaction stores `row_hash = SHA-256(prev_hash || canonical form of the transaction and
  its entries)`, where `prev_hash` is the previous transaction's `row_hash` in that cell. Changing any old
  transaction changes its hash, which no longer matches the `prev_hash` stored in the next one.
- Every hour, each cell's latest `row_hash` (the **digest**) is signed with an asymmetric **AWS KMS**
  key and written to an S3 bucket in the separate `evidence-vault` account, with **S3 Object Lock** in
  compliance mode. Object Lock in compliance mode makes an object impossible to delete or overwrite by
  anyone, including the account's root user, until its retention date — here, ten years.
- An independent verifier job recomputes the chain from the entries every day and compares it with the
  locked digests. A mismatch is a security incident.

The chain is per cell, so its writes are serialised within each cell's ledger, at up to 2,533 journal
transactions' worth of entries per second at the design point. The hash is computed in the posting
transaction itself and costs microseconds.

### Hot accounts in the ledger

Some ledger accounts receive many postings per second: Corvane's fee revenue account in a busy cell, or
Aurelia Sneakers' pending balance during a launch. If every posting also updated a stored balance row,
those rows would become **hot rows** — rows locked so often that transactions queue behind each other.

Corvane avoids this in two ways:

- **High-volume accounts are split into sub-accounts** (`corvane:fee_revenue:00` to `:15`), chosen by
  hash of the journal transaction. The true balance is the sum of the sub-accounts.
- **Stored balances are snapshots.** A balance is the latest snapshot plus the sum of entries since that
  snapshot. Snapshots are taken every few minutes by a background job, so no posting transaction ever
  updates a balance row.

### Sizing each cell's ledger

From Part 5, the busiest cells (US acquiring) post up to 2,533 entries per second at the design point. A
typical journal transaction has 2–4 entries, so that is roughly 800 commits per second, each inserting a
handful of rows. A `db.r7g.2xlarge` writer (8 vCPUs, 64 GiB of memory) handles this with room to spare;
Corvane runs `db.r7g.4xlarge` writers to keep CPU under 40% at the design point.

Storage per cell: US acquiring entries per year are 257.6 billion × 0.62 ≈ 159.7 billion; divided among 24
cells, 6.7 billion entries per cell per year; at 400 bytes each, about **2.7 TB per cell per year**.
Corvane keeps 24 months online (about 5.3 TB per cell) and moves older monthly partitions to the data
lake (Part 23), where they remain queryable and are retained for ten years.

Each cell's Aurora cluster has: a writer and one reader in the primary Region (in different AZs), and a
Global Database secondary cluster with one instance in another Region of the geography. Readers serve
reporting and reconciliation queries, so they never slow the writer.

### What happens to the ledger when a Region fails

Suppose `us-east-2` fails, and eight of the twenty-four US acquiring cells have their ledger writers
there.

1. Authorizations continue in the other two Regions; the money-state store loses nothing (Part 11).
2. The ledger posters for those eight cells stop, because their writers are gone. Events accumulate in
   MSK. **No authorization depends on posting**, so customers notice nothing.
3. The Region-switch plan (Part 26) runs **Aurora Global Database failover** for the eight cells,
   promoting their secondaries in `us-east-1` and `us-west-2`. This takes about a minute per cell, run in
   parallel.
4. The new writers may be missing the last second or so of postings. The posters resume from the
   **last event offset the new writer actually contains** — they read the highest `source_event_id` per
   partition from the promoted database, not from the consumer's own saved position — and replay forward.
   The unique constraint makes any overlap harmless.
5. The daily ledger-versus-money-state reconciliation (Part 18) confirms that every authorization and
   capture recorded in the strongly consistent store has its journal transactions.

The ledger's effective RPO is therefore zero even though its replication is asynchronous, because the
events it is built from survived. That is principle 3 from Part 2 at work.

### When to choose something else

- **Aurora PostgreSQL Limitless Database** shards a single logical PostgreSQL database across many
  instances. It would let Corvane run one logical ledger instead of 56. Corvane prefers per-cell clusters
  because they are independent failure domains, which a single sharded database is not; a company
  without cells could reasonably choose Limitless.
- **Aurora DSQL** would give an active-active ledger across Regions. Corvane does not need it, because
  the ledger is not on the synchronous path, and DSQL's optimistic concurrency would cause retries on hot
  accounts.
- **A purpose-built ledger product** (open-source ledger databases designed for double-entry
  accounting) offers very high throughput on a single cluster. It is worth evaluating; Corvane chose a
  database every engineer and auditor already understands.

---

## Part 13 — The event backbone: MSK, the outbox, and everything that listens

### Why an event log, and why Kafka

After the authorization path writes the fence or the account item, at least a dozen things must happen:
the ledger posts, the merchant gets a webhook, Priya gets a push notification, the fraud features update,
the data lake records it, the dispute system indexes it, and so on. If the authorization path called each
of them, it would be as slow as the slowest and as available as the least available.

Instead, every state change becomes an **event** in an append-only, ordered, replayable **log**, and each
consumer reads the log at its own pace. Corvane uses **Apache Kafka**, through **Amazon MSK** (Managed
Streaming for Apache Kafka), for the log. The `MessagingSystemsComparison.md` document compares Kafka
with SQS, NATS and Redpanda in depth; the properties that decided it here are:

| Property | Why Corvane needs it |
|---|---|
| Ordering per key | All events for one payment or one account arrive in order, so consumers never see "captured" before "authorized" |
| Retention and replay | A new consumer, or a consumer recovering from a bug, can reread days of history; the ledger can be rebuilt (Part 12) |
| Many independent consumers | Each consumer group tracks its own position; adding the fifteenth consumer costs the producer nothing |
| Throughput | 300 MB/s at the platform design point is routine for Kafka |
| Ecosystem | Managed Flink, Kafka Connect, Debezium, schema registries, and every data tool reads Kafka |

### MSK Express brokers

MSK offers two broker types. **Standard brokers** are Kafka as you know it, with storage you provision.
**Express brokers** (generally available since November 2024) are designed by AWS for higher throughput
per broker, faster scaling, and much faster recovery, with storage that is effectively unlimited and paid
for by use. AWS states up to three times the throughput per broker, up to twenty times faster scaling and
about 90% faster recovery than standard brokers. The recovery figure matters most to Corvane: when a
standard broker is replaced, it must copy its data from the surviving replicas, which can take hours for a
busy broker and loads the cluster while it happens.

Sizing a US Region's cluster: the US produces about 70% of the platform's events, so at the design point
about 0.7 × 300 = 210 MB/s. Normally each US Region produces a third of that; during a Region failure, a
half — **105 MB/s** of local production. Each Region also receives other Regions' events for consumers
that need the whole geography's view (Part 23), adding up to another 105 MB/s. So a US cluster must accept
about 210 MB/s at worst. AWS's sizing guidance gives roughly 62.5 MB/s of ingress per
`express.m7g.2xlarge` broker; Corvane runs **six** per US Region (375 MB/s), about 56% utilised at the
worst case.

Topic configuration follows the usual durable settings: replication factor 3 across three AZs,
`min.insync.replicas=2`, producers with `acks=all` and idempotence enabled (Appendix B).

### The main topics

| Topic | Key | Producers | Main consumers |
|---|---|---|---|
| `acq.payment.events` | `payment_id` | Payment relay | Ledger poster, webhooks, capture batcher, lake, search index |
| `iss.auth.events` | `account_id` | Account relay | Notifications, ledger, fraud features, lake, disputes |
| `iss.clearing.records` | `account_id` | Clearing parser | Posting service, rewards, reconciliation |
| `ledger.entries` | `ledger_account_id` | Debezium on each ledger | Reconciliation, finance warehouse, balance snapshots |
| `card.state.changes` | `card_id` | Card service | Issuing gateway caches, notifications |
| `fraud.decisions` | `payment_id` or `account_id` | Fraud service | Model monitoring, case management, lake |
| `webhook.requests` | `merchant_id` | Event router | Webhook dispatcher |

Partition counts follow from two limits: throughput per partition (Corvane keeps each partition under
about 2 MB/s) and consumer parallelism (each consumer group can use at most one consumer per partition).
US acquiring produces about 775 × 6 = 4,650 payment events per second on average, or 4,650 × 12 = 55,800
at the design point; at 1.2 KB each that is about 67 MB/s for the whole US, and about 34 MB/s in one Region
when it carries half the US load during a Region failure. At 2 MB/s per partition, `acq.payment.events`
needs at least 17 partitions for throughput; Corvane uses 96 so that the busiest consumers can scale to 96
instances.

### Getting events out without a dual write

The payment service must not write the fence and then separately publish to Kafka. If it crashes between
the two, the fence says "authorized" and no event exists — a **dual-write** problem. If it publishes first,
a crash leaves an event for an authorization that was never recorded.

The standard solution is the **transactional outbox**: write the event in the same atomic operation as the
state change, and let a separate process copy it to the log. Corvane's two kinds of store provide this in
different ways:

- **DynamoDB tables (fence, account, documents)** have **DynamoDB Streams**, an ordered, 24-hour log of
  every change to the table, produced by DynamoDB itself. Every write to the table is automatically an
  outbox entry. A small **relay** service in each cell reads the stream and produces to MSK.
- **The Aurora ledger** uses PostgreSQL logical replication. **Debezium**, an open-source change data
  capture connector, runs on **MSK Connect** (managed Kafka Connect), reads each ledger's replication
  stream, and publishes `ledger.entries`.

```mermaid
sequenceDiagram
    autonumber
    participant P as Payment service
    participant F as Fence table
    participant S as DynamoDB Streams
    participant R as Relay, one active per cell
    participant K as MSK acq.payment.events
    participant C as Consumers
    P->>F: Update state authorized
    F-->>P: Accepted
    F->>S: Change record, automatically, in order per item
    R->>S: Read new records
    R->>K: Produce with idempotent producer, key payment_id
    K-->>R: Acknowledged by 2 of 3 replicas
    R->>R: Checkpoint stream position
    C->>K: Ledger, webhooks, lake read independently
```

### A subtle problem: three replicas, three identical streams

The strongly consistent tables have three replicas, one per US Region, and if streams are enabled on each,
**each replica produces an identical stream of every change**. If a relay in every Region published its
local stream, every event would appear three times.

There are two ways out, and Corvane uses both, one as the safety net for the other:

1. **One active relay per cell.** Each cell's relay runs in all three Regions, but only the holder of a
   lease (a conditional item in a small strongly consistent table, renewed every two seconds) publishes.
   If the holder's Region fails, the lease expires and a relay in another Region takes over, resuming from
   that Region's replica of the stream at the last checkpoint recorded in the lease item.
2. **Every consumer deduplicates by event ID.** The takeover can republish a few seconds of events. Every
   event carries a unique ID derived from the item key and version, and every consumer is idempotent: the
   ledger by its unique constraint, the webhook dispatcher by a recent-IDs table, the lake by merge keys.

This is a general rule: **any process that takes over from another after a failure will repeat some
work, so every consumer must tolerate duplicates.** The design never tries to guarantee exactly-once
delivery across a failover; it makes duplicates harmless.

### Replicating events between Regions

**MSK Replicator** copies selected topics from one MSK cluster to others, asynchronously. Corvane
replicates each Region's topics to the other Regions of its geography, so that geography-wide consumers
(the data lake loader, reconciliation, the dispute index) can run in one Region and fail over to another
with the full history available. Replication lag is normally under a few seconds. Events never leave their
geography: EU topics replicate only between EU Regions.

### The rest of the messaging toolkit, and when each is used

MSK is the backbone, but not every message belongs on it. Corvane uses each AWS messaging service for
the job it fits:

| Service | What it is | Corvane's uses | Why not MSK for these |
|---|---|---|---|
| **Amazon SQS** | Managed queues; each message is processed and deleted | Webhook delivery attempts (with **fair queues**, which stop one merchant's backlog delaying others), statement render jobs, dead-letter queues for every consumer | Work queues need per-message acknowledgement, visibility timeouts and retries, not replay |
| **Amazon SNS** | Managed publish/subscribe fan-out | Fanning operational alerts to several queues; mobile push for the cardholder app | Simple fan-out to a few subscribers |
| **Amazon EventBridge** | Event bus with content-based routing across accounts and to SaaS targets | Low-volume business events between teams ("merchant onboarded", "card issued", "dispute opened"); AWS service events (Health, GuardDuty findings) to automation | Cross-account routing rules without running consumers; tens of events per second, not tens of thousands |
| **EventBridge Scheduler** | Millions of one-off or recurring timers | Dispute deadlines, payment-pause timeouts, cut-off triggers | Kafka has no timers |
| **Amazon Kinesis Data Streams** | Managed, sharded streams, serverless on-demand mode | Cardholder-app and dashboard telemetry (clickstream), which arrives from the internet in bursts and feeds analytics only | Keeps untrusted, high-cardinality client telemetry off the money backbone |
| **Amazon Data Firehose** | Managed delivery from streams to S3, Redshift, OpenSearch | Loading MSK topics and Kinesis telemetry into S3 Tables and OpenSearch | No code to run for straightforward delivery |
| **Amazon Managed Service for Apache Flink** | Managed stream processing | Fraud velocity features, real-time approval-rate monitoring, windowed aggregates (Part 16) | Stateful windowed computation over the log |
| **AWS Glue Schema Registry** | Versioned schemas for streaming data | Every topic's Avro or Protobuf schema, with backward-compatibility checks on registration | A producer cannot publish a breaking change |

### What happens when MSK is down

If a Region's MSK cluster is unavailable, **authorizations continue unaffected**, because no step in
either authorization path writes to MSK. The DynamoDB streams retain 24 hours of changes, so the relays
simply wait and catch up. The consumers — ledger, webhooks, notifications — fall behind; webhooks and
notifications are delayed, which merchants and cardholders notice, but no money decision is affected.
This is the payoff of keeping the log off the synchronous path: **a log outage becomes a delay, not an
outage.**

---

## Part 14 — The card vault and the PCI boundary

### What PCI DSS asks, and why scope is everything

The **Payment Card Industry Data Security Standard (PCI DSS)** is the security standard every company
that stores, processes or transmits card numbers must meet. Version 4.0.1 is current; the requirements
that were "future-dated" in version 4.0 became mandatory on 31 March 2025. Its roughly 250 requirements
apply to every system in the **cardholder data environment (CDE)** — every system that stores, processes
or transmits card numbers — and to every system connected to those.

The cost of PCI DSS grows with the number of systems in scope: each one needs hardened configuration,
quarterly scans, file-integrity monitoring, tightly controlled access, logging and annual assessment. If
all 400 of Corvane's services could see card numbers, all 400 would be in scope, and every engineer's
change would be a PCI change. The single most valuable security design decision is therefore to make
**card numbers visible to as few systems as possible** and replace them with tokens everywhere else.

### Tokens, and where card numbers exist

A **token** is a random identifier that stands in for a card number. It reveals nothing about the card
and cannot be reversed mathematically; only the vault can map it back. Corvane uses three kinds of value
for a card:

| Value | Example | Who can see it | Used for |
|---|---|---|---|
| The card number (PAN) | 16 digits | The vault, the network adapters, the issuing gateway — inside enclaves where possible | Sending to the network, verifying card security codes |
| **Token** | `tok_use1_4Fq9ZkL2mT8` | Any Corvane service, merchants | Referencing a stored card in every API and record |
| **Fingerprint** | `fp_8ZJ1…` | Any Corvane service | Recognising the same card across tokens and merchants, for fraud and deduplication |

The fingerprint is a keyed hash: HMAC-SHA-256 of the card number under a secret key held in the CDE. It is
the same for the same card every time, so fraud models can count how many merchants a card has been used
at, but it cannot be reversed without the key, and the key never leaves the CDE.

The last four digits and the BIN are not secret under PCI DSS and may be stored outside the CDE; they
appear on receipts and in the dashboard.

### How a card number enters without touching the merchant

```mermaid
sequenceDiagram
    autonumber
    participant B as Priya's browser
    participant LO as Lindqvist Outdoor's page
    participant CF as CloudFront js.corvane.com
    participant VI as Vault ingress, CDE, ALB and WAF
    participant VS as Vault service with Nitro Enclave
    participant KMS as AWS KMS
    participant VT as Vault table, DynamoDB
    LO->>CF: Page includes Corvane.js
    CF-->>B: Hosted card field frames
    B->>VI: Card number, expiry, CVV2 typed into Corvane's frame, sent over TLS
    VI->>VS: Forward to enclave over vsock
    VS->>KMS: Decrypt data key, with enclave attestation
    KMS-->>VS: Data key, only because attestation matches
    VS->>VS: Encrypt PAN, compute fingerprint, create token
    VS->>VT: Store token, ciphertext, fingerprint, BIN, last 4
    VS-->>B: tok_use1_4Fq9ZkL2mT8
    B->>LO: Token only
```

The merchant's page receives only the token. Lindqvist Outdoor stays almost entirely out of PCI DSS
scope, which is a large part of the value a PSP sells.

### Nitro Enclaves: keeping card numbers out of the host

An **AWS Nitro Enclave** is an isolated virtual machine carved out of an EC2 instance's own CPU and
memory, with no persistent storage, no network access, and no interactive access — not even for the
instance's root user. It talks to its parent instance only through a local socket (vsock). Crucially, it
can prove its identity to AWS KMS through **cryptographic attestation**: a signed document containing a
hash of the exact code running in the enclave.

Corvane's vault keys are KMS keys whose key policy allows `Decrypt` only when the request carries an
attestation document with the expected code hash (the `kms:RecipientAttestation:ImageSha384` condition).
The consequence: the data keys that protect card numbers can be decrypted only inside an enclave running
the reviewed vault code. An attacker with root access on the vault instances, or an engineer with
administrator access to the account, still cannot decrypt card numbers.

The vault's design in numbers:

- **Envelope encryption.** Each card number is encrypted with AES-256-GCM under a **data key**; the data
  key is itself encrypted by a KMS key and stored alongside. Calling KMS for every card would hit KMS
  request quotas at Corvane's rate, so each enclave caches a decrypted data key for up to five minutes or
  100,000 uses, whichever comes first, and rotates it.
- **Storage.** The vault table is a DynamoDB global table with eventual consistency, replicated within
  the geography. Corvane stores about 1.1 billion active tokens (cards saved by merchants and customers);
  at about 600 bytes each, about 660 GB per replica.
- **The Region-prefixed token.** A token created in `us-east-1` might be used in `us-west-2` less than a
  second later, before replication arrives. The token's prefix names its origin Region, so a vault that
  cannot find a token falls back to reading it from the origin Region's replica, over PrivateLink. This
  happens for a few hundredths of a percent of lookups.

### Why not AWS Payment Cryptography or CloudHSM for every card?

AWS offers two hardware-backed alternatives for the vault's encryption. Both were considered:

| Option | How it would work | Why it was not chosen for bulk card storage |
|---|---|---|
| **AWS Payment Cryptography** for every encrypt and decrypt | Each tokenization and each detokenization is an API call | It is priced per API call. Acquiring alone detokenizes about 39 billion times a year, which is 3.3 billion calls a month. Even at the lowest per-call tier after AWS's December 2025 price reduction, that is likely a six-figure monthly bill for an operation that envelope encryption does almost free. It is used instead for the payment-specific operations it exists for (Part 15). |
| **AWS CloudHSM** for every encrypt and decrypt | A cluster of dedicated HSMs per Region | Throughput must be provisioned in whole HSMs, and an HSM cluster becomes a capacity and availability dependency on the hottest path. Corvane would need many HSMs per Region to carry 7,650 detokenizations per second with headroom. |
| **KMS with envelope encryption inside Nitro Enclaves** (chosen) | KMS protects the data keys; the enclave does bulk encryption | KMS keys never leave FIPS 140-3 validated HSMs; per-card cost is negligible; the attestation condition gives stronger insider protection than either alternative |

### Network tokens and stored cards that stay current

Card networks offer their own tokens: **Visa Token Service** and **Mastercard Digital Enablement
Service**. A network token replaces the card number in authorizations for a particular merchant or wallet,
comes with a per-transaction cryptogram, and is updated automatically by the network when the card is
reissued. Issuers approve network-token transactions at measurably higher rates.

- **On the acquiring side**, Corvane requests a network token for every stored card and uses it in
  preference to the card number. The network token itself is also kept in the vault.
- **On the issuing side**, Corvane Card is the issuer the networks ask when Priya adds the card to a phone
  wallet: the network sends a provisioning request, and Corvane Card approves, declines, or asks for extra
  verification (a one-time code in the app). This runs through the issuing gateway like an authorization.
- **Account updater services** from the networks tell acquirers about reissued cards that do not have
  network tokens; Corvane processes their files nightly.

### What is in scope, counted

| In PCI DSS scope (the CDE) | Count |
|---|---|
| Hosted card fields (CloudFront distribution and its S3 origin) | 1 |
| Vault ingress, vault service and enclaves | 2 |
| Network adapters (acquiring) | 1 |
| Issuing gateway | 1 |
| Card-index and vault tables, KMS keys, Payment Cryptography keys | data stores, counted with their services |
| Card personalisation file service (sends card data to the card manufacturer) | 1 |
| **Total services with access to card numbers** | **6 of about 400** |

Everything else — payment, decision, fraud, ledger, back office, data platform — handles tokens,
fingerprints and last-four digits only, and is outside the CDE. Those systems are still "connected" to it
in the narrow sense that they call it through PrivateLink, so the connected systems' configuration
standards apply to the PrivateLink consumers, but not the full set of CDE requirements.

**Amazon Macie** checks that this boundary holds in practice: it continuously scans S3 buckets outside the
CDE for card numbers and alerts if it finds any — the most common way PCI scope leaks is a debug log or a
data export containing a card number. **CloudWatch Logs data protection policies** detect and mask card
numbers in logs at ingestion, as a second net.

---

## Part 15 — Cryptography and keys: KMS, CloudHSM, and Payment Cryptography

### Three AWS key services, three different jobs

| Service | What it is | Validated to | Corvane's uses |
|---|---|---|---|
| **AWS KMS** | Managed keys for general encryption, signing and MACs; keys never leave AWS's HSMs | FIPS 140-3 Level 3 | Envelope encryption for the vault, databases, S3, logs, backups; signing ledger digests; multi-Region keys for client-side encryption of replicated data |
| **AWS Payment Cryptography** | Managed payment HSM functions with an API: card verification values, PINs, EMV cryptograms, DUKPT, key exchange with networks | Runs on PCI PTS HSM certified hardware; AWS publishes PCI PIN and P2PE assessment evidence | Issuing: CVV and CVV2 verification, ARQC verification and ARPC generation, PIN verification and change. Acquiring: DUKPT decryption from terminals, PIN translation to network keys, message authentication with networks. Card issuance: generating card verification values and chip keys for personalisation |
| **AWS CloudHSM** | Single-tenant HSMs in your VPC that you control through standard interfaces (PKCS #11, JCE) | FIPS 140-3 Level 3 | Optional: a KMS custom key store, if a regulator or partner requires keys in HSMs under Corvane's sole control |

And outside AWS: traditional payment HSMs (for example Thales payShield), installed in a colocation facility
or bought as a hosted service, are the alternative if a network or a partner requires a function Payment
Cryptography does not offer. Corvane does not need one today.

### Why Payment Cryptography is the right tool for payment functions

Payment cryptography is a distinct discipline from general encryption. Issuers and acquirers must perform
specific operations defined by the networks and by ISO and ANSI standards, inside certified HSMs, with
keys that are exchanged with partners in specific formats. Before Payment Cryptography, the only option on
AWS was to rent a payment HSM in a data centre and connect it.

The issuing operations Corvane Card calls for each authorization, depending on the card's entry mode:

| Situation | Operation | API |
|---|---|---|
| Online purchase with CVV2 | Recompute and compare the card verification value | `VerifyCardValidationData` |
| Chip or contactless purchase | Verify the ARQC and generate the response cryptogram (ARPC) the card checks | `VerifyAuthRequestCryptogram` |
| ATM withdrawal or PIN at a terminal | Verify the PIN block against the PIN verification value | `VerifyPinData` |
| Cardholder sets a new PIN in the app | Generate a new PIN verification value from an encrypted PIN | `GeneratePinData` |

The acquiring operations in the network adapter:

| Situation | Operation | API |
|---|---|---|
| Terminal sends DUKPT-encrypted card data | Decrypt with the key derived for that transaction | `DecryptData` |
| Terminal sends a PIN block | Translate it from the terminal's DUKPT key to the network's PIN key without exposing the PIN | `TranslatePinData` |
| Messages to some networks need a MAC | Generate or verify a message authentication code | `GenerateMac`, `VerifyMac` |

### The key hierarchy

Payment keys are arranged in a hierarchy so that the most valuable keys are used least. Keys shared with a
partner are exchanged wrapped (encrypted) under a key-encryption key, in standard formats: **TR-34** to
establish the first key-encryption key using asymmetric cryptography, and **TR-31** key blocks for working
keys after that.

```mermaid
flowchart TD
    KEK["Key-encryption key with Visa<br/>exchanged once by TR-34"] --> ZPK["Zone PIN key with Visa<br/>TR-31 key block, rotated"]
    KEK --> ZMAK["Message authentication key with Visa"]
    IMK["Issuer master key for chip cryptograms<br/>per card range"] --> CMK["Per-card key derived for each<br/>transaction from the card number"]
    CVK["Card verification key pair<br/>per card range"] --> CVV["CVV, CVV2 and iCVV values"]
    PVK["PIN verification key"] --> PVV["PIN verification values"]
    BDK["Base derivation key for terminals"] --> DUKPT["Per-transaction terminal keys<br/>DUKPT"]
```

Each of these keys exists in Payment Cryptography in every Region that needs it. **Multi-Region key
replication** in Payment Cryptography lets Corvane create a key once in a primary Region and have read-only
replicas maintained automatically in the others; changes to the key's metadata are made only on the
primary. Before replication was available, issuers had to import the same key separately into each Region
— an error-prone ceremony.

### Cost, derived

Payment Cryptography charges a monthly amount per key and a tiered amount per API call. Corvane Card makes
one verification call for nearly every one of its 15.77 billion annual authorizations, which is about
1.3 billion calls a month — enough to reach the cheapest tier, so the bill is meaningful but proportionate
(somewhere between several tens of thousands and about a hundred thousand dollars a month at the tiered
rates after AWS's December 2025 reduction; check the current rate card before relying on a figure). Two design choices keep it there: card-not-present transactions without a CVV2 (stored-card
repeat purchases) make no call; and the acquiring side uses Payment Cryptography only for card-present
transactions, never for bulk card storage (Part 14).

### KMS: the rest of the encryption

Every data store is encrypted with **customer managed KMS keys** — keys Corvane controls, with policies
Corvane writes — rather than AWS-owned keys, for three reasons: key policies restrict which roles can
decrypt (an engineer with read access to a DynamoDB table cannot read the data without also being allowed
by the key policy); every use of the key is logged in CloudTrail; and disabling a key renders the data
unreadable, which is the basis of crypto-shredding for data deletion (Part 23).

Keys are separated by data class and geography: the EU's keys exist only in EU Regions. For data
replicated across Regions and encrypted on the client side (for example, sensitive attributes encrypted
with the AWS Database Encryption SDK before being written to a global table), Corvane uses **KMS
multi-Region keys** — related keys in several Regions with the same key material, so that data encrypted
in one Region can be decrypted in another without a cross-Region call.

### Secrets, certificates, and service identity

| Need | Service | Detail |
|---|---|---|
| Database credentials, partner API keys | **AWS Secrets Manager** | Automatic rotation; pods read secrets at start and on rotation events; never in environment variables or images |
| Public TLS certificates | **AWS Certificate Manager** | Automatic renewal on ALBs and CloudFront |
| Private certificates for partners and services | **AWS Private Certificate Authority** | Issues partner client certificates (Part 7) and short-lived service certificates |
| Pod-to-pod encryption inside a cluster | Short-lived certificates issued by Private CA to each workload through cert-manager | Every connection inside a cluster uses mutual TLS. With App Mesh retired, Corvane does this without a managed mesh |
| Service-to-service authorization across accounts | **VPC Lattice** auth policies (IAM) | The caller's IAM role is checked on every request |
| Merchants' API secret keys | Stored only as salted hashes | A leaked database does not leak usable keys; restricted keys carry explicit scopes |

---

## Part 16 — Fraud and risk decisions inside the latency budget

The `FraudDetection/` collection covers fraud modelling in depth. This part covers how fraud decisions
fit into Corvane's architecture on AWS: where the features live, where the models run, and how a decision
is made in 30 milliseconds.

### Two fraud problems, one platform

The two businesses face different fraud:

- **Corvane Payments** protects merchants (and itself) from purchases made with stolen card details.
  When a stolen card is used at Lindqvist Outdoor, the real cardholder disputes it, and the merchant
  loses the goods and the money. If the merchant cannot pay, Corvane does.
- **Corvane Card** protects its cardholders (and itself) from purchases made with its cards by someone
  else: cloned cards, stolen card details, compromised accounts. When fraud is confirmed, Corvane Card
  refunds the cardholder and absorbs the loss unless it can charge it back to the merchant's side.

Both use the same infrastructure, with separate models, features and rules.

### The decision, in stages

```mermaid
flowchart LR
    REQ["Authorization<br/>context"] --> HARD{"Hard rules<br/>sanctions, blocked cards,<br/>merchant blocklists"}
    HARD -->|"blocked"| DEC["Decline"]
    HARD -->|"pass"| FEAT["Fetch features<br/>MemoryDB, about 4 ms"]
    FEAT --> M1["Primary model in process<br/>gradient-boosted trees, about 3 ms"]
    FEAT --> M2["Secondary model<br/>SageMaker AI endpoint,<br/>15 ms timeout"]
    M1 --> COMB["Combine scores,<br/>primary alone if secondary times out"]
    M2 --> COMB
    COMB --> RULES{"Thresholds and<br/>merchant or product rules"}
    RULES -->|"low risk"| ALLOW["Allow"]
    RULES -->|"medium, EU online"| SCA["Ask for 3-D Secure"]
    RULES -->|"high"| DEC
    RULES -->|"uncertain, high value"| REV["Allow and queue for review"]
```

The p99 budget of 30 ms is split as: hard rules 1 ms; feature fetch 4 ms; the two models in parallel,
bounded by the 15 ms timeout of the secondary; combining and thresholds 2 ms; recording the decision and
updating counters 3 ms; the remainder is spare.

### Features, and why they live in MemoryDB

A **feature** is a number the model uses: how many times this card was used in the last ten minutes,
how many different merchants it was used at today, whether the device has been seen with other cards,
how far this purchase is from the cardholder's usual locations, and so on. Some must be fresh to the
second: a card being tested at five merchants in one minute is the clearest fraud signal there is, and a
feature that is a minute old misses it.

Corvane keeps two kinds of feature:

1. **Counters updated in the authorization path.** When the fraud service scores a payment, it also
   increments the card's, device's and fingerprint's short-window counters. These live in **Amazon
   MemoryDB** (Valkey-compatible, in-memory, with a multi-AZ transaction log so a node failure loses no
   acknowledged writes). Reads take well under a millisecond.
2. **Aggregates computed from the event stream.** Longer windows and more complex features (spend
   relative to the cardholder's 90-day pattern, merchant-level chargeback rates) are computed by
   **Amazon Managed Service for Apache Flink** from MSK and written to MemoryDB, seconds behind real time.

The feature store is **regional**, not replicated with strong consistency. If `us-east-1` and `us-east-2`
each hold a slightly different count for a card, the scores differ marginally; nothing is approved or
declined twice. This is the correct place to accept eventual consistency, as Part 11's table said.

Alternatives considered for the online features:

| Option | Read latency | Durability | Why chosen or not |
|---|---|---|---|
| **MemoryDB** (chosen) | Microseconds | Multi-AZ transaction log | Atomic counter operations, durable, fastest |
| ElastiCache for Valkey | Microseconds | Replicas, but a failover can lose recent writes | Used for rate limits, where losing a few counts is harmless |
| SageMaker Feature Store online store | Single-digit milliseconds | Managed | Good for teams that want one managed store for online and offline; slower and no in-path counters |
| DynamoDB | Single-digit milliseconds | Durable | Fine for slower-changing features; too slow per read for a dozen features at p99 |

For **training**, features must be reconstructed exactly as they were at the moment of each historical
decision ("point-in-time correct"), or the model learns from information it would not have had. Every
scored request writes its feature vector to the event stream, and the data platform stores it in the lake
(Part 23). Training reads those logged vectors, not recomputed ones.

### Models: one in process, one on SageMaker AI

- The **primary model** is a gradient-boosted tree ensemble, compiled into a native library and loaded
  into the fraud service's memory. Scoring takes about a millisecond and has no network dependency, so it
  is always available.
- The **secondary model** is a larger neural network that reads the card's recent sequence of
  transactions. It runs on a **SageMaker AI real-time endpoint** — managed model hosting across multiple
  AZs with automatic scaling — because it needs accelerated instances and is retrained often. It has a
  strict 15 ms timeout. If it does not answer in time, the primary model's score is used alone. Its
  availability therefore affects the quality of decisions slightly, never their availability.

**Amazon Fraud Detector**, AWS's managed fraud service, closed to new customers on 7 November 2025; AWS
points new users to SageMaker AI and open-source tooling. Corvane's fraud problem is also simply too
specific to its data and latency budget for a general managed service.

### Training and deploying models safely

Labels — knowing which past transactions were fraud — arrive slowly: a cardholder may report fraud weeks
later, and a chargeback can take 30 to 90 days. So a model trained today learns from transactions at least
a month old.

The lifecycle runs in **SageMaker AI Pipelines**: build a training set from the lake with labels; train;
evaluate on a later time period than the training data; register the model in the **SageMaker Model
Registry** with its metrics; and require a human approval before deployment. New models then run in
**shadow mode** — scoring every live transaction without affecting decisions — for at least a week, and
their decisions are compared with the current model's. Only then do they take a share of live traffic.

### Choosing a threshold, derived

A model gives a probability; a threshold turns it into a decision. Setting the threshold is an economic
question, not a modelling one. Take Priya's $129.00 purchase from the acquirer's point of view:

- If Corvane **approves a fraudulent** payment, the likely cost is the full $129.00 charged back, plus a
  network fee of about $15 for the chargeback: about **$144**.
- If Corvane **declines a legitimate** payment, it loses its $1.44 margin, and the merchant loses a sale
  and perhaps a customer. Corvane values that at about **$10** in total.

Declining is the better choice when the expected cost of approving exceeds the expected cost of declining.
With fraud probability *p*: approve costs *p* × 144; decline costs (1 − *p*) × 11.44 (the $1.44 margin
plus the $10 customer cost). They are equal when *p* × 144 = (1 − *p*) × 11.44, which gives
*p* = 11.44 ÷ 155.44 ≈ **7.4%**. Above that probability, declining is cheaper for this payment.

Notice that the threshold depends on the amount: for a $12 purchase the fraud cost is about $12 + $15 =
$27, the cost of a wrong decline is about $10.32 (a $0.32 margin plus the same $10), and the threshold rises
to 10.32 ÷ 37.32 ≈ 28%. A single fixed threshold for all payments is wrong, which is why Corvane's
thresholds are functions of amount, merchant category and product, configured through AppConfig.

### Graphs, rings and account takeover

Some fraud is visible only across many entities: a ring of fraudsters shares devices, addresses and
phone numbers across hundreds of cards and merchant accounts. Corvane loads these links into **Amazon
Neptune Analytics**, a graph analytics engine, every hour, and runs community-detection and similarity
algorithms. The results flow back as features ("this device is two hops from three confirmed-fraud
cards"). The graph is never queried in the authorization path; it is too slow and does not need to be.

Attacks on logins — **account takeover**, where criminals use leaked passwords to sign into cardholders'
or merchants' accounts — are stopped first at the edge by **AWS WAF Fraud Control account takeover
prevention**, and then by step-up verification in the app (Part 24).

### The human review loop

Payments allowed "with review" go to a case queue. Analysts work cases in an internal tool; each case is a
**Step Functions** workflow that collects evidence, waits for the analyst's decision, and acts on it
(refund, block the card, contact the merchant). **Amazon Bedrock** drafts a summary of each case from its
transaction history and linked entities, so the analyst starts from a readable narrative. The summary is
advisory; the decision is always the analyst's, and generative AI is never in the authorization path.

---

## Part 17 — Clearing, settlement, and funding: the batch half of card payments

### Why the batch half is harder than it looks

Authorization gets attention because it is fast and visible. The batch half moves the actual money and
fails silently. If a capture is missing from a clearing file, nothing raises an error; Lindqvist Outdoor
is simply never paid for that jacket. If a file is sent twice, Priya's card might be charged twice.
Every process in this part is designed around three questions: how do you know a file is complete, how do
you know it was not sent or received twice, and how do you meet a deadline you cannot move?

### Outgoing clearing on the acquiring side

Corvane Payments captures 88.2 million payments a day. Each must be sent to its network in a clearing
file before the network's **cut-off time** — the deadline for inclusion in that day's processing. Networks
have several cut-offs a day; missing one delays the merchant's money by a day and can cost a higher
interchange rate.

The pipeline:

1. **Capture events** flow from each cell's `acq.payment.events` topic into a **captures** table in the
   lake (an Iceberg table in S3 Tables, in the CDE's data account because the next step needs network
   tokens or card numbers).
2. **EventBridge Scheduler** fires 45 minutes before each network cut-off and starts a **Step Functions**
   workflow for that network and window.
3. The workflow **freezes the window**: it records the highest event offset per partition to be included,
   so the window has an exact, reproducible boundary.
4. An **EMR Serverless** Spark job reads every capture in the window, joins the card data from the vault
   in the CDE, and writes the network's file format. It also writes **control totals** — record count and
   amount sum per currency.
5. A validation step recomputes the totals independently from the captures table and compares them. A
   mismatch stops the workflow and pages a person; a wrong file is far worse than a late one.
6. The file is recorded in a **file manifest** (a DynamoDB table) with its window, totals and SHA-256
   hash, in state `ready`.
7. The file is transmitted to the network's file-transfer endpoint through the colocation circuits. The
   manifest moves to `sent`, then to `acknowledged` when the network's acknowledgement file arrives.
8. The network's acknowledgement lists rejected records (an expired authorization, a bad field). Rejects
   become reconciliation breaks (Part 18) and are fixed and resubmitted in a later window.

The manifest enforces the most important rule: **a window that has a file in state `sent` is never
regenerated.** If the transmission's outcome is unknown (the connection dropped at the end), the exact same
bytes are resent, and the network recognises a duplicate file identifier. Regenerating could produce a
different file — with a different identifier — and the network would process both.

At about 400 bytes per record, the day's outgoing clearing is 88.2 million × 400 bytes ≈ **35 GB**, split
across networks and four windows. The Spark job for a window finishes in about 15 minutes.

### Incoming clearing on the issuing side

Corvane Card receives clearing files from each network several times a day, covering about 39 million
postings a day.

1. The network delivers the file to Corvane's **AWS Transfer Family** SFTP endpoint in the CDE. Transfer
   Family is a managed SFTP, FTPS and AS2 service that writes files directly into S3; its VPC-hosted
   endpoints have fixed Elastic IP addresses that the networks can allow through their firewalls. A
   Transfer Family **managed workflow** decrypts PGP-encrypted files on arrival.
2. The S3 object-created event starts a **Step Functions** workflow through EventBridge.
3. The workflow checks the file's hash against the manifest. **A file already processed is rejected** —
   networks occasionally redeliver files, and posting one twice would double-charge millions of people.
4. The file's own control totals are verified against its contents.
5. An **EMR Serverless** job parses it, replaces each card number with the card's internal identifier
   (in the CDE), and **matches each record to its authorization hold** using the network's transaction
   identifier, falling back to authorization code, amount and merchant within tolerances.
6. Matched and unmatched records are published to `iss.clearing.records`, outside the CDE.
7. The **posting service** in each issuing cell consumes them. For each record it writes the ledger
   journal transaction and updates the account item: remove the hold, add the cleared amount to the
   posted balance, and adjust the available amount if the cleared amount differs from the held amount (a
   restaurant authorizes $50 and clears $60 after the tip). Both writes are idempotent, keyed by the
   clearing record's identifier.
8. **Unmatched records** — purchases cleared without an authorization Corvane recognises (some offline
   transactions, some network stand-in decisions whose advice was lost) — are still posted, because the
   network has already settled them, and flagged for review.

How fast must posting run? If a network delivers about a quarter of the day's 39 million records in one
file, about 9.7 million records must be posted before the next file. Corvane's target is two hours, so
9.7 million ÷ 7,200 seconds ≈ **1,350 postings per second** across 16 issuing cells — about 85 per cell,
far below each cell's capacity.

### Settlement between the banks

Each day, each network computes Corvane's **net settlement position**: for Corvane Payments, the value of
its clearing records minus interchange and fees; for Corvane Card, the value of its cardholders' purchases
minus the interchange it earns. The network sends a settlement report and moves the net amounts through
Corvane's settlement bank, normally by Fedwire in the US.

Corvane's systems do not move this money — the banks do — but they must predict it, check it and record
it. Corvane computes its own expected position from its clearing records before the network's report
arrives, and the reconciliation in Part 18 compares the two to the cent. The ledger then records the
settlement: on the acquiring side, the receivable from the network is cleared; on the issuing side, the
payable to the network.

### Paying merchants

Merchants are paid from settled funds. Each day, for each merchant, the payout service computes the
**available balance**: settled funds, minus refunds and chargebacks, minus any **reserve** (an amount held
back from riskier merchants to cover future chargebacks). It then creates payouts:

| Rail | Geography | How Corvane sends it | Timing |
|---|---|---|---|
| ACH | US | NACHA-format batch files to the sponsor bank over SFTP | Same day or next day |
| RTP and FedNow | US | Bank's API, per payout | Seconds, for merchants who pay for instant payouts |
| SEPA Credit Transfer and SEPA Instant | EU | Bank's file interface or API | Same day, or seconds |
| NEFT, RTGS, IMPS | India | Bank's interfaces | Varies by rail |

About 1.4 million merchants receive a payout on a typical day. Each payout is a ledger journal transaction
(merchant balance to bank-in-transit) and, when the bank confirms, another (bank-in-transit to paid). A
payout returned by the receiving bank (closed account, wrong number) reverses both and alerts the
merchant.

### A US business day, in order

```mermaid
gantt
    title A US business day in clearing and settlement, Eastern time
    dateFormat HH:mm
    axisFormat %H:%M
    section Acquiring
    Clearing window 1 build and send     :a1, 02:00, 60m
    Clearing window 2 build and send     :a2, 08:00, 60m
    Clearing window 3 build and send     :a3, 14:00, 60m
    Clearing window 4 build and send     :a4, 20:00, 60m
    Merchant payout files to bank        :a5, 10:00, 90m
    section Issuing
    Incoming clearing file 1 posted      :i1, 03:00, 120m
    Incoming clearing file 2 posted      :i2, 09:00, 120m
    Incoming clearing file 3 posted      :i3, 15:00, 120m
    Statement cycle close and generation :i4, 00:00, 240m
    section Settlement
    Network settlement reports arrive    :s1, 06:00, 60m
    Settlement funds move by wire        :s2, 11:00, 120m
    Reconciliation complete              :milestone, r1, 10:00, 0m
```

(The times are illustrative; each network publishes its own cut-off schedule, and it changes on bank
holidays. The schedule is configuration in AppConfig, with a holiday calendar per currency.)

---

## Part 18 — Reconciliation: proving the money is where the ledger says

### Why internal consistency proves nothing

If a bug in the clearing job silently drops one record type — say, captures with a particular currency —
every internal system agrees with every other: the payments show `captured`, the ledger shows a receivable,
and the file manifest's totals match the file, because the totals were computed by the same buggy job. The
merchant is never paid. Nothing internal can detect it, because **a systematic bug is internally
consistent.** Only a comparison with a record produced by someone else — the network's acknowledgement and
settlement report, the bank's statement — reveals the gap.

Reconciliation is therefore not an audit afterthought. It is the control that catches the bugs that every
other control misses.

### The sources being compared

| Source | Produced by | Arrives | What it proves |
|---|---|---|---|
| Money state (fences, payments, holds) | Corvane | Real time | What Corvane decided |
| Ledger | Corvane | Seconds later | What Corvane recorded financially |
| Outgoing clearing files and acknowledgements | Corvane, then the network | Several times a day | What the network accepted for payment |
| Incoming clearing files | The network | Several times a day | What the network says Corvane Card's cardholders bought |
| Settlement reports | The network | Daily | What the network will pay or collect |
| Bank statements (BAI2 or ISO 20022 camt.053 files) | The banks | Daily, some intraday | What money actually moved |

### Matching

Every source lands in the lake as an Iceberg table (outside the CDE: card numbers are replaced by tokens or
card identifiers before landing). Each morning, and incrementally through the day, a reconciliation
workflow in **Step Functions** runs **Amazon Athena** queries for small comparisons and **EMR** Spark jobs
for the large record-level joins:

```mermaid
flowchart LR
    MS[("Money state<br/>captures and holds")] --> J1{"Record-level match<br/>by network transaction ID"}
    CL[("Clearing files and<br/>acknowledgements")] --> J1
    J1 --> J2{"Ledger match<br/>by source event ID"}
    LG[("Ledger entries")] --> J2
    J2 --> J3{"Aggregate match<br/>per network, currency, day"}
    SR[("Settlement reports")] --> J3
    J3 --> J4{"Cash match<br/>per bank account, day"}
    BK[("Bank statements")] --> J4
    J1 -->|"unmatched"| BR[("Breaks table<br/>DynamoDB")]
    J2 -->|"unmatched"| BR
    J3 -->|"difference"| BR
    J4 -->|"difference"| BR
    BR --> AUTO["Auto-classify and<br/>auto-resolve rules"]
    AUTO --> Q["Operations queue<br/>for what remains"]
```

### Classifying breaks

A **break** is any record or total that does not match. At Corvane's volume, even a tiny break rate is a
large number: 0.01% of 88.2 million captures is 8,820 breaks a day on the acquiring side alone. People
cannot investigate that many, so breaks are classified automatically:

| Category | Example | Typical action |
|---|---|---|
| Timing | A capture after the last clearing window appears in tomorrow's file | Auto-close when tomorrow's file matches |
| Rejected by network | A clearing record rejected for a missing field | Auto-fix and resubmit if the rule is known; otherwise queue |
| Missing internally | The network cleared a transaction Corvane has no record of | Always queued; this can mean lost data |
| Missing externally | Corvane captured, but the network never received it | Always queued; this means the merchant will not be paid |
| Amount difference | Currency conversion rounding, partial capture | Auto-close within tolerance; queue above it |
| Duplicate | The same record twice in one source | Always queued |

The target from Part 2: every break classified, and every non-timing break assigned to a person, by 10:00
the next business day.

### The signal is the rate, not the count

Some breaks are normal every day. The useful alarm is not "there are breaks" but "**the rate of a category
of breaks has changed**." If "missing externally" breaks for Mastercard in EUR usually run at 3 to 8 a day,
and today there are 900, something systematic broke yesterday. Corvane publishes break counts per category,
network and currency as **CloudWatch** metrics and uses **anomaly detection** alarms on them, which learn
each series' normal range, including weekly patterns.

### Continuous internal reconciliation

The external comparison runs daily because the external files arrive daily. The internal comparison —
money state against the ledger — runs continuously, because both sides are Corvane's and both are streams.
A Flink job compares, per cell, the events that should produce journal transactions with the journal
transactions that appear, and alarms if any event has no journal transaction after ten minutes. This is
what confirms, after a Region failover, that the ledger replay in Part 12 actually closed the gap.

---

## Part 19 — The issuing back office: statements, interest, payments, rewards, and credit decisions

### Billing cycles and statements

Corvane Card does not close every account's statement on the same day; that would create one enormous
batch a month. Accounts are spread across **28 billing cycles**, one per calendar day from the 1st to the
28th. Each cycle day closes 64 million ÷ 28 ≈ **2.29 million statements**.

For each account in the closing cycle, the statement run must: total the cycle's postings, payments,
credits and fees; compute interest; compute the minimum payment and due date; update rewards; produce a
statement document; and notify the cardholder.

**Interest, derived.** US card issuers commonly use the **average daily balance** method. Suppose Priya
carried an average daily balance of $1,087.65 on purchases through a 30-day cycle, at an annual percentage
rate (APR) of 24.99%:

- The daily periodic rate is 24.99% ÷ 365 = 0.06847% per day.
- Interest is $1,087.65 × 0.0006847 × 30 days = **$22.34**.

If Priya had paid the previous statement in full by its due date, the **grace period** would apply and new
purchases would accrue no interest at all. Interest is computed from the ledger's daily balances, never
from a running number, so it can always be recomputed and explained to the cardholder or a regulator.

**The statement run on AWS:**

```mermaid
flowchart TB
    T["00:00 cycle close<br/>EventBridge Scheduler"] --> F["Step Functions: freeze cycle<br/>record last posting per cell"]
    F --> MAN["Write manifest to S3<br/>2.29 million account IDs"]
    MAN --> DM["Distributed Map<br/>batches of 500 accounts"]
    DM --> CALC["Compute statement<br/>containers on AWS Batch<br/>read ledger readers"]
    CALC --> REC[("Statement records<br/>DynamoDB")]
    CALC --> PDF["Render PDF<br/>AWS Batch on Spot"]
    PDF --> S3[("S3, statements bucket<br/>Object Lock, 7 years")]
    REC --> NOTIFY["Notify cardholder<br/>push and email"]
```

Throughput: 2.29 million statements in a four-hour window is 2,290,000 ÷ 14,400 ≈ **159 per second**.
Computation reads each account's cycle entries from the ledger's **reader** instances, never the writers,
so the statement run cannot slow posting. PDF rendering is the expensive part and runs on **Spot
Instances**; each batch checkpoints, so a reclaimed instance only repeats its current batch. Statements are
stored in S3 with Object Lock for the retention period and delivered through short-lived CloudFront signed
URLs, never as email attachments.

### Payments from cardholders

Cardholders pay by bank transfer (ACH debit, initiated by Corvane from the cardholder's bank account with
their authorization), by push payment, by debit card, or by autopay. About 40% of accounts use autopay.
Autopay is not a timer per account; a daily batch selects every account whose due date and autopay rule
make a payment due that day, and creates ACH debits in one file.

ACH has a subtlety that affects the authorization path directly: an ACH debit can be **returned** — for
insufficient funds, a closed account — up to two banking days later, and longer for some return reasons.
If Corvane Card restored Priya's available credit the moment a $500 payment was initiated, and the
payment then bounced, Priya could have spent $500 of credit that was never really repaid. So the posting of a
payment updates the ledger immediately but restores available credit according to a **payment-hold policy**:
immediately for long-standing accounts with clean history, after the return window for newer or riskier
accounts. This is one of many places where a back-office rule changes a real-time decision.

### Rewards

Every posted purchase earns rewards: say 3% on dining, 2% on groceries, 1% on everything else, determined by
the merchant category code. Rewards are not a marketing counter; they are a **liability** — Corvane Card owes
them — and are therefore recorded in the ledger (the "two entries for rewards" in Part 1's count). The
rewards service consumes `iss.clearing.records`, applies the programme rules, and posts the accrual.
Redemptions (statement credits, transfers to travel partners) are journal transactions in the other
direction.

### Deciding who gets a card, and with what limit

A card application is a real-time decision with regulatory weight: lenders must be able to explain every
decline (US fair lending and credit reporting rules require the principal reasons for an adverse action to be
given to the applicant), and the models used must be validated and monitored under bank model-risk-management
expectations.

The application flow is a **Step Functions** workflow that must finish in seconds for an instant decision:

1. **Identity verification** through a specialist vendor (Part 31), with document capture read by **Amazon
   Textract** and, when needed, a selfie check with **Amazon Rekognition Face Liveness**, which detects
   whether a real person is present in front of the camera.
2. **Credit bureau report** through a bureau integration (non-AWS).
3. **Fraud and synthetic-identity checks**, using the same fraud infrastructure as authorizations.
4. **Credit model** scoring on a SageMaker AI endpoint, and **policy rules** (minimum income, maximum debt
   ratio).
5. **Decision and credit line**, with the top reasons computed from the model's feature contributions.
6. **Immutable record** of every input, model version, output and reason, written to S3 with Object Lock and
   to the lake, so that any decision can be reproduced years later.

An approved applicant receives a **virtual card** immediately, which can be pushed to a phone wallet through
the network tokenization flow (Part 14), and a physical card by mail.

### Making physical cards

A physical card is manufactured and **personalised** — embossed with the number and name, and its chip loaded
with its keys — by a specialist card bureau (non-AWS). Corvane Card sends the bureau personalisation files over
SFTP from the CDE. The chip keys and card verification values are generated with **Payment Cryptography** and
exported to the bureau wrapped under keys shared with the bureau (TR-31 key blocks), so no key ever exists in
clear text outside an HSM. With 96 million cards on three-year expiry, plus new accounts and replacements for
lost cards, the bureau receives about 120,000 cards' worth of data a day.

### Collections and the rest

Accounts that fall behind enter **collections**, a sequence of reminders, contact attempts and hardship
offers managed by Step Functions workflows (each account's sequence can run for months), with outbound contact
through **Amazon Connect** (Part 22). Accounts that remain unpaid long enough are **charged off** — written off
as a loss in the ledger — at points set by regulation and accounting policy.

---

## Part 20 — The acquiring back office: onboarding, webhooks, reporting, and search

### Onboarding a merchant

Before a merchant can accept a single payment, Corvane Payments must know who they are: regulation
(anti-money-laundering rules, card network rules) requires it, and fraudsters create fake merchant
accounts to cash out stolen cards. This verification of a business is called **KYB** (know your business),
and of its owners **KYC** (know your customer).

Onboarding is a **Step Functions** workflow that can run for seconds (most small merchants are approved
automatically) or for days (a large or unusual business waiting for documents):

1. **Business verification** against company registries, through a specialist data vendor.
2. **Beneficial-owner verification**: the people who own or control the business are identified and
   verified like cardholder applicants (Part 19).
3. **Sanctions and politically-exposed-person screening** of the business and its owners against
   government watch lists, through a screening vendor. (Part 31 explains why this is not an AWS service.)
4. **Document checks**: uploaded documents land in S3, are scanned for malware by **GuardDuty Malware
   Protection for S3**, and are read by **Amazon Textract**, which extracts text, forms and tables.
5. **Risk underwriting**: a SageMaker AI model and rules assign a risk level, which sets processing limits,
   payout timing and any **reserve**.
6. **Decision**, recorded with all inputs.

Onboarding does not end at approval. Sanctions lists change daily, so every merchant is re-screened when a
list updates; **transaction monitoring** (Flink rules over the payment stream) looks for patterns such as a
sudden change in average ticket, a spike in refunds, or a merchant processing cards from one BIN range;
and suspicious activity is escalated to investigators, who may file regulatory reports.

### Webhooks

Merchants learn about payment events — authorized, captured, refunded, disputed, paid out — through
**webhooks**: HTTPS requests that Corvane sends to a URL the merchant registers. Corvane sends about three
webhooks per payment, roughly **300 million a day**, or about 3,500 per second on average.

Webhooks look simple and are a common source of incidents, because the destinations are millions of
servers Corvane does not control. Some are slow, some are down for days, some return errors for every
request. The design must ensure that a broken destination affects only its own merchant.

```mermaid
flowchart LR
    K[["MSK topics<br/>payment, dispute, payout events"]] --> ER["Event router<br/>merchant subscriptions cached"]
    ER --> WQ[["webhook.requests topic"]]
    WQ --> ENQ["Enqueuer"]
    ENQ --> SQS[["SQS fair queues<br/>message group per merchant"]]
    SQS --> W1["Worker group 17"]
    SQS --> W2["Worker group 42"]
    W1 -->|"HTTPS POST, HMAC signature"| DEST["Merchant endpoint"]
    W2 -->|"HTTPS POST, HMAC signature"| DEST
    W1 -->|"failure"| RETRY["Retry with exponential<br/>backoff for 3 days"]
    RETRY --> SQS
```

The design choices:

- **SQS fair queues.** An SQS **fair queue** groups messages by a tenant identifier (here, the merchant)
  and prevents one tenant's backlog from delaying others' messages — exactly the "noisy neighbour" problem
  of webhooks. Before fair queues existed, the usual answer was a queue per merchant, which is unmanageable
  at 2.8 million merchants.
- **Shuffle-sharded worker groups** (Part 5) bound how much worker capacity one slow merchant can occupy.
- **Signatures.** Each webhook carries an HMAC-SHA-256 signature over a timestamp and the body, computed
  with a secret unique to the merchant's endpoint. The merchant verifies it and rejects old timestamps, so a
  captured webhook cannot be replayed later.
- **Retries and disabling.** Failed deliveries are retried with exponential backoff for up to three days.
  An endpoint that has failed continuously for three days is disabled, and the merchant is emailed.
- **No ordering promise.** Retries mean webhooks can arrive out of order. Each webhook carries the object's
  current state and version, and merchants are told to fetch the object if they need certainty.
- **Fixed source IPs.** Outbound requests leave through the inspection VPC's NAT gateways with published
  Elastic IPs (Part 6).

**Why not EventBridge API destinations?** EventBridge can call HTTPS endpoints directly, with rate limits
and retries, and is the right tool for a company with tens or hundreds of webhook destinations. It is
designed around a modest number of configured destinations, not millions of merchant endpoints each with
its own secret and failure history, and its retry window is shorter than the three days merchants expect.
Corvane uses API destinations for its own outbound integrations to a few partners.

### Reporting and exports

Merchants need balance reports, payout reconciliation reports (which payments made up each payout), fee
reports and tax documents. These are built in **Amazon Redshift** from the lake (Part 23), because they are
large analytical queries over months of data. Reports are written to S3 and offered for download through
presigned URLs; scheduled reports are triggered by EventBridge Scheduler. The largest merchants receive data
through **Redshift data sharing** or **AWS Clean Rooms** instead of files (Part 23).

### Searching payments in the dashboard

A merchant's support agent wants to type "priya@example.com" or "last four 4242, $129" and find the payment.
The money-state and document tables are keyed for exact lookups, not for search, so Corvane maintains a
search index in **Amazon OpenSearch Service**, fed from the payment event stream:

- Indexed fields: payment ID, amount, currency, status, timestamps, card brand and last four digits,
  customer email, merchant-provided metadata. **Never** a card number: the index is outside the CDE.
- Every query is filtered by the caller's merchant ID, enforced by OpenSearch document-level security, not
  only by the application.
- Size: Corvane keeps 120 days of payments searchable. 120 days × 108 million requests a day is about
  13 billion documents; at about 1 KB each, roughly 13 TB per geography's primary copy before replicas.
  Older payments are searchable through a slower archive path (Part 23).

---

## Part 21 — Disputes and chargebacks on both sides

### What a dispute is

A **dispute** begins when a cardholder tells their issuer that a charge is wrong: they did not make it,
they were charged twice, the goods never arrived. If the issuer agrees, it sends a **chargeback** through the
network, which takes the money back from the acquirer, which takes it from the merchant. The merchant can
contest it with evidence (a **representment**), and the dispute can escalate through further stages to
arbitration by the network. Every stage has a deadline set by network rules, measured in days, and a missed
deadline loses the dispute automatically.

Corvane handles disputes from both sides:

- **Corvane Card (issuer)** receives disputes from its cardholders — about 12.8 million a year — gives
  provisional credit where regulation requires, files chargebacks, and evaluates merchants' representments.
- **Corvane Payments (acquirer)** receives chargebacks against its merchants — about 22.5 million a year —
  debits the merchant, collects evidence, and files representments.

### A dispute as a long-running workflow

A dispute can last months, waits on people outside Corvane, and must never miss a deadline. That is what
**Step Functions Standard workflows** are for: they can run for up to a year, persist their state at every
step, wait on a timer or on an external callback (a **task token** that the workflow hands out and that a
later API call returns), and record a complete, auditable history of every transition.

The acquiring-side dispute workflow:

```mermaid
stateDiagram-v2
    [*] --> received: chargeback in network file or dispute API
    received --> merchant_debited: ledger moves amount plus fee from merchant balance
    merchant_debited --> awaiting_evidence: webhook and email to merchant
    awaiting_evidence --> evidence_submitted: merchant uploads documents
    awaiting_evidence --> accepted: merchant accepts or deadline passes
    evidence_submitted --> representment_filed: Corvane files with network before deadline
    representment_filed --> won: issuer accepts evidence
    representment_filed --> pre_arbitration: issuer disputes again
    pre_arbitration --> won
    pre_arbitration --> lost
    won --> merchant_credited: ledger returns amount
    merchant_credited --> [*]
    accepted --> [*]
    lost --> [*]
```

The deadline for each waiting state is computed from the network's rules for that reason code when the
state is entered, and enforced in two ways: the workflow's own wait-with-timeout, and an independent
**EventBridge Scheduler** reminder that alerts the operations team if a dispute is within two days of its
deadline with no action — a second, independent check on the most expensive kind of mistake.

The issuing-side workflow mirrors it: the cardholder files a dispute in the app; Corvane Card acknowledges
it and, for billing-error disputes, follows the US credit card rules on acknowledgement and resolution
timelines and gives provisional credit (a ledger journal transaction); the chargeback is filed through the
network's dispute API; the merchant's representment is evaluated; and the provisional credit is made final
or reversed.

At 35.3 million disputes a year and about 30 state transitions each, Step Functions records about a billion
transitions a year — tens of thousands of dollars at Standard workflow pricing, a small cost for a complete
audit trail of every dispute.

### Evidence, and where generative AI helps

Evidence — receipts, delivery confirmations, customer emails, screenshots — is uploaded to S3 (scanned by
GuardDuty Malware Protection, checked by Macie for card numbers that must be redacted). Preparing a
representment is laborious: an analyst reads the evidence, matches it to the reason code's requirements, and
writes a response.

**Amazon Bedrock** helps at three points: classifying incoming disputes by likely outcome so that disputes
that cannot be won are accepted early; extracting the relevant facts from evidence documents; and drafting the
representment text against the reason code's requirements. **Bedrock Guardrails** redact personal data from
prompts and outputs. Every draft is reviewed and submitted by a person, and the model's role is recorded in the
workflow history.

---

## Part 22 — Cardholder and merchant channels: apps, notifications, and the contact centre

### The cardholder app's backend

The Corvane Card app shows balances and transactions, locks and unlocks cards, sets spending controls,
creates virtual cards, makes payments, files disputes and redeems rewards. Its backend is a separate
**consumer API** behind the same edge as the merchant API, authenticated with tokens from **Amazon Cognito**
(Part 24).

The transaction list the app shows is not read from the ledger or the money-state store, which are shaped
for correctness, not for "show me my last 50 transactions". A **transaction view** — a DynamoDB table keyed
by account and time, built from the authorization and clearing events — serves it. A pending authorization
appears within a second or two of approval and is replaced by the posted transaction when clearing arrives.

### Card controls reach the authorization path in about a second

When Priya taps "lock card", the app calls the card service in the account's cell, which writes the new status to the
card record (an eventually consistent global table) and publishes `card.state.changes`. The issuing decision
service reads the card record on every authorization, from its local Region's replica. So the lock takes
effect in each Region as soon as replication arrives — typically well under a second. Corvane accepts this
lag, as Part 11's table said; a lock is protective, and a one-second delay is far shorter than the time it
takes a person to notice their card is missing.

The same path carries cardholder-set controls: block online purchases, block gambling merchants, set a
per-transaction limit, allow use only in the home country.

### Notifications

Every approved authorization can trigger a push notification within a couple of seconds ("$129.00 at
Lindqvist Outdoor"). With about 40 million approvals a day and half of cardholders opted in, that is about
20 million pushes a day, roughly 230 per second on average.

| Channel | AWS service | Notes |
|---|---|---|
| Mobile push | **AWS End User Messaging** push, or **Amazon SNS** mobile push | Both deliver through Apple's and Google's push services |
| SMS, including one-time codes | **AWS End User Messaging** SMS | US sending requires registered numbers (10DLC or toll-free); per-country rules apply |
| Email (statements ready, receipts, alerts) | **Amazon SES** | Dedicated IP addresses, DKIM, SPF and DMARC configured so mail is trusted |

**Amazon Pinpoint**, which used to bundle these channels with campaign features, reached end of support on
30 October 2026; its messaging channels continue as AWS End User Messaging, which is what Corvane uses.

### The contact centre

Cardholders call to report lost cards, dispute charges, ask about payments, or discuss hardship. Corvane
Card runs its contact centre on **Amazon Connect**, AWS's cloud contact-centre service:

- **Amazon Lex** bots in the phone menu handle routine requests without an agent: activate a card, report a
  card lost (which locks it immediately), check a balance or a payment.
- **Agents** see the caller's account, recent transactions and open disputes in the Connect agent
  workspace, populated from Corvane's APIs.
- **Contact Lens** transcribes and analyses calls, and **redacts sensitive data** — card numbers, security
  codes — from recordings and transcripts.
- **Caller verification** uses a push approval in the app or a one-time code. (Amazon Connect Voice ID,
  which offered voice biometrics, has been discontinued.)
- Card numbers are never read out to an agent. If a caller must enter one, they key it on the phone keypad
  into the automated system, and the recording is paused while they do.

Outbound collections calls and reminders use Connect's outbound campaign features (Part 19).

### The merchant dashboard

The dashboard is a single-page application served from S3 through CloudFront. It calls the same public API
merchants' servers use, plus dashboard-only endpoints, with a session from Cognito or the merchant's own
single sign-on. Permissions inside a merchant's team are enforced by **Amazon Verified Permissions** (Part 24).
Large merchants can stream dashboard events to their own security tools.

---

## Part 23 — The data platform: lake, warehouse, search, and machine learning

The `TransactionPipeline/` collection designs an issuer's analytical pipeline in depth; this part shows how
the same ideas sit inside Corvane on AWS.

### Three rules for the data platform

1. **Card numbers never enter it.** Every event is tokenized before it is published (Part 14), so the lake,
   the warehouse, the search index and every analyst's notebook are outside the CDE. This rule is the reason
   the data platform can be used by hundreds of people.
2. **Each geography has its own lake.** EU data lands in an EU lake in EU Regions; Indian data in India.
   Platform-wide analysis uses aggregates that contain no personal data, copied to a global reporting
   account.
3. **The event log is the source; every table can be rebuilt.** The lake stores raw events first and
   derives cleaned and aggregated tables from them, so a bug in a transformation is fixed by rerunning it.

### The flow

```mermaid
flowchart LR
    MSK[["MSK topics"]] --> FH["Data Firehose"]
    MSK --> FL["Managed Flink<br/>streaming aggregates"]
    KDS[["Kinesis app telemetry"]] --> FH
    FH --> RAW[("S3 Tables, raw events<br/>Apache Iceberg")]
    FL --> CUR[("S3 Tables, curated")]
    RAW --> GL["Glue and EMR jobs"]
    GL --> CUR
    CUR --> ATH["Athena<br/>ad hoc and reconciliation"]
    CUR --> RS["Redshift<br/>finance and regulatory reporting"]
    CUR --> SM["SageMaker AI<br/>training"]
    CUR --> QS["QuickSight<br/>dashboards"]
    CUR --> CR["Clean Rooms<br/>partner analytics"]
    LF["Lake Formation<br/>tag-based access"] -.-> ATH
    LF -.-> RS
    LF -.-> SM
```

### The services, and why each

| Service | What it does here | Why this one |
|---|---|---|
| **Amazon S3** with **S3 Tables** | Stores every table in Apache Iceberg format | Iceberg gives transactions, schema evolution and time travel on S3. S3 Tables manages Iceberg's maintenance — compaction of small files, snapshot expiry — which otherwise becomes a full-time job at Corvane's ingest rate |
| **Amazon Data Firehose** | Delivers MSK and Kinesis streams into Iceberg tables | No code for straightforward loading; handles batching and retries |
| **Managed Service for Apache Flink** | Streaming aggregates: approval rates per issuer per minute, merchant risk metrics, fraud features | Stateful, exactly-once processing over Kafka |
| **AWS Glue** | Data Catalog for every table; serverless Spark jobs for transformations | The catalog is shared by Athena, Redshift, EMR and SageMaker |
| **Amazon EMR** | Large Spark jobs: clearing files, reconciliation joins, model training sets | Control over cluster sizing and Spot use for the largest jobs |
| **AWS Lake Formation** | Fine-grained permissions: tables, columns and rows, granted by tags (for example `sensitivity=personal`, `geography=eu`) | One place to decide who can see which columns, enforced across Athena, Redshift Spectrum, EMR and SageMaker |
| **Amazon Athena** | Ad hoc SQL over the lake; reconciliation queries | No cluster to run; pay per data scanned |
| **Amazon Redshift** | The finance and regulatory warehouse: complex joins over years of data, many concurrent report users | Faster and cheaper than Athena for repeated heavy queries; data sharing to other accounts |
| **Amazon QuickSight** | Dashboards for operations, risk and finance | Integrates with Lake Formation permissions |
| **Amazon OpenSearch Service** | Operational search (Part 20) and log analytics | Full-text and filtered search, not analytics |
| **SageMaker AI** and **SageMaker Unified Studio** | Model development and a governed workspace where analysts discover data and request access | Data discovery and access requests across teams, on top of Lake Formation |
| **AWS Clean Rooms** | Joint analysis with partners (a large merchant, a co-brand partner) without either side seeing the other's raw records | Purpose-built for privacy-preserving collaboration |

### How much data, derived

- Events: about 2.2 TB a day raw, about **360 GB a day** compressed in Iceberg's Parquet files, about
  **130 TB a year** (Part 1).
- Ledger archive: partitions older than 24 months move from Aurora to the lake: about 137 TB a year at
  Aurora's on-disk size, much less compressed.
- Payment documents older than 120 days: DynamoDB's time-to-live feature deletes them from the eventually
  consistent document tables, and they remain in the lake, which already received every version through the
  event stream.

That last point is a cost decision worth showing. Keeping all payment documents in DynamoDB for two years
would mean 2 × 39.4 billion ≈ 79 billion documents of about 4 KB — about 315 TB per replica, replicated to
three US Regions or two EU Regions. At DynamoDB's standard storage price of about $0.25 per GB-month, the US
share alone (62% of 315 TB × 3 replicas ≈ 586 TB) would cost about $146,000 a month. Keeping 120 days instead
cuts the stored documents by a factor of about six. The rare lookups of older payments — mostly disputes —
go through an archive API that queries the lake and answers in seconds instead of milliseconds.

### Retention and deletion

Two obligations pull in opposite directions. Financial regulation and card network rules require records to
be kept for years (Corvane retains transaction records and the ledger for at least seven years, longer where a
jurisdiction requires). Privacy law, such as the GDPR, gives individuals a right to have personal data erased
when it is no longer needed.

Corvane resolves this by separating **financial facts** from **personal attributes**:

- Financial facts (amounts, dates, merchant, token, ledger entries) are retained for the required period, in
  S3 with **Object Lock** where tamper-evidence is required, moving to **S3 Glacier** storage classes as they
  age through **S3 Lifecycle** rules.
- Personal attributes (name, email, address, phone) are encrypted with a **per-person data key**. The data
  keys live in a DynamoDB table, themselves encrypted under one KMS key per geography. Erasing a person's
  personal data deletes their data key, which makes every copy of their personal attributes — in every table,
  backup and archive — unreadable. This is called **crypto-shredding**.

Why not a KMS key per person? KMS charges about $1 per key per month; at 64 million cardholders plus merchants'
customers, that would be tens of millions of dollars a month. Data keys stored under one KMS key cost almost
nothing.

### Regulatory reporting

Regulators and networks require recurring reports — card network operating reports, interchange and debit
routing reports, anti-money-laundering filings, central bank statistics in the EU and India. Each is a
**Redshift** query over curated tables, run by a Step Functions workflow that records the exact table
snapshots (Iceberg's time travel) it used. When a regulator asks, a year later, how a number was produced,
Corvane reruns the same query against the same snapshots and gets the same answer.

---

## Part 24 — Identity and access for customers, merchants, and employees

Corvane has four kinds of identity, and each uses a different AWS service.

### Cardholders

Cardholders sign in to the app and website through **Amazon Cognito** user pools:

- **Passkeys** (WebAuthn) as the primary sign-in method, with one-time codes as a fallback, so that a leaked
  password is not enough.
- **Cognito threat protection** scores each sign-in for risk (new device, impossible travel, known leaked
  credentials) and can require additional verification or block.
- **AWS WAF Fraud Control** account takeover prevention at the edge stops credential-stuffing traffic before it
  reaches Cognito (Part 7).
- **Step-up verification** for sensitive actions: viewing a virtual card's full number, adding a new payee,
  changing the phone number. The full card number is shown in a frame served from the CDE, so the app's own
  backend never handles it.

### Merchants and their teams

A merchant has two kinds of credential:

- **API keys** for its servers. Secret keys are stored only as salted hashes. **Restricted keys** carry
  explicit permissions (for example, read payments but not create refunds). **Publishable keys** can only
  create tokens and are safe to embed in a web page.
- **Dashboard users**, signed in through Cognito or through the merchant's own identity provider by SAML or
  OIDC federation.

Inside a merchant's team, roles (administrator, developer, analyst, support agent) are enforced by **Amazon
Verified Permissions**, which evaluates policies written in **Cedar**, a policy language, outside the
application code. A policy that lets analysts view their own merchant's payments but not refund them:

```cedar
permit (
    principal in Corvane::Role::"analyst",
    action in [Corvane::Action::"ViewPayment", Corvane::Action::"ExportReport"],
    resource
)
when { resource.merchant == principal.merchant };

forbid (
    principal in Corvane::Role::"analyst",
    action == Corvane::Action::"CreateRefund",
    resource
);
```

Keeping authorization in policies has two benefits: every permission decision is logged with the policy that
made it, which auditors want; and changing a role does not require a code deployment.

### Employees

- **AWS IAM Identity Center**, federated with Corvane's corporate identity provider, is the only way employees
  reach AWS accounts. Access is granted through **permission sets** mapped to groups.
- **No standing write access to production.** Engineers have read-only roles by default. Write access is
  requested for a specific task, approved by another person, granted for a few hours, and logged. AWS publishes
  a reference solution for this kind of temporary elevated access; Corvane runs a version of it.
- **AWS Systems Manager Session Manager** replaces SSH. There are no SSH keys and no open inbound ports; every
  session is authorised by IAM and recorded.
- **AWS Verified Access** gives employees access to internal web tools (the case-management tool, the
  operations console) without a VPN, checking identity and device health on every request.
- **Break-glass roles** exist for emergencies when the identity provider is unavailable. Their credentials are
  held in sealed storage, and any use triggers an immediate alert to the security team.
- **CDE access** uses separate permission sets, phishing-resistant multi-factor authentication, and quarterly
  access reviews, as PCI DSS requires.

### Machines

Every workload uses an IAM role; there are no long-lived access keys anywhere. Pods get their roles through
**EKS Pod Identity**. **IAM Access Analyzer** reports any resource shared outside the organisation and any
permission that has not been used in 90 days, so permissions shrink over time instead of accumulating.

---

## Part 25 — Security operations and compliance mapped to AWS services

### Detection

| Service | What it detects | How Corvane uses the findings |
|---|---|---|
| **Amazon GuardDuty** | Threats from CloudTrail, VPC flow logs, DNS logs, EKS audit logs and runtime behaviour, RDS logins, S3 access, malware | Findings flow to Security Hub; high-severity findings start automated containment |
| **AWS Security Hub** | Aggregates findings and checks configuration against standards, including a PCI DSS standard | The security team's single queue; per-account compliance scores |
| **Amazon Inspector** | Software vulnerabilities in container images in ECR, EC2 instances and Lambda functions | Blocks deployment of images with critical vulnerabilities; tracks fix times |
| **Amazon Macie** | Sensitive data in S3, including card numbers | Alerts if card numbers appear outside the CDE (Part 14) |
| **Amazon Detective** | Investigation graphs linking findings, identities and resources | Used by investigators after a finding |
| **AWS Config** | Resource configuration history and rule evaluation; conformance packs | The PCI DSS operational best-practices conformance pack, plus Corvane's own rules |
| **AWS CloudTrail** | Every AWS API call, organisation-wide; CloudTrail Lake for querying | Evidence of who did what; data events on the CDE's S3 buckets and DynamoDB tables |
| **Amazon Security Lake** | Normalises security logs into the OCSF schema in S3 | Feeds Corvane's security analytics and SIEM |
| **AWS Firewall Manager** | Applies WAF, Shield and Network Firewall policies across accounts | New accounts are protected automatically |

**Automated containment** turns the most common high-severity findings into actions within seconds: an EventBridge
rule matches the finding and starts a Step Functions workflow that, for example, isolates a compromised instance
by replacing its security groups, revokes an IAM role's active sessions, or quarantines an S3 object. A person is
paged in parallel and reviews what the automation did.

### PCI DSS 4.0.1, requirement by requirement

| PCI DSS requirement area | How the design meets it | Main AWS services |
|---|---|---|
| 1. Network security controls | No internet gateways in workload VPCs; CDE isolated in its own accounts and Cloud WAN segment, reachable only through PrivateLink | VPC, Cloud WAN, PrivateLink, Network Firewall, security groups |
| 2. Secure configurations | Hardened images, Bottlerocket, configuration rules | Config, Systems Manager, EC2 Image Builder |
| 3. Protect stored account data | Card numbers encrypted under keys usable only inside attested enclaves; tokens elsewhere | KMS, Nitro Enclaves, DynamoDB encryption |
| 4. Protect data in transit | TLS 1.2+ externally, mutual TLS internally, MACsec on Direct Connect | ACM, Private CA, ALB and NLB policies, Direct Connect MACsec |
| 5. Protect against malware | Malware scanning and runtime threat detection | GuardDuty runtime monitoring and malware protection |
| 6. Secure systems and software | Vulnerability scanning, reviewed changes, payment-page script control | Inspector, ECR scanning, CodePipeline approvals, CloudFront security headers |
| 7. Restrict access by need to know | Least privilege, separate CDE permission sets | IAM Identity Center, IAM, Verified Permissions, Lake Formation |
| 8. Identify and authenticate users | Federated identity, phishing-resistant MFA, no shared accounts | IAM Identity Center, Cognito |
| 9. Physical access | AWS's responsibility for its data centres; Corvane's for the colocation cages | AWS Artifact evidence; colocation provider's controls |
| 10. Log and monitor | Organisation-wide trails, protected logs, alerting | CloudTrail, CloudWatch Logs, Security Lake, log-archive account with Object Lock |
| 11. Test security regularly | Scans, penetration tests, change detection | Inspector, Config, GuardDuty; external testers |
| 12. Policies and programme | Governance, risk assessments, vendor management | Audit Manager collects evidence against the PCI DSS framework |

**AWS Artifact** provides AWS's own PCI DSS attestation and SOC reports, which Corvane's assessor uses for the AWS
side of the **shared responsibility model** — AWS is responsible for the security *of* the cloud (facilities,
hardware, the services themselves), and Corvane for security *in* the cloud (its configuration, data, identities
and code).

### Other regimes

| Regime | Applies to | What it asks, briefly | Where the design addresses it |
|---|---|---|---|
| PCI PIN Security | Issuing PIN verification, acquiring PIN translation | Keys and PINs only in certified HSMs, strict key management | Payment Cryptography (Part 15) |
| PCI 3DS | 3-D Secure components | Security of the 3DS server and access control server | Vendor-provided, certified (Part 31) |
| SOC 1 and SOC 2 | Both businesses, for customers' auditors | Controls over financial reporting and security | Evidence from Config, CloudTrail, Audit Manager |
| Sarbanes-Oxley (if listed) | Financial reporting | Controls over the ledger and its changes | Immutable ledger, change approvals (Parts 12, 29) |
| US banking supervision and the Gramm-Leach-Bliley Act | Corvane Card | Information security programme, third-party risk, resilience | Whole design; multi-Region resilience |
| NYDFS cybersecurity regulation | If licensed in New York | Specific cybersecurity controls, MFA, incident reporting | Parts 24, 25 |
| GDPR | EU data | Lawful processing, minimisation, erasure, residency of transfers | EU geography, crypto-shredding (Parts 4, 23) |
| PSD2 strong customer authentication | EU online payments | Two-factor authentication of payers | 3-D Secure (Part 9) |
| DORA (EU Digital Operational Resilience Act, applying since January 2025) | EU financial entities | ICT risk management, resilience testing, incident reporting, oversight of critical ICT providers including cloud | Multi-Region design, fault-injection testing, documented exit and concentration-risk analysis (Parts 26, 33) |
| RBI payment data storage directive | India | Payment system data stored only in India | India geography, Aurora design (Part 4) |
| Anti-money-laundering and sanctions rules | Both businesses | Customer due diligence, monitoring, screening, reporting | Parts 19, 20 |

---

## Part 26 — Resilience engineering: failure domains, static stability, and failover

### The failure domains, from smallest to largest

A **failure domain** is a set of components that can fail together. Corvane's design assigns a containment
mechanism to each:

| Failure domain | Example | Containment | Who acts |
|---|---|---|---|
| Process or pod | A pod runs out of memory | Kubernetes restarts it; other replicas serve | Automatic |
| Node | An EC2 instance fails | Pods rescheduled; capacity spread so the rest carry the load | Automatic |
| Availability Zone | Power or network problem in one AZ | Zonal shift away from the AZ; the other two AZs carry the load | Automatic |
| Cell | Bad deployment, bad data, runaway tenant | Only that cell's customers affected; rollback | Automatic rollback, people investigate |
| Regional AWS service | DynamoDB or EKS impaired in one Region | Region removed from traffic; other Regions continue | Automatic for Tier 0; runbook for Tier 1 |
| Whole Region | Region unreachable | As above | As above |
| External partner | A network's link, a bank's SFTP server | Redundant links; retries; deadlines with margin | Automatic, then people |
| Two Regions at once, or a whole geography | Extremely rare | Network stand-in processing; Region-local mode by human decision (Part 27) | People |

### Static stability, made concrete

Part 2 stated the principle: recovery must use capacity that is already running and actions that do not
depend on a control plane. In practice this means four things.

**1. Capacity is already there, at both the Region and the AZ level.** Each US Region runs capacity for 7,650
authorizations per second (Part 4), spread evenly across three AZs at 2,550 each. Check both single failures:

- *A Region is lost.* The other two Regions carry 15,300 per second between them: 2 Regions × 7,650 = 15,300.
  Enough.
- *An AZ is lost in a Region at normal load.* At the design point, each of three healthy Regions normally
  carries 15,300 ÷ 3 = 5,100 per second. Its two remaining AZs provide 2 × 2,550 = 5,100. Exactly enough.

So the same provisioning covers either single failure without extra cost. It does not cover a Region loss
and an AZ loss elsewhere at the same time at the design point; at today's real peak (half the design point)
it does. Corvane accepts that.

On top of the running capacity, **EC2 On-Demand Capacity Reservations** hold instance capacity in every AZ
for the Tier 0 node pools, so that a replacement instance is always available even when an AZ is short of
capacity during a regional event.

**2. Caches keep the data plane running without the control plane.** Every Tier 0 pod holds what it needs —
cell map, BIN table, rules, models, configuration — and keeps using the last good copy if it cannot refresh.

**3. Failover is triggered by data-plane mechanisms.** The table below separates the mechanisms Corvane
relies on in an emergency from those it avoids:

| Data-plane mechanisms (relied on) | Control-plane actions (avoided for Tier 0) |
|---|---|
| Global Accelerator health checks removing a Region | Editing Global Accelerator endpoint weights |
| Route 53 health checks and failover records | Creating or editing Route 53 records |
| **ARC routing controls**, whose state is served by a cluster spread across five Regions | Launching instances, scaling node groups |
| ARC zonal shift and zonal autoshift | Creating or modifying load balancers |
| Network equipment routing away from unresponsive endpoints | Changing IAM policies or security groups |

**4. Tier 1 may use control-plane actions, because its time allows retries.** Ledger failover uses Aurora
Global Database's failover API — a control-plane call. That is acceptable because the ledger is not on the
authorization path and has a 15-minute RTO; if the call fails, it is retried, and authorizations are
unaffected while it waits.

### Zones: zonal shift and zonal autoshift

**ARC zonal shift** moves traffic away from one AZ for load balancers and EKS clusters, temporarily, with one
action. **Zonal autoshift** lets AWS start that shift itself when AWS's own monitoring detects an AZ
impairment. Corvane enables autoshift on every Tier 0 load balancer and EKS cluster, and also runs its own
detector: if one AZ's p99 latency or error rate is an outlier compared with the other two for five minutes, a
Lambda function starts a zonal shift. Many AZ problems are **gray failures** — degraded, not dead — which
health checks miss because the components still answer, slowly.

Autoshift includes periodic **practice runs**, in which AWS shifts traffic away from an AZ for a short time on
a schedule. Corvane leaves them on; a zonal shift capability that has never been exercised in production is
not one you can trust.

### Regions: how a failed Region is removed

For **merchant API traffic**, each Region's ALB is a Global Accelerator endpoint with a health check against a
**deep health endpoint**: a path that succeeds only if the Region can do a real authorization's work —
write a synthetic fence item to the strongly consistent table, call the vault, reach a network adapter.
When the deep check fails, Global Accelerator stops sending new connections to the Region.

Deep health checks have a known danger: if a *shared* dependency fails everywhere (a bug in the vault
deployed to every Region), every Region fails its deep check at once. Global Accelerator handles this by
**failing open** — when all endpoints are unhealthy, it sends traffic to all of them — which is the right
behaviour, since removing every Region would guarantee an outage. Corvane's deep checks also exclude
dependencies that are not Region-specific.

For **issuing traffic from the networks**, the gateways in a Region stop answering the networks' heartbeat
(`0800` echo) messages when the Region's deep health fails, and the networks' equipment routes to Corvane's
endpoints in other Regions.

For **deliberate evacuation** — "take `us-east-2` out now, we are worried" — Corvane uses **ARC routing
controls**: on/off switches whose state is read by the health checks, so turning a switch off makes the
Region's endpoints report unhealthy. Routing controls have **safety rules**: Corvane's rule refuses any change
that would leave fewer than two US Regions on.

### Region switch for everything else

Removing a Region from Tier 0 traffic is automatic. The Tier 1 and Tier 2 work in that Region must then be
moved: ledger writers failed over, batch workflows restarted elsewhere, single-active consumers moved.
**ARC Region switch** (generally available since August 2025) orchestrates this as a **plan** — a sequence of
steps with dependencies, approvals and execution blocks for Aurora Global Database failover, routing
controls, scaling checks, and custom actions (Lambda functions and Step Functions) — and runs it from a Region
that is not the one failing.

```mermaid
sequenceDiagram
    autonumber
    participant HC as Health checks and GA
    participant N as Card networks
    participant OP as On-call engineer
    participant RS as ARC Region switch, run from us-east-1
    participant AU as Aurora Global Database
    participant K as Consumers and batch
    Note over HC,N: 0 to 60 seconds, automatic, Tier 0
    HC->>HC: us-east-2 deep checks fail, GA removes it
    N->>N: us-east-2 gateways stop answering echoes, networks route elsewhere
    Note over OP,K: 1 to 15 minutes, Tier 1
    OP->>RS: Start plan, deactivate us-east-2
    RS->>AU: Fail over 16 ledger clusters whose writers were in us-east-2
    AU-->>RS: Writers promoted in us-east-1 and us-west-2
    RS->>K: Move single-active consumers and batch schedules
    RS-->>OP: Plan complete, ledger posters replaying from MSK
```

The plan is executed once a quarter as a game day, in production, against the canary cells.

### Overload, priorities and load shedding

Failures often arrive as overload: a Region is lost, and the survivors receive 50% more traffic; a
dependency slows, and requests pile up. A system that queues work it cannot finish becomes slower for
everyone, and because callers time out and retry, it can end up doing work whose answers no one is waiting
for — a **metastable failure**, which persists even after the original cause is gone. (The
`AWSLoadBalancingAutoscaling/` collection covers metastable failures in depth.)

Corvane's protections:

- **Priority classes.** Every request carries a priority set at the gateway: new authorizations and issuing
  decisions highest; captures, refunds and voids next; API reads next; dashboard and reporting lowest. Under
  overload, services shed the lowest priority first.
- **Admission control, not queues.** Each service limits concurrent requests (Envoy's adaptive concurrency
  limiting adjusts the limit from observed latency) and rejects excess immediately with a retryable error,
  rather than queueing it.
- **Deadlines propagate.** The gateway sets a deadline from the budget (150 ms for Corvane's part on the
  acquiring side), and every downstream call carries the remaining time. A service that receives a request
  with 3 ms left and needs 10 ms rejects it at once instead of doing work that will be thrown away.
- **Retries happen at one layer only,** with a retry budget (retries may add at most 10% to a dependency's
  traffic) and jittered exponential backoff. **Authorizations are never retried automatically** toward the
  network; the reversal-first rule of Part 9 applies.
- **Circuit breakers** stop calling a dependency that is failing and give it time to recover.

### Backups, and protection against deliberate destruction

Replication protects against hardware and Region failure. It does not protect against a deleted table, a bad
migration, or an attacker with credentials, because replication faithfully copies the damage. So:

| Store | Protection |
|---|---|
| DynamoDB tables | Point-in-time recovery (any second in the last 35 days); deletion protection enabled; AWS Backup copies to a **logically air-gapped vault** in another account |
| Aurora ledgers | Automated backups and snapshots; AWS Backup cross-account and cross-Region copies; deletion protection |
| S3 buckets | Versioning; Object Lock on evidence, statements and archives; replication to another account |
| Ledger history | Hash chain with locked digests (Part 12) detects tampering even if backups are also compromised |

A **logically air-gapped vault** in AWS Backup is locked (backups cannot be deleted before their retention ends,
by anyone) and can be shared to a separate recovery account, so that an attacker who compromises Corvane's
production accounts cannot destroy the backups. SCPs deny deleting tables, clusters and backup vaults except
by a dedicated break-glass role.

### Proving it works: fault injection

Resilience that has not been tested is a hypothesis. Corvane runs **AWS Fault Injection Service (FIS)**
experiments on a schedule, first in a production-like environment and then, for the safer ones, against the
canary cells in production:

| Experiment | FIS capability | What it proves |
|---|---|---|
| AZ power interruption | FIS scenario for an AZ power interruption | Tier 0 rides through an AZ loss; zonal shift works |
| Cross-Region connectivity loss | FIS scenario for cross-Region connectivity disruption | Strongly consistent writes fail cleanly in the isolated Region; deep checks remove it |
| Throttling from DynamoDB or KMS | Injected API throttling errors | Retry budgets and circuit breakers prevent amplification |
| Pod and node termination in EKS | EKS actions | Capacity and disruption budgets hold |
| Latency added to a dependency | Network disruption actions | Deadlines and admission control shed load correctly |
| Aurora writer failure | RDS failover action | Ledger posters resume without duplicates |
| MSK broker failure | Broker reboot | Producers and consumers recover; authorizations unaffected |

**AWS Resilience Hub** records each application's RTO and RPO targets, assesses the deployed architecture
against them, and tracks drift — for example, a new table created without point-in-time recovery.

---

## Part 27 — Failure walkthroughs: what happens when things go wrong

Each walkthrough states what fails, how it is detected, what happens automatically, what customers see, and
what people do afterwards.

### 1. One Availability Zone in `us-east-1` degrades

*What fails:* network packet loss in one AZ raises latency for some calls without making anything fully
unhealthy.

*Detection:* Corvane's AZ-outlier detector sees that AZ's p99 for strongly consistent writes at 180 ms against
22 ms in the other two, for five minutes. AWS's own monitoring may start zonal autoshift first.

*Automatic response:* zonal shift moves load-balancer and EKS traffic away from the AZ. The remaining two AZs
carry the Region's load (the capacity arithmetic above).

*Customer impact:* elevated latency on a fraction of `us-east-1` traffic for a few minutes; a small number of
requests exceed the merchant's client timeout and are retried with the same idempotency key, which is safe.

*Afterwards:* the shift is removed once AWS reports recovery and the outlier detector is quiet for an hour.

### 2. `us-east-1` is lost entirely at the Black Friday peak

*What fails:* the Region is unreachable.

*Detection and response:* within about 30 seconds, Global Accelerator health checks remove `us-east-1`;
the networks stop reaching its issuing gateways and route to `us-east-2`. The strongly consistent tables
continue in `us-east-2` and `us-west-2`, which form a majority. Issuing writes from `us-east-2` now need
`us-west-2`'s acknowledgement, so issuing p99 rises to about 150 ms.

*Customer impact:* requests in flight in `us-east-1` at the moment of failure fail. At the US peak of 7,650 per
second, with about a third in `us-east-1` and roughly half a second of acquiring work in flight per request,
about 7,650 × ⅓ × 0.5 ≈ **1,300 requests** are cut off mid-flight. Merchants retry with the same idempotency
key; for each retry, the fence table either shows no record (the payment never started, so it is processed
fresh) or shows the payment in `authorizing` with a trace number (the recovery process in a healthy Region
marks it `unknown` after the network timeout and sends a reversal). Issuing requests in flight are re-sent by
the networks or decided by stand-in.

*Afterwards:* the Region switch plan fails over the ledgers whose writers were in `us-east-1`, and moves
single-active consumers. When `us-east-1` returns, it is re-added at 10% traffic, then 50%, then fully, after
its tables have caught up.

### 3. `us-east-1` is cut off from the other Regions but still reachable from the internet

*What fails:* a network partition between Regions. `us-east-1` can receive merchants' requests but cannot
replicate.

*Why this is different from scenario 2:* `us-east-1` is alive and receiving traffic, so nothing "removes" it
automatically unless its own checks notice.

*Detection and response:* every strongly consistent write in `us-east-1` fails, because it cannot reach a
majority. The deep health check, which performs exactly such a write, fails, and Global Accelerator removes
the Region. Until then, `us-east-1` declines to make any money decision it cannot record — which is the
property Part 11 chose the strongly consistent table for. No double approval and no over-limit approval is
possible.

*The subtle case:* a fence write that was acknowledged just before the partition (replicated to `us-east-2`),
for a request that `us-east-1`'s network adapter then sent to the network. The outcome cannot be recorded. The
recovery process in `us-east-2` sees a fence in `authorizing` owned by a Region whose lease has expired, waits
for the network timeout, marks it `unknown`, and sends a reversal through its own network adapter. The merchant
retries with a new key. Priya is left with at most one hold, which is the rule that matters.

### 4. Two of the three US Regions are lost at once

*What fails:* something extremely rare — two Regions unavailable together. The strongly consistent tables have
no majority, so **no strongly consistent write succeeds anywhere**.

*What happens automatically:* nothing can be approved by Corvane's normal path. On the issuing side, the
networks' **stand-in processing** decides on Corvane Card's behalf within seconds, using the parameters Corvane
configured (approve up to $250 for cards in good standing). On the acquiring side, payments fail and merchants'
own fallback logic (many large merchants have a second PSP) takes over.

*The human decision: Region-local mode.* If only one Region is alive, a single-Region table is consistent with
itself: there is nobody else writing. Corvane has a **Region-local mode** in which the surviving Region uses
local fence and account tables, seeded from the last replicated state, and records every decision for
reconciliation. But automation cannot safely decide to enter it: from inside `us-west-2`, "the other two Regions
are down" and "I am cut off from two Regions that are still running" look identical. If `us-west-2` entered
local mode while the others were alive, both sides would approve against the same credit — the exact failure
Part 11 exists to prevent. So entering local mode is a **human decision**, confirmed against AWS's status
information and Corvane's external monitoring, and executed by flipping an **ARC routing control** — whose
state is served from five Regions and is therefore readable even in this situation.

*The exposure while stand-in is deciding, derived.* Suppose the decision takes 20 minutes.

- Issuing requests in 20 minutes at the US average: 500 × 1,200 seconds = **600,000**.
- Stand-in approves about 85% of them: **510,000 approvals**, about 510,000 × $47 ≈ **$24 million**.
- Over-limit risk: suppose 2% of those approvals are for accounts within $250 of their limit, and the average
  overshoot is $60: 510,000 × 0.02 × $60 ≈ **$612,000** of over-limit balances. Most cardholders still repay;
  at a 5% loss rate on that amount, the expected loss is about **$31,000**.
- Fraud risk: stand-in's rules are cruder. If fraud rises from 0.05% to 0.30% of value, the extra fraud is
  0.25% × $24 million ≈ **$60,000**.
- Expected loss: about **$91,000** for the 20 minutes.

Compare declining everything instead: 510,000 legitimate purchases refused, about $24 million of cardholder
spending turned away, roughly 1.8% × $24 million ≈ **$430,000** of interchange forgone, plus the harm to
customers stranded at checkouts. Approving through stand-in is clearly the better choice, which is why Corvane
configures stand-in parameters generously for good-standing accounts and reviews them quarterly.

### 5. A faulty release reaches one cell

*What fails:* a new version of the payment service mishandles a rare currency and returns errors for 3% of that
cell's requests. It passed the canary cell, which had no traffic in that currency.

*Detection and response:* the deployment's automated analysis (Part 29) compares the cell's error rate and
approval rate with the cells not yet updated, sees the difference within four minutes, and rolls back.

*Customer impact, derived:* a US acquiring cell carries about 775 ÷ 24 ≈ 32 authorizations per second on average.
3% of 32 per second for 240 seconds is about **230 failed requests** — around 0.04% of the year's error budget.
Without cells, the same release reaching all of US acquiring would have failed 24 times as many before rollback,
and with a global rollout, more.

### 6. A fraud rule that declines everything is published

*What fails:* an analyst publishes a rule with an inverted condition. It would decline every payment.

*Detection and response:* AWS AppConfig runs the rule set through **validators** (a schema check and a Lambda
function that replays a sample of yesterday's payments and rejects any rule set that changes the decline rate by
more than two percentage points). This one is rejected before deployment. Had it passed, AppConfig's deployment
strategy releases configuration cell by cell with a bake time, and a CloudWatch alarm on the cell's approval rate
triggers AppConfig's automatic rollback.

*Lesson:* configuration is code that skips code review unless you build the review in. At Corvane, configuration
changes have caused as many incidents as code changes, so they get the same staged rollout.

### 7. The fibre to one colocation facility is cut

*What fails:* both Direct Connect connections from the Virginia cage go down.

*Response:* BGP withdraws the routes within seconds (Bidirectional Forwarding Detection speeds this up), and
traffic to and from Visa and Mastercard flows through the Ohio-area cage. The networks' equipment in Virginia is
also unreachable from Corvane, so the networks route to their equipment in the other cage.

*Customer impact:* a few seconds of failed or retried messages. This is why there are two facilities with two
connections each — AWS calls this the **maximum resiliency** model for Direct Connect.

### 8. AWS Payment Cryptography is impaired in `us-east-1`

*What fails:* card verification calls in `us-east-1` time out.

*Response:* the issuing gateway's cryptography client fails over to the Payment Cryptography endpoint in
`us-east-2`, reached through a VPC endpoint there over Cloud WAN. Because the keys are replicated by
multi-Region key replication, the same key identifiers work. The extra 12 ms round trip fits in the spare budget.
If both eastern Regions' endpoints fail, the gateways mark issuing unhealthy and stand-in takes over.

### 9. The MSK cluster in `us-east-2` is unavailable for 30 minutes

*Response:* authorizations are unaffected (Part 13). The relays stop publishing and wait; DynamoDB Streams
retain the changes. Consumers in `us-east-2` stop.

*Customer impact:* webhooks and notifications for payments recorded through `us-east-2` are delayed up to 30
minutes. No money decision is affected.

*Recovery, derived:* 30 minutes of the Region's event production at roughly the US average (about 17.5 MB/s
across the US, a third of it in `us-east-2`) is about 5.8 MB/s × 1,800 seconds ≈ 10.5 GB of backlog. Consumers
sized to process at three times the normal rate drain it in about 15 minutes.

### 10. Aurelia Sneakers launches a product

*What happens:* traffic for one merchant jumps to 2,400 authorizations per second for three minutes.

*Containment:* Aurelia is in a dedicated cell sized for its launches, so no other merchant shares its pods,
tables or ledger (Part 5). Fence items are keyed by idempotency key, so writes spread across DynamoDB partitions.
Aurelia's ledger balance account is split into sub-accounts (Part 12). Its webhooks go through fair queues, so its
burst of 7,200 webhooks a second does not delay other merchants'. Aurelia's per-merchant rate limit is set above
its contracted peak, so excess beyond that is rejected with a retryable error rather than degrading its cell.

### 11. A network sends the same clearing file twice

*Response:* the second file's hash matches an entry in the file manifest, and the file is rejected before parsing
(Part 17). If the network regenerated the file with a new header — so the hash differs — every record still
carries the network's record identifier, and the posting service's idempotent writes ignore records already posted.

*Customer impact:* none. Without these two checks, roughly 9.7 million cardholders would see a purchase posted twice.

### 12. An attacker with production credentials tries to destroy data

*Response:* SCPs deny deleting tables, clusters and backup vaults except by the break-glass role; deletion
protection is enabled on every database; backups are in a logically air-gapped vault in another account. If ledger
rows were modified directly in the database, the next day's hash-chain verification would fail against the digests
locked in the evidence vault.

*Recovery:* restore from point-in-time recovery to the moment before the attack, then replay events from MSK and
reconcile against the strongly consistent tables and the network's records.

### 13. AWS control planes in `us-east-1` are degraded, but data planes work

*What fails:* new instances cannot be launched, DNS records cannot be changed, IAM changes propagate slowly.

*Response:* nothing. Corvane's Tier 0 path needs none of these to keep running, because capacity is pre-provisioned
and failover uses only data-plane mechanisms. The deployment pipeline pauses until the control planes recover.

---

## Part 28 — Observability: measuring money, not just servers

### Why error rates are not enough

Consider a deployment that changes how one field of the ISO 8583 message is filled — say, the point-of-service
entry mode for stored cards. Nothing errors. Every service returns success. Every dashboard is green. But one
large issuer interprets the new value as suspicious, and its approval rate on Corvane's traffic falls from 91% to
64%. Merchants lose sales; nothing in Corvane's technical monitoring notices.

Payment systems fail in this way more often than they crash. So the most important signal is not "did my service
return an error" but "**did the payment outcome distribution change**".

### What Corvane measures

| Category | Signal | Dimensions | Why |
|---|---|---|---|
| Availability | Successful responses ÷ valid requests | Region, cell, endpoint | The SLO in Part 2 |
| Latency | p50, p99, p99.9 of Corvane's own processing | Region, cell, endpoint | The budgets in Parts 9 and 10 |
| **Approval rate** | Approved ÷ attempted | Network, issuer (top 200 plus "other"), card country, merchant category, entry mode, cell | Catches silent failures like the one above |
| Decline-code mix | Share of each decline reason | Same | A shift from "insufficient funds" to "do not honor" means something changed |
| Unknown outcomes | Payments in `unknown`, and their age | Region, network | Timeouts and partitions |
| Money integrity | Unbalanced journal transactions (must be zero), events without journal transactions after 10 minutes, hash-chain verification | Cell | Ledger correctness |
| Reconciliation | Break counts and values per category | Network, currency | Part 18 |
| Timeliness | Clearing files sent before cut-off, webhook delivery delay, notification delay, statement run duration | Network, Region | Batch deadlines |
| Fraud | Fraud basis points, false-decline estimates, model score distribution | Product, model version | Model drift |

The dimension lists are deliberately bounded. "Issuer" has thousands of values; publishing a metric per issuer
per cell per Region would create millions of time series. Corvane publishes the top 200 issuers by volume
individually and groups the rest, and uses **CloudWatch Contributor Insights** — which finds the top contributors
to a metric from logs, without a pre-defined dimension — to answer "which issuer is this coming from?" when an
alarm fires.

### The tools

```mermaid
flowchart LR
    SVC["Services on EKS and EC2"] -->|"OpenTelemetry SDK"| ADOT["AWS Distro for<br/>OpenTelemetry collectors"]
    ADOT -->|"traces, tail-sampled"| XR["AWS X-Ray"]
    ADOT -->|"Kubernetes and service metrics"| AMP["Amazon Managed<br/>Service for Prometheus"]
    SVC -->|"structured logs,<br/>embedded metrics"| CWL["CloudWatch Logs<br/>data protection masks card numbers"]
    CWL --> CWM["CloudWatch metrics"]
    FL["Flink approval-rate job"] --> CWM
    SYN["CloudWatch Synthetics<br/>test payments every minute"] --> CWM
    CWM --> AL["Anomaly-detection and<br/>burn-rate alarms"]
    AMP --> AMG["Amazon Managed Grafana"]
    CWM --> AMG
    AL --> PD["PagerDuty"]
    AL --> AUTO["Automated actions<br/>zonal shift, rollback"]
```

| Tool | Corvane's use |
|---|---|
| **CloudWatch metrics and alarms** | Business and SLO metrics, published through the embedded metric format in logs; anomaly-detection alarms that learn daily and weekly patterns; composite alarms that combine signals to reduce noise |
| **CloudWatch Application Signals** | SLOs per service with error budgets and burn rates |
| **CloudWatch Logs** with **data protection policies** | Structured logs; card numbers and other sensitive patterns are detected and masked at ingestion, as a second net behind the rule that services never log them |
| **AWS X-Ray** with **AWS Distro for OpenTelemetry** | Distributed traces across services; the collectors keep every trace with an error or high latency, and a small sample of the rest (tail-based sampling) |
| **Amazon Managed Service for Prometheus** and **Amazon Managed Grafana** | Kubernetes and infrastructure metrics, and engineers' dashboards |
| **CloudWatch Synthetics** | Canaries that run a real test payment every minute in every Region, for every network, using Corvane's own test cards, followed by a void — the most direct proof that the whole path works |
| **CloudWatch Internet Monitor** | Internet-side reachability and latency from merchants' networks to Corvane |
| **PagerDuty** (non-AWS) | Paging and incident coordination; AWS Systems Manager Incident Manager closed to new customers in November 2025 |

### Alerting on SLO burn rate

Corvane pages people on **error-budget burn rate**, not on raw thresholds. A burn rate of 1 means the service is
consuming its error budget exactly as fast as the year allows. Corvane pages when the burn rate over the last hour
exceeds 14 *and* over the last five minutes exceeds 14 — a level that would exhaust the year's budget in about 26
days (365 ÷ 14) — and raises a ticket for slower burns. The two windows together make alerts both fast and
resistant to brief spikes.

### What observability costs, roughly

Logging is the expensive part. If each authorization produces about ten log lines of 400 bytes across the services
it touches, that is 151.2 million authorizations a day × 4 KB ≈ **605 GB of logs a day**. At about $0.50 per GB
ingested, that is about $300 a day, roughly **$9,000 a month** — before retention, metrics and traces. Corvane keeps
logs searchable for 30 days, then in S3 for the audit period, and logs at debug level only for sampled requests.

---

## Part 29 — Delivering change safely: pipelines, waves, and kill switches

### The pipeline

| Stage | Tooling | Notes |
|---|---|---|
| Source and review | GitHub (non-AWS) | Two approvals for Tier 0 services; CDE repositories have separate owners |
| Build and test | AWS CodeBuild | Unit, integration and contract tests; Arm images for Graviton |
| Image registry | **Amazon ECR** | Images scanned by **Amazon Inspector**; signed with **AWS Signer**; EKS admission control rejects unsigned images |
| Infrastructure | **AWS CDK** generating **CloudFormation**; **StackSets** for organisation-wide baselines | Terraform is an equally reasonable choice; the important property is that all infrastructure is code, reviewed and deployed through the pipeline |
| Application deployment | Argo CD (non-AWS, GitOps) and Argo Rollouts to EKS | Each cluster pulls its desired state from Git |
| Orchestration across waves | **AWS CodePipeline** | Promotes a release from wave to wave, with bake times and alarm checks |

### Deploying in waves

A release reaches production cell by cell and Region by Region, waiting between steps (the **bake time**) and
checking health before continuing:

```mermaid
flowchart LR
    W0["Wave 0<br/>canary cells,<br/>one Region"] -->|"bake 1 hour"| W1["Wave 1<br/>canary cells,<br/>all Regions"]
    W1 -->|"bake 1 hour"| W2["Wave 2<br/>one ordinary cell<br/>per geography,<br/>one Region"]
    W2 -->|"bake 2 hours"| W3["Wave 3<br/>10 percent of cells,<br/>one Region"]
    W3 -->|"bake 2 hours"| W4["Wave 4<br/>all cells,<br/>first Region"]
    W4 -->|"bake 4 hours"| W5["Wave 5<br/>all cells,<br/>remaining Regions,<br/>one at a time"]
```

Two rules make waves effective:

- **Never two Regions of the same geography in one wave.** If a release is bad, at least two US Regions must still
  have the old version, so Region failover is a way out.
- **Compare against cells not yet updated.** Argo Rollouts' analysis compares error rate, latency and approval rate
  in updated cells against cells still on the old version at the same moment. That cancels out time-of-day effects
  that make absolute thresholds noisy.

A full rollout takes one to two days. Urgent fixes use shorter bake times but the same order.

### Configuration is deployed like code

Fraud rules, thresholds, rate limits, feature flags, cut-off times and network parameters live in **AWS AppConfig**,
not in code, because they change many times a day. AppConfig provides what makes that safe:

- **Validators** that reject bad configuration before it is deployed (Part 27, scenario 6).
- **Deployment strategies** that release configuration gradually — for example, to one cell every six minutes — with
  a bake time.
- **Automatic rollback** when a named CloudWatch alarm fires during deployment.
- **Feature flags** and **kill switches**: every new feature ships disabled behind a flag, and can be turned off in
  seconds without a deployment.

Services read configuration through the AppConfig agent running beside them, which caches the last good version — so
if AppConfig itself is unavailable, services keep the configuration they have (Part 3).

### Changing data safely

- **Schema changes follow expand-and-contract**: add the new column or attribute; deploy code that writes both and
  reads either; backfill; deploy code that reads only the new one; remove the old. No single deployment both changes
  a schema and depends on the change.
- **Event schemas** are versioned in the Glue Schema Registry with backward-compatibility checks, so a producer cannot
  publish an event its consumers cannot read.
- **The strongly consistent tables cannot change consistency mode or be converted after creation** (Part 11), so a
  change in their key design means creating new tables and migrating, cell by cell, using the same procedure as
  moving a merchant between cells.

### Preparing for peak season

Black Friday is the one day of the year the design point exists for, so it gets its own preparation:

- **A change freeze** from mid-November to early December: only fixes for active incidents are deployed.
- **Load tests** at 1.5 times the expected peak, using synthetic payments in the canary cells and a production-sized
  staging environment.
- **Pre-warming**: DynamoDB **warm throughput** settings raise each table's ready capacity ahead of the peak, so that
  the first minute of a surge does not meet partitions that have not yet split; MSK partitions and EKS node pools are
  confirmed; **service quotas** are reviewed against the design point.
- **Capacity reservations** for every Tier 0 node pool are confirmed in every AZ.
- **Game days** in October rehearse scenarios 1, 2, 5 and 7 from Part 27.

---

## Part 30 — Capacity and cost, derived

This part estimates what Corvane's AWS bill looks like, to show where the money goes and which design choices
move it. The prices are rounded list prices (with the stated discounts) and the volumes come from Part 1. Treat
every figure as an order of magnitude, not a quote.

### Compute

From Part 8, each US Region runs about 2,000 vCPUs for all services. EU Regions are each provisioned for 4,200
authorizations per second against the US's 7,650, so they need about 55% as much: about 1,100 vCPUs each. Indian
Regions need about 20%: about 400 vCPUs each.

- Nodes, at 16 vCPUs per `m7g.4xlarge`: US 3 × 125 = 375; EU 2 × 69 = 138; India 2 × 25 = 50. Total **563 nodes**.
- On-demand at about $0.65 per hour: 563 × $0.65 × 730 hours ≈ **$267,000 a month**.
- With Compute Savings Plans (a commitment to a steady hourly spend in return for a discount — about 30% here):
  ≈ **$188,000**.
- Add network gateways (42 small network-optimised instances), batch and EMR on Spot, and EKS cluster fees:
  compute in total ≈ **$240,000 a month**.

### DynamoDB

DynamoDB on-demand charges per **write request unit** (one write of up to 1 KB; about $0.625 per million) and per
**read request unit**, and for global tables each write is charged again in every replica Region.

- **Strongly consistent fences, US acquiring:** 108 million × 30.4 days × 62% ≈ 2.04 billion requests a month,
  about 3 write units each (two fence writes and a later capture update), in 3 replicas: 2.04 billion × 3 × 3 ≈
  18.3 billion units ≈ **$11,000**.
- **Strongly consistent account items, issuing:** 43.2 million × 30.4 ≈ 1.31 billion requests, about 4 units each
  (a 2 KB item written at authorization and again at clearing or expiry), in 3 replicas ≈ 15.8 billion units ≈
  **$10,000**.
- **Payment documents (eventual consistency):** about 4 writes of 4 KB over each payment's life, 16 units per
  request; US: 2.04 billion × 16 × 3 replicas ≈ 98 billion units ≈ **$61,000**; EU: about **$18,000**.
- Issuing card and transaction-view tables, EU fences, reads, vault: about **$43,000** together.
- Storage, about 150 TB across all replicas (documents kept for 120 days, Part 23) at $0.25 per GB-month ≈
  **$37,000**.
- Total on-demand ≈ **$180,000 a month**.

Notice that in the US the **payment documents cost about five times as much as the strongly consistent fence
writes** ($61,000 against $11,000), purely because they are four times larger and written more often. Shrinking the document (moving rarely-read metadata to S3) or
writing it fewer times saves more than any change to the money-state store. At steady, predictable volume,
switching the largest tables to **provisioned capacity with reserved capacity** would cut their write cost by
more than half; Corvane keeps on-demand only for tables with unpredictable load.

### Aurora ledgers

There are 62 ledger clusters (56 shared cells and 6 dedicated). Each has a writer and a reader in its primary
Region and one instance in its Global Database secondary — three instances, I/O-Optimized, of mixed sizes
averaging about $2.20 an hour.

- Instances: 62 × 3 × $2.20 × 730 ≈ $299,000; with one-year reserved instances (about 35% off) ≈ **$194,000**.
- Storage: about 3.5 TB per cluster on average, stored in two Regions, at about $0.225 per GB-month:
  62 × 7,000 GB × $0.225 ≈ **$98,000**.
- Total ≈ **$290,000 a month** — the largest single item, and a direct cost of having 62 independent ledgers
  rather than one.

### The full estimate

| Component | Basis | Approximate monthly cost |
|---|---|---|
| Compute | 563 nodes with Savings Plans, gateways, batch, EKS | $240,000 |
| DynamoDB | On-demand, as derived | $180,000 |
| Aurora ledgers | 62 clusters, reserved | $290,000 |
| MSK | 32 Express brokers, storage, Replicator, Connect (rough) | $60,000 |
| Networking and edge | Direct Connect ports, Network Firewall, Cloud WAN, centralised VPC endpoints, WAF and Fraud Control, CloudFront, Shield Advanced, Global Accelerator, inter-Region transfer | $115,000 |
| AWS Payment Cryptography | About 1.3 billion issuing calls, card-present acquiring | $75,000 |
| Security services | GuardDuty, Security Hub, Config, Inspector, Macie, CloudTrail data events, KMS | $90,000 |
| Observability | Logs, metrics, traces, Prometheus, Synthetics | $50,000 |
| Data platform and machine learning | S3 and S3 Tables, Firehose, Flink, EMR and Glue, Athena, Redshift, OpenSearch, SageMaker AI, Neptune Analytics, Bedrock | $290,000 |
| Workflows and messaging | Step Functions, SQS, SNS, EventBridge | $30,000 |
| Customer communications | SES, push, SMS, Amazon Connect minutes | $250,000 |
| **Total** | | **about $1.67 million a month, about $20 million a year** |

Non-AWS costs — colocation cages, network and bank fees, vendors — are excluded.

```mermaid
pie showData
    title Approximate monthly AWS cost by component, thousands of dollars
    "Aurora ledgers" : 290
    "Data platform and ML" : 290
    "Customer communications" : 250
    "Compute" : 240
    "DynamoDB" : 180
    "Networking and edge" : 115
    "Security services" : 90
    "Payment Cryptography" : 75
    "MSK" : 60
    "Observability" : 50
    "Workflows and messaging" : 30
```

### Cost per authorization

Corvane handles 55.19 billion authorizations a year, about 4.6 billion a month. $1.67 million ÷ 4.6 billion ≈
**$0.00036 per authorization** — about four-hundredths of a cent. Corvane Payments earns about $1.44 on a $129
payment (Part 0). The whole platform's AWS bill is roughly a tenth of a percent of revenue.

### Is the redundancy worth paying for?

The redundancy for Region failure costs, roughly: one third of US compute (the extra 0.5× of a 1.5× provision),
the third replica's writes and storage in DynamoDB, and the Aurora secondaries — on the order of **$100,000 a
month, $1.2 million a year**.

What does an hour of US outage cost? US acquiring volume is $1.83 trillion × 62% ÷ 8,760 hours ≈ **$130 million an
hour** on average. At a net revenue of about 0.8% of volume, that is about $1.0 million of Corvane Payments revenue
an hour, plus about $1.4 million an hour of interchange for Corvane Card ($689 billion × 1.8% ÷ 8,760), before
merchants' lost sales, contractual penalties and lost customers. At peak season, multiply by two or three. The
redundancy pays for itself if it prevents a single half-hour peak-season outage a year. This is the arithmetic behind
the statement in Part 0 that, at this scale, availability — not the infrastructure bill — is the binding constraint.

### Costs that surprise people

- **Interface VPC endpoints.** Each interface endpoint costs about $0.01 an hour per AZ. Twenty-five AWS services,
  three AZs, in each of 150 VPCs would be 11,250 endpoint-AZs, about **$82,000 a month**. Centralising endpoints in
  one shared VPC per Region, with DNS shared through Route 53 Resolver rules, cuts that to about $4,000.
- **SMS.** One-time codes by SMS cost about a cent each in the US, more abroad. Thirty million a month would be about
  $300,000. Corvane uses passkeys and push approvals first and keeps SMS as a fallback, which is why communications
  is $250,000 rather than far more.
- **WAF Fraud Control.** Account-takeover and account-creation protection are priced per request inspected. Applied
  to all traffic, they would cost more than everything else at the edge combined; scoped to the login and sign-up
  endpoints only, they are affordable.
- **Logging.** Debug logging on every request would multiply the log bill tenfold; Corvane samples it.

### Cost levers, in order of size

1. Commitments: Savings Plans for compute; reserved instances for Aurora, OpenSearch, Redshift, MemoryDB and
   ElastiCache; DynamoDB reserved capacity.
2. Data shape: smaller documents, fewer writes, shorter hot retention (Part 23).
3. Graviton everywhere, and Spot for every checkpointing batch job.
4. Storage tiering: S3 Lifecycle to Glacier classes; S3 Intelligent-Tiering where access patterns are unknown.
5. Visibility: cost allocation tags per cell, product and team; **AWS Data Exports** (the Cost and Usage Report) into
   the lake; **AWS Budgets** alerts; **AWS Compute Optimizer** for right-sizing; **Cost Explorer** for trends. A cost
   that cannot be attributed to a cell or team does not get reduced.

---

## Part 31 — The parts that are not AWS, and why

The request was to use AWS wherever there is an obvious option and something else where there is not. These are
the places where there is not:

| Component | Why there is no AWS option | What Corvane uses |
|---|---|---|
| Card network connectivity | Networks require their own equipment at the member's site and private circuits; AWS data centres do not host third-party hardware | Colocation cages with the networks' equipment, Corvane's routers and firewalls, and Direct Connect into AWS (Part 6) |
| Network certification | Every message format and flow must be certified by each network with its own test tools | Network-provided test environments and certification programmes |
| 3-D Secure server (acquiring) and access control server (issuing) | These must be certified by EMVCo and each network; few companies build their own | Specialist vendors, integrated through APIs, PCI 3DS assessed |
| Network tokens | Issued by the networks themselves | Visa Token Service and Mastercard Digital Enablement Service |
| Credit reports | Held by the credit bureaus | Bureau integrations |
| Identity verification, business registries, sanctions and watch lists | Curated data and regulatory expertise, not infrastructure | Specialist vendors; AWS services (Textract, Rekognition) for the parts that are document and image processing |
| Card manufacturing and personalisation | Physical production under card network security certification | A certified card bureau |
| Banking and payment rails | ACH, Fedwire, RTP, FedNow, SEPA, NPCI rails are accessed through banks | Sponsor and settlement banks, over SFTP and APIs |
| Card terminals | Physical hardware certified by networks | Terminal manufacturers; DUKPT keys managed in Payment Cryptography |
| Paging and incident coordination | AWS Systems Manager Incident Manager closed to new customers in November 2025 | PagerDuty |
| Corporate identity | Employees' identities are managed by the company's identity provider | An enterprise identity provider federated to IAM Identity Center |
| Source control and GitOps | Corvane's engineers already work in GitHub, and the mature GitOps tooling for Kubernetes is open source | GitHub, Argo CD, Argo Rollouts |
| Gateway, change data capture, telemetry SDKs | Open-source standards | Envoy, Debezium, OpenTelemetry SDKs, cert-manager |
| Security information and event management (optional) | Some teams prefer an established SIEM product | Security Lake exports OCSF data to the SIEM of choice |
| Traditional payment HSMs (not needed today) | Only if a partner requires a function Payment Cryptography lacks | Thales payShield, hosted or in colocation |

---

## Part 32 — Services deliberately not used

A design review asks "why didn't you use X?" as often as "why did you use Y?". These are the AWS services that
look relevant and were left out on purpose.

| Service | Why it looks relevant | Why it is not used |
|---|---|---|
| Amazon QLDB | An immutable, verifiable ledger database | End of support 31 July 2025. Replaced by Aurora PostgreSQL with a hash chain and locked digests (Part 12) |
| Amazon Fraud Detector | Managed fraud detection | Closed to new customers 7 November 2025; too general for this latency budget (Part 16) |
| AWS App Mesh | Service mesh for mutual TLS and traffic control | End of support 30 September 2026 (Part 15) |
| Amazon Pinpoint | Customer messaging | End of support 30 October 2026; AWS End User Messaging and SES instead (Part 22) |
| AWS Systems Manager Incident Manager | Incident response | Closed to new customers 7 November 2025 |
| Amazon Timestream for LiveAnalytics | Time-series metrics | Closed to new customers in 2025; CloudWatch, Prometheus and the lake cover the need |
| MemoryDB Multi-Region or eventually consistent global tables, for money state | Active-active, fast | Asynchronous replication allows two Regions to approve against the same credit (Part 11). Used for features and rate limits instead |
| Lambda on the authorization path | No servers, scales automatically | Wall-clock billing while waiting on networks, burst-scaling limits during failover, in-memory caches lost on cold starts (Part 8) |
| API Gateway for the core payment API | Managed API front door | Corvane needs cell routing and custom rate limiting in the gateway and cell-by-cell deployment; used for partner APIs instead (Part 7) |
| Kinesis Data Streams as the core event log | Managed, serverless streams | Kafka's ecosystem, long retention and replay, and per-key ordering across many consumer groups; Kinesis is used for app telemetry (Part 13) |
| Aurora Serverless v2 for ledgers | Automatic scaling | Ledger load is heavy and steady, so provisioned reserved instances are cheaper; scaling is not needed |
| Amazon DocumentDB and Amazon Keyspaces | MongoDB-compatible and Cassandra-compatible stores | No workload needs those APIs; DynamoDB and Aurora cover the shapes with less variety to operate |
| Amazon Neptune in the authorization path | Graph features for fraud | Graph queries are too slow and variable for a 30 ms budget; results are precomputed into features (Part 16) |
| ElastiCache as a source of truth | Fast | A cache can lose writes on failover; it holds only data that can be recomputed |
| A single Region with backup-and-restore or pilot-light disaster recovery for Tier 0 | Cheaper | Recovery takes far longer than the 5-minute yearly budget (Part 2) |
| S3 Express One Zone for durable records | Very fast S3 | Data is stored in a single AZ; acceptable for temporary batch scratch data only |

---

## Part 33 — How to build it in phases, and what breaks at ten times the volume

Nobody builds Corvane's platform in one step. The order matters, because some decisions are cheap on the first day
and very expensive to retrofit.

### What to get right on day one

These are hard or impossible to add later, because they are about recording information that is lost the moment you
choose not to record it, or about identifiers that customers store:

1. **Integer money, idempotency keys and fences, the write-ahead rule, and an `unknown` state** (Part 9).
2. **A double-entry, append-only ledger** fed from events, with idempotent posting (Part 12).
3. **An event log with a transactional outbox** for every state change (Part 13).
4. **Tokenization at the edge**, so the CDE starts small and stays small (Part 14).
5. **Cell identifiers inside merchant and account identifiers**, even if there is only one cell at first (Part 5).
6. **A data model with no multi-item transactions on the authorization path**, so it can move to multi-Region strong
   consistency later (Part 11).

### The phases

| Phase | What is built | What it proves |
|---|---|---|
| 1. One Region, three AZs | One cell per product, DynamoDB tables, Aurora ledger, MSK, vault, network certification, reconciliation | Correctness: no double charges, a balanced ledger, every external record matched |
| 2. Cells | A canary cell and several production cells, cell router, wave-based deployment | That a bad change stays inside one cell |
| 3. Three US Regions | Strongly consistent tables (new tables, migrated cell by cell, because existing tables cannot be converted), Global Database for ledgers, second colocation facility, ARC | That losing a Region loses no money state and no availability |
| 4. More geographies | EU with two Regions and a witness; India with the Aurora design | That residency constraints are met and the weaker India design is safe |
| 5. Scale and harden | Dedicated cells for the largest merchants, bucketed commercial accounts, Region-local mode, quarterly game days | That the edge cases at the largest scale are handled |

### What breaks at ten times the volume

At ten times today's design point — 210,000 authorizations per second — the architecture holds, but specific parts
need work:

- **Cell count.** 56 cells become about 560 if their size stays the same. The tooling to create, upgrade, monitor and
  rebalance cells must be fully automated, or the number of cells becomes the bottleneck. The alternative is larger
  cells — bigger ledger writers, or Aurora Limitless inside each cell — which trades some blast radius for fewer
  moving parts.
- **Cross-Region write latency does not improve.** It is set by distance. Ten times more traffic means ten times more
  accounts, not hotter ones, so the strongly consistent store scales; but more commercial programmes means more hot
  accounts that need buckets.
- **The event backbone** reaches about 3 GB/s at the design point. That means larger clusters or separate clusters per
  product line, and partition counts planned years ahead because they are hard to change for keyed topics.
- **Per-call pricing.** Payment Cryptography and SMS costs grow linearly; at ten times, it becomes worth re-examining
  dedicated HSM economics and reducing calls further.
- **Quotas.** Per-account and per-Region quotas (tables, clusters, endpoints, KMS request rates) are reached sooner. More
  accounts per geography is the usual answer.
- **People.** 350 million disputes a year cannot be handled by growing the operations team linearly. Automation of
  classification, evidence collection and early acceptance becomes essential.
- **Direct Connect is still not a constraint.** Ten times today's message traffic is under 100 MB/s.

### On-us transactions

When Priya uses a Corvane Card at a Corvane Payments merchant, Corvane is both acquirer and issuer, yet the
authorization travels out to the network and back. Corvane could **short-circuit** it: decide on-us authorizations
internally, saving network fees and tens of milliseconds. The complications are real — network rules on how on-us
transactions must still be reported and cleared, a second authorization path to keep consistent with the first, and
reconciliation that now has an internal counterparty. Corvane will build an on-us switch, behind a flag, when on-us
volume is large enough that the saved fees pay for the extra path.

### If Corvane owned a network

Capital One's acquisition of Discover makes this a real question: what changes if the platform also operates a card
network? The network's switch — routing every authorization between every acquirer and every issuer on that network —
becomes Tier 0 not just for Corvane but for every member bank. The network also computes daily net settlement for all
members, runs stand-in processing for issuers that are unavailable, and arbitrates disputes. The patterns in this
document carry over (cells, multi-Region strong consistency for the few money-critical items, an event log, static
stability), but the availability target, the number of external parties, and the regulatory scrutiny all rise, and the
network's own stand-in becomes the last line of defence for thousands of issuers rather than one.

---

## Part 34 — Questions a principal engineer should be able to answer

**1. Why not one primary Region with a warm standby?** Because recovery would take minutes and require a decision,
and 5.3 minutes is the whole year's budget (Part 2). Also because the standby is never exercised by real traffic, so
it fails in ways nobody has seen. Active-active means every Region is proven every second.

**2. Why DynamoDB multi-Region strong consistency rather than Aurora DSQL?** Every money-critical decision was designed
as a single-item conditional write, which MRSC does with one cross-Region round trip; DSQL commits need two and retry on
conflicts. DSQL is the choice if a decision needs several rows to change atomically (Part 11).

**3. How do you guarantee a payment is never authorized twice, across Regions?** The fence is created with a
conditional write in a table that is strongly consistent across Regions, before anything is sent to the network.
Exactly one creation can succeed anywhere. Retries read the fence; timeouts lead to reversals, never to resends (Part 9).

**4. Your ledger replicates asynchronously. What is its RPO?** Zero in effect: the ledger is a projection of events, and
after a failover the posters replay from the highest event the promoted database actually contains, with idempotent
posting. The authoritative money state is in the strongly consistent store, which loses nothing (Part 12).

**5. What happens when a Region is cut off but still receiving traffic?** Its strongly consistent writes fail, so it makes
no money decisions; its deep health check fails, so traffic leaves it; and fences it created before the cut are resolved
from a healthy Region by reversal (Part 27, scenario 3).

**6. When should a person, not automation, make a failover decision?** When automation cannot tell "the others are down"
from "I am isolated" — entering Region-local mode with two of three Regions gone. Everything else is automatic (Part 27,
scenario 4).

**7. How do you show a PCI assessor that 394 services are out of scope?** No IP route from those accounts into the CDE, only
PrivateLink endpoints to six services; card numbers decryptable only inside attested enclaves; Macie and log masking
proving no card numbers leak out (Part 14).

**8. Why not Lambda for authorizations?** Wall-clock billing during the network wait, burst-scaling limits during
failover, and cold starts that discard in-memory data (Part 8).

**9. You already have three Regions. Why also cells?** Regions contain AWS failures; cells contain Corvane's own — bad
releases, bad configuration, bad data, noisy tenants — which are more frequent (Part 5).

**10. MRSC tables cannot be converted. How did you migrate?** New tables, cell by cell, using the same freeze-copy-flip
procedure as moving a merchant between cells (Parts 5 and 29).

**11. How do you catch a change that breaks nothing technically but lowers approval rates?** Approval rate per network,
issuer, entry mode and cell is a first-class metric with anomaly detection, and deployments compare updated cells with
not-yet-updated cells on it (Parts 28 and 29).

**12. India cannot use the three-Region design. What is the residual risk?** Up to about a second of acknowledged writes
can be missing after an unplanned failover; affected payments become `unknown` and are resolved against the network
by reconciliation and reversal (Part 4).

**13. Where does the money go in the AWS bill, and what is the biggest lever?** Ledgers, the data platform,
communications, compute and DynamoDB, in that order. The biggest lever is commitments; the most surprising one is the
shape of the payment document (Part 30).

**14. What would you do differently at one hundredth of the scale?** One Region with three AZs, no cells, Aurora for
everything including money state, Stripe-style idempotency and a ledger from day one, and a documented path to the
larger design. Most of this document would be premature (Part 5's last section).

**15. What is the most likely cause of Corvane's next major incident?** A configuration change or a release, not an AWS
failure. That is why configuration goes through validators and waves, and why cells exist.

---

## Appendix A — Every AWS service in the design: use cases, features, and trade-offs

This is the catalogue the design draws from. Each row says what Corvane uses the service for, which of its
features decided the choice, and what you give up by using it. The last column points to the part where it is
explained.

### A.1 Edge, DNS and load balancing

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon Route 53 | Public DNS for every hostname; private DNS; health checks; latency routing for dashboards | Highly available query and health-check data plane; failover records | Record changes go through a control plane in `us-east-1`; never part of an emergency procedure | 7, 26 |
| AWS Global Accelerator | Front door for merchant and app APIs, one accelerator per geography | Two static anycast IPs; health-checked endpoint groups per Region; traffic dials; client IP preservation; fails open when all endpoints are unhealthy | Hourly and per-GB charges; configuration control plane in `us-west-2`; layer 4 only | 4, 7, 26 |
| Amazon CloudFront | JavaScript SDK, hosted card fields, dashboard and web app, signed downloads of statements and reports | Global caching; origin failover; signed URLs; CloudFront Functions for security headers | Hosted-field distribution is in PCI scope; changing addresses unless static-IP option is bought | 7, 14 |
| AWS WAF | Filtering for every ALB and CloudFront distribution: managed rules, rate limits, card-testing limits | Managed rule groups; rate-based rules by IP and custom keys; labels | Rules need tuning to avoid blocking real merchants; per-request pricing | 7 |
| AWS WAF Bot Control and Fraud Control (account takeover prevention, account creation fraud prevention) | Bots on hosted fields; credential stuffing on logins; fake sign-ups | Managed detection with token-based client signals | Priced per inspected request: scope to login and sign-up paths only | 7, 24, 30 |
| AWS Shield Advanced | DDoS protection for accelerators, load balancers and distributions | Automatic application-layer mitigation; Shield Response Team; cost protection | Fixed monthly fee per organisation plus data-transfer fees | 7 |
| Application Load Balancer | Public API TLS termination and HTTP routing; partner mutual TLS | WAF integration; mutual TLS verify mode with trust stores; zonal shift support | Not for long-lived raw TCP; per-LCU pricing | 7 |
| Network Load Balancer | ISO 8583 gateways; PrivateLink endpoint services into the CDE | Static private IP per subnet; long-lived TCP; very high connection rates | No HTTP features; health checks are basic | 6, 8 |
| Amazon API Gateway | Low-volume partner and administrative APIs | Usage plans, Lambda authorizers, mutual TLS, request validation, fully managed | Default regional throughput quota; per-request pricing; not suited to cell routing logic | 7 |
| AWS Certificate Manager | Public certificates on ALBs and CloudFront | Free public certificates with automatic renewal | Certificates cannot be exported for use outside integrated services | 7, 15 |

### A.2 Networking

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon VPC | Private networks per account and Region, no internet gateways in workloads | Security groups, flow logs, Block Public Access | Address planning matters for decades | 6 |
| Amazon VPC IP Address Manager | Non-overlapping address allocation across ~150 VPCs | Pools by geography and environment; compliance tracking | One more service to govern | 6 |
| AWS Cloud WAN | Global network across seven Regions with segments (CDE, core, shared, inspection) | Central policy document; segment isolation; attaches VPCs and Direct Connect | Hourly charges per edge and attachment; Transit Gateway is the simpler option for one or two Regions | 6 |
| AWS Transit Gateway | Considered; used where a single-Region hub suffices | Mature regional hub with route tables | Peering many Regions by hand becomes hard to manage | 6 |
| AWS Direct Connect (dedicated connections, Direct Connect gateway, MACsec) | Private circuits from colocation cages to the card networks' equipment | Dedicated bandwidth; MACsec encryption; maximum-resiliency topology across two locations | Physical lead times of weeks; colocation contracts are separate | 6, 27 |
| AWS PrivateLink and VPC endpoints | Only path from core accounts into the CDE; private access to AWS services | One-directional, per-service exposure; endpoint policies | Per-endpoint per-AZ hourly charges add up: centralise | 6, 14, 30 |
| Amazon VPC Lattice | Service-to-service calls between non-CDE accounts | IAM authorization per request; no IP routing needed | Another networking model for teams to learn | 6, 15 |
| AWS Network Firewall | Allow-list egress inspection per Region | Domain-based rules; stateful inspection; managed scaling | Hourly per-endpoint and per-GB charges | 6 |
| Route 53 Resolver DNS Firewall | Block DNS lookups outside an allow list | Stops DNS-based data exfiltration | Allow lists need maintenance | 6 |
| NAT gateways with Elastic IPs | Fixed source addresses for webhooks and partner calls | Managed, highly available per AZ | Per-GB processing charge | 6, 20 |
| AWS Firewall Manager | Apply WAF, Shield, Network Firewall and security group policies across accounts | New accounts protected automatically | Requires Organizations and Config | 25 |

### A.3 Compute, containers and workflows

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon EKS | ~400 services, cells as namespaces with dedicated node pools | Managed control plane; Pod Identity; zonal shift support; large ecosystem | Kubernetes skills and upgrade cadence are a cost | 8 |
| Karpenter (and EKS Auto Mode) | Node provisioning per cell | Fast, flexible provisioning; consolidation | Self-managed Karpenter means owning its upgrades; Auto Mode removes that at the cost of control | 8 |
| Amazon EC2 with Graviton | Node pools; network gateways on network-optimised instances | Price-performance; high packet rates on network-optimised types | Arm builds required for every image | 8 |
| EC2 Auto Scaling | Fixed-size groups that replace failed gateway instances | Health-based replacement | Not used for scaling Tier 0 during failover | 8 |
| EC2 On-Demand Capacity Reservations | Guarantee replacement capacity for Tier 0 in every AZ | Capacity held even during regional shortages | Paid whether used or not | 26 |
| EC2 Spot Instances | Statement rendering, EMR jobs, other checkpointing batch | Large discounts | Can be reclaimed with two minutes' notice | 8, 19 |
| AWS Nitro Enclaves | Vault decryption and tokenization | Isolated memory, no network or operator access, attestation to KMS | Harder to debug; enclave images must be rebuilt and re-attested on every change | 14 |
| Bottlerocket | Node operating system | Minimal, image-based, fewer moving parts | Fewer host debugging tools | 8 |
| Amazon ECR | Container images | Image scanning with Inspector; replication; signing support | Cross-Region replication to configure per geography | 29 |
| AWS Lambda | File validation, workflow tasks, scheduled jobs, Config rules, rotation, Cognito triggers | No servers; scales to zero; event integrations | Wall-clock billing; burst-scaling limits; cold starts — kept off the authorization path | 8 |
| AWS Fargate | Small isolated jobs through AWS Batch | No nodes to manage | Higher per-vCPU cost; less control | 8 |
| AWS Batch | Statement PDFs, large file jobs on Spot | Managed queues and compute environments; retries | Job start latency of seconds to minutes | 8, 19 |
| AWS Step Functions (Standard, Express, Distributed Map) | Disputes, onboarding, clearing, settlement, payouts, statements, cell migration, containment | Durable state up to a year; task tokens for callbacks; complete audit history; massive parallel map | Standard workflows priced per state transition; Express workflows limited to five minutes | 8, 17–21 |
| Amazon EventBridge Scheduler | Cut-off triggers, dispute deadlines, payment-pause timeouts, reminders | Millions of one-off schedules; time zones | Delivery is at-least-once; handlers must be idempotent | 8, 17, 21 |

### A.4 Databases and storage

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon DynamoDB, multi-Region strong consistency | Idempotency fences, payment state, available credit and holds | Zero data loss across Regions; single-item conditional writes; three replicas or two plus a witness | No transactions; no TTL; mode fixed at creation; exactly three Regions; cross-Region write latency | 9–11 |
| Amazon DynamoDB, multi-Region eventual consistency | Payment documents, cards, card index, vault, transaction views, override table | Local-latency writes; replication typically under a second; TTL | Last writer wins on conflict; never for money decisions | 10, 14, 22 |
| DynamoDB Streams | Transactional outbox for every table | Ordered per item; 24-hour retention; produced by DynamoDB | Every replica of a strongly consistent table produces identical records | 13 |
| DynamoDB point-in-time recovery, deletion protection, warm throughput | Recovery from mistakes; preventing deletion; pre-peak preparation | Restore to any second in 35 days; pre-warmed capacity | Restores create new tables | 26, 29 |
| Amazon Aurora PostgreSQL, I/O-Optimized | One ledger per cell; India's money state | Six-way replicated storage across three AZs; SQL and constraints; predictable pricing for write-heavy load | One writer per cluster; instance sizing and reserved commitments | 4, 12 |
| Aurora Global Database | Ledger and India money-state replication to another Region | Typically sub-second lag; managed switchover and failover | Asynchronous; failover is a control-plane action | 12, 26 |
| Aurora PostgreSQL Limitless Database | Alternative to many per-cell ledgers | One logical database sharded across instances | A single failure domain spanning all shards | 12, 33 |
| Amazon Aurora DSQL | Documented alternative for multi-row cross-Region transactions | Active-active, strongly consistent, PostgreSQL-compatible | Two cross-Region round trips at commit; optimistic concurrency retries on hot rows | 11 |
| Amazon RDS Proxy | Connection pooling to ledgers from many poster and reader pods | Pools connections; faster failover handling | Adds a hop; not all session features supported | 12 |
| Amazon MemoryDB | Online fraud features and velocity counters | Microsecond reads; durable multi-AZ transaction log | Regional only in Corvane's use; memory-priced | 16 |
| Amazon ElastiCache for Valkey | Global rate-limit counters | Microsecond reads, low cost | Can lose recent writes on failover; caches only | 7 |
| Amazon OpenSearch Service | Merchant dashboard search; log analytics | Full-text and filtered search; document-level security | Cluster sizing and shard management | 20 |
| Amazon Neptune Analytics | Fraud-ring detection over device, address and card links | In-memory graph algorithms | Not for the authorization path | 16 |
| Amazon S3 | Lake, archives, evidence, statements, documents, backups | Durability; versioning; Object Lock; lifecycle; event notifications | Request and retrieval costs for cold classes | 12, 19, 23 |
| Amazon S3 Tables | All lake tables in Apache Iceberg | Managed compaction and snapshot maintenance | Newer service; Iceberg-specific | 23 |
| S3 Object Lock | Ledger digests, statements, decision records, CloudTrail logs | Compliance mode cannot be shortened or removed by anyone | Mistakes in retention settings are permanent | 12, 23 |
| S3 Glacier storage classes | Records past their active use | Very low storage cost | Retrieval times and fees | 23 |
| AWS Backup with a logically air-gapped vault | Cross-account, locked backups of DynamoDB, Aurora and S3 | Locked retention; isolation from production accounts | Restores take time; separate cost | 26 |

### A.5 Streaming and messaging

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon MSK, Express brokers | The event backbone per Region | Kafka compatibility; higher throughput per broker; faster scaling and recovery; storage by use | Kafka operating concepts still apply: partitions, consumer groups, keys | 13 |
| MSK Replicator | Copying topics between Regions within a geography | Managed, keeps topic configuration in sync | Asynchronous; per-GB charges | 13 |
| MSK Connect | Running Debezium for ledger change data capture | Managed Kafka Connect workers | Connector upgrades and tuning remain Corvane's | 13 |
| AWS Glue Schema Registry | Schemas for every topic | Compatibility checks at registration | Producer and consumer libraries must integrate it | 13, 29 |
| Amazon Kinesis Data Streams | App and dashboard telemetry | Serverless on-demand mode; simple scaling | Per-shard limits; fewer ecosystem tools than Kafka | 13 |
| Amazon Data Firehose | Loading streams into Iceberg tables and OpenSearch | No code; batching; retries | Limited transformation | 13, 23 |
| Amazon Managed Service for Apache Flink | Fraud features; approval-rate monitoring; continuous ledger reconciliation | Stateful, exactly-once stream processing | Flink skills; checkpoint tuning | 16, 18, 28 |
| Amazon EventBridge | Business events between teams and accounts; AWS service events into automation | Content-based routing; cross-account buses | Not for high-volume data events | 13, 25 |
| Amazon SQS, including fair queues | Webhook deliveries; job queues; dead-letter queues | Per-message acknowledgement; visibility timeouts; tenant fairness | No replay; ordering only with FIFO queues | 13, 20 |
| Amazon SNS | Fan-out of alerts; mobile push | Simple fan-out; mobile platform integrations | Limited filtering compared with EventBridge | 13, 22 |

### A.6 Security, identity and cryptography

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| AWS Organizations | ~140 accounts in OUs; consolidated billing | SCPs, RCPs, declarative policies | Policy mistakes apply organisation-wide: test in a sandbox OU | 6 |
| AWS Control Tower | Landing zone and Account Factory | Standard baselines for every new account | Customisation needs extra tooling | 6 |
| Service control, resource control and declarative policies | Residency, protected security services, no external access, IMDSv2 | Enforced regardless of IAM permissions inside accounts | Global services need exemptions in Region-restriction policies | 6, Appendix B |
| AWS IAM, IAM Access Analyzer | Every workload's role; detection of external and unused access | Fine-grained policies; unused-access findings | Policy complexity grows without pruning | 24 |
| AWS IAM Identity Center | Employee access through the corporate identity provider | Permission sets; central assignment | Depends on the external identity provider's availability (hence break-glass roles) | 24 |
| EKS Pod Identity | IAM role per pod | No credentials in pods | EKS-specific | 8, 24 |
| AWS KMS, including multi-Region keys | Envelope encryption everywhere; vault data keys; ledger digest signing | FIPS 140-3 Level 3 HSMs; key policies; attestation conditions for Nitro Enclaves; CloudTrail logging | Request quotas: cache data keys; per-key monthly fee | 14, 15 |
| AWS Payment Cryptography | CVV, ARQC and ARPC, PIN verification and translation, DUKPT, MACs, card personalisation keys | Payment HSM functions as an API; TR-31 and TR-34 key exchange; multi-Region key replication | Per-call pricing; not for bulk data encryption | 9, 10, 15 |
| AWS CloudHSM | Optional custom key store for KMS | Single-tenant FIPS 140-3 Level 3 HSMs under sole control | Provisioned per HSM; Corvane operates the cluster | 15 |
| AWS Secrets Manager | Database credentials, partner API keys | Automatic rotation | Per-secret and per-call charges | 15 |
| AWS Private Certificate Authority | Partner client certificates; short-lived service certificates | Managed private CA with HSM-protected keys | Per-CA monthly fee | 7, 15 |
| AWS Signer | Signing container images | Integrates with admission control | Signing must be part of every build | 29 |
| Amazon Cognito | Cardholder and merchant dashboard sign-in | Passkeys; threat protection; federation | Customisation of hosted flows is limited | 24 |
| Amazon Verified Permissions | Merchant team roles and permissions | Cedar policies outside code; decision logging | Another service in the request path: cache decisions | 24 |
| AWS Verified Access | Employee access to internal web tools without VPN | Identity and device checks per request | Per-application hourly charges | 24 |
| AWS Systems Manager Session Manager | Shell access without SSH | IAM-authorised, recorded sessions | Requires the agent on instances | 24 |
| Amazon GuardDuty | Threat detection across logs, EKS runtime, RDS, S3 and malware | Managed detections; malware scanning for S3 uploads | Cost scales with log and runtime volume | 20, 25 |
| AWS Security Hub | Aggregated findings; PCI DSS checks | Standards-based scoring across accounts | Findings need triage capacity | 25 |
| Amazon Inspector | Vulnerability scanning of images, instances, functions | Continuous scanning | Fix-time tracking is Corvane's process | 25, 29 |
| Amazon Macie | Finding card numbers in S3 outside the CDE | Managed and custom sensitive-data detection | Scanning large estates is costly: sample and target | 14, 25 |
| Amazon Detective | Investigation after findings | Behaviour graphs across accounts | Investigation tool, not prevention | 25 |
| Amazon Security Lake | Normalised security logs (OCSF) for analytics and SIEM | Open schema in S3 | Storage and query costs | 25 |
| AWS CloudTrail and CloudTrail Lake | API audit across the organisation; CDE data events | Organisation trail; log file validation; SQL queries | Data events are charged per event | 25 |
| AWS Config | Configuration history; PCI DSS conformance pack; custom rules | Continuous evaluation | Charged per configuration item recorded | 25 |
| AWS Audit Manager | Evidence collection against the PCI DSS framework | Automated evidence from Config, CloudTrail and Security Hub | Manual evidence still needed for process controls | 25 |
| AWS Artifact | AWS's own PCI DSS and SOC reports | On-demand compliance documents | Covers AWS's side of shared responsibility only | 25 |

### A.7 Analytics, machine learning and documents

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| AWS Glue (Data Catalog and jobs) | Catalog for every table; serverless transformations | Shared catalog across engines | Job tuning for very large data | 23 |
| AWS Lake Formation | Column, row and table permissions by tags | One permission model across engines | Tag design must be planned | 23 |
| Amazon Athena | Ad hoc SQL; reconciliation queries; archive lookups | No cluster; per-scan pricing | Unpredictable cost for unpartitioned scans | 18, 23 |
| Amazon Redshift | Finance warehouse; regulatory and merchant reports; data sharing | Fast repeated complex queries; concurrency; data sharing | Cluster or serverless capacity to manage | 20, 23 |
| Amazon EMR and EMR Serverless | Clearing files, reconciliation joins, training sets | Spark at large scale; Spot support | Cluster and job tuning | 17, 18, 23 |
| Amazon QuickSight | Operations, risk and finance dashboards | Lake Formation integration | Less flexible than custom dashboards | 23 |
| Amazon SageMaker AI (endpoints, Pipelines, Model Registry, Feature Store offline store) | Fraud and credit models; training and deployment lifecycle | Managed hosting across AZs; approval gates; lineage | Endpoint cost when idle; ML platform skills | 16, 19 |
| Amazon SageMaker Unified Studio | Governed data discovery and access requests | One workspace over Lake Formation permissions | Adoption across teams takes effort | 23 |
| Amazon Bedrock and Bedrock Guardrails | Case and dispute summaries; evidence extraction; drafting representments | Managed foundation models; guardrails for personal data | Never in the authorization path; human review required | 16, 21 |
| AWS Clean Rooms | Joint analysis with large merchants and partners | Privacy-preserving queries over combined data | Analysis rules limit flexibility, by design | 20, 23 |
| Amazon Textract | Reading merchant and applicant documents | Forms and tables extraction | Accuracy varies with document quality: human review for exceptions | 19, 20 |
| Amazon Rekognition Face Liveness | Selfie checks in identity verification | Detects presentation attacks | One signal among several; privacy notices required | 19 |

### A.8 Customer engagement and file transfer

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon SES | Statement-ready emails, receipts, alerts | Dedicated IPs; authentication (DKIM, SPF, DMARC) | Reputation management | 22 |
| AWS End User Messaging (SMS and push) | One-time codes; transaction alerts | Successor to Pinpoint's channels; registration management | SMS is expensive and country rules vary | 22, 30 |
| Amazon SNS mobile push | Alternative push path | Simple integration | Fewer engagement features | 22 |
| Amazon Connect | Contact centre for cardholders | Pay-per-use; integrations with Lex and Contact Lens | Per-minute charges | 22 |
| Amazon Lex | Phone-menu bots: activate card, report lost card, balance | Natural-language intents | Needs careful design for accessibility | 22 |
| Contact Lens for Amazon Connect | Call analytics; sensitive-data redaction | Automatic redaction in recordings and transcripts | Redaction must be verified regularly | 22 |
| AWS Transfer Family (SFTP servers, SFTP connectors, managed workflows) | Clearing files with networks; files with banks and the card bureau | Managed SFTP into S3; fixed IPs; PGP decryption workflows | Per-endpoint and per-GB charges | 17, 19 |

### A.9 Resilience, operations, delivery and cost

| Service | Corvane's use cases | Features that mattered | Trade-offs and limits | Part |
|---|---|---|---|---|
| Amazon Application Recovery Controller — zonal shift and zonal autoshift | Evacuating an impaired AZ | Fast, temporary, reversible; AWS-initiated autoshift with practice runs | Requires capacity in the remaining AZs | 26, 27 |
| ARC routing controls | Deliberate Region evacuation; Region-local mode switch | Data plane spread across five Regions; safety rules | Must be wired into health checks in advance | 26, 27 |
| ARC Region switch | Orchestrating Tier 1 failover: ledgers, consumers, batch | Plans with steps, approvals and Aurora Global Database actions | Plans must be maintained and rehearsed | 26 |
| AWS Fault Injection Service | AZ power, cross-Region connectivity, throttling, latency, failover experiments | Pre-built scenarios; stop conditions on alarms | Experiments in production need care and canary scope | 26 |
| AWS Resilience Hub | RTO and RPO assessments; drift detection | Policy-based assessment | Coverage depends on how resources are grouped | 26 |
| Amazon CloudWatch (metrics, alarms, anomaly detection, Contributor Insights, Application Signals, Synthetics, Internet Monitor) | Business and SLO metrics; burn-rate alarms; test payments; top contributors | Managed, integrated; embedded metric format | Cost of custom metrics and high-cardinality dimensions | 28 |
| CloudWatch Logs with data protection | Structured logs with card-number masking | Managed sensitive-data identifiers | Ingestion cost: sample debug logs | 14, 28 |
| AWS X-Ray and AWS Distro for OpenTelemetry | Distributed tracing with tail sampling | OpenTelemetry standard; managed backend | Sampling design matters | 28 |
| Amazon Managed Service for Prometheus and Amazon Managed Grafana | Kubernetes and infrastructure metrics; dashboards | Managed, Prometheus-compatible | Ingestion-based pricing | 28 |
| AWS AppConfig | Rules, thresholds, flags, kill switches, cut-off schedules | Validators; gradual deployment; alarm-based rollback; local agent cache | Configuration discipline is still Corvane's | 26, 29 |
| AWS CDK, CloudFormation and StackSets | All infrastructure as code; organisation baselines | Drift detection; StackSets across accounts | CloudFormation limits on very large stacks | 29 |
| AWS CodePipeline and CodeBuild | Builds and wave promotion | Alarm-gated stages | Pipeline design for many cells needs tooling | 29 |
| AWS Health | AWS events affecting Corvane's resources into automation | Organisation view; EventBridge integration | Information arrives after impact begins | 25, 26 |
| Service Quotas and Trusted Advisor | Quota tracking before peak; best-practice checks | Alarms on quota usage | Some quotas need weeks to raise | 29 |
| Savings Plans and reserved capacity (EC2, Aurora, Redshift, OpenSearch, MemoryDB, ElastiCache, DynamoDB) | Lowering steady-state cost | Large discounts for commitments | Commitments outlive design changes | 30 |
| AWS Data Exports, Budgets, Cost Explorer, Compute Optimizer | Cost attribution per cell and team; alerts; right-sizing | Detailed usage data into the lake | Tags must be enforced to be useful | 30 |

---

## Appendix B — Golden starting configurations

These are starting points, not finished configurations. Check each against the current AWS documentation, because
parameter names and limits change.

### B.1 Creating a strongly consistent fence table

Create the table in one Region, then add the other members with strong consistency. The consistency mode cannot be
changed later, and a table that already holds items cannot be converted.

```bash
aws dynamodb create-table --region us-east-1 \
  --table-name acq-us-13-fence \
  --attribute-definitions AttributeName=pk,AttributeType=S \
  --key-schema AttributeName=pk,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --deletion-protection-enabled

aws dynamodb update-table --region us-east-1 \
  --table-name acq-us-13-fence \
  --replica-updates '[{"Create":{"RegionName":"us-east-2"}},{"Create":{"RegionName":"us-west-2"}}]' \
  --multi-region-consistency STRONG

aws dynamodb update-continuous-backups --region us-east-1 \
  --table-name acq-us-13-fence \
  --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true
```

For the EU, with two replicas and a witness in Paris:

```bash
aws dynamodb update-table --region eu-west-1 \
  --table-name acq-eu-04-fence \
  --replica-updates '[{"Create":{"RegionName":"eu-central-1"}}]' \
  --global-table-witness-updates '[{"Create":{"RegionName":"eu-west-3"}}]' \
  --multi-region-consistency STRONG
```

### B.2 The available-credit update

```json
{
  "TableName": "iss-us-07-account",
  "Key": { "pk": { "S": "ACCT#a_07_5520" } },
  "UpdateExpression": "SET available_cents = available_cents - :amt, holds.#auth = :hold, version = version + :one",
  "ConditionExpression": "available_cents >= :amt AND attribute_not_exists(holds.#auth)",
  "ExpressionAttributeNames": { "#auth": "visa:633119418822" },
  "ExpressionAttributeValues": {
    ":amt": { "N": "12900" },
    ":one": { "N": "1" },
    ":hold": { "M": {
      "amount_cents": { "N": "12900" },
      "mcc": { "S": "5699" },
      "expires": { "S": "2026-12-04T19:02:11Z" }
    } }
  },
  "ReturnValuesOnConditionCheckFailure": "ALL_OLD"
}
```

`ReturnValuesOnConditionCheckFailure` returns the item when the condition fails, so the decision service can tell
"insufficient credit" from "duplicate request, already approved" without a second read. The fence write is the same
pattern with `ConditionExpression: attribute_not_exists(pk)`.

### B.3 Keeping EU accounts in EU Regions

An SCP for the Production EU OU. Global services are exempted because their API calls are made to `us-east-1`
regardless of where the data lives.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyAllOutsideEURegions",
      "Effect": "Deny",
      "NotAction": [
        "iam:*", "organizations:*", "sts:*", "support:*", "account:*",
        "route53:*", "cloudfront:*", "globalaccelerator:*", "wafv2:*", "shield:*",
        "budgets:*", "ce:*", "health:*", "trustedadvisor:*"
      ],
      "Resource": "*",
      "Condition": {
        "StringNotEquals": {
          "aws:RequestedRegion": ["eu-west-1", "eu-central-1", "eu-west-3"]
        }
      }
    }
  ]
}
```

### B.4 Allowing vault keys to be used only inside the attested enclave

A statement in the vault KMS key's policy:

```json
{
  "Sid": "DecryptOnlyFromReviewedVaultEnclave",
  "Effect": "Allow",
  "Principal": { "AWS": "arn:aws:iam::111122223333:role/vault-instance" },
  "Action": "kms:Decrypt",
  "Resource": "*",
  "Condition": {
    "StringEqualsIgnoreCase": {
      "kms:RecipientAttestation:ImageSha384": "<SHA-384 of the reviewed enclave image>"
    }
  }
}
```

### B.5 Masking card numbers in logs

A CloudWatch Logs data protection policy applied to every log group:

```json
{
  "Name": "mask-card-numbers",
  "Version": "2021-06-01",
  "Statement": [
    {
      "Sid": "audit",
      "DataIdentifier": ["arn:aws:dataprotection::aws:data-identifier/CreditCardNumber"],
      "Operation": { "Audit": { "FindingsDestination": { "S3": { "Bucket": "corvane-log-findings" } } } }
    },
    {
      "Sid": "mask",
      "DataIdentifier": ["arn:aws:dataprotection::aws:data-identifier/CreditCardNumber"],
      "Operation": { "Deidentify": { "MaskConfig": {} } }
    }
  ]
}
```

### B.6 Kafka settings for money events

```properties
# Topic
replication.factor=3
min.insync.replicas=2
unclean.leader.election.enable=false
retention.ms=1209600000          # 14 days, for replay after consumer bugs
cleanup.policy=delete

# Producer (relays)
acks=all
enable.idempotence=true
max.in.flight.requests.per.connection=5
compression.type=zstd
delivery.timeout.ms=120000

# Consumer (ledger poster)
enable.auto.commit=false         # commit only after the posting transaction commits
isolation.level=read_committed
```

### B.7 Ledger database parameters

| Parameter | Value | Why |
|---|---|---|
| `synchronous_commit` | `on` | A posting is acknowledged only when durable |
| `default_transaction_isolation` | `read committed`, with posting functions taking explicit row locks on sub-account rows | Predictable behaviour under concurrency |
| `idle_in_transaction_session_timeout` | `10s` | An abandoned transaction cannot hold locks |
| `statement_timeout` | `5s` for posters, longer for reporting roles | A runaway query cannot stall posting |
| `rds.force_ssl` | `1` | Encrypted connections only |
| Deletion protection, backup retention | On, 35 days | Part 26 |

### B.8 A Tier 0 deployment on EKS

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: payment-service
  namespace: acq-us-13
spec:
  replicas: 12                      # this cell's share of the Region's failover capacity
  selector:
    matchLabels: { app: payment-service }
  template:
    metadata:
      labels: { app: payment-service }
    spec:
      nodeSelector: { corvane.com/cell: acq-us-13 }
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels: { app: payment-service }
      containers:
        - name: app
          image: <account>.dkr.ecr.us-east-1.amazonaws.com/payment-service@sha256:<digest>
          readinessProbe:
            httpGet: { path: /ready, port: 8080 }   # ready only after BIN table, rules and models load
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: payment-service
  namespace: acq-us-13
spec:
  maxUnavailable: 1
  selector:
    matchLabels: { app: payment-service }
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: payment-service
  namespace: acq-us-13
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: payment-service }
  minReplicas: 12                   # never below failover capacity
  maxReplicas: 24
  metrics:
    - type: Resource
      resource: { name: cpu, target: { type: Utilization, averageUtilization: 50 } }
```

### B.9 Settings that should never be off

| Resource | Setting |
|---|---|
| DynamoDB tables | Point-in-time recovery, deletion protection, customer managed KMS key, warm throughput before peak |
| Aurora clusters | Deletion protection, Global Database for ledgers, 35-day backups, encrypted connections only |
| Load balancers | Zonal shift and zonal autoshift enabled, TLS 1.2 minimum policy |
| Global Accelerator | Health checks on the deep health path |
| ARC routing controls | Safety rule: at least two Regions on per geography |
| S3 | Account-level Block Public Access, versioning, Object Lock on evidence and statements, TLS-only bucket policies |
| KMS | Automatic rotation; separate keys per data class and geography |
| EKS | Pod Identity, signed images only, pod disruption budgets, capacity reservations for Tier 0 |
| CloudTrail | Organisation trail with log file validation, delivered to the log-archive account with Object Lock |
| AWS Backup | Logically air-gapped vault with locked retention |

---

## Appendix C — Glossary

| Term | Meaning |
|---|---|
| Acquirer | The financial institution that signs up merchants and is responsible to the networks for them |
| ARPC | Authorization response cryptogram: the issuer's cryptographic answer to a chip card |
| ARQC | Authorization request cryptogram: the value a chip card computes to prove it is genuine |
| Authorization | The real-time approval of a purchase, which places a hold but moves no money |
| Availability Zone (AZ) | One or more data centres in a Region with independent power and networking |
| BIN | Bank identification number: the first six to eight digits of a card number, identifying the issuer and card type |
| Blast radius | The share of customers affected by one failure |
| Capture | The merchant's instruction to collect an authorized amount |
| Card data environment (CDE) | Every system that stores, processes or transmits card numbers |
| Cell | A complete, independent copy of the application serving a fixed subset of customers |
| Chargeback | The reversal of a payment through the network after a cardholder dispute |
| Clearing | The exchange of final transaction records between acquirer, network and issuer |
| Control plane | The part of a system that creates and configures resources |
| Crypto-shredding | Deleting a key to make all data encrypted under it unreadable |
| CVV2 | The security code printed on a card, verified for card-not-present purchases |
| Data plane | The part of a system that serves requests |
| Double-entry bookkeeping | Recording every movement as balanced debits and credits |
| DUKPT | A key-management scheme giving each terminal transaction a unique key |
| Fence | Corvane's idempotency record, written before anything irreversible |
| Fingerprint | A keyed hash of a card number that identifies a card without revealing it |
| Global Database | Aurora's asynchronous cross-Region replication |
| Hold | The reservation of available credit created by an authorization |
| Idempotency | The property that repeating a request has the same effect as making it once |
| Interchange | The fee paid to the issuer on each purchase, set by the network |
| ISO 8583 | The message format networks use for authorizations |
| Issuer | The bank that issues cards and decides authorizations |
| MCC | Merchant category code, describing the kind of business |
| MRSC | DynamoDB multi-Region strong consistency |
| MREC | DynamoDB multi-Region eventual consistency |
| Network token | A network-issued substitute for a card number, updated when the card is reissued |
| On-us | A transaction where the acquirer and issuer are the same company |
| Open-to-buy | The credit a cardholder can still spend: limit minus balance minus holds |
| Outbox | A record of an event written atomically with the state change, published afterwards |
| PAN | Primary account number: the card number |
| PCI DSS | The card industry's data security standard |
| Region | An AWS geographic area containing several Availability Zones |
| Representment | A merchant's evidence-backed response to a chargeback |
| Reversal | A message cancelling an earlier authorization |
| RPO | Recovery point objective: how much recent data may be lost |
| RTO | Recovery time objective: how long recovery may take |
| Settlement | The movement of net funds between banks, through the network |
| Shuffle sharding | Assigning each tenant a small random combination of shared resources |
| Stand-in processing | The network deciding on the issuer's behalf when the issuer cannot answer |
| Static stability | Surviving failures using only capacity already running and actions that need no control plane |
| Token | A random substitute for a card number, mapped back only by the vault |
| Witness | A strongly consistent store's third member that votes but holds no readable data |

---

## What to take away

1. **A card payment is two businesses joined by a network, and Corvane designs both halves as if they were separate
   companies.** The acquiring side's hard problems are idempotency and ambiguity; the issuing side's are available
   credit and stand-in.
2. **Derive every capacity number from a few assumptions.** Corvane's 21,000 authorizations per second design point is
   1,750 per second average × 6 for the peak minute × 2 for two years of growth. Change an assumption and re-derive.
3. **Five-nines means 5.3 minutes a year, so no Tier 0 recovery can involve a person.** The one exception — entering
   Region-local mode with two of three Regions gone — is the case automation cannot judge safely.
4. **Regions protect you from AWS; cells protect you from yourself.** Corvane needs both, and they are perpendicular:
   every cell runs in every Region of its geography.
5. **The speed of light sets your write latency.** Choosing `us-east-1` and `us-east-2` as the close pair, with
   `us-west-2` as the third member, is what makes a strongly consistent write fit in the issuing budget.
6. **Very little state needs cross-Region strong consistency — but what does, needs it absolutely.** Fences, payment
   state and available credit; everything else can lag a second.
7. **Design every money decision as one conditional write on one item.** That is what makes DynamoDB multi-Region
   strong consistency usable despite having no transactions, and it also makes the decision idempotent.
8. **Write down what you are about to do before you do anything irreversible,** and model "unknown" as a real state.
   Reversal, not retry, resolves it.
9. **The ledger is a projection of the event log.** With idempotent posting, an asynchronous ledger replica still has an
   effective RPO of zero, because the events survive.
10. **Any process that takes over after a failure repeats some work, so every consumer must tolerate duplicates.** Do not
    try to guarantee exactly-once across failovers; make duplicates harmless.
11. **Tokenize at the edge and the PCI boundary shrinks to six services.** Nitro Enclaves with KMS attestation keep even
    administrators away from card numbers; Payment Cryptography is for payment functions, not bulk storage.
12. **Internal consistency proves nothing; reconcile against the network and the bank.** Alarm on the rate of each kind
    of break, not on the count.
13. **Measure approval rate, not just error rate.** The most damaging failures return success.
14. **Failover must use data planes and pre-provisioned capacity.** Global Accelerator health checks, ARC routing controls
    and zonal autoshift qualify; launching instances and editing DNS do not.
15. **At this scale, availability, not infrastructure cost, is the binding constraint.** The whole AWS bill is about
    four-hundredths of a cent per authorization, and the redundancy pays for itself if it prevents one half-hour outage
    a year.
16. **Know what not to use.** QLDB, Fraud Detector, App Mesh, Pinpoint and Incident Manager are retired or closed;
    asynchronous active-active stores are unsafe for money; and at one hundredth of this scale, most of this design would
    be premature.
