# The Running System and Its Numbers

Every later doc in this primer takes its examples from one company and one product, so that a
number you meet in doc 12 can be traced back to where it came from. This doc introduces that
company, Mosswood, and derives every shared number in small, visible steps: how big its model is,
how many tokens it reads and writes each day, what that costs, how much GPU memory it needs, and how
many GPUs serve it.

Do not try to memorise these numbers. Read this doc once to see how each is built from simpler
ones, then come back to it when a later doc cites a figure. The skill this doc is really teaching is
the habit of **counting before you build**: almost every decision in this field becomes clear once
you have written the arithmetic down.

Some of the arithmetic uses ideas that later docs explain properly — the key-value cache, for
example, is doc 12's subject. Where that happens, this doc gives a one-sentence explanation and
names the doc that owns the idea.

---

## Why one running system

Abstract explanations of LLMs say things like "the KV cache can dominate memory at long context".
That sentence is true and nearly useless: it does not tell you whether *your* system has the
problem. A running system lets every claim be checked against real-looking numbers. When doc 12
says Mosswood's serving is limited by memory bandwidth, you will be able to see exactly which bytes
are being read, how many, and how long it takes.

Mosswood is fictional. Its model, however, has exactly the same shape as a real, published model —
Meta's Llama 2 7B [1] — so you can check the architecture arithmetic in this doc against a public
source. Its GPU is a real NVIDIA H100, with the published specifications [2].

---

## Mosswood — the company every example comes from

Mosswood sells **Mosswood Ledger**, accounting software for small businesses: invoicing, expense
tracking, bank reconciliation and payroll. It has **310,000 business customers**, mostly in the
United States, with a growing number of Spanish-speaking customers in the US and Mexico.

Its support team used to answer every question by email and chat. In 2025 Mosswood launched
**Mosswood Assist**, an assistant built into the product. A customer asks a question in plain
language; the assistant answers using three sources of information:

1. **The help centre.** About 14,000 articles explaining every feature. The assistant does not
   memorise these; it *retrieves* the few most relevant articles for each question and puts them
   into the prompt. That technique is called retrieval-augmented generation (doc 14).
2. **The customer's own records, through tools.** The assistant can call a small number of
   read-only functions — `get_invoice`, `list_payments`, `explain_charge`, `get_account_settings` —
   to look up the customer's data. It cannot change anything. Refunds and fee waivers must go to a
   human agent. Doc 15 explains how a model "calls" a function.
3. **The conversation so far.** Earlier messages in the same conversation.

The café owner's question in doc 00 — "Why was I charged a late fee on invoice 1042?" — is a
typical request: the assistant calls `get_invoice` for invoice 1042, calls `get_account_settings` to
read the late-fee rule, and writes an answer grounded in both.

```mermaid
flowchart LR
    U["Customer types a question"] --> O["Mosswood Assist\norchestrator"]
    O --> RET["Retrieve help articles\n35,259 chunks"]
    O --> TOOLS["Read-only tools\nget_invoice, list_payments,\nexplain_charge,\nget_account_settings"]
    RET --> PR["Build the prompt\nabout 3,600 tokens"]
    TOOLS --> PR
    PR --> RT{"Router"}
    RT -->|"routine questions"| M7["Moss-7B\nself-hosted\n8 H100 GPUs"]
    RT -->|"hard questions"| FR["Hosted frontier model\nvia API"]
    M7 --> ANS["Answer, about 250 tokens"]
    FR --> ANS
    ANS --> HUM{"Needs a refund\nor fee waiver?"}
    HUM -->|"yes"| AG["Hand off to\na human agent"]
    HUM -->|"no"| U
```

### Two models, and why

At launch, Mosswood sent every request to a large **hosted frontier model** — a top-tier model
offered by an AI provider through a paid API, priced per token. It worked well but was expensive
(this doc derives exactly how expensive below). In 2026 Mosswood added its own model, **Moss-7B**,
which it runs on its own rented GPUs. A small **router** sends routine questions to Moss-7B and
hard ones to the frontier model. Doc 12 and the companion study
[`../AISystemDesign/ModelTiering`](../AISystemDesign/ModelTiering/) discuss routing in depth.

