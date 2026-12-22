# Attention from Scratch

This doc explains the one idea that makes a transformer a transformer: **attention**. It starts
with the problem attention was invented to solve, builds the idea up from something you already
know (a dictionary lookup), defines queries, keys and values in plain words, and then computes
attention completely by hand on a four-token Mosswood sentence — every matrix, every score, every
probability — so that nothing is left as a formula you have to take on trust. It ends with what
attention costs as the context grows, which is the reason long prompts are slow and expensive.

You need doc 02 (matrix multiplication, softmax) and doc 04 (tokens become vectors). If you can
multiply a small matrix by hand, you can follow every step here.

---

## The problem attention solves: one summary vector is not enough

Before transformers, the standard way to process a sentence with a neural network was a
**recurrent neural network** (RNN). An RNN reads one token at a time, left to right. It keeps a
single vector called the **hidden state** — think of it as a running summary — and at each token it
combines the summary so far with the new token to produce an updated summary.

Feed it the Mosswood question from doc 00:

```
Why was I charged a late fee on invoice 1042 ?
```

The RNN reads "Why", updates its summary, reads "was", updates again, and so on. By the time it
reaches "?", everything it knows about the question must be squeezed into that one summary vector —
perhaps 1,024 numbers. Two problems follow.

**Problem 1: the bottleneck.** The summary has a fixed size no matter how long the input is. A
ten-word question and a three-page support email both have to fit in the same 1,024 numbers.
Details from early in a long input get overwritten by later ones. When Sutskever and colleagues
built translation systems this way, they found quality dropped on long sentences, and even found
that feeding the source sentence in *reverse* helped, because it put the first words closer to
where the translation started [9].

**Problem 2: it is sequential.** The summary after token 500 depends on the summary after token
499, which depends on token 498, and so on. You cannot compute token 500's state until all 499
before it are done. A GPU has thousands of arithmetic units that want to work in parallel; an RNN
makes most of them wait. That limits how much data you can train on in a reasonable time — and as
doc 00 explained, the ++amount of data you can train on turns out to matter more than almost
anything else++.

```mermaid
flowchart LR
    W1["Why"] --> H1["summary 1"]
    H1 --> H2["summary 2"]
    W2["was"] --> H2
    H2 --> H3["..."]
    H3 --> H9["summary 10"]
    W9["1042"] --> H9
    H9 --> OUT["everything the model knows\nabout the question\nlives in this one vector"]
```

The fix, first proposed by Bahdanau, Cho and Bengio in 2014 for translation [2], was: **do not
force everything through one summary. Keep a vector for every token, and let the model look back
at all of them, deciding afresh for each output which ones matter.** That "looking back with
learned weights" is attention. Three years later, Vaswani and colleagues showed you could drop the
recurrent part entirely and build the whole network out of attention [1]. Doing so fixes problem 2
as well: if each token's new vector is computed by looking at all the other tokens' vectors
directly, every position can be computed at the same time.

---

## Attention is a soft dictionary lookup

You already know a data structure that "looks things up": a dictionary, or hash map. Here is one
in Python:

```python
facts = {
    "due_date":   "3 November",
    "paid_date":  "19 November",
    "amount":     "$840.00",
}
facts["paid_date"]   # -> "19 November"
```

A dictionary lookup has three parts:

- a **query** — what you are looking for (`"paid_date"`);
- a set of **keys** — labels attached to each stored item (`"due_date"`, `"paid_date"`,
`"amount"`);
- a set of **values** — the stored items themselves.

The lookup compares the query to each key. Exactly one key matches, and you get exactly that key's
value. A query that matches no key raises an error.

Attention keeps the same three parts and changes one thing: **instead of an exact match, it
measures how *similar* the query is to every key, and returns a weighted blend of all the values,
with more weight on the values whose keys are most similar.** Suppose the query is "when did the
money arrive?". It does not exactly equal any key, but it is quite similar to `paid_date`, somewhat
similar to `amount`, and not very similar to `due_date`. A soft lookup might return

