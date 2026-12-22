# Retrieval-Augmented Generation

This doc teaches how to give a language model the facts it needs at the moment it needs them, by
searching your own documents and putting the best passages into the prompt. That technique is called
**retrieval-augmented generation**, usually shortened to **RAG**. You will see why a model cannot
simply be trusted to know your facts, why you cannot just paste all your documents into the prompt,
how documents are cut into chunks and turned into vectors, how those vectors are searched (exactly
and approximately), how old-fashioned keyword search still earns its place, how the two are
combined and then reordered by a second model, how the retrieved text is assembled into a prompt
that the model will actually use, and how you measure whether retrieval is working. The doc ends
with the five ways retrieval most often fails in production.

Every number comes from Mosswood's help centre, introduced in doc 01: 14,000 articles, about
15.9 million tokens, cut into 35,259 chunks, with a 144 MB embedding index. Small hand-worked
examples (five tiny documents, three-number vectors) are local to this doc.

---

## Why a model needs retrieval at all

### The model's knowledge is frozen, general and public

Doc 00 explained that a language model is trained to produce *likely* text, and that its knowledge
comes from the text it saw during pretraining (doc 09). Three consequences follow, and each one is a
problem for Mosswood.

1. **The knowledge is frozen.** Moss-7B's base model finished training on a fixed date. If Mosswood
   changed its late-fee rules last month, the model has never seen the new rules.
2. **The knowledge is general.** Mosswood's 14,000 help articles may never have appeared in the
   training data at all. Even if a few did, the model saw them once among two trillion tokens
   (doc 01) — nowhere near enough to recall their details reliably.
3. **The knowledge is public.** The model cannot know anything private: a customer's invoices, an
   internal support policy, a feature announced only to beta testers.

Now recall the café owner's question from doc 00: "Why was I charged a late fee on invoice 1042?"
Ask a model with no retrieval and no tools, and it will still answer — that is what it was trained to
do. It might say late fees are "typically 2% after 30 days", because that is a common pattern in
accounting text. That answer is fluent, plausible and wrong for Mosswood, whose rule is 1.5% after a
14-day grace period. This is the gap between *likely* and *true* that doc 00 warned about, and that
doc 16 calls hallucination.

### The fix: look it up, then answer from what you found

Human support agents do not memorise 14,000 articles. They search the help centre, read the two or
three relevant articles, and answer from them. RAG makes the model do the same thing:

1. **Retrieve.** Search Mosswood's documents for the passages most relevant to the question.
2. **Augment.** Put those passages into the prompt, with an instruction to answer from them.
3. **Generate.** Let the model write the answer.

The idea was named and studied by Lewis and colleagues in 2020 [1], building on retrieval work such
as dense passage retrieval [2]. The important shift is this: the model is no longer asked to
*remember* the late-fee rule; it is asked to *read* it from text sitting directly in its prompt. Doc
05 explained that attention lets every generated token draw information from any earlier token in
the context. A rule that is in the context can be copied and applied; a rule that is only faintly
present in the weights tends to be approximated.

(Customer-specific data such as invoice 1042's dates comes through tools instead of retrieval; doc 15
covers that. This doc is about searching *documents*.)

---

## The naive approach: put everything in the prompt

If the model answers best from text in its prompt, why not put the whole help centre in the prompt
and skip search altogether? Count it.

```
Help centre size:           15,866,667 tokens   (doc 01)
Moss-7B context window:          4,096 tokens
15,866,667 ÷ 4,096 ≈ 3,874
```

The help centre is about **3,874 times larger** than the entire context window. It does not fit.

Suppose you use a frontier model with a much larger window. Cost still rules it out. At the
illustrative $3 per million input tokens from doc 01:

```
15.87 million tokens × $3 per million ≈ $47.60 per question
× 336,000 model calls per day     ≈ $16 million per day
```

Even if price were no object, doc 12 explains that every prompt token must be processed (prefill)
and held in the key-value cache, so latency and memory grow with prompt length; and doc 13 explains
that models use information in the middle of very long prompts less reliably than information near
the start or end [11]. Long context windows are useful, but they are not a substitute for choosing
what to show the model.

So you need to select. Mosswood's prompt budget in doc 01 allows **1,600 tokens** of retrieved text:
four passages of about 400 tokens each. Retrieval is the problem of picking the best 1,600 tokens out
of 15.9 million — about 1 token in every 10,000.

---

## The two halves of a RAG system

A RAG system has two separate pipelines that run at different times.

- **Indexing** runs ahead of time, and again whenever documents change. It cuts documents into
  passages, turns each passage into a searchable form, and stores it.
- **Querying** runs on every question. It searches the index, picks the best passages, and builds
  the prompt.

```mermaid
flowchart LR
    subgraph IDX["Indexing: ahead of time"]
        A["14,000 help articles"] --> CH["Chunk\n500 tokens,\n50-token overlap"]
        CH --> EMB["Embed each chunk\n1,024 numbers"]
        CH --> KW["Build keyword index"]
        EMB --> VS["Vector index\n35,259 vectors, 144 MB"]
    end
    subgraph QRY["Querying: every question"]
        Q["Customer question"] --> QE["Embed the question"]
        Q --> QK["Keyword search"]
        QE --> DS["Vector search"]
        DS --> FU["Fuse the two\nranked lists"]
        QK --> FU
        FU --> RR["Rerank the top 20"]
        RR --> TOP["Best 4 chunks,\nabout 1,600 tokens"]
        TOP --> PR["Assemble the prompt"]
        PR --> LLM["Model writes the answer"]
    end
    VS --> DS
    KW --> QK
```

