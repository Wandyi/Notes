# Fine-Tuning and LoRA in Practice

Doc 10 described how model providers turn a base model into a general assistant. This doc is about
the narrower thing a company like Mosswood actually does: taking an instruction-tuned open model —
for Moss-7B, one with the Llama 2 7B architecture [4] — and training it a little further on its own examples, so that it answers in Mosswood's tone, uses
Mosswood's tools correctly and handles routine support questions well enough to take 80% of the
traffic off the expensive frontier model (doc 01). You will learn when fine-tuning is the right tool
and when it is not, how to prepare the training data, why full fine-tuning does not fit on one GPU,
how LoRA fixes that — derived from a 4 × 4 example you can check by hand — and how to evaluate and
serve the result.

The most important section is the first one. Fine-tuning is the most over-used technique in
applied LLM work: teams reach for it to teach facts, which it does badly, when retrieval or a better
prompt would have been cheaper and better.

---

## When to fine-tune, and when to prompt or retrieve instead

You have three ways to change how a model behaves on your task. They differ in cost, speed of
change and what they are good at.

**Prompting** (doc 13) changes the instructions and examples you send with each request. It costs
nothing to try, takes effect immediately, and is reversible in seconds. Its limits: every
instruction costs input tokens on every call, and long prompts are followed less reliably.

**Retrieval** (doc 14) finds relevant documents at request time and puts them in the prompt. It is
the right tool for **facts**: the help centre's 14,000 articles, which change weekly, and the
customer's own invoices, which change every minute. Retrieved facts are fresh, can be cited, and
can be filtered by permission.

**Fine-tuning** changes the model's weights by training on examples. It is the right tool for
**behaviour**: tone, format, how to structure an answer, when to call which tool, how to phrase a
refusal or a hand-off, and doing all of that *consistently* without a long prompt.

Why is fine-tuning bad at facts? Recall from doc 10 that post-training mostly shapes how a model
uses what it already knows. A fact seen a few times in a fine-tuning set is learned weakly and
unreliably, and research found that fine-tuning on facts the model did not already know is slow to
take effect and makes the model more prone to hallucinate in general [11]. Comparisons of the two
approaches for injecting new knowledge found that retrieval consistently did better [12]. And a
fact baked into weights cannot be updated without retraining, cannot be cited, and cannot be hidden
from a user who should not see it.

Mosswood's division of labour follows directly:

| Need | Tool | Why |
|---|---|---|
| Late-fee rules, feature instructions, prices | Retrieval | Facts that change; must be current and citable |
| This customer's invoices and settings | Tools (doc 15) | Live data, per-customer permissions |
| Warm, concise Mosswood tone; answer shape "what happened, why, how to change it" | Fine-tuning | Behaviour, wanted on every answer |
| Calling `get_invoice` before talking about an invoice | Fine-tuning plus prompt | Behaviour; consistent tool-use style |
| Handing refunds to a human with the right wording | Fine-tuning plus prompt | Behaviour; safety-relevant, so also in the prompt |

```mermaid
flowchart TD
    Q["What do you want to change?"] --> F{"Is it knowledge\nthat changes or\nmust be cited?"}
    F -->|"yes"| RAG["Retrieval or tools\ndocs 14 and 15"]
    F -->|"no"| P{"Can a clear prompt\nwith a few examples\ndo it reliably?"}
    P -->|"yes"| PR["Prompting\ndoc 13\nstop here"]
    P -->|"no, or the prompt\nis long and costly"| D{"Do you have hundreds\nto thousands of good\nexamples and an\nevaluation set?"}
    D -->|"no"| GET["Collect examples and\nbuild the evaluation set first"]
    D -->|"yes"| FT["Fine-tune\nusually with LoRA"]
```

