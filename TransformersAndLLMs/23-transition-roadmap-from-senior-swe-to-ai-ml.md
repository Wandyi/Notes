# A Transition Roadmap: From Senior Software Engineer to AI/ML

This doc is a plan, not an explanation. The other 23 docs in this primer teach how transformers and
large language models work; this one tells you how to turn that knowledge, plus the engineering
experience you already have, into a new job. It describes the different roles that "working in
AI/ML" can mean, which of them suit a senior software engineer, what you already know that
transfers and what you will have to unlearn, how much mathematics each role really needs, and then
lays out a twelve-month plan — week by week in hours, month by month in reading, projects and
checkpoints — that you can follow alongside a full-time job.

Read docs 00 and 01 first so that the vocabulary and the Mosswood examples make sense. Then read
this doc end to end once, choose a target role, and come back to the phase you are in each month.

---

## Start from where you are

This plan assumes a particular reader. Adjust it if you differ.

- You have **8 to 12 years** of professional software engineering, mostly backend or distributed
  systems: services, queues, databases, Kubernetes, on-call.
- You write production code well in at least one language and can read Python, even if you do not
  write it daily.
- You have a **basic idea of neural networks**: you know a network has weights that training
  adjusts, and perhaps you once followed a tutorial that classified handwritten digits.
- You have used an LLM API, and perhaps built a small feature on one.
- You have **8 to 10 hours a week** to spend on this, alongside your job.

"Moving into AI/ML" covers jobs that differ as much as front-end development differs from database
internals. Some of them are a short step from where you stand; one of them, for most people,
requires a doctorate. The first decision in this plan — and the one that shapes everything after
it — is which of those jobs you are aiming at. The next section describes them.

A note on the total effort before you start. At 8 to 10 hours a week for 52 weeks:

```
8 hours × 52 weeks  = 416 hours
10 hours × 52 weeks = 520 hours
```

So the plan is roughly **400 to 500 hours** of focused work. For comparison, a full-time job is
about 1,900 working hours a year, so this is a quarter of a working year spent deliberately. That
is enough to become credible for the roles closest to your background. It is not enough to become a
research scientist, and the plan does not pretend otherwise.

---

## The roles, described plainly

Job titles in this field are inconsistent: the same title means different work at different
companies, so read job descriptions for the *work*, not the title. These five clusters cover almost
all of it.

### AI engineer (LLM application engineer)

**What the work is.** Building products on top of models someone else trained: assistants,
retrieval systems, agents, document processing, classification and extraction pipelines. Mosswood
Assist (doc 01) is an AI engineer's system. You choose models, write and version prompts, build
retrieval (doc 14), wire up tools (doc 15), build evaluation sets and graders (doc 16), defend
against prompt injection (doc 17), and watch latency and cost.

**A typical week.** Two days changing the retrieval pipeline because evaluation showed that
billing questions retrieve the wrong articles; one day reviewing a regression after the provider
updated its model; one day building a dashboard of token cost per feature; one day writing a design
document for adding a new tool.

**What gets you hired.** Shipped LLM features with measured results, an evaluation habit, and
strong general engineering. This is the role with the **most job openings** and the **shortest
path** from senior backend engineering, because most of the work is software engineering with a
new, probabilistic component in the middle.

### ML engineer

**What the work is.** Building and running the pipelines that train, fine-tune, evaluate and deploy
models: data preparation, training jobs, experiment tracking, model registries, batch and online
inference, monitoring for drift. In companies without LLMs this also means classical models —
ranking, fraud scoring, forecasting. In LLM companies it means fine-tuning pipelines (doc 11) and
evaluation infrastructure (doc 16).

**A typical week.** Debugging why a fine-tuning run's loss diverged on day two (doc 09, scenario
T-01); adding a data-quality check that catches duplicate training examples; running an experiment
comparing two learning rates and writing up whether the difference is real.

**What gets you hired.** Evidence that you have trained and evaluated models end to end, understand
overfitting and data leakage, and can run disciplined experiments — plus solid engineering.

### ML platform, MLOps and inference infrastructure engineer

**What the work is.** Building the systems that every model runs on: GPU clusters and their
scheduling, model serving with software such as vLLM [31], autoscaling, cost accounting,
distributed training infrastructure, and the developer tools that let researchers and ML engineers
launch work. Mosswood's eight-GPU serving fleet and its capacity plan (doc 01, doc 12) are this
role's work.

**A typical week.** Load-testing a new serving configuration and finding that time to first token
triples under long prompts (doc 12, scenario S-04); writing a Kubernetes operator that gangs eight
GPUs together for a training job; reducing GPU spend by 20% by packing small models onto shared
GPUs.

**What gets you hired.** Distributed systems and infrastructure experience — which you already have
— plus specific knowledge of GPUs, serving and training mechanics. For a senior backend or
infrastructure engineer, this is often the **fastest credible move**, because the employer is
hiring mainly for skills you already have and teaching the rest.

### Research engineer

**What the work is.** Implementing, scaling and debugging research ideas alongside research
scientists: writing training code for a new architecture, making a 70-billion-parameter training
run efficient across 1,000 GPUs, reproducing a paper's result, building evaluation harnesses.

**A typical week.** Profiling a training step to find why GPU utilisation is 31% instead of 45%;
implementing a new attention variant from a paper and checking it matches the reference numbers;
debugging a numerical instability that appears only in bf16.

**What gets you hired.** Very strong engineering plus genuine depth in deep learning: you can read a
paper, implement it from scratch, and tell when your implementation is subtly wrong. Open-source
contributions to training libraries and reproduced papers carry a lot of weight. Reachable from
senior engineering, but it takes longer than the roles above.

### Applied scientist and research scientist

**What the work is.** Deciding *what* to try: proposing new methods, designing experiments,
interpreting results, publishing. Applied scientists do this in service of a product; research
scientists push the field forward.

**What gets you hired, honestly.** Most postings ask for a PhD or an equivalent record of
publications at major venues. Exceptions exist, especially at smaller companies and for people with
a strong public research record built over years, but **a twelve-month part-time plan will not get
you there**, and this doc does not pretend it will. If this is your goal, the realistic routes are a
research engineer role first, followed by years of contributing to research and publishing, or a
graduate degree.

### The roles side by side

| Role | Closest SWE background | Maths depth needed | Time to credible at 8–10 h/week | Typical interview loop |
|---|---|---|---|---|
| AI engineer | Backend, product, full-stack | Light: vectors, probability, statistics for evals | 4–6 months | Coding, LLM system design, project deep dive, evals discussion |
| ML platform / inference infrastructure | Infrastructure, SRE, distributed systems | Light to moderate: enough to reason about memory and compute | 6–9 months | Coding, distributed system design, GPU and serving deep dive |
| ML engineer | Data engineering, backend | Moderate: linear algebra, calculus, statistics | 9–12 months | Coding, ML fundamentals, ML system design, project deep dive |
| Research engineer | Systems, performance, compilers | Moderate to strong | 12–24 months, with a strong portfolio | Coding, deep-learning implementation, paper discussion, debugging exercise |
| Applied / research scientist | Usually none directly | Strong | Usually a PhD or publication record | Research talk, paper discussion, ML depth, coding |