The rest of this doc walks through each box in order.

---

## Chunking: cutting documents into retrievable pieces

### Why not retrieve whole articles?

An average Mosswood article has 850 words, which at 1.33 tokens per word (doc 01) is:

```
850 × 1.33 ≈ 1,131 tokens
```

Four whole articles would be about 4,500 tokens — more than the entire 4,096-token window, never mind
the 1,600-token slice for retrieval. And most of an article is irrelevant to any one question: the
late-fee article also covers reminder emails, currency settings and how to print a statement. You
want the paragraph about grace periods, not the whole page.

Too small is also bad. A 40-token chunk might contain "The fee is 1.5%." without saying *which* fee,
or "after the grace period" without saying how long that is. The meaning is split across chunks, and
search may find one half without the other.

A **chunk** is the unit you index and retrieve. Choosing its size is a trade-off between precision
(small chunks contain less irrelevant text) and self-containedness (large chunks keep related
sentences together).

### Mosswood's chunking, derived

Doc 01 set Mosswood's chunk size at **500 tokens**, with each chunk **overlapping the previous one by
50 tokens**. The overlap exists so that a sentence cut at a chunk boundary still appears whole in one
of the two chunks. Each new chunk therefore starts 450 tokens after the previous one:

```
500 − 50 = 450 tokens of new text per chunk
15,866,667 tokens ÷ 450 ≈ 35,259 chunks
```

The overlap is not free. Every chunk stores 500 tokens, so the index holds:

```
35,259 × 500 = 17,629,500 tokens
17,629,500 ÷ 15,866,667 ≈ 1.11
```

about 11% more text than the help centre itself. That extra text costs embedding time and storage,
which is why overlaps are kept small.

### Fixed-size versus structure-aware chunking

The simplest chunker counts 500 tokens, cuts, steps back 50, and repeats. It is easy to build and
gives predictable sizes, but it cuts wherever the count lands — in the middle of a table, between a
heading and its paragraph, or halfway through a numbered list of steps.

A **structure-aware** chunker uses the document's own structure first. Mosswood's help articles are
written in Markdown with headings, so its chunker:

1. Splits each article at its headings ("Late fees", "Grace periods", "Turning off late fees").
2. Keeps any section of 500 tokens or fewer as one chunk.
3. Splits only longer sections by token count, at paragraph boundaries where possible.
4. Prefixes every chunk with its article title and heading path, for example
   `Invoices › Reminders and fees › Grace periods`, so that a chunk that says "this setting" still
   carries what "this" refers to.

Step 4 matters more than it looks. A chunk reading "You can change it under Settings" is useless on
its own; with the heading path it becomes findable by a search for "late fee settings". Anthropic
reported that adding a short, model-written description of each chunk's place in its document before
embedding it noticeably reduced retrieval failures [15]; Mosswood's heading prefix is a cheap version
of the same idea. (Doc 01 explained that the 400-token average in the prompt is lower than 500 partly
because Mosswood trims this repeated header before inserting chunks into the prompt.)

**When not to bother:** if your documents are short and uniform — product descriptions of 150 words,
FAQ entries of one question and answer — make each document one chunk and skip chunking entirely.

---

## Embeddings: turning text into vectors you can compare

### From doc 04: meaning as direction

Doc 04 explained that an **embedding** is a vector — a list of numbers — positioned so that texts with
similar meaning get vectors pointing in similar directions. Retrieval uses a separate, smaller model
called an **embedding model** whose only job is to turn a passage of text into one such vector. It is
typically an *encoder* transformer of the BERT family (doc 07): it reads the whole passage at once,
in both directions, and its output is pooled into a single vector [3][2]. Mosswood's embedding model
produces vectors of **1,024 numbers** (doc 01).

The embedding model is trained specifically so that a question and a passage that answers it end up
close together, even when they share few words. "How do I stop late fees?" and a chunk titled
"Turning off late fees" should be near each other; a chunk about bank-feed errors should be far away.

### Measuring "close": cosine similarity, worked by hand

Real embeddings have 1,024 numbers, which is impossible to compute by hand. Pretend they have three.

```
question  q = [0.8, 0.5, 0.1]   "How do I stop late fees?"
chunk A   a = [0.7, 0.6, 0.2]   "Turning off late fees"
chunk B   b = [0.1, 0.2, 0.9]   "Bank feed error codes"
```

**Cosine similarity** (doc 04) measures the angle between two vectors: 1 means the same direction, 0
means unrelated, negative means opposite. It is the dot product divided by both lengths:

```
cosine(q, a) = (q · a) ÷ (|q| × |a|)
```

The **dot product** multiplies matching positions and adds:

```
q · a = 0.8×0.7 + 0.5×0.6 + 0.1×0.2 = 0.56 + 0.30 + 0.02 = 0.88
q · b = 0.8×0.1 + 0.5×0.2 + 0.1×0.9 = 0.08 + 0.10 + 0.09 = 0.27
```

The **length** of a vector is the square root of the sum of its squared entries:

```
|q| = √(0.64 + 0.25 + 0.01) = √0.90 ≈ 0.9487
|a| = √(0.49 + 0.36 + 0.04) = √0.89 ≈ 0.9434
|b| = √(0.01 + 0.04 + 0.81) = √0.86 ≈ 0.9274
```

