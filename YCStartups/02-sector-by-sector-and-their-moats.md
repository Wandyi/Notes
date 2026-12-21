# 02 — Sector by sector, and the moats actually available

The request behind this collection was "different startups sector-wise with a brief
moat about them." Answering that honestly requires one preliminary, because the naive
version of the answer is worthless.

## Why you cannot give a seed-stage company "a moat"

A moat is a structural reason a profitable business stays profitable when competitors
show up. By definition it is something you observe *after* competitors show up. A
company that is eleven weeks old and has nine customers has no moat; it has, at best,
a plan for acquiring one.

Worse, in this particular cohort the standard answer is actively misleading. If you
ask a hundred 2026 YC founders what their moat is, a large fraction will say
"proprietary data" or "workflow lock-in," and for most of them neither is true yet.
They have a prompt, a Postgres database, and some design taste.

So the useful framing is: **what kind of moat is reachable in this sector at all, and
what must go right to reach it?** That turns a vague adjective into a testable claim,
and it is how each sector is treated below.

## The seven moat types

These are ordered roughly from weakest and most common to strongest and rarest.

**1. Speed and taste.** You build better, faster, and with more judgment than the next
team. Real, and it is how most companies survive year one. It is not a moat — it is a
head start that decays the moment you stop sprinting or the founder stops shipping.

**2. Distribution.** You own a channel the competitor cannot cheaply reach: a
community, a partnership, an app-store position, an integration with something everyone
already uses, a sales team in an industry that only buys at trade shows. Underrated by
engineers, and often the only durable advantage a thin product has.

**3. Workflow and system-of-record lock-in.** The customer's work *lives* in your
product. Ripping you out means losing history, re-training staff, and rebuilding
integrations. This is the classic SaaS moat. It is slow to build and very hard to
dislodge once built — which is why so many 2025–2026 companies describe themselves as
an "operating system" or "ERP" for a vertical rather than a tool.

**4. Proprietary data and feedback loops.** You accumulate data that nobody can buy, and
the product gets better as you accumulate it, which wins more customers, which produces
more data. Genuinely powerful, and genuinely rare: most "proprietary data" is actually
the customer's data, which the customer can take with them. The test is whether the data
*aggregates across customers* in a way that improves the product for all of them, and
whether the customer has agreed to that.

**5. Regulatory and compliance position.** You hold a licence, a certification, an
accreditation, or an approval that takes years and money to obtain. FDA clearance,
a banking charter, SOC 2 plus HITRUST plus a signed BAA, ITAR registration, a payer
contract. This is a moat in the literal sense — it is a legal barrier — and it is
usually invisible to engineers evaluating a competitor's product.

**6. Physical and supply-chain position.** You own or have locked up a factory, a
long-lead-time component, a power interconnect, a launch slot, a spectrum licence. In
the 2026 Industrials cohort this is often the real thesis, even when the pitch sounds
like software. Hardest to copy, hardest to build, most capital-intensive.

**7. Cost and performance engineering at the frontier.** You do something materially
cheaper or faster than anyone else because of deep technical work — a custom kernel, a
novel index, a better scheduler. Real while it lasts; the risk is that the frontier
moves and your advantage is absorbed by the next generation of general-purpose tooling.

One meta-point before the sectors. **A single moat type is rarely enough.** The companies
that compound tend to stack two or three: a regulatory position *plus* a system of
record, or a physical asset *plus* proprietary operating data. When you evaluate any
company in this dataset, count the stack.

---

## B2B — 1,589 companies (62% of 2023–2026)

### What is here

This is the bulk of YC and the bulk of this collection's attention. It splits into two
very different halves, which the directory's own sub-tags make visible.

