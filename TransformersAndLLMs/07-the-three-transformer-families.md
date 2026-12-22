# The Three Transformer Families

Doc 06 built the transformer block. This doc shows that the same block can be arranged into three
quite different kinds of model, depending on two choices: **which tokens each token is allowed to
look at**, and **whether there is a second, separate input sequence**. The three arrangements —
encoder-decoder, encoder-only and decoder-only — have different training objectives, are good at
different jobs, and are the reason "a transformer" can mean a translation system, a search
embedding model or a chat assistant. The doc ends with a decision guide that uses Mosswood's own
tasks to show when each family is the right tool, and when calling a large chat model is the wrong
one.

You need doc 05 (attention and the causal mask) and doc 06 (the block).

---

## One block, two choices

Every transformer in this doc is built from the block in doc 06: attention, then a feed-forward
network, with residual connections and normalisation. What differs is:

1. **The attention mask.** Can each token look at *every* other token in its sequence
   (**bidirectional** attention), or only at itself and earlier tokens (**causal** attention, the
   mask from doc 05)?
2. **The number of sequences.** Does the model read one sequence, or does it read an input sequence
   and write a separate output sequence, with a way for the output to look at the input?

Those two choices give three families:

| Family | Attention | Sequences | Best-known example |
|---|---|---|---|
| Encoder-decoder | Bidirectional over the input, causal over the output, plus cross-attention between them | Two | The original transformer [1], T5 [5] |
| Encoder-only | Bidirectional | One | BERT [2] |
| Decoder-only | Causal | One | GPT [3][4][8], Llama, Moss-7B |

The rest of the doc takes them in historical order.

---

## The original design: an encoder and a decoder, built for translation

The transformer was introduced for machine translation [1]. Suppose Mosswood wants to translate a
help-centre sentence into Spanish for its Spanish-speaking customers:

```
English:  Your invoice is overdue
Spanish:  Su factura está vencida
```

The model has two stacks of blocks.

**The encoder** reads the English sentence. Its attention is **bidirectional**: every English token
can look at every other English token, before and after it. There is no reason to hide anything —
the whole English sentence is available from the start. The encoder's output is one enriched vector
per English token.

**The decoder** writes the Spanish sentence one token at a time, like the generation loop in doc 00.
Its own attention over the Spanish written so far is **causal**, because the Spanish words not yet
written must not be visible. And each decoder block has a third sub-layer, between its
self-attention and its feed-forward network: **cross-attention**.

### Cross-attention: the output looks at the input

Cross-attention is ordinary attention (doc 05) with one change: **the queries come from one
sequence and the keys and values come from another.**

- The **queries** come from the decoder — from the Spanish tokens written so far.
- The **keys and values** come from the encoder's output — from the English tokens.

So when the decoder is about to write the word after "Su", its query asks, loosely, "which English
word should I be translating now?". The key for "invoice" matches well, the decoder pulls in
"invoice"'s value, and it writes "factura". When it reaches the word after "está", the query
matches "overdue" and it writes "vencida". Cross-attention is the modern form of the attention
Bahdanau and colleagues added to recurrent translators in 2014 (doc 05): the output looking back at
the input, with learned weights.

```mermaid
flowchart LR
    subgraph ENC["Encoder: reads English, bidirectional"]
        E1["Your"] --- E2["invoice"] --- E3["is"] --- E4["overdue"]
    end
    subgraph DEC["Decoder: writes Spanish, causal"]
        D1["Su"] --> D2["factura"] --> D3["está"] --> D4["vencida"]
    end
    ENC -->|"cross-attention:\nkeys and values\nfrom the encoder"| DEC
```

A decoder block is therefore three sub-layers: causal self-attention, cross-attention, and the
feed-forward network, each with its residual connection and normalisation.

This design is natural whenever there is a clear input and a clear output that are different
things: English in, Spanish out; a long document in, a summary out. But researchers soon found that
each half was useful on its own.

---

## Encoder-only models: reading in both directions

### Keep the encoder, drop the decoder

In 2018, Devlin and colleagues at Google kept only the encoder stack and trained it on huge amounts
of text. The result, **BERT** (Bidirectional Encoder Representations from Transformers), produces a
context-aware vector for every token in its input — and, because its attention is bidirectional,
each token's vector is informed by words on **both** sides [2].

Why does that matter? Consider two Mosswood support messages:

```
The charge on my card was reversed by the bank.
The charge you added for late payment is wrong.
```

