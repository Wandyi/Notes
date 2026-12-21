# 01 — The four-year arc, 2023 to 2026

Reading 2,559 company descriptions in batch order is like watching a time-lapse. The
same founders, the same accelerator, the same two-minute pitch format — and yet the
*shape* of what people build changes completely about once a year. This file traces
that change and, more importantly, explains the mechanism behind each turn. The
mechanism is what lets you predict the next one.

The short version:

| Era | Batches | The characteristic company | What made it possible |
|---|---|---|---|
| Wrapper era | W23 – S23 | "ChatGPT for *X*" — a prompt, a UI, a vertical | A good model became available by API |
| Agent era | W24 – S24 | "AI employee for *X*" — multi-step work, a role replaced | Tool use, function calling, longer context |
| Agent-infrastructure era | F24 – F25 | "the *plumbing* for agents" — sandboxes, evals, gateways | Agents went to production and broke |
| Physical-AI era | W26 – F26 | "robots, defense, energy, fabs" | Capital reallocated to atoms; software layer saturated |

Each era does not replace the last. The wrapper companies that survived became agent
companies; the agent companies that survived became systems of record. What changes is
where the *new* founders aim.

## Era 1: the wrapper era (Winter 2023, Summer 2023)

### What it looked like

Read the Summer 2023 B2B list and the pattern is unmistakable. AiSDR: "AI that finds
the right buyers and books sales meetings." Giga: "AI Support Agent for Enterprises."
Inventive AI: "AI Agents For RFP and Questionnaire Response Automation." Sweep: "The
best AI coding assistant for JetBrains." Inlet: "AI timekeeping for legal professionals."
Rankai: "RankAI grows your website on autopilot."

The template is: take a job function, take a model API, put a thin product between them.

### The mechanism

For about fifteen years before this, the hard part of building a software company was
*building the software*. GPT-3.5 and GPT-4 moved an entire class of previously
impossible features — summarize this, draft that, classify these — from "research
project" to "one API call." The cost of a credible demo collapsed to roughly a weekend.

When the cost of a demo collapses, the number of demos explodes. That is the whole
story of 2023. B2B was 67.7% of the cohort, the highest share in the window, because
B2B is where you can charge money for a thin layer over a model and have someone pay
on a credit card the same week.

### What was *also* true, and easy to miss

Buried in the same 2023 lists are companies that were not wrappers at all and that
aged extremely well:

- **ParadeDB** — "You should just use Postgres." Postgres extensions for search and
  analytics. Nothing to do with the LLM wave; it is database engineering.
- **Shadeform** — "The GPU Cloud Marketplace." A pure arbitrage/aggregation play on
  compute scarcity.
- **Trainy** — "Infrastructure for managing GPU clusters for training/serving."
- **Tiptap** — an open-source document editor, which has since repositioned as
  "for humans and AI agents."
- **Morph** — now "fast models optimized for coding agents."
- **HappyRobot** — AI agents for freight and logistics operations.

These are the 2023 companies with real engineering depth, and it is not a coincidence
that they are the ones whose current one-liners still sound contemporary. The wrappers
either died, pivoted, or ground their way into becoming systems of record.

### The fatal flaw of the era

A wrapper's product is a prompt plus a UI. Both are copyable in days. Worse, the model
vendor itself is the most likely competitor: every capability that a wrapper adds is a
candidate for the next model release to absorb. Founders called this "being
OpenAI-killed," and it happened repeatedly through 2023 and 2024.

The survivors escaped in one of three ways, and this is the single most transferable
lesson in the whole collection:

1. **Go down the stack** — build the infrastructure the wrappers need (Shadeform,
   Trainy, Morph).
2. **Go into the workflow** — stop being a feature and become the system of record
   where the work actually lives, so that ripping you out means losing history
   (HappyRobot, the legal and accounting platforms).
3. **Go into the data** — accumulate proprietary data the model vendor cannot buy.

Everything in eras 2, 3 and 4 is some version of these three escapes.

## Era 2: the agent era (Winter 2024, Summer 2024)

### What it looked like

The vocabulary flips from "assistant" and "copilot" to "agent" and "AI employee." The
pitch is no longer "helps your SDR write emails" but "is your SDR." The scope expands
from a single call to a multi-step job with tools, retries, and an outcome.

