# Build a Tiny GPT

Everything in docs 03 to 08 — tokens, embeddings, attention, the transformer block, decoding — can
feel abstract until you have seen it run. This doc gives you a complete GPT in one file of about
two hundred lines of Python, small enough to train on a laptop's CPU in about a minute, and walks
through it line by line. You will train it on Mosswood-style help-centre sentences, read its loss
curve, sample from it at different temperatures, and then break it on purpose in three ways to see
which parts matter and why.

The model is a miniature of Moss-7B. It has the same parts in the same order: an embedding table,
a stack of transformer blocks, each with causal self-attention and a feed-forward network, a final
normalisation and an output matrix. The differences are size and a few modern refinements, which
the last section lists. When you finish, the description of Moss-7B in doc 01 should read as a
list of settings for a program you have already seen.

You need Python 3.9 or later and PyTorch. You do not need a GPU or any downloaded data.

---

## What you will build, and how it compares with Moss-7B

The program builds a **character-level** GPT: its tokens are single characters rather than the
sub-word pieces doc 03 describes. That makes the tokenizer three lines long and keeps the
vocabulary tiny, at the cost of making the model work harder to spell words. Here is the tiny model
next to Moss-7B from doc 01.

| Setting | Tiny GPT | Moss-7B | Explained in |
|---|---|---|---|
| Tokens | Single characters | Sub-word pieces (BPE) | Doc 03 |
| Vocabulary size | 45 | 32,000 | Doc 03 |
| Model width, `d_model` | 64 | 4,096 | Doc 04 |
| Blocks | 4 | 32 | Doc 06 |
| Attention heads | 4 | 32 | Doc 06 |
| Head size | 16 | 128 | Doc 06 |
| Context window | 64 characters | 4,096 tokens | Doc 13 |
| Feed-forward | 2 matrices, hidden width 256, GELU | 3 matrices, hidden width 11,008, SwiGLU | Doc 06 |
| Normalisation | LayerNorm | RMSNorm | Doc 06 |
| Positions | Learned position table | Rotary embeddings (RoPE) | Doc 06 |
| Parameters | 209,965 | 6,738,415,616 | This doc, doc 01 |

Moss-7B has about 32,093 times as many parameters (6,738,415,616 ÷ 209,965 = 32,093). The
architecture, though, is recognisably the same, and the code below is close to what the GPT-2 paper
describes [4], which is itself a direct descendant of the original transformer's decoder [3].

---

## Setting up

Install PyTorch, the library that provides tensors (multi-dimensional arrays of numbers), automatic
gradients and neural-network building blocks [6]:

```bash
pip install torch
```

Save the program below as `tiny_gpt.py` (it is also in this collection at
[`code/tiny_gpt.py`](code/tiny_gpt.py)) and run it:

```bash
python tiny_gpt.py
```

On the laptop used to write this doc, a full run took about 50 seconds on the CPU. Your times and,
slightly, your numbers will differ: PyTorch's random number generation and arithmetic can vary
between versions and hardware, even with a fixed seed.

---

## The whole program

Read it once quickly, top to bottom, without trying to understand every line. The sections after
it explain each part and name the doc that teaches the idea behind it.