To understand "charge" in the first sentence — a card transaction — the decisive words ("card",
"reversed", "bank") come *after* it. A causal model reading left to right has to commit to a
representation of "charge" before it has seen them. A bidirectional encoder sees the whole sentence
at once, so its vector for "charge" can reflect both sides. For tasks where the whole text is
available up front and you want to *understand* it, that is a real advantage.

### How you train a model that can see everything: masked language modelling

There is a catch. If every token can see every other token, you cannot train it to predict the next
token — the next token is visible, so it would just copy it. BERT uses a different training task,
**masked language modelling**: hide some tokens and ask the model to fill them in [2].

Take a sentence from Mosswood's help centre:

```
Original:  Your invoice is overdue by 16 days
Input:     Your [MASK] is overdue by 16 days
Target:    predict "invoice" at the masked position
```

BERT chooses **15%** of the tokens in each training example. Of those, 80% are replaced with a
special `[MASK]` token, 10% with a random token, and 10% are left unchanged — so that the model
cannot learn to pay attention only when it sees `[MASK]`, a token that never appears in real use
[2]. The model must predict the original token at every chosen position, using context from both
sides.

The original BERT also had a second task, predicting whether two sentences appeared next to each
other in the source text. Later work, notably RoBERTa, found that removing that second task and
simply training longer on more data with more varied masking gave a better model [7].

BERT came in two sizes: BERT-base with about 110 million parameters and BERT-large with about 340
million [2] — tiny next to Moss-7B's 6.74 billion.

### What encoder-only models are used for

An encoder-only model does not write text. It turns text into vectors, and you put a small,
task-specific layer on top:

- **Classification.** BERT adds a special `[CLS]` token at the start of every input. Its final
  vector serves as a summary of the whole input; a small layer on top maps it to class
  probabilities — for example "billing", "payroll", "bank feeds". You fine-tune the whole model on
  a few thousand labelled examples [2].
- **Labelling individual tokens.** A small layer on top of each token's vector can mark, for
  example, which tokens form an invoice number or a date.
- **Embeddings for search.** Averaging (or otherwise pooling) the token vectors gives one vector
  for the whole passage. Trained appropriately, passages with similar meaning get nearby vectors
  [10]. This is how retrieval systems turn help articles and questions into the vectors doc 04
  describes and doc 14 searches.

**Mosswood uses two encoder-only models.** The first is its **embedding model** for retrieval,
which turns each of the 35,259 help-centre chunks into a 1,024-entry vector (doc 01). The second is
a **ticket-topic classifier** (introduced here): a BERT-base-sized encoder, fine-tuned to sort
incoming support emails into **40 topics** so they reach the right team. Why not just ask Moss-7B?
Per token, a model's arithmetic is roughly proportional to its parameter count (doc 01's "2
operations per parameter per token"):

```
6,738,415,616 ÷ 110,000,000 ≈ 61
```

The classifier does about one-sixtieth of the work per token, runs on an ordinary CPU server, and,
having been fine-tuned on thousands of Mosswood's own labelled tickets, is usually at least as
accurate on this one narrow job.

### What encoder-only models cannot do

Because they are not trained to predict the next token, encoder-only models cannot generate text
fluently. You could try to fill in `[MASK]` tokens one at a time, but each prediction is made
assuming all the others are already known, so the result is not a coherent piece of writing. For
generation, you need the third family.

---

## Decoder-only models: predicting the next token

### Keep the decoder, drop the encoder

At the same time as BERT, OpenAI's **GPT** took the other half: a stack of decoder blocks with
causal self-attention and no cross-attention (there is no encoder to cross-attend to), trained to
predict the next token [3]. This is exactly the architecture from docs 05 and 06, and the one
Moss-7B uses. GPT-2 (2019, up to 1.5 billion parameters) [4] and GPT-3 (2020, 175 billion) [8]
kept the same design and made it much larger.

### Why decoder-only won for generation and general-purpose models

In 2018, BERT dominated the benchmarks for understanding text, and many researchers expected
bidirectional models to stay ahead. Today, almost every general-purpose LLM is decoder-only. Five
reasons, each building on ideas from earlier docs:

**1. Every token is a training signal.** In next-token prediction, every position in a training
example has a target: the token after it. In masked language modelling, only the masked 15% do.
For a 512-token training example:

```
Decoder-only: 511 predictions (every position except the last has a next token)
BERT-style:   15% × 512 = 76.8 ≈ 77 predictions
511 ÷ 77 ≈ 6.6 times more learning signal from the same text
```

When the amount of training is limited by compute and data, extracting more signal per token
matters.

