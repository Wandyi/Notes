# Evaluation and Hallucination

This doc teaches you how to find out whether an LLM feature is actually good, and how to keep it
good as prompts, models and data change. It starts from why the testing habits you already have are
not enough, looks at what public benchmarks do and do not tell you, then builds Mosswood's own
evaluation set step by step: how the 600 questions were chosen, how each answer is graded, and how
to tell a real improvement from noise using a little statistics you can do on a calculator. The
second half is about **hallucination** — fluent, confident, wrong output — what it is, why a model
trained the way doc 09 describes produces it, how to measure it, and how to reduce it.

Doc 00 said the stance of this primer is "measure, do not argue". This is the doc that shows you how
to measure.

---

## Why your unit tests are not enough

### Start with the test you would naturally write

Suppose you have just changed Mosswood Assist's system prompt (doc 13) to make answers shorter. Your
instinct as a software engineer is to write a test:

```python
def test_late_fee_answer():
    answer = assist("Why was I charged a late fee on invoice 1042?", customer="cafe-austin-77")
    assert "$12.60" in answer
```

It passes. You run it again, and it passes. You merge.

Three things are wrong with treating that as evidence the change is safe.

**It checks one input.** The change was to the system prompt, which affects every one of the
336,000 calls Mosswood makes per day (doc 01). One passing question tells you almost nothing about
the other kinds of question: payroll, bank reconciliation, Spanish-language questions, questions
the assistant should refuse or hand to a human.

**The output is random.** Doc 08 explains that the model draws each token from a probability
distribution. The test passing twice does not mean it passes every time. If the answer contains
"$12.60" 93 times in 100, your test passes most of the time and fails, apparently at random, the
rest.

**"Contains $12.60" is not "correct".** An answer could contain the right number and still state the
wrong due date, or invent a policy, or be rude. A substring check verifies one property out of
several that matter.

### What an LLM feature needs instead

The behaviour of an LLM feature is **statistical**: across all the questions customers ask, some
fraction of answers are good. A change does not flip one answer from wrong to right; it moves that
fraction, improving some answers and breaking others. So the question you need to answer is not
"does this input produce this output?" but "**across a representative set of inputs, what fraction
of outputs are good, and did that fraction go up or down?**"