**When not to fine-tune at all.** If you call a hosted frontier model and it already does the task
well with a reasonable prompt, stop. If you have fewer than a few hundred good examples, stop —
collect more first. If you have no evaluation set, stop — you will not be able to tell whether the
fine-tune helped (doc 16). If the main problem is wrong facts, fine-tuning is the wrong tool.

Mosswood had a good reason to fine-tune: it wanted a cheap self-hosted 7B model to handle routine
questions in Mosswood's style without the 900-token system prompt growing ever longer, and it had
years of support conversations to learn from.

---

## Preparing the training data

The quality of a fine-tune is decided mostly by the data, not the training settings. The LIMA
result from doc 10 — 1,000 carefully chosen examples rivalling much larger datasets [3] — is a
reminder that a smaller clean dataset beats a large noisy one.

### From raw conversations to training examples

Mosswood started from its archive of human support chats and assistant conversations rated highly
by customers. Here is the pipeline. The figures for the starting archive and the validation split
are **introduced here**; the 18,000 training conversations are doc 01's.

1. **Collect candidates.** About 140,000 past conversations with a satisfaction rating of 4 or 5 out
   of 5 (introduced here).
2. **Filter for quality.** Remove conversations that were escalated, that the customer reopened
   within a week, or that a reviewer marked as containing an error. Remove duplicates and
   near-duplicates — a model trained on 2,000 copies of "how do I reset my password" learns to steer
   every conversation towards passwords.
3. **Balance topics.** Cap any one topic (password resets, bank-feed errors) so that it does not
   dominate, and make sure Spanish conversations are represented in proportion to the 18% of
   traffic they make up (doc 01).
4. **Scrub personal data.** Replace names, emails, phone numbers, bank details and addresses with
   realistic placeholders. This matters twice over: models can reproduce training text word for
   word (doc 09, scenario T-04), and support transcripts are full of other people's data.
5. **Rewrite into the target format.** Convert each conversation into the exact chat template the
   model uses (doc 10), with tool calls and tool results in the format the serving stack will use,
   and the system prompt the model will see in production.
6. **Review a sample by hand.** Senior agents read a random sample of a few hundred examples. If more
   than a few percent have problems, fix the filters and repeat.
7. **Split.** Mosswood ended with 19,000 clean conversations (introduced here), held out **1,000 as
   a validation set** that is never trained on, and kept the remaining **18,000 for training**.

The validation set is used during training to watch for overfitting (scenario F-03). It is separate
from the **600-question evaluation set** (doc 01), which measures the finished model against
reference answers, and separate again from production data. Never let evaluation questions or
their near-duplicates leak into the training set (doc 09, scenario T-03).

### One example, in training form

Each training example is a whole conversation in the chat template, with the loss mask from doc 10
applied so that only the assistant's turns are learned:

```
<|im_start|>system
You are Mosswood Assist. ...<|im_end|>                     ← masked (not learned)
<|im_start|>user
Why was I charged a late fee on invoice 1042?<|im_end|>    ← masked
<|im_start|>assistant
{"tool": "get_invoice", "invoice_id": "1042"}<|im_end|>    ← learned
<|im_start|>tool
{"due": "2026-11-03", "paid": "2026-11-19", ...}<|im_end|> ← masked
<|im_start|>assistant
Invoice 1042 was due on 3 November ...<|im_end|>           ← learned
```

Notice that the model learns the tool call too. That is how fine-tuning teaches consistent tool
use: thousands of examples in which the right tool is called before an invoice is discussed.

### The numbers

From doc 01: 18,000 conversations averaging 1,100 tokens, trained for 3 epochs, is 59.4 million
training tokens, about 2.40 × 10¹⁸ operations, or 1.7 H100-hours. If each training **step** — one
weight update — uses a **batch** of 32 conversations (introduced here):

```
18,000 ÷ 32 = 562.5 → 563 steps per epoch
3 epochs × 562.5 ≈ 1,688 steps in total
```

---

## Full fine-tuning and its memory bill