Moss-7B is not trained from nothing. Mosswood took an openly available **base model** — one that
has been pretrained on general text but not taught to follow instructions — and an
**instruction-tuned** version of it, and fine-tuned the instruction-tuned version on Mosswood's own
support conversations (doc 11). Training a base model from scratch would cost far more than
Mosswood's whole AI budget, as the pretraining section below shows.

---

## Moss-7B: the shape of the model

A transformer language model is described by a handful of numbers. Here are Moss-7B's. Each term is
defined in the doc listed; for now, just notice how few numbers there are.

| Setting | Value | Meaning | Explained in |
|---|---|---|---|
| Vocabulary size | 32,000 | How many distinct tokens the model knows | Doc 03 |
| Model width, `d_model` | 4,096 | Length of the vector that represents each token inside the model | Doc 04 |
| Number of blocks (layers) | 32 | How many transformer blocks are stacked | Doc 06 |
| Attention heads | 32 | How many independent attention computations per block | Doc 06 |
| Head dimension | 128 | Width of each head; 32 heads × 128 = 4,096 | Doc 06 |
| Key-value heads | 32 | Every head has its own keys and values (no sharing) | Doc 12 |
| Feed-forward width | 11,008 | Width of the hidden layer inside each block's feed-forward network | Doc 06 |
| Context window | 4,096 tokens | Most tokens the model can consider at once | Doc 13 |
| Number format | bf16 | Each parameter stored in 2 bytes | Doc 09 |

These are exactly the published settings of Llama 2 7B [1].

### Counting the parameters

The model's size, "7B", is the number of learned numbers — **parameters** — it contains. You can
count them from the table above. Doc 06 explains what each piece does; here we only count.

**The embedding table.** One row of 4,096 numbers for each of the 32,000 tokens:

```
32,000 × 4,096 = 131,072,000 parameters
```

**One block's attention.** Attention uses four square matrices, each 4,096 × 4,096: one each to
make queries, keys and values, and one to combine the heads' outputs (doc 05 and doc 06):

```
4,096 × 4,096 = 16,777,216 per matrix
4 × 16,777,216 = 67,108,864 parameters
```

**One block's feed-forward network.** This model uses a variant called SwiGLU, which has three
matrices of size 4,096 × 11,008 rather than the original two (doc 06 explains why):

```
4,096 × 11,008 = 45,088,768 per matrix
3 × 45,088,768 = 135,266,304 parameters
```

**One block's normalisation layers.** Two normalisation steps per block, each with one learned
scale per vector entry (doc 06):

```
2 × 4,096 = 8,192 parameters
```

**One whole block:**

```
67,108,864 + 135,266,304 + 8,192 = 202,383,360 parameters
```

**All 32 blocks:**

```
32 × 202,383,360 = 6,476,267,520 parameters
```

**The final pieces.** One last normalisation (4,096 parameters), and the **output matrix** that
turns the final vector into 32,000 scores. In this model the output matrix is separate from the
embedding table (some models reuse one for both), so it adds another 32,000 × 4,096 = 131,072,000.

**Total:**

```
  131,072,000   embedding table
6,476,267,520   32 blocks
        4,096   final normalisation
  131,072,000   output matrix
-------------
6,738,415,616   parameters
```

So "7B" is really about 6.74 billion. Notice where they live: **96% are in the blocks**
(6,476,267,520 ÷ 6,738,415,616 = 0.961), and within each block, **two-thirds are in the
feed-forward network** (135,266,304 ÷ 202,383,360 = 0.668). Attention, the famous part, holds
about a third. That surprises most people, and it matters for fine-tuning (doc 11) and for
mixture-of-experts models (doc 18).

### How much memory the weights take

Each parameter is stored in a 16-bit number format called **bf16** ("brain floating point"), which
takes 2 bytes (doc 09 explains why not 4):

```
6,738,415,616 parameters × 2 bytes = 13,476,831,232 bytes ≈ 13.48 GB
```

(This primer uses GB to mean 10⁹ bytes, and GiB or MiB when it means powers of two.)

So just *holding* Moss-7B needs about 13.5 GB of GPU memory, before it has processed a single
token. Every later memory calculation starts from this number.

---

## Tokens: how Mosswood's text is measured