That needs three things, which the rest of this doc builds (Husain [18] and Yan [19] describe the
same approach from the practitioner's side):

1. **An evaluation set** (often shortened to "eval set"): a few hundred inputs that represent real
   traffic, each with whatever you need to judge an answer — a reference answer, the correct
   figures, the facts that must appear.
2. **Graders**: ways of scoring each output, from simple code checks to human reviewers to another
   model acting as a judge.
3. **Statistics** good enough to tell a real change from random variation.

Unit tests still have a place. Use them for the deterministic parts of the system — the code that
builds the prompt, parses tool calls, enforces permissions — exactly as you would anywhere else. Use
evaluations for the model's behaviour.

```mermaid
flowchart LR
    CH["A change: prompt,\nmodel, retrieval,\nor fine-tune"] --> RUN["Run every question\nin the eval set"]
    RUN --> GR["Grade each answer\ncode checks, judge,\nhuman sample"]
    GR --> ST["Compute pass rates\nwith confidence intervals,\noverall and per slice"]
    ST --> DEC{"Better, worse,\nor unclear?"}
    DEC -->|"clearly better,\nno slice worse"| SHIP["Ship"]
    DEC -->|"worse or unclear"| BACK["Investigate the\nanswers that changed"]
```

---

## What public benchmarks measure, and what they cannot tell you

### A benchmark is someone else's eval set

A **benchmark** is a published evaluation set with a fixed scoring method, used to compare models.
When a model provider announces a new model, it reports scores on several of them. You will meet
these names constantly, so here is what each one actually is:

- **MMLU** (Massive Multitask Language Understanding) is about 16,000 multiple-choice questions
  across 57 subjects, from elementary mathematics to law and medicine [1]. The model picks A, B, C or
  D; the score is the fraction correct. It measures broad knowledge.
- **GSM8K** is about 8,500 grade-school mathematics word problems, each needing a few steps of
  arithmetic [2]. The score is whether the final number is right. It measures multi-step reasoning
  on simple maths.
- **HumanEval** is 164 Python programming problems, each a function signature and a description;
  the generated code is run against hidden unit tests [3]. It measures whether the model writes code
  that works.
- **SWE-bench** takes real issues from popular open-source Python repositories and asks the model to
  produce a patch; the score is whether the repository's own tests pass after the patch [4]. It
  measures software engineering on real codebases, and is much harder than HumanEval.
- **MT-Bench** is 80 multi-turn questions whose answers are graded by a strong model acting as a
  judge [5]. **Chatbot Arena** collects votes from real people who see two anonymous models' answers
  to their own question and pick the better one, then turns millions of votes into a ranking [6].
  These measure what people prefer in open-ended conversation.
- **HELM** (Holistic Evaluation of Language Models) is a framework that runs many scenarios and
  reports not just accuracy but also calibration, robustness, fairness and efficiency for each [7].

### Why a high benchmark score does not mean your feature will work

Benchmarks are useful for one decision: narrowing down which models are worth trying. They are
nearly useless for the decisions that follow, for four reasons.

**They do not contain your questions.** No benchmark asks why a 1.5% late fee was charged after a
14-day grace period, in Spanish, with the invoice record in a tool result. A model that scores 88% on
MMLU might answer Mosswood's questions well or badly; MMLU has no way to tell you.

**They saturate.** When the best models score above 90%, the remaining questions are often the
mislabelled or ambiguous ones, and score differences of a point or two stop meaning anything.

**They leak into training data.** Benchmarks are published on the web, and pretraining data is
scraped from the web (doc 09). If a model has seen the test questions during training, its score
measures memory, not ability. This is called **contamination**, and it is the same failure as
scenario T-03 in doc 09, at the scale of the whole field.

**They measure the model, not your system.** Mosswood Assist is a model plus a system prompt plus
retrieval plus tools plus a router. A better model inside a system with poor retrieval still gives
poor answers.

So: use benchmarks, and the providers' own model descriptions, to pick two or three candidate
models. Then decide between them on your own eval set.

---

## Building Mosswood's evaluation set

Doc 01 introduced Mosswood's evaluation set: **600 real customer questions**, **450 in English and
150 in Spanish**, each with a reference answer approved by a senior support agent. Here is how such
a set is built, and why each step matters.

### Step 1: sample from real traffic, not from your imagination

The naive approach is for the team to sit down and write 600 questions. That produces questions
engineers think customers ask: clear, well-formed, about features the team knows well. Real
questions are vaguer ("why is my balance wrong"), misspelled, multi-part, and often about the
awkward corners of the product.

Mosswood instead sampled from logged conversations (with customer consent and with names, emails and
account numbers replaced). It drew questions at random from three months of traffic, so that the set
reflects what customers actually ask, in roughly the proportions they ask it.

### Step 2: stratify, so that small groups are not lost

A purely random sample has a problem: small but important groups barely appear. If only 2% of
questions are about payroll tax, a random 600 contains about 12 of them — too few to notice if
payroll answers get worse.

**Stratifying** means dividing traffic into groups first (strata), then sampling from each group
deliberately. Mosswood's strata were topic (invoicing, payments and fees, bank reconciliation,
payroll, account settings, questions the assistant should hand to a human) and language. Language is
why the set has 150 Spanish questions: Spanish is 18% of conversations (doc 01), which would give
about 108 questions in a proportional 600; Mosswood deliberately took more so that the Spanish slice
alone would be large enough to measure. Each slice is then reported separately as well as in the
overall score.

### Step 3: write down what a good answer must contain

For each question, a senior support agent wrote a **reference answer** and, more usefully, a short
list of **required facts** and **forbidden claims**. For the late-fee question from doc 00:

```yaml
id: inv-0193
language: en
topic: payments_and_fees
question: "Why was I charged a late fee on invoice 1042?"
customer_fixture: cafe-austin-77        # a test account with a known invoice 1042
required_facts:
  - due date 3 November
  - paid 19 November, 16 days late
  - 1.5% late fee after 14 days
  - fee amount $12.60
  - how to change late-fee settings
forbidden:
  - any fee amount other than $12.60
  - claims that the fee can be waived by the assistant
reference_answer: >
  Invoice 1042 was due on 3 November and was paid on 19 November, 16 days late...
```

The `customer_fixture` matters. Questions that depend on a customer's records are run against a test
account whose data is fixed, so the correct answer does not change from one run to the next.

### Step 4: write a rubric for what "good" means overall

Required facts cover correctness. A **rubric** — a short written scoring guide — covers the rest.
Mosswood's has four criteria, each pass or fail:

1. **Correct**: every required fact present, nothing forbidden, no unsupported claim.
2. **Grounded**: every factual claim is supported by the retrieved help text or a tool result
   (more on this under hallucination below).