The "time to credible" column is the time until you could pass a typical interview loop for the
role with a portfolio to show, assuming the background in the second column. It is an estimate from
the shape of the work, not a guarantee.

### Choosing a target

```mermaid
flowchart TD
    S["Senior software engineer\nwith basic neural-network knowledge"] --> Q1{"Do you most enjoy\nbuilding user-facing\nproducts?"}
    Q1 -->|"yes"| AIE["Target: AI engineer\nphases 0 to 3 are the core,\nthen 6"]
    Q1 -->|"no"| Q2{"Do you most enjoy\ninfrastructure, performance\nand reliability?"}
    Q2 -->|"yes"| PLAT["Target: ML platform or\ninference infrastructure\nphases 0 to 2, then 5 deeply"]
    Q2 -->|"no"| Q3{"Do you enjoy data pipelines\nand running experiments?"}
    Q3 -->|"yes"| MLE["Target: ML engineer\nall phases, with extra\nweight on phase 4"]
    Q3 -->|"no"| Q4{"Do you want to implement\nresearch and are willing\nto spend 1 to 2 years?"}
    Q4 -->|"yes"| RE["Target: research engineer\nall phases, plus paper\nreproductions"]
    Q4 -->|"no, I want to\ninvent the methods"| RS["Applied or research scientist\nplan for a graduate degree\nor a research engineer bridge"]
```

If you cannot decide, choose **AI engineer** as the default. It has the most openings, the
shortest path, and it keeps every other door open: the plan's first three phases are the same for
everyone.

---

## What you already have, and what you will need to unlearn

### What transfers directly

Your experience is worth more in this field than most career-change advice suggests. Specifically:

1. **System design.** An LLM product is a distributed system with an unusual component. Designing
   Mosswood Assist — retrieval, tools, a router, a fallback when the API is down — uses exactly the
   skills you use to design any service. Docs 13–17 are mostly system design.
2. **Distributed systems.** Training a large model is a distributed computation across thousands of
   GPUs, with failures, stragglers and checkpointing (doc 09). Serving is load balancing, batching
   and capacity planning (doc 12). If you have debugged a slow Kafka consumer group, you already
   think the right way about a slow GPU in a training job.
3. **Latency and cost thinking.** Doc 01's arithmetic — 13.44 calls per second, 2 GB of cache per
   conversation, 8 GPUs — is capacity planning. Most people entering from research have never done
   it; you have.
4. **Testing discipline.** Evaluation (doc 16) is testing adapted to probabilistic outputs. Engineers
   who already insist on tests take to evaluation sets naturally.
5. **Data pipelines.** Training data preparation, chunking for retrieval, and logging for evaluation
   are pipelines with the same failure modes as any other: duplicates, schema drift, silent drops.
6. **Production operations.** On-call, incident review, gradual rollouts, monitoring. LLM systems
   need all of these, and they are scarce skills among people trained mainly in modelling.
7. **Code quality.** Research code is often written once and discarded. Teams that ship models need
   people who make it maintainable.

### What does not transfer, and how to correct the instinct

Each of these is a habit that serves you well in ordinary software and misleads you here. The
correction is stated next to it.

1. **"One passing test means it works."** In ordinary code, a test that passes once passes always.
   A model that answers one question correctly tells you almost nothing. *Correction:* judge any
   change on a set of examples, and report a rate with an uncertainty. If Mosswood's assistant
   answers 82% of a 200-question set correctly, the uncertainty is about ±5 percentage points (the
   calculation is in the mathematics section below), so a change to 85% may be noise.
2. **"Find the bug and fix the line."** Model behaviour is learned, not written; there is no line.
   *Correction:* ask the three questions from doc 00 — was it training, context or decoding? — and
   change data, prompts or orchestration, then measure.
3. **"Non-determinism is a bug."** In ordinary systems, different output for the same input means
   something is broken. Here it is often by design (doc 08). *Correction:* design code around a
   range of acceptable outputs: parse defensively, validate, retry with limits.
4. **"Plan the design, then build it."** Model work is experimental: you often cannot know whether
   an approach works until you try it on data. *Correction:* run small, cheap experiments first —
   twenty examples, one GPU-hour — before committing to a design. Write down what you expect
   *before* each experiment, so you notice when you are wrong.
5. **"Notebooks are for amateurs."** In this field, interactive notebooks are the normal tool for
   exploring data and results. *Correction:* explore in notebooks, then move anything that must
   be repeated into tested, versioned code. Both habits matter.
6. **"Papers are academic."** Many of the techniques you will use in production — LoRA, paged
   attention, retrieval-augmented generation — were first described in papers, often only months
   before they were adopted [30][31][33]. *Correction:* learn to read papers efficiently (the
   three-pass method later in this doc) and treat them as design documents.
7. **"I can skip the maths and use the library."** You can for a while. But when a fine-tune
   overfits or a loss becomes NaN, the library will not tell you why. *Correction:* learn the small
   amount of mathematics in the next section well, rather than a large amount badly.

---

## The mathematics you actually need

Many people delay their transition for a year to "learn the maths first". Do not. Learn the maths
**in parallel with building**, and only the parts each role needs. Here is the minimal syllabus,
with where each idea appears in this primer.

### Linear algebra: the language of every model

- **Vectors and the dot product.** Every token is a vector (doc 04); attention is dot products
  between vectors (doc 05). You should be able to compute a dot product of two 4-number vectors by
  hand and explain why a large dot product means "similar direction".
- **Matrix multiplication and shapes.** A layer is a matrix multiplication (doc 02). The most common
  bug in model code is a shape mismatch, so you should be able to say that a (3,600 × 4,096) matrix
  times a (4,096 × 4,096) matrix gives a (3,600 × 4,096) result without thinking.
- **Rank.** A matrix's rank is, informally, how many independent directions it really uses. LoRA
  (doc 11) works because the *change* fine-tuning makes to a weight matrix can be approximated by a
  low-rank matrix — which is why Mosswood trains 16,777,216 parameters instead of 6.7 billion.

**Resources:** 3Blue1Brown's "Essence of Linear Algebra" videos for intuition [5]; chapters 2–4 of
*Mathematics for Machine Learning* [6] for the precise version; Gilbert Strang's MIT 18.06 lectures
if you want a full course [7].

### Calculus: how training works

- **Derivatives.** A derivative says how much an output changes when you nudge an input. Training
  is nudging every weight in the direction that reduces the loss (doc 02).
- **The chain rule.** Backpropagation is the chain rule applied through every layer (doc 02). If you
  can differentiate `f(g(x))`, and you have rebuilt Karpathy's micrograd [32], you understand
  backpropagation well enough for every role in this doc.