Models read **tokens**, not words. Moss-7B's tokenizer (doc 03) cuts English text into, on average,
**1.33 tokens per word** on Mosswood's conversations — that is, 3 words become about 4 tokens. On
Spanish conversations, Mosswood measured **1.85 tokens per word**, because the tokenizer's
vocabulary was built mostly from English text and has fewer whole Spanish words (doc 03, scenario
K-01). These two ratios are Mosswood's own measurements; your text will differ.

**18% of conversations are in Spanish.** That share comes back in case study CS-5.

---

## Traffic: how many times a day the model is called

Build the call rate from its parts.

**Conversations.** Mosswood Assist handles **42,000 conversations a day**.

**Turns.** An average conversation has **5 customer messages** (turns):

```
42,000 × 5 = 210,000 customer turns per day
```

**Model calls per turn.** A turn often needs more than one model call. If the model decides to call
a tool, the system runs the tool and calls the model again with the result (doc 15). Averaged over
all turns, Mosswood measured **1.6 model calls per turn**:

```
210,000 × 1.6 = 336,000 model calls per day
```

**Peak rate.** Traffic follows business hours. **80% of calls arrive in the 10 busiest hours** of
the day, and the single busiest hour carries **1.8 times** the average of those 10 hours:

```
336,000 × 0.80 = 268,800 calls in the busy 10 hours
10 hours × 3,600 seconds = 36,000 seconds
268,800 ÷ 36,000 = 7.47 calls per second on average in busy hours
7.47 × 1.8 = 13.44 calls per second at peak
```

Call it **13.4 model calls per second at peak**. That is a modest rate by web-service standards —
a single ordinary web server handles more. As you will see, each of those calls is vastly more
expensive than an ordinary web request.

---

## The prompt budget: what goes into one call

Every model call sends a prompt and receives a completion. Mosswood's average call looks like this:

| Part of the prompt | Tokens | Where it comes from |
|---|---|---|
| System prompt | 900 | Fixed instructions: who the assistant is, rules, tool descriptions (doc 13) |
| Retrieved help-centre text | 1,600 | 4 chunks × 400 tokens each (doc 14) |
| Conversation history | 800 | Earlier turns in this conversation |
| Tool results | 300 | Invoice and settings records returned by tools (doc 15) |
| **Total input** | **3,600** | |
| Output (the answer) | 250 | Average length of a reply |
| **Total per call** | **3,850** | |

Moss-7B's context window is **4,096 tokens**, and both input and output must fit inside it:

```
4,096 − 3,850 = 246 tokens of headroom
```

That headroom is thin. An average call fits, but a long conversation (more history) or a question
that retrieves long articles can overflow it. What happens then — and why it fails silently — is
scenario P-01 in doc 13 and part of case study CS-2.

---

## Tokens per day and what the API would cost

**Input tokens per day:**

```
336,000 calls × 3,600 tokens = 1,209,600,000 ≈ 1.21 billion input tokens
```

**Output tokens per day:**

```
336,000 calls × 250 tokens = 84,000,000 = 84 million output tokens
```

Hosted model APIs charge separately for input and output tokens, and output costs more (doc 12
explains why generating a token costs more than reading one). This primer assumes **illustrative
prices of $3 per million input tokens and $15 per million output tokens** for the frontier model.
Real prices vary widely by provider and model and fall over time; substitute your own.

```
Input:  1,209.6 million × $3  = $3,628.80 per day
Output:     84 million  × $15 = $1,260.00 per day
Total:                          $4,888.80 per day
× 30 days                     = $146,664 per month
```

If every call went to the frontier model, Mosswood Assist would cost about **$147,000 a month** in
model fees. Notice that **input is 74% of that bill** ($3,628.80 ÷ $4,888.80 = 0.742), even though
output tokens cost five times more each, because there are 14 times as many input tokens. This is
typical of retrieval-heavy assistants, and it is why trimming the prompt (doc 13) and prompt
caching (doc 13) matter more than shortening answers.

---

## The help centre: how much text retrieval searches

**Articles and words.** 14,000 articles, averaging 850 words:

```
14,000 × 850 = 11,900,000 words
11,900,000 × 1.33 tokens per word ≈ 15,870,000 tokens  (about 15.9 million)
```

(Using the exact ratio 4 ÷ 3 gives 15,866,667; the docs round to 15.9 million.)