So:

```
cosine(q, a) = 0.88 ÷ (0.9487 × 0.9434) = 0.88 ÷ 0.8950 ≈ 0.983
cosine(q, b) = 0.27 ÷ (0.9487 × 0.9274) = 0.27 ÷ 0.8798 ≈ 0.307
```

Chunk A scores 0.983 and chunk B 0.307, so A is retrieved first. Retrieval with embeddings — called
**dense retrieval**, because every one of the 1,024 numbers is used — is nothing more than this
calculation done for every chunk, followed by sorting.

A practical shortcut: most systems **normalise** every vector to length 1 when it is stored. Then the
lengths in the denominator are all 1, and cosine similarity is simply the dot product — 1,024
multiplications and 1,023 additions.

### Choosing an embedding model

Embedding models differ in quality, vector size, languages supported and cost. The Massive Text
Embedding Benchmark (MTEB) compares many of them across retrieval and other tasks [12], and the BEIR
benchmark measures retrieval quality on domains the models were not trained on [13]. Two cautions for
Mosswood specifically:

1. **Language.** 18% of Mosswood's conversations are in Spanish (doc 01). An English-only embedding
   model will place a Spanish question far from the English article that answers it. Mosswood uses a
   multilingual model, and tests it on the 150 Spanish questions in its evaluation set.
2. **You must re-embed everything if you change models.** Vectors from two different embedding
   models live in unrelated spaces; a question embedded by model B cannot be compared with chunks
   embedded by model A. Changing models means re-embedding all 35,259 chunks (cheap at Mosswood's
   size — see the freshness section — but a large job at 100 million chunks).

---

## Searching the vectors: exact search first

### How much work exact search really is

The simplest search compares the question's vector with every chunk's vector and keeps the best.
This is called **exact** or **brute-force** search. Count the work for one question:

```
35,259 chunks × 1,024 multiply-adds = 36,105,216 ≈ 36 million multiply-adds
```

That sounds like a lot until you remember that a modern CPU core with vector instructions performs
billions of multiply-adds per second. Measured on an ordinary laptop with NumPy (a single matrix
times a vector), all 35,259 comparisons took **about 2 milliseconds** (introduced here; your
hardware will differ). The index itself is the 144 MB from doc 01:

```
35,259 chunks × 1,024 numbers × 4 bytes = 144,420,864 bytes ≈ 144 MB
```

That fits in the memory of any server, or a laptop.

### When you do not need a vector database

This is the point at which many teams install a dedicated vector database. **At Mosswood's size, you
do not need one.** A 144 MB array in the memory of the service that builds prompts, searched exactly
in 2 milliseconds, is simpler, faster to build, perfectly accurate, and has nothing extra to operate.
The repository's [`../VectorDB/`](../VectorDB/) program is a small working example of in-process
vector search in Go.

Reasons that *would* justify a vector database at this size: you need metadata filtering combined
with search and do not want to build it (see the permissions section), you need many services to
share the index, or you need durable incremental updates without rebuilding. Size alone does not.

### When exact search stops being enough

The companion design [`../AISystemDesign/GroundedRAG/`](../AISystemDesign/GroundedRAG/) indexes
**120 million chunks**. Repeat the arithmetic:

```
120,000,000 × 1,024 = 122,880,000,000 ≈ 1.2 × 10¹¹ multiply-adds per query
120,000,000 × 4,096 bytes = 491,520,000,000 bytes ≈ 492 GB of vectors
```

That is about 3,400 times Mosswood's work and memory (120,000,000 ÷ 35,259 ≈ 3,403). A single query
would take seconds, and the vectors would not fit in one machine's memory. At that scale you give up
a little accuracy for a lot of speed, using approximate search.

---

## Approximate nearest-neighbour search: trading a little recall for speed

**Approximate nearest-neighbour** (ANN) search finds *most* of the true closest vectors while
examining only a small fraction of them. The quality measure is **recall**: of the true top 10, how
many did the approximate search return? A recall of 0.95 means it found 9.5 of them on average.
Every ANN method has settings that trade recall against speed. Two families dominate.

### IVF: search only the nearby neighbourhoods

An **inverted file index** (IVF) groups the vectors into clusters ahead of time, using a clustering
method such as k-means, and remembers each cluster's centre. At query time it compares the question
only with the cluster centres, picks the few nearest clusters, and searches only the vectors inside
them. Libraries such as FAISS implement this and many variants [5].

A common starting point is roughly the square root of the number of vectors as the cluster count.
For Mosswood (as an illustration only — Mosswood does not need IVF):

```
√35,259 ≈ 188 clusters, about 35,259 ÷ 188 ≈ 188 vectors each
Search the 8 nearest clusters: 8 ÷ 188 ≈ 4.3% of the index
8 × 188 ≈ 1,500 vectors compared instead of 35,259
```

The setting "how many clusters to search" (often called `nprobe`) is the recall dial. The risk is a
true neighbour sitting just across a cluster boundary, in a cluster you did not search.

### HNSW: a road network for vectors

**Hierarchical navigable small world** graphs (HNSW) take a different approach [4]. Each vector is a
node connected to a handful of its near neighbours. Picture a road network: a few motorways that
cross the whole country, more main roads within each region, and local streets within each town. The
top layer of the graph has few nodes and long links; lower layers have more nodes and shorter links;
the bottom layer contains every vector.