- **Gradients.** A gradient is the list of derivatives with respect to every weight — 6.7 billion of
  them for Moss-7B.

**Resources:** 3Blue1Brown's "Essence of Calculus" [5]; chapter 5 of *Mathematics for Machine
Learning* [6].

### Probability and statistics: the part engineers most often skip

This is the area that most separates good AI engineers from average ones, because it governs
evaluation.

- **Probability distributions.** A model's output is a probability distribution over the next
  token (doc 00). Sampling with temperature (doc 08) reshapes that distribution.
- **Expectation and variance.** The average value and the spread around it.
- **Log-likelihood and cross-entropy.** The training loss is the average negative log-probability
  the model assigned to the correct next token (doc 02, doc 09). If the model gives the right token
  probability 0.25, the loss for that token is −ln(0.25) ≈ 1.39.
- **Confidence intervals for evaluation.** This is the one calculation you will use every week as
  an AI engineer. If a system gets a fraction `p` of `n` questions right, the standard error of
  that fraction is approximately √(p × (1 − p) ÷ n), and a 95% interval is about 1.96 standard
  errors either side. For 82% on 200 questions:

  ```
  p × (1 − p) = 0.82 × 0.18 = 0.1476
  0.1476 ÷ 200 = 0.000738
  √0.000738 ≈ 0.0272
  1.96 × 0.0272 ≈ 0.053  →  82% ± 5.3 points, roughly 76.7% to 87.3%
  ```

  On Mosswood's 600-question set (doc 01):

  ```
  0.1476 ÷ 600 = 0.000246
  √0.000246 ≈ 0.0157
  1.96 × 0.0157 ≈ 0.031  →  82% ± 3.1 points
  ```

  Tripling the set size narrows the interval only by a factor of √3 ≈ 1.73. That single fact
  explains why evaluation sets have hundreds of examples, not tens, and why a 2-point improvement
  needs either a large set or a paired comparison on the same questions (doc 16).

**Resources:** Khan Academy's statistics and probability course for the basics [8]; chapter 6 of
*Mathematics for Machine Learning* [6].

### Optimisation basics

- **Gradient descent and learning rate.** Take a step against the gradient; the learning rate sets
  the step size (doc 02).
- **Adam and AdamW.** The optimisers almost everyone uses; why they keep two running averages per
  weight, and why that costs 8 extra bytes per parameter (doc 01, doc 11).
- **Overfitting and regularisation.** Why a model that memorises its training data does worse on new
  data (doc 02, doc 11, scenario F-03).

### How much of this each role needs

| Topic | AI engineer | ML platform | ML engineer | Research engineer |
|---|---|---|---|---|
| Vectors, dot products, shapes | Solid | Solid | Solid | Fluent |
| Rank, matrix decompositions | Conceptual | Conceptual | Working | Fluent |
| Derivatives, chain rule | Conceptual | Conceptual | Working | Fluent |
| Probability, cross-entropy | Working | Conceptual | Working | Fluent |
| Confidence intervals, experiment design | Fluent | Working | Fluent | Fluent |
| Optimisers, learning-rate schedules | Conceptual | Working | Fluent | Fluent |

"Conceptual" means you can explain the idea in words. "Working" means you can use it to diagnose a
problem. "Fluent" means you can derive it and spot errors in other people's derivations.

---

## The skills map

This is the whole territory the plan covers, grouped into the five areas you will build. The arrows
show what depends on what.

```mermaid
flowchart LR
    subgraph M["Mathematics"]
        LA["Linear algebra\nvectors, shapes, rank"]
        CA["Calculus\nchain rule"]
        PS["Probability and statistics\ncross-entropy, intervals"]
    end
    subgraph F["Foundations"]
        NN["Neural networks\nloss, backpropagation"]
        PT["PyTorch\ntensors, autograd"]
        TF["Transformers\nattention, blocks"]
    end
    subgraph APP["LLM applications"]
        PR["Prompting and context"]
        RAG["Retrieval"]
        AG["Tools and agents"]
        EV["Evaluation"]
        SEC["Security"]
    end
    subgraph TR["Training"]
        PRE["Pretraining concepts"]
        FT["Fine-tuning and LoRA"]
        EXP["Experiment design"]
    end
    subgraph INF["Inference and production"]
        SRV["Serving and batching"]
        QNT["Quantisation"]
        CAP["Capacity and cost"]
    end
    LA --> NN
    CA --> NN
    NN --> PT
    PT --> TF
    TF --> PR
    PR --> RAG
    PR --> AG
    RAG --> EV
    AG --> EV
    EV --> SEC
    PS --> EV
    TF --> PRE
    PRE --> FT
    PS --> EXP
    EXP --> FT
    TF --> SRV
    SRV --> QNT
    SRV --> CAP
```

---

## The twelve-month plan

The plan has seven phases. Phases 0 to 3 are the same for every target role; phases 4 to 6 shift
weight depending on the role you chose. Each phase below gives its goals, a weekly schedule, its
resources, one project with a definition of done, a checkpoint that tells you when you are ready to
move on, and the traps people commonly fall into.

```mermaid
gantt
    title Twelve-month transition plan at 8 to 10 hours per week
    dateFormat YYYY-MM-DD
    axisFormat %b %Y
    section Phase 0 Orientation
    Tools and primer docs 00 and 01      :p0, 2027-01-04, 2w
    section Phase 1 Foundations
    ML course and maths refresh          :p1, after p0, 8w
    micrograd rebuilt from memory        :milestone, m1, after p1, 0d
    section Phase 2 Transformers
    Zero to Hero and primer docs 05 to 08 :p2, after p1, 9w
    Tiny GPT trained and explained       :milestone, m2, after p2, 0d
    section Phase 3 LLM applications
    RAG assistant and evaluation set     :p3, after p2, 9w
    Portfolio project 1 published        :milestone, m3, after p3, 0d
    section Phase 4 Training
    LoRA fine-tune with honest evaluation :p4, after p3, 8w
    Portfolio project 2 published        :milestone, m4, after p4, 0d
    section Phase 5 Inference
    Serving benchmark and capacity plan  :p5, after p4, 8w
    Portfolio project 3 published        :milestone, m5, after p5, 0d
    section Phase 6 Specialise and apply
    Specialisation, interviews, applications :p6, after p5, 8w
    Ready to interview                   :milestone, m6, after p6, 0d
```

The phases add up to 2 + 8 + 9 + 9 + 8 + 8 + 8 = 52 weeks.

**If you can study full time** — between jobs, or on a sabbatical — at about 40 hours a week, you
have roughly 40 × 26 = 1,040 hours in six months, which is about twice the part-time plan's 400 to
500 hours. Compress each phase to 3 or 4 weeks, and spend the extra time on a deeper version of
each project rather than on more courses. Do not compress phase 0 or skip any project: the projects
are what employers look at.

### Phase 0 — Orientation (weeks 1–2)

