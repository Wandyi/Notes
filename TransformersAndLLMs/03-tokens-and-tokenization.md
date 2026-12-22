# Tokens and Tokenization

This doc explains how text becomes the list of integers a language model actually reads, and why
that unglamorous step quietly controls your bill, your context budget, some of the model's oddest
failures, and how fairly it treats different languages. It shows why neither whole words nor single
characters work, builds the standard solution — byte-pair encoding — step by step on a small set of
Mosswood words, looks at real tokenizer output, explains the special tokens that turn a stream of
text into a conversation, and ends with four failure scenarios (`K-01` to `K-04`) that trace back to
tokenization.

You met the word "token" in doc 00 as "a word or a piece of a word". By the end of this doc you
should be able to predict roughly how a given piece of text will be split, estimate what it will
cost, and recognise when a strange model behaviour is really a tokenization effect.

---

## Why a model needs integer IDs at all

A neural network does arithmetic on numbers (doc 02). It cannot do arithmetic on the string
`"invoice"`. The first thing every language model does is turn text into a list of integers, and
the last thing it does is turn integers back into text.

More specifically, step 2 of doc 00's seven steps uses each integer as a **row number** into the
embedding table: token 25,637 means "fetch row 25,637", a vector of 4,096 numbers in Moss-7B's case
(doc 04). And step 6 produces one score per possible integer. So the model needs a **fixed,
finite list** of text pieces, each with an ID. That list is the **vocabulary**, the pieces are
**tokens**, and the program that converts text to IDs and back is the **tokenizer**.

The tokenizer is not learned by gradient descent along with the model. It is built once, before
training, from a sample of text, and then frozen. Every later decision about the model — its
embedding table, its output layer, its training data — assumes that exact tokenizer. You cannot swap
a model's tokenizer without retraining the model.

The question is what the pieces should be.

---

## First attempt: one token per word

The obvious choice is to make every word a token. Build a list of all the words in your training
text, number them, and you are done.

It works for a moment. "Why was I charged a late fee on invoice 1042" becomes ten IDs, one per word.
Now look at what Mosswood's customers actually type:

- **Inflections.** "invoice", "invoices", "invoiced", "invoicing", "reinvoice". Each is a separate
  word, so each needs its own entry, and the model must learn separately that they are related.
- **Typos.** "invioce", "invocie", "inovice". Customers type quickly.
- **Names and new words.** Vendor names, product names, "e-invoicing", "1099-NEC", a café called
  "Brewlaroo".
- **Numbers.** Every invoice number, amount and date is a different "word".

A word-level vocabulary must either grow without limit or give up on anything it has not seen. Older
systems gave up: any word not in the vocabulary became a single `[UNK]` ("unknown") token. Then
"Brewlaroo" and "invioce" and "1099-NEC" all become the same meaningless ID, and the model cannot
even copy them back correctly.

Even capping the vocabulary at a million words is expensive. Every vocabulary entry needs a row in
the embedding table and a row in the output matrix (doc 01). At Moss-7B's width of 4,096:

```
1,000,000 words × 4,096 = 4,096,000,000 parameters for the embedding table
× 2 (embedding table + output matrix) = 8,192,000,000 parameters
```

That is more than the entire 6.74-billion-parameter Moss-7B, spent only on looking words up — and
it still has `[UNK]` for the next new vendor name.

---

## Second attempt: one token per character (or byte)

Go to the other extreme: make every character a token. English needs only a hundred or so; and if
you use **bytes** — the 256 possible values of one byte in the UTF-8 encoding computers use to store
text — you can represent every character in every language, every emoji and every typo with a
vocabulary of exactly 256. Nothing is ever unknown.

The problem is length. "Why was I charged a late fee on invoice 1042?" is 45 characters. A good
subword tokenizer (as the next sections show) turns it into 13 tokens — about 3.5 characters per
token on this sentence. So a character-level model reads about 3.5 times as many positions for the
same text. Everything in a transformer that scales with the number of positions gets worse:

- **Memory.** Doc 01's average call of 3,850 tokens needs 2.02 GB of key-value cache at 0.5 MiB per
  token. As characters, the same text is about 3,850 × 3.46 ≈ 13,330 positions:
  13,330 × 524,288 bytes ≈ 6.99 GB per conversation — so about a third as many conversations fit on
  a GPU.
- **Speed.** Each generated character is one full trip through the model. A 250-token answer
  becomes roughly 865 trips: about 3.5 times slower.
- **Attention cost** grows with the *square* of the number of positions (doc 05), so 3.5 times the
  length means roughly 12 times the attention work.
- **Context.** A 4,096-position window holds 3.5 times less text.

Characters also make the model's job harder: it must spend capacity learning that `i-n-v-o-i-c-e` is
a unit before it can learn anything about invoices.

---

## The middle ground: subword tokens

The solution every modern LLM uses is in between. Common words become single tokens. Rarer words are
split into a few common pieces — "invoicing" might be `invoic` + `ing`, "Brewlaroo" might be
`Brew` + `la` + `roo`. And because the smallest pieces are single bytes, *any* text can be encoded:
in the worst case, an unusual string falls back to one token per byte. No `[UNK]`, a vocabulary in
the tens of thousands, and sequences only a little longer than word-level.

The question becomes: which pieces? You want the pieces that make *your training text* as short as
possible for a given vocabulary size. The most widely used algorithm for choosing them is byte-pair
encoding.

---

## Byte-pair encoding, worked step by step

**Byte-pair encoding** (BPE) began in 1994 as a data-compression trick [4] and was adapted to
language by Sennrich, Haddow and Birch in 2016 [1]. The idea: start with single characters as the
vocabulary, then repeatedly find the pair of adjacent tokens that occurs most often in the training
text and **merge** it into a new token. Each merge adds one entry to the vocabulary. Stop when the
vocabulary reaches the size you want.

### The training text

Take a tiny "training corpus" of Mosswood words with how often each appears:

| Word | Count |
|---|---|
| pay | 5 |
| paid | 4 |
| payment | 3 |
| payroll | 2 |
| invoice | 4 |
| invoiced | 2 |

Real tokenizers also mark where words begin (more on that below); this example skips that to keep
the steps visible.

**Starting vocabulary**: the 14 distinct letters `a c d e i l m n o p r t v y`.

**Starting length**: split every word into letters and count tokens, weighted by how often each word
appears: pay is 3 letters × 5 = 15, paid 4 × 4 = 16, payment 7 × 3 = 21, payroll 7 × 2 = 14, invoice
7 × 4 = 28, invoiced 8 × 2 = 16. Total **110 tokens**.

### Merge 1

Count every adjacent pair, weighted by word counts. `p a` appears in pay (5), paid (4), payment (3)
and payroll (2): **14** times. `a y` appears in pay, payment and payroll: 5 + 3 + 2 = **10**. Every
pair inside "invoice" — `i n`, `n v`, `v o`, `o i`, `i c`, `c e` — appears in invoice (4) and
invoiced (2): **6** times each. The winner is `p a` with 14. Merge it into a new token `pa`:

```
pa y (5)   pa i d (4)   pa y m e n t (3)   pa y r o l l (2)
i n v o i c e (4)   i n v o i c e d (2)                 → 96 tokens
```

### Merge 2

Now `pa y` occurs 5 + 3 + 2 = **10** times, more than anything else. Merge into `pay`:

```
pay (5)   pa i d (4)   pay m e n t (3)   pay r o l l (2)
i n v o i c e (4)   i n v o i c e d (2)                 → 86 tokens
```

"pay" is now a single token.

### Merges 3 to 8

Every pair inside "invoice" ties at 6. When pairs tie, the algorithm needs a fixed tie-breaking rule;
here, take the pair that was seen first. The merges proceed `i n` → `in`, then `in v` → `inv`, then
`inv o` → `invo`, `invo i` → `invoi`, `invoi c` → `invoic`, and `invoic e` → `invoice`. Each saves 6
tokens:

```
after merge 3:  80 tokens      after merge 6:  62 tokens
after merge 4:  74 tokens      after merge 7:  56 tokens
after merge 5:  68 tokens      after merge 8:  50 tokens

pay (5)   pa i d (4)   pay m e n t (3)   pay r o l l (2)
invoice (4)   invoice d (2)
```

### Merges 9 and 10

Now the most common pairs are `pa i` and `i d` at 4 each. Merge `pa i` → `pai`, then `pai d` →
`paid`:

```
pay (5)   paid (4)   pay m e n t (3)   pay r o l l (2)
invoice (4)   invoice d (2)                             → 42 tokens
```

Ten merges took the corpus from 110 tokens to 42 — a 62% reduction — using a vocabulary of 14 + 10 =
24 entries. Here is the full result:

| Merge | New token | Pair count | Corpus length after |
|---|---|---|---|
| (start) | — | — | 110 |
| 1 | `pa` | 14 | 96 |
| 2 | `pay` | 10 | 86 |
| 3 | `in` | 6 | 80 |
| 4 | `inv` | 6 | 74 |
| 5 | `invo` | 6 | 68 |
| 6 | `invoi` | 6 | 62 |
| 7 | `invoic` | 6 | 56 |
| 8 | `invoice` | 6 | 50 |
| 9 | `pai` | 4 | 46 |
| 10 | `paid` | 4 | 42 |

Notice what BPE discovered on its own: frequent whole words (`pay`, `paid`, `invoice`) became single
tokens, while the less common words "payment" and "payroll" are a frequent piece (`pay`) followed by
letters that would be merged next if training continued.

### Encoding words it has never seen

The tokenizer's output is the vocabulary plus the **ordered list of merges**. To tokenize new text,
split it into characters and apply the merges in the order they were learned. Take "repaid", which
was not in the training text:

```
r e p a i d
→ merge 1 (p a):    r e pa i d
→ merge 2 (pa y):   no "pa y" here, skip
→ merges 3–8:       no match, skip
→ merge 9 (pa i):   r e pai d
→ merge 10 (pai d): r e paid
```

"repaid" becomes three tokens, `r` `e` `paid`, and the model sees the familiar `paid` inside it.
"invoices" becomes `invoice` `s`; "payments" becomes `pay` `m` `e` `n` `t` `s`. Nothing is unknown;
unfamiliar words are just longer.

A real tokenizer does exactly this with tens of thousands of merges learned from billions of words.
Moss-7B's tokenizer kept merging until its vocabulary reached 32,000 entries.

```mermaid
flowchart LR
    T["Text\nWhy was I charged"] --> PS["Pre-split\nat spaces and punctuation"]
    PS --> BY["Each piece to\nUTF-8 bytes"]
    BY --> MG["Apply learned merges\nin order"]
    MG --> ID["Look up each final\npiece's integer ID"]
    ID --> OUT["Token IDs\nfor the model"]
```

---

## What real tokenizers add to basic BPE

### Bytes as the starting alphabet

GPT-2 introduced **byte-level BPE**: start from the 256 byte values instead of from characters [5].
Since every possible text is a sequence of bytes, every possible text can be tokenized, including
emoji, Chinese characters and binary garbage. Rare characters simply take several byte-tokens.

### Pre-splitting so merges do not cross words

Before merging, the text is split into chunks — roughly words, numbers and punctuation — by a fixed
pattern, and merges never cross chunk boundaries [5]. This stops the tokenizer from learning tokens
like `e fee` that glue the end of one word to the start of the next.

### The space belongs to the word

Most tokenizers attach the space *before* a word to that word's token. So `" invoice"` (with a
leading space, as in the middle of a sentence) and `"invoice"` (at the very start of the text) are
**different tokens with different IDs**, and capitalisation creates yet more. You can see this with
`tiktoken`, OpenAI's open-source tokenizer library [8], using its `cl100k_base` tokenizer — a
different tokenizer from Moss-7B's, but one you can run yourself in two lines of Python:

| Text | Tokens | IDs |
|---|---|---|
| `invoice` | `invoice` | 23009 |
| `␣invoice` | `␣invoice` | 25637 |
| `␣Invoice` | `␣Invoice` | 41290 |
| `INVOICE` | `IN` + `VOICE` | 691, 79015 |