```python
"""tiny_gpt.py: a complete character-level GPT, small enough to train on a laptop CPU.

Run:  python tiny_gpt.py
Needs: Python 3.9+ and PyTorch (pip install torch). No downloads.
"""
import math
import random

import torch
import torch.nn as nn
import torch.nn.functional as F

# ---------------------------------------------------------------- settings
SEED = 1337
BLOCK_SIZE = 64      # context window, in characters
BATCH_SIZE = 32      # sequences per training step
N_EMBD = 64          # width of each token's vector (d_model)
N_HEAD = 4           # attention heads per block
N_LAYER = 4          # transformer blocks
DROPOUT = 0.0
LEARNING_RATE = 1e-3
MAX_STEPS = 3000
EVAL_EVERY = 250
EVAL_BATCHES = 20
CAUSAL = True        # exercise: set to False and watch validation loss
USE_POSITION = True  # exercise: set to False and see what the model loses

torch.manual_seed(SEED)
random.seed(SEED)

# ---------------------------------------------------------------- data
def make_corpus(n_sentences=6000):
    """Deterministic, Mosswood-style help-centre sentences."""
    rng = random.Random(SEED)
    things = ["invoice", "bill", "payment", "estimate", "receipt"]
    numbers = [str(n) for n in range(1001, 1100)]
    days = ["3", "7", "10", "14", "21", "30"]
    months = ["January", "March", "June", "September", "November"]
    templates = [
        "Your {t} {n} is due on {d} {m}.",
        "Invoice {n} was paid {d} days late, so a late fee was added.",
        "A late fee is added after {d} days.",
        "You can change late fees under Settings, Invoices, Reminders and fees.",
        "To send {t} {n} again, open it and choose Send.",
        "Payment for {t} {n} was received on {d} {m}.",
        "Reminders are sent {d} days before the due date.",
        "If {t} {n} is overdue, the customer sees a reminder.",
    ]
    lines = []
    for _ in range(n_sentences):
        tpl = rng.choice(templates)
        lines.append(tpl.format(t=rng.choice(things), n=rng.choice(numbers),
                                d=rng.choice(days), m=rng.choice(months)))
    return "\n".join(lines) + "\n"

text = make_corpus()
chars = sorted(set(text))
vocab_size = len(chars)
stoi = {ch: i for i, ch in enumerate(chars)}   # character -> token ID
itos = {i: ch for ch, i in stoi.items()}       # token ID -> character

def encode(s):
    return [stoi[c] for c in s]

def decode(ids):
    return "".join(itos[i] for i in ids)

data = torch.tensor(encode(text), dtype=torch.long)
split = int(0.9 * len(data))
train_data, val_data = data[:split], data[split:]

def get_batch(which):
    source = train_data if which == "train" else val_data
    starts = torch.randint(len(source) - BLOCK_SIZE - 1, (BATCH_SIZE,))
    x = torch.stack([source[s:s + BLOCK_SIZE] for s in starts])
    y = torch.stack([source[s + 1:s + BLOCK_SIZE + 1] for s in starts])
    return x, y   # y is x shifted left by one: the "next character" at every position

# ---------------------------------------------------------------- model
class CausalSelfAttention(nn.Module):
    def __init__(self):
        super().__init__()
        self.qkv = nn.Linear(N_EMBD, 3 * N_EMBD)   # queries, keys, values in one matrix
        self.proj = nn.Linear(N_EMBD, N_EMBD)      # combines the heads' outputs
        mask = torch.tril(torch.ones(BLOCK_SIZE, BLOCK_SIZE))
        self.register_buffer("mask", mask.view(1, 1, BLOCK_SIZE, BLOCK_SIZE))

    def forward(self, x):
        B, T, C = x.shape                          # batch, time (positions), channels
        q, k, v = self.qkv(x).split(N_EMBD, dim=2)
        hs = C // N_HEAD                           # head size
        q = q.view(B, T, N_HEAD, hs).transpose(1, 2)   # (B, heads, T, hs)
        k = k.view(B, T, N_HEAD, hs).transpose(1, 2)
        v = v.view(B, T, N_HEAD, hs).transpose(1, 2)
        att = (q @ k.transpose(-2, -1)) / math.sqrt(hs)   # (B, heads, T, T) scores
        if CAUSAL:
            att = att.masked_fill(self.mask[:, :, :T, :T] == 0, float("-inf"))
        att = F.softmax(att, dim=-1)               # each row now sums to 1
        y = att @ v                                # weighted average of values
        y = y.transpose(1, 2).contiguous().view(B, T, C)   # glue heads back together
        return self.proj(y)

class FeedForward(nn.Module):
    def __init__(self):
        super().__init__()
        self.net = nn.Sequential(
            nn.Linear(N_EMBD, 4 * N_EMBD), nn.GELU(),
            nn.Linear(4 * N_EMBD, N_EMBD), nn.Dropout(DROPOUT))

    def forward(self, x):
        return self.net(x)

class Block(nn.Module):
    def __init__(self):
        super().__init__()
        self.ln1 = nn.LayerNorm(N_EMBD)
        self.attn = CausalSelfAttention()
        self.ln2 = nn.LayerNorm(N_EMBD)
        self.ffwd = FeedForward()

    def forward(self, x):
        x = x + self.attn(self.ln1(x))   # pre-norm, then residual add
        x = x + self.ffwd(self.ln2(x))
        return x

class TinyGPT(nn.Module):
    def __init__(self):
        super().__init__()
        self.tok_emb = nn.Embedding(vocab_size, N_EMBD)
        self.pos_emb = nn.Embedding(BLOCK_SIZE, N_EMBD)
        self.blocks = nn.Sequential(*[Block() for _ in range(N_LAYER)])
        self.ln_f = nn.LayerNorm(N_EMBD)
        self.head = nn.Linear(N_EMBD, vocab_size)

    def forward(self, idx, targets=None):
        B, T = idx.shape
        x = self.tok_emb(idx)                                    # (B, T, C)
        if USE_POSITION:
            x = x + self.pos_emb(torch.arange(T, device=idx.device))
        x = self.blocks(x)
        logits = self.head(self.ln_f(x))                         # (B, T, vocab)
        loss = None
        if targets is not None:
            loss = F.cross_entropy(logits.view(B * T, -1), targets.view(B * T))
        return logits, loss

    @torch.no_grad()
    def generate(self, idx, max_new_tokens, temperature=1.0, top_k=None):
        for _ in range(max_new_tokens):
            context = idx[:, -BLOCK_SIZE:]                       # crop to the window
            logits, _ = self(context)
            logits = logits[:, -1, :] / temperature              # last position only
            if top_k is not None:
                kth = torch.topk(logits, top_k).values[:, -1, None]
                logits[logits < kth] = float("-inf")
            probs = F.softmax(logits, dim=-1)
            next_id = torch.multinomial(probs, num_samples=1)    # draw one token
            idx = torch.cat([idx, next_id], dim=1)               # append and loop
        return idx

# ---------------------------------------------------------------- training
@torch.no_grad()
def estimate_loss(model):
    model.eval()
    out = {}
    for which in ("train", "val"):
        losses = [model(*get_batch(which))[1].item() for _ in range(EVAL_BATCHES)]
        out[which] = sum(losses) / len(losses)
    model.train()
    return out

def main():
    model = TinyGPT()
    n_params = sum(p.numel() for p in model.parameters())
    print(f"characters in corpus: {len(text):,}   vocabulary: {vocab_size}")
    print(f"parameters: {n_params:,}   ln(vocab) = {math.log(vocab_size):.3f}")
    optimizer = torch.optim.AdamW(model.parameters(), lr=LEARNING_RATE)
    for step in range(MAX_STEPS + 1):
        if step % EVAL_EVERY == 0:
            losses = estimate_loss(model)
            print(f"step {step:5d}   train loss {losses['train']:.3f}   val loss {losses['val']:.3f}")
        if step == MAX_STEPS:
            break
        x, y = get_batch("train")
        _, loss = model(x, y)
        optimizer.zero_grad(set_to_none=True)
        loss.backward()
        optimizer.step()
    prompt = torch.tensor([encode("Invoice 10")], dtype=torch.long)
    for temperature in (0.5, 1.0, 1.5):
        out = model.generate(prompt, 160, temperature=temperature, top_k=None)
        print(f"\n--- temperature {temperature} ---\n{decode(out[0].tolist())}")

if __name__ == "__main__":
    main()
```

---

## Part 1: the settings

The block at the top fixes every size in the model. Each one has a direct counterpart in doc 01's
table for Moss-7B.

- `SEED = 1337` fixes the random number generator, so that the corpus, the starting weights and the
  training batches are the same on every run. Without it you could not compare two runs fairly.
- `BLOCK_SIZE = 64` is the **context window**: the most characters the model can look at when
  predicting the next one. Moss-7B's is 4,096 tokens.
- `BATCH_SIZE = 32` means each training step looks at 32 windows of text at once. Processing many
  examples together makes better use of the hardware and gives a less noisy estimate of which
  direction to adjust the weights (doc 02).
- `N_EMBD = 64` is the width of the vector that represents each character inside the model —
  `d_model` in doc 01.
- `N_HEAD = 4` and `N_LAYER = 4` are the number of attention heads per block and the number of
  blocks.