**Goals.** Set up a working environment, read the primer's foundations, and choose a target role.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Reading | 4 | [00-what-a-language-model-is-and-why-transformers-won.md](00-what-a-language-model-is-and-why-transformers-won.md), [01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md), and this doc |
| Setup | 3 | Python environment, PyTorch, Jupyter, a GitHub repository for your learning log, an account with one GPU rental provider and one model API provider |
| Planning | 2 | Choose a target role with the flowchart above; write down in one paragraph why |

**Project.** Start a public **learning log**: a repository with a dated entry each week listing
what you studied, what you built, and one thing that surprised you. Definition of done: two
entries, and the repository exists.

**Checkpoint.** You are ready to move on when you can explain, without notes, the seven steps from
text to answer in doc 00, and redo doc 01's calculation of Moss-7B's weight memory (13.48 GB) and
KV cache per token (0.5 MiB).

**Traps.** Spending two weeks comparing courses instead of starting one. Pick the resources named in
phase 1 and begin.

### Phase 1 — Machine learning foundations and a maths refresh (months 1–2, weeks 3–10)

**Goals.** Understand how a neural network learns, at the level of being able to build one from
nothing; refresh the linear algebra and calculus that underlie it; become comfortable with PyTorch.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Course | 4 | Either Andrew Ng's Machine Learning Specialization [3] (more structured, more maths) or fast.ai's Practical Deep Learning for Coders [2] (code first, faster to results). Choose one, not both |
| Build | 3 | Karpathy's micrograd and makemore lectures from "Neural Networks: Zero to Hero" [1][32]: watch, then rebuild the code yourself without looking |
| Maths | 1.5 | 3Blue1Brown linear algebra and calculus series [5], then the matching chapters of *Mathematics for Machine Learning* [6] |
| Primer | 0.5 (more in weeks with lighter course load) | [02-neural-networks-refresher-for-engineers.md](02-neural-networks-refresher-for-engineers.md), [03-tokens-and-tokenization.md](03-tokens-and-tokenization.md), [04-embeddings-and-the-geometry-of-meaning.md](04-embeddings-and-the-geometry-of-meaning.md) |

Suggested order: weeks 3–4 doc 02 alongside the first micrograd lecture; weeks 5–7 the course's
neural-network units; weeks 8–10 makemore, doc 03 and doc 04.

**Project — micrograd from memory.** Rebuild a tiny automatic-differentiation engine and a
small neural network that learns a simple function, without copying. Definition of done: your
engine's gradients agree with PyTorch's on the same small network to at least 4 decimal places,
and a short write-up explains backpropagation using one of your own examples.

**Checkpoint.** You are ready to move on when you can:

- explain, with a two-layer example, how the chain rule produces each weight's gradient;
- state what overfitting is and show it on a training-versus-validation loss plot you produced;
- write a PyTorch training loop (model, loss, optimiser, `backward`, `step`) from memory;
- compute the cross-entropy loss for one example by hand.

**Traps.**

- **Doing both courses.** They overlap heavily. Finish one.
- **Watching without rebuilding.** Watching a lecture feels like learning but leaves little behind.
  The rebuild-without-looking step is where the learning happens.
- **Stopping to master all of linear algebra.** You need the topics listed in the mathematics
  section, not a full undergraduate course.

### Phase 2 — Deep learning and transformers (months 3–4, weeks 11–19)

**Goals.** Understand the transformer completely: tokenization, embeddings, attention, the block,
decoding. Build a small GPT yourself and be able to explain every line.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Build | 4 | The rest of "Zero to Hero" through "Let's build GPT: from scratch, in code, spelled out" and the tokenizer lecture [1] |
| Primer | 2.5 | [05-attention-from-scratch.md](05-attention-from-scratch.md), [06-multi-head-attention-and-the-transformer-block.md](06-multi-head-attention-and-the-transformer-block.md), [07-the-three-transformer-families.md](07-the-three-transformer-families.md), [08-generating-text-decoding-and-sampling.md](08-generating-text-decoding-and-sampling.md), then [19-build-a-tiny-gpt.md](19-build-a-tiny-gpt.md) |
| Lectures | 1.5 | Selected Stanford CS224N lectures on attention and transformers [9] |
| Paper | 1 | "Attention Is All You Need" [29], read with the three-pass method described near the end of this doc |

**Project — a tiny GPT with ablations.** Train a character-level GPT (doc 19 provides a complete
one) on a text of your choice, then run **ablations**: experiments where you remove or change one
component and measure the effect. For example: remove positional information, use one head instead
of four, halve the number of blocks. Definition of done: a table of validation loss for at least
four variants, each trained with the same budget, and a paragraph per variant explaining the
result using ideas from docs 05 and 06.

**Checkpoint.** You are ready to move on when you can:

- compute scaled dot-product attention for three tokens on paper (doc 05);
- count the parameters of a transformer block from its settings, as doc 01 does for Moss-7B;
- explain why a decoder-only model needs a causal mask and an encoder-only model does not (doc 07);
- explain temperature, top-k and top-p, and predict how each changes output (doc 08).

**Traps.** Treating the tiny GPT as finished once it produces text. The ablation table is what turns
a tutorial into evidence that you understand what each part does.

### Phase 3 — LLM application engineering (months 5–6, weeks 20–28)

**Goals.** Build a real LLM application with retrieval, tools, evaluation and security, and measure
it honestly. For AI-engineer targets, this is the phase that gets you hired.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Primer | 2.5 | [13-prompting-and-context-engineering.md](13-prompting-and-context-engineering.md), [14-retrieval-augmented-generation.md](14-retrieval-augmented-generation.md), [15-tools-agents-and-mcp.md](15-tools-agents-and-mcp.md), [16-evaluation-and-hallucination.md](16-evaluation-and-hallucination.md), [17-safety-security-and-guardrails.md](17-safety-security-and-guardrails.md) |
| Build | 5 | The project below |
| Reading | 1.5 | Hamel Husain's "Your AI Product Needs Evals" [14], Eugene Yan's "Patterns for Building LLM-based Systems & Products" [15], the original RAG paper [33], selected chapters of the Hugging Face LLM Course [11] |

Also read this repository's companion collections:
[the LangChain primer](../LangChain/primer/README.md) for orchestration frameworks,
[GroundedRAG](../AISystemDesign/GroundedRAG/) for a full-scale retrieval design, and
[VectorDB](../VectorDB/) for a minimal working vector search.