The obvious approach is **full fine-tuning**: keep training every one of Moss-7B's 6,738,415,616
parameters. Doc 01 showed why this does not fit on one GPU. Here is where each byte goes.

Training with the AdamW optimiser in mixed precision keeps, for every parameter [13]:

| What | Bytes | Why it is needed |
|---|---|---|
| The weight, in bf16 | 2 | Used in the forward and backward passes |
| Its gradient, in bf16 | 2 | How much to change it, computed by backpropagation (doc 02) |
| A master copy in fp32 | 4 | Small updates vanish if added to a 16-bit number; the master copy keeps full precision (doc 09) |
| Adam's first moment, fp32 | 4 | A running average of recent gradients — the optimiser's "momentum" |
| Adam's second moment, fp32 | 4 | A running average of squared gradients, used to scale each update |
| **Total** | **16** | |

```
6,738,415,616 parameters × 16 bytes = 107,814,649,856 bytes ≈ 107.8 GB
```

That already exceeds the H100's 80 GB, and it does not yet include **activations** — the
intermediate results of the forward pass, saved so that the backward pass can compute gradients.
Activation memory grows with batch size and sequence length and can add many gigabytes more. A
technique called **gradient checkpointing** saves only some activations and recomputes the rest
during the backward pass, trading roughly a third more compute for much less memory.

To full fine-tune anyway, you must split the 107.8 GB across GPUs. **ZeRO** sharding [13] gives each
GPU a slice of the weights, gradients and optimiser state; across Mosswood's 8 GPUs:

```
107.8 GB ÷ 8 GPUs ≈ 13.5 GB per GPU, plus activations
```

That works, but it ties up the whole serving server for training, needs distributed-training
software, and produces a full 13.48 GB copy of the model for every fine-tune. For a behavioural
fine-tune touching tone and format, it is far more than necessary.

---

## LoRA: train a small update instead of the whole matrix

### The observation: the change you need is simple

When you fine-tune, each weight matrix W becomes W + ΔW, where ΔW ("delta W") is the change training
makes. For one of Moss-7B's 4,096 × 4,096 attention matrices, ΔW has 16,777,216 entries. Full
fine-tuning learns every one of them independently.

But the change you want is simple — "be more concise, call this tool first, use this tone" — and
research found that fine-tuning updates for large pretrained models have a low **intrinsic
dimension**: they can be described with far fewer numbers than the matrix has entries [6]. **LoRA**
(low-rank adaptation) builds this directly into training [1].

### Rank, with a 4 × 4 example

The **rank** of a matrix is, informally, how many independent patterns it contains. A matrix of
rank 1 can be written as one column of numbers multiplied by one row of numbers. Take a 4 × 1
column B and a 1 × 4 row A:

```
B = [ 1 ]        A = [ 0.5   0   −1   2 ]
    [ 2 ]
    [ 0 ]
    [−1 ]
```

Multiplying them gives a 4 × 4 matrix: each entry is (the row's entry from B) × (the column's entry
from A):

```
B × A = [  0.5   0   −1    2 ]     ← row 1 = 1 × A
        [  1.0   0   −2    4 ]     ← row 2 = 2 × A
        [  0     0    0    0 ]     ← row 3 = 0 × A
        [ −0.5   0    1   −2 ]     ← row 4 = −1 × A
```

That is 16 numbers produced from 4 + 4 = 8. Every row is a multiple of the same pattern, which is
exactly what "rank 1" means. A **rank-r** matrix is a sum of r such patterns: a d × r matrix B times
an r × d matrix A, costing r × (d + d) numbers instead of d × d.

### LoRA in one line

LoRA freezes the original W and learns ΔW in this factored form:

```
W_new = W + (α ÷ r) × B × A
```