- `DROPOUT = 0.0` turns off **dropout**, a technique that randomly zeroes some values during
  training to discourage memorisation. This corpus is generated from templates, so there is
  nothing to memorise that would not also appear in the validation text; dropout would only slow
  learning here.
- `LEARNING_RATE = 1e-3` is how large a step the optimiser takes each time (doc 02). An earlier
  draft of this doc used `3e-3`; it reached a similar loss but produced visibly more spelling
  errors in samples, such as "late feeee", because the weights kept jumping around the best
  setting instead of settling into it.
- `MAX_STEPS = 3000`, `EVAL_EVERY = 250` and `EVAL_BATCHES = 20` control how long training runs and
  how often, and how carefully, it measures progress.
- `CAUSAL` and `USE_POSITION` are switches for the experiments later in this doc. Leave them `True`
  for a normal run.

---

## Part 2: the training text and the tokenizer

### Why the training text is generated inside the program

`make_corpus` writes 6,000 sentences from eight templates, filling in a document type, a number
from 1001 to 1099, a number of days and a month. The result reads like a very repetitive help
centre:

```
Invoice 1042 was paid 14 days late, so a late fee was added.
Reminders are sent 7 days before the due date.
Payment for receipt 1077 was received on 3 June.
```

Generating the text has three advantages for learning. Nothing needs downloading. The text is
identical on every machine because the generator is seeded. And — most useful — you know *exactly*
what the "true" rules of this tiny language are, so you can check every sample the model produces
against them, which this doc does below.

The corpus has **309,549 characters** (measured on this run) using **45 distinct characters**:
letters, digits, space, comma, full stop and the newline.

### The tokenizer is a lookup table

```python
chars = sorted(set(text))
vocab_size = len(chars)
stoi = {ch: i for i, ch in enumerate(chars)}   # character -> token ID
itos = {i: ch for ch, i in stoi.items()}       # token ID -> character
```

`chars` is the sorted list of distinct characters. `stoi` ("string to integer") maps each
character to its position in that list, which becomes its **token ID**; `itos` maps back.
`encode` turns text into a list of IDs and `decode` turns IDs back into text. That is a complete,
working tokenizer.

Doc 03 explains why real models do not do this. Character tokens make sequences long — "late fee"
is 8 tokens here but about 2 for Moss-7B — and long sequences cost more attention computation and
use up the context window faster. Sub-word tokenizers such as byte-pair encoding trade a bigger
vocabulary for shorter sequences. For a 64-character window and a 45-character alphabet, the
simple version is the right choice.

### Training and validation text

```python
data = torch.tensor(encode(text), dtype=torch.long)
split = int(0.9 * len(data))
train_data, val_data = data[:split], data[split:]
```

The first 90% of the characters (278,594) are used for training and the last 10% (30,955) for
**validation**: text the model never trains on, used only to measure how well it does on unseen
data. If training loss keeps falling while validation loss rises, the model is memorising its
training text rather than learning the rules (doc 02; scenario F-03 in doc 11 is the same
symptom during fine-tuning).

### A batch is many windows, and each window is 64 training examples

```python
def get_batch(which):
    source = train_data if which == "train" else val_data
    starts = torch.randint(len(source) - BLOCK_SIZE - 1, (BATCH_SIZE,))
    x = torch.stack([source[s:s + BLOCK_SIZE] for s in starts])
    y = torch.stack([source[s + 1:s + BLOCK_SIZE + 1] for s in starts])
    return x, y
```

`get_batch` picks 32 random starting points and cuts a 64-character window `x` at each. The
targets `y` are the same windows shifted one character to the left. Take a short window to see why:

```
x:  I n v o i c e _ 1 0 4 2
y:  n v o i c e _ 1 0 4 2 _
```

(`_` marks a space.) At position 0 the model sees "I" and must predict "n". At position 4 it has
seen "Invoi" and must predict "c". At position 10 it has seen "Invoice 104" and must predict "2".
**One window of 64 characters gives 64 separate next-character predictions**, each with a
different amount of context, all computed in a single pass. This is the training efficiency the
transformer was built for (doc 00), and it only works because of the causal mask described in
Part 3: position 4 must not be allowed to look at position 5, which is the answer.

Each batch is therefore a grid of 32 × 64 = 2,048 predictions.

---

## Part 3: the model, from the bottom up

```mermaid
flowchart TD
    IN["Token IDs\nshape 32 × 64"] --> TE["Token embedding\n45 × 64 table"]
    IN --> PE["Position embedding\n64 × 64 table"]
    TE --> ADD["Add"]
    PE --> ADD
    ADD --> B1["Block 1"]
    B1 --> B2["Block 2"]
    B2 --> B3["Block 3"]
    B3 --> B4["Block 4"]
    B4 --> LN["Final LayerNorm"]
    LN --> HD["Output matrix\n64 × 45"]
    HD --> LG["Logits\nshape 32 × 64 × 45"]
    LG --> CE["Cross-entropy loss\nagainst targets y"]
```

### Embeddings: what each character is, and where it is

```python
self.tok_emb = nn.Embedding(vocab_size, N_EMBD)
self.pos_emb = nn.Embedding(BLOCK_SIZE, N_EMBD)
```

`nn.Embedding(45, 64)` is a table of 45 rows and 64 columns, filled with small random numbers at
the start. Looking up token ID 7 returns row 7: a vector of 64 numbers. Training adjusts these
numbers so that characters used in similar ways end up with similar vectors (doc 04).

The second table has one row per *position* in the window, 0 to 63. In `forward`, the two lookups
are added:

```python
x = self.tok_emb(idx)                                    # (B, T, C)
if USE_POSITION:
    x = x + self.pos_emb(torch.arange(T, device=idx.device))
```

After this line, the vector at each position says both "this is the letter e" and "this is the
fifth character of the window". Without the position table, attention would see the characters as
an unordered bag (doc 06). The comment `(B, T, C)` records the **shape** of the result: batch size
(32), time steps or positions (64), and channels, meaning vector width (64). Keeping track of
shapes is most of the work in reading model code.

Moss-7B does not use a learned position table; it uses rotary position embeddings, which encode
position by rotating the query and key vectors inside attention (doc 06). A learned table, as used
by GPT-2 [4], is simpler to read and works well when the context window is fixed and short.