A search starts at the top, greedily moves to whichever neighbour is closer to the question, and
when it can get no closer, drops down a layer and continues. It reaches the right neighbourhood in a
number of steps that grows roughly with the logarithm of the collection size, rather than with the
size itself. HNSW is the default index in most vector databases because it gives high recall at low
latency. Its cost is memory (the links are stored alongside the vectors) and slower inserts.

```mermaid
flowchart TD
    T["Top layer: few nodes,\nlong links"] --> M["Middle layer:\nmore nodes, shorter links"]
    M --> B["Bottom layer:\nevery vector, local links"]
    Q["Question vector"] --> S1["Greedy walk on the top layer\nuntil no neighbour is closer"]
    S1 --> S2["Drop down a layer,\ncontinue the walk"]
    S2 --> S3["On the bottom layer,\ncollect the nearest k"]
```

The practical rule: **start with exact search, measure, and switch to ANN only when latency or memory
forces you to.** When you switch, measure recall against exact search on your own queries, because an
index that misses the right chunk causes the same symptom as a bad embedding model (scenario R-01).

---

## Keyword search: why the old method still earns its place

### What dense retrieval is bad at

Embeddings capture meaning, which is their strength and their weakness. To an embedding model,
"error E-2207" and "error E-2270" look almost identical: both are short error codes in a
troubleshooting context. But to a customer, they are two different problems with two different
fixes. Dense retrieval is weak at exact identifiers, product codes, rare names and numbers — exactly
the things customers paste into a support box. Scenario R-04 is this failure.

Keyword search has the opposite profile: it knows nothing about meaning, but it matches exact words
perfectly. The standard keyword-scoring method is **BM25** [6][16].

### BM25, worked on five tiny documents

BM25 scores a document for a query by adding up a score for each query word that appears in it. Each
word's score has three ingredients:

1. **Rarity** (inverse document frequency, **IDF**). A word that appears in few documents tells you
   more than a word that appears in all of them.
2. **Repetition** (term frequency). A document that mentions the word more often is probably more
   about it — but with diminishing returns.
3. **Length.** A long document mentions everything a bit; a match in a short document counts for
   more.

Take five tiny "documents" (each is one line, so that you can count by hand):

| Doc | Text | Words |
|---|---|---|
| d1 | late fee added when an invoice is overdue | 8 |
| d2 | change late fee settings under reminders | 6 |
| d3 | bank feed error E-2207 means the connection expired | 8 |
| d4 | invoice reminders are sent before the due date | 8 |
| d5 | export invoices and payments to a spreadsheet | 7 |

The query is **"overdue invoice fee"**. The average document length is
(8 + 6 + 8 + 8 + 7) ÷ 5 = 37 ÷ 5 = **7.4 words**.

**Step 1: rarity of each query word.** With N = 5 documents and n = the number containing the word, a
common form of BM25's IDF is:

```
IDF = ln( (N − n + 0.5) ÷ (n + 0.5) + 1 )
```

- "overdue" appears in 1 document (d1): (5 − 1 + 0.5) ÷ (1 + 0.5) = 4.5 ÷ 1.5 = 3.0, so
  IDF = ln(4.0) ≈ **1.386**.
- "invoice" appears in 2 documents (d1, d4): (5 − 2 + 0.5) ÷ (2 + 0.5) = 3.5 ÷ 2.5 = 1.4, so
  IDF = ln(2.4) ≈ **0.876**.
- "fee" appears in 2 documents (d1, d2): same as "invoice", IDF ≈ **0.876**.

Notice that d5's "invoices" does *not* match "invoice". Plain keyword search compares exact tokens;
real search engines add **stemming**, which reduces "invoices" and "invoiced" to "invoice", but that
is a separate step you must choose to apply.

**Step 2: the score of one word in one document.** With the word's count f in the document, and two
standard settings, k₁ = 1.2 (how quickly repetition stops helping) and b = 0.75 (how strongly length
matters):

```
length factor = 1 − b + b × (document length ÷ average length)
word score    = IDF × f × (k₁ + 1) ÷ (f + k₁ × length factor)
```

For d1, which has 8 words:

```
length factor = 1 − 0.75 + 0.75 × (8 ÷ 7.4) = 0.25 + 0.75 × 1.0811 = 1.0608
denominator   = 1 + 1.2 × 1.0608 = 2.2730
"overdue":  1.386 × 1 × 2.2 ÷ 2.2730 ≈ 1.342
"invoice":  0.876 × 1 × 2.2 ÷ 2.2730 ≈ 0.847
"fee":      0.876 × 1 × 2.2 ÷ 2.2730 ≈ 0.847
d1 total ≈ 3.037
```

For d2, which has 6 words and contains only "fee":

```
length factor = 0.25 + 0.75 × (6 ÷ 7.4) = 0.25 + 0.6081 = 0.8581
"fee":  0.876 × 2.2 ÷ (1 + 1.2 × 0.8581) = 1.927 ÷ 2.0297 ≈ 0.949
```

For d4 (8 words, contains "invoice"): the same length factor as d1, so ≈ **0.847**. d3 and d5 contain
no query word and score **0**.

**Ranking:** d1 (3.04), d2 (0.95), d4 (0.85), then d3 and d5. Two details are worth noticing. The
rare word "overdue" contributed the most to d1. And d2 beat d4 even though both matched one word of
the same rarity, because d2 is shorter — its single match is a larger share of its content.