- W is the frozen original matrix, 4,096 × 4,096 — never changed.
- B is 4,096 × r and A is r × 4,096 — the only trainable parameters.
- r is the rank, chosen by you; Mosswood uses r = 16.
- α ("alpha") is a scaling constant. The update is multiplied by α ÷ r, so that changing r does not
  change how strongly the adapter acts and the learning rate need not be retuned. With α = 32 and
  r = 16 (introduced here), the scale is 32 ÷ 16 = 2.

At the start of training, B is set to all zeros, so B × A is zero and the model starts out exactly
equal to the original. Training then grows the update from nothing.

```mermaid
flowchart LR
    X["Input vector\n4,096 numbers"] --> W["Frozen W\n4,096 by 4,096\n16,777,216 numbers"]
    X --> A["A\n16 by 4,096\ntrainable"]
    A --> B["B\n4,096 by 16\ntrainable"]
    B --> SC["Scale by\nalpha over r = 2"]
    W --> ADD["Add"]
    SC --> ADD
    ADD --> Y["Output vector\n4,096 numbers"]
```

### Moss-7B's numbers

For one 4,096 × 4,096 matrix at rank 16:

```
full update:  4,096 × 4,096 = 16,777,216 numbers
LoRA update:  16 × (4,096 + 4,096) = 131,072 numbers
ratio:        16,777,216 ÷ 131,072 = 128 times fewer
```

Mosswood applies LoRA to the four attention matrices (queries, keys, values and output) in every
block, as doc 01 derived:

```
131,072 × 4 matrices × 32 blocks = 16,777,216 trainable parameters  (0.25% of the model)
16,777,216 × 16 bytes of training state ≈ 268 MB
```

(The coincidence that 16,777,216 also equals 4,096 × 4,096 is just that: 131,072 × 128 is the same
number either way.)

Memory for training is now the frozen bf16 weights (13.48 GB), the 268 MB of adapter training
state, and activations. No gradients or optimiser state are kept for the frozen 6.7 billion
parameters. It fits on one H100 with room to spare.

### Which matrices to target

Doc 01 showed that two-thirds of each block's parameters are in the feed-forward network, not in
attention. Targeting only attention is the setup from the original LoRA paper [1], and it is often
enough for tone and format. Adding the three feed-forward matrices (each 4,096 × 11,008) gives the
adapter more capacity, which tends to help for harder behavioural changes; the QLoRA authors found
that applying LoRA to all the linear layers was needed to match full fine-tuning quality [2]. The
cost at rank 16 (introduced here):

```
one feed-forward matrix: 16 × (4,096 + 11,008) = 241,664
three of them:           3 × 241,664 = 724,992 per block
attention, as before:    4 × 131,072 = 524,288 per block
total per block:         1,249,280
× 32 blocks:             39,976,960 trainable parameters ≈ 40.0 million (0.59%)
training state:          39,976,960 × 16 bytes ≈ 640 MB
```

Still tiny. Mosswood tried both; on its evaluation set the all-layers adapter was slightly better
on tool-call correctness, and it kept the attention-only adapter for the first release because it
was the configuration doc 01's numbers describe and the difference was within noise. Your result
may differ — measure.

### LoRA learns less and forgets less

LoRA is not free. A careful comparison found that on hard tasks such as code and maths, LoRA learns
less than full fine-tuning — but it also forgets less of the model's original abilities [7]. For a
behavioural fine-tune on top of a capable instruction-tuned model, "forgets less" is usually the
property you want most (scenario F-02).

### Merging, or keeping the adapter separate

After training, you have two options.

**Merge.** Compute W + (α ÷ r) × B × A once and store the result as a normal model. Inference is
exactly as fast as the original, because the model has the same shape. You lose the ability to
switch adapters.

**Keep separate.** Store only A and B. In bf16, Mosswood's adapter is (introduced here):

```
16,777,216 parameters × 2 bytes ≈ 33.6 MB
```

compared with 13.48 GB for a full copy of the model — 400 times smaller. You can keep one base
model in GPU memory and switch between adapters per request (see "Serving many adapters" below).

