# Multi-Head Attention and the Transformer Block

Doc 05 built a single attention computation by hand. A real transformer runs many of those side by
side, wraps them with a second kind of layer, adds some plumbing that makes deep stacks trainable,
and gives the model a way to know the order of the words. Together these make a **transformer
block**, and a model like Moss-7B is little more than 32 identical blocks stacked on top of each
other. This doc builds the block one piece at a time — explaining, for each piece, what goes wrong
without it — and finishes by counting every one of Moss-7B's 6,738,415,616 parameters, block by
block, so that the number from doc 01 has no mystery left in it.

You need doc 05 (queries, keys, values, the attention formula) and doc 02 (matrices, activation
functions, gradients).

---

## Why one attention head is not enough

Take the Mosswood question from doc 00 and focus on one token:

```
Why was I charged a late fee on invoice 1042 ?
```

To understand "fee" in context, the model needs at least two different things from the rest of
the sentence. It needs "late", which says *what kind* of fee. And it needs "invoice 1042", which
says *which* fee. These are different relationships: one is "what describes me?", the other is
"what do I belong to?".

A single attention computation produces, for "fee", one row of weights and therefore one weighted
average of value vectors. If it puts 90% of its weight on "late", the information from "1042" is
almost lost; if it splits 50/50, both pieces of information arrive blurred together in one blend.
One soft lookup can only ask one question at a time.

The fix is to run several attention computations in parallel, each with its own W_Q, W_K and W_V,
so that each can learn to ask a different question. Each one is called an **attention head**, and
the whole arrangement is **multi-head attention** [1]. One head might learn to link adjectives to
the nouns they describe, another to link a word to the previous occurrence of the same word,
another to look at the immediately preceding token. Researchers who study trained models do find
heads with recognisable jobs like these, although many heads do something harder to describe [9].

---

## Splitting 4,096 into 32 heads of 128

Running 32 full-size attention computations would cost 32 times as much. Transformers avoid that
by making each head **narrower**. Moss-7B's token vectors have 4,096 entries (`d_model = 4,096`,
doc 01). It has 32 heads, and each head works with queries, keys and values of

```
4,096 ÷ 32 = 128 entries   (the head dimension, d_k)
```

So each head has its own three matrices, each of size 4,096 × 128: they take the full 4,096-entry
token vector and produce a 128-entry query, key or value. Count one head's query matrix:

```
4,096 × 128 = 524,288 parameters
```

and all 32 heads' query matrices together:

```
32 × 524,288 = 16,777,216 = 4,096 × 4,096
```

That is exactly the size of one 4,096 × 4,096 matrix. In practice the 32 per-head matrices *are*
stored side by side as one 4,096 × 4,096 matrix: multiply the token vector by it to get a
4,096-entry result, then cut the result into 32 consecutive slices of 128, one per head. **Multi-head
attention therefore costs no more parameters, and roughly no more arithmetic, than one wide head.**
You get 32 different questions for the price of one.

### Putting the heads back together

Each head runs the doc 05 computation independently and produces a 128-entry output for every
token. The 32 outputs are **concatenated** — laid end to end — back into one 4,096-entry vector:

```
[ head 1 output (128) | head 2 output (128) | ... | head 32 output (128) ]  = 4,096 entries
```

That vector is then multiplied by one more 4,096 × 4,096 matrix, the **output projection**, W_O.
Without it, each head's result would stay stuck in its own 128-entry slice. W_O lets every output
entry draw on every head, so the information each head found can be combined.

That gives attention its four matrices per block, as counted in doc 01:

```
W_Q, W_K, W_V, W_O:   4 × 16,777,216 = 67,108,864 parameters per block
```

