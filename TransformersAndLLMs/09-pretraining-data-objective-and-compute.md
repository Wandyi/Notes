# Pretraining: Data, Objective and Compute

Every probability doc 08 sampled from was learned during **pretraining**: the long, expensive first
stage in which a model with random weights reads trillions of tokens and adjusts itself, one small
step at a time, to predict the next token better. This doc explains that stage from the ground up —
what exactly the model is scored on, where the text comes from and how it is cleaned, how much
arithmetic the whole thing takes and why, how researchers decide how big a model to train and on how
much data, how the weights are actually updated, why training uses 16-bit numbers, and how one model
is spread across hundreds or thousands of GPUs.

Mosswood does not pretrain. It starts from someone else's base model, as doc 01 explained, and so
will almost every company you work for. You still need this doc, for three reasons: it explains what
the model knows and why it fails the way it does; the same machinery (loss, optimisers, mixed
precision, memory per parameter) reappears in fine-tuning (doc 11); and the arithmetic of compute is
the arithmetic behind every model-size decision you will be asked to reason about.

---

## The objective: predict the next token at every position

Doc 00 described a language model as a function that takes tokens and returns a probability for
every possible next token. Pretraining makes that function good by showing it real text and scoring
its predictions.

Take one sentence from Mosswood's help centre — the kind of text that also appears, in similar
forms, across the public web:

```
Late fees are added 14 days after the due date.
```

Suppose it tokenizes into these pieces (doc 03 explains how):

```
Late | fees | are | added | 14 | days | after | the | due | date | .
```

That one sentence is not one training example. It is **ten**: at each position, the model is asked
to predict the token that actually comes next.

| The model sees | It must predict |
|---|---|
| `Late` | ` fees` |
| `Late fees` | ` are` |
| `Late fees are` | ` added` |
| `Late fees are added` | ` 14` |
| … | … |
| `Late fees are added 14 days after the due date` | `.` |

No human labelled anything. The text supplies its own answers, because the "correct next token" is
simply the token that is there. This is called **self-supervised learning**, and it is why
pretraining can use trillions of tokens: any text at all is training data.

---

## The loss: how wrong was each prediction?

Training needs a single number that says how badly the model did, so that it can adjust its weights
to make that number smaller. That number is the **loss**. For next-token prediction, the standard
loss is **cross-entropy**, introduced in doc 02. For one position it is simply:

```
loss = − ln(probability the model gave to the correct token)
```

where ln is the natural logarithm. Work a few cases to see how it behaves:

| Probability given to the correct token | Loss = −ln(p) |
|---|---|
| 0.9 (confident and right) | 0.105 |
| 0.5 | 0.693 |
| 0.31 | 1.171 |
| 0.01 (confident it was something else) | 4.605 |
| 1 ÷ 32,000 (a uniform guess) | 10.373 |

Three properties make this the right score:

1. **It is zero only for a perfect prediction** (p = 1 gives −ln 1 = 0) and grows as the
   probability falls.
2. **It punishes confident mistakes hard.** Going from p = 0.5 to p = 0.01 multiplies the loss by
   more than six. The model learns quickly not to put all its probability on one guess unless it is
   right.
3. **Logarithms turn products into sums.** The probability of a whole sentence is the *product* of
   the per-token probabilities (doc 08 used this for beam search). Its negative logarithm is the
   *sum* of the per-token losses. Averaging the per-token loss over a batch is therefore the same as
   scoring how likely the model found the whole text.

The last row of the table is a useful sanity check. A freshly initialised model knows nothing, so it
spreads probability roughly evenly over Moss-7B's 32,000 tokens and its loss should start near
ln(32,000) = 10.37. **If the first logged loss of a training run is far from ln(vocabulary size),
something is wrong** — the labels are misaligned, the vocabulary size is misconfigured, or the
weights were not initialised as intended.

### Perplexity: the same number, easier to picture

Papers often report **perplexity** instead of loss. It is just e raised to the loss:

```
perplexity = e^loss
```

A loss of 10.37 gives a perplexity of 32,000 — the model is as uncertain as if it were choosing
uniformly among all 32,000 tokens. A loss of 1.8 gives e^1.8 = 6.05: on average, the model is about
as uncertain as if it were choosing among six equally likely tokens. Lower is better. Perplexity is
easier to picture than loss, but it is the same information.

---

## Teacher forcing: why all positions train at once

Look again at the ten predictions from one sentence. When the model predicts the token after
`Late fees are`, it is given the *true* earlier tokens, not its own guesses from the previous
positions. Feeding the real text as input at every position, regardless of what the model would
have predicted, is called **teacher forcing**.

Teacher forcing has a large practical benefit. Because every position's input is already known, the
model does not have to generate anything step by step during training. All ten predictions can be
computed in **one forward pass**, as long as each position is prevented from seeing the tokens after
it — otherwise predicting ` fees` would be trivial, because ` fees` would be right there in the
input. The **causal mask** in attention (doc 05) enforces exactly that: position *i* can attend to
positions 1 through *i* and nothing later [9].

At Moss-7B's training length of 4,096 tokens, one sequence yields 4,095 predictions from a single
forward pass. That is the parallelism doc 00 credited for the transformer's victory: a recurrent
network had to process position 499 before it could start position 500; a transformer computes all
4,095 at once.