### Causal self-attention: each position gathers from earlier positions

This is the heart of the model and the subject of doc 05. Follow the shapes with B = 32, T = 64,
C = 64 and 4 heads.

```python
q, k, v = self.qkv(x).split(N_EMBD, dim=2)
```

`self.qkv` is one `nn.Linear(64, 192)` layer — a 64 × 192 matrix plus 192 biases. Multiplying each
position's 64-number vector by it gives 192 numbers, which `split` cuts into three vectors of 64:
the **query** (what this position is looking for), the **key** (what this position offers to
others) and the **value** (what this position passes on if chosen). Doing all three in one matrix
is the same arithmetic as three separate 64 × 64 matrices; it is just faster. Moss-7B's four
attention matrices in doc 01 are exactly these three plus `proj` below, at 4,096 wide.

```python
hs = C // N_HEAD                           # head size
q = q.view(B, T, N_HEAD, hs).transpose(1, 2)   # (B, heads, T, hs)
```

`hs` is 64 ÷ 4 = 16. The `view` cuts each 64-number vector into 4 pieces of 16, one per head, and
`transpose` moves the head dimension forward so that each head can be processed as an independent
attention computation over its own 16-number slices. Each head can learn to look for something
different — one might track "what word am I inside", another "what number came after Invoice"
(doc 06).

```python
att = (q @ k.transpose(-2, -1)) / math.sqrt(hs)   # (B, heads, T, T) scores
```

For every head, this multiplies every query by every key: a 64 × 64 grid of **scores** per head,
where row *i*, column *j* says how relevant position *j* is to position *i*. For the whole batch
that is 32 × 4 × 64 × 64 = 524,288 scores per block. Dividing by √16 = 4 keeps the scores from
growing with the head size; without it, softmax becomes extremely peaked early in training and
learning stalls (doc 05; the original paper gives the reason [3]).

```python
if CAUSAL:
    att = att.masked_fill(self.mask[:, :, :T, :T] == 0, float("-inf"))
```

`self.mask` is a lower-triangular matrix of ones, built once by `torch.tril` and stored with the
model as a **buffer** — saved with the model but never trained. Every score above the diagonal,
meaning position *j* is later than position *i*, is set to minus infinity. After softmax, minus
infinity becomes exactly zero weight. This is the **causal mask** (doc 05): it is what stops
position 4 from looking at position 5, the answer it is being trained to predict. Experiment 1
below shows what happens without it.

```python
att = F.softmax(att, dim=-1)               # each row now sums to 1
y = att @ v                                # weighted average of values
```

Softmax turns each row of scores into weights that are positive and sum to 1 (doc 02). Multiplying
by `v` gives, for each position, a weighted average of the value vectors of itself and all earlier
positions. That average is the information the position "gathered" from its context.

```python
y = y.transpose(1, 2).contiguous().view(B, T, C)   # glue heads back together
return self.proj(y)
```

The four heads' 16-number outputs are placed side by side again to make 64 numbers, and `proj`, a
64 × 64 matrix, mixes them. (`contiguous()` only rearranges the numbers in memory so that `view`
can work; it changes no values.)

### The feed-forward network: each position thinks on its own

```python
self.net = nn.Sequential(
    nn.Linear(N_EMBD, 4 * N_EMBD), nn.GELU(),
    nn.Linear(4 * N_EMBD, N_EMBD), nn.Dropout(DROPOUT))
```

Attention moves information *between* positions. The feed-forward network then processes each
position *separately*: widen the 64 numbers to 256, apply a non-linear function, narrow back to
64. GELU is a smooth version of the "set negatives to zero" activation from doc 02 [10]. The
widening factor of 4 comes from the original transformer [3]. Moss-7B uses the three-matrix SwiGLU
variant instead, and, as doc 01 showed, two-thirds of its parameters live in this part of each
block (doc 06).

### The block: normalise, transform, add back

```python
def forward(self, x):
    x = x + self.attn(self.ln1(x))   # pre-norm, then residual add
    x = x + self.ffwd(self.ln2(x))
    return x
```

Two ideas from doc 06 are in these two lines.

**Residual connections.** Each sub-layer's output is *added* to its input rather than replacing it
[12]. The vector flowing through the model is like a running document that each sub-layer edits by
adding a note. If a sub-layer has nothing useful to add, it can learn to output values near zero
and the information passes through untouched. This also gives gradients a direct path back to the
early layers during training, which is what makes deep stacks trainable (doc 02).

**Pre-norm.** Each sub-layer receives a *normalised* copy of the vector: `nn.LayerNorm` rescales
each position's 64 numbers to have mean 0 and standard deviation 1, then applies a learned scale
and shift per entry [11]. Putting the normalisation *before* each sub-layer, as GPT-2 did [4],
rather than after, as the original transformer did, makes training noticeably more stable [14].
Moss-7B also normalises before each sub-layer, using the simpler RMSNorm.

### The full model: stack, normalise, score

```python
x = self.blocks(x)
logits = self.head(self.ln_f(x))                         # (B, T, vocab)
```

The four blocks run in sequence. A final LayerNorm prepares the vectors, and `head`, a 64 × 45
matrix, turns each position's vector into **45 logits**: one score per character in the
vocabulary (doc 08). Because every position gets its own logits, one forward pass produces all
2,048 predictions in the batch.

```python
loss = F.cross_entropy(logits.view(B * T, -1), targets.view(B * T))
```

**Cross-entropy** (doc 02) applies softmax to each row of 45 logits and takes minus the natural
logarithm of the probability given to the correct next character, averaged over all 2,048
predictions. If the model gives the right character probability 0.9, that prediction costs
−ln(0.9) = 0.105; if it gives 0.01, it costs −ln(0.01) = 4.6. The loss rewards confident correct
predictions and punishes confident wrong ones heavily. The `view` calls only flatten the batch and
time dimensions into one list of 2,048 predictions, which is the shape `cross_entropy` expects.

### Generation: the autoregressive loop from doc 00

```python
for _ in range(max_new_tokens):
    context = idx[:, -BLOCK_SIZE:]                       # crop to the window
    logits, _ = self(context)
    logits = logits[:, -1, :] / temperature              # last position only
```