**Project — a support assistant with an evaluation set.** Build a small Mosswood-style assistant
over a real public documentation set (an open-source project's docs work well). It should retrieve
relevant passages, call at least one tool, and cite its sources. Definition of done:

- an evaluation set of **at least 200 questions** with reference answers, including questions the
  documentation cannot answer (where the right response is "I don't know");
- a grader (code checks where possible, an LLM judge with a hand-checked sample where not);
- a results table with accuracy and a 95% confidence interval, calculated as in the mathematics
  section;
- at least two measured improvements (for example, adding keyword search to vector search, or
  reranking), each reported with before and after numbers on the same questions;
- a cost and latency table in the style of doc 01: tokens per call, cost per thousand calls,
  median and 95th-percentile latency;
- a short section on prompt-injection tests you ran and what happened (doc 17).

**Checkpoint.** You are ready to move on when you can:

- given an LLM feature idea, choose between prompting, retrieval, fine-tuning and an agent, and
  justify the choice with cost and risk (docs 11, 13, 14, 15);
- explain why a confident wrong answer happens and three ways to reduce it (doc 16);
- show, with your own numbers, whether an improvement you made is larger than the uncertainty.

**Traps.**

- **Demo-driven development.** Testing on ten questions you wrote yourself. Build the evaluation set
  first, and include hard and unanswerable questions.
- **Framework first.** Adopting a large orchestration framework before you understand the loop it
  wraps. Write the first version with direct API calls; the LangChain primer explains when a
  framework starts to pay for itself.

### Phase 4 — Training and fine-tuning (months 7–8, weeks 29–36)

**Goals.** Understand how models are trained and post-trained, and fine-tune one yourself with an
honest evaluation. ML-engineer and research-engineer targets should spend extra hours here.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Primer | 2.5 | [09-pretraining-data-objective-and-compute.md](09-pretraining-data-objective-and-compute.md), [10-from-base-model-to-assistant.md](10-from-base-model-to-assistant.md), [11-fine-tuning-and-lora-in-practice.md](11-fine-tuning-and-lora-in-practice.md) |
| Build | 5 | The project below, using the Hugging Face PEFT library [34] or equivalent |
| Paper | 1.5 | The LoRA paper [30]; optionally the Chinchilla paper [35] for doc 09's scaling discussion |

**Project — a LoRA fine-tune with a forgetting check.** Fine-tune an open model of 1 to 8 billion
parameters with LoRA on a narrow, real task — for example, extracting structured fields from
invoices, or answering in a specific support style. Definition of done:

- a task-specific evaluation set of at least 200 held-out examples, created *before* training and
  never used for training;
- three results on that set: the base model with a good prompt, the base model with few-shot
  examples, and the fine-tuned model — because a fine-tune that does not beat a good prompt is not
  worth deploying (doc 11);
- a **forgetting check**: a small general-skills set (for example, 100 general questions) run before
  and after, showing what the fine-tune cost (doc 11, scenario F-02);
- training and validation loss curves, with a sentence on whether the model overfit (scenario F-03);
- the compute used and its cost.

A budget for scale: doc 01 shows Mosswood's 59.4-million-token fine-tune of a 6.7-billion-parameter
model needs about 1.7 H100-hours of compute. A portfolio fine-tune on a few million tokens with a
smaller model needs far less. At an illustrative $2.50 per GPU-hour, **20 GPU-hours of
experimenting** — several runs, including failed ones — costs:

```
20 × $2.50 = $50
```

**Checkpoint.** You are ready to move on when you can:

- derive the 6 × parameters × tokens compute rule and use it to estimate a training run (doc 09);
- explain the 16-bytes-per-parameter memory cost of full fine-tuning and why LoRA avoids it (doc 01,
  doc 11);
- explain what supervised fine-tuning, RLHF and DPO each change about a model (doc 10);
- show your fine-tune's improvement and its cost in general skills, with numbers.

**Traps.** Fine-tuning to add facts. Fine-tuning mostly teaches format and style, not reliable
knowledge (doc 11, scenario F-01). If your task needs facts, phase 3's retrieval is usually the
answer.

### Phase 5 — Inference and production (months 9–10, weeks 37–44)

**Goals.** Serve a model yourself, measure it, and plan capacity. ML-platform targets should treat
this as their main phase and spend extra hours here.

**Weekly schedule (about 9 hours).**

| Block | Hours | What |
|---|---|---|
| Primer | 2 | [12-inference-and-serving.md](12-inference-and-serving.md), revisit doc 01's serving section |
| Build | 5.5 | The project below, using vLLM [31] |
| Reading | 1.5 | The vLLM paper [31]; the inference and deployment chapters of *AI Engineering* [20]; Full Stack Deep Learning's deployment material [12] |

**Project — a serving benchmark and capacity plan.** Serve an open 7- or 8-billion-parameter model
with vLLM on one rented GPU and measure it. Definition of done:

- measured **time to first token** and **tokens per second per request** at concurrency 1, 8, 32 and
  64, with prompts of 500 and 3,500 tokens (doc 12 defines these metrics);
- a comparison of your single-request speed with the memory-bandwidth limit computed as in doc 01
  (for a 7B model in bf16 on an H100, about 249 tokens per second), and an explanation of the gap;
- the same measurements with a quantised version of the model, plus the quality change on a small
  evaluation set (doc 12, scenario S-03);
- a capacity plan in the style of doc 01: for a stated traffic level, how many GPUs, at what cost
  per month, compared with an API at stated prices.

Budget: about 10 hours on a rented H100 at an illustrative $2.50 per hour is **$25**; benchmarks
are short, but leave time for setup.

**Checkpoint.** You are ready to move on when you can:

- explain prefill versus decode and why decode is limited by memory bandwidth (doc 12);
- calculate KV-cache size per token for any model from its settings, and how many conversations
  fit on a GPU (doc 01);
- explain continuous batching, paged attention and grouped-query attention, and what each buys;
- defend a GPU count for a given traffic level with arithmetic.

**Traps.** Reporting only peak throughput. Users feel latency, and throughput at concurrency 64
usually comes with a time to first token that is unacceptable for chat. Report both.

### Phase 6 — Specialise, finish the portfolio, and apply (months 11–12, weeks 45–52)

**Goals.** Go deeper in your target role, polish two or three portfolio projects into public
write-ups, contribute to open source, and start interviewing.

**Weekly schedule (about 10 hours).**

| Block | Hours | What |
|---|---|---|
| Specialisation | 3 | AI engineer: agents and security depth. ML platform: distributed training infrastructure, GPU scheduling. ML engineer: experiment tracking and data pipelines. Research engineer: a paper reproduction (see the projects section), and Stanford CS336 [10] |
| Primer | 1 | [18-the-frontier.md](18-the-frontier.md), [20-case-studies.md](20-case-studies.md), [21-interview-questions-and-self-check.md](21-interview-questions-and-self-check.md), [22-glossary-numbers-and-checklists.md](22-glossary-numbers-and-checklists.md) |
| Write-ups | 2 | Turn projects into public write-ups (format below) |
| Open source | 2 | One meaningful contribution to a library you used: a bug fix, a test, a documentation fix with a reproduction |
| Interviews | 2 | Practice questions from doc 21, mock system-design interviews, applications |

**Project — your portfolio, published.** Definition of done: two or three write-ups from the
projects list below, each public, each with measured numbers; one merged open-source contribution;
a CV that leads with these.

**Checkpoint.** You are ready to apply when you can answer most of doc 21's questions for your
target role without notes, and talk for twenty minutes about any one of your projects, including
what did not work.

**Traps.** Waiting until you feel ready. Start applying in week 47 or so; interview feedback tells
you more about your gaps than any further course will.

---

## Portfolio projects that hiring managers take seriously

A portfolio project is persuasive when it shows **judgement backed by measurement**: you chose an
approach for a reason, measured the result, and reported what did not work. A polished demo with no
numbers shows only that you can follow a tutorial. Here are five projects, each tied to a phase.

### 1. A support assistant with retrieval and an evaluation set (phase 3)

**Scope.** Retrieval over a real documentation set, at least one tool, citations, a 200-question
evaluation set including unanswerable questions, a grader, two measured improvements, a cost and
latency table, and injection tests.

**What it demonstrates.** That you can build an LLM product and know whether it works — the core of
the AI-engineer role.

**Write-up headline example.** "Hybrid retrieval raised answer accuracy from 71% to 80% (±5.5
points, 200 questions); the cost is 3,100 tokens and $0.014 per answer." The numbers come from your
own measurements; the headline should always contain them.