**Chunks.** Retrieval works on **chunks** — passages short enough that several fit in a prompt
(doc 14). Mosswood cuts articles into chunks of 500 tokens, where each chunk overlaps the previous
one by 50 tokens so that a sentence cut at a boundary still appears whole in one of them. Each new
chunk therefore advances 450 tokens:

```
15,866,667 ÷ 450 ≈ 35,259 chunks
```

(The 400-token average in the prompt budget is lower than 500 because the last chunk of each
article is usually short, and because Mosswood trims each chunk's repeated header before inserting
it.)

**Embeddings.** Each chunk is turned into an **embedding** — a vector that captures its meaning
(doc 04) — of 1,024 numbers, each stored as a 4-byte float:

```
1,024 × 4 bytes = 4,096 bytes per chunk
35,259 × 4,096 bytes ≈ 144 MB
```

The whole searchable index is about **144 MB** — small enough to hold in the memory of one ordinary
server. Mosswood does not need a specialised vector database at this size; doc 14 explains when you
would.

---

## Serving Moss-7B: GPU memory and capacity

This section is the densest in the doc. Doc 12 explains each idea properly; here, follow the
arithmetic and take the explanations on trust for now.

### The GPU

Mosswood serves Moss-7B on **NVIDIA H100 SXM** GPUs [2]. Three published specifications matter:

| Specification | Value |
|---|---|
| Memory | 80 GB |
| Memory bandwidth (how fast the GPU reads its own memory) | 3.35 TB/s |
| bf16 arithmetic speed (dense) | 989 TFLOPS, i.e. 989 × 10¹² operations per second |

### Generating one token at a time is limited by reading memory

To generate one token, the GPU must read every one of the model's 13.48 GB of weights from memory
(doc 12 explains why). At 3.35 TB/s:

```
13,476,831,232 bytes ÷ 3,350,000,000,000 bytes/s = 0.00402 s ≈ 4.0 ms per token
1 ÷ 0.00402 ≈ 249 tokens per second
```

So serving **one** conversation at a time, Moss-7B can produce at most about 249 tokens per second
— and the GPU's arithmetic units are almost idle while it waits for memory. The fix is
**batching**: generate the next token for many conversations in the same pass, so that one read of
the weights serves all of them (doc 12) [9][10]. How large a batch fits depends on the next number.

### The key-value cache

When the model generates token number 3,601, it needs information computed from all 3,600 earlier
tokens. Recomputing that for every new token would be enormously wasteful, so the server keeps it
in GPU memory: for every token, in every block, it stores two vectors called the **key** and the
**value** (doc 05 explains what they are). This store is the **key-value cache**, or KV cache
(doc 12).

**Bytes per token:**

```
2 vectors (key and value)
× 32 blocks
× 4,096 numbers per vector (32 heads × 128)
× 2 bytes per number
= 524,288 bytes = 0.5 MiB per token
```

**Bytes per conversation**, for a full average call of 3,850 tokens:

```
3,850 × 524,288 bytes = 2,018,508,800 bytes ≈ 2.02 GB  (exactly 1,925 MiB)
```

Each conversation in flight needs about **2 GB of cache** — about one-seventh of the whole model's
weights — for the duration of its call.

### How many conversations fit on one GPU

```
80 GB total memory
− 13.48 GB weights
−  4 GB working memory for intermediate results and the serving software (an estimate)
= 62.52 GB free for the KV cache

62.52 GB ÷ 2.02 GB per conversation = 30.97 → 30 conversations at once
```

### How fast one GPU generates with a full batch

Each generation step now reads the weights once, plus the KV cache of all 30 conversations:

```
13.48 GB weights + 30 × 2.02 GB cache = 74.03 GB read per step
74.03 GB ÷ 3,350 GB/s = 0.0221 s = 22.1 ms per step
```

Each step produces one token for each of the 30 conversations:

```
30 tokens ÷ 0.0221 s ≈ 1,357 tokens per second per GPU
```

That is an **ideal upper bound** — it assumes the GPU reads memory at full speed and nothing else
slows it down. Real serving software typically achieves perhaps **60%** of such a bound under
realistic, uneven traffic, so plan on:

```
1,357 × 0.60 ≈ 814 tokens per second per GPU
```

Notice something important in the 74.03 GB: **the cache (60.55 GB) is now four and a half times
larger than the weights**. At long contexts, reading the KV cache, not the model, dominates. Doc 12
builds on this observation.