---

## Hybrid retrieval: combining two ranked lists

Dense retrieval finds passages with the right meaning; keyword search finds passages with the right
exact words. **Hybrid retrieval** runs both and merges the results. The difficulty is that their
scores are not comparable: a cosine of 0.83 and a BM25 score of 3.04 are on unrelated scales.

**Reciprocal rank fusion** (RRF) sidesteps this by ignoring the scores and using only each chunk's
*rank* in each list [7]. Each list gives a chunk the score 1 ÷ (k + rank), where k is a constant,
conventionally 60, that stops the first place from dominating. A chunk's fused score is the sum over
the lists it appears in.

### RRF worked on a real Mosswood query

A customer pastes: **"bank feed error E-2207"**. The chunk that actually explains E-2207 is **C88**.

- **Dense search** returns chunks about bank feeds in general: C17 (bank feed troubleshooting), C42
  (connecting a bank), C31, C55, C60, C12, and only then C88, at rank 7. Taking the top 4 from dense
  search alone would miss C88.
- **BM25** matches the exact token "E-2207": C88 at rank 1, then C17, C93, C42.

The rank contributions with k = 60 are:

| Rank | 1 ÷ (60 + rank) |
|---|---|
| 1 | 0.01639 |
| 2 | 0.01613 |
| 3 | 0.01587 |
| 4 | 0.01562 |
| 7 | 0.01493 |

Fused scores:

```
C17: dense rank 1 + BM25 rank 2 = 0.01639 + 0.01613 = 0.03252
C42: dense rank 2 + BM25 rank 4 = 0.01613 + 0.01562 = 0.03175
C88: dense rank 7 + BM25 rank 1 = 0.01493 + 0.01639 = 0.03132
C31: dense rank 3 only          =                   0.01587
C93: BM25 rank 3 only           =                   0.01587
```

C88 moves from seventh to **third**, because it appears in both lists. Chunks that appear in only one
list, however high, fall behind chunks that both methods agree on. C88 is now in the top four, but
not yet first. The next stage fixes that.

---

## Reranking: a slower, more careful second look

The embedding model compares a question and a chunk *without ever reading them together*: each was
turned into a vector separately, and the comparison is just a dot product. That is what makes search
fast — chunk vectors are computed once at indexing time — but it is also a limitation. The model
never sees, for example, that the question says "E-2207" and the chunk explains exactly "E-2207".

A **cross-encoder reranker** is a transformer that reads the question and one chunk *together* as a
single input and outputs one relevance score [8]. Because attention (doc 05) runs across both texts at
once, it can match details precisely. The cost is that nothing can be precomputed: every
(question, chunk) pair needs its own forward pass. Running it over all 35,259 chunks for every
question would be far too slow.

So systems use a **two-stage** design: a fast first stage (hybrid retrieval) narrows 35,259 chunks to
a shortlist, typically 20 to 50, and the slow, accurate reranker orders only that shortlist. Mosswood
reranks the top 20 fused chunks and keeps the best 4. For the E-2207 query, the reranker scores C88
highest, and it lands in first place in the prompt.

(Between these two extremes sit "late interaction" models such as ColBERT, which store a vector per
token rather than per chunk and compare them at query time — more precise than one vector per chunk,
cheaper than a full cross-encoder [9].)

```mermaid
flowchart LR
    ALL["35,259 chunks"] --> HY["Hybrid retrieval\ndense plus BM25,\nfused with RRF\nfast, rough"]
    HY --> SL["Shortlist of 20"]
    SL --> CE["Cross-encoder reranker\nreads question and chunk\ntogether\nslow, precise"]
    CE --> T4["Top 4 into the prompt"]
```

**When not to rerank:** if your evaluation shows that the right chunk is already first most of the
time, a reranker adds latency (tens of milliseconds per query) for little gain. Measure first.

---

## Assembling the prompt so the model uses what you retrieved

### The budget

Doc 01's prompt budget gives retrieval **1,600 tokens**: four chunks of about 400 tokens each after
trimming headers. The other parts of the 3,600-token prompt are the 900-token system prompt, 800
tokens of conversation history and 300 tokens of tool results, and the whole call must stay inside
the 4,096-token window with only 246 tokens to spare (doc 01). If retrieval hands over five long
chunks instead of four trimmed ones, something else must be cut — scenario P-01 in doc 13 and case
study CS-2 in doc 20 show what happens when nobody decides what.

### The instructions that make grounding work

Retrieved text does nothing unless the model is told how to use it. Mosswood's system prompt
includes instructions like these:

```
Answer using only the help-centre excerpts and account data provided below.
Each excerpt has an ID such as [HC-4471]. After each fact you state, cite the
excerpt ID it came from.
If the excerpts do not contain the answer, say you are not sure and offer to
connect the customer with a support agent. Do not guess at fees, dates, or
policies.
```

And the retrieved chunks are inserted with clear labels:

```
<excerpt id="HC-4471" title="Invoices › Reminders and fees › Late fees" updated="2026-10-02">
A late fee is added when an invoice remains unpaid 14 days after its due date.
The default fee is 1.5% of the outstanding balance ...
</excerpt>
```

Each element has a purpose:

- **"Using only the excerpts"** tells the model to prefer the provided text over what it remembers.
  Without it, the model may blend a remembered "typical" rule with the retrieved one.
- **Citations** make answers checkable. A support agent reviewing a conversation can open HC-4471 and
  confirm the 1.5%. Citations also allow automatic checks that every cited ID was actually in the
  prompt (doc 16).