### Older relatives of LoRA

LoRA belongs to a family of **parameter-efficient fine-tuning** (PEFT) methods. **Adapters** insert
small extra layers inside each block [8]. **Prefix tuning** [9] and **prompt tuning** [10] learn a
few "virtual token" vectors prepended to the input, leaving all weights frozen. LoRA became the
default largely because it adds no inference cost once merged and works well across tasks. The
Hugging Face PEFT library implements all of these [14].

---

## QLoRA: a 4-bit frozen model

The frozen weights still take 13.48 GB. **QLoRA** [2] stores them in 4 bits each, using a number
format called **NF4** ("4-bit NormalFloat"), designed for weights that follow a bell-shaped
distribution, as trained weights roughly do. During the forward pass, each block's weights are
converted back to bf16 just in time to be used; gradients flow through them to the LoRA matrices,
which stay in bf16.

```
6,738,415,616 × 0.5 bytes ≈ 3.37 GB
```

Quantisation also stores one scaling constant for each small block of weights. QLoRA's "double
quantisation" compresses those constants too, bringing their overhead to about 0.127 bits per
parameter [2]:

```
6,738,415,616 × 0.127 bits ÷ 8 bits per byte ≈ 0.107 GB
3.37 + 0.107 ≈ 3.48 GB for the frozen model
```

A 7B model then fits for fine-tuning on a single 24 GB consumer graphics card. The QLoRA paper
reported that this matched 16-bit fine-tuning quality on its benchmarks [2]. The costs: training is
slower because of the repeated conversion, and if you later merge the adapter into a 4-bit model,
quantisation error can interact with it. Mosswood has H100s, so it trains with plain LoRA on bf16
weights and uses QLoRA only for engineers' experiments on workstations.

---

## The settings that matter

Fine-tuning has dozens of settings. Three matter most.

**Learning rate.** How big each weight update is (doc 02). LoRA typically uses learning rates
around 10 times larger than full fine-tuning, because only small new matrices are being trained —
values on the order of 1 × 10⁻⁴ for LoRA against 1 × 10⁻⁵ for full fine-tuning are common starting
points. Too high and the validation loss jumps or the model's general abilities degrade; too low and
nothing changes.

**Epochs.** How many passes over the data. Mosswood uses 3. With small, clean datasets, more epochs
quickly lead to memorising the training examples (scenario F-03). Watch the validation loss and
stop when it stops improving.

**Rank.** How expressive the adapter is. Ranks from 8 to 64 are common. For tone and format,
rank 16 is usually plenty; a higher rank adds capacity but also more chances to overfit. Doubling
the rank doubles the adapter's parameters — rank 32 on Mosswood's attention matrices would be
33,554,432 parameters.

Change one setting at a time and compare on the evaluation set, not on the training loss.

---

## Evaluating a fine-tune

Training loss tells you the model has learned to imitate the training data. It does not tell you
whether the model is better at Mosswood's job. For that, run the **600-question evaluation set**
(doc 01) — 450 English, 150 Spanish questions with reference answers — through three candidates on
the same serving stack, and grade each answer (doc 16 explains grading).

An illustrative result (these pass counts are **introduced here**):

| Model | English (450) | Spanish (150) | Total (600) |
|---|---|---|---|
| Instruction-tuned base, Mosswood prompt | — | — | 402 (67.0%) |
| Moss-7B with LoRA adapter | 381 (84.7%) | 108 (72.0%) | 489 (81.5%) |

```
381 ÷ 450 = 84.7%     108 ÷ 150 = 72.0%     489 ÷ 600 = 81.5%     402 ÷ 600 = 67.0%
```

Three things to read from a table like this:

1. **Break results down by slice.** The total hides that Spanish lags English by 12.7 points. Only
   about 18% of training conversations are Spanish; the gap tells Mosswood where to add data.