### What peak traffic demands

Mosswood sizes Moss-7B's fleet to carry **all** traffic, not just the routine share, so that it can
take over if the frontier API has an outage.

**Output tokens (decoding) at peak:**

```
13.44 calls/s × 250 output tokens = 3,360 tokens per second
3,360 ÷ 814 tokens/s per GPU = 4.13 GPUs
```

**Reading the prompt (prefill) at peak.** Before generating, the model processes all 3,600 prompt
tokens. This phase, called **prefill**, processes tokens in parallel and is limited by arithmetic
rather than memory (doc 12). A forward pass costs about **2 operations per parameter per token**
(one multiply and one add; doc 09 derives this):

```
13.44 calls/s × 3,600 tokens = 48,384 prompt tokens per second
2 × 6,738,415,616 = 13,476,831,232 operations per token ≈ 1.35 × 10¹⁰
48,384 × 1.35 × 10¹⁰ ≈ 6.52 × 10¹⁴ operations per second
```

At a realistic **50%** of the H100's 989 TFLOPS (about 494.5 × 10¹² per second):

```
6.52 × 10¹⁴ ÷ 4.945 × 10¹⁴ ≈ 1.32 GPUs
```

**Total:**

```
4.13 GPUs for decoding + 1.32 GPUs for prefill ≈ 5.45 GPUs
```

Mosswood provisions **8 H100 GPUs** — one standard 8-GPU server — running eight independent copies
of the model. The 47% headroom (8 ÷ 5.45 = 1.47) absorbs traffic spikes, a failed GPU, and the
uneven mix of long and short requests.

### The same model with shared key-value heads

Many newer models use **grouped-query attention** (GQA), in which several attention heads share one
set of keys and values (doc 12). If Moss-7B had 8 key-value heads instead of 32, the cache would be
four times smaller:

```
2 × 32 blocks × (8 heads × 128) × 2 bytes = 131,072 bytes = 128 KiB per token
3,850 × 131,072 = 504,627,200 bytes ≈ 0.505 GB per conversation
62.52 GB ÷ 0.505 GB = 123 conversations at once
13.48 + 123 × 0.505 = 75.55 GB per step → 22.6 ms per step
123 ÷ 0.0226 s ≈ 5,454 tokens per second (ideal), ≈ 3,272 at 60%
3,360 ÷ 3,272 = 1.03 GPUs for decoding + 1.32 for prefill ≈ 2.35 GPUs
```

The same traffic would need about **4 GPUs instead of 8**. A single architectural choice — sharing
keys and values between heads — halves the serving fleet. Moss-7B's next version will be based on a
GQA model; doc 12 explains why the change costs very little quality [8].

### What self-hosting costs

At an **illustrative rental price of $2.50 per H100 per hour**, running 8 GPUs continuously:

```
8 GPUs × $2.50 × 730 hours per month = $14,600 per month
```

Compare the $146,664 per month to send everything to the frontier API. Moss-7B is far less capable
than a frontier model, so the comparison is not like-for-like. Mosswood's router sends **80% of
calls to Moss-7B** and **20% to the frontier model**:

```
Frontier API: 20% × $146,664 = $29,333 per month
Moss-7B fleet:                  $14,600 per month
Total:                          $43,933 per month
```

That is 30% of the all-frontier cost (43,933 ÷ 146,664 = 0.30). (Hard questions tend to have longer
prompts, so the real frontier share of the bill would be somewhat higher than 20%; the docs use the
simple figure.) Whether the 7B model is good enough for that 80% is not a matter of opinion — it is
measured on the evaluation set described at the end of this doc.

---

## The base model's pretraining: what Mosswood did not have to pay for

Mosswood fine-tunes an existing model. It is worth knowing what producing that model cost, both
for perspective and because the same arithmetic appears in doc 09.

The base model was pretrained on **2.0 trillion tokens** [1]. A widely used rule of thumb says
training costs about **6 operations per parameter per training token** — 2 for the forward pass
and about 4 for the backward pass that computes how to adjust each weight [3]. Doc 09 explains
where the 6 comes from:

```
6 × 6,738,415,616 parameters × 2.0 × 10¹² tokens ≈ 8.09 × 10²² operations
```