This is the loop doc 00 described, in six lines. Crop the text so far to the last 64 characters,
because the position table has only 64 rows. Run the model. Keep only the logits at the *last*
position — the prediction for the character after everything seen so far — and divide by the
**temperature** (doc 08): below 1 sharpens the distribution towards the most likely character,
above 1 flattens it.

```python
if top_k is not None:
    kth = torch.topk(logits, top_k).values[:, -1, None]
    logits[logits < kth] = float("-inf")
probs = F.softmax(logits, dim=-1)
next_id = torch.multinomial(probs, num_samples=1)    # draw one token
idx = torch.cat([idx, next_id], dim=1)               # append and loop
```

Optional **top-k** sampling sets every logit below the *k*-th largest to minus infinity, so only
the *k* most likely characters can be drawn [17]. Softmax gives probabilities, `multinomial` draws
one character at random according to them, and `cat` appends it. Then the loop repeats.

Notice what this loop wastes. Every iteration re-runs the model on all 64 characters, recomputing
keys and values for 63 positions whose keys and values have not changed. Real serving systems keep
those in the **key-value cache** and compute only the new position (doc 12). For 160 characters
on a laptop the waste does not matter; for Moss-7B producing 3,360 tokens per second at peak
(doc 01), it would multiply the work many times over.

---

## Counting the parameters

The program prints `parameters: 209,965`. Count them the way doc 01 counted Moss-7B's. A linear
layer from *a* numbers to *b* numbers has an *a* × *b* matrix plus *b* biases; a LayerNorm over 64
numbers has 64 scales and 64 shifts.

**Embeddings:**

```
token table:     45 × 64 = 2,880
position table:  64 × 64 = 4,096
```

**One block:**

```
ln1:              64 + 64 =    128
qkv:   64 × 192 + 192     = 12,480
proj:  64 × 64  + 64      =  4,160
ln2:              64 + 64 =    128
ff in: 64 × 256 + 256     = 16,640
ff out: 256 × 64 + 64     = 16,448
                  total   = 49,984
```

**Four blocks:** 4 × 49,984 = 199,936.

**Final pieces:**

```
ln_f:             64 + 64 =    128
head:  64 × 45  + 45      =  2,925
```

**Total:**

```
  2,880   token table
  4,096   position table
199,936   four blocks
    128   final LayerNorm
  2,925   output matrix
-------
209,965   parameters
```

The causal mask is not counted: it is a buffer, not a learned parameter. As in Moss-7B, almost
everything — 95% here (199,936 ÷ 209,965) — is in the blocks, and within each block the
feed-forward network holds two-thirds (33,088 ÷ 49,984 = 0.66). Moss-7B has no biases and uses
RMSNorm, which has scales but no shifts; that is why doc 01's per-block sum is simply four square
matrices, three feed-forward matrices and two scale vectors.

---

## Part 4: the training loop

```python
optimizer = torch.optim.AdamW(model.parameters(), lr=LEARNING_RATE)
for step in range(MAX_STEPS + 1):
    ...
    x, y = get_batch("train")
    _, loss = model(x, y)
    optimizer.zero_grad(set_to_none=True)
    loss.backward()
    optimizer.step()
```

These five lines are gradient descent from doc 02, done by the library:

1. Draw a batch of 32 windows.
2. Run the model forward and compute the loss.
3. Clear the gradients left over from the previous step. (PyTorch adds new gradients to old ones
   unless you clear them, which is useful in some advanced cases and a common bug in all others.)
4. `loss.backward()` runs **backpropagation**: for every one of the 209,965 parameters, compute how
   much the loss would change if that parameter were nudged up a little. That number is the
   parameter's **gradient** (doc 02).
5. `optimizer.step()` adjusts every parameter a small step in the direction that lowers the loss.

**AdamW** is the optimiser almost every LLM is trained with [5][13]. Plain gradient descent moves
every parameter by learning rate × gradient. Adam keeps, for each parameter, a running average of
its recent gradients and of their squared size, and uses them to take steadier steps of a sensible
size for each parameter individually. The "W" adds weight decay — a gentle pull of every weight
towards zero, applied separately from the gradient step — which discourages the model from relying
on a few very large weights. Keeping those two running averages per parameter is why doc 01's
full fine-tuning memory counts 8 extra bytes per parameter for the optimiser.

`estimate_loss` measures progress fairly. It switches the model to evaluation mode
(`model.eval()`, which would turn off dropout if it were enabled), turns off gradient tracking with
`@torch.no_grad()` because nothing is being trained, averages the loss over 20 batches of training
text and 20 batches of validation text, and switches back.

**How much training is this?** 3,000 steps × 32 windows × 64 characters = 6,144,000 character
predictions — about 22 passes over the 278,594 training characters. By the 6-operations rule from
doc 01 [15], that is about 6 × 209,965 × 6,144,000 ≈ 7.74 × 10¹² operations. The base model under
Moss-7B needed 8.09 × 10²² — about ten billion times more.

---

## Running it and reading the output

Here is the output of one run on a laptop CPU (measured on this run; your numbers will differ
slightly with hardware and PyTorch version):

```
characters in corpus: 309,549   vocabulary: 45
parameters: 209,965   ln(vocab) = 3.807
step     0   train loss 3.908   val loss 3.898
step   250   train loss 0.488   val loss 0.498
step   500   train loss 0.232   val loss 0.234
step   750   train loss 0.212   val loss 0.215
step  1000   train loss 0.204   val loss 0.207
step  1250   train loss 0.203   val loss 0.203
step  1500   train loss 0.204   val loss 0.204
step  1750   train loss 0.192   val loss 0.197
step  2000   train loss 0.193   val loss 0.197
step  2250   train loss 0.198   val loss 0.196
step  2500   train loss 0.196   val loss 0.197
step  2750   train loss 0.196   val loss 0.193
step  3000   train loss 0.195   val loss 0.198
```

### Why the loss starts at about 3.8

Before training, the weights are small random numbers, so the 45 logits at every position are all
close to each other and softmax gives every character a probability close to 1 ÷ 45. The loss for
one prediction is then about:

```
−ln(1/45) = ln(45) = 3.807
```