```
0.80 × value(paid_date) + 0.15 × value(amount) + 0.05 × value(due_date)
```

This is why attention is called **soft**: every value contributes a little, nothing raises an
error, and — crucially — because the result changes smoothly as the query changes, the whole thing
can be trained with gradient descent (doc 02). A hard, exact-match lookup has no gradient; you
cannot nudge it towards a better answer.

| | Python dictionary | Attention |
|---|---|---|
| Query, keys, values | Strings and objects you wrote | Vectors the model computed |
| Comparison | Exact equality | Similarity score (a dot product) |
| Result | One value | Weighted average of all values |
| No match | `KeyError` | Still returns a blend |
| Can be trained | No | Yes — every step is differentiable |

---

## Queries, keys and values in a sentence

In a transformer, there is no separate table of facts. The "dictionary" is **the sentence itself**.
Every token plays all three roles at once:

- As a **query**, a token asks: "what information from the other tokens do I need to update my own
meaning?"
- As a **key**, a token advertises: "this is the kind of information I have."
- As a **value**, a token supplies: "this is the information I will hand over if you attend to
me."

Take the sentence "the invoice was paid". The token "paid" is a verb; to understand it in context,
it needs to know *what* was paid. Its query might, loosely, mean "I am an event — where is the
thing this happened to?". The token "invoice" has a key that, loosely, means "I am a noun, and I am
about money". Those match well, so "paid" gives a large weight to "invoice", and pulls in
"invoice"'s value. After this step, the vector for "paid" carries some of the meaning of
"invoice": it now represents not just "paid" but "paid, and the thing paid is an invoice".

Where do the query, key and value vectors come from? Each token starts with one vector — its
embedding (doc 04). The model has three learned matrices, usually called **W_Q**, **W_K** and
**W_V**. Multiplying a token's vector by each matrix gives that token's query, key and value:

```
query = x × W_Q
key   = x × W_K
value = x × W_V
```

The three matrices are the same for every token in the sentence; they are part of the model's
parameters and are learned during training. Training discovers what queries should ask for, what
keys should advertise, and what values should carry. The loose meanings above ("I am an event…")
are a way to build intuition; in a real model the roles are learned, spread across many numbers,
and rarely this tidy [10].

---

## Computing attention by hand on four tokens

Now the whole computation, with real numbers, small enough to check on paper. Every number below
was computed with NumPy to three decimal places. Real models use vectors of thousands of numbers;
this example uses 4, so that you can see every step.

### Step 0: the input vectors

The sentence is four tokens: "the", "invoice", "was", "paid". Each token's vector has 4 entries
(so `d_model = 4` for this toy example). To make the example readable, we pretend each of the four
entries means something specific. In a real model they would not be this interpretable.

| Entry | Pretend meaning |
|---|---|
| 1 | is a function word ("the", "a", "of") |
| 2 | is about money or documents |
| 3 | is a verb or event |
| 4 | is a noun |

The four input vectors, stacked as the rows of a matrix **X**:

```
               e1  e2  e3  e4
X =  the     [  1   0   0   0 ]
     invoice [  0   1   0   1 ]
     was     [  0   0   1   0 ]
     paid    [  0   1   1   0 ]
```

"invoice" is a money-related noun. "paid" is a money-related verb. "was" is a verb. "the" is a
function word.

### Step 1: compute queries, keys and values

Each of the three learned matrices maps a 4-entry vector to a 2-entry vector. The width of queries
and keys is called the **head dimension**, written `d_k`; here `d_k = 2`. (Doc 06 explains the word
"head".)

```
         q1 q2              k1 k2              v1 v2
W_Q = [  0  0 ]     W_K = [  0  0 ]     W_V = [  1  0 ]
      [  0  1 ]           [  1  0 ]           [  0  2 ]
      [  1  0 ]           [  0  1 ]           [  0  0 ]
      [  0  0 ]           [  1  0 ]           [  1  0 ]
```