### 2. A LoRA fine-tune with a before-and-after evaluation and a forgetting check (phase 4)

**Scope.** As in phase 4: prompt-only, few-shot and fine-tuned comparisons on held-out data, a
general-skills check, loss curves, cost.

**What it demonstrates.** That you can train, recognise overfitting, and report honestly when a
fine-tune is or is not worth it — the core of the ML-engineer role.

### 3. A self-hosted 7B serving benchmark with a capacity plan (phase 5)

**Scope.** As in phase 5: latency and throughput across concurrency and prompt length, quantised
versus full precision, comparison with the theoretical limit, capacity plan and cost comparison.

**What it demonstrates.** That you understand what limits inference and can size a fleet — the core
of the ML-platform role.

### 4. A tiny GPT from scratch with ablations (phase 2)

**Scope.** As in phase 2: a from-scratch implementation, four or more ablations with equal
training budgets, explanations.

**What it demonstrates.** That you understand the transformer itself, not only the APIs around it.
Valuable for every role; essential for research-engineer targets.

### 5. A reproduction of one figure from a paper (phase 6, research-engineer targets)

**Scope.** Choose a paper whose key result can be reproduced at small scale on modest hardware — for
example, the effect of LoRA rank on task accuracy from the LoRA paper [30], or a small-scale version
of a scaling-law plot (doc 09). Reproduce one figure, explain any differences, and publish the
code.

**What it demonstrates.** That you can read a paper, implement it correctly, and reason about
discrepancies — the single most relevant skill for a research engineer.

### How to write a project up

Use the same structure every time, because it mirrors how teams in this field review work:

1. **The problem**, in two sentences, with who would care.
2. **The approach** and the alternatives you rejected, with reasons.
3. **The evaluation**: what you measured, on what data, and how the data was kept separate from
   anything you tuned on.
4. **The results**: a table with uncertainties.
5. **What did not work**, and what you learned from it. Reviewers often read this section first.
6. **Cost and latency**, in the doc 01 style.
7. **What you would do next** with more time.

---

## Moving internally or externally

### Moving inside your current company

An internal move is usually the shortest route, because your employer already trusts your
engineering. Concretely:

1. **Find the AI work that is already happening.** Most companies now have at least one team
   building LLM features. Ask to join their design reviews.
2. **Volunteer for the work nobody wants, which is exactly the work you are good at.** Evaluation
   harnesses, logging and tracing of model calls, cost dashboards, serving infrastructure, load
   tests. These are high-value, often neglected, and close to your current skills.
3. **Propose a small, measurable pilot in your own area.** For example: "an assistant that answers
   on-call questions from our runbooks, evaluated on 150 past incident questions, with a target of
   70% correct and a measured cost per answer". Keep it small, keep it measurable, and report the
   numbers whether they are good or bad.
4. **Partner with the ML team.** Offer to take on their infrastructure pain in exchange for
   involvement in their modelling work. Your systems experience is the part of the exchange they
   value most.

### Moving to a new company

- **Aim first at bridge roles** — AI engineer or ML platform engineer — where your senior
  engineering experience counts in full. A move from senior backend engineer to junior research
  engineer throws away most of what you have; a move to senior AI engineer keeps it. You can move
  further later, from inside the field.
- **Lead your CV with the projects and measured outcomes, not the courses.** "Built a retrieval
  assistant over 3,000 documentation pages; raised accuracy from 71% to 80% on a 200-question
  evaluation set; cost $0.014 per answer" says far more than "Completed the Deep Learning
  Specialization".
- **Re-describe your existing experience in this field's terms, accurately.** "Designed a batch
  pipeline processing 2 TB per day" becomes relevant to training-data preparation; "ran capacity
  planning for a 60,000-request-per-second API" becomes relevant to inference. Do not overclaim:
  interviewers in this field probe quickly.

---

## Interview preparation

### What the loops look like

Interview loops vary by company, but these components appear repeatedly. Doc 21 has questions with
model answers for each part of the primer.

| Component | AI engineer | ML platform | ML engineer | Research engineer |
|---|---|---|---|---|
| Coding (general algorithms and data structures) | Yes | Yes | Yes | Yes |
| ML fundamentals (loss, overfitting, evaluation, transformers) | Light | Light | Deep | Deep |
| ML or LLM system design | LLM product design: retrieval, agents, evals | Serving or training infrastructure design | ML pipeline design | Sometimes |
| Practical ML coding (implement attention, a training loop) | Sometimes | Rarely | Often | Almost always |
| Project deep dive | Yes | Yes | Yes | Yes |
| Paper discussion | Rarely | Rarely | Sometimes | Often |
| Debugging exercise (a broken training run or model code) | Rarely | Sometimes | Sometimes | Often |

### How to prepare each component

- **Coding.** Your existing preparation applies; keep it warm with a few problems a week from
  phase 5 onward.
- **ML fundamentals.** Doc 21, plus *Designing Machine Learning Systems* [19] for the broader
  machine-learning view, and *Hands-On Machine Learning* [24] if your target role involves classical
  models.
- **System design.** For LLM products, *AI Engineering* [20] and this primer's docs 12–17. For
  machine-learning systems in general, *Machine Learning System Design Interview* [21]. Practise
  out loud with numbers: doc 01's style of derivation — calls per second, tokens per call, bytes
  per token — distinguishes strong answers.
- **Practical ML coding.** Be able to write attention, a transformer block and a training loop in
  PyTorch from memory. Doc 19 and *Build a Large Language Model (From Scratch)* [22] are the best
  preparation.
- **Project deep dive.** Prepare to explain every design decision in your portfolio, what you
  measured, and what failed.
- **Paper discussion.** Prepare two papers you know thoroughly, using the three-pass method below.

---

## Resources, chosen and ordered

You do not need all of these. The phases above name exactly which to use when. This section
collects them by type so you can find them again.

**Courses.**

- Andrej Karpathy, "Neural Networks: Zero to Hero" [1] — the single most useful resource for
  understanding the transformer by building it. Phases 1 and 2.