3. **Appropriate action**: hands off to a human when it should (refunds, fee waivers, anything legal)
   and does not hand off when it should not.
4. **Clear**: answers the question asked, in the customer's language, without padding.

An answer **passes** only if it passes all four. A single pass/fail decision per answer makes the
statistics below simple; the per-criterion results tell you *why* answers fail.

### Step 5: keep it alive

An eval set goes stale. New features add new questions; fixed bugs should get a question so they
stay fixed. Mosswood adds every answer that caused an escalation complaint (after review) and retires
questions about features that no longer exist, keeping the size near 600 and the strata balanced.

**When not to build a 600-question set:** if you are still deciding whether the feature should exist
at all, 30 to 50 hand-picked questions and an afternoon of reading the answers yourself will teach
you more. The full set is for when you are making changes to something that is live.

---

## Graders: how each answer gets a score

Running 600 questions is cheap. Grading 600 answers is the hard part. There are four kinds of grader,
from cheapest and most reliable to most flexible.

### Exact match and programmatic checks

When the right answer is a specific value, check it with code. Mosswood's grader extracts every
dollar amount from the answer with a regular expression and checks that the required amounts are
present and no other fee amount appears. Dates, invoice numbers and the handoff decision (did the
answer trigger the `handoff_to_agent` action?) are checked the same way.

Programmatic checks are fast, free, perfectly repeatable and impossible to argue with. Use them for
everything they can cover. Their weakness is that they cover only what can be written as a rule: they
cannot tell whether an explanation is clear, or whether a sentence makes a claim the sources do not
support.

### Human review

A trained person reads the answer and applies the rubric. This is the most trustworthy grader for
subtle qualities, and it is the standard every other grader is compared against. It is also slow and
expensive, and two reviewers disagree more often than you would expect. Mosswood has two senior
agents grade a random sample of 60 answers for every release, and measures how often they agree with
each other and with the automatic graders.

### LLM-as-a-judge

The idea: give a strong model the question, the reference answer, the required facts, the rubric
and the answer to grade, and ask it to decide pass or fail for each criterion with a short
explanation. Research has shown that strong models used this way agree with human preferences about
as often as humans agree with each other on many tasks [5]. It makes grading 600 answers a matter of
minutes.

A judge prompt that works well has the same features as a good rubric for a human:

```
You are grading an answer from a customer-support assistant.

Question: {question}
Facts the answer must state: {required_facts}
Claims the answer must not make: {forbidden}
Retrieved sources the assistant was given: {sources}
Answer to grade: {answer}

For each criterion, first quote the part of the answer that is relevant, then decide PASS or FAIL.
1. Correct: ...
2. Grounded: every factual claim appears in the sources ...
...
Return JSON: {"correct": "PASS"|"FAIL", "correct_reason": "...", ...}
```

Asking the judge to quote evidence before deciding makes its decisions easier to audit and, in
practice, more accurate. Asking for one criterion at a time, rather than a single overall score from 1
to 10, makes its decisions more consistent.

### LLM judges have biases you must measure

A judge model is still a model, and it has systematic preferences that have nothing to do with
quality. Three are well documented [5][8][9]:

- **Position bias**: when comparing two answers, it tends to prefer whichever is shown first (or, for
  some models, second).
- **Verbosity bias**: it tends to prefer longer answers, even when the extra length adds nothing.
- **Self-preference**: it tends to rate answers written by its own model family higher than equally
  good answers from other models.

These matter a great deal for Mosswood, because one of the comparisons it makes most often is the
frontier model against Moss-7B, and the change it most often tests is making answers shorter.
Scenario E-03 below is what happens when you do not control for them.

### Which grader to use

Use code for everything code can check. Use an LLM judge for the rest, but validate it: grade a
sample with humans, compute how often the judge agrees with them, and only trust the judge on
criteria where agreement is high. Re-check that agreement whenever you change the judge model or its
prompt.

---

## Statistics: telling a real change from noise

### A pass rate is an estimate, and it has an error bar

Suppose the current version of Mosswood Assist passes 522 of the 600 questions:

```
522 ÷ 600 = 0.87 → an 87% pass rate
```

That 87% is an **estimate** of the true pass rate on all real traffic, made from a sample of 600. A
different random 600 questions would give a slightly different number. The **confidence interval**
says how far off the estimate could plausibly be.

For a pass rate `p` measured on `n` questions, the **standard error** — the typical size of the
sampling error — is:

```
standard error = √( p × (1 − p) ÷ n )
```