```mermaid
flowchart LR
    IN["Input tokens\nLate, fees, are, added, 14"] --> M["One forward pass\nwith the causal mask"]
    M --> P1["Position 1 predicts fees"]
    M --> P2["Position 2 predicts are"]
    M --> P3["Position 3 predicts added"]
    M --> P4["Position 4 predicts 14"]
    M --> P5["Position 5 predicts days"]
    P1 --> L["Average the losses\nover all positions"]
    P2 --> L
    P3 --> L
    P4 --> L
    P5 --> L
```

(At inference time there is no teacher: the model must generate one token at a time, as doc 08
described. Training is parallel; generation is sequential. Doc 12 explains why that asymmetry shapes
serving.)

---

## Where the text comes from

A model can only learn what is in its training text. Understanding the data explains much of a
model's behaviour: what it knows, which languages it handles well (doc 03's scenario K-01), what
dates its knowledge stops at, and what it might repeat word for word (scenario T-04).

### The main sources

- **The public web.** The largest source by far. Most open training sets start from **Common
  Crawl**, a non-profit that has crawled the web repeatedly since 2008 and publishes the raw pages
  [19]. Raw crawl data is mostly unusable — navigation menus, spam, duplicated boilerplate, machine-
  generated pages — so it is heavily filtered. Google's C4 dataset, built for the T5 model, was an
  early, well-documented example of turning a crawl into training text [11]. Hugging Face's FineWeb
  dataset, built from 96 Common Crawl snapshots, contains about 15 trillion tokens after filtering
  and documents each filtering step and its effect on model quality [12].
- **Code.** Public source code repositories. Code improves models' ability to follow structure and,
  many practitioners believe, their step-by-step reasoning.
- **Books, encyclopaedias and scientific papers.** Smaller in volume but long, carefully edited, and
  dense in facts.
- **Conversations and question-answer sites.** Forums and Q&A sites show the model how questions are
  asked and answered.

Meta's Llama 2 paper says only that its 2.0 trillion tokens came from "publicly available sources",
with data from certain sites known to contain a lot of personal information removed [3]. That level
of vagueness is typical of model releases. You usually cannot inspect a base model's training data,
which matters for scenario T-03.

### Cleaning the data

Turning a web crawl into training text is a pipeline of filters. Each step removes text, and each
removal is a judgment about what the model should learn from.

1. **Extract the text** from HTML, discarding menus, ads and page furniture.
2. **Identify the language** of each document, and keep or route it accordingly.
3. **Filter for quality** — first with simple rules (too short, too many symbols, too many repeated
   lines, no sentence-ending punctuation), then often with a small classifier trained to recognise
   text that resembles high-quality reference material [12].
4. **Remove duplicates.** The web repeats itself enormously. Lee and colleagues found a single
   61-word English sentence repeated more than 60,000 times in C4, and showed that removing exact
   and near-duplicate text made models memorise less and train more efficiently [13]. Near-duplicates
   are found with techniques such as MinHash, which estimate how much two documents overlap without
   comparing every pair in full.
5. **Remove personal information and unsafe content**, using pattern matching (email addresses,
   phone numbers) and classifiers.
6. **Decontaminate**: remove text that overlaps with the benchmarks the model will be tested on, so
   that test scores mean something (scenario T-03).

```mermaid
flowchart LR
    CC["Raw web crawl\nhundreds of terabytes"] --> EX["Extract text\nfrom HTML"]
    EX --> LANG["Identify language"]
    LANG --> Q["Quality filters\nrules, then classifier"]
    Q --> DD["Remove exact and\nnear duplicates"]
    DD --> PII["Remove personal data\nand unsafe content"]
    PII --> DC["Remove benchmark\noverlap"]
    DC --> MIX["Mix with code, books,\npapers, other sources"]
    MIX --> TOK["Tokenize into\ntrillions of tokens"]
```

### The data mix

Finally, sources are blended in chosen proportions — so much web text, so much code, so much in each
language — and sometimes the proportions change during training, with the highest-quality data
emphasised near the end. The mix is one of the most closely guarded and least published parts of
model building, and it shapes the model as much as the architecture does. A base model trained on
mostly English web text will tokenize Spanish less efficiently (doc 01's 1.85 versus 1.33 tokens per
word) and answer Spanish questions less well; that is a direct consequence of the mix.

---

## How much arithmetic pretraining takes: the 6ND rule

Doc 01 used a rule of thumb: training costs about **6 operations per parameter per training token**.
Here is where the 6 comes from.

### The forward pass: 2 operations per parameter per token

Most of a transformer's parameters sit in matrices (doc 01 counted them), and a token's vector is
multiplied by each matrix. Multiplying a vector of length 4,096 by a 4,096 × 4,096 matrix produces
4,096 outputs, each a sum of 4,096 products. Every one of the matrix's 16,777,216 entries is used
exactly once: **one multiplication** (entry times input number) and **one addition** (into the running
sum). So:

```
forward cost of one 4,096 × 4,096 matrix, per token
= 2 × 16,777,216 = 33,554,432 operations
```

Across the whole model, the forward pass costs about 2 operations per parameter per token:

```
2 × 6,738,415,616 ≈ 1.35 × 10¹⁰ operations per token
```

(This is the same number doc 01 used for prefill.)

### The backward pass: about 4 more

Training also needs to know how to change each weight. The **backward pass** (backpropagation, doc
02) runs through the same matrices in reverse and computes two things for each one:

1. **How the loss changes with respect to the matrix's input**, so that the signal can be passed back
   to the layer before. This is another matrix-sized multiplication: about 2 operations per
   parameter.
