# 03 — The AI and software stack, dissected

This file answers the second half of the brief: of the tech startups — specifically the
AI and software ones — *what are they actually building?*

The organizing idea comes from file 01, and it is worth restating because everything
below hangs on it.

> By 2026, an AI agent has become a **user class**. Not a feature, not a library — a
> kind of principal that needs an identity, a workspace, a filesystem, a budget, a
> permission set, an audit log, and a way to be observed when it misbehaves.

Once you see that, the entire B2B half of recent YC batches stops looking like a
thousand unrelated AI products and starts looking like a single coherent project:
**rebuilding the computing platform for a non-human, non-deterministic user.**

Below are twelve layers of that project, from the metal upward, each with real
companies from the directory. For each layer there is a short engineering note on what
the actual hard problem is — because the pitch and the hard problem are often different
things.

---

## Layer 1 — Compute and inference serving

**What they build.** Places to run models cheaply, quickly, or in a specific location.

- **Shadeform** (S23) — "The GPU Cloud Marketplace." Aggregates capacity across
  providers; arbitrage on a scarce, price-volatile resource.
- **Trainy** (S23) — "Infrastructure for managing GPU clusters for training/serving."
- **RouterPlus** (F26) — "Marketplace for AI inference: the right model at the best
  price."
- **Hopper** (F26) — "The inference cloud for voice."
- **Dreamscale Labs** (F26) — "Cloud inference for robotics."
- **Nodus Compute** (F26) — "Maximize the AI you get from your infrastructure."
- **Caveman** (F26) — "Infrastructure for efficient AI."
- **Munito AI** (F26) — "Open-model AI cloud for Europe, private by default."
- **Liquid Energy** (F26) — solar-powered "NanoDC" inference modules.
- **SF Tensor** (F25) — "Infrastructure for AI labs to focus on research."

**The actual hard problem.** Not "run a model" — that is a container. It is *scheduling
under scarcity with heterogeneous hardware and bursty, unpredictable demand*. You have
a fleet of mixed accelerators with different memory profiles, requests with wildly
different shapes, a hard constraint that idle GPU time is pure loss, and a latency SLO.
This is a bin-packing and queueing problem with an unusually punishing cost function.

Notice the specialization: voice, robotics, Europe. Generic inference is commoditized by
the hyperscalers, so the remaining positions are **latency-constrained** (voice needs
sub-300 ms round trips; robotics needs control-loop determinism) or **jurisdiction-
constrained** (EU data residency). Both are real constraints that a generic provider
handles badly.

---

## Layer 2 — Execution environments and sandboxes

**What they build.** Somewhere for an agent to actually run code, with isolation.

- **Superserve** (F26) — "Virtual machines for long-horizon agents."
- **Maritime** (F26) — "The managed cloud for AI agents."
- **Amika** (F25) — "Turn any spare computer into agent devboxes or CI runners."
- **Specific** (F25) — "The cloud platform built for coding agents."
- **Boxes.dev** (F26) — "Team development environments for coding with AI."
- **Graphide** (F26) — "Test runners 10x faster than GitHub, built for agents."
- **Routant** (F26) — "Last mile deployment and connectivity for Agents as a Service."

**The actual hard problem.** Cold start versus isolation. An agent needs an environment
*now* (it is in the middle of a reasoning loop, and a 30-second VM boot destroys the
UX), it needs to execute untrusted generated code, and it may need that environment to
persist for hours or days of a long-horizon task with the ability to pause and resume.

Those three requirements fight each other. Containers start fast but isolate weakly.
VMs isolate well but start slowly. MicroVMs are the usual compromise, with snapshot/
restore for the persistence requirement. The phrase "long-horizon" in Superserve's
pitch is the whole thesis: a sandbox that lives for a week has completely different
economics and state-management problems from one that lives for a second.

This is also the layer where the hyperscaler overlap is most direct, which is why the
differentiated plays are at the edges — Amika's spare-capacity angle, Graphide's
test-runner specialization.

---

## Layer 3 — State, memory, and context

**What they build.** Where an agent's knowledge and working state live.