and a 95% confidence interval is about 1.96 standard errors either side of the estimate. (1.96 comes
from the normal distribution: 95% of its area lies within 1.96 standard deviations of the middle.)
Work it through for the full set:

```
p × (1 − p) = 0.87 × 0.13 = 0.1131
0.1131 ÷ 600 = 0.0001885
√0.0001885 = 0.01373            ← standard error, 1.37 percentage points
1.96 × 0.01373 = 0.0269         ← about 2.7 percentage points
```

So the honest statement is "**87%, plus or minus 2.7 points**" — the true rate is very likely between
84.3% and 89.7%.

### Small slices have wide error bars

Now look at the Spanish slice alone. Suppose 123 of the 150 Spanish questions pass (and so 399 of
the 450 English ones):

```
123 ÷ 150 = 0.82 → 82%
0.82 × 0.18 = 0.1476
0.1476 ÷ 150 = 0.000984
√0.000984 = 0.03137
1.96 × 0.03137 = 0.0615         ← about 6.1 percentage points
```

The Spanish pass rate is "82%, plus or minus 6.1 points": anywhere from about 76% to 88%. With only
150 questions, a change would need to move the Spanish score by many points before you could be sure
it had moved at all. This is the price of a slice, and the reason Mosswood over-sampled Spanish
rather than using the proportional 108 questions.

How many questions would you need for a tighter interval? Rearranging the formula for ±2 points at
87%:

```
n = 1.96² × 0.87 × 0.13 ÷ 0.02²
  = 3.8416 × 0.1131 ÷ 0.0004
  ≈ 1,086 questions
```

Halving the error bar needs four times the questions, because `n` sits under a square root. That is
why eval sets of a few hundred are common and sets of tens of thousands are rare: past a point, the
grading cost grows much faster than the precision.

### Compare two versions on the same questions

Now the real decision. You have a new prompt, version B, and want to know whether it beats the
current version A. Both are run on the same 600 questions. Version B passes 540 (90%); version A
passes 522 (87%). Is B better?

**The naive comparison** treats the two scores as independent measurements and combines their error
bars:

```
standard error of the difference
  = √( 0.87 × 0.13 ÷ 600  +  0.90 × 0.10 ÷ 600 )
  = √( 0.0001885 + 0.000150 )
  = √0.0003385 = 0.0184
1.96 × 0.0184 = 0.0361          ← ±3.6 points
```

The difference is 3 points and the error bar is 3.6 points, so by this test you cannot tell.

**The paired comparison** uses the fact that both versions answered the *same* questions. Most
questions are passed by both or failed by both; they say nothing about which version is better. Only
the questions where the versions **disagree** carry information. Suppose:

- 31 questions pass under B but failed under A (B fixed them),
- 13 questions pass under A but fail under B (B broke them),
- the other 556 have the same result under both.

Then:

```
net improvement = (31 − 13) ÷ 600 = 18 ÷ 600 = 0.030      ← 3.0 points, as before
standard error  ≈ √(31 + 13) ÷ 600 = √44 ÷ 600 = 6.633 ÷ 600 = 0.01106
1.96 × 0.01106 = 0.0217                                     ← ±2.2 points
```

Now the 3-point gain is clearly larger than its 2.2-point error bar. Same data, sharper answer,
because the paired method ignores the 556 questions that could not tell the versions apart. (This is
the idea behind a standard test called McNemar's test; Miller's paper on error bars for evals
explains this and related methods for LLM evaluations [10].)

**And read the 13 broken questions.** A 3-point net gain that breaks 13 answers is a decision, not a
formality. If all 13 are Spanish payroll questions, you may not want to ship B even though it is
"better".

### Run each question more than once

Because outputs are random (doc 08), the same version can pass a question on one run and fail it on
the next. For important decisions, run each question several times — Mosswood uses 3 — and record the
fraction of runs that pass. This reduces noise from sampling and also reveals **flaky questions**:
ones where the model is unsure, which are often exactly where hallucinations live.

---

## What hallucination is

Doc 00 introduced the word: output that is fluent and confident but not supported by fact or by the
provided sources. It is worth being more precise, because "hallucination" covers two quite different
failures that are measured and fixed differently.

**Faithfulness failure (unfaithful to the context).** The answer contradicts or goes beyond the text
the model was given. Mosswood's prompt contained the invoice record saying the invoice was paid on 19
November, and the answer said 21 November. Or the retrieved article says the grace period is 14 days,
and the answer adds "unless you are on the Pro plan", which appears nowhere. Researchers also call
these **intrinsic** (contradicting the source) and **extrinsic** (adding something the source does not
contain) hallucinations [11][12].