2. **Measure what the fine-tune might have broken**, not only what it was meant to improve: refusal
   of out-of-scope requests, saying "I don't know" when the help centre has no answer, and general
   instruction-following. Scenario F-02 is what happens when you skip this.
3. **Compare against the alternative you would otherwise use.** For Mosswood, that means checking
   which slices of questions Moss-7B handles as well as the frontier model. Those slices are what
   the router (doc 01) sends to Moss-7B.

---

## Serving many adapters

Because a LoRA adapter is small, one base model can serve many of them. Mosswood might keep
separate adapters for Ledger support, Payroll support and an internal agent-assist tool. With the
base model in GPU memory once, each additional adapter costs its 33.6 MB:

```
100 adapters × 33.6 MB ≈ 3.36 GB
```

— about the KV cache of a couple of conversations (doc 01). Serving systems such as S-LoRA keep
many adapters available and batch requests for different adapters into the same forward pass,
computing the shared base model once and each request's small B × A product separately [5]. Most
popular open-source inference servers now support serving multiple LoRA adapters on one base model
(doc 12).

---

## Failure scenarios

### F-01 · Fine-tuning taught the style but not the facts

**What you see.** Mosswood updates its late-fee feature: the grace period changes from 14 days to
10 days. To "teach the model", someone adds 300 conversations mentioning the new rule to the
fine-tuning set. After retraining, Moss-7B answers late-fee questions in perfect Mosswood style —
and still says 14 days about half the time, sometimes in the same conversation as 10.

**Mechanism.** Fine-tuning shapes behaviour much more effectively than it adds knowledge (doc 10).
The old rule appears throughout the base model's training and the earlier fine-tuning data; a few
hundred examples of the new rule compete with it rather than replace it. Fine-tuning on facts the
model did not know is learned slowly and tends to increase hallucination [11]. Retrieval was the
right tool all along [12].

**Confirm it.** Ask the same factual question 20 times at your normal temperature (doc 08) and count
the answers. A mix of old and new values is the signature. Then put the help article with the new
rule in the prompt and ask again: if the answer becomes reliably correct, the problem was knowledge,
not ability.

**Recover.** Update the help-centre article so retrieval supplies the current rule, and add a
system-prompt instruction to prefer retrieved policy text over prior knowledge. Remove the
fact-teaching examples from the fine-tuning set.

**Prevent.** Write the rule into the team's process: facts go in the help centre and are retrieved;
the fine-tuning set teaches *how* to answer, using examples whose facts come from retrieved text in
the prompt. When a fine-tuning example states a fact, the fact should appear in that example's
retrieved context.

### F-02 · The fine-tuned model lost general skills it used to have

**What you see.** The new Moss-7B adapter scores well on routine questions, but some abilities the
base instruction-tuned model had are gone. It no longer says "I don't know" when the help centre has
no answer — it invents one. It stops following a system-prompt instruction to answer in Spanish when
the customer writes in Spanish. It answers off-topic questions it used to decline. Case study CS-3
in doc 20 walks through the Mosswood incident where this happened.

**Mechanism.** **Catastrophic forgetting**: training a neural network on new data overwrites
weights that supported earlier behaviour [15]. Studies of continued fine-tuning of LLMs found that
general knowledge and abilities do degrade during fine-tuning [16]. The training data matters as
much as the method: if none of the 18,000 conversations contain an "I don't have that information"
answer — because satisfied customers rarely rate those highly — the fine-tune actively teaches the
model never to give one. LoRA reduces forgetting compared with full fine-tuning but does not
eliminate it [7].

**Confirm it.** Run the base model and the fine-tune on a "capabilities kept" test set: questions
with no answer in the help centre, out-of-scope requests, language-following, and a sample of
general instruction tasks. A drop on that set, with a rise on the main evaluation set, is
forgetting.

**Recover.** Roll back to the previous adapter (keeping adapters separate makes this a
configuration change). Route the affected slices to the frontier model until a fixed adapter is
ready.

