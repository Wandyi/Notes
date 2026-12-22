# Inference and Serving

This doc explains what happens when a trained model answers requests at scale, and why serving an
LLM behaves so differently from serving an ordinary web service. It splits every request into two
phases that stress the GPU in opposite ways, derives why generating text is limited by how fast the
GPU can read its own memory rather than by arithmetic, builds the key-value cache from first
principles, and then walks through the techniques that every modern serving system uses —
continuous batching, paged memory, shared key-value heads, quantisation and speculative decoding —
each with Mosswood's numbers showing exactly what it buys. It ends with latency metrics, capacity
planning, the hosted-versus-self-hosted decision, and four failure scenarios.

Doc 01 already did much of the arithmetic for Moss-7B. This doc explains *why* that arithmetic is
right, and what to do with it.

---

## Start with one request's timeline

The café owner from doc 00 asks about invoice 1042. Ignore retrieval and tools for a moment (docs 14
and 15) and look only at the model call. Mosswood's orchestrator sends Moss-7B a 3,600-token prompt
and gets back a 250-token answer. Inside the serving system, that call has a shape you will see in
every LLM system:

1. **Wait in a queue** until the server has room for another conversation. At quiet times this is
   zero.
2. **Read the whole prompt** in one go. For 3,600 tokens on one H100 this takes about 98
   milliseconds (derived below). Nothing is shown to the user yet.
3. **The first token appears.** The time from sending the request to seeing this token is the
   **time to first token** (TTFT).
4. **Generate the remaining 249 tokens one at a time**, each taking one trip through the whole
   model. At a full batch this is about 22 milliseconds per token (doc 01), so the answer streams
   out over roughly five and a half seconds.

```mermaid
sequenceDiagram
    participant O as Orchestrator
    participant Q as Server queue
    participant G as GPU running Moss-7B
    O->>Q: prompt of 3,600 tokens
    Q->>G: admitted when a slot is free
    Note over G: Prefill, all 3,600 tokens at once, about 98 ms
    G-->>O: token 1, the time to first token
    Note over G: Decode, one token per step, about 22 ms each
    G-->>O: token 2
    G-->>O: token 3 and onward, streamed
    G-->>O: token 250, then end of answer
```

The two phases in the middle — reading the prompt and generating the answer — are called
**prefill** and **decode**. They do the same mathematics, but they use the GPU in completely
different ways, and almost every serving technique in this doc exists because of that difference.

---

## Prefill and decode use the GPU in opposite ways

### Prefill processes many tokens in one pass

During **prefill**, the model already knows all 3,600 prompt tokens. Nothing about token 2,000
depends on what the model will *generate*; it depends only on tokens that are already present. So
the GPU can push all 3,600 tokens through each block at the same time.

Recall from doc 02 that a layer multiplies its input by a weight matrix. With one token, the input
is a single vector of 4,096 numbers. With 3,600 tokens, the input is a matrix with 3,600 rows. The
GPU loads each weight from memory **once** and uses it 3,600 times — once for each row. That is
exactly the kind of work GPUs are designed for: lots of arithmetic for each byte fetched.

### Decode processes one token per pass

During **decode**, the model must produce token 3,601 before it can know what token 3,602 should be
conditioned on. So each step processes **one new token** per conversation. The input to each layer
is a single vector, and the GPU must still fetch *every* weight of that layer from memory to
multiply it by that one vector. Each weight is fetched and used once.

Across the whole model, that means one decode step reads all 13.48 GB of weights to produce one
token. Doc 01 did this division:

```
13,476,831,232 bytes ÷ 3,350,000,000,000 bytes per second = 0.00402 s ≈ 4.0 ms per token
1 ÷ 0.00402 s ≈ 249 tokens per second
```

At 249 tokens per second, the H100's arithmetic units are almost entirely idle, waiting for data.
The next section makes "almost entirely" precise.

---

## Arithmetic intensity: why decoding wastes most of the GPU

### Two speeds, one ratio

A GPU has two speeds that matter:

- **How fast it computes.** The H100 does 989 × 10¹² bf16 operations per second [4].
- **How fast it reads memory.** The H100 reads 3.35 × 10¹² bytes per second from its main memory,
  called **HBM** (high-bandwidth memory) [4].

Divide the first by the second:

```
989 × 10¹² operations per second ÷ 3.35 × 10¹² bytes per second ≈ 295 operations per byte
```

This ratio says: **to keep the arithmetic units busy, a piece of work must do at least about 295
operations for every byte it reads from memory.** If it does fewer, the GPU spends its time waiting
for memory, and its speed is set by memory bandwidth. If it does more, the GPU is limited by
arithmetic.

The number of operations a piece of work does per byte it reads is called its **arithmetic
intensity**. This way of reasoning — compare a workload's arithmetic intensity to the hardware's
operations-per-byte ratio to see which limit you hit — is called the **roofline model** [3]. Work
below the ratio is **memory-bound**; work above it is **compute-bound**.

### Decoding one conversation: about 1 operation per byte

For each parameter, a forward pass does about **2 operations** per token: one multiplication and
one addition (doc 01). Each parameter is **2 bytes** in bf16. So decoding one token for one
conversation does:

```
2 × 6,738,415,616 operations ÷ (2 × 6,738,415,616 bytes) = 1 operation per byte
```

One operation per byte, on hardware that needs 295 to stay busy. The fraction of the arithmetic
units actually used:

```
3.35 × 10¹² operations per second achievable ÷ 989 × 10¹² available ≈ 0.0034 = 0.34%
```

Decoding a single conversation uses about a third of one percent of the GPU's arithmetic. Chen's
"Transformer Inference Arithmetic" walks through this same reasoning in more detail [2].

### Prefill: about 3,600 operations per byte

In prefill, each weight is read once and used for all 3,600 tokens:

```
2 × 6,738,415,616 × 3,600 operations ÷ (2 × 6,738,415,616 bytes) = 3,600 operations per byte
```

That is far above 295, so prefill is compute-bound. Its time is set by arithmetic. Doc 01 assumes a
realistic 50% of peak, 494.5 × 10¹² operations per second:

```
3,600 tokens × 13,476,831,232 operations per token = 4.85 × 10¹³ operations
4.85 × 10¹³ ÷ 4.945 × 10¹⁴ per second ≈ 0.098 s = 98 ms
```

That is the 98 milliseconds in the timeline above. Pope and colleagues work through this same
prefill-versus-decode analysis for much larger models spread over many chips [1].

### Batching raises decode's intensity

If the server decodes **b** conversations in the same step, it reads each weight once and uses it b
times, so the intensity of the weight reads becomes b operations per byte:

| Conversations per step | Operations per byte of weights | Limited by |
|---|---|---|
| 1 | 1 | memory |
| 8 | 8 | memory |
| 30 | 30 | memory |
| 295 | 295 | the crossover |

This is the single most important fact about LLM serving: **decoding is cheap to batch.** Adding a
second conversation to a decode step costs almost nothing extra in weight reads. That is why doc
01's full batch of 30 conversations produces about 1,357 tokens per second, not 249.

But notice the catch, which doc 01 already showed. Each conversation also has its own **key-value
cache** (explained in the next section), and that cache is *not* shared between conversations. Every
step must read every conversation's cache. Those reads have an intensity of only about 1 operation
per byte no matter how large the batch is. At Mosswood's context lengths, 30 conversations' caches
(60.55 GB) outweigh the weights (13.48 GB) four and a half times. Batching amortises the weights,
but not the cache. That is why the cache is the next thing to understand.

```mermaid
flowchart LR
    R["A request"] --> P["Prefill\nall prompt tokens at once\nabout 3,600 operations per byte\ncompute-bound"]
    P --> D["Decode\none token per step\nabout 1 operation per byte\nper conversation\nmemory-bound"]
    D --> B["Batching shares\nweight reads across\nconversations"]
    D --> K["Each conversation's\nkey-value cache\nmust still be read\nseparately"]
```

---

## The key-value cache, from first principles

### What attention needs from earlier tokens

Doc 05 explains attention in full. The one fact you need here: when the model processes a token, in
every block it computes three vectors from that token — a **query**, a **key** and a **value**. The
token's query is compared against the keys of every earlier token to decide how much to attend to
each, and the result is a weighted mix of those tokens' values.

So to process token 3,601, every block needs the keys and values of tokens 1 to 3,600.

### The naive approach: recompute everything every step

Without any cache, generating each new token means running the whole sequence so far through the
model again, just to recover those keys and values. Count the token-passes for Mosswood's average
call. The first generated token needs a pass over 3,601 positions, the next over 3,602, and so on,
up to 3,850:

```
3,601 + 3,602 + … + 3,850 = 250 × (3,601 + 3,850) ÷ 2 = 931,375 token-passes
```

### The cached approach: compute each key and value once

A token's key and value in a given block depend only on that token and the tokens before it, and
those never change once written. So compute them once and keep them. Prefill computes and stores
the keys and values of all 3,600 prompt tokens. Each decode step computes them for just the one new
token, adds them to the store, and reads the rest:

```
3,600 (prefill) + 250 (one per decode step) = 3,850 token-passes
931,375 ÷ 3,850 ≈ 242 times less work
```

This store is the **key-value cache** (KV cache). Every serving system uses one.

Why keys and values but not queries? A token's query is only ever used *while that token is being
processed*, to look back at earlier tokens. Once token 3,601 is done, no later token ever needs its
query again. Later tokens do need its key (to compare against) and its value (to mix in).

### How big the cache is

Doc 01 derived it. For each token, in each of 32 blocks, the model stores one key vector and one
value vector of 4,096 numbers each, at 2 bytes per number:

```
2 vectors × 32 blocks × 4,096 numbers × 2 bytes = 524,288 bytes = 0.5 MiB per token
3,850 tokens × 524,288 bytes = 2,018,508,800 bytes ≈ 2.02 GB per average call
```

Three properties of the cache drive everything that follows:

1. **It grows during the call.** It starts at 3,600 tokens' worth after prefill and grows by one
   token per decode step. The server cannot know in advance how long the answer will be.
2. **It belongs to one conversation.** It cannot be shared with other conversations, except for
   identical prefixes (covered under paged memory below).
3. **It must be read in full at every decode step.** Each new token attends to every earlier one.

The trade is memory for compute: the cache turns 242 times the work into about 2 GB of GPU memory
per conversation. Running out of that memory is scenario S-02.

---

## Batching: static batches waste slots, continuous batching fills them

### Static batching

The simplest way to batch is to collect a group of requests, run them together until all have
finished, then start the next group. This is **static batching**.

Suppose a batch of four Mosswood calls produces answers of 40, 120, 250 and 600 tokens. The batch
runs for 600 decode steps, because it waits for the longest answer. Count the slots:

```
Slots occupied: 4 conversations × 600 steps = 2,400 slot-steps
Useful work:    40 + 120 + 250 + 600       = 1,010 slot-steps
Utilisation:    1,010 ÷ 2,400              ≈ 42%
```

More than half the batch's capacity is spent on conversations that have already finished. Worse,
a new request that arrives at step 41 must wait up to 559 more steps for the batch to end before it
can even start — its time to first token balloons.

### Continuous batching

The fix, introduced by the Orca system in 2022, is to make scheduling decisions **every decode
step** instead of every batch [5]. When a conversation finishes, its slot is given to a waiting
request at the very next step; the new request's prefill is slotted in, and it joins the running
batch. This is called **continuous batching** (or iteration-level scheduling).

```mermaid
flowchart TD
    S["Every decode step"] --> F{"Did any conversation\nfinish this step?"}
    F -->|"yes"| E["Free its slot and\nits cache memory"]
    F -->|"no"| W
    E --> W{"Is a request waiting\nand is there memory?"}
    W -->|"yes"| A["Admit it, run its prefill,\nadd it to the batch"]
    W -->|"no"| R["Run the next decode step\nfor every active conversation"]
    A --> R
    R --> S
```

With continuous batching, utilisation stays near 100% under steady load, and a new request waits
at most for a free slot, not for a whole batch to drain. Every serious serving system now does
this.

---

## Paged attention: managing cache memory like an operating system

### The fragmentation problem

Continuous batching admits a conversation whose final length is unknown. The early approach was to
**reserve** a contiguous block of cache memory for the maximum possible length when the
conversation starts.

For Moss-7B the cost is modest, because its maximum context (4,096) is close to its average call
(3,850):

```
4,096 tokens × 524,288 bytes = 2.15 GB reserved per conversation
62.52 GB ÷ 2.15 GB = 29 conversations, instead of 30
```

But consider a model with a 32,768-token context serving the same 3,850-token calls:

```
32,768 × 524,288 bytes = 17.18 GB reserved per conversation
62.52 GB ÷ 17.18 GB = 3 conversations, instead of 30
```

Nine-tenths of the memory sits reserved and empty. Kwon and colleagues measured that systems built
this way used only 20–40% of their cache memory for actual tokens [6].

### Pages

Their system, **vLLM**, borrowed the idea of virtual memory from operating systems [6]. The cache is
divided into small fixed-size **blocks** (pages) — for example, 16 tokens each. For Moss-7B one
block holds:

```
16 tokens × 524,288 bytes = 8 MiB
```

A conversation is given blocks one at a time as it grows, and a small table maps its positions to
whichever blocks it was given, wherever they sit in memory. The attention computation reads through
that table. This technique is **PagedAttention**. The most a conversation can waste is the unused
part of its last block — at most 15 tokens. Doc 01's figure of 30 conversations per GPU quietly
assumes this kind of near-perfect packing.

### Sharing identical prefixes

Pages give a second benefit. Every Mosswood call starts with the same 900-token system prompt
(doc 13). Its keys and values are identical in every conversation, because the cache for a token
depends only on that token and the tokens before it. With pages, many conversations can point at
the same physical blocks for that shared prefix [6].

Work out what that saves on one GPU (introduced here):

```
Shared prefix:          900 × 524,288 bytes   ≈ 0.47 GB, stored once
Unique part per call:   2,950 × 524,288 bytes ≈ 1.55 GB
(62.52 − 0.47) GB ÷ 1.55 GB ≈ 40 conversations, instead of 30
```

A one-third increase in batch size, for free, because the system prompt comes first and never
changes. This is the server-side half of **prompt caching**; doc 13 covers the API-pricing half.
It only works if the shared text is an exact prefix — put anything that varies per user *after* the
fixed instructions.

---

## Sharing key-value heads: multi-query and grouped-query attention

Moss-7B has 32 attention heads, and each has its own keys and values (doc 06 explains heads). That
is why each token's cache holds 32 × 128 = 4,096 numbers per vector.

In 2019 Shazeer proposed **multi-query attention** (MQA): keep 32 query heads, but give them all a
*single* shared key head and value head [7]. The cache shrinks 32 times. The cost is some loss of
quality and occasional training instability.

**Grouped-query attention** (GQA) is the middle ground: the query heads are divided into groups,
and each group shares one key head and one value head [8]. With 8 key-value heads, every 4 query
heads share one. Ainslie and colleagues showed that GQA reaches quality close to full multi-head
attention while keeping most of MQA's speed, and that an existing model can be converted to GQA
with a small amount of further training [8].

Doc 01 did the arithmetic for Moss-7B with 8 key-value heads:

```
2 × 32 blocks × (8 × 128) × 2 bytes = 131,072 bytes = 128 KiB per token  (4 times smaller)
3,850 × 131,072 = 0.505 GB per conversation
62.52 GB ÷ 0.505 GB = 123 conversations per GPU, instead of 30
GPUs for Mosswood's peak: about 4, instead of 8
```

Most open models released since 2023 use GQA for exactly this reason. When you choose a model to
self-host, its number of key-value heads matters as much to your serving bill as its parameter
count.

---

## FlashAttention: computing attention without writing the big matrix

Attention compares every token's query with every earlier token's key, producing a grid of scores
with one entry per pair of tokens (doc 05). For a 3,600-token prompt, in one head of one block:

```
3,600 × 3,600 = 12,960,000 scores × 2 bytes ≈ 25.9 MB
× 32 heads ≈ 829 MB per block
```

A straightforward implementation writes this grid to HBM, reads it back to apply softmax, writes the
result, and reads it again to mix the values. All that traffic is to slow main memory.

A GPU also has a small amount of very fast on-chip memory (called SRAM, a few tens of megabytes in
total across the chip). **FlashAttention** splits the computation into tiles small enough to fit in
that fast memory, computes softmax piece by piece using a running maximum and running sum, and never
writes the full grid to HBM at all [9]. The result is mathematically identical — it is not an
approximation — and much faster, with memory that grows linearly with sequence length instead of
with its square. FlashAttention-2 improved the work division further [10].

You will rarely call FlashAttention yourself; serving and training libraries use it underneath. The
lesson to remember is the pattern: **on a GPU, avoiding trips to main memory often matters more
than reducing arithmetic.**

---

## Quantisation: fewer bits per number

### What it is

**Quantisation** means storing numbers with fewer bits. Instead of each weight taking 16 bits
(2 bytes) in bf16, it is rounded to one of 256 levels in **int8** (8 bits, 1 byte) or one of 16
levels in **int4** (4 bits, half a byte), plus a small scale factor per group of weights so that
the levels cover the right range.

For Moss-7B's weights:

```
bf16: 6,738,415,616 × 2 bytes   = 13.48 GB
int8: 6,738,415,616 × 1 byte    =  6.74 GB
int4: 6,738,415,616 × 0.5 bytes =  3.37 GB
```

### Where it helps

**Speed at small batches.** At batch size 1, decode time is weight-reading time. Halving the bytes
halves the time:

```
bf16: 13.48 GB ÷ 3.35 TB/s ≈ 4.0 ms per token
int8:  6.74 GB ÷ 3.35 TB/s ≈ 2.0 ms per token
int4:  3.37 GB ÷ 3.35 TB/s ≈ 1.0 ms per token
```

**Fitting a big model on fewer GPUs.** A 70-billion-parameter model needs 140 GB in bf16 — two H100s
just for the weights — but about 35 GB in int4, which fits on one.

### Where it helps less than you would expect

Now apply it to Mosswood's real workload, where batches are full and the cache dominates. Keep the
cache in bf16, quantise only the weights, and redo doc 01's calculation:

| Weights | Weight memory | Free for cache | Conversations per GPU | Ideal tokens/s |
|---|---|---|---|---|
| bf16 | 13.48 GB | 62.52 GB | 30 | 1,357 |
| int8 | 6.74 GB | 69.26 GB | 34 | 1,511 |
| int4 | 3.37 GB | 72.63 GB | 35 | 1,584 |

Shrinking the weights fourfold raises throughput by only about 17% (1,584 ÷ 1,357 ≈ 1.17), because
the 60 GB of cache was the bigger cost all along. To attack that, quantise the **cache** instead.
Storing keys and values in 8 bits halves it:

```
2,018,508,800 ÷ 2 ≈ 1.01 GB per conversation
62.52 GB ÷ 1.01 GB = 61 conversations per GPU
Step: 13.48 + 61 × 1.01 ≈ 75.0 GB read → 22.4 ms → about 2,723 tokens per second (ideal)
```

That doubles throughput (2,723 ÷ 1,357 ≈ 2.0). The general lesson: **find which bytes dominate
before choosing what to compress.**

### How quantisation is done well

Naive rounding damages quality, because a few weights and activations are much larger than the rest
("outliers"), and rounding them to the same grid as everything else destroys information.
**LLM.int8()** keeps those outlier dimensions in 16 bits and quantises the rest [11]. **GPTQ**
quantises weights one column at a time and adjusts the remaining weights to compensate for each
rounding error, using a small calibration dataset [12]. **AWQ** observes that a small fraction of
weights matter most — the ones that multiply large activations — and scales them to protect them
before rounding [13].

All of these are **post-training** methods: no retraining needed. Their average quality loss at
8 bits is usually negligible, and at 4 bits usually small. "Usually" and "average" are the dangerous
words; scenario S-03 is what happens when the loss is concentrated in one kind of question.

---

## Speculative decoding: guessing several tokens and checking them at once

Decode is memory-bound: each step reads the whole model to produce one token per conversation, and
the arithmetic units sit mostly idle. **Speculative decoding** uses that idle arithmetic [14][15].

1. A small, fast **draft model** (for example, a model with a few hundred million parameters)
   generates the next **k** tokens on its own, cheaply.
2. The large **target model** processes all k guessed tokens in **one** pass — like a tiny prefill.
   This costs about the same memory reads as generating one token, because the weights are read
   once.
3. Going left to right, the target model accepts each guessed token that it agrees with (using a
   careful acceptance rule) and, at the first disagreement, replaces that token with its own choice
   and discards the rest.

The acceptance rule is designed so that **the output has exactly the same probability distribution
as if the target model had generated alone** [14][15]. Speculative decoding changes speed, never
quality.

How much faster? If each guessed token is accepted with probability α, the expected number of
tokens produced per target pass, with k guesses, is (1 − α^(k+1)) ÷ (1 − α) [14]. For k = 4:

```
α = 0.7:  (1 − 0.7⁵) ÷ (1 − 0.7) = (1 − 0.168) ÷ 0.3 ≈ 2.77 tokens per pass
α = 0.8:  (1 − 0.8⁵) ÷ (1 − 0.8) = (1 − 0.328) ÷ 0.2 ≈ 3.36 tokens per pass
```