- **Permission to say "not sure"** gives the model a likely, acceptable output for when retrieval
  failed. Without it, the most likely continuation of "answer the question" is an answer — any
  answer.
- **The `updated` date** lets the model, and the reviewer, see how fresh each excerpt is.

### Order matters

Liu and colleagues found that models use information at the start and end of a long context more
reliably than information in the middle [11]. With only four chunks the effect is small, but Mosswood
still places the highest-ranked chunk first and keeps the customer's question at the very end of the
prompt, directly before the answer. Scenario R-02 covers what happens when the right text is in the
prompt and still ignored.

---

## Keeping the index fresh

Mosswood's support writers edit about 40 help articles a week (introduced here). Every edit makes the
old chunks of that article wrong. Freshness is an engineering problem, not a model problem:

1. **Re-index on change.** When an article is saved, delete all its old chunks by article ID, then
   re-chunk and re-embed it. An average article of about 1,131 tokens becomes 3 chunks
   (1,131 ÷ 450 ≈ 2.5, rounded up), so a single edit costs three embedding calls.
2. **Delete is as important as insert.** An article that is retired must have its chunks removed. A
   deleted article whose chunks remain will keep answering questions (scenario R-03).
3. **Store a version or updated date with every chunk**, and show it in the prompt.
4. **Rebuild everything periodically**, both to catch anything the incremental path missed and
   because changing the embedding model requires it.

A full rebuild at Mosswood's size is cheap. The index holds 17,629,500 tokens (computed in the
chunking section). At an illustrative embedding price of $0.10 per million tokens (introduced here):

```
17.63 million tokens × $0.10 per million ≈ $1.76 per full re-embedding
```

At that price, Mosswood rebuilds the whole index every night and treats incremental updates as a way
to be fresh within minutes, not as the only source of truth.

---

## Permissions: retrieve only what this customer may see

Not every document in Mosswood's index is for every reader. Three kinds of chunk carry restrictions:

- **Internal support notes** — guidance written for human agents, such as when agents may waive a
  fee. Customers must never see these.
- **Plan-specific articles** — features only in the Premium plan.
- **Beta articles** — features announced only to customers in a beta programme.

The rule that keeps this safe: **filter before retrieval, not after generation.** Every chunk is
stored with metadata such as `audience: customer | internal`, `plans: [...]` and `beta: true`. The
search runs only over chunks this customer is allowed to see. Once a restricted chunk has been placed
in the prompt, no instruction can reliably stop the model from repeating it, because the model treats
everything in its context as material it may use. Doc 17 covers the broader security picture, and
scenario R-05 below is what happens when this rule is broken.

---

## Evaluating retrieval separately from generation

When an answer is wrong, you need to know whether retrieval failed to find the right text, or the
model failed to use it. So you measure retrieval on its own.

Take a set of questions where a person has marked which chunks are relevant. Mosswood labels the
relevant chunks for questions in its 600-question evaluation set (doc 01). Two common measures:

- **Recall@k**: the fraction of questions for which a relevant chunk appears in the top k results.
  Mosswood uses k = 4, because four chunks reach the prompt.
- **Mean reciprocal rank (MRR)**: for each question, take 1 ÷ (the rank of the first relevant chunk),
  or 0 if none was found; then average. It rewards putting the right chunk first, not just somewhere
  in the list.

### Worked on five questions

| Question | Rank of first relevant chunk | In top 4? | Reciprocal rank |
|---|---|---|---|
| "How do I turn off late fees?" | 1 | yes | 1 ÷ 1 = 1.000 |
| "Why is my bank feed stuck?" | 3 | yes | 1 ÷ 3 = 0.333 |
| "Can I invoice in euros?" | 1 | yes | 1.000 |
| "error E-2207" | not found | no | 0 |
| "How do I add an employee to payroll?" | 2 | yes | 1 ÷ 2 = 0.500 |

```
Recall@4 = 4 found ÷ 5 questions = 0.80
MRR      = (1.000 + 0.333 + 1.000 + 0 + 0.500) ÷ 5 = 2.833 ÷ 5 ≈ 0.567
```

The single "not found" is the most useful row: it points straight at scenario R-04. Frameworks such
as RAGAS go further and use a model to score whether the final answer is faithful to the retrieved
text and relevant to the question [14]; doc 16 discusses using models as graders, and its pitfalls.

```mermaid
flowchart TD
    W["Wrong answer"] --> Q1{"Was a relevant chunk\nin the top 4?"}
    Q1 -->|"no"| RF["Retrieval failure\nR-01, R-03, R-04"]
    Q1 -->|"yes"| Q2{"Did the answer\nfollow the chunk?"}
    Q2 -->|"no"| GF["Generation failure\nR-02, doc 16"]
    Q2 -->|"yes"| DF["The document itself\nis wrong or outdated"]
```

The surveys by Gao and colleagues [10] catalogue many further refinements — rewriting the query
before searching, retrieving iteratively, letting the model decide when to retrieve. Add them only
when your evaluation shows a specific failure they address.

---

## Failure scenarios

### R-01 · The right article exists but is never retrieved

**What you see.** A customer asks "Can I stop charging clients a penalty when they pay late?" The
assistant replies that it is not sure and offers a human agent. The help centre has a clear article,
"Turning off late fees", that answers it exactly.