- **ObsessionDB** (F26) — "Real-time data warehouse for agents."
- **FlashDrive** (F26) — "One shared drive for your team and all your AI agents."
- **Hyperspell** (F25) — "Your Company Brain."
- **Nessie** (F25) — "Shared context across ChatGPT, Claude, Codex, Cursor and more."
- **Sona8** (F26) — "AI context layer: interviews employees to map and automate workflows."
- **Moss** (F25) — "Real-time semantic search for Conversational AI."
- **Sourcebot** (F25) — "Helping humans and AI agents understand massive codebases."
- **Aspect** (F25) — "Intelligent media storage for creative teams."
- **ParadeDB** (S23) — Postgres for search and analytics.

**The actual hard problem.** Retrieval quality under a latency budget, and the fact that
*context is a scarce resource being spent, not a cache being filled*.

The naive view is "put the documents in a vector database." The real constraints:

- The context window is finite and the marginal token is expensive, so you are running
  a selection problem, not a lookup.
- Freshness matters — an agent acting on a stale document causes a real-world error.
- Permissions must survive retrieval. If user A's agent can retrieve user B's document
  because the embedding index does not carry ACLs, you have built a data breach. This
  is the single most common serious bug in enterprise RAG systems.
- Pure vector search underperforms hybrid (lexical + semantic + recency + structure)
  almost everywhere, which is why ParadeDB's "just use Postgres" position aged well:
  most teams discovered they needed joins, filters, and transactions more than they
  needed a specialized vector store.

Nessie's angle — one memory shared across several assistants — points at a real
emerging problem: context is becoming a user's portable asset, and right now it is
trapped per-vendor.

---

## Layer 4 — Orchestration, routing, and control planes

**What they build.** The layer that decides which model, which tool, which step, which
budget.

- **dari.dev** (F25) — "The Routing Layer for AI Agents."
- **Stacktrace** (F26) — "Control layer for AI agents."
- **Metorial** (F25) — "MCP gateway and AI control plane."
- **Tilo** (F26) — "The Microsoft of the AI era: the operating system for AI agents."
- **Terse** (F26) — "Open Source Infrastructure for Multiplayer AI."
- **Agent Relay** (F26) — "Slack for your team's agents."
- **Spacesheep** (F26) — "The workspace for agents and teams."
- **OpenCrawl** (F26) — "Multiplayer for your coding agents."
- **Composal** (F26) — "Always-on agents that don't wait to be prompted."
- **Mirrors** (F26) — "Real-time steering for production AI agents."
- **Acyclic Labs** (F26) — "Benchmarks, RL envs and infra for scaling agent swarms."

**The actual hard problem.** Routing is a three-way optimization — cost, latency,
quality — where the quality axis is unmeasurable in advance. You cannot know whether
the cheap model will suffice for *this* request until after you have run it, so routing
must be either predictive (classify difficulty first, which costs latency) or
speculative (try cheap, verify, escalate, which costs tokens).

The "multiplayer" and "swarm" companies are addressing something harder and newer: when
several agents work on shared state, you have a **concurrency problem with no locks and
no transactions**. Two coding agents editing the same repository is a merge conflict
problem where neither party can be told to wait. This is distributed-systems work —
consensus, conflict resolution, idempotency — wearing new clothes, and the people who
already understand CRDTs and optimistic concurrency have an enormous head start here.

---

## Layer 5 — Identity, authorization, and agent security

**What they build.** Who is this agent, what may it do, and how do we stop it doing
something else.

- **Multifactor** (F25) — "Zero-trust authentication, authorization, and auditing for AI agents."
- **GrayPass** (F26) — "Stop AI agents from taking unauthorized actions inside user accounts."
- **Armorer Labs** (F26) — "AI agent security for regulated industries."
- **LogosGuard** (F25) — "The sensitive data redaction layer for AI."
- **DeepMark** (F26) — "Caller ID for Voice AI."
- **Proof of Human** (S23) — "continuous human verification without CAPTCHAs."
- **Archangel Health** (F26) — "Infra to make AI safe enough to practice medicine."
- **Cesara** (F26) — "agentic trust layer for health systems."

**The actual hard problem.** The entire existing authorization stack assumes a principal
that is either a human (interactive, with a session) or a service (non-interactive, with
a static scope). An agent is neither: it acts on a human's behalf, with delegated
authority, across many systems, taking actions nobody enumerated in advance.