Subtract the draft model's own cost and the real speed-up is typically around two to three times.
Acceptance is high for predictable text — Mosswood's answers often repeat phrases from the retrieved
article — and low for creative text.

**When not to use it:** at large batch sizes, the GPU's arithmetic is no longer idle, so the extra
verification work competes with real work and the gain shrinks or disappears. Speculative decoding
helps most when latency matters and batches are small.

---

## Latency metrics, and Mosswood's numbers

### The metrics

- **Time to first token (TTFT).** From sending the request to receiving the first output token.
  Queue wait plus prefill. This is what makes an interface feel responsive.
- **Time per output token (TPOT)**, also called **inter-token latency**. The average gap between
  output tokens after the first. Set by the decode step time.
- **End-to-end latency.** TTFT + (number of output tokens − 1) × TPOT.
- **Throughput.** Tokens (or requests) per second the whole system produces.
- **Goodput.** The rate of requests that complete *within their latency targets*. A system can have
  high throughput and poor goodput if it achieves the throughput by making requests wait [17].

Always measure these as **percentiles** (p50, p95, p99), not averages. The slowest 5% of requests
are the ones customers remember.

Mosswood's targets (introduced here): **p95 TTFT under 1 second, p95 TPOT under 50 ms.**

### Deriving Mosswood's latencies

**Prefill:** 98 ms for 3,600 tokens, as derived above.

**Decode, worst case.** If every GPU runs a full batch of 30, each step is 22.1 ms (doc 01):

```
TPOT = 22.1 ms  →  1 ÷ 0.0221 ≈ 45 tokens per second per conversation
End-to-end ≈ 0.098 + 250 × 0.0221 ≈ 5.6 seconds
```

**Decode at actual peak load.** Doc 01 sized the fleet by *throughput*, assuming full batches. But
with 8 GPUs and 13.44 calls per second, the GPUs are not full. **Little's law** — a basic result
from queueing theory — says the average number of requests in a system equals the arrival rate
times the average time each spends inside [18]. Applying it, with doc 01's 60% efficiency factor,
and solving for a consistent batch size (the step time depends on the batch size, which depends on
the step time):

```
About 41 conversations in flight across 8 GPUs ≈ 5 per GPU
Step: (13.48 GB + 5.15 × 2.02 GB) ÷ 3.35 TB/s ÷ 0.6 ≈ 11.9 ms
End-to-end ≈ 0.098 + 250 × 0.0119 ≈ 3.1 seconds
```

Spare capacity appears as lower latency: half-empty batches step twice as fast.

### Why five seconds is acceptable: streaming

Five seconds of silence would feel broken. But the answer is **streamed** — each token is sent to
the browser as soon as it is generated. People read roughly 250 words per minute (a common
estimate, introduced here):

```
250 words per minute ÷ 60 × 1.33 tokens per word ≈ 5.5 tokens per second
```

Moss-7B generates each conversation's tokens at 45 to 84 per second — eight or more times faster
than anyone reads. With streaming, the only latency a customer perceives is TTFT. This is why TTFT
is usually the metric with the tightest target, and why TPOT only needs to stay comfortably ahead
of reading speed.

Two cautions. First, TTFT as the *customer* sees it also includes retrieval, tool calls and earlier
model calls in the same turn (doc 15) — a turn with one tool call contains two full prefills.
Second, streaming does not help when the output is consumed by code (JSON for a parser, a tool
call), because code waits for the whole thing.

---

## Capacity planning: throughput, utilisation and headroom

Doc 01's sizing went: 4.13 GPUs for decode + 1.32 for prefill = 5.45 GPUs, provisioned as 8. The
ratio of demand to capacity is the **utilisation**, written ρ (the Greek letter rho):

```
Normal peak:              5.45 ÷ 8 ≈ 0.68
One GPU failed:           5.45 ÷ 7 ≈ 0.78
```

Mosswood's traffic also has a surge doc 01 did not include: on the first business day of each
month, invoices go out and questions spike to **1.3 times** the normal peak (introduced here):

```
Month-end surge:          5.45 × 1.3 ÷ 8 ≈ 0.89
Month-end with a failure: 5.45 × 1.3 ÷ 7 ≈ 1.01
```

Utilisation matters because **queueing delay grows sharply as ρ approaches 1.** In the simplest
queueing model, the average wait is proportional to ρ ÷ (1 − ρ):

| Utilisation ρ | ρ ÷ (1 − ρ) | Relative wait |
|---|---|---|
| 0.68 | 2.1 | baseline |
| 0.78 | 3.5 | 1.7 times baseline |
| 0.89 | 8.1 | 3.8 times baseline |
| 1.01 | — | the queue grows without limit |

The exact numbers depend on the model of traffic, but the shape does not: the last 10% of
utilisation costs far more latency than the first 60%. Plan headroom for the worst *combination*
you expect, not the worst single event. Scenario S-01 is what happens when you do not.

```mermaid
flowchart TD
    A["Peak calls per second"] --> B["× output tokens\n= decode tokens per second"]
    A --> C["× prompt tokens\n= prefill tokens per second"]
    B --> D["÷ planned decode tokens\nper second per GPU"]
    C --> E["× operations per token\n÷ realistic operations\nper second per GPU"]
    D --> F["GPUs needed"]
    E --> F
    F --> G["Divide by target\nutilisation, for example 0.7,\nand check the worst\ncombination of surge\nand failure"]
    G --> H["GPUs to provision"]
```

