# Embeddings and the Geometry of Meaning

Doc 03 turned text into a list of integer IDs. This doc explains what happens to each ID next: it
becomes a **vector** — a list of numbers — and, remarkably, the positions of those vectors relative
to one another come to encode meaning. You will see why the obvious way to represent a token as
numbers fails, why the embedding table is nothing more than a lookup (and why that lookup is
secretly a matrix multiplication), how to measure whether two vectors "mean" similar things, how
models learn such vectors from nothing but raw text, why an LLM's vectors change with context, why
the model must be told separately where each token sits in the sentence, and how the same idea
powers the search behind Mosswood Assist.

Everything here uses small vectors of three or four numbers so you can check the arithmetic by
hand. Moss-7B's vectors have 4,096 numbers each, but nothing about the ideas changes with size.

---

## An ID is a label, not a meaning

After tokenization, " invoice" might be ID 25,637 and " bill" some other ID. Those integers are
arbitrary. Nothing about the number 25,637 says "a document requesting payment", and the fact that
two IDs are numerically close says nothing about whether their tokens mean similar things. If you
fed raw IDs into the arithmetic of a neural network, it would treat token 25,638 as "slightly more"
than token 25,637 — nonsense.

So the network needs a representation in which each token is described by numbers that *can* carry
meaning, and in which similar tokens get similar numbers. That representation is the **embedding**.

---

## First attempt: one-hot vectors

The simplest way to turn an ID into a vector without implying any false ordering is a **one-hot
vector**: a vector as long as the vocabulary, all zeros except for a single 1 at the token's
position. With a five-token vocabulary:

| Token | One-hot vector |
|---|---|
| invoice | [1, 0, 0, 0, 0] |
| bill | [0, 1, 0, 0, 0] |
| payroll | [0, 0, 1, 0, 0] |
| password | [0, 0, 0, 1, 0] |
| refund | [0, 0, 0, 0, 1] |

This fixes the false ordering, but it has two problems.

**It is enormous.** For Moss-7B's 32,000-token vocabulary, each one-hot vector has 32,000 entries, of
which 31,999 are zero.

**Every token is equally unrelated to every other.** A standard way to compare two vectors is the dot
product (defined properly below: multiply matching entries and add). The dot product of any two
different one-hot vectors is zero, because their single 1s are never in the same place. So
"invoice" is exactly as similar to "bill" as it is to "password". Whatever the model learns about
"invoice" cannot transfer to "bill"; it must learn everything about every token separately. This is
the same limitation that held back the counting-based n-gram models in doc 00's history.

---

## The embedding table: a small, learned vector for each token

The fix is to give each token a short, **dense** vector — every entry a meaningful number, not mostly
zeros — and to *learn* those numbers so that tokens used in similar ways get similar vectors. Store
them as rows of a matrix, the **embedding table**, with one row per vocabulary entry.

Here is a toy table for the five-token vocabulary, with vectors of three numbers (the **embedding
dimension**):

```
            dim 1   dim 2   dim 3
invoice  [   0.2,   -0.5,    0.9 ]    row 0
bill     [   0.7,    0.1,    0.3 ]    row 1
payroll  [  -0.4,    0.8,    0.0 ]    row 2
password [   0.5,    0.5,   -0.2 ]    row 3
refund   [   0.0,   -0.3,    0.6 ]    row 4
```

(These numbers are random placeholders, as they would be before training.) To embed "payroll", fetch
row 2: `[−0.4, 0.8, 0.0]`. That is the whole operation: **an embedding lookup is reading one row of
a table.**

### The lookup is secretly a matrix multiplication