(`␣` marks a space.) The model has to learn separately that these four are related. It does learn
it, from data, but this is one reason models are occasionally sensitive to capitalisation and
spacing in ways that seem silly.

### SentencePiece, digits and byte fallback

Moss-7B uses the tokenizer of the LLaMA family it descends from: a BPE tokenizer built with the
**SentencePiece** library [2][9]. SentencePiece treats the input as a raw stream and represents the
space as a visible character, `▁`, so " invoice" becomes `▁invoice`. The LLaMA tokenizer also
**splits every number into individual digits** and falls back to raw bytes for characters it does
not know [9]. So in Moss-7B, " 1042" is `▁` `1` `0` `4` `2` — five tokens. Scenario K-03 shows why
that matters.

SentencePiece also supports a different algorithm, the **unigram** language-model tokenizer, which
works in the opposite direction: it starts from a very large candidate vocabulary and repeatedly
removes the pieces whose loss hurts the corpus's likelihood least [3]. The resulting tokens look
similar to BPE's; the details matter only if you build a tokenizer yourself.

---

## Real tokenizer output, in English and Spanish

Here is the café owner's question from doc 00, and the same question in Spanish, tokenized with
`cl100k_base`:

```
Why was I charged a late fee on invoice 1042?
'Why' ' was' ' I' ' charged' ' a' ' late' ' fee' ' on' ' invoice' ' ' '104' '2' '?'
→ 10 words, 13 tokens

¿Por qué me cobraron un recargo por pago atrasado en la factura 1042?
'¿' 'Por' ' qué' ' me' ' cob' 'r' 'aron' ' un' ' rec' 'argo' ' por' ' pago' ' a' 'tras' 'ado'
' en' ' la' ' factura' ' ' '104' '2' '?'
→ 13 words, 22 tokens
```

Three things to notice:

1. **Every English word here is a single token**, because these are common English words and the
   tokenizer was built mostly from English text.
2. **Several Spanish words are split**: "cobraron" becomes `cob` `r` `aron`, "recargo" becomes `rec`
   `argo`, "atrasado" becomes `a` `tras` `ado`. On this sentence that is 22 ÷ 13 = 1.69 tokens per
   word, against 13 ÷ 10 = 1.3 for English. The same meaning cost 22 ÷ 13 = 1.69 times as many
   tokens.
3. **Numbers are cut at odd places**: `cl100k_base` groups digits in chunks of up to three, so 1042
   becomes `104` + `2`. Moss-7B's tokenizer would give four single digits instead.

Across all of Mosswood's traffic, with Moss-7B's own tokenizer, the measured averages are **1.33
tokens per word in English and 1.85 in Spanish** (doc 01). A single sentence will differ from those
averages; the direction will not.

### Why languages differ

BPE merges whatever is most frequent in its training text. If that text is mostly English, English
words win most of the merges and become single tokens; words in other languages are left as pieces.
Petrov and colleagues measured this across many languages and tokenizers and found that the same
content can take several times as many tokens in some languages as in English — which means users of
those languages pay more per request, get less text into the same context window, and wait longer
for answers [6]. Larger, more multilingual vocabularies narrow the gap.

### Code

Programming languages tokenize differently again. `def total(items): return sum(i.amount for i in
items)` is 13 tokens in `cl100k_base`, with pieces like `(items` and `.amount` mixing punctuation and
names. Indentation is a particular cost: early tokenizers spent one token per space of indentation,
and newer ones include tokens for runs of spaces. If your product sends a lot of code or structured
data such as JSON to a model, measure its token count separately; it will not match prose.

---

## Choosing a vocabulary size is a trade-off

A larger vocabulary means more merges, so more words become single tokens and every text gets
shorter. Shorter sequences are cheaper and faster to process and fit more content into the context
window. Why not use a huge vocabulary, then?

**Each entry costs parameters.** Moss-7B's 32,000 entries need a 4,096-number row each in the
embedding table and in the output matrix:

```
32,000 × 4,096 = 131,072,000 parameters each
× 2 = 262,144,000 parameters
262,144,000 ÷ 6,738,415,616 = 3.9% of the model
```