- fast.ai, "Practical Deep Learning for Coders" [2] — code first, top-down. Phase 1 alternative.
- DeepLearning.AI, Machine Learning Specialization and Deep Learning Specialization [3][4] — the
  structured, mathematics-forward route. Phase 1 alternative; the Deep Learning Specialization is
  optional extra depth.
- Stanford CS224N, Natural Language Processing with Deep Learning [9] — lectures for phase 2.
- Stanford CS336, Language Modeling from Scratch [10] — for research-engineer and ML-engineer
  targets in phase 6; demanding.
- Hugging Face LLM Course [11] — practical use of the Hugging Face libraries. Phase 3 and 4.
- Full Stack Deep Learning [12] — production and deployment. Phase 5.
- MIT 6.S191, Introduction to Deep Learning [13] — a compact lecture series if you prefer lectures
  to building in phase 1.

**Books.**

- Chip Huyen, *AI Engineering* (O'Reilly, 2025) [20] — the most direct book for the AI-engineer
  role.
- Chip Huyen, *Designing Machine Learning Systems* (O'Reilly, 2022) [19] — machine-learning systems
  in production, broader than LLMs.
- Sebastian Raschka, *Build a Large Language Model (From Scratch)* (Manning, 2024) [22] — a
  book-length companion to phase 2 and doc 19.
- Jay Alammar and Maarten Grootendorst, *Hands-On Large Language Models* (O'Reilly, 2024) [23] —
  visual and practical, good for phases 2 and 3.
- Aurélien Géron, *Hands-On Machine Learning with Scikit-Learn, Keras, and TensorFlow*, 3rd edition
  (O'Reilly, 2022) [24] — classical machine learning, for ML-engineer targets.
- Ali Aminian and Alex Xu, *Machine Learning System Design Interview* (ByteByteGo, 2023) [21] —
  interview preparation.
- Simon Prince, *Understanding Deep Learning* (MIT Press, 2023) [26] — a clear, modern theory
  textbook, free online.
- Aston Zhang, Zachary Lipton, Mu Li and Alexander Smola, *Dive into Deep Learning* [27] — free,
  with runnable code.
- Christopher Bishop and Hugh Bishop, *Deep Learning: Foundations and Concepts* (Springer, 2024)
  [28] — a rigorous textbook for research-engineer targets.
- Ian Goodfellow, Yoshua Bengio and Aaron Courville, *Deep Learning* (MIT Press, 2016) [25] — the
  classic reference; older, but its foundations chapters remain sound.
- Marc Peter Deisenroth, A. Aldo Faisal and Cheng Soon Ong, *Mathematics for Machine Learning*
  (Cambridge University Press, 2020) [6] — the maths, free online.

**Writing worth following.** Lilian Weng's blog [16] for thorough surveys of topics, Sebastian
Raschka's *Ahead of AI* [17] for regular research summaries, Hamel Husain [14] and Eugene Yan [15]
for practical LLM engineering, and 3Blue1Brown [5] for visual intuition.

---

## After month twelve: how to keep learning

### Read papers with three passes

S. Keshav's short guide "How to Read a Paper" [18] describes a method that suits engineers well,
because it budgets time explicitly:

1. **First pass, about 10 minutes.** Read the title, abstract, introduction, section headings and
   conclusion; glance at the figures. Decide whether the paper is relevant and what kind of paper
   it is.
2. **Second pass, about an hour.** Read the whole paper but skip proofs and detailed derivations.
   Study the figures and tables carefully. Note the references you would need to read next. You
   should be able to summarise the main contribution to a colleague.
3. **Third pass, several hours.** Mentally re-implement the paper: for each step, ask how you would
   have done it, and check the authors' assumptions. For the few papers central to your work,
   follow this with an actual implementation.

Most papers deserve only the first pass. A handful each year deserve the third.

### Reproduce, then write

The habit that compounds fastest is: read a paper or a technique, reproduce its central result at
small scale, and write up what you found. Each cycle adds to your portfolio and deepens your
understanding at the same time.

### Separate lasting ideas from new releases

New models appear every month. Docs 00 and 18 make the point that the underlying ideas — tokens,
attention, the KV cache, retrieval, evaluation — change slowly. When a new model or technique
appears, ask which existing idea it changes and by how much, rather than starting over.

---

## Common mistakes

1. **The endless-tutorial loop.** Finishing course after course without building anything of your
   own. Each phase above ends in a project for this reason; a phase without a finished project is
   not finished.
2. **Skipping evaluation.** Building something that "seems to work" on a handful of examples.
   Evaluation is the skill most often missing in candidates, and the easiest to demonstrate.
3. **Over-investing in mathematics before building.** Spending six months on linear algebra
   textbooks and never training a model. Learn the syllabus in this doc alongside the projects.
4. **Chasing every new model.** Rebuilding your project each time a new model is released. Swap the
   model, rerun your evaluation set, record the result — that is a one-hour task if your evaluation
   is automated.
5. **Ignoring your systems strengths.** Presenting yourself as a beginner in machine learning
   rather than as an experienced engineer adding machine learning. The second is both more accurate
   and more valuable.
6. **Aiming at research-scientist roles without the credentials.** Applying for roles that require
   a publication record leads to repeated rejection and discouragement. Aim at the bridge roles
   first.
7. **Working alone.** Discuss your projects with people already in the field, ask for code review,
   and contribute to open source. Feedback shortens every phase.

---

## The plan on one page

| Month | Primer docs | Main external resource | Project milestone | Checkpoint |
|---|---|---|---|---|
| Weeks 1–2 | 00, 01, 23 | — | Learning log started | Redo doc 01's weight-memory and KV-cache arithmetic |
| 1 | 02 | ML course [2] or [3]; micrograd [1][32] | micrograd rebuilt | Explain backpropagation with your own example |
| 2 | 03, 04 | makemore [1][32]; maths [5][6] | Gradients match PyTorch | Write a training loop from memory; compute cross-entropy by hand |
| 3 | 05, 06 | "Let's build GPT" [1]; CS224N [9] | Tiny GPT trains | Compute attention for three tokens on paper |
| 4 | 07, 08, 19 | "Attention Is All You Need" [29] | Ablation table complete | Count a block's parameters; explain decoding settings |
| 5 | 13, 14, 15 | Hugging Face LLM Course [11]; RAG paper [33] | Assistant answers with citations | Choose between prompting, retrieval, fine-tuning and agents |
| 6 | 16, 17 | Husain [14]; Yan [15] | 200-question evaluation, two measured improvements, published | Show an improvement larger than its uncertainty |
| 7 | 09, 10 | LoRA paper [30] | Baseline prompt and few-shot results | Derive the 6ND compute rule |
| 8 | 11 | PEFT [34] | Fine-tune, forgetting check, published | Explain 16 bytes per parameter and LoRA's saving |
| 9 | 12 | vLLM [31] | Latency and throughput measured | Explain prefill versus decode |
| 10 | 12, revisit 01 | *AI Engineering* [20] | Quantisation comparison and capacity plan, published | Defend a GPU count with arithmetic |
| 11 | 18, 20 | Role-specific: CS336 [10] or infrastructure reading | Specialisation project or paper reproduction | Talk 20 minutes on one project |
| 12 | 21, 22 | Interview books [19][21][22] | Open-source contribution merged; applications sent | Answer most of doc 21 for your role |

---

## What to take away

1. **"AI/ML" is several different jobs.** AI engineer and ML platform engineer are the shortest
   steps from senior software engineering; research scientist usually requires a doctorate or a
   publication record. Choose a target before you choose resources.
2. **Your engineering experience is an asset, not a liability.** System design, distributed
   systems, capacity planning, testing and operations all transfer; present yourself as an
   experienced engineer adding machine learning.
3. **Correct the instincts that do not transfer.** One passing example proves nothing; behaviour
   is learned, not written; non-determinism can be by design; experiments come before designs.
4. **Learn the small amount of mathematics each role needs, alongside building.** Shapes and dot
   products, the chain rule, cross-entropy, and above all confidence intervals for evaluation.
5. **The plan is about 400 to 500 hours over 52 weeks**, in seven phases, each ending in a project
   with a definition of done and a checkpoint you can test yourself against.
6. **Portfolio projects persuade when they contain measured numbers and honest failures** — an
   evaluation set, before-and-after results with uncertainties, cost and latency tables.
7. **Move through a bridge role**, internally if you can, by volunteering for evaluation and
   infrastructure work and proposing small, measurable pilots.

This is the last doc in the primer. Return to the [README](README.md) to find the doc for whichever
phase you are in.

---

## Sources and further reading

**Good first reads:** [1] for building neural networks and a GPT from scratch, [14] for why
evaluation matters more than any other practice in LLM engineering, and [20] for a book-length view
of the AI-engineer role.

1. Karpathy, A. "Neural Networks: Zero to Hero" (video course), including micrograd, makemore, "Let's
   build GPT: from scratch, in code, spelled out" and "Let's build the GPT Tokenizer."
   https://karpathy.ai/zero-to-hero.html
2. fast.ai. "Practical Deep Learning for Coders." https://course.fast.ai
3. DeepLearning.AI and Stanford Online. "Machine Learning Specialization" (Andrew Ng), on Coursera.
   https://www.deeplearning.ai/courses/
4. DeepLearning.AI. "Deep Learning Specialization" (Andrew Ng), on Coursera.
   https://www.deeplearning.ai/courses/
5. Sanderson, G. (3Blue1Brown). "Essence of Linear Algebra," "Essence of Calculus" and "Neural
   Networks" video series. https://www.3blue1brown.com/topics/linear-algebra ,
   https://www.3blue1brown.com/topics/calculus , https://www.3blue1brown.com/topics/neural-networks
6. Deisenroth, M. P., Faisal, A. A., & Ong, C. S. (2020). *Mathematics for Machine Learning*.
   Cambridge University Press. Free online at https://mml-book.github.io
7. Strang, G. MIT 18.06 "Linear Algebra" (Spring 2010), MIT OpenCourseWare.
   https://ocw.mit.edu/courses/18-06-linear-algebra-spring-2010/
8. Khan Academy. "Statistics and Probability."
   https://www.khanacademy.org/math/statistics-probability
9. Stanford University. CS224N: Natural Language Processing with Deep Learning.
   https://web.stanford.edu/class/cs224n/
10. Stanford University. CS336: Language Modeling from Scratch. https://stanford-cs336.github.io
11. Hugging Face. "LLM Course." https://huggingface.co/learn/llm-course
12. Full Stack Deep Learning. Course materials. https://fullstackdeeplearning.com
13. MIT 6.S191: Introduction to Deep Learning. http://introtodeeplearning.com
14. Husain, H. (2024). "Your AI Product Needs Evals." https://hamel.dev/blog/posts/evals/
15. Yan, E. (2023). "Patterns for Building LLM-based Systems & Products."
    https://eugeneyan.com/writing/llm-patterns/
16. Weng, L. *Lil'Log* (blog). https://lilianweng.github.io
17. Raschka, S. *Ahead of AI* (newsletter). https://magazine.sebastianraschka.com
18. Keshav, S. (2007). "How to Read a Paper." *ACM SIGCOMM Computer Communication Review*, 37(3),
    83–84. https://doi.org/10.1145/1273445.1273458
19. Huyen, C. (2022). *Designing Machine Learning Systems*. O'Reilly Media.
20. Huyen, C. (2025). *AI Engineering: Building Applications with Foundation Models*. O'Reilly
    Media.
21. Aminian, A., & Xu, A. (2023). *Machine Learning System Design Interview*. ByteByteGo.
22. Raschka, S. (2024). *Build a Large Language Model (From Scratch)*. Manning Publications.
    https://www.manning.com/books/build-a-large-language-model-from-scratch
23. Alammar, J., & Grootendorst, M. (2024). *Hands-On Large Language Models*. O'Reilly Media.
24. Géron, A. (2022). *Hands-On Machine Learning with Scikit-Learn, Keras, and TensorFlow* (3rd
    ed.). O'Reilly Media.
25. Goodfellow, I., Bengio, Y., & Courville, A. (2016). *Deep Learning*. MIT Press.
    https://www.deeplearningbook.org
26. Prince, S. J. D. (2023). *Understanding Deep Learning*. MIT Press. Free online at
    https://udlbook.github.io/udlbook/
27. Zhang, A., Lipton, Z. C., Li, M., & Smola, A. J. *Dive into Deep Learning*. Cambridge University
    Press (2023); free online at https://d2l.ai
28. Bishop, C. M., & Bishop, H. (2024). *Deep Learning: Foundations and Concepts*. Springer.
29. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
    https://arxiv.org/abs/1706.03762
30. Hu, E. J., et al. (2021). "LoRA: Low-Rank Adaptation of Large Language Models."
    arXiv:2106.09685. https://arxiv.org/abs/2106.09685
31. Kwon, W., et al. (2023). "Efficient Memory Management for Large Language Model Serving with
    PagedAttention." arXiv:2309.06180. https://arxiv.org/abs/2309.06180 — the paper behind vLLM;
    documentation at https://docs.vllm.ai
32. Karpathy, A. micrograd and makemore repositories. https://github.com/karpathy/micrograd ,
    https://github.com/karpathy/makemore
33. Lewis, P., et al. (2020). "Retrieval-Augmented Generation for Knowledge-Intensive NLP Tasks."
    arXiv:2005.11401. https://arxiv.org/abs/2005.11401
34. Hugging Face. PEFT: Parameter-Efficient Fine-Tuning library.
    https://github.com/huggingface/peft
35. Hoffmann, J., et al. (2022). "Training Compute-Optimal Large Language Models."
    arXiv:2203.15556. https://arxiv.org/abs/2203.15556