On H100s achieving **40%** of peak speed — typical for large training runs — each GPU delivers
989 × 10¹² × 0.40 ≈ 3.96 × 10¹⁴ operations per second:

```
8.09 × 10²² ÷ 3.96 × 10¹⁴ ≈ 2.04 × 10⁸ GPU-seconds
2.04 × 10⁸ ÷ 3,600 ≈ 56,800 H100-hours
56,800 × $2.50 ≈ $142,000 in GPU rental
```

**Check against the published figure.** Meta reports that Llama 2 7B took **184,320 GPU-hours** on
A100 GPUs [1], an older chip with a peak bf16 speed of 312 TFLOPS [11]. Dividing the operation count by
those hours gives the speed actually achieved:

```
8.09 × 10²² ÷ (184,320 × 3,600 s) ≈ 1.22 × 10¹⁴ operations per second
1.22 × 10¹⁴ ÷ 312 × 10¹² ≈ 0.39  →  39% of peak
```

The 6-operations rule and a 40% utilisation assumption reproduce Meta's figure almost exactly. The
$142,000 is only the final training run; the experiments, failed runs, data preparation and staff
behind a released model cost many times more.

**Was 2 trillion tokens the "right" amount?** Research by Hoffmann and colleagues (the "Chinchilla"
paper) found that, for a fixed training budget, the best model comes from about **20 training
tokens per parameter** [4]:

```
20 × 6,738,415,616 ≈ 135 billion tokens
2.0 trillion ÷ 135 billion ≈ 15 times more than that
```

The base model was trained on roughly fifteen times the "compute-optimal" amount of data. That was
deliberate: a smaller model trained longer is cheaper to *serve*, and serving cost is paid on every
request forever. Doc 09 explains this trade-off.

---

## Fine-tuning Moss-7B: data, compute and memory

**Data.** Mosswood's support team curated **18,000 past conversations** with good answers,
averaging **1,100 tokens** each, and trained on them for **3 epochs** (an epoch is one pass through
the whole dataset; doc 02):

```
18,000 × 1,100 × 3 = 59,400,000 training tokens
```

**Compute**, by the same 6-operations rule:

```
6 × 6,738,415,616 × 59,400,000 ≈ 2.40 × 10¹⁸ operations
2.40 × 10¹⁸ ÷ 3.96 × 10¹⁴ per second ≈ 6,070 seconds ≈ 1.7 H100-hours
```

Compute is not the problem: under two hours on one GPU. **Memory is.**

**Full fine-tuning memory.** Updating every weight with the standard AdamW optimiser in mixed
precision needs about **16 bytes per parameter**: 2 for the bf16 weights, 2 for their gradients,
4 for a full-precision master copy of the weights, and 4 + 4 for the optimiser's two running
averages [5] (doc 11 explains each):

```
6,738,415,616 × 16 bytes ≈ 107.8 GB
```

That does not fit on one 80 GB GPU, before even counting the intermediate results of the forward
pass. Full fine-tuning would need several GPUs and software to split the model across them.
Scenario F-04 in doc 11 is this failure.

**LoRA instead.** **LoRA** (low-rank adaptation) freezes the original weights and trains small
extra matrices alongside some of them [6]. Mosswood adds LoRA matrices of **rank 16** to the four
attention matrices in every block. For each 4,096 × 4,096 matrix, LoRA adds two thin matrices of
4,096 × 16 and 16 × 4,096 (doc 11 derives why this works):

```
16 × (4,096 + 4,096) = 131,072 trainable parameters per matrix
× 4 matrices per block × 32 blocks = 16,777,216 trainable parameters
16,777,216 ÷ 6,738,415,616 = 0.25% of the model
```

Only those 16.8 million parameters need gradients and optimiser state:

```
16,777,216 × 16 bytes ≈ 268 MB
```

Training memory becomes 13.48 GB of frozen weights, plus 268 MB, plus intermediate results — it
fits comfortably on one GPU.

**QLoRA**, a further variant, stores the frozen weights in 4 bits (half a byte) each [7]:

```
6,738,415,616 × 0.5 bytes ≈ 3.37 GB
```

That brings the frozen model under 4 GB, small enough to fine-tune on a single consumer graphics
card. Doc 11 covers what that compression costs in quality.

---

## The evaluation set