**Mechanism.** Two causes are common. *Vocabulary mismatch*: the customer says "penalty" and "pay
late"; the article says "late fee" and "overdue". A weak or English-only embedding model, or keyword
search alone, may not connect them. *Chunk-boundary loss*: the article's heading "Turning off late
fees" landed in one chunk and the instructions in the next, and the instruction chunk, without its
heading, says only "Open Settings and clear the checkbox" — which matches nothing in the question.

**Confirm it.** Run the question through retrieval alone and print the top 20 chunks with their
scores and ranks. Find the right chunk's rank. If it is below 4, retrieval failed. Look at the
chunk's text exactly as indexed: does it carry its heading path?

**Recover.** Add the failing question and its correct chunk to the evaluation set. As an immediate
fix, re-chunk the article so that heading and instructions stay together.

**Prevent.** Use structure-aware chunking with heading prefixes. Use hybrid retrieval so either
method can rescue the other. Track recall@4 on the evaluation set for every change to chunking, the
embedding model or the index settings, and when using ANN, measure its recall against exact search.

### R-02 · The right text is retrieved but the answer ignores it

**What you see.** The prompt contains HC-4471, which says the late fee is 1.5% after a 14-day grace
period. The assistant answers "late fees are usually 2% after 30 days".

**Mechanism.** The model has two competing sources: the retrieved text and its own trained
expectations (the "typical" rule it saw many times in pretraining). If the instructions do not say
firmly to prefer the excerpts, if the relevant chunk sits in the middle of a long prompt among
irrelevant ones [11], or if the relevant sentence is buried deep inside a long chunk, the trained
pattern can win. Smaller models such as Moss-7B are more prone to this than frontier models.

**Confirm it.** Log the exact prompt for the bad answer. Confirm the correct text is present. Re-run
the same prompt several times (doc 08 explains why outputs vary); then re-run with the correct chunk
moved first and the irrelevant chunks removed. If the answer becomes correct, it is a context-use
failure, not a retrieval failure.

**Recover.** Strengthen the grounding instruction, put the best chunk first, and send fewer, more
relevant chunks rather than more.

**Prevent.** Require citations, and automatically check that every number in the answer appears in a
cited excerpt (doc 16). Include "the prompt contradicts common knowledge" cases in the evaluation set.
If a fine-tuned model shows this persistently, add training examples where the excerpts override a
common pattern (doc 11).

### R-03 · Stale chunks answer with last year's prices

**What you see.** In January, the assistant tells a customer the Plus plan costs $30 a month. The
price changed to $35 on 1 January, and the pricing article was updated that day.

**Mechanism.** The index still contains chunks from the old version of the article. Either the
re-indexing job failed silently, or it inserted the new chunks without deleting the old ones, so both
versions are retrievable — and the old one happened to rank higher for this question's wording.

**Confirm it.** Search the index by article ID and count the chunks; compare with what chunking the
current article produces. Check the `updated` dates on the chunks that were retrieved. Check the
indexing job's logs for the article's save event.

**Recover.** Delete all chunks for the article and re-index it. Run the nightly full rebuild
immediately rather than waiting.

**Prevent.** Make re-indexing an atomic replace by article ID (delete old chunks and insert new ones
as one operation). Alert when the indexing job fails or falls behind. Compare the index's article
versions against the help centre's on a schedule. Show `updated` dates in the prompt so that
reviewers notice stale citations.

### R-04 · Exact codes and IDs do not match in vector search

**What you see.** A customer pastes "error E-2207" and gets a generic bank-feed troubleshooting
answer. The help centre has an article specifically about E-2207, which says the bank's authorisation
expired and must be renewed — a fix the generic article does not mention.

**Mechanism.** The embedding model represents "E-2207" by its general meaning — "some error code
about bank feeds" — and places it close to every bank-feed chunk. Doc 03 also explains that the
tokenizer splits such codes into several fragments, so the exact string carries little weight in the
vector. The specific article ranks seventh, outside the top four, exactly as in the RRF example
above.

**Confirm it.** Run the query through dense search alone and through BM25 alone and compare the rank
of the E-2207 article in each. A large gap (seventh versus first) confirms it.

**Recover.** Turn on hybrid retrieval with RRF, so the exact keyword match lifts the chunk into the
shortlist, and rerank.

**Prevent.** Use hybrid retrieval by default whenever users type identifiers, codes, product names or
numbers. Make sure the keyword tokenizer keeps codes like "E-2207" intact rather than splitting them
at the hyphen. Add identifier queries to the evaluation set — they are the ones dense-only systems
fail.

### R-05 · A document the user may not see appears in the answer

**What you see.** A customer complains that the assistant told them: "Support agents may waive one
late fee per year if you ask." That sentence comes from an internal support note never meant for
customers.

**Mechanism.** The internal notes were indexed alongside public articles, and the audience filter was
applied *after* retrieval — or not at all for one code path. The internal chunk was the best match
for "can my late fee be waived?", reached the prompt, and the model used it, as it uses everything in
its context.

**Confirm it.** Find the conversation's logged prompt and look for chunks with `audience: internal`.
Query the index for that chunk and inspect its metadata. Check every retrieval code path for where the
filter is applied.

**Recover.** Remove internal chunks from the customer-facing index immediately, or enforce the filter
in the search query itself. Review recent conversations for other leaks.