Write "payroll" as its one-hot vector `[0, 0, 1, 0, 0]` and multiply it by the embedding table, using
the matrix-multiplication rule from doc 02 (here a row vector times a matrix: each output entry is the
one-hot vector's entries times one column of the table, added up):

```
dim 1:  0×0.2 + 0×0.7 + 1×(−0.4) + 0×0.5 + 0×0.0 = −0.4
dim 2:  0×(−0.5) + 0×0.1 + 1×0.8 + 0×0.5 + 0×(−0.3) = 0.8
dim 3:  0×0.9 + 0×0.3 + 1×0.0 + 0×(−0.2) + 0×0.6 = 0.0
result: [−0.4, 0.8, 0.0]
```

Exactly row 2. The 1 in the one-hot vector "selects" a row, and all the zeros wipe out the others.
So the embedding table is just an ordinary layer of weights — a matrix — whose input happens to be a
one-hot vector. That matters for two reasons.

First, it means the embedding table is **learned by backpropagation exactly like every other weight**
(doc 02). During training, the gradient flows back into the rows of the tokens that appeared in the
batch and nudges those rows; rows for tokens that did not appear get no update.

Second, it explains why libraries do the lookup instead of the multiplication. For Moss-7B, multiplying
a 32,000-entry one-hot vector by the 32,000 × 4,096 table would take 131,072,000 multiply-and-add
steps per token, almost all of them multiplying by zero. The lookup copies 4,096 numbers. Same
answer, a tiny fraction of the work.

Moss-7B's embedding table is the 131,072,000 parameters counted in doc 01. Stored in bf16, it takes
131,072,000 × 2 bytes ≈ 262 MB of GPU memory.

```mermaid
flowchart LR
    ID["Token ID 25637"] --> OH["One-hot vector\n32,000 entries,\na single 1"]
    OH -->|"multiply by the table\n(same result as lookup)"| ROW["Row 25637\nof the embedding table\n4,096 numbers"]
    ID -->|"what libraries actually do:\nread the row directly"| ROW
    ROW --> BLK["Into the first\ntransformer block"]
```

---

## Measuring similarity: dot product and cosine

Before asking how training makes similar tokens get similar vectors, you need a way to measure how
similar two vectors are.

### The dot product

The **dot product** of two vectors of the same length is: multiply each pair of matching entries and
add up the results. Take four-number vectors for four tokens — imagine them as what training might
produce, with dimension 1 loosely tracking "money document", dimension 2 "employees", dimension 3
"amounts owed" and dimension 4 "account security" (real embedding dimensions are not individually
interpretable like this; the labels are only to make the example readable):

```
invoice  = [ 0.8, 0.1,  0.6, 0.0]
bill     = [ 0.7, 0.2,  0.5, 0.1]
payroll  = [ 0.1, 0.9,  0.3, 0.2]
password = [−0.2, 0.1, −0.1, 0.9]
```

```
invoice · bill     = 0.8×0.7 + 0.1×0.2 + 0.6×0.5 + 0.0×0.1      = 0.56 + 0.02 + 0.30 + 0.00 = 0.88
invoice · payroll  = 0.8×0.1 + 0.1×0.9 + 0.6×0.3 + 0.0×0.2      = 0.08 + 0.09 + 0.18 + 0.00 = 0.35
invoice · password = 0.8×(−0.2) + 0.1×0.1 + 0.6×(−0.1) + 0.0×0.9 = −0.16 + 0.01 − 0.06 + 0.00 = −0.21
```

The dot product is large when the two vectors have large values in the same places, small when they
do not overlap, and negative when one is positive where the other is negative. It is the single
operation at the heart of attention (doc 05), where the model uses dot products to decide which
tokens are relevant to each other.

### Length, and why cosine similarity divides it out

The dot product has a weakness: it also grows when the vectors are simply *longer*. The **length**
(or **norm**) of a vector is the square root of the sum of its squared entries — Pythagoras' theorem
in more dimensions:

```
|invoice|  = √(0.64 + 0.01 + 0.36 + 0.00) = √1.01 = 1.0050
|bill|     = √(0.49 + 0.04 + 0.25 + 0.01) = √0.79 = 0.8888
|payroll|  = √(0.01 + 0.81 + 0.09 + 0.04) = √0.95 = 0.9747
|password| = √(0.04 + 0.01 + 0.01 + 0.81) = √0.87 = 0.9327
```

**Cosine similarity** divides the dot product by both lengths, which leaves only the *direction* the
vectors point in. It is called "cosine" because the result is the cosine of the angle between the
two vectors: 1 means pointing the same way, 0 means at right angles (unrelated), −1 means opposite.

```
cos(invoice, bill)     =  0.88 ÷ (1.0050 × 0.8888) =  0.88 ÷ 0.8933 =  0.985
cos(invoice, payroll)  =  0.35 ÷ (1.0050 × 0.9747) =  0.35 ÷ 0.9796 =  0.357
cos(invoice, password) = −0.21 ÷ (1.0050 × 0.9327) = −0.21 ÷ 0.9374 = −0.224
```

"invoice" and "bill" point almost the same way (0.985); "invoice" and "payroll" are somewhat related
(0.357) — both are about money; "invoice" and "password" point slightly apart (−0.224). This is the
property one-hot vectors lacked: similarity is now a matter of degree.

Use cosine similarity when you care only about meaning and want to ignore length — as in search
(below and doc 14). Attention uses the raw dot product, scaled by a constant (doc 05), because there
the model can usefully learn to make some vectors longer to make them count more.

---

## Meaning becomes direction

Something stranger than "similar words are close" happens in well-trained embeddings: *relationships*
between words become consistent **directions**.

Take a toy three-number embedding where, again for readability only, dimension 1 means "money
document", dimension 2 means "money flows in to you (+) or out from you (−)", and dimension 3 means
"a person or business":

```
invoice  = [0.9,  0.8, 0.1]    (you send it, money comes in)
bill     = [0.9, −0.8, 0.1]    (you receive it, money goes out)
customer = [0.1,  0.8, 0.9]    (pays you)
vendor   = [0.1, −0.8, 0.9]    (you pay them)
```

Now compute invoice − customer + vendor, entry by entry:

```
dim 1:  0.9 − 0.1 + 0.1 =  0.9
dim 2:  0.8 − 0.8 + (−0.8) = −0.8
dim 3:  0.1 − 0.9 + 0.9 =  0.1
result: [0.9, −0.8, 0.1] = bill
```

"Invoice is to customer as bill is to vendor" became vector arithmetic. Subtracting "customer" and
adding "vendor" moved along the "who pays whom" direction while keeping the "money document"
direction.

In 2013 Mikolov, Yih and Zweig showed that real learned embeddings behave this way approximately:
the vector for "king" minus "man" plus "woman" lands nearest to "queen" [3]. This finding did a lot to
convince researchers that embeddings capture real structure.

Three caveats keep this in proportion:

1. **It is approximate.** In real embeddings the result lands *near* the answer, not on it, and
   analogy tests usually exclude the three input words from the candidates; without that rule, the
   nearest vector is often one of the inputs, and analogies look much less impressive [10].
2. **Real dimensions are not labelled.** The meaningful directions are spread across many dimensions
   at once. You cannot point at dimension 1,712 of Moss-7B's embeddings and name it.
3. **Embeddings absorb the biases in their training text.** Bolukbasi and colleagues found analogies
   like "man is to computer programmer as woman is to homemaker" in widely used embeddings [9]. Every
   system built on learned representations, including LLMs, inherits this kind of problem, and doc 17
   returns to it.

---

## How embeddings are learned from raw text

Nobody labels words with meanings. Embeddings are learned from one observation, known as the
**distributional hypothesis**: words that appear in similar contexts tend to have similar meanings.
The linguist J. R. Firth's 1957 phrasing is often quoted: "You shall know a word by the company it
keeps" [7]. "Invoice" and "bill" both appear near "pay", "due", "overdue", "amount" and "send"; that
shared company is what training exploits.

### Word2vec's skip-gram idea

Word2vec (2013) turned that observation into a cheap training task [1][2]. Its **skip-gram** version
works like this. Slide a window across the text. For each word in the middle of the window, try to
predict the words around it.

Take one sentence from a Mosswood help article, with a window of 2 words on each side:

```
the vendor sent a bill for the repair
```

For the centre word "bill", the context words within 2 positions are "sent", "a", "for", "the". That
gives four training pairs: (bill → sent), (bill → a), (bill → for), (bill → the). Do this for every
position: the first and last words have only 2 neighbours inside the sentence, the second and
second-to-last have 3, and the four in the middle have 4, so this one 8-word sentence yields
2 + 3 + 4 + 4 + 4 + 4 + 3 + 2 = **26 training pairs**.

For each pair, the model scores how likely the context word is given the centre word, using the dot
product of the centre word's vector with a second, "context" vector for the other word. Training
(doc 02's gradient descent) adjusts the vectors so that real pairs score high. To stop the trivial
solution of making *everything* score high, each real pair is contrasted with a few randomly chosen
words that did not appear nearby — **negative sampling** [2] — and the model is trained to score those
low.

Now see why "invoice" and "bill" end up close. Both are repeatedly trained to predict "pay", "due"
and "overdue". The easiest way for the model to satisfy both is to give them similar vectors, since a
similar vector produces similar dot products with the same context vectors. Words that never share
contexts — "invoice" and "password" — receive no such pressure and drift apart.

**GloVe** (2014) reached similar embeddings by a different route: it first counts how often every pair
of words appears together across the whole corpus, then fits vectors whose dot products match those
counts [4]. Both methods produce one vector per word.

```mermaid
flowchart LR
    S["Raw text\nthe vendor sent a bill"] --> W["Slide a window\naround each word"]
    W --> P["Training pairs\nbill to sent, bill to a, ..."]
    P --> G["Gradient descent:\nreal pairs score high,\nrandom pairs score low"]
    G --> E["Words that share\ncontexts end up with\nsimilar vectors"]
```

### Inside an LLM, embeddings are learned along with everything else

Moss-7B does not use word2vec. Its embedding table is just the first layer of the network, initialised
with random numbers and trained jointly with all the other parameters during pretraining (doc 09). The
training signal is next-token prediction instead of predicting neighbours, but the effect is the same:
tokens used in similar ways end up with similar rows, because that helps the rest of the network
predict well.

---

## Static versus contextual embeddings

Word2vec and GloVe give each word **one** vector, regardless of the sentence it is in. These are
**static embeddings**. They have an obvious problem with words that have more than one meaning.
Consider two Mosswood messages:

- "There is a **charge** on my card I don't recognise."
- "Who is in **charge** of payroll at my company?"

A static embedding gives "charge" the same vector in both — some blend of "payment" and
"responsibility" that is right for neither.

**Contextual embeddings** fix this by computing a different vector for each occurrence of a word,
based on the words around it. ELMo (2018) did this with recurrent networks [5]; transformers do it with
attention. In an LLM, the two ideas combine:

1. The **embedding table** gives each token a *static* starting vector: row "charge" is the same in
   both messages.
2. Each **transformer block** then updates each token's vector using information from the other
   tokens (doc 05). After a few blocks, "charge" next to "card" and "don't recognise" has moved
   toward payment-related meanings, and "charge" next to "who is in" and "of payroll" has moved
   toward responsibility.

Ethayarajh measured this in several models and found that representations of the same word become
increasingly different across contexts in the upper layers [8]. So when people speak of an LLM's
"embeddings", be careful: they may mean the static rows of the embedding table, or the contextual
vectors at some layer. They are different things.

```mermaid
flowchart TD
    T1["charge\nin: a charge on my card"] --> E["Same static row\nfrom the embedding table"]
    T2["charge\nin: in charge of payroll"] --> E
    E --> B["Transformer blocks\nmix in surrounding tokens"]
    B --> C1["Contextual vector\nnear payment meanings"]
    B --> C2["Contextual vector\nnear responsibility meanings"]
```

---

## Why the model must also be told the position of each token

Here is a problem that is easy to miss. Take two sentences that use exactly the same tokens:

- "Mosswood paid the vendor"
- "the vendor paid Mosswood"

They mean opposite things — who owes whom has flipped. Give each token a toy three-number embedding:

```
Mosswood = [0.6, 0.2, −0.1]
paid     = [0.1, 0.9,  0.4]
the      = [0.0, 0.1,  0.1]
vendor   = [0.5, −0.3, 0.2]
```

A naive way to represent a sentence is to add up its token vectors (a "bag of words"). For both
sentences:

```
dim 1:  0.6 + 0.1 + 0.0 + 0.5    = 1.2
dim 2:  0.2 + 0.9 + 0.1 + (−0.3) = 0.9
dim 3: −0.1 + 0.4 + 0.1 + 0.2    = 0.6
both sentences → [1.2, 0.9, 0.6]
```

Identical. Addition does not care about order, so the representation has lost exactly the
information that distinguishes the two meanings.

You might expect a transformer to avoid this automatically. It does not. Attention (doc 05) builds
each token's new vector as a weighted sum of other tokens' vectors, with weights computed from dot
products — and neither sums nor dot products know where a token sits. Without extra help, a
transformer would see "Mosswood paid the vendor" and "the vendor paid Mosswood" as the same set of
tokens and could not tell them apart.

The fix is to give the model **positional information**. The original transformer added a fixed
pattern of sine and cosine waves to each token's embedding, a different pattern for each position
[11]. GPT-2 instead learned a separate vector for each position. Moss-7B, like most current models,
uses **rotary position embeddings** (RoPE), which rotate parts of the query and key vectors by an
angle that depends on position, so that the dot product between two tokens depends on how far apart
they are [12]. Doc 06 explains all three; for now, remember that **the embedding table says what a
token is, and something else must say where it is.**

---

## Sentence embeddings: one vector per passage, for search

So far each vector represents one token. Search needs something different: one vector for a whole
question and one for each whole passage, so that "how similar are these?" becomes a single cosine
similarity.

### What changes

A **sentence embedding model** (or just "embedding model") is a separate, usually smaller transformer
whose job is to map a whole piece of text to one vector. A common recipe runs the text through the
transformer, takes the contextual vector of every token from the last layer, and averages them into
one vector. Averaging alone gives mediocre results; what makes these models good is training them on
pairs of texts that should be close — a question and the passage that answers it, two paraphrases —
so that matching pairs get high cosine similarity and non-matching pairs low. Sentence-BERT (2019)
established this approach [6].

This is **not** the same as Moss-7B's embedding table. Mosswood uses a separate embedding model, with
1,024-number output vectors, purely for search (doc 01).

### How Mosswood uses it

When a customer asks:

```
Can I make customers pay extra if they pay me late?
```

the best help article is titled "Setting up automatic late charges". The two share almost no words —
"extra" versus "charges", "pay me late" versus "late" — so a keyword search would rank it poorly. But
an embedding model trained on question-passage pairs places both near each other, because they are
about the same thing. Cosine similarity between the question's vector and each chunk's vector finds
it.

Doc 01 sized the index:

```
35,259 chunks × 1,024 numbers × 4 bytes = 144 MB
```

Comparing one question against every chunk is 35,259 dot products of 1,024 numbers each:

```
35,259 × 1,024 = 36,105,216 multiply-and-add steps per question
```

That is about 72 million arithmetic operations. A single modern CPU core doing on the order of ten
billion simple operations a second with vector instructions (an assumption for this estimate) finishes
in roughly 7 milliseconds. That is a deliberately cautious estimate for one core: doc 14 measures
the same search as a single optimised matrix-times-vector operation and finds it takes about
2 milliseconds. Either way, at Mosswood's size, checking every chunk is fast enough; specialised
approximate search only becomes necessary at much larger sizes. Doc 14 covers chunking, approximate
nearest-neighbour search, combining embeddings with keyword search, and reranking.

### When embeddings are the wrong tool

Embeddings capture *meaning*, which makes them good at paraphrases and bad at exact strings. "Invoice
INV-2026-004817" and "invoice INV-2026-004871" embed to nearly the same vector, because they mean
nearly the same thing to the model — but to the customer they are different documents. For exact
codes, IDs and names, keyword search is better. Scenario R-04 in doc 14 is this failure.

---

## Common misunderstandings

- **"The model stores a dictionary of definitions."** It stores vectors whose relative positions
  reflect usage. There is no definition anywhere.
- **"Each dimension means something."** Meaning is spread across directions involving many
  dimensions; individual dimensions are rarely interpretable.
- **"The embedding is the token's meaning."** In an LLM, the embedding table's row is only a starting
  point. The token's effective meaning is its contextual vector after many blocks.
- **"Any embedding works for search."** Embeddings from a model trained for search (on question and
  passage pairs) work far better than averaged vectors from a model trained for something else.

---

## What to take away

1. **Token IDs are arbitrary labels.** The model needs vectors in which similar tokens get similar
   numbers.
2. **One-hot vectors make every token equally unrelated to every other**, and are huge. Dense,
   learned vectors fix both problems.
3. **An embedding lookup is reading one row of a table, which equals multiplying a one-hot vector by
   that table.** So the table is an ordinary weight matrix, learned by backpropagation. Moss-7B's has
   131,072,000 parameters.
4. **The dot product measures overlap; cosine similarity measures direction only.** Attention uses
   dot products; search uses cosine similarity.
5. **Relationships become directions**: invoice − customer + vendor ≈ bill in a well-trained space —
   approximately, with real caveats, and with the biases of the training text built in.
6. **Embeddings are learned from context alone.** Words that keep the same company get similar
   vectors, whether by word2vec's neighbour prediction or by an LLM's next-token prediction.
7. **An LLM's embedding table gives static starting vectors; its blocks turn them into contextual
   ones**, so "charge" on a card and "in charge of" payroll end up in different places.
8. **Sums and dot products ignore order**, so a transformer needs separate positional information to
   tell "Mosswood paid the vendor" from "the vendor paid Mosswood".
9. **Search uses a separate sentence-embedding model** producing one vector per passage — 1,024
   numbers per chunk at Mosswood, 144 MB for the whole help centre.

Next: [05-attention-from-scratch.md](05-attention-from-scratch.md), which shows how each token's vector
gathers information from the others — the mechanism that turns static embeddings into contextual
ones.

---

## Sources and further reading

**Good first reads for a beginner:** [13], an illustrated walk through word2vec, and chapter 6 of [7],
which covers vectors, cosine similarity and word2vec from first principles.

1. Mikolov, T., Chen, K., Corrado, G., & Dean, J. (2013). "Efficient Estimation of Word
   Representations in Vector Space." arXiv:1301.3781. https://arxiv.org/abs/1301.3781
2. Mikolov, T., Sutskever, I., Chen, K., Corrado, G., & Dean, J. (2013). "Distributed Representations
   of Words and Phrases and their Compositionality." arXiv:1310.4546.
   https://arxiv.org/abs/1310.4546 — introduces negative sampling.
3. Mikolov, T., Yih, W., & Zweig, G. (2013). "Linguistic Regularities in Continuous Space Word
   Representations." *Proceedings of NAACL-HLT 2013*. The "king − man + woman ≈ queen" result.
4. Pennington, J., Socher, R., & Manning, C. D. (2014). "GloVe: Global Vectors for Word
   Representation." *Proceedings of EMNLP 2014*. https://nlp.stanford.edu/projects/glove/
5. Peters, M. E., et al. (2018). "Deep contextualized word representations." arXiv:1802.05365.
   https://arxiv.org/abs/1802.05365 — ELMo.
6. Reimers, N., & Gurevych, I. (2019). "Sentence-BERT: Sentence Embeddings using Siamese
   BERT-Networks." arXiv:1908.10084. https://arxiv.org/abs/1908.10084
7. Jurafsky, D., & Martin, J. H. *Speech and Language Processing* (3rd edition draft), chapter 6,
   "Vector Semantics and Embeddings" (includes the distributional hypothesis and Firth's phrasing).
   https://web.stanford.edu/~jurafsky/slp3/
8. Ethayarajh, K. (2019). "How Contextual are Contextualized Word Representations? Comparing the
   Geometry of BERT, ELMo, and GPT-2 Embeddings." arXiv:1909.00512. https://arxiv.org/abs/1909.00512
9. Bolukbasi, T., Chang, K.-W., Zou, J., Saligrama, V., & Kalai, A. (2016). "Man is to Computer
   Programmer as Woman is to Homemaker? Debiasing Word Embeddings." arXiv:1607.06520.
   https://arxiv.org/abs/1607.06520
10. Nissim, M., van Noord, R., & van der Goot, R. (2020). "Fair is Better than Sensational: Man is to
    Doctor as Woman is to Doctor." *Computational Linguistics*, 46(2). Shows how analogy results
    depend on excluding the input words.
11. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
    https://arxiv.org/abs/1706.03762 — section 3.5 describes sinusoidal positional encodings.
12. Su, J., Lu, Y., Pan, S., Murtadha, A., Wen, B., & Liu, Y. (2021). "RoFormer: Enhanced Transformer
    with Rotary Position Embedding." arXiv:2104.09864. https://arxiv.org/abs/2104.09864
13. Alammar, J. (2019). "The Illustrated Word2vec." https://jalammar.github.io/illustrated-word2vec/