---

## Models too big for one GPU: splitting across GPUs

Moss-7B fits on one GPU, so Mosswood runs eight independent copies. A 70-billion-parameter model's
140 GB of bf16 weights do not fit, so it must be split.

- **Tensor parallelism** splits each weight matrix across GPUs: with 4 GPUs, each holds a quarter of
  every matrix and computes a quarter of every multiplication, then the GPUs exchange partial
  results after each layer. That exchange happens twice per block on every step, so it needs the
  very fast GPU-to-GPU links (NVLink) inside one server. It also divides the per-GPU weight reads,
  so it reduces latency.
- **Pipeline parallelism** gives each GPU a consecutive group of blocks — GPU 1 runs blocks 1–20,
  GPU 2 runs blocks 21–40, and so on. Less communication, but each request passes through the GPUs
  one after another, so it adds latency rather than reducing it.

Doc 09 covers both in the training context, where they matter even more. A related idea,
**disaggregated serving**, runs prefill and decode on *separate* GPUs, so that compute-bound
prefills never interrupt memory-bound decodes; DistServe showed this can substantially raise
goodput under latency targets [17].

---

## Hosted API or self-hosted: the trade-off

Doc 01 derived the three options for Mosswood's traffic:

| Option | Monthly cost | What you get | What you take on |
|---|---|---|---|
| Everything to the hosted frontier model | $146,664 | The most capable model; no GPUs to run; provider handles scaling | Per-token cost that grows with traffic; provider can change the model (scenario E-04); data leaves your network |
| Everything to self-hosted Moss-7B | $14,600 | Fixed cost; full control of model version and data | A less capable model; an on-call GPU fleet; capacity planning is yours |
| Router: 80% Moss-7B, 20% frontier | $43,933 | Most of the saving, frontier quality for hard questions | Two systems to run and evaluate, plus a router that can misroute |

Rules of thumb that follow from the arithmetic:

- **Self-hosting pays only at sustained volume.** The $14,600 is paid whether traffic arrives or
  not. At a tenth of Mosswood's traffic, the frontier API would cost about $14,666 a month — the
  same as an idle fleet — while giving a better model.
- **Self-hosting costs engineers.** Someone must upgrade serving software, respond when a GPU fails,
  and re-run evaluations. Count that time.
- **Do not self-host to save money before you have measured that the smaller model is good enough**
  on your evaluation set (doc 16).

---

## Serving software and what to watch

You will almost never write a serving engine. Widely used open-source and vendor options include
**vLLM**, **Hugging Face Text Generation Inference (TGI)**, **NVIDIA TensorRT-LLM** and **SGLang**.
All of them implement the techniques in this doc: continuous batching, paged key-value caches,
prefix sharing, FlashAttention-style kernels, quantisation and speculative decoding. They differ in
speed on particular hardware, model support and operational features. Benchmark on *your* prompt
and output lengths; published benchmarks rarely match your traffic.

The metrics worth a dashboard:

| Metric | Why it matters |
|---|---|
| TTFT p50 / p95 / p99 | What customers feel; first to degrade under queueing |
| TPOT p50 / p95 | Must stay well ahead of reading speed |
| Queue depth and queue wait | The early warning before TTFT degrades |
| KV-cache utilisation (percent of blocks in use) | Near 100% means admissions will stall or evictions begin |
| Preemptions or evictions per minute | Conversations being paused or restarted for lack of memory (S-02) |
| Running batch size | Shows how full the GPUs really are |
| Input and output tokens per second, per tenant | Capacity planning and noisy-neighbour detection (S-04) |
| Prompt-length distribution | A shift here changes everything above |
| Error and timeout rates | Including requests cut off by length limits (doc 08, D-03) |

One metric to distrust: **GPU utilisation** as reported by standard tools shows whether the GPU is
*running anything*, not how much of its arithmetic it uses. A memory-bound decode at 0.34% of peak
arithmetic can show as "100% utilised".

---

## Failure scenarios

### S-01 · Time to first token is fine at night and terrible at peak

**What you see.** Overnight, TTFT p95 is around 150 ms. On the first business day of the month,
between 10 and 11 a.m., TTFT p95 climbs to 6 seconds, customers see a spinner, and some abandon the
assistant. TPOT barely changes. GPU dashboards show "100% utilisation" all day, which tells you
nothing.

**Mechanism.** TTFT is queue wait plus prefill. Prefill is constant (98 ms); queue wait is not. At
the month-end surge, utilisation reaches 0.89 (derived above), where queueing delay is several times
the normal-peak value. If a GPU has also failed, utilisation passes 1 and the queue grows for as long
as the surge lasts. Decode keeps running at a steady pace for conversations already admitted, which
is why TPOT looks healthy while new requests wait.

**Confirm it.** Plot queue depth and queue wait against TTFT; if TTFT minus queue wait stays near
100 ms, the delay is all queueing. Check the number of healthy replicas at the time. Compare arrival
rate in calls per second against the planned capacity.

**Recover.** Add replicas if GPUs are available. Temporarily route more traffic to the hosted
frontier model, which is the whole point of sizing a fallback. Reduce work per call: lower the
retrieved chunks from 4 to 3 for the duration, or cap conversation history, so each call holds less
cache and prefills faster.