The measured starting loss, 3.908, is slightly higher because the random logits are not *exactly*
equal: some wrong characters get a little more than 1/45, and the loss punishes that. **This is
the first check to make on any language model you train**: the step-0 loss should be close to the
natural log of the vocabulary size. If it is much larger, the initial weights are too large; if
it is much smaller, something is leaking the answer — Experiment 1 shows what that looks like. For
Moss-7B the same check gives ln(32,000) = 10.37.

### Why the loss falls fast and then flattens

By step 250 the loss is already 0.488, and by step 1,000 it is near 0.2, where it stays. The early
drop is the model learning the easy, common patterns: which characters exist, which letters follow
which, how the eight sentences are spelled. The flat stretch is the model approaching a limit set
by the *data*, not by the model.

### Why the loss cannot reach zero

The corpus contains real randomness. After "Your", the generator chose one of five document types
at random; after "invoice ", one of 99 numbers. No model can predict a fair random choice better
than chance, so some loss is unavoidable. You can compute that floor exactly, because you wrote the
generator.

Take one template, "Your {t} {n} is due on {d} {m}.". Choosing the template, then filling its four
slots, involves these random choices, each costing the natural log of the number of options:

```
template:  ln(8)  = 2.079
type:      ln(5)  = 1.609
number:    ln(99) = 4.595
days:      ln(6)  = 1.792
month:     ln(5)  = 1.609
total            = 11.685 nats for this sentence
```

(A **nat** is the unit of information when you use natural logarithms; the loss is measured in
nats per character.) Templates with fewer slots carry less randomness — "You can change late fees
under Settings, Invoices, Reminders and fees." carries only the 2.079 for choosing it. Averaged over
all eight templates, a sentence carries **7.28 nats** of unavoidable randomness, and averages
**51.9 characters** including its newline. Spread over the characters:

```
7.28 ÷ 51.9 = 0.140 nats per character
```

That is the **best loss any model could reach on this text**. The tiny GPT reached 0.195, about
0.055 above the floor. Part of the gap is learning that is not finished; part is that a 64-character
window sometimes begins in the middle of a sentence, so the model cannot see which template it is
in. Real text has no generator you can inspect, but the lesson carries over: a language model's
loss measures how unpredictable the text is *plus* how far the model is from predicting it as well
as possible, and you can only reduce the second part.

### Why training and validation loss stay together

Train and validation loss differ by less than 0.01 throughout. The model is not memorising
particular sentences, because the validation text comes from the same templates. On real text, a
gap that opens and keeps widening is the sign of memorisation (doc 02), and a validation loss that
is *better* than it has any right to be is the sign of a leak (scenario T-03 in doc 09).

A loss of 0.198 can also be read as a **perplexity**: e^0.198 = 1.22. On average, the model is as
uncertain as if it were choosing between 1.22 equally likely characters at each step. At step 0,
e^3.908 = 49.8 — slightly worse than picking uniformly among all 45.

---

## Sampling: what temperature does, measured

After training, the program writes 160 characters after the prompt "Invoice 10" at three
temperatures. From the same run:

```
--- temperature 0.5 ---
Invoice 104 was paid 10 days late, so a late fee was added.
To send receipt 1084 again, open it and choose Send.
Payment for invoice 1054 was received on 3 June.
If bill 

--- temperature 1.0 ---
Invoice 1091 was paid 30 days late, so a late fee was added.
To send invoice 1015 again ope 7 is due on 21 November.
Your ill  1024 is due on 30 September.
You can change

--- temperature 1.5 ---
Invoice 1088 was paid 30 days late, so a late fee was added.
You can change late fees under Settings, Invoices, Reminders and fees.
Payment for estimate 1021 was received
```

Two errors deserve a close look, because they are miniature versions of problems later docs deal
with at full scale.

**"Invoice 104".** Every number in the corpus has four digits, 1001 to 1099, yet at the
*coolest* temperature the model wrote a three-digit number. It was given "Invoice 10" and had to
produce exactly two more digits; it produced one and then a space, which was likely enough to be
chosen. The sentence that follows is fluent and well formed. This is the shape of a hallucination
(scenario E-01 in doc 16): output that looks exactly like correct output and is not, produced
because each step was locally plausible.

**"To send invoice 1015 again ope 7 is due on 21 November."** The model began one template and
finished in another. Characters near "again, ope" were plausible continuations of several
patterns, a random draw picked a less likely one, and the model then continued the new pattern
fluently. Errors in autoregressive generation compound: once a wrong character is written, it
becomes part of the context the model conditions on.

A single sample at each temperature does not show the trend reliably — the 1.5 sample above
happens to be clean. To measure it, a separate script (not part of `tiny_gpt.py`) trained the same
model, generated 10 passages of 600 characters at each setting, and checked every complete line
against the set of all sentences the generator can produce (measured on this run):

| Setting | Complete lines | Valid sentences | Valid share |
|---|---|---|---|
| Temperature 0.5 | 103 | 100 | 97.1% |
| Temperature 0.8 | 106 | 97 | 91.5% |
| Temperature 1.0 | 105 | 88 | 83.8% |
| Temperature 1.5 | 101 | 42 | 41.6% |
| Temperature 2.0 | 103 | 5 | 4.9% |
| Temperature 1.0 with top-k = 3 | 100 | 94 | 94.0% |

Lower temperature means fewer errors, because it concentrates probability on the most likely
characters. Top-k does something similar by a different route: it keeps temperature 1.0 but
removes all but the three most likely characters at each step, which cuts the error rate from
16.2% to 6.0% without making the output fully deterministic. Doc 08 discusses when you want
variety and when you want reliability; scenario D-01 in doc 08 is the production version of "the
same prompt gives different answers".

---

## Three experiments: break the model to see what each part does

Each experiment changes one setting at the top of the file. All three were run for this doc with
the same seed and 3,000 steps; the numbers are measured on this run.

### Experiment 1: remove the causal mask

Set `CAUSAL = False` and run again.

```
step     0   train loss 3.911   val loss 3.900
step   250   train loss 0.604   val loss 0.616
step   500   train loss 0.033   val loss 0.034
step  1000   train loss 0.007   val loss 0.008
step  3000   train loss 0.003   val loss 0.003
```

The loss drops to 0.003 — far *below* the 0.140 floor that no honest model can beat. And the
samples are nonsense:

```
--- temperature 0.5 ---
Invoice 10404940444044495034944444444444444Aplllllchplllllllllllllll...
```

**What happened.** Without the mask, position 4 can attend to position 5, which is the very
character it is being asked to predict. The model learns to copy the answer from one position
ahead, which is easy and gives near-zero loss. During generation there *is* no position ahead —
the next character does not exist yet — so the copying strategy has nothing to copy, and the
output collapses.

**The lesson.** A loss that is better than the data allows means the model is seeing the answer.
At full scale this is scenario T-03 in doc 09: test questions leaked into training data, and
benchmark scores look excellent for the wrong reason. When a number looks too good, look for the
leak before you celebrate.

### Experiment 2: remove the position embeddings

Set `USE_POSITION = False` (and `CAUSAL` back to `True`).

```
step     0   train loss 3.937   val loss 3.933
step   250   train loss 0.418   val loss 0.427
step  1000   train loss 0.212   val loss 0.217
step  3000   train loss 0.196   val loss 0.201
```

Final validation loss 0.201 against 0.198 with positions — barely different. Samples include a
few new errors, such as "A latee fee is added", but most lines are correct.

**What happened.** You might expect a model without position information to fail completely,
since doc 06 explains that attention by itself treats its input as an unordered set. But with a
causal mask the input is no longer treated symmetrically: position 10 averages over 11 positions
and position 60 over 61, and the model can learn to infer roughly where it is from that. Haviv and
colleagues showed that causal language models without any positional encoding still learn
positional information this way [9]. On this short, repetitive text that is almost enough.