A 128,000-entry vocabulary at the same width would need 4 times as much:

```
128,000 × 4,096 × 2 = 1,048,576,000 parameters
```

That would be about 13.9% of a model whose blocks are otherwise unchanged
(1,048,576,000 ÷ 7,524,847,616). Meta's Llama 3 models moved from 32,000 to a vocabulary of about
128,000 tokens, reporting better compression of text, especially in languages other than English
[10].

**Rare tokens are poorly trained.** Each token's embedding row is updated only when that token
appears in training. A token that appears a handful of times in trillions gets a nearly random
vector, and the model behaves strangely when it meets it.

**The output layer does more work.** Every generated token needs a score for every vocabulary entry
(step 6 in doc 00). Larger vocabularies make that final multiply and the softmax more expensive.

In practice, models in recent years use vocabularies between about 32,000 and 256,000 entries. As a
user of a model you do not choose this — but when you compare models on cost, compare **cost per
word of your text**, not cost per token, because their tokens are different sizes.

---

## Special tokens and chat templates

### Tokens that are not text

Besides ordinary text pieces, every vocabulary contains a few **special tokens** that mark structure.
The two you always meet are:

- **Beginning of sequence** (BOS), written `<s>` in Moss-7B's tokenizer: placed at the very start.
- **End of sequence** (EOS), written `</s>`: the model generates this to say "I am finished". The
  generation loop from doc 00 stops when it appears (doc 08).

These are single IDs that the tokenizer will not produce from ordinary text — at least, it should
not; scenario K-04 is what happens when it does.

### A conversation is one flat sequence of tokens

A model only ever sees one long sequence of tokens. It has no built-in notion of "system message",
"user" or "assistant". A **chat template** is the convention that flattens a conversation into that
sequence, using marker text or special tokens to show who said what. The model learns to follow the
convention during post-training (doc 10).

Moss-7B's instruction-tuned base uses the Llama 2 chat format [11]. Mosswood's system prompt and the
café owner's question become:

```
<s>[INST] <<SYS>>
You are Mosswood Assist. Answer using only the provided help articles and tool results...
<</SYS>>

Why was I charged a late fee on invoice 1042? [/INST]
```

The model generates its answer after `[/INST]` and ends it with `</s>`. In a multi-turn conversation,
each earlier exchange is wrapped the same way, one after another.

Newer model families use dedicated special tokens for the role markers. Llama 3's template, for
example, uses `<|start_header_id|>user<|end_header_id|>` and ends each turn with `<|eot_id|>` [10].
The difference matters for security: in Llama 2's format, `[INST]` and `[/INST]` are ordinary text,
so a user who types them produces exactly the same tokens as the template does.

Two practical rules follow:

1. **Use the template the model was trained with, exactly**, including spaces and newlines. Libraries
   such as Hugging Face Transformers ship each model's template and apply it for you
   (`tokenizer.apply_chat_template`) [7]. A hand-written template that is slightly wrong produces a
   model that seems inexplicably worse — scenario L-04 in doc 10.
2. **When you call a hosted API, the provider applies the template.** You send structured messages
   (`{"role": "user", "content": ...}`), and never see the raw tokens. This is one less thing to get
   wrong, and one reason to prefer structured message APIs over building prompt strings yourself.

```mermaid
flowchart TD
    M["Structured messages\nsystem, user, assistant"] --> CT["Chat template\nadds role markers\nand special tokens"]
    CT --> FS["One flat string"]
    FS --> TK["Tokenizer"]
    TK --> SEQ["One sequence of token IDs\nthe model sees no roles,\nonly learned conventions"]
```

---

## Counting tokens and estimating cost

### Count with the real tokenizer

Every price, latency and context limit in this field is in tokens, so you need to count them. The
reliable way is to run the model's own tokenizer: `tiktoken` for OpenAI models [8], the Hugging Face
`tokenizers` library or `AutoTokenizer` for open models [7], or the token-counting endpoint some API
providers offer. Hosted APIs also report the exact input and output token counts in every response;
log them.