**Prevent.** Size for the worst expected combination — surge plus one failure — at a target
utilisation around 0.7. Autoscale on queue depth, not on GPU utilisation. Put known surges (month
end) on a calendar and pre-scale. Alert on queue wait, which moves before TTFT does.

### S-02 · The server runs out of key-value cache memory and evicts requests

**What you see.** Some answers stall mid-stream for one or two seconds and then continue. Others
take far longer than usual to start. Logs from the serving engine report preemptions. It is worse
for long conversations and worse on days when customers paste long documents.

**Mechanism.** The server admits conversations based on the memory they need *now*, but every
conversation's cache keeps growing by 0.5 MiB per generated token. When the free blocks run out, the
engine must make room: it pauses one or more running conversations and either moves their cache to
CPU memory (swapping) or discards it and recomputes it later. Either way those conversations stall.
Requests with long prompts are hit hardest because they need the most blocks — a 4,000-token call
needs about 2.1 GB, a sixth more than average.

**Confirm it.** Check KV-cache utilisation; sustained values above roughly 90–95% with nonzero
preemptions confirm it. Correlate stalls with the prompt-length distribution at that time.

**Recover.** Lower the maximum number of concurrent conversations per replica so that admissions
leave room for growth. Cap the maximum output length. Add replicas.

**Prevent.** Leave headroom in the admission policy for expected output growth (250 tokens average,
but plan for the p99). Enable prefix sharing so the 900-token system prompt is stored once. Move to
a GQA model or an 8-bit KV cache, each of which roughly doubles or quadruples the conversations that
fit. Enforce a prompt-length limit at the orchestrator (doc 13).

### S-03 · Quantisation quietly degrades answers on one kind of question

**What you see.** Mosswood switches Moss-7B's weights to int4 to free memory. The overall evaluation
score drops from 87.0% to 86.5% — within noise, so the change ships. Two weeks later, the Spanish
support team reports that answers involving amounts and dates are often wrong: a fee of $12.60
becomes $12.06, and a due date shifts by a day.

**Mechanism.** Quantisation error is not spread evenly. A small number of weights and activation
channels are unusually large, and they carry disproportionate information; rounding them coarsely
damages specific abilities while leaving the average almost unchanged. Abilities that were already
fragile — precise copying of digits (which doc 03 shows are split into awkward tokens) and a
language that was a small part of training — lose the most. The calibration data for the
quantisation method was English text, so the method protected the weights that mattered for
English.

**Confirm it.** Break the evaluation score down by slice — language, and questions with numbers —
instead of reading only the total. Compare the bf16 and int4 models on the 150 Spanish questions:
in this case 84% versus 77%. Re-run with an 8-bit version to see whether the loss tracks bit width.

**Recover.** Roll back to the bf16 weights; you already know the memory gain was small (35 versus 30
conversations per GPU). Or use 8-bit weights, whose loss is usually negligible.

**Prevent.** Gate every quantisation change on *per-slice* evaluation results, not the total. Use
calibration data that matches production traffic, including Spanish. Before compressing anything,
check which bytes dominate: here the cache, not the weights, was the bottleneck, so int4 weights
bought little and cost a lot.

### S-04 · One tenant's very long prompts slow everyone down

**What you see.** A large accounting firm that manages 400 client businesses starts using the
assistant to summarise long reconciliation reports, sending prompts near the 4,096-token limit in
rapid succession. Other customers on the same replicas notice the streaming answer freezing for a
tenth of a second, several times per answer. TPOT p99 jumps from 30 ms to 150 ms.

**Mechanism.** With continuous batching, a new request's prefill runs in the same GPU passes as
everyone else's decode steps. A 4,000-token prefill takes about 109 ms (4,000 × 1.35 × 10¹⁰ ÷
4.945 × 10¹⁴). While it runs, every other conversation on that GPU waits for its next token. One
tenant sending many long prompts inserts those pauses into everyone's stream.

**Confirm it.** Break input tokens per second down by tenant. Correlate TPOT spikes with the arrival
of long prompts on the same replica.

**Recover.** Rate-limit the tenant's input tokens per minute. Route long-prompt traffic to a
separate pool of replicas.

**Prevent.** Enable **chunked prefill**: split a long prefill into pieces — for example, 512 tokens,
about 14 ms each — and interleave them with decode steps, so no single pass stalls decoding for
long [16]. Or separate prefill and decode onto different GPUs (disaggregated serving) [17]. Enforce
per-tenant token quotas (doc 17, scenario X-04, covers the cost side of the same problem).

---

## What to take away

1. **Every request has two phases.** Prefill reads the prompt in one compute-bound pass (98 ms for
   3,600 tokens); decode generates one token per memory-bound pass (4 ms at batch 1, 22 ms at a
   full batch).
2. **The H100 needs about 295 operations per byte to stay busy; single-conversation decoding does
   about 1.** That is why decoding is memory-bound, and why batching is nearly free.
3. **The key-value cache trades memory for compute**: 242 times less work for about 2 GB per
   Mosswood conversation. It grows with every token, belongs to one conversation, and is read in
   full every step.
4. **Batching shares weight reads but not cache reads.** At long contexts the cache dominates, so
   shrinking it — GQA, cache quantisation, prefix sharing — pays more than shrinking the weights.
5. **Continuous batching and paged memory are standard.** They raise utilisation from roughly 42%
   to near full, and let identical prefixes such as the system prompt be stored once.
