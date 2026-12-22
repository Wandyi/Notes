# The Frontier

This doc surveys the directions in which LLMs are changing fastest, so that when you read about a new
model you can place it in the ideas you already have. It covers mixture-of-experts models, which grow
the parameter count without growing the cost of each token; long context, and why it is harder than
changing one setting; designs that replace or mix with attention; reasoning models that spend more
computation at answer time; models that read images; small models trained from larger ones; and the
research that tries to see what is happening inside a model. It ends with a habit for keeping up
without drowning.

Every section ties the new idea back to something earlier in the primer — usually doc 06 (the block),
doc 12 (serving) or doc 10 (post-training) — and to Mosswood's numbers from doc 01. Nothing here is
needed to build a good LLM feature today. It is here so that next year's announcements make sense.

---

## Mixture-of-experts: more parameters, the same work per token

### The problem it solves

Doc 01 showed that two-thirds of each Moss-7B block's parameters sit in the feed-forward network, and
doc 06 explained that this is where much of the model's knowledge appears to be stored. A bigger
feed-forward network stores more, but every token must pass through every weight, so doubling it
roughly doubles the compute per token — and the time and cost of every request.

What if each token only used *part* of a very large feed-forward network — the part relevant to it?
A token in a question about payroll tax would use one part; a token in Spanish small talk another.
The model could hold far more knowledge while doing about the same arithmetic per token.

### How it works

A **mixture-of-experts** (MoE) layer replaces the single feed-forward network in a block with several
copies, called **experts**, and adds a small **router** that decides which experts each token uses
[1][2]. The router is just a matrix: it multiplies the token's vector by a `d_model × E` matrix (E is
the number of experts) to get one score per expert, keeps the highest few, and turns those into
weights with softmax (doc 02). The token's output is the weighted sum of the chosen experts' outputs.
The experts not chosen do no work for that token.

Work through one token with 8 experts and **top-2 routing** (each token uses 2 experts). The router
produces these scores (a toy example, local to this doc):

```
expert:  0     1     2     3     4     5     6     7
score:   2.1   0.3  −0.5   1.4   0.0  −1.2   0.8   0.2
```

The two highest are expert 0 (2.1) and expert 3 (1.4). Softmax over just those two:

```
e^2.1 = 8.166      e^1.4 = 4.055      sum = 12.221
weight for expert 0 = 8.166 ÷ 12.221 = 0.668
weight for expert 3 = 4.055 ÷ 12.221 = 0.332
```

The token's feed-forward output is `0.668 × expert0(x) + 0.332 × expert3(x)`. Experts 1, 2, 4, 5, 6
and 7 are never run for this token. A different token in the same sentence may pick a completely
different pair.

```mermaid
flowchart LR
    X["Token vector\nafter attention"] --> R["Router\nscores 8 experts"]
    R -->|"weight 0.668"| E0["Expert 0"]
    R -->|"weight 0.332"| E3["Expert 3"]
    R -.->|"not chosen"| EO["Experts 1, 2, 4, 5, 6, 7\nidle for this token"]
    E0 --> S["Weighted sum"]
    E3 --> S
    S --> OUT["To the next block"]
```

### Total parameters versus active parameters

Count what this would do to Moss-7B. Replace each block's feed-forward network (135,266,304
parameters, doc 01) with 8 experts of the same size, plus a router of 4,096 × 8 = 32,768 parameters,
and route each token to 2 experts. Call it a hypothetical "Moss-MoE".

**Total parameters** — everything that must be stored:

```
per block: attention 67,108,864 + 8 experts × 135,266,304 + router 32,768 + norms 8,192
         = 67,108,864 + 1,082,130,432 + 32,768 + 8,192 = 1,149,280,256
32 blocks: 36,776,968,192
+ embedding table, output matrix and final norm: 262,148,096
total = 37,039,116,288 ≈ 37.0 billion
```

**Active parameters** — the ones that actually do arithmetic for one token:

```
per block: 67,108,864 + 2 × 135,266,304 + 32,768 + 8,192 = 337,682,432
32 blocks: 10,805,837,824
+ 262,148,096
active = 11,067,985,920 ≈ 11.1 billion
```

So Moss-MoE stores 5.5 times as many parameters as Moss-7B (37.0 ÷ 6.74) but each token uses only
about 30% of them (11.1 ÷ 37.0) and costs only 1.64 times Moss-7B's compute per token (11.1 ÷ 6.74).