The specific unsolved pieces:

- **Delegation with attenuation.** An agent should get a strict subset of the user's
  rights, scoped to a task, time-boxed, and revocable mid-flight. OAuth scopes are far
  too coarse for this.
- **Confused-deputy at scale.** An agent reads a web page; the page contains text that
  looks like an instruction; the agent acts on it using the user's credentials. This is
  prompt injection, and framed properly it is a *privilege* problem, not a prompt
  problem — the fix is capability restriction, not better prompting.
- **Attribution.** When something goes wrong, which agent, acting for which human, under
  which delegation, took which action? "Caller ID for Voice AI" is the same question
  for inbound voice.

This layer is small today relative to its importance. If you want a bet on where the
B2B software money moves next, the fact that enterprises are deploying agents faster
than they are deploying controls for agents is the most obvious gap in the dataset.

---

## Layer 6 — Observability, evaluation, and quality

**What they build.** Knowing whether the thing works.

- **Lemma** (F25) — "Production Monitoring for AI agents."
- **The Context Company** (F25) — "Find what's losing you customers and money in your
  AI agent and fix it."
- **Papaya** (F26) — "Continuously improve the quality of your AI agents."
- **Baserun** (S23) — "Observability and evaluation platform for LLM apps."
- **Energent AI** (S23) — "AI that audits AI — catching hallucinations before you ship."
- **Deeptrace** (F25) — "AI agents for on-call."
- **Minro** (F25) — churn-risk detection.
- **Robocurve** (S26) — "Evals for robots."

**The actual hard problem.** Classical observability answers "what happened and how
long did it take." Agent observability must answer **"was that right?"** — and
correctness is not a field you can emit in a span.

What makes it genuinely hard:

- There is no ground truth at runtime. You find out the answer was wrong when a customer
  complains, days later.
- The unit of work is a trace with branches, retries, and tool calls, not a request. A
  twelve-step trace that produced a bad answer has twelve candidate culprits.
- Evaluation is itself usually a model, so your measuring instrument has the same
  failure mode as the thing it measures.
- Regression testing is statistical. A change does not make things "pass" or "fail"; it
  shifts a distribution, and you need enough samples to distinguish a real regression
  from noise.

If you have run production systems, the right mental model is: this is SLO engineering
where the SLI cannot be computed, only estimated. Nobody has solved it well. It is one
of the most intellectually open problems in the stack.

---

## Layer 7 — Tool access: browsers, APIs, and the real world

**What they build.** Giving agents hands.

- **Tilion** (F26) — "Super fast, unblockable browser infra for agents."
- **Pomerado** (F26) — "Turn any website into a deterministic API for your agents."
- **Parse** (F25) — "Build an API to interact with any website."
- **Phone Harness** (F26) — "Let your agent use phones."
- **Jinko** (F26) — "Travel Search & Booking Infrastructure for AI agents."
- **The Hog** (F25) — "Real-time web intelligence API for AI agents and GTM teams."
- **Leadbay** (F25) — "One MCP/API to find any information on companies and people."
- **Fiber AI** (S23) — fresh data APIs for AI sales and recruiting.
- **Aucert** (F26) — "Expert AI agents that explore, understand, and verify mobile apps."
- **Mogura** (F26) — "Get your product discovered and chosen by AI agents."

**The actual hard problem.** Most of the world's functionality has no API, so agents use
the UI — and UIs are hostile to automation. They change without notice, they are slow,
they are behind bot detection, and they are non-deterministic to drive.

The word **deterministic** in Pomerado's pitch is the key insight of this whole layer.
An agent that re-derives "how do I book a flight on this site" on every run is slow,
expensive, and unreliable. The winning pattern is to *learn the interaction once and
compile it into a reusable, deterministic script*, falling back to exploration only
when the script breaks. That is a caching and invalidation problem, and like all
caching problems the hard part is knowing when the cache is stale.

Mogura is worth a separate note because it inverts the direction: as agents become the
ones browsing and choosing products, "being findable and selectable by an agent"
becomes a marketing discipline. That is SEO for a machine audience, and it is a
plausible large category that barely exists yet.

---

## Layer 8 — Payments and commerce for agents