6. **Quantisation and speculative decoding help in specific conditions.** Quantise what dominates
   memory, and check each slice of your evaluation set; speculate when batches are small and
   latency matters.
7. **With streaming, customers feel TTFT, and TTFT is mostly queueing at peak.** Plan capacity for
   the worst combination of surge and failure at a utilisation around 0.7, and alert on queue wait.
8. **Self-hosting pays only at sustained volume and only after you have measured that the smaller
   model is good enough.**

Next: [13-prompting-and-context-engineering.md](13-prompting-and-context-engineering.md), which
covers what goes *into* those 3,600 prompt tokens and how to choose it.

---

## Sources and further reading

**Good first reads for a beginner:** [2] works through the memory and speed arithmetic of
transformer inference step by step, and [6] explains the memory-management problem behind modern
serving systems clearly in its first sections.

1. Pope, R., Douglas, S., Chowdhery, A., Devlin, J., Bradbury, J., Levskaya, A., Heek, J., Xiao, K.,
   Agrawal, S., & Dean, J. (2022). "Efficiently Scaling Transformer Inference." arXiv:2211.05102.
   https://arxiv.org/abs/2211.05102
2. Chen, C. (kipply) (2022). "Transformer Inference Arithmetic."
   https://kipp.ly/transformer-inference-arithmetic/
3. Williams, S., Waterman, A., & Patterson, D. (2009). "Roofline: An Insightful Visual Performance
   Model for Multicore Architectures." *Communications of the ACM*, 52(4), 65–76.
   https://doi.org/10.1145/1498765.1498785
4. NVIDIA. "NVIDIA H100 Tensor Core GPU" product page and datasheet.
   https://www.nvidia.com/en-us/data-center/h100/
5. Yu, G.-I., Jeong, J. S., Kim, G.-W., Kim, S., & Chun, B.-G. (2022). "Orca: A Distributed Serving
   System for Transformer-Based Generative Models." *16th USENIX Symposium on Operating Systems
   Design and Implementation (OSDI '22)*.
   https://www.usenix.org/conference/osdi22/presentation/yu
6. Kwon, W., Li, Z., Zhuang, S., Sheng, Y., Zheng, L., Yu, C. H., Gonzalez, J. E., Zhang, H., &
   Stoica, I. (2023). "Efficient Memory Management for Large Language Model Serving with
   PagedAttention." arXiv:2309.06180. https://arxiv.org/abs/2309.06180
7. Shazeer, N. (2019). "Fast Transformer Decoding: One Write-Head is All You Need."
   arXiv:1911.02150. https://arxiv.org/abs/1911.02150
8. Ainslie, J., Lee-Thorp, J., de Jong, M., Zemlyanskiy, Y., Lebrón, F., & Sanghai, S. (2023). "GQA:
   Training Generalized Multi-Query Transformer Models from Multi-Head Checkpoints."
   arXiv:2305.13245. https://arxiv.org/abs/2305.13245
9. Dao, T., Fu, D. Y., Ermon, S., Rudra, A., & Ré, C. (2022). "FlashAttention: Fast and
   Memory-Efficient Exact Attention with IO-Awareness." arXiv:2205.14135.
   https://arxiv.org/abs/2205.14135
10. Dao, T. (2023). "FlashAttention-2: Faster Attention with Better Parallelism and Work
    Partitioning." arXiv:2307.08691. https://arxiv.org/abs/2307.08691
11. Dettmers, T., Lewis, M., Belkada, Y., & Zettlemoyer, L. (2022). "LLM.int8(): 8-bit Matrix
    Multiplication for Transformers at Scale." arXiv:2208.07339. https://arxiv.org/abs/2208.07339
12. Frantar, E., Ashkboos, S., Hoefler, T., & Alistarh, D. (2022). "GPTQ: Accurate Post-Training
    Quantization for Generative Pre-trained Transformers." arXiv:2210.17323.
    https://arxiv.org/abs/2210.17323
13. Lin, J., et al. (2023). "AWQ: Activation-aware Weight Quantization for LLM Compression and
    Acceleration." arXiv:2306.00978. https://arxiv.org/abs/2306.00978
14. Leviathan, Y., Kalman, M., & Matias, Y. (2022). "Fast Inference from Transformers via
    Speculative Decoding." arXiv:2211.17192. https://arxiv.org/abs/2211.17192
15. Chen, C., Borgeaud, S., Irving, G., Lespiau, J.-B., Sifre, L., & Jumper, J. (2023).
    "Accelerating Large Language Model Decoding with Speculative Sampling." arXiv:2302.01318.
    https://arxiv.org/abs/2302.01318
16. Agrawal, A., Panwar, A., Mohan, J., Kwatra, N., Gulavani, B. S., & Ramjee, R. (2023). "SARATHI:
    Efficient LLM Inference by Piggybacking Decodes with Chunked Prefills." arXiv:2308.16369.
    https://arxiv.org/abs/2308.16369
17. Zhong, Y., Liu, S., Chen, J., Hu, J., Zhu, Y., Liu, X., Jin, X., & Zhang, H. (2024). "DistServe:
    Disaggregating Prefill and Decoding for Goodput-optimized Large Language Model Serving."
    arXiv:2401.09670. https://arxiv.org/abs/2401.09670
18. Little, J. D. C. (1961). "A Proof for the Queuing Formula: L = λW." *Operations Research*, 9(3),
    383–387. https://doi.org/10.1287/opre.9.3.383