**Prevent.** Include examples of every behaviour you want to keep in the training set — refusals,
"I don't know" answers, hand-offs — in realistic proportions. Mix in a small share of general
instruction data. Prefer LoRA with a modest rank and few epochs. Make the "capabilities kept" set a
release gate alongside the main evaluation set.

### F-03 · Training loss falls while evaluation scores get worse

**What you see.** During a 6-epoch experiment, training loss falls steadily from 1.1 to 0.2. The
validation loss falls for the first two epochs, then rises. The final model, evaluated on the
600-question set, scores below the 3-epoch model, and its answers often repeat phrases from
specific training conversations, including placeholder names left over from personal-data
scrubbing.

**Mechanism.** **Overfitting** (doc 02): the model has started memorising the training examples
instead of learning the general pattern. Each extra epoch shows it the same 18,000 conversations
again; once it has learned the pattern, the cheapest way to keep reducing training loss is to
remember specifics. Validation loss, measured on the 1,000 held-out conversations it never trains
on, reveals the point at which learning turned into memorising.

**Confirm it.** Plot training and validation loss per epoch on the same chart. Diverging curves —
training down, validation up — confirm it. Search outputs for exact phrases from training
examples.

**Recover.** Use the checkpoint saved at the lowest validation loss (save one every epoch, or every
few hundred steps).

**Prevent.** Fewer epochs, a lower learning rate, a smaller rank, and more diverse data. Deduplicate
the training set. Always keep a validation split and save checkpoints, so recovery is choosing a
file rather than retraining.

### F-04 · Full fine-tuning runs out of GPU memory

**What you see.** An engineer starts a full fine-tune of Moss-7B on one H100 and it crashes within
seconds with an out-of-memory error. Halving the batch size does not help. Switching to a batch of
one still crashes.

**Mechanism.** The memory is dominated not by the batch but by the per-parameter training state:
16 bytes × 6,738,415,616 parameters ≈ 107.8 GB of weights, gradients, master weights and optimiser
moments, before any activations — against 80 GB of GPU memory. Batch size only affects activation
memory, so shrinking it cannot close a 28 GB gap.

**Confirm it.** Multiply parameters by 16 bytes before starting any full fine-tune. Watch GPU memory
during start-up: it fills while the optimiser state is created, before the first batch.

**Recover.** Switch to LoRA (about 13.48 GB frozen weights plus 268 MB of adapter state) or QLoRA
(about 3.48 GB frozen weights). If full fine-tuning is genuinely needed, shard across GPUs with ZeRO
(about 13.5 GB per GPU across 8) and enable gradient checkpointing.

**Prevent.** Make the memory estimate part of the training plan, and default to LoRA for behavioural
fine-tunes. Full fine-tuning should be a deliberate choice, made after LoRA was measured and found
insufficient.

---

## What to take away

1. **Fine-tune for behaviour, retrieve for facts.** Tone, format and tool-use style suit
   fine-tuning; facts that change or must be cited belong in retrieval.
2. **Data decides the result.** Filter, deduplicate, balance topics and languages, scrub personal
   data, convert to the exact chat template, and hold out a validation split.
3. **Full fine-tuning needs about 16 bytes per parameter** — 107.8 GB for Moss-7B — before
   activations, so it does not fit on one 80 GB GPU.
4. **LoRA learns a low-rank update B × A next to each frozen matrix.** At rank 16 it trains
   131,072 numbers per 4,096 × 4,096 matrix instead of 16,777,216, and 0.25% of Moss-7B overall.
5. **QLoRA stores the frozen model in 4 bits**, about 3.48 GB for Moss-7B, so a 7B fine-tune fits
   on a consumer GPU.
6. **Evaluate by slice, and test what you might have broken.** A higher total score can hide a
   Spanish gap or a lost ability to say "I don't know".