**Prevent.** Keep internal and customer content in separate indexes where possible. Otherwise,
enforce metadata filters inside the search call, with a default of "deny" when metadata is missing.
Add automated tests that search for known internal phrases with a customer identity and assert zero
results. Doc 17 (scenario X-03) covers the related risk of one customer's data reaching another.

---

## What to take away

1. **A model's own knowledge is frozen, general and public.** For your facts, retrieve the text and
   put it in the prompt, so the model reads the rule instead of approximating it.
2. **You cannot paste everything in.** Mosswood's help centre is about 3,874 context windows long;
   retrieval picks the best 1,600 tokens out of 15.9 million.
3. **Chunking decides what can be found.** Keep headings with their content; Mosswood's 500-token
   chunks with 50-token overlap produce 35,259 chunks and 11% extra stored text.
4. **Dense retrieval is cosine similarity plus sorting.** At 35,259 chunks, exact search takes about
   2 milliseconds over a 144 MB array — no vector database needed. ANN methods such as HNSW and IVF
   become necessary at around a hundred million chunks.
5. **Keyword search catches what embeddings miss**, especially codes and IDs. Combine the two with
   reciprocal rank fusion, then let a cross-encoder rerank a short list.
6. **Grounding depends on the prompt**: label excerpts, require citations, and give the model
   explicit permission to say it is not sure.
7. **Freshness and permissions are engineering problems.** Replace an article's chunks atomically,
   delete retired ones, and filter by audience before search, never after generation.
8. **Measure retrieval on its own** with recall@k and MRR, so you can tell a retrieval failure from a
   generation failure.

Next: [15-tools-agents-and-mcp.md](15-tools-agents-and-mcp.md), which explains how the assistant
fetches customer-specific data such as invoice 1042 by calling functions.

---

## Sources and further reading

**Good first reads for a beginner:** [1] for the original RAG idea, [10] for a broad survey of how
RAG systems are built today, and [16] for the fundamentals of keyword search and evaluation measures.

1. Lewis, P., et al. (2020). "Retrieval-Augmented Generation for Knowledge-Intensive NLP Tasks."
   arXiv:2005.11401. https://arxiv.org/abs/2005.11401
2. Karpukhin, V., et al. (2020). "Dense Passage Retrieval for Open-Domain Question Answering."
   arXiv:2004.04906. https://arxiv.org/abs/2004.04906
3. Reimers, N., & Gurevych, I. (2019). "Sentence-BERT: Sentence Embeddings using Siamese
   BERT-Networks." arXiv:1908.10084. https://arxiv.org/abs/1908.10084
4. Malkov, Y. A., & Yashunin, D. A. (2016). "Efficient and robust approximate nearest neighbor
   search using Hierarchical Navigable Small World graphs." arXiv:1603.09320.
   https://arxiv.org/abs/1603.09320
5. Johnson, J., Douze, M., & Jégou, H. (2017). "Billion-scale similarity search with GPUs."
   arXiv:1702.08734. https://arxiv.org/abs/1702.08734 — the paper behind the FAISS library.
6. Robertson, S., & Zaragoza, H. (2009). "The Probabilistic Relevance Framework: BM25 and Beyond."
   *Foundations and Trends in Information Retrieval*, 3(4), 333–389.
7. Cormack, G. V., Clarke, C. L. A., & Büttcher, S. (2009). "Reciprocal Rank Fusion Outperforms
   Condorcet and Individual Rank Learning Methods." *Proceedings of the 32nd International ACM SIGIR
   Conference on Research and Development in Information Retrieval* (SIGIR '09).
8. Nogueira, R., & Cho, K. (2019). "Passage Re-ranking with BERT." arXiv:1901.04085.
   https://arxiv.org/abs/1901.04085
9. Khattab, O., & Zaharia, M. (2020). "ColBERT: Efficient and Effective Passage Search via
   Contextualized Late Interaction over BERT." arXiv:2004.12832. https://arxiv.org/abs/2004.12832
10. Gao, Y., et al. (2023). "Retrieval-Augmented Generation for Large Language Models: A Survey."
    arXiv:2312.10997. https://arxiv.org/abs/2312.10997
11. Liu, N. F., et al. (2023). "Lost in the Middle: How Language Models Use Long Contexts."
    arXiv:2307.03172. https://arxiv.org/abs/2307.03172
12. Muennighoff, N., Tazi, N., Magne, L., & Reimers, N. (2022). "MTEB: Massive Text Embedding
    Benchmark." arXiv:2210.07316. https://arxiv.org/abs/2210.07316
13. Thakur, N., Reimers, N., Rücklé, A., Srivastava, A., & Gurevych, I. (2021). "BEIR: A
    Heterogeneous Benchmark for Zero-shot Evaluation of Information Retrieval Models."
    arXiv:2104.08663. https://arxiv.org/abs/2104.08663
14. Es, S., James, J., Espinosa-Anke, L., & Schockaert, S. (2023). "RAGAS: Automated Evaluation of
    Retrieval Augmented Generation." arXiv:2309.15217. https://arxiv.org/abs/2309.15217
15. Anthropic (2024). "Introducing Contextual Retrieval."
    https://www.anthropic.com/news/contextual-retrieval
16. Manning, C. D., Raghavan, P., & Schütze, H. (2008). *Introduction to Information Retrieval*.
    Cambridge University Press. Freely available online from the Stanford NLP Group; chapters 6
    (scoring and term weighting) and 8 (evaluation) cover the ideas in this doc's keyword-search and
    evaluation sections.