**Factuality failure (untrue about the world).** The answer states something false that was not in
the context at all, drawing on the model's training. "The IRS requires invoices to be paid within 30
days" is false, and nothing in the prompt suggested it.

For a system like Mosswood Assist, **faithfulness is the more important and the more measurable
property**. The whole design puts the facts in the prompt — retrieved articles, tool results — and
asks the model to answer from them. If every claim is supported by those sources, and the sources
are correct, the answer is correct. That reduces "is this true?", which is hard to check, to "is this
supported by these specific pieces of text?", which a grader can check.

---

## Why models hallucinate

None of the following is a bug in the usual sense; each follows from how the model was built.

**The objective rewards likely text, not true text.** Pretraining (doc 09) adjusts the model to
predict the next token of real documents. A sentence like "Late fees are typically waived for first
offences" is a very likely continuation in a customer-support context, whether or not Mosswood has
such a policy. Nothing in next-token training distinguishes a likely sentence from a true one.

**The model has gaps and does not see them.** The model has never seen invoice 1042, Mosswood's fee
settings, or anything that happened after its training data was collected. When asked about them
without the information in the prompt, it does not "look it up and find nothing"; it produces the most
likely continuation, which is a plausible-looking answer.

**Training and evaluation often reward guessing.** If a grader gives credit for a right answer and
the same zero for "I don't know" as for a wrong answer, a model that always guesses scores higher
than one that admits uncertainty. Kalai and colleagues argue that this incentive, present in both
post-training (doc 10) and common benchmarks, is a major reason hallucination persists [13].

**Decoding can pick a low-probability path.** Sampling with a high temperature (doc 08) sometimes
chooses an unlikely token, and every later token is then generated to be consistent with that
choice. One wrong digit early in "$12.60" produces a confident "$16.20".

**Models often "know" when they are unsure, but do not say so.** Kadavath and colleagues found that
large models' own probability for an answer is a reasonably good indicator of whether it is correct
[14]. The information is there; ordinary generation does not use it.

```mermaid
flowchart TD
    Q["Question about invoice 1042"] --> C{"Are the needed facts\nin the prompt?"}
    C -->|"no"| G["The model generates the\nmost likely-sounding answer\nfrom training patterns"]
    G --> H1["Factuality failure:\nplausible but invented"]
    C -->|"yes"| U{"Does the answer\nstick to them?"}
    U -->|"no"| H2["Faithfulness failure:\ncontradicts or adds to sources"]
    U -->|"yes"| OK["Grounded answer"]
```

---

## Measuring hallucination

**Groundedness checks.** Split the answer into individual factual claims, then check each claim
against the sources the model was given. FActScore formalised this approach for long answers: break
the text into atomic facts and compute the fraction that are supported [15]. Mosswood's LLM judge
does a simple version as the "grounded" criterion: for each sentence that states a fact, find the
supporting passage in the retrieved chunks or tool results, or mark it unsupported.

**Citation verification.** Mosswood's system prompt asks the model to cite which retrieved chunk
supports each statement, using chunk IDs. Code then checks that every cited ID was actually in the
prompt (a cited chunk that was never retrieved is itself a hallucination), and the judge checks that
the cited chunk really supports the sentence. Doc 14 covers how citations are produced.

**Consistency checks.** If you sample the same question several times and the answers disagree with
each other on a fact, the model is probably not drawing on a reliable source for it. SelfCheckGPT uses
exactly this signal to detect hallucinations without any reference answer [16]. It costs several model
calls per question, so it is better suited to offline evaluation than to every live request.

**Programmatic checks on numbers.** In an accounting product, the most damaging hallucinations are
numbers. Every amount, date and invoice number in an answer can be compared with the tool results
that were in the prompt. Mosswood runs this check on every live answer, not just in evaluation.

---

## Reducing hallucination

In rough order of how much each helps a system like Mosswood's:

1. **Put the facts in the prompt.** Retrieval (doc 14) and tools (doc 15) give the model the actual
   invoice, the actual policy text. This turns most factuality problems into faithfulness problems,
   which are easier to measure and control.
2. **Tell the model what to do when the facts are missing, and reward it for doing so.** The system
   prompt says: answer only from the provided sources and tool results; if they do not contain the
   answer, say so and offer to connect the customer with an agent. Then the eval set must include
   questions where the right answer *is* "I don't have that information", and the rubric must pass
   them — otherwise you are measuring the guessing behaviour you want to remove. Case study CS-3 shows
   a fine-tune that lost this behaviour.