2. **How the loss changes with respect to each weight**, so the weight can be updated. This is a
   third matrix-sized multiplication: about 2 more.

For the 4,096 × 4,096 matrix: 2 × 33,554,432 = 67,108,864 operations backward, twice the forward
cost. Over the whole model:

```
forward 2 + backward 4 = 6 operations per parameter per token
```

That is the rule Kaplan and colleagues derive [1]. Call the parameter count *N* and the number of
training tokens *D*:

```
training compute C ≈ 6 × N × D
```

### Moss-7B's base model, again

Doc 01 applied this to the 2.0 trillion training tokens of Moss-7B's base model:

```
6 × 6,738,415,616 × 2.0 × 10¹² ≈ 8.09 × 10²² operations
```

and converted it to about 56,800 H100-hours at 40% of peak speed, then checked it against Meta's
published 184,320 A100-hours, which imply 39% of the A100's peak [3]. Here is one more way to picture
it. One H100 at 40% of peak delivers about 3.96 × 10¹⁴ operations per second, so it processes:

```
3.96 × 10¹⁴ ÷ (6 × 6,738,415,616) ≈ 9,800 training tokens per second
```

A cluster of 1,024 such GPUs (an illustrative size, introduced here) processes about ten million
tokens per second, and gets through 2.0 trillion tokens in:

```
56,800 GPU-hours ÷ 1,024 GPUs ≈ 55 hours ≈ 2.3 days
```

That is the final run only, with no failures. Real runs take longer because of restarts, evaluation
pauses and hardware faults, as described below.

### What the rule leaves out

The rule counts only the matrix multiplications with the weights. Attention also compares every
token with the tokens before it (doc 05), which costs operations that grow with the context length
rather than with *N*. Kaplan's paper estimates the forward cost of this as about
2 × (number of blocks) × (context length) × (model width) per token [1]:

```
2 × 32 × 4,096 × 4,096 ≈ 1.07 × 10⁹ operations per token
1.07 × 10⁹ ÷ 1.35 × 10¹⁰ ≈ 8%
```

At Moss-7B's 4,096-token context the rule therefore underestimates by up to about 8%. At contexts of
100,000 tokens the attention term dominates, and the rule is no longer a good estimate — one reason
long-context training is so expensive (doc 18).

---

## How big a model, and on how much data: scaling laws

With compute measured, the obvious question is how to spend it. For a fixed budget *C* = 6*ND*, you
can train a bigger model on fewer tokens or a smaller model on more.

### Loss falls smoothly and predictably

Kaplan and colleagues trained many models across a wide range of sizes and data amounts and found
that the loss falls as a **power law** — a straight line on a log-log plot — in model size, data and
compute, over many orders of magnitude [1]. The practical meaning: you can train a series of small,
cheap models, fit the line, and predict how well a model a hundred times larger will do before
spending the money. These **scaling laws** turned model building into something that can be planned
and budgeted.

### Chinchilla: about 20 tokens per parameter

Kaplan's original analysis suggested putting most extra compute into model size. Hoffmann and
colleagues revisited the question with more careful experiments and reached a different answer:
model size and training tokens should grow **in equal proportion**, which works out to roughly **20
training tokens per parameter** [2]. They demonstrated it by training Chinchilla, a 70-billion-
parameter model on 1.4 trillion tokens, which outperformed Gopher, a 280-billion-parameter model
trained with the same compute on far fewer tokens [2].

For Moss-7B's size, doc 01 computed the compute-optimal amount:

```
20 × 6,738,415,616 ≈ 135 billion tokens
```

### Turning it around: the compute-optimal model for the same budget

You can also ask: given the 8.09 × 10²² operations actually spent, what model size would Chinchilla
recommend? Substitute *D* = 20*N* into *C* = 6*ND*:

```
C = 6 × N × 20N = 120 × N²
N = √(C ÷ 120) = √(8.09 × 10²² ÷ 120) ≈ 2.6 × 10¹⁰
```

About **26 billion parameters on 519 billion tokens** would give the lowest loss for that budget.
Instead, the base model is 6.7 billion parameters trained on 2.0 trillion tokens — about 15 times the
compute-optimal data for its size (2.0 × 10¹² ÷ 1.35 × 10¹¹ ≈ 14.8).

### Why "over-train" a small model: you pay for inference forever

Chinchilla optimises for one thing: the best model for a fixed *training* budget. It ignores what the
model costs to *run*. Compare the two options from Mosswood's point of view:

| | 6.7B model, 2.0T tokens | 26B model, 519B tokens |
|---|---|---|
| Training compute | 8.09 × 10²² | 8.09 × 10²² |
| Weights in bf16 | 13.48 GB | about 52 GB |
| Memory read per generated token | 13.48 GB | about 52 GB, 3.9 times more |
| Fits on one 80 GB GPU with room for a cache | Yes, 30 conversations (doc 01) | Barely; little room for the cache |

The larger model would be somewhat better, but every one of Mosswood's 84 million daily output tokens
would cost roughly four times as much memory bandwidth to generate (doc 12 explains why generation
cost scales with weight size). Training is paid once; inference is paid on every request for the
life of the model. That is why Llama 2 and most open models since have been trained far beyond the
Chinchilla point [3]: the extra training compute buys a smaller, cheaper-to-serve model.

**When the Chinchilla ratio is the right target:** when you are running research experiments and only
care about the best result per training dollar, or when the model will be used so little that
inference cost does not matter.

---

## How the weights are updated: from SGD to AdamW