**2. One interface for every task.** A decoder-only model takes text and continues it. Any task you
can describe in text becomes a continuation: "Translate into Spanish: Your invoice is overdue →",
"Classify this ticket into one of these topics: …", "Answer the customer's question: …". GPT-2
showed that a large enough model performs some tasks this way with no task-specific training at
all [4], and GPT-3 showed that putting a few worked examples in the prompt — in-context learning —
works well across many tasks [8]. An encoder-only model needs a new task-specific layer and a
fine-tune for each job; a decoder-only model needs a new prompt.

**3. Generation is what it was trained to do.** The training task and the use are the same:
predict the next token, append it, repeat (doc 00). Nothing has to be adapted to write text.

**4. It is simple to scale.** One stack, one objective, one kind of block. There is no balancing of
encoder size against decoder size, and the scaling laws described in doc 09 were measured on
exactly this design.

**5. It suits the key-value cache.** With causal attention, a token's vectors depend only on the
tokens before it, so when a new token is appended, nothing computed for the earlier tokens changes.
Their keys and values can be stored once and reused for every later step — the key-value cache from
doc 01 and doc 12. In a bidirectional encoder, appending one token changes the vectors of **every**
earlier token (they can all see the new one), so everything would have to be recomputed for each
new token. For a chat assistant that appends hundreds of tokens per turn, that difference is
decisive.

The cost of the decoder-only choice is the one BERT exploited: each token in the prompt is
understood only in light of what came before it. In practice, large decoder-only models compensate
well — by the time the model generates its answer, the final positions have seen the whole prompt —
and the advantages above have outweighed this limitation.

---

## Encoder-decoder models revisited: T5 and "text-to-text"

The encoder-decoder design did not disappear. In 2019, Raffel and colleagues at Google trained
**T5** (Text-to-Text Transfer Transformer), an encoder-decoder model, and framed *every* task as
turning one piece of text into another [5]. The task is named in the input:

```
Input:  translate English to German: The invoice is overdue.
Output: Die Rechnung ist überfällig.

Input:  summarize: <a long help-centre article>
Output: <a short summary>
```

T5 was pretrained with a variant of masked language modelling called **span corruption**: whole
runs of consecutive tokens are replaced by single placeholder tokens, and the decoder must write out
the missing runs. Raffel and colleagues compared many architectures and objectives systematically
and trained models up to 11 billion parameters [5]. Around the same time, Facebook's **BART**
combined a bidirectional encoder with an autoregressive decoder and trained it to reconstruct text
that had been corrupted in various ways — shuffled sentences, deleted spans, masked tokens — which
made it particularly strong at summarisation [6].

Encoder-decoder models remain a sensible choice when the input and output are clearly separate and
the input is read once and fully — translation and summarisation are the classic cases. The encoder
reads the whole input bidirectionally, once, and the decoder attends to it through cross-attention
while writing.

---

## The three families side by side

| | Encoder-only | Decoder-only | Encoder-decoder |
|---|---|---|---|
| Attention | Bidirectional | Causal | Bidirectional (input), causal (output), cross-attention |
| Training objective | Fill in masked tokens | Predict the next token | Reconstruct corrupted or target text |
| Output | A vector per token | Next-token probabilities | Next-token probabilities, conditioned on the input |
| Generates text | No | Yes | Yes |
| Typical sizes | 100 million to 1 billion | 1 billion to hundreds of billions | 100 million to about 11 billion |
| Examples | BERT, RoBERTa | GPT family, Llama, Moss-7B | Original transformer, T5, BART |
| Strong at | Classification, token labelling, search embeddings | Chat, open-ended generation, following instructions, in-context learning | Translation, summarisation |
| Weak at | Writing text | Cheapest option for narrow, high-volume understanding tasks | Open-ended chat; less common in today's general-purpose models |

```mermaid
flowchart TD
    BLOCK["The transformer block\nfrom doc 06"] --> ENCO["Encoder-only\nbidirectional, one sequence\nBERT"]
    BLOCK --> DECO["Decoder-only\ncausal, one sequence\nGPT, Llama, Moss-7B"]
    BLOCK --> ENDE["Encoder-decoder\ntwo sequences with cross-attention\noriginal transformer, T5, BART"]
    ENCO --> U1["Classify, label tokens,\nembed for search"]
    DECO --> U2["Chat, generate,\nfollow instructions"]
    ENDE --> U3["Translate,\nsummarise"]
```

---

## Choosing a family for a job: Mosswood's tasks

The question to ask is not "which family is best?" but "what does this task need to produce, how
many times a day, and how much does each call cost?". Here is how Mosswood answers it for four real
tasks.