```mermaid
flowchart TD
    X["Token vector\n4,096 entries"] --> Q["Times W_Q\n4,096 by 4,096"]
    X --> K["Times W_K\n4,096 by 4,096"]
    X --> V["Times W_V\n4,096 by 4,096"]
    Q --> SPLIT["Cut each result into\n32 slices of 128"]
    K --> SPLIT
    V --> SPLIT
    SPLIT --> H1["Head 1\nattention on 128-wide\nquery, key, value"]
    SPLIT --> H2["Head 2"]
    SPLIT --> H32["... Head 32"]
    H1 --> CAT["Concatenate\n32 times 128 = 4,096"]
    H2 --> CAT
    H32 --> CAT
    CAT --> O["Times W_O\n4,096 by 4,096"]
    O --> OUT["Attention output\n4,096 entries"]
```

### The shapes for one Mosswood call

It helps to see the shapes for a real request. An average Mosswood call has 3,850 tokens (doc 01).
In one block:

| Step | Shape |
|---|---|
| Input: one 4,096-entry vector per token | 3,850 × 4,096 |
| Q, K, V after multiplying by W_Q, W_K, W_V | 3 matrices of 3,850 × 4,096 |
| Cut into heads | 32 heads × 3,850 × 128, for each of Q, K, V |
| Score grid per head, Q × Kᵀ | 32 heads × 3,850 × 3,850 |
| Output per head, weights × V | 32 heads × 3,850 × 128 |
| Concatenated | 3,850 × 4,096 |
| After W_O | 3,850 × 4,096 |

The block's output has exactly the same shape as its input. That is what lets the blocks stack.

---

## The feed-forward network: thinking about each token on its own

Attention moves information **between** tokens. After it, each token's vector holds a blend of
relevant context. The block's second half then processes each token's vector **on its own**, with
a small two-layer neural network called the **feed-forward network** (FFN), or sometimes the MLP
("multi-layer perceptron"). The same network, with the same weights, is applied separately to every
token position.

### The original design: expand, then contract

The original transformer's FFN has two matrices [1]:

1. Multiply the 4,096-entry vector by a 4,096 × 16,384 matrix — **expanding** it to four times the
   width.
2. Apply an **activation function** (doc 02) to every entry. The original used ReLU, which replaces
   negative numbers with zero.
3. Multiply by a 16,384 × 4,096 matrix — **contracting** back to 4,096 entries.

Why expand? The wide middle layer gives the network room: each of the 16,384 middle entries can
learn to respond to some particular pattern in the input vector, and the second matrix decides what
to add to the token's vector when that pattern is present. Geva and colleagues showed that trained
FFNs behave much like a large key-value memory: rows of the first matrix act as "keys" that detect
patterns, and rows of the second act as "values" that are written out when the pattern fires [8].
That is one reason the FFN is thought to hold much of a model's factual knowledge. In Moss-7B the
FFNs hold two-thirds of each block's parameters (doc 01).

Parameter count of this original design at Moss-7B's width:

```
2 × 4,096 × 16,384 = 134,217,728 parameters
```

### The design Moss-7B uses: SwiGLU

Moss-7B, like most current LLMs, uses a variant called **SwiGLU**, which Shazeer found trains to
better quality [5]. It has **three** matrices instead of two:

- **W_gate** (4,096 × 11,008) and **W_up** (4,096 × 11,008) both expand the input;
- the gate's result passes through an activation function called **SiLU** (also called "swish"):
  `SiLU(z) = z × sigmoid(z)`, a smooth version of ReLU — for example SiLU(−2) = −0.238,
  SiLU(0) = 0, SiLU(2) = 1.762;
- the two expanded vectors are multiplied **entry by entry**, so the gate decides how much of each
  "up" entry gets through;
- **W_down** (11,008 × 4,096) contracts back to 4,096.

In one line:

```
FFN(x) = ( SiLU(x × W_gate)  ⊙  (x × W_up) ) × W_down        (⊙ means entry-by-entry multiply)
```

### Why the odd number 11,008

A third matrix would add 50% more parameters if the middle width stayed at 16,384. To keep the
parameter count about the same as the original two-matrix design, the middle width is shrunk to
two-thirds of 16,384 [5][6]:

```
(2/3) × 16,384 = (8/3) × 4,096 = 10,922.67
```

Check that the parameter count is unchanged:

```
3 × 4,096 × 10,922.67 = 134,217,728   — identical to the original 2 × 4,096 × 16,384
```