Read W_Q column by column. Query entry q1 copies input entry 3 ("is a verb"): a verb asking a
question. Query entry q2 copies input entry 2 ("is about money"): a money word asking a question.
In W_K, key entry k1 is entry 2 plus entry 4 ("about money" plus "is a noun"), and key entry k2 is
entry 3 ("is a verb"). So a verb's query (q1) will match tokens with a large k1 — money-related
nouns — and a money word's query (q2) will match tokens with a large k2 — verbs.

Multiply each row of X by each matrix. For "paid", whose vector is `[0, 1, 1, 0]`:

```
query(paid) = [0·0 + 1·0 + 1·1 + 0·0,   0·0 + 1·1 + 1·0 + 0·0] = [1, 1]
key(paid)   = [0·0 + 1·1 + 1·0 + 0·1,   0·0 + 1·0 + 1·1 + 0·0] = [1, 1]
value(paid) = [0·1 + 1·0 + 1·0 + 0·1,   0·0 + 1·2 + 1·0 + 0·0] = [0, 2]
```

Doing this for all four tokens gives three matrices, one row per token:

```
             Q            K            V
the      [ 0  0 ]     [ 0  0 ]     [ 1  0 ]
invoice  [ 0  1 ]     [ 2  0 ]     [ 1  2 ]
was      [ 1  0 ]     [ 0  1 ]     [ 0  0 ]
paid     [ 1  1 ]     [ 1  1 ]     [ 0  2 ]
```

Check one more by hand: key(invoice) from `[0, 1, 0, 1]` is `[1 + 1, 0] = [2, 0]` — it is both
about money and a noun, so k1 is 2.

### Step 2: score every query against every key

The similarity between a query and a key is their **dot product**: multiply matching entries and
add (doc 04). A large positive dot product means "these point the same way"; zero means
"unrelated". (Bahdanau's original attention scored pairs with a small neural network; Luong and
colleagues showed that a plain dot product works well and is much cheaper [3], and the
transformer adopted it.)

For the query of "was", `[1, 0]`, against each key:

```
· key(the)     = 1·0 + 0·0 = 0
· key(invoice) = 1·2 + 0·0 = 2
· key(was)     = 1·0 + 0·1 = 0
· key(paid)    = 1·1 + 0·1 = 1
```

"was" (a verb) scores highest against "invoice" (a money-related noun) — exactly the match W_Q and
W_K were set up to find.

Doing every pair at once is a single matrix multiplication, **Q × Kᵀ**, where Kᵀ ("K transposed")
is K with rows and columns swapped. Row *i* of the result holds token *i*'s query scored against
every key:

```
                    keys:  the  invoice  was  paid
scores = Q × Kᵀ =  the   [  0     0       0    0  ]
                   invoice[ 0     0       1    1  ]
                   was    [ 0     2       0    1  ]
                   paid   [ 0     2       1    2  ]
```

### Step 3: scale the scores by the square root of d_k

Divide every score by √d_k. Here `d_k = 2`, so √2 = 1.414:

```
                    the    invoice   was     paid
scaled =  the     [ 0.000   0.000   0.000   0.000 ]
          invoice [ 0.000   0.000   0.707   0.707 ]
          was     [ 0.000   1.414   0.000   0.707 ]
          paid    [ 0.000   1.414   0.707   1.414 ]
```

Why divide at all? It looks like an arbitrary fudge, so it is worth seeing what goes wrong without
it.

A dot product adds up `d_k` products. If the entries of queries and keys are roughly random with a
typical size of 1 (a standard deviation of 1, in statistical terms), each product also has a
typical size of about 1, and the sum of `d_k` of them has a typical size of about **√d_k** — sums
of random numbers grow with the square root of how many you add. A quick simulation with 20,000
random query–key pairs confirms it:

| d_k | Measured spread of the dot product | √d_k |
|---|---|---|
| 2 | 1.42 | 1.41 |
| 16 | 4.01 | 4.00 |
| 128 | 11.26 | 11.31 |