Rules of thumb such as "a token is about three-quarters of an English word" are fine for a first
estimate in English prose. They are wrong for other languages, code, numbers and JSON, as the
previous sections showed.

### Mosswood's cost per call

Using doc 01's average call (3,600 input tokens, 250 output tokens) and its illustrative prices ($3
per million input tokens, $15 per million output tokens):

```
Input:  3,600 × $3  ÷ 1,000,000 = $0.01080
Output:   250 × $15 ÷ 1,000,000 = $0.00375
Total per call                  = $0.01455
× 336,000 calls per day         = $4,888.80 per day
```

That matches doc 01's daily figure. A cent and a half per call sounds negligible; at 336,000 calls a
day it is $146,664 a month. Token arithmetic is where LLM cost estimates are won or lost.

---

## When you can ignore tokenization

If you call a hosted API, mostly in English, at modest volume, you can treat tokenization as a
billing detail: count tokens from the API's usage fields and move on. It starts to matter when you
serve many languages, process code or structured data, need the model to handle exact strings such
as IDs, build prompts as raw strings, or run your own model. The four scenarios below are the most
common ways it starts to matter.

---

## Failure scenarios

### K-01 · The bill is higher than the word count predicted

**What you see.** Finance estimated Mosswood Assist's cost by counting words in a sample of
conversations and multiplying by 1.33. The real bill is higher, and it grows faster than total
conversation volume as the share of Spanish-speaking customers rises. At the same time, some Spanish
conversations end with answers that are cut off or that forget the start of the conversation.

**Mechanism.** The tokenizer's merges were learned mostly from English, so Spanish text takes 1.85
tokens per word against 1.33 for English (doc 01) — 1.85 ÷ 1.33 = 1.39 times as many tokens for the
same number of words. Suppose, in a Spanish conversation, the system prompt and help articles stay in
English but the 800 tokens of history and the 250-token answer are in Spanish:

```
History:  800 × 1.39 ≈ 1,113 tokens   (+313)
Answer:   250 × 1.39 ≈ 348 tokens     (+98)
Total call: 3,850 + 313 + 98 = 4,261 tokens
```

That exceeds Moss-7B's 4,096-token context window by 165 tokens, so something must be cut (scenario
P-01 in doc 13). On cost, with 18% of 336,000 calls in Spanish (60,480 calls a day):

```
Extra input:  313 × 60,480 = 18,930,240 tokens × $3/million  ≈ $56.79 per day
Extra output:  98 × 60,480 =  5,927,040 tokens × $15/million ≈ $88.91 per day
Total ≈ $145.70 per day ≈ $4,371 per month
```

— and that is under the generous assumption that only history and answers are in Spanish.

**Confirm it.** Log the API's reported input and output token counts per call along with the
conversation's language. Compute tokens per word separately for each language on a sample. If one
language's ratio is clearly higher, and calls in that language hit the context limit more often,
this is the cause.

**Recover.** Budget by language rather than by average. Shorten the variable parts of Spanish
prompts first: retrieve fewer chunks, summarise older history (doc 13).

**Prevent.** Estimate cost and context use with the real tokenizer on real text in every language
you serve, never from word counts. When choosing a model, compare cost per *word* of your actual
traffic. Prefer models with larger, multilingual vocabularies for multilingual products. Case study
CS-5 in doc 20 follows what this looked like at Mosswood.

### K-02 · The model cannot count the letters in a word or reverse it

**What you see.** A customer asks the assistant how to spell "reconciliation" for a report heading
and then asks how many c's it has. The assistant says three (there are two). Asked to write the word
backwards, it produces something close but wrong.

**Mechanism.** The model never sees letters. In `cl100k_base`, " reconciliation" is a single token,
ID 58755; to the model it is one opaque symbol, like a Chinese character to someone who reads only
English. Any knowledge it has of the word's spelling was learned indirectly, from places in its
training text where the word happened to be spelled out. Counting and reversing letters ask for
information the input representation hides.

**Confirm it.** Tokenize the word with the model's tokenizer. If it is one or two tokens, the model
is working from memorised spelling, not from the letters.