Mosswood keeps an **evaluation set** of **600 real customer questions**, each with a reference
answer written or approved by a senior support agent: **450 in English and 150 in Spanish**. Every
prompt change, every fine-tune and every model change is scored against it before release. Doc 16
explains how the set is built and graded; docs 11, 13 and 20 use it.

---

## The reference table

| Quantity | Value | Derived from |
|---|---|---|
| Business customers | 310,000 | Given |
| Conversations per day | 42,000 | Given |
| Customer turns per conversation | 5 | Given |
| Model calls per turn | 1.6 | Measured |
| Model calls per day | 336,000 | 42,000 × 5 × 1.6 |
| Peak model calls per second | 13.44 | 336,000 × 0.8 ÷ 36,000 × 1.8 |
| Share of conversations in Spanish | 18% | Measured |
| Tokens per word, English / Spanish | 1.33 / 1.85 | Measured |
| Input tokens per call | 3,600 | 900 + 1,600 + 800 + 300 |
| Output tokens per call | 250 | Measured |
| Context window | 4,096 | Model setting |
| Headroom per average call | 246 tokens | 4,096 − 3,850 |
| Input / output tokens per day | 1.21 billion / 84 million | × 336,000 |
| Illustrative API prices | $3 / $15 per million input / output tokens | Assumed |
| All-frontier API cost | $4,888.80 per day, $146,664 per month | |
| Help-centre articles / words / tokens | 14,000 / 11.9 million / 15.9 million | × 850, × 1.33 |
| Chunks | 35,259 | 15,866,667 ÷ 450 |
| Embedding index | 144 MB | 35,259 × 1,024 × 4 bytes |
| Moss-7B parameters | 6,738,415,616 | Counted above |
| Weights in bf16 | 13.48 GB | × 2 bytes |
| KV cache per token | 524,288 bytes (0.5 MiB) | 2 × 32 × 4,096 × 2 |
| KV cache per average call | 2.02 GB | × 3,850 |
| Conversations per GPU | 30 | 62.52 GB ÷ 2.02 GB |
| Single-stream speed | 249 tokens/s | 3.35 TB/s ÷ 13.48 GB |
| Full-batch speed per GPU | 1,357 ideal, 814 planned tokens/s | 30 ÷ 22.1 ms, × 0.6 |
| Peak decode / prefill demand | 3,360 / 48,384 tokens/s | × 250, × 3,600 |
| GPUs needed / provisioned | 5.45 / 8 | 4.13 + 1.32 |
| With 8 key-value heads (GQA) | 123 conversations, about 4 GPUs | Above |
| Illustrative GPU price | $2.50 per H100-hour | Assumed |
| Self-hosted fleet cost | $14,600 per month | 8 × $2.50 × 730 |
| Routed cost (80% Moss-7B) | $43,933 per month | $29,333 + $14,600 |
| Base model pretraining | 2.0 trillion tokens, 8.09 × 10²² operations, ≈ 56,800 H100-hours | 6ND |
| Chinchilla-optimal tokens | 135 billion | 20 × parameters |
| Fine-tuning data | 18,000 conversations, 59.4 million tokens | × 1,100 × 3 |
| Fine-tuning compute | 1.7 H100-hours | 6ND |
| Full fine-tuning memory | 107.8 GB | × 16 bytes |
| LoRA rank-16 parameters | 16,777,216 (0.25%) | 131,072 × 4 × 32 |
| QLoRA frozen weights | 3.37 GB | × 0.5 bytes |
| Evaluation set | 600 questions (450 English, 150 Spanish) | Given |

---

## The assumptions most likely to be wrong

Every derivation above rests on assumptions. These are the ones most worth re-checking for your own
system, because the results are most sensitive to them.

1. **The 60% realistic serving efficiency.** It depends heavily on the serving software, the mix of
   request lengths, and how bursty traffic is. Measure it with a load test (doc 12).
2. **Average lengths.** Averages hide long tails. A few conversations with 3,000 tokens of history
   use far more cache than the average suggests, and they are exactly the ones that overflow the
   context window (doc 13, scenario P-01).
3. **Prices.** Per-token and per-GPU-hour prices have fallen repeatedly. The ratio between
   self-hosting and API cost can swing in either direction within a year.
4. **Tokens per word.** Measured on Mosswood's text with Moss-7B's tokenizer. A different tokenizer
   or a different language mix changes every token-based number in this doc (doc 03).