By Fall 2025 you can see this fully matured: Jarmin, "AI Employees for human-level
roles." Alder, "AI employees for finance and accounting." Zalos, "Hire Zalos AI workers
to run your finance department." Denki, "The full-stack AI financial audit firm."
Clerked, "AI clerks that automate your payables."

### The mechanism

Two model capabilities enabled this, and it is worth being precise about which.

**Reliable tool/function calling.** Once a model can emit a structured call to an
external function and consume its result, you can build a loop: think, call, observe,
think again. That loop is an agent. Before reliable structured output, the loop broke
too often to sell.

**Longer context.** A multi-step job needs the history of its own previous steps in
view. Context windows going from a few thousand tokens to hundreds of thousands moved
multi-step work from "fragile" to "usually fine."

### The commercial consequence: selling outcomes, not seats

This is the part most engineers under-appreciate. The agent era changed the *pricing
model*, and the pricing model changed what was worth building.

A copilot is sold per seat, because it makes an existing employee faster. Its ceiling
is the number of employees. An agent that *does the job* can be sold per outcome — per
resolved ticket, per invoice processed, per claim adjudicated — and its ceiling is the
customer's labour budget for that function, which is one to two orders of magnitude
larger.

That re-pricing is why 2024–2026 founders chase unglamorous back-office work. "AI agents
for insurance operations" (Strada) sounds boring next to a consumer app. It is also a
line item worth millions per customer per year. Follow the budget and the batch
composition stops looking random.

### What broke

Agents in production failed in ways that demos never showed:

- They were **non-deterministic**, so the same input gave different outputs and nobody
  could write a regression test.
- They were **unobservable** — when a twelve-step run went wrong, you could not tell
  which step did it.
- They were **unbounded** — a looping agent could burn a fortune in tokens or take an
  action nobody authorized.
- They **had no security model** — an agent with a user's credentials has the user's
  full blast radius.

Every one of these failures became a company in era 3.

## Era 3: the agent-infrastructure era (Fall 2024 through Fall 2025)

### What it looked like

This is the era where YC stopped funding agents and started funding the ground under
them. From the Fall 2025 B2B list alone:

- **Lemma** — "Production Monitoring for AI agents."
- **The Context Company** — "Find what's losing you customers and money in your AI
  agent and fix it."
- **dari.dev** — "The Routing Layer for AI Agents."
- **Metorial** — "MCP gateway and AI control plane."
- **Multifactor** — "Zero-trust authentication, authorization, and auditing for AI agents."
- **LogosGuard** — "The sensitive data redaction layer for AI."
- **Locus** — "Payment infrastructure for AI agents."
- **Amika** — "Turn any spare computer into agent devboxes or CI runners."
- **Specific** — "The cloud platform built for coding agents."
- **s2.dev** — "API for unlimited, durable, real-time streams."
- **Unsiloed AI** — "API for parsing multimodal unstructured data."
- **Hyperspell** — "Your Company Brain."
- **Sourcebot** — "Helping humans and AI agents understand massive codebases."

Read that list as a stack diagram and it is a complete operating system: compute,
storage, networking, identity, auth, observability, payments, and a filesystem — all
rebuilt with "for agents" appended.

### The mechanism

This is the oldest pattern in computing, playing out at high speed. A new kind of
workload appears; the first builders hand-roll everything around it; the common parts
get factored out and sold. Web apps did this (1995–2005: hosting, then CDNs, then
PaaS). Mobile did it (2008–2014: crash reporting, push, analytics, MBaaS). Containers
did it (2014–2020: registries, orchestration, service mesh, policy).

Agents did it in roughly eighteen months, which is the fastest instance of the pattern
anyone has seen. If you have built platform infrastructure before, this era is the
most legible part of the whole dataset — it is the same problems you already know,
with a non-deterministic caller.

### The sharpest observation in the data

By Fall 2026 the stack is no longer being *described* as novel. Look at these
descriptions and notice how ordinary the nouns are:

- **Superserve** — "Virtual machines for long-horizon agents."
- **ObsessionDB** — "Real-time data warehouse for agents."
- **Tilion** — "Super fast, unblockable browser infra for agents."
- **FlashDrive** — "One shared drive for your team and all your AI agents."
- **Agent Relay** — "Slack for your team's agents."
- **Terse** — "Open Source Infrastructure for Multiplayer AI."
- **GrayPass** — "Stop AI agents from taking unauthorized actions inside user accounts."
- **Stacktrace** — "Control layer for AI agents."
- **Maritime** — "The managed cloud for AI agents."
- **Tilo** — "The Microsoft of the AI era: the operating system for AI agents."