**What they build.** Letting agents spend money without disaster.

- **Locus** (F25) — "Payment infrastructure for AI agents."
- **Agentcard** (S26) — "let agents buy anything online."
- **ernd** (F26) — "The Credit Card for AI Companies."
- **Clean** (F26) — "Predict when an agent is about to buy."
- **Versine** (F26) — "The agent-first consumer bank."
- **Gravy** (X26) — "Agents that move money, trade stocks, and file taxes."
- **Klaimee** (X26) — "Liability insurance for AI agents."

**The actual hard problem.** Every anti-fraud system in payments is built to detect
automation. An agent transacting looks exactly like a bot attack: new device, headless
browser, unusual velocity, no human-like timing. So the agent either gets blocked or,
worse, gets through in a way that makes the merchant liable.

Solving it needs an answer to: who authorized this, what is the per-task spending
limit, how is a dispute adjudicated when no human saw the purchase, and who eats the
loss. Those are network-rule questions, not engineering questions, which is why file 02
judged the moat here as weak for startups — but the *problem* is unambiguously real.
Klaimee insuring agent actions is the clearest signal that the industry expects agents
to cause expensive mistakes.

---

## Layer 9 — Models, post-training, and specialization

**What they build.** Models tuned for a job, and the machinery to tune them.

- **Morph** (S23) — "Fast models optimized for coding agents."
- **Latent** (F26) — "Automated post-training for LLMs."
- **OpenLake Technologies** (F26) — "deploy models that improve in real time."
- **Perceptual Labs** (F26) — "Weight-space programming neolab."
- **Kalpa Labs** (F25) — "Scaling generalist speech models."
- **Automorphic** (S23) — "Infuse knowledge into language models with just 10 samples."
- **Prodigy Research** (S26) — a model for quantitative finance.
- **decuff** (X26) — "Uncensored AI models, served at scale with zero data retention."
- **Axiomat** (F26) — "AI that never hallucinates."

**The actual hard problem.** For most of 2023–2025 the correct answer to "should we
fine-tune?" was no — prompting plus retrieval was cheaper and better, and your tuned
model was obsolete at the next frontier release. What changed is that **distillation and
post-training for a narrow task now reliably beats a general model on cost and latency
for that task**, and cost and latency are what production cares about.