**Routing 40 topics of support email.** The output is one label from a fixed list; the volume is
every incoming email; latency should be low; and Mosswood has thousands of past emails already
labelled by its support team. This is a classification task, and a fine-tuned **encoder-only**
model is the right tool: about 61 times less arithmetic per token than Moss-7B, and accurate
because it was trained on exactly this data. When Mosswood was first exploring the idea, before it
had labelled data, it prototyped with a prompt to a chat model — "classify this email into one of
these 40 topics" — which worked well enough to prove the idea was useful. Then it replaced the
prompt with a cheap classifier. That sequence — prototype with a general model, then replace it
with a specialised one once the task is clear and data exists — is common and sensible.

**Finding help articles for a question.** The output is a vector per passage, compared by
similarity (doc 04). An **encoder-only** embedding model is the standard choice (doc 14).

**Translating the help centre into Spanish.** Input and output are separate texts. An
**encoder-decoder** model trained for translation is a natural fit. Mosswood instead uses its
**decoder-only** frontier model, because it already pays for it, because the model handles
Mosswood's product terminology when given a glossary in the prompt (doc 13), and because the volume
— a few hundred changed articles a week — is small. At high volume, a dedicated translation model
would be cheaper.

**Answering customers in conversation.** Open-ended generation that must follow instructions, use
retrieved text and call tools. This is what **decoder-only** models are for: Moss-7B and the
frontier model.

```mermaid
flowchart TD
    START["What must the model produce?"] --> Q1{"Free-form text?"}
    Q1 -->|"no: a label, a score\nor a vector"| Q2{"High volume and\nlabelled data available?"}
    Q2 -->|"yes"| ENC["Fine-tune an\nencoder-only model"]
    Q2 -->|"not yet"| PROTO["Prototype with a prompt\nto a decoder-only model,\nreplace it later"]
    Q1 -->|"yes"| Q3{"A fixed input mapped to a\nseparate output, at high volume?\ntranslation or summarisation"}
    Q3 -->|"yes"| ED["Consider an\nencoder-decoder model"]
    Q3 -->|"no: conversation,\ninstructions, tools"| DEC["Decoder-only LLM"]
```

**When not to reach for a large decoder-only model:** whenever the output is a label, a number or a
vector, the volume is high, and you can obtain a few thousand labelled examples. A small encoder
will be cheaper, faster and often more accurate. The flexibility of a chat model is worth paying for
when the task is open-ended or still changing, not when it is narrow and stable.

---

## Seeing the three families in code

You can feel the difference between the families in a few lines of Python with the Hugging Face
`transformers` library, which Tunstall, von Werra and Wolf's book teaches in depth [9]. The model
names below are small public checkpoints chosen so the code runs on a laptop CPU; they are examples
of each family, not recommendations.

**Encoder-only: fill in a blank.** A BERT model predicts the masked word using context on both
sides — the task it was trained on:

```python
from transformers import pipeline

fill = pipeline("fill-mask", model="bert-base-uncased")
for guess in fill("Your [MASK] is overdue by 16 days.")[:3]:
    print(guess["token_str"], round(guess["score"], 3))
```

You get a short list of candidate words with probabilities — likely "payment", "invoice", "bill"
or similar. The model does not write a sentence; it scores one blank.

**Decoder-only: continue the text.** A GPT-2 model generates tokens one at a time:

```python
generate = pipeline("text-generation", model="gpt2")
print(generate("Your invoice is overdue because", max_new_tokens=20)[0]["generated_text"])
```

It writes a continuation. GPT-2 is a small base model, so the continuation will be fluent but not
necessarily sensible; doc 10 explains why a base model does not answer questions.

**Encoder-decoder: map one text to another.** A T5 model reads the input with its encoder and
writes the output with its decoder:

```python
translate = pipeline("translation_en_to_de", model="t5-small")
print(translate("The invoice is overdue.")[0]["translation_text"])
```

The task prefix ("translate English to German:") is added for you by the pipeline — the
text-to-text framing from the T5 section.

Three things to notice. First, the input and output of each pipeline match the family's training
objective: a blank, a continuation, a mapping. Second, the encoder-only model is the only one that
returns *scores* rather than text, which is exactly what makes it convenient for classification.
Third, the first run of each pipeline downloads the model's weights; doc 01's arithmetic applies
here too: BERT-base at about 110 million parameters is roughly 440 MB in 4-byte floats, while
Moss-7B in bf16 is 13.48 GB.

To turn the encoder into a classifier like Mosswood's ticket router, you would load it with a
classification layer on top (`AutoModelForSequenceClassification` with `num_labels=40`) and
fine-tune it on labelled tickets; the book cited above walks through this end to end [9].