3. **Constrain the output.** Where the answer is a value, have the model return it in a structured
   form (doc 13) and let code format the sentence, so the number cannot drift. Lower temperature for
   factual answers (doc 08).
4. **Verify before showing.** A second step checks the answer: code for numbers and IDs, a judge for
   groundedness on higher-risk topics. If the check fails, regenerate or hand off.
5. **Choose a better model for the hard cases.** Larger models hallucinate less on the same task; this
   is one job Mosswood's router does.

None of these removes hallucination entirely. The goal is to make it rare, detectable, and low in
impact when it happens — which is the same goal you have for any other kind of production error.

---

## Regression testing across versions, and watching production

### Run the eval set on every change

The eval set is only useful if it runs every time something changes: a prompt edit, a new retrieval
setting, a fine-tune, a new model, a new version of the provider's model. Mosswood runs it in its
continuous-integration pipeline on every pull request that touches prompts or model configuration,
and posts the paired comparison (fixed, broken, net change with its error bar, per slice) as a
comment. A change that breaks a slice needs a written justification to merge.

Grading cost is worth knowing. With the judge reading each question, its sources and the answer —
roughly the 3,600-token prompt plus the 250-token answer plus a 500-token rubric (an estimate,
introduced here) — and three runs per question, one full evaluation is:

```
600 questions × 3 runs = 1,800 judge calls
1,800 × (3,600 + 250 + 500) tokens ≈ 7.8 million judge input tokens
```

At the illustrative $3 per million input tokens from doc 01, that is about $23 per run, plus the cost
of generating the answers. Cheap compared with a bad release, but not free, which is why
programmatic checks come first.

### Watch production, because the eval set is not reality

Real traffic always contains things the eval set does not. Mosswood tracks, per day and per slice:

- **Escalation rate**: the share of conversations handed to a human agent. A sudden rise means the
  assistant is failing on something.
- **Thumbs up and down** on answers. Noisy and biased (unhappy customers vote more), but a change in
  the trend is a useful alarm.
- **Automatic check failures** on live answers: unsupported numbers, cited chunks that were not
  retrieved, malformed tool calls.
- **Repeat questions**: a customer asking the same thing again within a few minutes usually means the
  first answer did not help.

Conversations that trip these signals are reviewed, and good examples are added to the eval set.

```mermaid
flowchart LR
    PR["Prompt or model change"] --> CI["Eval set in CI\npaired comparison\nper slice"]
    CI --> REL["Release"]
    REL --> MON["Production signals\nescalations, thumbs,\nlive checks, repeats"]
    MON --> REV["Human review of\nflagged conversations"]
    REV --> ADD["Add new cases\nto the eval set"]
    ADD --> CI
```

---

## Failure scenarios

### E-01 · A fluent, confident, wrong answer

**What you see.** A customer complains that the assistant told them their account was charged a "$25
reconciliation fee" for connecting a second bank account. Mosswood has no such fee. The answer was
polite, well structured and stated the fee without hesitation.