10,922.67 is not a whole number, and GPUs run fastest when matrix sizes are multiples of a large
power of two. Meta's reference code rounds the width **up to the next multiple of 256** [10]:

```
10,922.67 ÷ 256 = 42.67  →  round up to 43
43 × 256 = 11,008
```

That is where 11,008 comes from. The rounding adds a little:

```
3 × 4,096 × 11,008 = 135,266,304 parameters
```

which is the FFN figure in doc 01.

---

## Residual connections: why deep stacks can be trained at all

### What goes wrong without them

Stack 32 blocks so that each block's output is simply the next block's input. During training,
the gradient — the signal that tells each weight how to change (doc 02) — must travel backwards
from the loss through all 32 blocks. At each block it is multiplied by that block's local
derivative. If a typical block shrinks the signal by a factor of 0.8:

```
0.8^32 = 0.00079
```

the earliest blocks receive less than a thousandth of the signal and barely learn. If a typical
block grows it by 1.25 instead:

```
1.25^32 = 1,262
```

the gradient explodes and training becomes unstable. Very deep plain stacks are notoriously hard
to train for exactly this reason. He and colleagues hit the same wall with image networks and
fixed it with residual connections [2].

### The fix: add, do not replace

A **residual connection** (or skip connection) makes each sub-layer add its result to its input
instead of replacing it:

```
x_new = x + sublayer(x)
```

In a transformer block there are two: one around attention and one around the FFN. Now the
derivative of `x_new` with respect to `x` is `1 + (derivative of sublayer)`. The "1" means there is
always a direct path for the gradient to flow backwards through every block unchanged, however
small the sublayer's own derivative is. Even with 32 blocks, the earliest block hears clearly from
the loss.

### The residual stream

Residual connections also suggest a useful way to picture the whole model. Think of each token as
having one 4,096-entry vector that flows straight from the embedding table to the output, through
all 32 blocks. That vector is the **residual stream**. Each attention layer and each FFN **reads**
from the stream, computes something, and **adds** its result back into the stream; nothing ever
overwrites it. Elhage and colleagues use this picture to analyse what trained models do: layers
communicate with each other by writing to and reading from this shared stream [9].

```mermaid
flowchart LR
    E["Embedding\nof one token"] --> P1(("+"))
    A1["Block 1 attention"] --> P1
    P1 --> P2(("+"))
    F1["Block 1 FFN"] --> P2
    P2 --> DOTS["... 31 more blocks\neach adding to the stream"]
    DOTS --> OUTN["Final vector\nfor this token"]
    E -.->|"reads"| A1
    P1 -.->|"reads"| F1
```

---

## Normalisation: keeping the numbers in a sensible range

Because every layer *adds* to the residual stream, the numbers in a token's vector can drift: some
vectors grow large, others stay small, and the size changes from layer to layer. Sub-layers
trained to expect inputs of a certain size then misbehave. **Normalisation** rescales each token's
vector to a standard size before a sub-layer reads it.

### Layer normalisation, worked

**Layer normalisation** (LayerNorm) [3] takes one token's vector and:

1. subtracts the mean of its entries, so they are centred on zero;
2. divides by their standard deviation, so their spread is 1;
3. multiplies each entry by a learned scale and adds a learned shift (one of each per entry), so
   the model can undo the normalisation where that helps.

Take a 4-entry vector `[2, 4, 6, 8]`:

```
mean = (2 + 4 + 6 + 8) ÷ 4 = 5
differences from the mean: [−3, −1, 1, 3]
variance = (9 + 1 + 1 + 9) ÷ 4 = 5
standard deviation = √5 = 2.236
normalised = [−3, −1, 1, 3] ÷ 2.236 = [−1.342, −0.447, 0.447, 1.342]
```

(Real implementations add a tiny number, such as 0.00001, to the variance before the square root,
so that an all-zero vector does not cause division by zero.)

### RMSNorm, worked

**RMSNorm** [4] simplifies this: it skips subtracting the mean and has no learned shift. It divides
by the **root mean square** — the square root of the average of the squared entries — and then
applies a learned scale:

```
squares: [4, 16, 36, 64], mean of squares = 120 ÷ 4 = 30
root mean square = √30 = 5.477
normalised = [2, 4, 6, 8] ÷ 5.477 = [0.365, 0.730, 1.095, 1.461]
```

The vector keeps its direction (it is just shrunk), and its size becomes standard. Zhang and
Sennrich found that RMSNorm trains about as well as LayerNorm while being cheaper to compute [4],
and Moss-7B, like the Llama family, uses it [6]. Each RMSNorm has one learned scale per entry:
4,096 parameters.

### Where the normalisation goes: before or after

The original transformer normalised **after** each residual addition — "post-norm":

```
x = Norm( x + sublayer(x) )
```

That works, but it trains unstably in deep models unless the learning rate starts very small and is
raised gradually (a "warm-up"). Most current LLMs normalise **before** each sub-layer — "pre-norm":

```
x = x + sublayer( Norm(x) )
```

Xiong and colleagues showed why pre-norm is more stable: it leaves the residual path itself
untouched, so gradients flow through it cleanly, and training needs less careful tuning [7].
Moss-7B is pre-norm.

---

## Position: telling the model what order the words are in

### Attention by itself cannot see order

Go back to doc 05's attention computation and shuffle the input rows. The scores are dot products
between rows, and softmax and the weighted average do not care what order the rows arrive in, so
the outputs come out shuffled the same way — but otherwise identical. Without the causal mask, the
model literally cannot tell

```
Mosswood paid the vendor
the vendor paid Mosswood
```

apart: same tokens, same set of vectors, same results. Those two sentences mean opposite things for
an accounting product. (The causal mask gives a little positional information, since each token sees
a different number of predecessors, but nowhere near enough.) The model needs to be told explicitly
where each token is.

### Option 1: add a fixed pattern (sinusoidal encoding)

The original transformer added a **positional encoding** to each token's embedding: a vector that
depends only on the position, built from sine and cosine waves of different frequencies [1]. For
position `pos` and entry pairs `i = 0, 1, 2, …`:

```
entry 2i   = sin( pos ÷ 10000^(2i / d_model) )
entry 2i+1 = cos( pos ÷ 10000^(2i / d_model) )
```

With a toy width of 4, there are two pairs. Pair 0 uses frequency 1 (`10000^0 = 1`); pair 1 uses
frequency 1/100 (`10000^(2/4) = 100`). The first four positions get:

| Position | sin(pos) | cos(pos) | sin(pos/100) | cos(pos/100) |
|---|---|---|---|---|
| 0 | 0.000 | 1.000 | 0.000 | 1.000 |
| 1 | 0.841 | 0.540 | 0.010 | 1.000 |
| 2 | 0.909 | −0.416 | 0.020 | 1.000 |
| 3 | 0.141 | −0.990 | 0.030 | 1.000 |

The fast pair changes a lot from one position to the next, so it distinguishes neighbours; the slow
pair barely moves over short distances but keeps changing over hundreds of positions, so it
distinguishes far-apart positions. Like the hands of a clock, the combination gives each position a
unique pattern.

### Option 2: learn a vector per position

GPT-2 and BERT instead **learned** one vector per position, stored in a table just like the token
embeddings: GPT-2 had 1,024 positions, BERT 512 [11]. Vaswani and colleagues had tried this and
found it worked about as well as sinusoids [1]. Its weakness is hard: a model trained with 1,024
position vectors has no vector at all for position 1,025.

### Option 3: rotate queries and keys (RoPE)

Both options above add position to the token vector once, at the bottom of the model. What attention
really needs, though, is *relative* position: "this key is 3 tokens before me" matters more than
"this key is at absolute position 1,042". **Rotary position embedding** (RoPE), from Su and
colleagues [12], builds that directly into the attention scores, and it is what Moss-7B uses.

The idea: treat each query and key as a list of pairs of numbers, think of each pair as an arrow in
two dimensions, and **rotate** the arrow by an angle proportional to the token's position. A token
at position *m* has its pairs rotated by *m × θ*, where θ is a fixed angle per pair.