Moss-7B's heads have `d_k = 128` (doc 01), so raw scores are routinely ±11 or more. Now feed scores
that large into softmax (step 5). Softmax exponentiates, and exponentials exaggerate gaps: the
scores `[11.3, 0, −11.3]` become the weights `[1.000, 0.000, 0.000]` — all attention on one token,
and essentially zero gradient for the others, so training cannot learn to spread attention. Divide
by √128 ≈ 11.3 first and the scores become `[1, 0, −1]`, which softmax turns into
`[0.665, 0.245, 0.090]`: a clear preference that can still be adjusted. In a simulation over random
queries and 10 keys at `d_k = 128`, the largest weight averaged 0.90 without scaling and 0.32 with
it. Dividing by √d_k keeps the scores in the range where softmax behaves well, whatever the head
size. Vaswani and colleagues give exactly this argument [1].

### Step 4: hide the future with the causal mask

A language model predicts the next token. When it processes "was", it must not be able to see
"paid", because during generation "paid" has not been written yet — if training let it peek, it
would learn to copy the answer instead of predicting it. So each token may attend only to itself
and the tokens **before** it.

This is enforced by the **causal mask**: every score above the diagonal (a key that comes after the
query) is replaced by minus infinity before softmax. Since e^(−∞) = 0, those keys get exactly zero
weight.

```
                    the    invoice   was     paid
masked =  the     [ 0.000    −∞      −∞      −∞   ]
          invoice [ 0.000   0.000    −∞      −∞   ]
          was     [ 0.000   1.414   0.000    −∞   ]
          paid    [ 0.000   1.414   0.707   1.414 ]
```

The mask is why this kind of model is called **causal**, or **decoder-only** (doc 07): information
only flows forwards in the sequence. It is also what makes the key-value cache possible (doc 12):
because a token's key and value never depend on later tokens, they can be computed once and reused
for every later step.

### Step 5: turn each row into weights with softmax

Softmax (doc 02) turns a row of scores into positive weights that add up to 1: exponentiate each
score, then divide by the row's total. Do it row by row.

**Row "the"** — only one visible key:

```
e^0 = 1          total 1          weights [1.000]
```

**Row "invoice"** — two visible keys, both scored 0:

```
e^0 = 1, e^0 = 1          total 2          weights [0.500, 0.500]
```

**Row "was"** — three visible keys:

```
e^0 = 1,  e^1.414 = 4.113,  e^0 = 1          total 6.113
1 ÷ 6.113 = 0.164,  4.113 ÷ 6.113 = 0.673,  1 ÷ 6.113 = 0.164
```

**Row "paid"** — all four keys:

```
e^0 = 1,  e^1.414 = 4.113,  e^0.707 = 2.028,  e^1.414 = 4.113          total 11.255
1 ÷ 11.255 = 0.089,  4.113 ÷ 11.255 = 0.365,  2.028 ÷ 11.255 = 0.180,  4.113 ÷ 11.255 = 0.365
```

The full **attention weight** matrix:

```
                       the    invoice   was     paid
weights = the       [ 1.000   0.000    0.000   0.000 ]
          invoice   [ 0.500   0.500    0.000   0.000 ]
          was       [ 0.164   0.673    0.164   0.000 ]
          paid      [ 0.089   0.365    0.180   0.365 ]
```

Read it as "who listens to whom". "was" puts 67% of its attention on "invoice": the verb found its
subject. "paid" splits its attention between "invoice" (37%) and itself (37%), with smaller shares
for "was" and "the". Every row adds up to 1.

### Step 6: blend the values

Finally, each token's output is the weighted average of the value vectors, using its row of
weights. This is the "return a blend of values" part of the soft lookup. Recall the values:
`the = [1, 0]`, `invoice = [1, 2]`, `was = [0, 0]`, `paid = [0, 2]`.

For "was":

```
0.164 × [1, 0] + 0.673 × [1, 2] + 0.164 × [0, 0]
= [0.164, 0] + [0.673, 1.346] + [0, 0]
= [0.836, 1.346]
```

(0.164 + 0.673 = 0.837 with rounded weights; computed from unrounded weights it is 0.836.)

For "paid":