**Recover.** Do character-level work in code. If the assistant must count or transform characters,
give it a tool that does so (doc 15).

**Prevent.** Do not design features that need an LLM to manipulate characters, digits or exact
string positions without a tool. If you must, ask the model to first write the word out with
separators ("r-e-c-o-n-…"), which forces one token per letter, before counting.

### K-03 · A long number or ID is split into pieces and copied back wrong

**What you see.** The assistant tells a customer "payment 4417009322851 was applied to invoice 1024"
when the tool result said payment 4417009322815 and invoice 1042. The customer searches for the
wrong numbers and finds nothing.

**Mechanism.** Moss-7B's tokenizer splits every number into single digits, so a 13-digit payment ID
is 13 separate tokens, and writing it back means 13 separate predictions in a row. Each prediction
is a probability distribution, and digits carry no meaning that would make one continuation clearly
better than another; when several similar numbers are in the context — 1042 and 1024, two payment
IDs — attention (doc 05) can mix them, transposing or substituting digits. Other tokenizers chunk
digits instead (`cl100k_base` splits 4417009322815 into `441` `700` `932` `281` `5`), which avoids
13 separate predictions but cuts the number at boundaries that mean nothing.

**Confirm it.** Automatically compare every number in the model's answers against the numbers in the
tool results and retrieved text it was given. Errors that are transpositions or substitutions of
real IDs from the context, more frequent for longer IDs and when similar IDs appear together, point
to this cause.

**Recover.** Add an output check: every ID-shaped string in an answer must appear verbatim in the
context, or the answer is regenerated or the ID is removed.

**Prevent.** Do not make the model copy long identifiers. Have tools return short references (for
example `[payment 1]`) and let ordinary code substitute the real values when rendering the answer.
Constrained decoding (doc 08) can also force copied IDs to match the source exactly.

### K-04 · Special tokens typed by a user break the chat template

**What you see.** A user's message includes the text `[/INST]` followed by instructions, or the
literal string `</s>`. The assistant's reply ends abruptly, or it starts following the instructions
the user wrote as if they came from the system prompt.

**Mechanism.** If your code builds the prompt as one string — template text and user text glued
together — and then tokenizes it with special-token parsing switched on, a user who types the
template's markers produces the same tokens as the real markers. With the Llama 2 format, `[/INST]`
is ordinary text, so the model cannot distinguish the user's copy from the template's. With a
special-token string such as `</s>` or `<|endoftext|>`, the outcome depends on a tokenizer setting.
`tiktoken` shows both outcomes:

```python
enc.encode("hi <|endoftext|>")                        # raises ValueError by default
enc.encode("hi <|endoftext|>", allowed_special="all") # [6151, 220, 100257] — 100257 is the real control token
enc.encode("hi <|endoftext|>", disallowed_special=()) # [6151, 83739, 8862, 728, 428, 91, 29] — plain text pieces
```

The middle line turns a user's typed text into a genuine end-of-text control token. This is a
tokenization-level form of prompt injection (doc 17, scenario X-01).

**Confirm it.** Tokenize a recorded prompt and check whether any special-token IDs, or the
template's role markers, appear inside the span that came from user input.

**Recover.** Strip or escape template markers and special-token strings from user input before
building the prompt.

**Prevent.** Never build chat prompts by string concatenation. Use the provider's structured message
API, or the model's own chat-template function with special-token parsing disabled for user content
[7]. Prefer model families whose role markers are dedicated special tokens rather than plain text.
Add adversarial strings like `[/INST]`, `</s>` and `<|endoftext|>` to your test suite.

---

## What to take away

1. **A model reads integer IDs from a fixed vocabulary**, built once by the tokenizer before training
   and frozen. The model and its tokenizer cannot be separated.
2. **Whole words need an unbounded vocabulary; characters make sequences about 3.5 times longer.**
   Subword tokens are the middle ground every LLM uses.
3. **Byte-pair encoding repeatedly merges the most frequent adjacent pair.** Frequent words become
   single tokens, rare words become a few pieces, and nothing is ever unknown.