Here is why that gives relative position. Take one pair with θ = 0.5 radians, a query `[1, 0]` at
position 3 and a key `[1, 0]` at position 1:

```
query rotated by 3 × 0.5 = 1.5 rad:  [cos 1.5, sin 1.5] = [0.071, 0.997]
key   rotated by 1 × 0.5 = 0.5 rad:  [cos 0.5, sin 0.5] = [0.878, 0.479]
dot product = 0.071 × 0.878 + 0.997 × 0.479 = 0.540
```

Now move both tokens 7 positions later — query at 10, key at 8:

```
query rotated by 5.0 rad:  [cos 5.0, sin 5.0] = [ 0.284, −0.959]
key   rotated by 4.0 rad:  [cos 4.0, sin 4.0] = [−0.654, −0.757]
dot product = 0.284 × (−0.654) + (−0.959) × (−0.757) = 0.540
```

The same score. The dot product of two rotated arrows depends only on the **difference** of their
angles — here always 2 × 0.5 = 1.0 rad, and cos 1.0 = 0.540 — so the attention score depends on how
far apart the tokens are, not where they sit in the prompt.

In Moss-7B each 128-entry head has 64 pairs, each with a different θ, from fast-rotating pairs (θ =
1 radian per position) to very slow ones (θ = 10000^(−126/128) ≈ 0.000115 radians per position)
[12]. Like the sinusoidal clock hands, the mix lets the model sense both short and long distances.
RoPE has **no learned parameters**; it is a fixed rotation applied to queries and keys inside every
attention layer. Doc 18 discusses how RoPE is stretched to support longer contexts than a model was
trained on.

---

## The whole block

Here is one Moss-7B block, with every piece in place. The input is one 4,096-entry vector per token
— the residual stream — and the output has the same shape.

```mermaid
flowchart TD
    IN["Residual stream in\none 4,096-entry vector per token"] --> N1["RMSNorm"]
    N1 --> ATT["Multi-head causal attention\n32 heads of 128\nRoPE applied to queries and keys"]
    ATT --> ADD1(("+"))
    IN --> ADD1
    ADD1 --> N2["RMSNorm"]
    N2 --> FFN["SwiGLU feed-forward\n4,096 to 11,008 to 4,096\napplied to each token separately"]
    FFN --> ADD2(("+"))
    ADD1 --> ADD2
    ADD2 --> OUT["Residual stream out\nsame shape as the input"]
```

As code, a block is a few lines. This sketch omits details such as caching, but it is faithful to
the order of operations:

```python
def block(x):                       # x: one 4,096-entry vector per token
    x = x + attention(rmsnorm_1(x)) # mix information between tokens
    x = x + ffn(rmsnorm_2(x))       # process each token on its own
    return x
```

Attention is the only place in the entire model where tokens exchange information. Everything else
— the normalisations, the FFN, the residual additions — works on each token's vector independently.

---

## Stacking 32 blocks and producing the logits

The whole model is:

1. Look up each token's embedding (doc 04): a 4,096-entry vector per token.
2. Pass the vectors through block 1, then block 2, … then block 32. Each block refines the
   residual stream.
3. Apply one final RMSNorm.
4. Multiply each token's final vector by the **output matrix** (4,096 × 32,000), sometimes called
   the "unembedding" or "LM head". This produces 32,000 scores — the **logits** — one per vocabulary
   entry. Softmax turns the logits at the last position into the next-token probabilities that
   doc 08 samples from.

Some models reuse the embedding table as the output matrix ("weight tying"); OpenAI's released GPT-2
models are a well-known example. Llama 2, and therefore Moss-7B, keeps them separate — you can see
it in the published parameter count [6] — which is why the output matrix appears as its
own line in the count below.

```mermaid
flowchart TD
    T["Token IDs"] --> EMB["Embedding table\n32,000 by 4,096"]
    EMB --> B1["Block 1"]
    B1 --> B2["Block 2"]
    B2 --> BD["... blocks 3 to 31"]
    BD --> B32["Block 32"]
    B32 --> FN["Final RMSNorm"]
    FN --> LM["Output matrix\n4,096 by 32,000"]
    LM --> LOG["32,000 logits\nper position"]
```