---

## Common misconceptions

1. **"BERT is an old GPT."** They are different families with different objectives. BERT reads in
   both directions and fills in blanks; GPT reads left to right and predicts the next token. Both
   appeared in 2018.
2. **"Decoder-only models can't understand text because they only read left to right."** Each
   prompt token sees only earlier tokens, but the positions that produce the answer have seen the
   entire prompt. Large decoder-only models understand text very well; they are simply not the
   cheapest option for narrow tasks.
3. **"Encoder-decoder models are obsolete."** They are less common for general-purpose assistants
   but remain a good fit for translation and summarisation.
4. **"Every NLP task now needs an LLM."** Classification and search embeddings at volume are still
   usually best served by small encoder models.

---

## What to take away

1. **All three families use the same block.** They differ in the attention mask (bidirectional or
   causal) and in whether there is a separate input sequence connected by cross-attention.
2. **Cross-attention takes queries from the output sequence and keys and values from the input
   sequence** — it is how an encoder-decoder's output looks at its input.
3. **Encoder-only models (BERT) read in both directions and are trained by filling in masked
   tokens.** They produce vectors, not text, and are the right tool for classification, token
   labelling and search embeddings.
4. **Decoder-only models (GPT, Llama, Moss-7B) are trained to predict the next token.** They won for
   general-purpose models because every token is a training signal (511 versus about 77 per
   512-token example), one prompt interface covers every task, generation is native, they scale
   simply, and causal attention makes the key-value cache possible.
5. **Encoder-decoder models (T5, BART) suit tasks with a clearly separate input and output**, such
   as translation and summarisation.
6. **Choose by the output, the volume and the data.** Mosswood routes 40 email topics with a small
   encoder doing about one-sixtieth of Moss-7B's work per token, and keeps decoder-only models for
   conversation.

Next: [08-generating-text-decoding-and-sampling.md](08-generating-text-decoding-and-sampling.md),
which takes the decoder-only model's next-token probabilities and shows every way of turning them
into text.

---

## Sources and further reading

**Good first read for a beginner:** [9], a practical book that builds and fine-tunes models from
all three families with the Hugging Face libraries, with a chapter on each kind of task in this doc.

1. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762 — the original encoder-decoder transformer and cross-attention
   ("encoder-decoder attention").
2. Devlin, J., Chang, M.-W., Lee, K., & Toutanova, K. (2018). "BERT: Pre-training of Deep
   Bidirectional Transformers for Language Understanding." arXiv:1810.04805.
   https://arxiv.org/abs/1810.04805 — masked language modelling, the 15% and 80/10/10 rule, the
   `[CLS]` token, and the base and large model sizes.
3. Radford, A., Narasimhan, K., Salimans, T., & Sutskever, I. (2018). "Improving Language
   Understanding by Generative Pre-Training." OpenAI.
   https://cdn.openai.com/research-covers/language-unsupervised/language_understanding_paper.pdf
4. Radford, A., Wu, J., Child, R., Luan, D., Amodei, D., & Sutskever, I. (2019). "Language Models
   are Unsupervised Multitask Learners." OpenAI.
   https://cdn.openai.com/better-language-models/language_models_are_unsupervised_multitask_learners.pdf
5. Raffel, C., et al. (2019). "Exploring the Limits of Transfer Learning with a Unified
   Text-to-Text Transformer." arXiv:1910.10683. https://arxiv.org/abs/1910.10683 — T5, span
   corruption, and the systematic comparison of architectures and objectives.
6. Lewis, M., et al. (2019). "BART: Denoising Sequence-to-Sequence Pre-training for Natural
   Language Generation, Translation, and Comprehension." arXiv:1910.13461.
   https://arxiv.org/abs/1910.13461
7. Liu, Y., et al. (2019). "RoBERTa: A Robustly Optimized BERT Pretraining Approach."
   arXiv:1907.11692. https://arxiv.org/abs/1907.11692
8. Brown, T. B., et al. (2020). "Language Models are Few-Shot Learners." arXiv:2005.14165.
   https://arxiv.org/abs/2005.14165
9. Tunstall, L., von Werra, L., & Wolf, T. (2022). *Natural Language Processing with
   Transformers* (revised edition). O'Reilly Media.
10. Reimers, N., & Gurevych, I. (2019). "Sentence-BERT: Sentence Embeddings using Siamese
    BERT-Networks." arXiv:1908.10084. https://arxiv.org/abs/1908.10084 — how to train an encoder so
    that whole-sentence vectors can be compared for search.