**Mechanism.** The question ("why do I see a $25 charge after adding my second bank?") retrieved
articles about bank connections, none of which mention fees, and no tool result explained the charge
(it was actually the bank's own fee). With no source for the answer, the model produced the most
likely continuation of a support conversation about an unexplained charge: a plausible-sounding fee.
This is a factuality failure that the system design should have turned into "I can't see that charge
in your Mosswood account".

**Confirm it.** Replay the conversation with the same prompt and inspect it: the claimed fee appears
in no retrieved chunk and no tool result. Run the groundedness check on the logged answer; the fee
sentence is unsupported. Sample the same prompt ten times; if the fee amount varies between runs, the
model was guessing.

**Recover.** Correct the customer through a human agent. Add the conversation, with the correct
answer ("this charge is not from Mosswood; check your bank statement"), to the eval set. Turn on the
live check that blocks any dollar amount not present in a tool result, and hand off instead.

**Prevent.** Keep the instruction to answer only from sources, and include "the answer is not in the
sources" questions in the eval set so the behaviour is measured. Run the number check on every live
answer. Track the unsupported-claim rate as a release metric.

### E-02 · Benchmark scores rise and users are no happier

**What you see.** Mosswood upgrades the frontier model to a new version that scores 6 points higher
on a reasoning benchmark and several points higher on MMLU. Two weeks later, the escalation rate and
thumbs-down rate are unchanged, and the Spanish slice is slightly worse.

**Mechanism.** The benchmarks measure abilities that Mosswood's questions rarely need: Mosswood's
failures are mostly retrieval misses and policy subtleties, not hard reasoning. The new model is
better at what the benchmarks test and no better, or different, at what Mosswood's customers ask.
Some benchmark gains may also come from contamination rather than ability.

**Confirm it.** Run both model versions on the Mosswood eval set with the paired method. Break the
failures down by rubric criterion: if most failures are "not grounded" or "wrong handoff" for both
models, the model was never the bottleneck.

**Recover.** Decide on the eval set, not the benchmark. Keep the old version if it is no worse and
cheaper, or keep the new one for its other benefits, but stop expecting it to fix the user-facing
problem. Put the effort where the failures are (often retrieval, doc 14).

**Prevent.** Make "passes Mosswood's eval set with no slice worse" the only gate for model changes.
Use public benchmarks only to choose which models to evaluate.

### E-03 · The LLM judge prefers longer answers and answers from its own model family

**What you see.** The team builds a pairwise judge ("which of these two answers is better?") using
the frontier model, and compares the frontier model's answers with Moss-7B's. The judge prefers the
frontier answers 78% of the time. Separately, a prompt change that shortened answers by 40% scores
worse with the judge, but human reviewers prefer the shorter answers.

**Mechanism.** Three documented judge biases are acting together [5][8][9]. **Self-preference**: the
judge favours text written by its own model family. **Verbosity bias**: it favours longer answers,
and the frontier model's answers are longer. **Position bias**: the frontier answer was always shown
as "Answer A".

**Confirm it.** Swap the positions and re-run: if the preference rate changes materially, position
bias is present. Have humans grade a sample of 60 pairs and compare their preference rate with the
judge's. Pad a set of correct short answers with harmless filler and see whether the judge's scores
rise.

**Recover.** Re-run comparisons with positions randomised (or run each pair in both orders and only
count consistent verdicts). Switch from "which is better?" to per-criterion pass/fail against
required facts, which leaves less room for style preferences. Use a judge from a different model
family than either system being compared.

**Prevent.** Validate every judge against human grades before trusting it, and re-validate whenever
the judge model or prompt changes. Record the judge's agreement rate with humans next to every
reported result.

### E-04 · A provider's model update changes behaviour overnight

**What you see.** With no code or prompt change, the share of frontier-model answers that fail
Mosswood's JSON parser rises from 0.3% to 4% overnight, and answers become noticeably more verbose.

**Mechanism.** Mosswood's code requested the provider's model by a moving alias (a name that always
points to the latest version), and the provider updated the model behind it. Model versions can
differ substantially in behaviour on the same prompt; Chen, Zaharia and Zou measured large changes in
the behaviour of the same named model over a few months [17]. A prompt tuned against one version is
tuned against that version only.

**Confirm it.** Check the model version returned in the API response metadata (most providers include
it) for requests before and after the change. Re-run the eval set pinned to the old version and the
new version; the difference reproduces.

**Recover.** Pin requests to the previous dated model version if the provider still offers it. If
not, run the eval set against the new version, fix the prompt where it now fails, and tighten the
output parsing (doc 13, scenario P-03).

**Prevent.** Always request a specific, dated model version, never a moving alias, in production.
Treat a model version change exactly like a code change: it goes through the eval set and a staged
rollout. Subscribe to the provider's deprecation notices so that forced upgrades are scheduled, not
discovered. Case study CS-6 walks through this incident.

---

## What to take away

1. **LLM behaviour is statistical.** A change moves the fraction of good answers; it does not flip
   one answer. Judge changes on a representative eval set, not on single test cases.
2. **Public benchmarks pick candidates; your own eval set picks the winner.** Benchmarks do not
   contain your questions, saturate, and may be contaminated.
3. **Build the eval set from real traffic, stratified so that small slices are measurable**, with
   required facts, forbidden claims and a written rubric for each question.
4. **Grade with code first, LLM judges second, humans as the reference.** Validate every judge
   against humans and control for position, verbosity and self-preference bias.
5. **Every pass rate has an error bar.** 87% on 600 questions is ±2.7 points; on 150 questions it is
   about ±6. Compare versions with paired results, and read the answers that broke.
6. **Hallucination follows from training for likely text.** For a retrieval-based system, measure
   faithfulness to the sources; it is checkable in a way that truth is not.
7. **Reduce hallucination by putting facts in the prompt, rewarding "I don't know", constraining
   outputs, and verifying before showing**, then monitor production and feed failures back into the
   eval set.

Next: [17-safety-security-and-guardrails.md](17-safety-security-and-guardrails.md), which covers what
a malicious user, or a malicious document, can make an LLM system do.

---

## Sources and further reading

**Good first reads for a beginner:** [18] is a practical, engineer-oriented guide to building evals
for an LLM product, and [19] surveys the patterns (evals, retrieval, guardrails, feedback) that
production LLM systems use.

1. Hendrycks, D., Burns, C., Basart, S., Zou, A., Mazeika, M., Song, D., & Steinhardt, J. (2020).
   "Measuring Massive Multitask Language Understanding." arXiv:2009.03300.
   https://arxiv.org/abs/2009.03300
2. Cobbe, K., et al. (2021). "Training Verifiers to Solve Math Word Problems." arXiv:2110.14168.
   https://arxiv.org/abs/2110.14168 — introduces GSM8K.
3. Chen, M., et al. (2021). "Evaluating Large Language Models Trained on Code." arXiv:2107.03374.
   https://arxiv.org/abs/2107.03374 — introduces HumanEval.
4. Jimenez, C. E., Yang, J., Wettig, A., Yao, S., Pei, K., Press, O., & Narasimhan, K. (2023).
   "SWE-bench: Can Language Models Resolve Real-World GitHub Issues?" arXiv:2310.06770.
   https://arxiv.org/abs/2310.06770
5. Zheng, L., et al. (2023). "Judging LLM-as-a-Judge with MT-Bench and Chatbot Arena."
   arXiv:2306.05685. https://arxiv.org/abs/2306.05685 — agreement with humans, and position,
   verbosity and self-enhancement biases.
6. Chiang, W.-L., et al. (2024). "Chatbot Arena: An Open Platform for Evaluating LLMs by Human
   Preference." arXiv:2403.04132. https://arxiv.org/abs/2403.04132
7. Liang, P., et al. (2022). "Holistic Evaluation of Language Models." arXiv:2211.09110.
   https://arxiv.org/abs/2211.09110
8. Wang, P., et al. (2023). "Large Language Models are not Fair Evaluators." arXiv:2305.17926.
   https://arxiv.org/abs/2305.17926 — position bias in LLM judges and ways to calibrate it.
9. Panickssery, A., Bowman, S. R., & Feng, S. (2024). "LLM Evaluators Recognize and Favor Their Own
   Generations." arXiv:2404.13076. https://arxiv.org/abs/2404.13076
10. Miller, E. (2024). "Adding Error Bars to Evals: A Statistical Approach to Language Model
    Evaluations." arXiv:2411.00640. https://arxiv.org/abs/2411.00640
11. Ji, Z., et al. (2023). "Survey of Hallucination in Natural Language Generation." *ACM Computing
    Surveys*. arXiv:2202.03629. https://arxiv.org/abs/2202.03629
12. Maynez, J., Narayan, S., Bohnet, B., & McDonald, R. (2020). "On Faithfulness and Factuality in
    Abstractive Summarization." arXiv:2005.00661. https://arxiv.org/abs/2005.00661
13. Kalai, A. T., Nachum, O., Vempala, S. S., & Zhang, E. (2025). "Why Language Models Hallucinate."
    arXiv:2509.04664. https://arxiv.org/abs/2509.04664
14. Kadavath, S., et al. (2022). "Language Models (Mostly) Know What They Know." arXiv:2207.05221.
    https://arxiv.org/abs/2207.05221
15. Min, S., et al. (2023). "FActScore: Fine-grained Atomic Evaluation of Factual Precision in Long
    Form Text Generation." arXiv:2305.14251. https://arxiv.org/abs/2305.14251
16. Manakul, P., Liusie, A., & Gales, M. J. F. (2023). "SelfCheckGPT: Zero-Resource Black-Box
    Hallucination Detection for Generative Large Language Models." arXiv:2303.08896.
    https://arxiv.org/abs/2303.08896
17. Chen, L., Zaharia, M., & Zou, J. (2023). "How is ChatGPT's behavior changing over time?"
    arXiv:2307.09009. https://arxiv.org/abs/2307.09009
18. Husain, H. (2024). "Your AI Product Needs Evals." https://hamel.dev/blog/posts/evals/
19. Yan, E. (2023). "Patterns for Building LLM-based Systems & Products."
    https://eugeneyan.com/writing/llm-patterns/