Why stack the *same design* 32 times rather than building one huge block? Each block can only do
one round of "gather information, then process it". Many tasks need several rounds: find the
invoice number, then find what was said about that invoice, then compare its dates with the payment
terms. Depth gives the model room to compose simple steps into longer chains.

---

## Counting Moss-7B's parameters, piece by piece

Now every parameter has a home. Here is the full count, matching doc 01.

**Per head** (to see how attention divides):

| Piece | Shape | Parameters |
|---|---|---|
| One head's W_Q slice | 4,096 × 128 | 524,288 |
| One head's W_K slice | 4,096 × 128 | 524,288 |
| One head's W_V slice | 4,096 × 128 | 524,288 |
| One head's share of W_O | 128 × 4,096 | 524,288 |
| One head, total | | 2,097,152 |
| 32 heads | | 67,108,864 |

**Per block:**

| Piece | Shape | Parameters |
|---|---|---|
| RMSNorm before attention | 4,096 | 4,096 |
| W_Q, W_K, W_V, W_O | 4 × (4,096 × 4,096) | 67,108,864 |
| RMSNorm before FFN | 4,096 | 4,096 |
| W_gate | 4,096 × 11,008 | 45,088,768 |
| W_up | 4,096 × 11,008 | 45,088,768 |
| W_down | 11,008 × 4,096 | 45,088,768 |
| RoPE | none learned | 0 |
| **One block** | | **202,383,360** |

Check: 4,096 + 67,108,864 + 4,096 + 3 × 45,088,768 = 202,383,360. (Moss-7B, like Llama 2, has no
bias terms — the small extra numbers some layers add after multiplying — so there is nothing else
to count.)

**Whole model:**

| Piece | Calculation | Parameters |
|---|---|---|
| Embedding table | 32,000 × 4,096 | 131,072,000 |
| 32 blocks | 32 × 202,383,360 | 6,476,267,520 |
| Final RMSNorm | 4,096 | 4,096 |
| Output matrix | 4,096 × 32,000 | 131,072,000 |
| **Total** | | **6,738,415,616** |

The same number as doc 01: 6,738,415,616. Three observations worth keeping:

- **The FFN holds 135,266,304 ÷ 202,383,360 = 66.8% of each block.** Attention, the part this
  primer spent all of doc 05 on, is the smaller share.
- **The model's size depends on `d_model` squared.** Every big matrix is 4,096 by something
  proportional to 4,096. Doubling the width roughly quadruples each block.
- **Context length adds no parameters.** RoPE is a fixed rotation, so the same 6.74 billion
  parameters process 10 tokens or 4,096. What grows with context is compute (doc 05) and the
  key-value cache (doc 12), not the model.

---

## Common misconceptions

1. **"More heads means a bigger model."** Heads split a fixed width; 32 heads of 128 have the same
   parameters as one head of 4,096.
2. **"Attention is where the knowledge lives."** Two-thirds of each block is the feed-forward
   network, which behaves like a large learned memory; attention mostly routes information.
3. **"Residual connections are an optimisation detail."** Without them, gradients vanish or explode
   across 32 blocks and the model does not train.
4. **"The model knows word order because text is a sequence."** Attention is order-blind; position
   must be injected, and in Moss-7B it is injected by rotating queries and keys (RoPE).
5. **"A longer context window means a bigger model."** It means more compute and more cache per
   request, not more parameters.

---

## What to take away

1. **Multi-head attention runs many narrow attention computations in parallel**, so the model can
   ask several different questions at once. Moss-7B splits 4,096 into 32 heads of 128 at no extra
   parameter cost, then mixes the heads with W_O.
2. **The feed-forward network processes each token separately** — expand, activate, contract — and
   holds two-thirds of each block's parameters. Moss-7B's SwiGLU uses three matrices with a middle
   width of 11,008 = (8/3) × 4,096 rounded up to a multiple of 256.