5. **The 6-operations rule.** It ignores the cost of attention itself, which grows with context
   length. At 4,096 tokens and this model's width the error is small; at much longer contexts it is
   not (doc 09).

---

## What to take away

1. **Count before you build.** Parameters, bytes per parameter, tokens per call, calls per second,
   bytes of cache per token: with these five numbers you can size almost any LLM deployment.
2. **Moss-7B has 6,738,415,616 parameters, 96% of them in its 32 blocks and two-thirds of each
   block in the feed-forward network.** It needs 13.48 GB just to hold its weights.
3. **Input tokens dominate the bill** in a retrieval-heavy assistant — 74% of Mosswood's
   frontier-API cost — so prompt size matters more than answer length.
4. **Generating text is limited by memory reads, not arithmetic.** One conversation at a time tops
   out near 249 tokens per second; batching 30 conversations raises one GPU to about 1,357.
5. **At long contexts, the key-value cache outweighs the model.** Each Mosswood call holds 2 GB of
   cache, and sharing key-value heads (GQA) would halve the GPU fleet.
6. **Fine-tuning is cheap in compute and expensive in memory.** Under two GPU-hours, but full
   fine-tuning needs 108 GB; LoRA trains 0.25% of the parameters and fits on one GPU.
7. **Pretraining is a different scale altogether**: about 57,000 GPU-hours for the final run alone,
   which is why almost every company starts from someone else's base model.

Next: [02-neural-networks-refresher-for-engineers.md](02-neural-networks-refresher-for-engineers.md),
which rebuilds the neural-network ideas the rest of the primer depends on.

---

## Sources and further reading

**Good first read for a beginner:** [9] walks through exactly this kind of memory and speed
arithmetic for transformer inference, in more depth than this doc.

1. Touvron, H., et al. (2023). "Llama 2: Open Foundation and Fine-Tuned Chat Models."
   arXiv:2307.09288. https://arxiv.org/abs/2307.09288 — source of the 7B architecture settings, the
   2.0-trillion-token training set, the 4,096-token context and the 184,320 A100 GPU-hours.
2. NVIDIA. "NVIDIA H100 Tensor Core GPU" product page and datasheet (H100 SXM: 80 GB HBM3,
   3.35 TB/s, 989 TFLOPS bf16 dense). https://www.nvidia.com/en-us/data-center/h100/
3. Kaplan, J., et al. (2020). "Scaling Laws for Neural Language Models." arXiv:2001.08361.
   https://arxiv.org/abs/2001.08361 — section 2.1 derives the approximately 6N operations per
   training token.
4. Hoffmann, J., et al. (2022). "Training Compute-Optimal Large Language Models."
   arXiv:2203.15556. https://arxiv.org/abs/2203.15556 — the "Chinchilla" result of about 20 tokens
   per parameter.
5. Rajbhandari, S., Rasley, J., Ruwase, O., & He, Y. (2019). "ZeRO: Memory Optimizations Toward
   Training Trillion Parameter Models." arXiv:1910.02054. https://arxiv.org/abs/1910.02054 — the
   16-bytes-per-parameter accounting for mixed-precision Adam training.
6. Hu, E. J., et al. (2021). "LoRA: Low-Rank Adaptation of Large Language Models."
   arXiv:2106.09685. https://arxiv.org/abs/2106.09685
7. Dettmers, T., Pagnoni, A., Holtzman, A., & Zettlemoyer, L. (2023). "QLoRA: Efficient Finetuning
   of Quantized LLMs." arXiv:2305.14314. https://arxiv.org/abs/2305.14314
8. Ainslie, J., et al. (2023). "GQA: Training Generalized Multi-Query Transformer Models from
   Multi-Head Checkpoints." arXiv:2305.13245. https://arxiv.org/abs/2305.13245
9. Chen, C. (kipply) (2022). "Transformer Inference Arithmetic."
   https://kipp.ly/transformer-inference-arithmetic/
10. Pope, R., et al. (2022). "Efficiently Scaling Transformer Inference." arXiv:2211.05102.
    https://arxiv.org/abs/2211.05102
11. NVIDIA. "NVIDIA A100 Tensor Core GPU" product page (312 TFLOPS bf16 dense).
    https://www.nvidia.com/en-us/data-center/a100/