**The lesson.** One summary number on easy data can hide what a component is for. Position
information matters much more on long, varied text, where word order changes meaning ("the
customer paid the supplier" against "the supplier paid the customer"), and every production model
includes it.

### Experiment 3: one head instead of four

Set `N_HEAD = 1`. The parameter count does not change — one head of size 64 uses the same matrices
as four heads of size 16.

```
step  3000   train loss 0.193   val loss 0.196
```

No meaningful difference from four heads (0.198).

**The lesson.** This text is simple enough that one attention pattern per block is enough. Multiple
heads earn their place on real text, where a position needs to track several relationships at
once — grammar, the subject of the sentence, a number mentioned earlier (doc 06). Being honest
about a null result is part of experimenting well: the experiment tells you about *this* data, not
about transformers in general.

### More exercises to try yourself

Each connects a line of code to an idea in an earlier doc. These were not run for this doc.

1. **Tie the embeddings** (doc 06). Add `self.head.weight = self.tok_emb.weight` at the end of
   `TinyGPT.__init__`, so the input table and output matrix share numbers, as GPT-2 does [16].
   Predict the new parameter count before you run it. (It falls by 2,880.)
2. **Lengthen the window** (doc 13). Set `BLOCK_SIZE = 128`. Does the loss get closer to the 0.140
   floor, now that windows rarely start mid-sentence? How much slower is each step, and why does
   attention cost grow faster than the window (doc 05)?
3. **Swap the feed-forward network for SwiGLU** (doc 06). Replace the two matrices with three, as
   Moss-7B does, keeping the parameter count similar by using a hidden width of about 170.
4. **Replace LayerNorm with RMSNorm** (doc 06). PyTorch provides `nn.RMSNorm`.
5. **Sweep top-k** (doc 08). Generate with `top_k=1`, `3` and `10` at temperature 1.0. What does
   `top_k=1` reduce to?
6. **Train on your own text** (doc 03). Replace `make_corpus()` with the contents of a text file.
   Watch how much higher the loss floor is on real writing, and how many more characters the
   vocabulary needs.
7. **Add a key-value cache to `generate`** (doc 12). This is a real piece of engineering: keep each
   block's keys and values from earlier steps and compute only the new position. Check that the
   output is identical with and without the cache for the same seed.

---

## From a tiny GPT to a real one

The program you have run is architecturally a GPT. Turning it into something like Moss-7B changes
almost nothing about its structure and almost everything about its scale and engineering.

| Area | Tiny GPT | What a production model changes | Doc |
|---|---|---|---|
| Tokenizer | Characters, 45 | Byte-pair encoding, 32,000 or more | 03 |
| Positions | Learned table, 64 rows | Rotary embeddings, which extend to longer windows | 06 |
| Normalisation | LayerNorm | RMSNorm, cheaper with similar results | 06 |
| Feed-forward | GELU, two matrices | SwiGLU, three matrices | 06 |
| Attention | Full keys and values per head | Often grouped-query attention, to shrink the cache | 12 |
| Generation | Recomputes everything each step | Key-value cache, batching, paged memory | 12 |
| Numbers | 32-bit floats on a CPU | bf16 on GPUs, with careful handling of overflow | 09 |
| Data | 309,549 generated characters | Trillions of filtered tokens | 09 |
| Hardware | One laptop, one minute | Thousands of GPUs for weeks, split across machines | 09 |
| After pretraining | Nothing | Instruction tuning and preference training | 10 |

The clearest next step is Andrej Karpathy's **nanoGPT** [1], about three hundred lines of model
code that follows the same structure as this program and can reproduce the 124-million-parameter
GPT-2 on a single machine with eight GPUs. His video "Let's build GPT: from scratch, in code,
spelled out" [2] builds a program much like this one from an empty file, explaining every decision
along the way. Sebastian Raschka's book [7] does the same in print and continues through
instruction tuning. The Annotated Transformer [8] walks through the original encoder-decoder paper
alongside its code.

**When you do not need this.** Writing your own transformer is a way to *understand* one. To
build a product on an LLM, you will call a hosted API or load an existing open model with a
library; you will not write attention yourself. If your goal is a working feature by Friday, skip
to doc 13. If your goal is to reason confidently about why the feature behaves as it does — or to
move into an ML engineering role (doc 23) — the hour you spend running and breaking this program is
one of the best investments in this primer.

---

## Which part of the program each doc explains

| Program part | Idea | Doc |
|---|---|---|
| `chars`, `stoi`, `encode`, `decode` | Tokenization | [03](03-tokens-and-tokenization.md) |
| `tok_emb`, `pos_emb` | Embeddings and positions | [04](04-embeddings-and-the-geometry-of-meaning.md), [06](06-multi-head-attention-and-the-transformer-block.md) |
| `CausalSelfAttention` | Queries, keys, values, scaled scores, causal mask | [05](05-attention-from-scratch.md) |
| `N_HEAD`, `view`, `transpose` | Multiple heads | [06](06-multi-head-attention-and-the-transformer-block.md) |
| `FeedForward`, `Block`, `LayerNorm`, residual adds | The transformer block | [06](06-multi-head-attention-and-the-transformer-block.md) |
| Decoder-only stack with causal mask | The GPT family | [07](07-the-three-transformer-families.md) |
| `generate`, temperature, top-k | Decoding and sampling | [08](08-generating-text-decoding-and-sampling.md) |
| `cross_entropy`, `backward`, `AdamW` | Loss, gradients, optimisers | [02](02-neural-networks-refresher-for-engineers.md), [09](09-pretraining-data-objective-and-compute.md) |
| Train and validation split | Detecting memorisation and leaks | [02](02-neural-networks-refresher-for-engineers.md), [09](09-pretraining-data-objective-and-compute.md) |

---

## What to take away

1. **A GPT is small in code and large only in numbers.** About two hundred lines contain the
   tokenizer, embeddings, causal attention, feed-forward network, residual blocks, output matrix,
   training loop and sampler. Moss-7B is the same structure with 32,093 times as many parameters.
2. **One window of text gives one training example per position**, all computed in a single pass,
   and the causal mask is what keeps those examples honest.
3. **Check the starting loss against ln(vocabulary size).** For 45 characters that is 3.807; the
   run started at 3.908. A starting loss far from this number means something is wrong.
4. **A loss better than the data allows means the model is seeing the answer.** Removing the
   causal mask drove validation loss to 0.003, far below the 0.140 floor, and generation collapsed.
   This is the same failure as a benchmark leak.
5. **Every loss has a floor set by the randomness in the data.** You can only shrink the gap
   between the model and that floor.
6. **Temperature trades variety for reliability, and the trade is measurable**: valid sentences
   fell from 97.1% at temperature 0.5 to 4.9% at 2.0, and top-k = 3 recovered most of the
   reliability at temperature 1.0.
7. **Fluent errors are the normal failure of autoregressive models.** "Invoice 104" is a tiny
   hallucination: every step was plausible and the result is wrong.
8. **The naive generation loop recomputes everything for every token.** That waste is what the
   key-value cache in doc 12 removes.

Next: [20-case-studies.md](20-case-studies.md), which walks through six Mosswood incidents from
first symptom to root cause and prevention.

---

## Sources and further reading

**Good first reads for a beginner:** [2], a video that builds a program very like this one line by
line; then [1], the next step up in scale; and [7] if you prefer a book.

1. Karpathy, A. nanoGPT (GitHub repository). https://github.com/karpathy/nanoGPT
2. Karpathy, A. "Neural Networks: Zero to Hero" (video course), especially "Let's build GPT: from
   scratch, in code, spelled out." https://karpathy.ai/zero-to-hero.html
3. Vaswani, A., Shazeer, N., Parmar, N., Uszkoreit, J., Jones, L., Gomez, A. N., Kaiser, Ł., &
   Polosukhin, I. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762 — scaled dot-product attention, the √d scaling, and the
   four-times-wide feed-forward layer.
4. Radford, A., Wu, J., Child, R., Luan, D., Amodei, D., & Sutskever, I. (2019). "Language Models
   are Unsupervised Multitask Learners." OpenAI.
   https://cdn.openai.com/better-language-models/language_models_are_unsupervised_multitask_learners.pdf
   — GPT-2: learned position embeddings and layer normalisation moved to the input of each
   sub-block.
5. Loshchilov, I., & Hutter, F. (2017). "Decoupled Weight Decay Regularization." arXiv:1711.05101.
   https://arxiv.org/abs/1711.05101 — the AdamW optimiser.
6. PyTorch documentation. https://pytorch.org/docs/stable/index.html
7. Raschka, S. (2024). *Build a Large Language Model (From Scratch)*. Manning.
   https://www.manning.com/books/build-a-large-language-model-from-scratch
8. Huang, A., Subramanian, S., Sum, J., Almubarak, K., & Biderman, S. (2022). "The Annotated
   Transformer," updated from the original by Rush, A. (2018). Harvard NLP.
   https://nlp.seas.harvard.edu/annotated-transformer/
9. Haviv, A., Ram, O., Press, O., Izsak, P., & Levy, O. (2022). "Transformer Language Models without
   Positional Encodings Still Learn Positional Information." arXiv:2203.16634.
   https://arxiv.org/abs/2203.16634
10. Hendrycks, D., & Gimpel, K. (2016). "Gaussian Error Linear Units (GELUs)." arXiv:1606.08415.
    https://arxiv.org/abs/1606.08415
11. Ba, J. L., Kiros, J. R., & Hinton, G. E. (2016). "Layer Normalization." arXiv:1607.06450.
    https://arxiv.org/abs/1607.06450
12. He, K., Zhang, X., Ren, S., & Sun, J. (2015). "Deep Residual Learning for Image Recognition."
    arXiv:1512.03385. https://arxiv.org/abs/1512.03385
13. Kingma, D. P., & Ba, J. (2014). "Adam: A Method for Stochastic Optimization." arXiv:1412.6980.
    https://arxiv.org/abs/1412.6980
14. Xiong, R., et al. (2020). "On Layer Normalization in the Transformer Architecture."
    arXiv:2002.04745. https://arxiv.org/abs/2002.04745
15. Kaplan, J., et al. (2020). "Scaling Laws for Neural Language Models." arXiv:2001.08361.
    https://arxiv.org/abs/2001.08361 — the approximately 6N operations per training token used to
    compare this run with Moss-7B's base model.
16. Press, O., & Wolf, L. (2016). "Using the Output Embedding to Improve Language Models."
    arXiv:1608.05859. https://arxiv.org/abs/1608.05859 — sharing the input and output embedding
    matrices.
17. Fan, A., Lewis, M., & Dauphin, Y. (2018). "Hierarchical Neural Story Generation."
    arXiv:1805.04833. https://arxiv.org/abs/1805.04833 — top-k sampling.