3. **Residual connections add each sub-layer's result to its input**, giving gradients a direct
   path through all 32 blocks and creating the residual stream that every layer reads from and
   writes to.
4. **Normalisation keeps vectors at a standard size.** Moss-7B uses RMSNorm, placed before each
   sub-layer (pre-norm), which trains more stably than the original post-norm.
5. **Attention cannot see order on its own.** Positions are added as sinusoids, as learned vectors,
   or — in Moss-7B — by rotating queries and keys so that scores depend on relative distance.
6. **A block is: x = x + attention(norm(x)); x = x + ffn(norm(x)).** The model is an embedding
   table, 32 such blocks, a final norm and an output matrix.
7. **Every one of the 6,738,415,616 parameters is accounted for**: 131,072,000 for embeddings,
   202,383,360 per block, 4,096 for the final norm and 131,072,000 for the output matrix.

Next: [07-the-three-transformer-families.md](07-the-three-transformer-families.md), which shows how
the same block is arranged into three different kinds of model, and which kind to use for what.

---

## Sources and further reading

**Good first reads for a beginner:** [9] is demanding but its first sections give the clearest
account of the residual stream; for a gentler start, rewatch the 3Blue1Brown transformer videos
cited in doc 05, then read the model code in [10], which is under 500 lines and matches this doc
piece for piece.

1. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762 — multi-head attention, the original FFN, post-norm residual
   blocks and sinusoidal positional encoding.
2. He, K., Zhang, X., Ren, S., & Sun, J. (2015). "Deep Residual Learning for Image Recognition."
   arXiv:1512.03385. https://arxiv.org/abs/1512.03385
3. Ba, J. L., Kiros, J. R., & Hinton, G. E. (2016). "Layer Normalization." arXiv:1607.06450.
   https://arxiv.org/abs/1607.06450
4. Zhang, B., & Sennrich, R. (2019). "Root Mean Square Layer Normalization." arXiv:1910.07467.
   https://arxiv.org/abs/1910.07467
5. Shazeer, N. (2020). "GLU Variants Improve Transformer." arXiv:2002.05202.
   https://arxiv.org/abs/2002.05202 — SwiGLU, and shrinking the hidden width by two-thirds to keep
   the parameter count constant.
6. Touvron, H., et al. (2023). "Llama 2: Open Foundation and Fine-Tuned Chat Models."
   arXiv:2307.09288. https://arxiv.org/abs/2307.09288 — uses pre-norm RMSNorm, SwiGLU and RoPE,
   inherited from the first LLaMA paper (arXiv:2302.13971).
7. Xiong, R., et al. (2020). "On Layer Normalization in the Transformer Architecture."
   arXiv:2002.04745. https://arxiv.org/abs/2002.04745
8. Geva, M., Schuster, R., Berant, J., & Levy, O. (2020). "Transformer Feed-Forward Layers Are
   Key-Value Memories." arXiv:2012.14913. https://arxiv.org/abs/2012.14913
9. Elhage, N., et al. (2021). "A Mathematical Framework for Transformer Circuits." Transformer
   Circuits Thread. https://transformer-circuits.pub/2021/framework/index.html
10. Meta. Llama reference implementation, `llama/model.py` (the `multiple_of = 256` rounding of the
    feed-forward width). https://github.com/meta-llama/llama
11. Radford, A., Wu, J., Child, R., Luan, D., Amodei, D., & Sutskever, I. (2019). "Language Models
    are Unsupervised Multitask Learners." OpenAI.
    https://cdn.openai.com/better-language-models/language_models_are_unsupervised_multitask_learners.pdf
    — GPT-2's 1,024 learned positions; BERT's 512 are described in Devlin et al. (2018),
    arXiv:1810.04805.
12. Su, J., Lu, Y., Pan, S., Murtadha, A., Wen, B., & Liu, Y. (2021). "RoFormer: Enhanced
    Transformer with Rotary Position Embedding." arXiv:2104.09864.
    https://arxiv.org/abs/2104.09864