So the live engineering questions are: how do you generate the training set (usually
from your own production traces plus a stronger model's outputs), how do you evaluate
whether the distilled model is actually equivalent, and how do you re-run the whole
pipeline when the base model changes. That last one — treating post-training as a
continuously re-run build pipeline rather than a one-off project — is what Latent's
"automated post-training" is selling, and it is the right framing.

---

## Layer 10 — Training data and environments

Covered as a strategic category in files 01 and 02; included here for completeness of
the stack.

Sciloop, hillclimb, Perit.AI, The Agentic Data Co., Specific Labs, Epsilab, Zavo,
Efficient Computation Inc., BioStack Platforms, Melty ("programmable games for RL and
Evals"), General Context Labs, Hemlock (force data for physical AI), Praxis Robotics.

**The actual hard problem.** Building an environment where a model can practise and the
reward is *verifiable*. For code, you have compilers and tests, which is why coding
agents improved fastest. For law, medicine, finance, or manipulation, there is no
compiler — so you must construct a simulator faithful enough that performance inside it
transfers outside it, and the gap between those two is where these companies live or
die.

The second hard problem is organizational, not technical: recruiting and managing a
network of genuine domain experts at scale, with quality control on their output. That
is an operations business wearing an AI business's clothes, and it is the source of the
moat.

---

## Layer 11 — The AI-native coding workflow

**What they build.** Tooling for teams whose code is largely written by agents.

- **Scott AI** (F25) — "The planning layer for teams that build with coding agents."
- **Compyle** (F25) — "The coding agent that actually collaborates with you."
- **MOVEdot** (F25) — "The Operating System for Agentic Engineering."
- **Plover Labs** (F26) — "Enable enterprises to ship agent code without human review."
- **Rystic** (F26) — "Test agents and code changes in high-fidelity simulated environments."
- **Workers IO** (F26) — "Simulation environments for verifying mission-critical software."
- **Repovive** (F26) — "Scaling formal verification for chips and critical software."
- **ByteAsk** (F26) — "Software factory for high-performance C, C++ and CUDA."
- **Sweep** (S23) — AI coding assistant for JetBrains.
- **Terracotta AI** (S23) — "AI-powered Infrastructure as Code PR reviews."
- **Antigen** (F25) / **Veria Labs** (F25) / **OpenHack** (F26) / **0.security** (F26) —
  continuous offensive security and AI pentesting.
- **Kestrel AI** (F25) — "AI Agents for Platform Engineering."

**The actual hard problem, and why this layer deserves your attention most.**

Code generation is solved well enough that it is no longer the bottleneck. The
bottleneck moved to **review and verification**. A team that produces ten times more
code has not become ten times faster if a human must still read all of it — the
constraint simply relocated to the reviewer.

Plover Labs states the goal with unusual honesty: ship agent-written code *without human
review*. For that to be acceptable you need something other than a human's judgment
standing behind the change. The candidates are exhaustive test generation, high-fidelity
simulation (Rystic, Workers IO), formal verification (Repovive), and tightly constrained
blast radius. Notice that three of these four are techniques that were considered too
expensive for ordinary software — formal methods in particular have always been
reserved for avionics and chips. The economics change if a machine does the work of
writing the specifications and proofs.

The security sub-cluster is the same logic from the attacker's side: if code volume
explodes, vulnerability volume explodes, and continuous automated offense becomes the
only way to keep up.

If you are a senior engineer deciding where to invest attention, **this layer is where
your existing judgment is worth the most and is least substitutable**. Writing code is
being automated. Deciding whether code is correct, safe, and architecturally sound is
not, and the demand for it is rising in direct proportion to the volume of generated
code.

---

## Layer 12 — The application layer, reconsidered

Above all twelve layers sit the hundreds of vertical companies from file 02 — the AI
accountants, lawyers, claims adjusters, dispatchers, and schedulers.

The thing to understand about them from an engineering perspective: **by 2026 the model
is the least interesting part of these products.** Every competitor has the same models.
What differentiates them is:

- the depth and reliability of integrations into legacy systems of record (ERPs,
  EHRs, mainframes, EDI, state portals, bank files);
- the quality of their escalation design — what happens on the cases the agent cannot
  handle, which is where customer trust is actually won or lost;
- their domain-specific evaluation harness, which is the only thing that lets them ship
  changes without regressing a customer's workflow;
- their handling of the long tail of exceptions, which is 80% of the engineering work
  and 0% of the demo.

Hypercubic ("agentic AI for mainframe operations and modernization") is a nice emblem
of the whole layer: the AI is the easy half; understanding COBOL, JCL, and a bank's
batch window is the hard half.

---

## The stack at a glance

| Layer | What it provides | The real engineering problem |
|---|---|---|
| 1. Compute / inference | Somewhere to run models | Scheduling under scarcity; latency SLOs |
| 2. Execution sandboxes | Somewhere for agents to run code | Cold start vs. isolation vs. long-lived state |
| 3. State / memory / context | What the agent knows | Retrieval quality, freshness, permission-safe indexing |
| 4. Orchestration / routing | Which model, step, budget | Cost/latency/quality optimization; multi-agent concurrency |
| 5. Identity / authz / security | Who may do what | Attenuated delegation; injection as privilege escalation |
| 6. Observability / evals | Did it work? | Correctness without ground truth; statistical regression testing |
| 7. Tool access | Hands on the world | Non-deterministic UIs; compiling interactions into scripts |
| 8. Payments | Spending money safely | Anti-fraud designed to block exactly this; liability |
| 9. Models / post-training | Specialized models | Distillation pipelines that survive base-model churn |
| 10. Data / RL environments | Training signal | Verifiable reward; sim-to-real gap; expert network ops |
| 11. AI-native dev workflow | Shipping agent-written code | Verification at volume; review is the new bottleneck |
| 12. Vertical applications | The actual product | Legacy integration; exception tails; escalation design |

Read vertically, that table is also a reading list. Each row is a set of problems a
senior engineer can go deep on, and file 04 maps them onto what is worth learning.

---

Next: **[04 — Skills for a senior software engineer](04-skills-for-a-senior-engineer.md)**