```
0.089 × [1, 0] + 0.365 × [1, 2] + 0.180 × [0, 0] + 0.365 × [0, 2]
= [0.089, 0] + [0.365, 0.730] + [0, 0] + [0, 0.730]
= [0.454, 1.462]
```

All four outputs, which is the matrix product **weights × V**:

```
               out1    out2
output = the     [ 1.000   0.000 ]
         invoice [ 1.000   1.000 ]
         was     [ 0.836   1.346 ]
         paid    [ 0.454   1.462 ]
```

The output for "was" has a large second entry (1.346) that came almost entirely from "invoice"'s
value. The vector for "was" now carries information about the invoice — which is the whole point.
In the full model, this output is added back to the token's original vector and passed on to the
next part of the block (doc 06).

### The whole computation in one line

Steps 2 to 6 are usually written as a single formula, from the original transformer paper [1]:

```
Attention(Q, K, V) = softmax( (Q × Kᵀ) / √d_k  +  mask ) × V
```

Read it from the inside out: score every query against every key (Q × Kᵀ), scale (÷ √d_k), hide
the future (+ mask, which is 0 or −∞), turn each row into weights (softmax), blend the values (× V).
You have just done every part of it by hand.

```mermaid
flowchart TD
    X["Token vectors X\none row per token"] --> QM["Q = X times W_Q"]
    X --> KM["K = X times W_K"]
    X --> VM["V = X times W_V"]
    QM --> S["Scores = Q times K transposed"]
    KM --> S
    S --> SC["Divide by square root of d_k"]
    SC --> MK["Causal mask:\nfuture positions become minus infinity"]
    MK --> SM["Softmax on each row\nweights add up to 1"]
    SM --> O["Output = weights times V"]
    VM --> O
```

If you would like to see the same steps drawn rather than computed, Alammar's illustrated walk-through
[4] and 3Blue1Brown's animated video [7] follow exactly this sequence of query, key, score, softmax
and blend. The Annotated Transformer [5] implements it in PyTorch next to the text of the original
paper, and Weng's survey [6] shows the many variants of the scoring step that were tried before and
after the transformer settled on the scaled dot product.

You can check every number in this section yourself with a few lines of NumPy:

```python
import numpy as np
X  = np.array([[1,0,0,0],[0,1,0,1],[0,0,1,0],[0,1,1,0]], float)
Wq = np.array([[0,0],[0,1],[1,0],[0,0]], float)
Wk = np.array([[0,0],[1,0],[0,1],[1,0]], float)
Wv = np.array([[1,0],[0,2],[0,0],[1,0]], float)
Q, K, V = X @ Wq, X @ Wk, X @ Wv
scores = Q @ K.T / np.sqrt(2)
scores[np.triu(np.ones((4, 4), bool), 1)] = -np.inf     # causal mask
w = np.exp(scores - scores.max(1, keepdims=True))
w = w / w.sum(1, keepdims=True)                         # softmax per row
print(np.round(w, 3))
print(np.round(w @ V, 3))
```

---

## What attention costs as the context grows

Look back at the score matrix. Four tokens gave a 4 × 4 grid: every token scored against every
token. With *n* tokens the grid is *n* × *n*, so the work and memory grow with the **square** of the
context length. Doubling the prompt quadruples the number of scores. This is the most important
cost property of attention, and it is why long contexts are expensive.

### Mosswood's average call

An average Mosswood call holds 3,850 tokens (doc 01):

```
3,850 × 3,850 = 14,822,500 scores
```

That is for **one** attention head in **one** block. Moss-7B has 32 heads in each of 32 blocks
(doc 01; doc 06 explains heads):

```
14,822,500 × 32 heads × 32 blocks = 15,178,240,000 ≈ 15.2 billion scores
```

for one pass over the whole sequence. (The causal mask means only about half of them are actually
needed; efficient implementations skip the masked half.)

### Memory, if you stored the grid

If the score grid for one head were written out to GPU memory in bf16 (2 bytes per number):

```
14,822,500 × 2 bytes = 29,645,000 bytes ≈ 29.6 MB per head
× 32 heads ≈ 949 MB per block
```