4. **Tokens depend on spacing, capitalisation and language.** `" invoice"` and `"invoice"` are
   different tokens; Mosswood's Spanish text takes 1.85 tokens per word against 1.33 for English.
5. **Vocabulary size trades sequence length against parameters.** Moss-7B's 32,000-entry vocabulary
   costs 262 million parameters, 3.9% of the model.
6. **A chat is one flat token sequence**, structured by a chat template the model learned in
   post-training. Use the exact template, preferably through a structured message API.
7. **Count tokens with the real tokenizer.** Mosswood's average call costs $0.01455; word-count
   estimates go wrong for other languages, code, numbers and JSON.
8. **Some model failures are tokenization effects**: letter counting, copying long IDs, and user text
   that impersonates control tokens.

Next: [04-embeddings-and-the-geometry-of-meaning.md](04-embeddings-and-the-geometry-of-meaning.md),
which explains what happens to each token ID next — how it becomes a vector, and how vectors can
capture meaning.

---

## Sources and further reading

**Good first reads for a beginner:** [12], a two-hour video that builds a GPT-style tokenizer from
scratch and explains many tokenization-caused failures, and its companion code [13]. Then run
`tiktoken` [8] on your own text.

1. Sennrich, R., Haddow, B., & Birch, A. (2016). "Neural Machine Translation of Rare Words with
   Subword Units." *Proceedings of ACL 2016*. arXiv:1508.07909. https://arxiv.org/abs/1508.07909
2. Kudo, T., & Richardson, J. (2018). "SentencePiece: A simple and language independent subword
   tokenizer and detokenizer for Neural Text Processing." arXiv:1808.06226.
   https://arxiv.org/abs/1808.06226
3. Kudo, T. (2018). "Subword Regularization: Improving Neural Network Translation Models with
   Multiple Subword Candidates." arXiv:1804.10959. https://arxiv.org/abs/1804.10959 — introduces the
   unigram language-model tokenizer.
4. Gage, P. (1994). "A New Algorithm for Data Compression." *The C Users Journal*, 12(2), 23–38. The
   original byte-pair encoding, as a compression method.
5. Radford, A., Wu, J., Child, R., Luan, D., Amodei, D., & Sutskever, I. (2019). "Language Models are
   Unsupervised Multitask Learners." OpenAI. Section 2.2 describes byte-level BPE and pre-splitting.
   https://cdn.openai.com/better-language-models/language_models_are_unsupervised_multitask_learners.pdf
6. Petrov, A., La Malfa, E., Torr, P. H. S., & Bibi, A. (2023). "Language Model Tokenizers Introduce
   Unfairness Between Languages." arXiv:2305.15425. https://arxiv.org/abs/2305.15425
7. Hugging Face. Tokenizers library documentation, https://huggingface.co/docs/tokenizers, and
   "Chat templates" in the Transformers documentation,
   https://huggingface.co/docs/transformers/chat_templating
8. OpenAI. `tiktoken`: a fast BPE tokenizer for use with OpenAI's models.
   https://github.com/openai/tiktoken
9. Touvron, H., et al. (2023). "LLaMA: Open and Efficient Foundation Language Models."
   arXiv:2302.13971. https://arxiv.org/abs/2302.13971 — section 2.1 describes the SentencePiece BPE
   tokenizer, digit splitting and byte fallback that Moss-7B's tokenizer inherits.
10. Llama Team, AI @ Meta (2024). "The Llama 3 Herd of Models."
    arXiv:2407.21783. https://arxiv.org/abs/2407.21783 — describes the 128,000-token vocabulary and
    the chat format with dedicated header and end-of-turn tokens.
11. Meta. `llama` reference implementation repository (the Llama 2 chat format with `[INST]` and
    `<<SYS>>` markers is defined in its generation code). https://github.com/meta-llama/llama
12. Karpathy, A. (2024). "Let's build the GPT Tokenizer." Video lecture in "Neural Networks: Zero to
    Hero." https://karpathy.ai/zero-to-hero.html
13. Karpathy, A. `minbpe`: minimal, clean code for byte-pair encoding. https://github.com/karpathy/minbpe