Real models follow the same pattern. Mistral's Mixtral 8x7B uses 8 experts with top-2 routing; each
token has access to about 47 billion parameters but uses about 13 billion [3]. (Its numbers are a
little higher than Moss-MoE's because its feed-forward networks are wider.) DeepSeek-V3 goes much
further: 671 billion total parameters, 37 billion active per token — about 5.5% [4].

### What MoE does not save: memory

Here is the catch that matters for serving (doc 12). **Every expert must be in GPU memory**, because
the next token might need any of them. Moss-MoE's weights take:

```
37,039,116,288 × 2 bytes ≈ 74.1 GB
```

That alone nearly fills an 80 GB H100, leaving almost nothing for the KV cache. Moss-MoE would need
at least two GPUs just to hold it. MoE trades memory for compute: it is cheaper per token than a dense
model of the same total size, but needs as much memory as one. It also adds engineering problems —
keeping experts evenly loaded so one does not become a bottleneck [2], and moving tokens between GPUs
when experts are spread across them.

**When MoE is the wrong choice for you:** if you are self-hosting on a small number of GPUs, as
Mosswood is, memory is usually the binding constraint and a dense model of the size that fits will
serve you better. MoE pays off at large scale, where many GPUs are needed anyway and compute per token
dominates cost.

---

## Long context: why a bigger window is more than a setting

Moss-7B's window is 4,096 tokens, and docs 01 and 13 showed how tight that is. Many current models
accept 128,000 tokens or more. Three separate problems stand between a short window and a long one.

### Problem 1: attention's cost grows with the square of the length

Doc 05 showed that attention computes a score between every pair of positions. For `n` tokens that is
`n × n` scores per head per layer:

```
at 4,096 tokens:    4,096 × 4,096     =         16,777,216 scores
at 131,072 tokens:  131,072 × 131,072 = 17,179,869,184 scores
```

The window grew 32 times; the scores grew 32 × 32 = 1,024 times. Techniques such as FlashAttention
compute attention in tiles so that the full score matrix is never stored in memory at once [5], which
makes long contexts practical, but the arithmetic still grows with the square.

### Problem 2: the KV cache grows with the length

Doc 01's figure of 524,288 bytes per token means one 131,072-token conversation needs:

```
131,072 × 524,288 bytes = 68,719,476,736 bytes ≈ 68.7 GB  (exactly 64 GiB)
```

That is more than the 62.52 GB a whole H100 has free for cache after Moss-7B's weights. One
conversation would not fit on one GPU. This is why long-context models almost always use
grouped-query attention or stronger forms of key-value compression (doc 12); DeepSeek's models, for
example, use a technique called multi-head latent attention that stores a compressed version of the
keys and values [4].

### Problem 3: the model has never seen positions that far away

Doc 06 explained that RoPE encodes position by rotating query and key vectors by angles that grow
with position. A model trained only on 4,096-token sequences has never seen the angles for position
100,000, and behaves badly when it meets them. **Position interpolation** fixes this by squeezing
positions: to stretch a 4,096-token model to 16,384 tokens, divide every position by 4, so that
position 16,000 is rotated as if it were position 4,000 — an angle the model knows — and then
fine-tune briefly on long documents [6]. YaRN refines how different rotation frequencies are scaled,
extending context with less fine-tuning [7].

### Accepting long input is not the same as using it

A popular test hides one sentence (the "needle") at some position in a long document (the
"haystack") and asks the model to find it [8]. Many models now pass this test across their whole
window. But finding one planted sentence is much easier than reasoning over many scattered facts.
Harder benchmarks such as RULER find that a model's *effective* context — the length at which it
still performs well on more demanding tasks — is often well below its advertised window [9]. And
doc 13 described how models use information at the start and end of a prompt better than information
in the middle [10].

For Mosswood, the practical conclusion is that a longer window is not a substitute for good retrieval
(doc 14). Putting all 15.9 million tokens of the help centre in the prompt is impossible, and putting
even 100,000 tokens of loosely related articles in it would be slower, more expensive and often less
accurate than retrieving the four right chunks.

---

## Alternatives to attention

Attention's square-law cost has motivated designs that avoid it.

**Linear attention.** By changing the similarity function in attention, Katharopoulos and colleagues
showed that it can be computed as a running sum that is updated once per token, so each new token
costs the same regardless of how long the sequence is — the model becomes, in effect, a recurrent
network again [11]. The price has generally been lower quality than standard attention.

**State-space models and Mamba.** A **state-space model** carries a fixed-size internal state from
token to token, like the recurrent networks of doc 00's history, but in a form that can still be
trained in parallel. Mamba made the state update depend on the current input — the model can choose
what to remember and what to forget — and matched transformers of similar size on language modelling
while generating with constant memory per sequence [12]. Constant memory means no growing KV cache:
the property doc 01 showed to be the main limit on Mosswood's batch size.

**Hybrids.** Fixed-size state struggles to recall a specific detail from far back, which attention
does easily. Several recent models therefore interleave a few attention layers among many state-space
layers; Jamba is one published example [13]. You get most of the memory savings and keep precise
recall.

Treat this area as active research. Transformers remain the default; when an alternative claims to
replace them, the questions to ask are the ones from docs 01 and 12: how much memory per sequence,
how much compute per token, and how it does on long-range recall, not just on average loss.

---

## Reasoning models and test-time compute

### Spending computation at answer time

Everything so far assumed the model answers directly: question in, 250 tokens out. **Reasoning
models** are trained to first write out a long chain of intermediate steps — trying approaches,
checking work, correcting mistakes — and only then give the answer [14][15]. Doc 13 introduced
chain-of-thought prompting, which asks a normal model to "think step by step"; reasoning models are
trained, largely with reinforcement learning (doc 10), to do this well and at length.

The idea behind them is called **test-time compute** (or inference-time compute): instead of only
making the model bigger, let it spend more computation on each hard question. Snell and colleagues
found that, on some tasks, spending extra inference computation wisely on a smaller model can match a
much larger model [16]. OpenAI reported that its o1 model's accuracy kept improving as it was allowed
to think longer [14].

### How they are trained, briefly

DeepSeek-R1 showed that reinforcement learning with **verifiable rewards** — rewards computed by
checking the final answer, such as whether a maths answer is correct or code passes tests — can
teach a model to produce long, self-correcting reasoning, with the behaviour emerging from the
training rather than being written out by people [15]. The algorithm it used, **GRPO** (group relative
policy optimisation), samples a group of answers to the same question and rewards each one according
to how much better it scored than the group's average, which avoids training a separate model to
estimate rewards [17]. Doc 10 covers reinforcement learning in post-training more fully.

Much simpler methods also work surprisingly well. The s1 project fine-tuned a model on only 1,000
carefully chosen reasoning examples, and controlled how long it thought with **budget forcing**: if
the model tried to stop early, the system appended "Wait" to make it continue; if it ran too long, the
system forced it to answer [18].

### What it costs

Reasoning tokens are output tokens, and doc 01 showed that output is both the expensive kind per
token and the slow kind. Suppose a reasoning model writes 4,000 tokens of reasoning before Mosswood's
usual 250-token answer (a typical order of magnitude, not a fixed figure). At the illustrative $15 per
million output tokens:

```
direct answer:      250 × $15 ÷ 1,000,000 = $0.00375
with reasoning:   4,250 × $15 ÷ 1,000,000 = $0.06375   ← 17 times more
```

And in time, at the 22.1 ms per generation step of a full Moss-7B batch (doc 01):

```
direct answer:      250 × 0.0221 s ≈ 5.5 seconds
with reasoning:   4,250 × 0.0221 s ≈ 94 seconds
```

For "why was I charged a late fee", the extra thinking buys nothing; the facts are in the tool
results and the arithmetic is one multiplication. For a question like "reconcile these 40
transactions against my bank statement and explain the $312 difference", it might be worth it.
**Use reasoning models for problems that genuinely need several steps of working out**, and route
everything else to a direct model — another job for Mosswood's router.

---

## Models that read images, and other kinds of input

A transformer does not care what its tokens represent, as long as each is a vector of the right
width. That is the whole trick behind **multimodal** models.

**Images as tokens.** The Vision Transformer (ViT) cuts an image into a grid of small square patches
and treats each patch as a token [19]. For a 224 × 224 pixel image with 16 × 16 pixel patches:

```
224 ÷ 16 = 14 patches across and 14 down
14 × 14 = 196 patches
each patch: 16 × 16 pixels × 3 colour channels = 768 numbers
```

Each patch's 768 numbers are multiplied by a learned matrix to produce a vector of the model's width
— exactly like an embedding lookup (doc 04), except the input is pixels instead of a token ID. After
that, the transformer blocks are the same ones you already know.

**Connecting images to words.** CLIP trained an image encoder and a text encoder together on 400
million image–caption pairs from the web, pushing each image's embedding towards its own caption's
embedding and away from the others [20]. The result is a shared space where a photo of a receipt and
the words "a paper receipt" end up close together — the same kind of embedding space doc 14 uses for
text search. To let an LLM "see", a common recipe feeds the image encoder's output vectors, passed
through a small learned projection, into the language model as if they were extra tokens, and then
fine-tunes on image-and-instruction examples [21].

Audio works the same way: slice the sound into short frames, turn each into a vector, and feed the
vectors in as tokens.

For Mosswood, the obvious use is reading photographs of receipts and invoices. Notice the token cost:
an image becomes hundreds of tokens (196 in the small example above; real models often use more), all
of which count against the context window and the bill.

---

## Small models and distillation

Moss-7B exists because a small model, specialised for one job, can do that job nearly as well as a
frontier model for a fraction of the cost (doc 01's $14,600 against $146,664 a month). Two ideas make
small models better than their size suggests.

**Overtraining.** Doc 01 noted that Moss-7B's base model was trained on about 15 times the
"compute-optimal" amount of data. Training small models far past that point makes them better at
their size, at the cost of more training compute, and the cost is paid once while the savings are
earned on every request (doc 09).

**Distillation.** In **knowledge distillation**, a small "student" model is trained to imitate a large
"teacher" model [22]. The richest version trains the student on the teacher's full probability
distribution over next tokens rather than just the one correct token: if the teacher gives
` overdue` 0.31 and ` due` 0.22, the student learns that both are reasonable, which carries more
information than a single right answer. A simpler version, available even when you cannot see the
teacher's probabilities, trains the student on text the teacher generated.

Mosswood could use the second version: run the frontier model on many real questions, have support
agents check the answers, and add the good ones to Moss-7B's fine-tuning data (doc 11). Two cautions.
Check the provider's terms of service, which may restrict using outputs to train other models. And
the student inherits the teacher's mistakes, so the answers must be checked against the eval set
(doc 16) as carefully as human-written ones.

---

## Interpretability: looking inside the model

Doc 00 said that you cannot set a breakpoint on a model's reasoning. **Interpretability** research is
the attempt to change that: to explain, in human terms, what computation a trained model is actually
performing.

**The residual stream and circuits.** Elhage and colleagues described a transformer as a set of
components — attention heads and feed-forward layers — that each read from and write to a shared
vector for each position, the **residual stream** (doc 06's residual connection), and showed how to
trace small **circuits** of components that implement a specific behaviour [23].

**Induction heads.** One of the clearest findings is the **induction head**: a pair of attention heads
that together implement "if the token `A` was followed by `B` earlier in the text, and `A` appears
again, predict `B`". If a prompt contains "invoice INV-20931 … " and later "invoice INV-", induction
heads help the model complete "20931". Olsson and colleagues found evidence that these heads form at a
specific point in training and account for much of a model's ability to learn from examples in its
prompt (doc 13's few-shot prompting) [24].

**Features and sparse autoencoders.** Individual numbers inside a model rarely mean one thing; models
pack more concepts than they have dimensions by overlapping them, a phenomenon called
**superposition** [25]. **Sparse autoencoders** are a tool for unpacking this: a second, simpler
network learns to rewrite the model's internal vectors as a combination of a much larger number of
directions, only a few active at a time, many of which turn out to correspond to recognisable concepts
— a specific city, code with a security vulnerability, flattery. Templeton and colleagues applied this
to a production-scale model and found millions of such features, and showed that strengthening a
feature changes the model's behaviour in the corresponding way [26].

Why should an engineer care? Today, mostly for understanding. In time, these tools may let you check
*why* a model gave an answer, detect when it is relying on something it should not, or adjust a
behaviour directly instead of by retraining.

---

## How to keep up without drowning

Several hundred machine-learning papers appear every day. Nobody reads them all, and you should not
try. The goal is to notice the few changes that affect what you build, and to understand them quickly
when you do.

### A habit: map each new idea onto this primer

When you read about a new model, paper or technique, answer four questions before forming an opinion:

1. **Which life of the model does it change?** Pretraining (doc 09), post-training (doc 10),
   fine-tuning (doc 11), or inference (doc 12)?
2. **Which component does it change?** Tokens (doc 03), attention (doc 05), the block (doc 06),
   decoding (doc 08), the KV cache (doc 12), retrieval (doc 14), tools (doc 15)?
3. **Which number does it change, and by how much?** Parameters, active parameters, bytes per token
   of cache, tokens per request, cost per token, quality on a named evaluation.
4. **What would that do to your system?** Re-run the relevant arithmetic from doc 01.

Try it on this doc. Mixture-of-experts: pretraining and inference; the feed-forward network; active
parameters drop to about 30% while memory rises 5.5 times; Mosswood would need more GPUs, not fewer.
Reasoning models: post-training and inference; decoding; output tokens per request rise by roughly 17
times; route only multi-step questions to them. Each announcement becomes a small, checkable change
to numbers you already have, rather than a new world to learn.

### A short list of reliable sources

- **The original papers**, read selectively: the abstract, the figures, and the section that states
  the method. arXiv is where almost all of them appear first.
- **Sebastian Raschka's "Ahead of AI"**, which explains and compares new model architectures and
  training methods in plain language, with diagrams [27].
- **Hugging Face's daily papers page**, a community-curated list of the day's notable papers, useful
  for scanning titles [28].
- **The technical reports of major open models** (Llama, DeepSeek, Mistral and others), which describe
  real design choices and their costs in detail.
- **Your own eval set.** Ultimately, a new model matters to you only if it changes the numbers on your
  questions (doc 16).

---

## What to take away

1. **Mixture-of-experts separates total parameters from active ones.** Moss-MoE would store 37.0
   billion but use 11.1 billion per token; it saves compute, not memory, and suits large fleets more
   than small ones.
2. **Long context faces three separate limits**: attention arithmetic that grows with the square of
   the length, a KV cache that grows linearly (68.7 GB at 131,072 tokens for Moss-7B), and positions
   the model was never trained on. Passing a needle test does not mean the model uses the whole window
   well.
3. **Alternatives to attention, such as state-space models, trade precise recall for constant memory
   per sequence**; hybrids try to keep both.
4. **Reasoning models spend computation at answer time.** They can be dramatically better on
   multi-step problems and are roughly 17 times more expensive and much slower on a Mosswood-sized
   answer; route only the questions that need them.
5. **Multimodal models turn images and audio into tokens**, so the transformer itself is unchanged —
   but each image costs hundreds of tokens.
6. **Small models get better through overtraining and distillation**; distilled data must still pass
   your eval set.
7. **Interpretability is starting to show what models compute**: circuits, induction heads, and
   features found with sparse autoencoders.
8. **Keep up by mapping each new idea onto a life of the model, a component, and a number**, then
   re-running your own arithmetic.

Next: [19-build-a-tiny-gpt.md](19-build-a-tiny-gpt.md), which turns the ideas of docs 03–08 into a
small, complete GPT you can train on a laptop.

---

## Sources and further reading

**Good first reads for a beginner:** [27] for clear, illustrated explanations of new architectures as
they appear, and [3] as a short, readable paper on a real mixture-of-experts model.

1. Shazeer, N., Mirhoseini, A., Maziarz, K., Davis, A., Le, Q., Hinton, G., & Dean, J. (2017).
   "Outrageously Large Neural Networks: The Sparsely-Gated Mixture-of-Experts Layer."
   arXiv:1701.06538. https://arxiv.org/abs/1701.06538
2. Fedus, W., Zoph, B., & Shazeer, N. (2021). "Switch Transformers: Scaling to Trillion Parameter
   Models with Simple and Efficient Sparsity." arXiv:2101.03961. https://arxiv.org/abs/2101.03961
3. Jiang, A. Q., et al. (2024). "Mixtral of Experts." arXiv:2401.04088.
   https://arxiv.org/abs/2401.04088
4. DeepSeek-AI (2024). "DeepSeek-V3 Technical Report." arXiv:2412.19437.
   https://arxiv.org/abs/2412.19437
5. Dao, T., Fu, D. Y., Ermon, S., Rudra, A., & Ré, C. (2022). "FlashAttention: Fast and
   Memory-Efficient Exact Attention with IO-Awareness." arXiv:2205.14135.
   https://arxiv.org/abs/2205.14135
6. Chen, S., Wong, S., Chen, L., & Tian, Y. (2023). "Extending Context Window of Large Language
   Models via Positional Interpolation." arXiv:2306.15595. https://arxiv.org/abs/2306.15595
7. Peng, B., Quesnelle, J., Fan, H., & Shippole, E. (2023). "YaRN: Efficient Context Window Extension
   of Large Language Models." arXiv:2309.00071. https://arxiv.org/abs/2309.00071
8. Kamradt, G. (2023). "Needle In A Haystack — Pressure Testing LLMs" (code and results).
   https://github.com/gkamradt/LLMTest_NeedleInAHaystack
9. Hsieh, C.-P., et al. (2024). "RULER: What's the Real Context Size of Your Long-Context Language
   Models?" arXiv:2404.06654. https://arxiv.org/abs/2404.06654
10. Liu, N. F., et al. (2023). "Lost in the Middle: How Language Models Use Long Contexts."
    arXiv:2307.03172. https://arxiv.org/abs/2307.03172
11. Katharopoulos, A., Vyas, A., Pappas, N., & Fleuret, F. (2020). "Transformers are RNNs: Fast
    Autoregressive Transformers with Linear Attention." arXiv:2006.16236.
    https://arxiv.org/abs/2006.16236
12. Gu, A., & Dao, T. (2023). "Mamba: Linear-Time Sequence Modeling with Selective State Spaces."
    arXiv:2312.00752. https://arxiv.org/abs/2312.00752
13. Lieber, O., et al. (2024). "Jamba: A Hybrid Transformer-Mamba Language Model." arXiv:2403.19887.
    https://arxiv.org/abs/2403.19887
14. OpenAI (2024, September 12). "Learning to Reason with LLMs."
    https://openai.com/index/learning-to-reason-with-llms/
15. DeepSeek-AI (2025). "DeepSeek-R1: Incentivizing Reasoning Capability in LLMs via Reinforcement
    Learning." arXiv:2501.12948. https://arxiv.org/abs/2501.12948
16. Snell, C., Lee, J., Xu, K., & Kumar, A. (2024). "Scaling LLM Test-Time Compute Optimally can be
    More Effective than Scaling Model Parameters." arXiv:2408.03314. https://arxiv.org/abs/2408.03314
17. Shao, Z., et al. (2024). "DeepSeekMath: Pushing the Limits of Mathematical Reasoning in Open
    Language Models." arXiv:2402.03300. https://arxiv.org/abs/2402.03300 — introduces GRPO.
18. Muennighoff, N., et al. (2025). "s1: Simple test-time scaling." arXiv:2501.19393.
    https://arxiv.org/abs/2501.19393
19. Dosovitskiy, A., et al. (2020). "An Image is Worth 16x16 Words: Transformers for Image
    Recognition at Scale." arXiv:2010.11929. https://arxiv.org/abs/2010.11929
20. Radford, A., et al. (2021). "Learning Transferable Visual Models From Natural Language
    Supervision." arXiv:2103.00020. https://arxiv.org/abs/2103.00020 — introduces CLIP.
21. Liu, H., Li, C., Wu, Q., & Lee, Y. J. (2023). "Visual Instruction Tuning." arXiv:2304.08485.
    https://arxiv.org/abs/2304.08485
22. Hinton, G., Vinyals, O., & Dean, J. (2015). "Distilling the Knowledge in a Neural Network."
    arXiv:1503.02531. https://arxiv.org/abs/1503.02531
23. Elhage, N., et al. (2021). "A Mathematical Framework for Transformer Circuits." Transformer
    Circuits Thread. https://transformer-circuits.pub/2021/framework/index.html
24. Olsson, C., et al. (2022). "In-context Learning and Induction Heads." Transformer Circuits Thread.
    https://transformer-circuits.pub/2022/in-context-learning-and-induction-heads/index.html
25. Elhage, N., et al. (2022). "Toy Models of Superposition." arXiv:2209.10652.
    https://arxiv.org/abs/2209.10652
26. Templeton, A., et al. (2024). "Scaling Monosemanticity: Extracting Interpretable Features from
    Claude 3 Sonnet." Transformer Circuits Thread.
    https://transformer-circuits.pub/2024/scaling-monosemanticity/index.html
27. Raschka, S. "Ahead of AI" (newsletter). https://magazine.sebastianraschka.com
28. Hugging Face. "Daily Papers." https://huggingface.co/papers