Nearly a gigabyte for one block, for one request, just for numbers that are used once and thrown
away. Early transformer implementations did store this grid, which is a large part of why long
contexts used to run out of memory. **FlashAttention** (Dao and colleagues, 2022) computes exactly
the same result while never storing the full grid: it processes the keys in tiles that fit in the
GPU's small, very fast on-chip memory, keeping a running softmax as it goes [8]. The answer is
identical; the memory grows linearly instead of with the square, and it runs faster because it
avoids slow trips to main GPU memory. Doc 12 explains why memory traffic, not arithmetic, is usually
the bottleneck on a GPU.

### Arithmetic

Computing Q × Kᵀ for one head takes one multiply and one add for each of the 128 entries of each of
the 14,822,500 query–key pairs. Blending the values (weights × V) costs the same again:

```
2 × 14,822,500 × 128 = 3,794,560,000 operations for Q × Kᵀ, per head
× 2 (Q × Kᵀ and weights × V) × 32 heads × 32 blocks ≈ 7.77 × 10¹² operations
```

Compare that with the arithmetic in all the model's weight matrices, which doc 01 put at about
2 operations per parameter per token:

```
2 × 6,738,415,616 × 3,850 tokens ≈ 5.19 × 10¹³ operations
7.77 × 10¹² ÷ 5.19 × 10¹³ ≈ 0.15
```

So at 3,850 tokens, the attention scores themselves add about 15% to the work if the full grid is
computed, or about 7.5% when the masked half is skipped. That is a modest share — which is why
doc 01 could ignore it. But the weight arithmetic grows **linearly** with the number of tokens,
while the attention arithmetic grows with the **square**. Averaged per token, with the causal half
skipped, the attention share is:

| Context length | Attention work per token, as a share of weight work |
|---|---|
| 4,096 | 8% |
| 32,768 | 64% |
| 131,072 | 255% |

At 131,072 tokens, attention does two and a half times more arithmetic than all the weights
combined. This is why models with very long context windows need special engineering, and why some
researchers are exploring alternatives to attention altogether (doc 18).

```mermaid
flowchart LR
    N1["n = 1,000 tokens\n1 million scores per head"] --> N2["n = 4,000 tokens\n16 million scores per head"]
    N2 --> N3["n = 32,000 tokens\n1 billion scores per head"]
    N3 --> N4["Doubling the context\nquadruples the score grid"]
```

### Attention during generation is cheaper per step

All of the above is the cost of processing a whole prompt at once. During generation (doc 08), the
model adds one token at a time. The new token's query is scored against all the earlier keys —
one row of the grid, not the whole grid — because the earlier tokens' keys and values were already
computed and stored. That store is the **key-value cache** from doc 01, and the causal mask is what
makes it valid: earlier tokens never look at later ones, so their keys and values never change. Doc
12 covers the cache in depth.

---

## When attention is the wrong mental model

Attention is easy to over-interpret. Three cautions:

- **High attention weight does not mean "this is why the model answered that way".** The value
vectors pass through many more layers afterwards, and the model has many heads; a single
attention pattern is a weak explanation of a final answer.
- **The tidy roles in this doc's example are made up.** Real query and key entries do not mean
"is a verb". The model learns whatever directions help it predict the next token, and they are
usually spread across many entries at once [10].
- **Attention alone is not the model.** In Moss-7B, attention holds about a third of the
parameters; the feed-forward networks hold two-thirds (doc 01). Doc 06 puts the pieces together.

---

## Common misconceptions

1. **"Attention means the model focuses on the important words, like a human."** It computes a
weighted average of value vectors using learned similarity scores. Sometimes the pattern looks
human-like; often it does not.
2. **"The √d_k is a minor detail."** Without it, attention in a 128-wide head collapses onto one
token and training stalls. It is a necessary part of making softmax trainable.
3. **"The model can see the whole prompt in both directions."** In a decoder-only LLM, each token
sees only itself and earlier tokens. Doc 07 covers models that see both directions.
4. **"Attention's cost is why my 2,000-token request is slow."** At Mosswood's lengths, attention
is a small share of the arithmetic; reading the weights and the key-value cache from memory
dominates (doc 12). Attention cost dominates only at much longer contexts.