Virtual machines. A data warehouse. A browser. A shared drive. A chat tool. An access
control layer. These are the primitives of ordinary computing, re-instantiated for a
caller that is a model rather than a person. The agent has quietly become a *user
class* — something that needs an identity, a quota, an audit log, a workspace, and a
spending limit.

That reframing is the single most useful idea to take from this collection, and file 03
builds the whole taxonomy on it.

### The second half of era 3: data and environments

Alongside infrastructure, a distinct category appears: companies whose product is not
software at all but **training signal**.

- **Specific Labs** — "Real World Environments and Data for AI."
- **Sciloop** — "Expert STEM reasoning data for frontier AI labs."
- **hillclimb** — "Training Data for Recursive Self-Improvement."
- **Zavo** — "Data research lab for frontier AI."
- **Efficient Computation Inc.** — "building principled reinforcement learning environments."
- **Epsilab** — "Long horizon reinforcement learning environments from real-life data."
- **Perit.AI** — "Expert-collected voice and RL training data for frontier AI labs."
- **The Agentic Data Co.** — "Training data for speech models."
- **Acyclic Labs** — "Benchmarks, RL envs and infra for scaling agent swarms."
- **Robocurve** — "Evals for robots."
- **BioStack Platforms** — "Real world training envs for healthcare AI models."

This exists because the industry ran out of easy internet text. Improving a model on
a specialized task now requires either expert-generated examples or an *environment*
the model can practise in with a verifiable reward. Both are expensive, both are
labour-coordination problems as much as engineering problems, and both are genuinely
hard to copy — which makes this one of the few seed-stage categories with a real moat.
File 02 returns to this.

## Era 4: the physical-AI era (Winter 2026 through Fall 2026)

### What the numbers say

Industrials: 12 companies in 2023, 41 in 2024, 63 in 2025, **167 in 2026**. Nearly a
fifth of the 2026 cohort. Reading the Fall 2026 Industrials list is like reading a
different accelerator's directory:

- **Defense** — Keres ("reusable, unmanned, jet fighters"), Polemos Industries
  ("AI-guided ballistic missiles, built for mass manufacturing"), Caladh (maritime
  anti-drone), Kairox Systems (drones that fly and swim), Streamline Systems ("building
  the replacement for GPS"), Earendil Robotics (small-unit drone-swarm defence),
  Vernius Systems (mass-deployable air-defence radars).
- **Energy, mostly for datacenters** — Aikido Technologies (offshore wind-powered
  datacenters), Atomarine (floating nuclear-powered datacenters at sea), Viraj Aero
  (gas turbines for datacenters), Liquid Energy (solar-powered inference modules),
  Micora, HillStar, Talos (grid predictive maintenance), Evardi (grid outage
  engineering).
- **Robotics and manufacturing** — Theseus Robotics (humanoids restocking shelves),
  Odin Robotics ("robots that reprogram themselves"), twentyfour26 (autonomous machining
  factories), Silica ("actuators for Physical AI"), Hemlock ("force data collected at
  scale for training physical AI models"), Nines ("robot pit crew for AI data centers").
- **Space** — RATLOG (heavy-lift rockets), Orca Aerospace (onboard AI satellite
  operators), Central Blue (power-beaming satellites), Inflection Space Systems (mass
  satellite manufacturing), Ethos Space Resources (silicon made on the Moon).

### The mechanism — three forces at once

**First, software saturated.** When four hundred companies a year pitch an AI agent for
a business function, the marginal one is worth very little. Founders who want a
defensible position are pushed toward problems where the hard part is not the model.

**Second, the datacenter buildout became an industrial problem.** Notice how much of the
Industrials list is *not* about robots in the abstract — it is about powering, cooling,
building and maintaining AI datacenters. Aikido, Atomarine, Viraj Aero, Liquid Energy,
Nines, Applied Kinetics ("AI-native manufacturing for data centers"), Pacific ("robotic
factories to mass produce data centers"), Marengo ("AI-native engineering firm
designing data centers"). The AI boom created a physical bottleneck — electricity,
turbines, transformers, skilled trades — and founders are attacking the bottleneck
rather than the thing it bottlenecks. This is the clearest case of "sell shovels" in
the dataset.

**Third, defense became fundable.** For most of YC's history, weapons were effectively
off the menu for a seed accelerator. In 2026 a batch contains companies openly building
guided munitions and counter-UAS systems. That is a change in what the capital market
will fund, driven by geopolitics, not a change in technology.

### Why "physical AI" and not just "hardware"

The phrase matters. These are not hardware companies in the 2015 sense. The thesis
running through them is that the same learning methods that worked on text now work on
actuation, and that the bottleneck has moved from *algorithms* to *data from the
physical world*.

Which is exactly why you also see Hemlock ("force data collected at scale for training
physical AI models"), Praxis Robotics ("turns real businesses into robotics data
vendors"), Aktoria Robotics ("human as API for robots"), Axonnic ("capturing human
skill"), and Shiraz AI ("robots that learn on the job"). The scarce asset is not a
better controller; it is teleoperation and force data at scale. Same insight as era 3's
RL-environment companies, pointed at atoms.

### The software inside the physical era

Do not read Industrials as "not for software engineers." A large fraction of these
companies are mostly software:

- **Dreamscale Labs** (tagged B2B) — "Cloud inference for robotics."
- **Hebbian Robotics** — "Foundational infrastructure for Physical AI."
- **Neuron Industries** — "Industrial Controllers built for AI."
- **Runtime** — "Agentic Robotics."
- **Asim** — "Enable robots to operate safely in the real world."
- **Robocurve** — "Evals for robots."
- **Dualizer** (B2B) — "Agentic physics simulation that debottlenecks manufacturing."
- **Kanopy** — "Computer vision operating layer for physical infrastructure."

Low-latency inference, real-time control loops, simulation, fleet orchestration, safety
envelopes, telemetry at high frequency. These are distributed-systems problems with
hard deadlines. File 04 argues this is where a senior backend engineer's existing
skills transfer at the highest premium, because very few people have both halves.

## What happened to Consumer, and why it matters

Consumer peaked at 9.2% in 2024 and fell to 5.2% by 2026 — 44 companies out of 854.
That is the lowest consumer share in the window, in the middle of the most capable
consumer technology wave in two decades. Why?

Because consumer AI has brutal economics for a seed-stage company. Inference costs
money per use, consumers do not pay much, retention is poor when the underlying model
is the product, and distribution is owned by a handful of apps that ship the same
features for free.

The 2026 consumer companies that exist have mostly stopped competing on models and
moved to **hardware and interface**, where there is something physical to own:

- **STASIS** — smart glasses reading the brain via eye movements.
- **The Subvocal Company** — "Talk to your computer without making a sound."
- **Cyclon** — "a phone where AI is the interface"; **Raven** — "AI phone built around agents."
- **antimattr** — "voice-first hardware interface for human-agent interaction."
- **Vexo** — "An AI bracelet that remembers your day and acts before you ask."
- **Dydema** — non-surgical thought control of a computer.
- **ANORIA** — a wearable that reads emotions.

The bet is that the next interface shift is a device, and that owning the device is the
only consumer moat left. Alongside this is the other surviving consumer niche — AI
games and content (Summer Engine, "the AI game engine"; Melty, "programmable games for
RL and Evals"; Mochi, anime; Yam, AI romance sims) — where the model is a *content
production* tool rather than the product itself.

## Reading the arc forward

The four eras follow a rhythm you can extrapolate from:

1. A capability becomes cheap → an explosion of thin applications.
2. The applications hit production reliability limits → an explosion of infrastructure.
3. The infrastructure commoditizes → the scarce input (data, environments, energy,
   skilled labour, physical capacity) becomes the business.
4. Founders chase the scarcity → the frontier moves to wherever the bottleneck now is.

By late 2026 the bottleneck is visibly **electricity, manufacturing capacity, and
real-world data**, not model quality. If that holds, the next turn is in the direction
of whatever becomes scarce when those are solved — most plausibly verification and
trust (can we prove this autonomous system did the right thing?), which is already
showing up in Fall 2026 as Axiomat ("AI that never hallucinates"), Repovive ("scaling
formal verification for chips and critical software"), Workers IO ("simulation
environments for verifying mission-critical software"), and Plover Labs ("enable
enterprises to ship agent code without human review").

That last cluster is worth watching closely. It is the smallest of the categories in
the data, and it is the one whose problem — proving a non-deterministic system behaves
— has no known good solution.

---

Next: **[02 — Sector by sector, with moats](02-sector-by-sector-and-their-moats.md)**