7. **Adapters are small enough to keep separate**: 33.6 MB each, switchable per request, and
   easy to roll back.

Next: [12-inference-and-serving.md](12-inference-and-serving.md), which shows how Moss-7B is served
fast enough for 13.4 calls a second at peak.

---

## Sources and further reading

**Good first reads for a beginner:** the LoRA paper [1], which is short and clearly written, and the
Hugging Face PEFT documentation [14], which shows LoRA and QLoRA as working code.

1. Hu, E. J., et al. (2021). "LoRA: Low-Rank Adaptation of Large Language Models."
   arXiv:2106.09685. https://arxiv.org/abs/2106.09685
2. Dettmers, T., Pagnoni, A., Holtzman, A., & Zettlemoyer, L. (2023). "QLoRA: Efficient Finetuning
   of Quantized LLMs." arXiv:2305.14314. https://arxiv.org/abs/2305.14314
3. Zhou, C., et al. (2023). "LIMA: Less Is More for Alignment." arXiv:2305.11206.
   https://arxiv.org/abs/2305.11206 — the 1,000-example result discussed in doc 10 and referred to
   in "Preparing the training data" above.
4. Touvron, H., et al. (2023). "Llama 2: Open Foundation and Fine-Tuned Chat Models."
   arXiv:2307.09288. https://arxiv.org/abs/2307.09288 — the architecture Moss-7B shares, and a
   worked example of a full post-training pipeline.
5. Sheng, Y., et al. (2023). "S-LoRA: Serving Thousands of Concurrent LoRA Adapters."
   arXiv:2311.03285. https://arxiv.org/abs/2311.03285
6. Aghajanyan, A., Zettlemoyer, L., & Gupta, S. (2020). "Intrinsic Dimensionality Explains the
   Effectiveness of Language Model Fine-Tuning." arXiv:2012.13255.
   https://arxiv.org/abs/2012.13255
7. Biderman, D., et al. (2024). "LoRA Learns Less and Forgets Less." arXiv:2405.09673.
   https://arxiv.org/abs/2405.09673
8. Houlsby, N., et al. (2019). "Parameter-Efficient Transfer Learning for NLP." arXiv:1902.00751.
   https://arxiv.org/abs/1902.00751
9. Li, X. L., & Liang, P. (2021). "Prefix-Tuning: Optimizing Continuous Prompts for Generation."
   arXiv:2101.00190. https://arxiv.org/abs/2101.00190
10. Lester, B., Al-Rfou, R., & Constant, N. (2021). "The Power of Scale for Parameter-Efficient
    Prompt Tuning." arXiv:2104.08691. https://arxiv.org/abs/2104.08691
11. Gekhman, Z., et al. (2024). "Does Fine-Tuning LLMs on New Knowledge Encourage Hallucinations?"
    arXiv:2405.05904. https://arxiv.org/abs/2405.05904
12. Ovadia, O., Brief, M., Mishaeli, M., & Elisha, O. (2023). "Fine-Tuning or Retrieval? Comparing
    Knowledge Injection in LLMs." arXiv:2312.05934. https://arxiv.org/abs/2312.05934
13. Rajbhandari, S., Rasley, J., Ruwase, O., & He, Y. (2019). "ZeRO: Memory Optimizations Toward
    Training Trillion Parameter Models." arXiv:1910.02054. https://arxiv.org/abs/1910.02054
14. Hugging Face. "PEFT: Parameter-Efficient Fine-Tuning" documentation.
    https://huggingface.co/docs/peft
15. Kirkpatrick, J., et al. (2017). "Overcoming catastrophic forgetting in neural networks."
    arXiv:1612.00796. https://arxiv.org/abs/1612.00796
16. Luo, Y., et al. (2023). "An Empirical Study of Catastrophic Forgetting in Large Language Models
    During Continual Fine-tuning." arXiv:2308.08747. https://arxiv.org/abs/2308.08747