---

## What to take away

1. **Attention replaced one running summary with direct access to every earlier token.** That
removed the recurrent bottleneck and let all positions be processed in parallel during training.
2. **Attention is a soft dictionary lookup.** A query is compared with every key; the result is a
weighted blend of all values, with weights from softmax. Because it is smooth, it can be
trained.
3. **Queries, keys and values are three learned projections of the same token vectors**, made by
multiplying by W_Q, W_K and W_V.
4. **The formula is softmax(Q × Kᵀ ÷ √d_k + mask) × V.** You computed every part by hand: scores,
scaling, causal mask, softmax, blend.
5. **Scaling by √d_k keeps scores in the range where softmax can learn**, because dot products of
d_k random entries grow like √d_k.
6. **The causal mask makes each token see only the past**, which is what makes next-token training
honest and the key-value cache possible.
7. **Attention cost grows with the square of the context length.** At Mosswood's 3,850 tokens it is
about 15.2 billion scores per pass and a modest share of the arithmetic; at 131,072 tokens it
dominates. FlashAttention avoids storing the score grid.

Next: [06-multi-head-attention-and-the-transformer-block.md](06-multi-head-attention-and-the-transformer-block.md),
which runs many attention heads side by side and wraps them, with a feed-forward network, into the
block that Moss-7B stacks 32 times.

---

## Sources and further reading

**Good first reads for a beginner:** [7] for an animated visual explanation of attention, [4] for
an illustrated walk through queries, keys and values, then [5] to see the same thing as working
code.

1. Vaswani, A., Shazeer, N., Parmar, N., Uszkoreit, J., Jones, L., Gomez, A. N., Kaiser, Ł., &
Polosukhin, I. (2017). "Attention Is All You Need." arXiv:1706.03762.
https://arxiv.org/abs/1706.03762 — section 3.2 defines scaled dot-product attention and gives
the √d_k argument (footnote 4).
2. Bahdanau, D., Cho, K., & Bengio, Y. (2014). "Neural Machine Translation by Jointly Learning to
Align and Translate." arXiv:1409.0473. https://arxiv.org/abs/1409.0473
3. Luong, M.-T., Pham, H., & Manning, C. D. (2015). "Effective Approaches to Attention-based Neural
Machine Translation." arXiv:1508.04025. https://arxiv.org/abs/1508.04025 — introduces the
dot-product scoring that the transformer later scaled.
4. Alammar, J. (2018). "The Illustrated Transformer."
https://jalammar.github.io/illustrated-transformer/
5. Rush, A., et al. (Harvard NLP). "The Annotated Transformer" — the original paper, line by line,
as runnable PyTorch code. https://nlp.seas.harvard.edu/annotated-transformer/
6. Weng, L. (2018). "Attention? Attention!"
https://lilianweng.github.io/posts/2018-06-24-attention/ — a survey of attention variants and
their history.
7. Sanderson, G. (3Blue1Brown) (2024). "Attention in transformers, visually explained" (Deep
Learning chapter 6). https://www.3blue1brown.com/topics/neural-networks
8. Dao, T., Fu, D. Y., Ermon, S., Rudra, A., & Ré, C. (2022). "FlashAttention: Fast and
Memory-Efficient Exact Attention with IO-Awareness." arXiv:2205.14135.
https://arxiv.org/abs/2205.14135
9. Sutskever, I., Vinyals, O., & Le, Q. V. (2014). "Sequence to Sequence Learning with Neural
Networks." arXiv:1409.3215. https://arxiv.org/abs/1409.3215 — reports the benefit of reversing
the source sentence.
10. Elhage, N., et al. (2021). "A Mathematical Framework for Transformer Circuits." Transformer
Circuits Thread. https://transformer-circuits.pub/2021/framework/index.html — how attention heads
actually behave inside trained models, and why their roles are rarely tidy.