The loss tells you how wrong the model is; the backward pass tells you, for every weight, which
direction would reduce the loss — the **gradient** (doc 02). The **optimiser** decides how far to move
each weight in that direction.

### Stochastic gradient descent

The simplest rule, **stochastic gradient descent** (SGD), moves every weight a small step against its
gradient:

```
new weight = weight − learning_rate × gradient
```

"Stochastic" means the gradient is computed on a random batch of examples rather than the whole
dataset. SGD has a problem in large networks: one learning rate for billions of weights whose
gradients differ by orders of magnitude. Suppose one weight in an attention matrix typically has
gradients around 0.001 and a weight in the output matrix has gradients around 10. A learning rate
small enough to be safe for the second barely moves the first.

### Adam: a separate step size for every weight

**Adam** (Kingma and Ba) keeps two running averages for every weight [4]:

- **m**, the average of recent gradients — which direction the weight has been pushed lately. This
  smooths out noise from individual batches, an idea called **momentum**.
- **v**, the average of recent *squared* gradients — how large the gradients typically are.

The update divides one by the square root of the other:

```
new weight = weight − learning_rate × m ÷ (√v + ε)
```

(ε is a tiny number, such as 10⁻⁵, that prevents division by zero. Adam also corrects m and v for
starting at zero, a detail you can ignore here.)

Dividing by √v normalises the step. The weight with gradients around 0.001 and the one with gradients
around 10 both move by roughly one learning rate per step, because each is divided by its own typical
gradient size. That is why Adam works across billions of very different weights with a single
learning-rate setting.

### AdamW: weight decay done properly

**Weight decay** gently pulls every weight toward zero on each step, which discourages the model from
relying on a few huge weights and helps it generalise. Loshchilov and Hutter showed that the common
way of adding weight decay to Adam interacted badly with the √v scaling, and proposed applying it
directly to the weight instead; this "decoupled" version is **AdamW** [5], the default optimiser for
transformer training today. Llama 2 used AdamW with a weight decay of 0.1 [3].

### What Adam costs in memory

m and v are each one extra number per parameter, kept in 32-bit (4-byte) precision:

```
6,738,415,616 × 2 states × 4 bytes ≈ 53.9 GB
```

Just the optimiser's bookkeeping for Moss-7B is four times the size of the bf16 weights. This is the
largest single part of the 16 bytes per parameter that doc 01 used, broken down fully in the
mixed-precision section below.

### Gradient clipping

Occasionally a batch produces an enormous gradient — an unusual document, or a numerical problem.
**Gradient clipping** rescales the whole gradient whenever its overall size (its norm) exceeds a
threshold, so one bad batch cannot throw the weights far off course. Llama 2 clipped at a norm of 1.0
[3]. Clipping is cheap insurance, though, as scenario T-01 shows, not a complete one.

---

## The learning-rate schedule: warm up, then decay

The learning rate is not constant during training. The standard schedule has two phases, and Llama 2's
published settings make a concrete example [3]: a peak learning rate of 3 × 10⁻⁴, 2,000 warm-up steps,
then **cosine decay** down to 10% of the peak.

**How many steps is that?** Llama 2 used batches of about 4 million tokens — 1,024 sequences of 4,096
tokens, which is 4,194,304 tokens per step [3]:

```
2.0 × 10¹² tokens ÷ 4,194,304 tokens per step ≈ 477,000 steps
```

**Warm-up.** For the first 2,000 steps, the learning rate rises in a straight line from 0 to 3 × 10⁻⁴.
At the start, Adam's running averages m and v are based on very few batches and are unreliable, and
the random initial weights produce large, erratic gradients. Full-size steps at that moment can push
the model into a state it never recovers from. Warm-up lets the averages settle first.

**Cosine decay.** After warm-up, the learning rate follows half a cosine curve from the peak down to
the floor:

```
learning_rate = floor + (peak − floor) × ½ × (1 + cos(π × progress))
```

where progress goes from 0 (end of warm-up) to 1 (last step), and the floor is 10% of the peak,
3 × 10⁻⁵. Worked values:

| Step | Phase | Learning rate |
|---|---|---|
| 1,000 | Halfway through warm-up | 1.5 × 10⁻⁴ |
| 2,000 | End of warm-up | 3.0 × 10⁻⁴ |
| 120,000 | About a quarter of the way | 2.61 × 10⁻⁴ |
| 239,500 | Halfway (progress 0.5, cos = 0) | 1.65 × 10⁻⁴ |
| 358,000 | About three-quarters | 0.70 × 10⁻⁴ |
| 477,000 | Last step | 0.30 × 10⁻⁴ |

Large steps early let the model make fast progress while it is far from a good solution; small steps
late let it settle into a good one without bouncing around it. The halfway value is exactly midway
between peak and floor: 3 × 10⁻⁵ + (3 × 10⁻⁴ − 3 × 10⁻⁵) × ½ = 1.65 × 10⁻⁴.

---

## Mixed precision: why training uses 16-bit numbers