**Half one: vertical AI operators.** Software that does a specific business function
for a specific industry. Praxis ("agents run law firm operations, from first inquiry to
billing"), Sintropix ("AI-native ERP that closes your books and files your taxes"),
Organizely ("AI-Native ERP for American Manufacturers"), Fleety ("operating system for
trades, starting with dispatch"), Asakana (food-distributor back office), Shire
Intelligence ("we automate everything in restaurants except hospitality"), Hypercubic
("agentic AI for mainframe operations and modernization"), Cranston AI (tax prep for
CPA firms), Scoop (regulatory submissions for life sciences).

**Half two: agent infrastructure.** The stack described in file 01 — compute, storage,
identity, routing, observability, security, payments, and data for agents. This half is
dissected layer by layer in file 03.

A third, smaller group sits across both: **developer tooling for the AI-coding
workflow**. Boxes.dev ("team development environments for coding with AI"), Specific
("the cloud platform built for coding agents"), Graphide ("test runners 10x faster than
GitHub, built for agents"), OpenCrawl ("multiplayer for your coding agents"), Scott AI
("the planning layer for teams that build with coding agents"), Compyle, Sourcebot,
MOVEdot, Plover Labs ("enable enterprises to ship agent code without human review").

### Moats available

**For vertical AI operators: system-of-record lock-in (3), then regulatory (5).**

The strategy is explicit in the language. Notice how many describe themselves as an
"ERP," an "operating system," or a "platform" rather than an assistant. That is not
marketing fluff; it is the escape route from the wrapper trap described in file 01.
A tool that drafts an invoice is a feature. A system that *holds* the invoices, the
approvals, the audit trail, and the integrations to the bank is a system of record,
and a system of record is extremely hard to replace.

The honest assessment: this is a real moat *if reached*, and most will not reach it.
The barrier to entry is near zero, so the sector will be won on execution, sales
motion, and the willingness to do the unglamorous integration work — connecting to the
customer's existing ERP, their state filing portal, their bank, their EDI feed. The
integration surface is the moat, and it is built by grinding, not by cleverness.

Where regulation applies — audit (Denki), tax (Cranston, Sintropix), life-sciences
submissions (Scoop), compliance (ComplyDo, MarkIt) — there is a second moat available.
An AI audit firm that actually holds the licence to sign an audit opinion is a
fundamentally different asset from software that helps an auditor.

**For agent infrastructure: cost/performance engineering (7) and workflow (3), with a
severe platform-absorption risk.**

This is the most crowded part of the dataset and the one with the weakest average
defensibility. The core risk: **your most likely competitor is the model vendor or the
hyperscaler, and they can ship your product as a feature.** Sandboxed execution,
tracing, evals, routing, memory, tool registries — every one of these has been or will
be absorbed into the major model platforms and cloud providers.

The infrastructure companies with genuine positions are the ones where the hard part is
*physics or systems engineering*, not product surface:

- **s2.dev** — "API for unlimited, durable, real-time streams." Durable log semantics
  at scale is hard engineering. Compare it to Kafka: the moat is correctness under
  failure, not the API.
- **Tilion** — "super fast, unblockable browser infra for agents." The word to notice
  is *unblockable*. That is an adversarial, operationally grinding problem — proxy
  networks, fingerprint management, a constant cat-and-mouse with bot detection. Hard
  to copy because it is not a codebase, it is an operation.
- **Hopper** — "the inference cloud for voice." Voice has a hard latency budget;
  hitting it end-to-end is a real systems achievement.
- **Morph** — fast models for coding agents; a speed-specialized model is a cost
  position (7).
- **Superserve, Maritime, Amika** — VM and sandbox fleets; this is capacity and
  scheduling, which has real operational depth but also the most direct hyperscaler
  overlap.

The ones most at risk are the thin control-plane products: gateways, routers,
dashboards, prompt managers. Useful, often well built, structurally fragile.

**The exception worth isolating: training data and RL environments.**

Sciloop, hillclimb, Perit.AI, The Agentic Data Co., Specific Labs, Epsilab, Acyclic
Labs, Zavo, Efficient Computation. These sell training signal to frontier labs.

Their moat is (4) *plus* an operational asset that looks like (6): a vetted network of
domain experts — physicians, quants, lawyers, machinists — who can produce and grade
examples. Recruiting, training, and retaining that network is slow, expensive, and does
not get easier with a better codebase. Of all seed-stage software categories in this
dataset, this is the one where I would most readily believe a defensibility claim.

The counter-risk is customer concentration: there are fewer than a dozen buyers on
earth, each of whom could build the capability in-house, and several already have.

---

## Industrials — 283 companies (11%, but 20% of 2026)

### What is here

Defense systems, drones and counter-drone, robotics and automated manufacturing, energy
generation and grid software, space launch and satellites, agriculture, and a large
sub-theme of **physical infrastructure for AI datacenters**. File 01 lists the companies.

### Moats available

**Physical/supply-chain (6) and regulatory (5), stacked — the strongest combination in
the dataset.**

This is why the shift matters strategically, not just numerically. A company that has
built a working actuator line, secured long-lead-time components, qualified a supplier,
and passed a certification is protected by things that cannot be cloned over a weekend.
Compare: a competitor to an AI SDR tool needs a month. A competitor to a defense
radar manufacturer needs years, capital, clearances, and a customer willing to re-run
qualification.

Breaking it down:

**Defense** stacks (5) and (2) in an unusual way. The moat is the *contract and the
clearance*: ITAR registration, facility clearances, a programme of record, and a
relationship with a procurement office that moves on multi-year cycles. Once you are in
a programme, displacing you requires the customer to re-qualify a new vendor, which they
hate doing. The flip side is that the barrier that protects you also delays you —
revenue can be years out, and the customer can cancel the programme.

**Energy for datacenters** stacks (6) with raw scarcity. Grid interconnection queues,
turbine order books, and transformer lead times are the binding constraints of the AI
buildout. A company holding an interconnect agreement or a turbine allocation owns
something that cannot be produced by software at any price. Aikido (offshore wind),
Atomarine (floating nuclear), Viraj Aero (gas turbines), Micora, HillStar — these are
bets on owning scarce physical capacity. High capital intensity, very slow, extremely
defensible if it works.

**Robotics** is the most contested. The hardware is increasingly commoditized — motors,
reducers, and compute are buyable. So the moat has to come from (4): operating data
from deployed fleets. This is why so many 2026 robotics companies are explicitly data
companies (Hemlock on force data, Praxis Robotics turning businesses into data vendors,
Aktoria's "human as API," Axonnic "capturing human skill," Shiraz AI's "robots that
learn on the job"). They have correctly identified that the moat is the data flywheel,
not the arm. Whether any of them reaches sufficient scale to make the flywheel spin is
the open question — and it is the same question that has defeated robotics companies for
twenty years.

**Space** is almost purely (6): launch cadence, manufacturing throughput, and regulatory
slots. Starcloud (Summer 2024, orbital datacenters) is the clearest instance of the
AI-plus-atoms thesis in the dataset — compute in orbit where power and cooling are free,
if you can solve launch economics and thermal engineering.

### The honest caveat

Industrials has the best moats *and* the worst failure mode. These companies need
large amounts of capital before they have a product, the sales cycles are measured in
years, and a single supplier or certification failure can end the company. The moat is
real; getting to it is the hard part, and seed-stage statistics in capital-intensive
hardware are not kind.

---

## Healthcare — 231 companies (9%)

### What is here

Three distinguishable groups.

**Clinical and administrative operations** — the largest. Kairos Health ("healthcare
practices on autopilot"), Avoca Systems ("AI operating system for radiology networks"),
Plena Health (specialty practices), Arctic Health ("AI-native credentialing and
contracting"), Hubble ("AI-native retrieval engine for medical records"), Sutrix
(clinical data cleaning), Ascenix (senior homes), Insurf ("AI-native decision layer for
health insurance"), Clicks Health (healthcare back office), LunaBill (AI voice for
billing teams), Amera (health-insurance claims processing).

**AI-native care delivery** — companies that are themselves the provider, not a vendor.
Altair Health ("the largest network of AI-native clinics"), Radley ("the AI-native
radiology practice"), Allia Health ("AI-native medical group for mental health"), Harbor
("AI-native CRO for clinical trial operations").

**Bio and diagnostics** — TareBio (rapid vaccines), Atlas Discovery ("AI-native pharma
company"), BioDelivera (programmable drug delivery), Helios Intelligence (1,000+
biomarkers from a drop of blood), Saccade (early Alzheimer's test), Nxtcure Labs ("AI
CRO with digital twins"), Ordo Labs ("regulated lab software, rebuilt around AI
agents"), Infera ("control lab instruments with natural language"), Rasyn.

### Moats available

**Regulatory (5) first, then workflow (3), then data (4) — in that order of reliability.**

Healthcare is the sector where the regulatory moat is both strongest and most
underestimated by engineers. Selling software into a hospital requires HIPAA
compliance, a signed BAA, usually SOC 2 and often HITRUST, a security review that takes
months, and — if the software influences a clinical decision — potentially FDA clearance
as a medical device. That is eighteen months and serious money before your first dollar.
It is a brutal barrier to entry, which means it is also a brutal barrier to your
competitors.

The second structural feature: **the buyer is not the user, and the payer is neither.**
A tool that saves a physician time is worthless unless it also improves the health
system's reimbursement or reduces its cost. The companies that figure out the money
flow — denied claims, coding accuracy, prior authorization, credentialing — get bought
quickly, because the ROI is a line on a finance report. The ones that only save
clinician time struggle.

This is why the **AI-native provider** group is strategically interesting. Rather than
selling to a health system and fighting its procurement, these companies *become* the
provider: they take the licence, the payer contracts, and the liability, and they
capture the full economic benefit of their own automation instead of a software fee.
The moat is a stack of (5) licensure + payer contracts, (3) their own operating system,
and (4) their own clinical data. That is the strongest stack available in healthcare —
at the cost of becoming a services business with services margins and clinical liability.

For **bio and diagnostics**, the moat is (5) plus (4): clinical validation data and
regulatory clearance. Timelines are long, capital needs are high, and the binary
outcome of a trial dominates everything else.

---

## Fintech — 190 companies (7%)

### What is here

The sector rebounded in 2026 (36 companies in 2025 → 68 in 2026) and its composition
changed completely.

**Insurance is now the dominant sub-sector**, which is new. Florin ("AI-native insurance
company that runs autonomously"), PRINCEPS ("AI-native insurance company for the compute
economy"), Redoubt Insurance ("autonomous commercial insurance"), Covera (AI quoting for
brokers), Hesper AI (claims investigation), Qlo ("underwrite commercial insurance in
Copilot or ChatGPT"), Huscarl ("autonomous AI actuary"), Ignition Benefits, Klaimee
("liability insurance for AI agents"), Ageospatial (physical intelligence for property
risk).

**Agent-native money movement** — a category that did not exist in 2023. Locus ("payment
infrastructure for AI agents"), Agentcard ("let agents buy anything online"), ernd ("the
credit card for AI companies"), Versine ("the agent-first consumer bank"), Gravy
("agents that move money, trade stocks, and file taxes"), Clean ("predict when an agent
is about to buy"), Uno Wallet.

**AI-native capital and trading** — Mnemonic Labs ("an AI-native Jane Street"), Spectre
Intelligence ("a multi-strategy trading firm that trains AI traders"), Prodigy Research
(a quant-finance model), Forward ("AI-native lender for private credit"), Elimentary
(private-credit fund operations), Masterpiece ("working capital for data companies
training frontier AI"), Computable ("the matching engine for compute"), Stoa ("the
market behind AI hardware"), River Markets (prime brokerage for prediction markets).

### Moats available

**Regulatory (5) above all, then balance sheet, then data (4).**

Fintech moats are mostly legal and financial, not technical. A licence — money
transmitter, broker-dealer, insurance carrier or MGA authority, a lending licence,
a bank partnership — takes a long time to get and is expensive to maintain. That is the
moat. The software on top is usually the easy part.

Three observations specific to this cohort:

**The insurance surge is a bet on underwriting as an ML problem with a regulatory wall
around it.** Insurance is attractive precisely because it is hard to enter: you need
capacity (a carrier willing to put capital behind your policies, or your own), actuarial
credibility, state-by-state filings, and claims-handling infrastructure. Combine that
with the fact that underwriting is a prediction problem with abundant historical data
and a direct financial feedback signal — loss ratio — and you get a sector where better
models convert directly into margin. The moat stack is (5) regulatory + (4) a loss-
experience data flywheel. Strong, if they survive the first bad loss year.

Note also the self-referential ones: insuring AI agents (Klaimee), insuring the compute
economy (PRINCEPS). The AI boom is generating its own novel risk classes, and nobody
has actuarial history for them. First mover there accumulates the only loss data that
exists, which is as pure a (4) moat as this dataset contains.

**Agent payments is a real infrastructure gap with a severe incumbent problem.** When an
autonomous agent transacts, the entire card-network trust model breaks: who is the
cardholder, who authorizes, how is a dispute adjudicated, what is the chargeback rule?
Someone has to solve it. But the people who *will* solve it are the networks and the
large processors, because the answer must be embedded in network rules. A startup can
win the developer-facing layer and the early standards position; it is unlikely to own
the rails. Moat: (2) distribution and (3) integration depth, not (5).

**The AI-trading-firm cluster has no moat and does not need one.** Mnemonic Labs and
Spectre Intelligence are not selling software — they are proprietary trading firms. Their
"moat" is returns. If the strategy works, nobody can copy it because nobody can see it;
if it stops working, no moat would have saved it. Judge them as funds, not startups.

---

## Consumer — 172 companies (7%)

### What is here

As file 01 covered: AI-native hardware and new interfaces (STASIS, Cyclon, Raven,
antimattr, Vexo, The Subvocal Company, Dydema, ANORIA, Fort), AI games and content
(Summer Engine, Melty, CodeWisp, Pax Historia, Mochi, Yam, Audora, Grocalo, Vyra),
agent-mediated consumer services (Trepo for groceries, Veeza AI for visas, Tsenta for
job applications, Anywhere for places and plans), and a scattering of learning apps
(Wondering, Doomersion).

### Moats available

**Distribution (2) and, for hardware, physical/supply chain (6). Very little else.**

This is the weakest-moat sector in the dataset, which is exactly why it is the smallest
share. The structural problems:

- The model is a commodity, available to every competitor at the same price.
- Consumers have near-zero switching costs and poor willingness to pay.
- Inference is a variable cost per use, so growth without monetization is a liability
  rather than an asset — the opposite of the classic consumer-internet playbook where
  marginal cost was ~zero and you could grow first and monetize later.
- The large platforms ship competing features for free to a billion users.

The AI-hardware bet is a rational response: a physical device gives you something to own
(supply chain, industrial design, a sensor stream nobody else has) and a reason for the
user to stay. The risk is that consumer hardware is a famously hard business —
manufacturing, returns, retail, and a direct collision with Apple and Meta.

The games and content group has a different logic: they are not competing with model
vendors, they are using models as a production tool to make content cheaper. The moat
there is ordinary content-business moat — IP, community, and taste — not technology.

---

## Real Estate and Construction — 49 companies (2%)

Small and steady. Semble ("takeoffs, design, and field work"), dili ("automating
compliance for construction"), Trayd (construction payroll and compliance), Moving
Atoms ("AI Scan to BIM"), Contour ("AI-native permitting for America's infrastructure"),
Bravi (home-improvement manufacturers), Drafted (home design).

**Moat: workflow (3) with a strong regional/regulatory flavour (5).** Construction
software lives or dies on whether it fits the way a specific trade in a specific
jurisdiction actually works — permitting rules, prevailing-wage filings, lien law, union
agreements. That fragmentation is why the sector never consolidates, and it is also the
moat: whoever masters one jurisdiction's permitting workflow is hard to displace there,
and hard to copy into the next jurisdiction, by themselves *and* by competitors.

The interesting 2026 angle is permitting and interconnection (Contour). Energy and
datacenter buildout is bottlenecked on paperwork as much as on steel, which makes
permitting software unexpectedly strategic.

---

## Education — 23 companies (1%), and Government — ~22

Education has nearly vanished: 6, 5, 11, then **1** company in the whole of 2026. This
is the sharpest decline in the dataset and deserves a direct explanation. Education's
core value proposition — explain this to me, test me, adapt to my level — was absorbed
almost completely by general-purpose chat assistants that students already have for
free. There is no moat available at all unless you own accreditation, a district
procurement relationship, or a credential that employers accept. Almost nobody at seed
stage does.

Government (around 22 companies, newly broken out as its own category) is the opposite
story: small but structurally attractive. Mayflower ("AI plug-in that automates HR
immigration screening and compliance") is typical. The moat is (5) in its purest form —
FedRAMP authorization, contract vehicles, and procurement relationships. Brutal to
obtain, nearly impossible to dislodge once obtained, and the buyer never churns.

---

## Summary table

| Sector | Count (2023–26) | Primary moat available | Realistically reachable at seed? |
|---|---|---|---|
| B2B — vertical operators | ~900 | System of record (3), sometimes regulatory (5) | Yes, but slowly, via integration grind |
| B2B — agent infrastructure | ~500 | Cost/performance (7) | Rarely — platform absorption risk is severe |
| B2B — training data / RL envs | ~50 | Proprietary data + expert network (4 + 6) | Yes; strongest software moat in the set |
| Industrials | 283 | Physical/supply chain (6) + regulatory (5) | Strongest moats, hardest to reach, most capital |
| Healthcare | 231 | Regulatory (5) + system of record (3) | Yes, if you survive the 18-month compliance runway |
| Fintech | 190 | Regulatory/licence (5) + loss data (4) | Yes in insurance and lending; no in trading |
| Consumer | 172 | Distribution (2), hardware supply chain (6) | Mostly no |
| Real Estate & Construction | 49 | Jurisdictional workflow (3 + 5) | Yes, narrowly |
| Government | ~22 | FedRAMP / contract vehicles (5) | Slow but durable |
| Education | 23 | Essentially none | No — which is why the category collapsed |

The pattern across the whole table: **moat strength correlates almost perfectly with how
little the moat has to do with software.** Licences, factories, power contracts, expert
networks, and accumulated proprietary data are defensible. Code is not. In an era when
a competent engineer with a model can reproduce most application software in weeks,
that correlation has got stronger, not weaker — and it is the central strategic fact of
this entire dataset.

---

Next: **[03 — The AI and software stack dissected](03-the-ai-software-stack-dissected.md)**