Every weight, activation and gradient is a floating-point number. The format determines how much
memory each takes and how fast the GPU can compute with it. Modern GPUs are far faster with 16-bit
formats than with 32-bit ones (the H100's 989 TFLOPS figure in doc 01 is for bf16), and 16-bit
numbers halve memory and memory traffic. The catch is that fewer bits means less range or less
precision.

### Three formats, bit by bit

A floating-point number stores a **sign** (positive or negative), an **exponent** (roughly, the power
of two — which sets the *range* of values), and a **mantissa** (the significant digits — which sets
the *precision*).

| Format | Bytes | Sign | Exponent bits | Mantissa bits | Largest value | Gap between 1 and the next number |
|---|---|---|---|---|---|---|
| fp32 | 4 | 1 | 8 | 23 | about 3.4 × 10³⁸ | about 0.00000012 |
| fp16 | 2 | 1 | 5 | 10 | 65,504 | 0.00098 |
| bf16 | 2 | 1 | 8 | 7 | about 3.4 × 10³⁸ | 0.0078 |

**fp16** keeps reasonable precision but has a tiny range. Converting to fp16:

```
70,000      → infinity   (above the 65,504 maximum: overflow)
0.00000001  → 0          (below the smallest representable value: underflow)
```

Gradients in deep networks are often very small, and some activations are large, so in fp16 both
overflow and underflow happen. Training in fp16 requires **loss scaling** — multiplying the loss by a
large factor so small gradients do not underflow, then dividing it back out — as Micikevicius and
colleagues showed [6].

**bf16** ("brain floating point") makes the opposite trade. It keeps fp32's 8 exponent bits, so it has
the same enormous range — 70,000 converts to 70,144, close enough, and 0.00000001 survives — but only
7 mantissa bits, so it is imprecise: π becomes 3.140625. For training neural networks, range turns out
to matter much more than precision, and bf16 trains stably without loss scaling [20]. That is why
modern training and serving use bf16 (doc 01's "2 bytes per parameter").

### Why a full-precision master copy is still kept

bf16's coarse precision creates one problem. A typical update is tiny: a learning rate of 3 × 10⁻⁴
times a normalised step of about 10⁻³ is about 3 × 10⁻⁷. Now add that to a weight of 0.02. Near 0.02,
the gap between neighbouring bf16 numbers is about 0.00012. An update 400 times smaller than the gap
rounds away to nothing:

```
in bf16:  0.02 + 0.0000003 = 0.02      (the update is lost)
in fp32:  0.02 + 0.0000003 = 0.0200003 (the update is kept)
```

Applied over hundreds of thousands of steps, those lost updates would stop the model learning. So
**mixed-precision training** does the expensive forward and backward passes in bf16, but keeps a
**master copy** of the weights in fp32 and applies the updates there, converting back to bf16 for the
next pass [6].

### The 16 bytes per parameter, explained

Now every part of doc 01's figure has a reason:

| Item | Format | Bytes per parameter | Moss-7B |
|---|---|---|---|
| Weights used in forward and backward | bf16 | 2 | 13.48 GB |
| Gradients | bf16 | 2 | 13.48 GB |
| Master weights | fp32 | 4 | 26.95 GB |
| Adam m | fp32 | 4 | 26.95 GB |
| Adam v | fp32 | 4 | 26.95 GB |
| **Total** | | **16** | **107.8 GB** |

On top of that come the **activations**: the intermediate results of the forward pass, which must be
kept for the backward pass to use. Their size grows with the batch size and the sequence length, and
for long sequences it can exceed everything in the table. **Activation checkpointing** trades compute
for memory: it keeps only some activations and recomputes the rest during the backward pass, at the
cost of roughly one extra forward pass.

Newer GPUs also support 8-bit floating-point formats (FP8), which some recent large training runs use
for parts of the computation. The ideas are the same: fewer bits, more speed, more care about range.

---

## Spreading one training run across many GPUs

107.8 GB does not fit on one 80 GB GPU, and even if it did, 56,800 GPU-hours on one GPU would take six
and a half years. Pretraining must split work across many GPUs. There are three basic ways to split,
and real runs combine them.

### Data parallelism: same model, different data

Give every GPU a complete copy of the model and a different slice of each batch. Each GPU computes
gradients on its own slice; then all GPUs average their gradients (an operation called **all-reduce**)
so that every copy applies the same update and stays identical.

Data parallelism is simple and scales well, but every GPU must hold the full 107.8 GB of weights,
gradients and optimiser state. For Moss-7B, plain data parallelism does not fit on an 80 GB GPU at
all.

### ZeRO and FSDP: stop storing the same thing eight times

In plain data parallelism, eight GPUs store eight identical copies of the optimiser state. Rajbhandari
and colleagues' **ZeRO** ("zero redundancy optimizer") removes that duplication by **sharding** —
giving each GPU only its own share — in three stages [8]. Across 8 GPUs, per GPU:

| Strategy | What is split across GPUs | Bytes per parameter per GPU | Moss-7B per GPU |
|---|---|---|---|
| Plain data parallel | Nothing | 16 | 107.8 GB |
| ZeRO stage 1 | Optimiser state (12 bytes) | 2 + 2 + 12 ÷ 8 = 5.5 | 37.1 GB |
| ZeRO stage 2 | Optimiser state and gradients | 2 + 14 ÷ 8 = 3.75 | 25.3 GB |
| ZeRO stage 3 | Everything, weights included | 16 ÷ 8 = 2 | 13.5 GB |

With stage 3, each GPU holds one-eighth of everything and fetches the other GPUs' weight shards just
before it needs them, layer by layer. The price is network traffic: weights are passed around on every
step. PyTorch's **FSDP** (Fully Sharded Data Parallel) is a widely used implementation of the same idea
[18]. For a model of Moss-7B's size, ZeRO-style sharding on one 8-GPU server is often all you need —
which is relevant to full fine-tuning in doc 11.

### Tensor parallelism: split each matrix

For larger models, even one layer's computation is too big or too slow for one GPU. **Tensor
parallelism**, introduced at scale in NVIDIA's Megatron-LM, splits each weight matrix across GPUs:
with 4 GPUs, each holds a quarter of the columns of a 4,096 × 4,096 matrix, computes its quarter of
the output, and the GPUs exchange results [7]. This requires communication inside every layer, so it
is used only between GPUs connected by very fast links, typically the GPUs within one server.

### Pipeline parallelism: split the layers

**Pipeline parallelism** gives each GPU a consecutive group of blocks. With 4 GPUs, Moss-7B's 32 blocks
become 4 stages of 8 blocks each; a batch's activations flow from GPU 1 to GPU 4, and gradients flow
back. The problem is idle time: GPU 4 waits for GPU 1 to finish, and on the way back GPU 1 waits for
GPU 4. GPipe reduced this by splitting each batch into many small **micro-batches** that flow through
the pipeline one after another [10]. The idle fraction, called the **pipeline bubble**, is roughly

```
(stages − 1) ÷ (micro-batches + stages − 1)
```

With 4 stages and 16 micro-batches: 3 ÷ 19 ≈ 16% of the time wasted. More micro-batches shrink the
bubble.

### Combining all three

Large runs use **3D parallelism**: tensor parallelism inside a server, pipeline parallelism across a
few servers, and data parallelism (often with ZeRO-style sharding) across many groups of those [17].
Choosing the split is an engineering problem much like database sharding: balance memory, compute and
the cost of moving data between machines. Hugging Face's Ultra-Scale Playbook walks through these
choices with measurements [21].

```mermaid
flowchart TD
    subgraph DP["Data parallel: copies of the model, different data"]
        subgraph R1["Replica 1"]
            S1["Pipeline stage 1\nblocks 1 to 16\ntensor-split over 4 GPUs"] --> S2["Pipeline stage 2\nblocks 17 to 32\ntensor-split over 4 GPUs"]
        end
        subgraph R2["Replica 2"]
            T1["Pipeline stage 1\nblocks 1 to 16\ntensor-split over 4 GPUs"] --> T2["Pipeline stage 2\nblocks 17 to 32\ntensor-split over 4 GPUs"]
        end
    end
    R1 <-->|"average gradients"| R2
```

---

## What a training run looks like, day to day

A pretraining run is less like running a program and more like operating a long-lived production
system.

**The loss curve.** (If you have never watched one, building the small GPT in doc 19 or in Karpathy's course [24] shows you the same shape in minutes.) The loss starts near ln(32,000) = 10.37, falls very steeply in the first few
thousand steps as the model learns common words and grammar, then keeps falling ever more slowly for
the rest of the run. Engineers watch the training loss, a separately held-out validation loss, the
gradient norm, and the learning rate on dashboards continuously.

**Checkpoints.** The full training state — weights, master weights, optimiser state, data position,
random-number state — is saved every few hundred or thousand steps. For Moss-7B that is the full 107.8
GB each time. Checkpoints are what make recovery possible.

**Evaluations.** Periodically, a checkpoint is scored on benchmark tasks (doc 16) to check that the
falling loss is translating into ability.

**Failures.** With thousands of GPUs, something breaks constantly: a GPU fails, a network link flaps, a
node runs out of memory. Meta's Llama 3 report describes hundreds of job interruptions over a training
period of under two months, most of them caused by hardware faults [16]. The run's software must
detect a failure, restart from the latest checkpoint, and resume — automatically, at any hour.

**Instabilities.** Sometimes the loss suddenly jumps (scenario T-01) or becomes NaN (scenario T-02).
These are the failures that need a human.

---

## Failure scenarios

### T-01 · Training loss spikes and does not recover

**What you see.** On the training dashboard, the loss has been falling steadily for days. Over a few
hundred steps it jumps sharply — say from 2.1 to 4.5 — and then either recovers slowly, wasting days of
compute, or stays high. The gradient norm usually spikes just before.

**Mechanism.** The model reaches a state where a particular batch, or a slow drift in the weights,
produces a very large update, and that update pushes the weights into a region where the loss is much
worse. Google's PaLM paper reported about 20 such spikes during training, despite gradient clipping,
and found they were tied to the combination of specific batches and specific model states rather than
to "bad data" alone [15]. Wortsman and colleagues traced common instabilities to attention scores
growing very large and to the output logits drifting away from zero, and showed that both can be
reproduced in small models [14].

**Confirm it.** Look at the gradient norm and the learning rate leading up to the spike. Replay the
same batches from the previous checkpoint: if the spike reproduces exactly, it is deterministic in data
and state. Check the largest attention scores and logit magnitudes per layer, if your training logs
record them.

**Recover.** The approach PaLM used: restart from a checkpoint about 100 steps before the spike and skip
the next few hundred batches [15]. Optionally lower the learning rate for a while after restarting.

**Prevent.** Use warm-up and gradient clipping. Use bf16 rather than fp16 (T-02). Add the stabilising
measures Wortsman and colleagues found effective, such as normalising queries and keys before
attention and a small extra loss term that keeps logits near zero [14]. Monitor gradient norm and
per-layer statistics, and alert on early signs rather than waiting for the loss to move. Keep
frequent checkpoints so a rollback costs hours, not days.

### T-02 · Loss becomes NaN after a precision change

**What you see.** Mosswood moves its LoRA fine-tuning job (doc 11) to cheaper, older GPUs that do not
support bf16, and switches the training precision to fp16. A few hundred steps in, the logged loss
becomes `NaN` ("not a number"), and every later step is `NaN` too.

**Mechanism.** fp16's largest value is 65,504. Some activation — often inside attention's softmax or
in a large logit — exceeds it, becomes infinity, and the next operation involving infinity (such as
infinity minus infinity) produces NaN. NaN spreads through every calculation that touches it, so one
bad value ruins the whole model state. Small gradients can also underflow to zero in fp16 and silently
stop learning, the opposite failure [6].

**Confirm it.** Log the maximum absolute value of activations and gradients per layer, or run a few
steps with PyTorch's anomaly detection turned on, which reports the first operation that produced a
NaN. If the largest values approach 65,504 just before the failure, overflow is the cause.

**Recover.** Restart from the last good checkpoint. On hardware with bf16 support, use bf16. On
hardware without it, use fp16 with **dynamic loss scaling** (for example PyTorch's automatic mixed
precision with a gradient scaler), and keep numerically sensitive operations — softmax, normalisation,
the loss itself — in fp32 [6].

**Prevent.** Treat a precision change as a code change: run a short training job and compare its loss
curve with the previous precision before switching the real run. Add an automatic check that stops the
job at the first non-finite loss rather than letting it burn hours of compute producing NaNs.

### T-03 · Evaluation scores look too good because test data leaked into training

**What you see.** Mosswood evaluates a newly released base model as a candidate for the next Moss-7B.
After fine-tuning, it scores 94% on one slice of the evaluation set but only 71% on the rest. The
high-scoring slice is the questions that originally came from Mosswood's *public* community forum.

**Mechanism.** The public forum was crawled and ended up in the new base model's pretraining data,
together with the accepted answers. On those questions, the model is partly recalling text it has seen
rather than answering from the retrieved help articles — so its score measures memory, not the
capability Mosswood cares about. This is **contamination**: test examples, or close copies, present in
training data. Because model providers rarely publish their training data (as noted above for Llama
2), you usually cannot check directly.

**Confirm it.** Split the evaluation set by origin (public versus private) and compare scores. Test for
memorisation: give the model the first half of a forum question and see whether it completes it word
for word. The GPT-3 paper checked contamination by looking for overlapping runs of 13 tokens between
benchmark examples and training data [22]; you can run the same check against any public data you can
search.

**Recover.** Report scores on the private, never-published questions only, and treat the public slice
as contaminated for every future model.

**Prevent.** Keep evaluation sets private. Write new evaluation questions from recent, private
customer conversations on a regular schedule, so that each set post-dates the training data of the
models being compared. When reading a public benchmark result for any model (doc 16), assume some
contamination is possible.

### T-04 · The model reproduces training text word for word

**What you see.** During testing of a fine-tuned Moss-7B, a reviewer asks a vague question about
payroll and the assistant replies with what looks like a real past support conversation — including a
customer's name and email address.

**Mechanism.** Models memorise some of their training text, especially text that appears many times or
is trained on for many epochs. Carlini and colleagues extracted hundreds of verbatim training
sequences from GPT-2, including names, phone numbers and email addresses, simply by generating lots of
text and checking which outputs the model was unusually confident about [23]. Lee and colleagues showed
that duplicated training text is memorised far more readily [13]. Mosswood's fine-tuning data — real
support conversations, trained on for 3 epochs — is exactly the kind of data at risk.

**Confirm it.** Take a sample of training conversations, give the model the first part of each, and
measure how often it continues with the exact original text. Search generated outputs for email
addresses, phone numbers and account numbers that appear in the training data.

**Recover.** Block the specific outputs immediately with an output filter for personal data (doc 17).
Then retrain from data with the personal information removed; filters reduce the symptom but the
memorised text is still in the weights.

**Prevent.** Remove personal data from training sets *before* training, deduplicate them, avoid
unnecessary extra epochs, and run the memorisation check above as a release gate for every new
fine-tune. Doc 17's scenario X-03 covers the related risk of leaking one customer's data to another at
inference time.

---

## What to take away

1. **Pretraining is next-token prediction on trillions of tokens of self-labelled text**, scored by
   cross-entropy loss: −ln of the probability given to the correct token. A fresh model's loss starts
   near ln(vocabulary size), 10.37 for Moss-7B.
2. **Teacher forcing plus the causal mask lets one forward pass train every position at once**, which
   is why transformers train efficiently and why training is parallel while generation is sequential.
3. **The data decides what the model knows.** Web crawls are extracted, filtered, deduplicated,
   scrubbed of personal data and decontaminated, then mixed; the mix explains strengths and weaknesses
   such as language coverage.
4. **Training costs about 6 operations per parameter per token** — 2 forward, 4 backward — so
   *C* ≈ 6*ND*: 8.09 × 10²² operations for Moss-7B's base model.
5. **Scaling laws make loss predictable; Chinchilla says about 20 tokens per parameter for the best
   model per training dollar**, but models are deliberately trained far longer because a smaller model
   is cheaper to serve on every request.
6. **AdamW with warm-up, cosine decay and gradient clipping is the standard recipe**; Adam's two
   running averages are why the optimiser state is the largest part of training memory.
7. **bf16 keeps fp32's range with less precision**, which suits training; an fp32 master copy keeps
   tiny updates from rounding away. Weights, gradients, master copy and Adam state total 16 bytes per
   parameter — 107.8 GB for Moss-7B — split across GPUs with ZeRO/FSDP, tensor and pipeline
   parallelism.

Next: [10-from-base-model-to-assistant.md](10-from-base-model-to-assistant.md), which explains how a
base model that only continues text becomes an assistant that follows instructions.

---

## Sources and further reading

**Good first reads for a beginner:** [24] builds and trains a GPT from scratch on video, which makes
the loss, the optimiser and the training loop concrete; [21] is the most readable end-to-end guide to
distributed training, with diagrams and measurements for every parallelism strategy.

1. Kaplan, J., McCandlish, S., Henighan, T., Brown, T. B., Chess, B., Child, R., Gray, S., Radford,
   A., Wu, J., & Amodei, D. (2020). "Scaling Laws for Neural Language Models." arXiv:2001.08361.
   https://arxiv.org/abs/2001.08361 — power-law scaling, and the 6N operations-per-token estimate
   including the attention term.
2. Hoffmann, J., et al. (2022). "Training Compute-Optimal Large Language Models." arXiv:2203.15556.
   https://arxiv.org/abs/2203.15556 — the Chinchilla result.
3. Touvron, H., et al. (2023). "Llama 2: Open Foundation and Fine-Tuned Chat Models."
   arXiv:2307.09288. https://arxiv.org/abs/2307.09288 — training data description, AdamW settings,
   learning-rate schedule, batch size and GPU-hours.
4. Kingma, D. P., & Ba, J. (2014). "Adam: A Method for Stochastic Optimization." arXiv:1412.6980.
   https://arxiv.org/abs/1412.6980
5. Loshchilov, I., & Hutter, F. (2017). "Decoupled Weight Decay Regularization." arXiv:1711.05101.
   https://arxiv.org/abs/1711.05101 — AdamW.
6. Micikevicius, P., et al. (2017). "Mixed Precision Training." arXiv:1710.03740.
   https://arxiv.org/abs/1710.03740 — fp32 master weights and loss scaling.
7. Shoeybi, M., Patwary, M., Puri, R., LeGresley, P., Casper, J., & Catanzaro, B. (2019).
   "Megatron-LM: Training Multi-Billion Parameter Language Models Using Model Parallelism."
   arXiv:1909.08053. https://arxiv.org/abs/1909.08053 — tensor parallelism.
8. Rajbhandari, S., Rasley, J., Ruwase, O., & He, Y. (2019). "ZeRO: Memory Optimizations Toward
   Training Trillion Parameter Models." arXiv:1910.02054. https://arxiv.org/abs/1910.02054
9. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762 — the masked (causal) decoder self-attention.
10. Huang, Y., et al. (2018). "GPipe: Efficient Training of Giant Neural Networks using Pipeline
    Parallelism." arXiv:1811.06965. https://arxiv.org/abs/1811.06965
11. Raffel, C., et al. (2019). "Exploring the Limits of Transfer Learning with a Unified Text-to-Text
    Transformer." arXiv:1910.10683. https://arxiv.org/abs/1910.10683 — introduces the C4 dataset and
    its cleaning rules.
12. Penedo, G., et al. (2024). "The FineWeb Datasets: Decanting the Web for the Finest Text Data at
    Scale." arXiv:2406.17557. https://arxiv.org/abs/2406.17557
13. Lee, K., Ippolito, D., Nystrom, A., Zhang, C., Eck, D., Callison-Burch, C., & Carlini, N. (2021).
    "Deduplicating Training Data Makes Language Models Better." arXiv:2107.06499.
    https://arxiv.org/abs/2107.06499
14. Wortsman, M., et al. (2023). "Small-scale proxies for large-scale Transformer training
    instabilities." arXiv:2309.14322. https://arxiv.org/abs/2309.14322
15. Chowdhery, A., et al. (2022). "PaLM: Scaling Language Modeling with Pathways."
    arXiv:2204.02311. https://arxiv.org/abs/2204.02311 — section on training instability and loss
    spikes.
16. Llama Team, AI @ Meta (2024). "The Llama 3 Herd of Models." arXiv:2407.21783.
    https://arxiv.org/abs/2407.21783 — includes a description of job interruptions and hardware
    failures during training.
17. Narayanan, D., et al. (2021). "Efficient Large-Scale Language Model Training on GPU Clusters Using
    Megatron-LM." arXiv:2104.04473. https://arxiv.org/abs/2104.04473 — combining tensor, pipeline and
    data parallelism.
18. Zhao, Y., et al. (2023). "PyTorch FSDP: Experiences on Scaling Fully Sharded Data Parallel."
    arXiv:2304.11277. https://arxiv.org/abs/2304.11277
19. Common Crawl. https://commoncrawl.org
20. Kalamkar, D., et al. (2019). "A Study of BFLOAT16 for Deep Learning Training." arXiv:1905.12322.
    https://arxiv.org/abs/1905.12322
21. Tazi, N., et al. (2025). "The Ultra-Scale Playbook: Training LLMs on GPU Clusters." Hugging Face.
    https://huggingface.co/spaces/nanotron/ultrascale-playbook
22. Brown, T. B., et al. (2020). "Language Models are Few-Shot Learners." arXiv:2005.14165.
    https://arxiv.org/abs/2005.14165 — appendix on measuring benchmark contamination with 13-token
    overlaps.
23. Carlini, N., et al. (2020). "Extracting Training Data from Large Language Models."
    arXiv:2012.07805. https://arxiv.org/abs/2012.07805
24. Karpathy, A. "Neural Networks: Zero to Hero" (video course), especially "Let's build GPT: from
    scratch, in code, spelled out." https://karpathy.ai/zero-to-hero.html
