# What a Language Model Is, and Why Transformers Won

This doc is the foundation for the rest of the primer. It explains what a language model actually
does (it does one surprisingly narrow thing), follows one request from the text a customer types to
the answer they read, tells the short history of why the transformer replaced every design before
it, and defines the vocabulary and the naming scheme that every later doc uses without
re-explaining. If you read nothing else, read this.

You need only a very basic idea of a neural network: that it is a large collection of numbers,
called **weights**, that transform an input into an output, and that "training" means adjusting
those numbers until the outputs are good. If even that is hazy, doc 02 rebuilds it from scratch;
you can read this doc first either way.

---

## Start with one question a customer asks

Mosswood sells accounting software to small businesses (doc 01 introduces the company properly).
Its product has a built-in assistant. A café owner in Austin opens it and types:

```
Why was I charged a late fee on invoice 1042?
```

About half a second later, words start appearing, a few at a time, until the assistant has written:

```
Invoice 1042 was due on 3 November and was paid on 19 November, 16 days late.
Your account's payment terms add a 1.5% late fee after 14 days, so a fee of
$12.60 was added to the $840.00 balance. You can change your late-fee settings
under Settings → Invoices → Reminders and fees.
```

It is tempting to imagine that somewhere inside the assistant there is a program that looked up the
invoice, read the payment terms, did the arithmetic and composed a sentence. Parts of that are true —
Mosswood's system really does fetch the invoice record, as doc 15 explains — but the thing that
*wrote the sentence* does something much narrower and much stranger. It produced the answer one
small piece at a time, and for each piece it did exactly one thing: **it looked at all the text so
far and produced a probability for every possible next piece.** Then a few lines of ordinary code
picked one piece, appended it to the text, and asked again.

That is what a language model is. The rest of this doc unpacks that sentence.

---

## A language model assigns probabilities to the next token

### Start with autocomplete

Your phone's keyboard suggests the next word as you type. Type "see you" and it offers "soon",
"tomorrow", "later". It does this because, across a great deal of text, those words most often
follow "see you". That is a language model in the original sense: a way of assigning a probability
to what comes next given what came before. Claude Shannon, who founded information theory, was
already estimating such probabilities for English letters and words in 1948 and 1951 [1][2].

A large language model is the same idea, scaled up enormously and made far more precise. Give it
the text

```
Your invoice is
```

and it returns a probability for *every* entry in its vocabulary. A small slice of that output
might look like this (illustrative numbers):

| Next piece | Probability |
|---|---|
| ` overdue` | 0.31 |
| ` due` | 0.22 |
| ` paid` | 0.14 |
| ` attached` | 0.09 |
| ` ready` | 0.06 |
| … 31,995 other pieces | 0.18 in total |

The probabilities add up to exactly 1. Notice the leading space in ` overdue`: the model does not
work in whole words. It works in **tokens** — pieces of text that are often a whole word with its
leading space, sometimes part of a word, sometimes a single punctuation mark or digit. Doc 03
explains how text is cut into tokens and why it matters for both cost and behaviour. For now, read
"token" as "a word or a piece of a word".

### Generating text is calling that function in a loop

To write a reply, the system runs a loop:

1. Feed the model all the text so far.
2. Get back a probability for every possible next token.
3. Choose one token — usually by drawing at random, weighted by the probabilities, so that
   ` overdue` is chosen 31% of the time in the example above.
4. Append it to the text and go back to step 1.
5. Stop when the model produces a special "end of answer" token, or when a length limit is reached.

This is called **autoregressive generation**: each new token is generated from ("regressed on")
the model's own previous output. It explains three things you may already have noticed when using
an LLM. The answer arrives a few words at a time, because it is literally produced one token per
loop. The same question can produce different answers, because step 3 is a random draw (doc 08
explains how to control this). And a long answer costs more and takes longer than a short one,
because each token is a separate trip through the model (doc 12 explains why that trip is
expensive).

### Why predicting the next token produces something that looks like understanding

It is fair to be sceptical here. How can "predict the next word" produce an assistant that explains
late fees?

Think about what it takes to predict the next token *well* across trillions of tokens of text. To
predict the word after "The capital of France is", the model must have stored the fact. To predict
the next line of a Python function, it must have absorbed the syntax of Python and the habits of
programmers. To predict the end of "16 days late, so with a 14-day grace period the fee applies
because 16 is", it must have learned something about comparing numbers. Next-token prediction is a
very simple *task description*, but doing it well requires capturing a great deal of structure in
language and in the world that language describes. That is the bet researchers made, and the
results since 2018 have shown it pays off far more than almost anyone expected [10][11].

Keep the scepticism, though, because it points at the most important limitation in this entire
primer. **The model was trained to produce text that is likely, not text that is true.** Most of
the time, in well-covered territory, likely and true coincide. When they do not — an invoice it has
never seen, a policy that changed last month, a fee rule that sounds plausible but does not exist —
the model will produce fluent, confident, likely-sounding text that is wrong. That is what people
call **hallucination**, and doc 16 is devoted to it. Every technique in Part 4 — retrieval, tools,
evaluation, guardrails — exists in large part to manage this gap between likely and true.

---

## One request, from text to answer, in seven steps

Here is what happens inside the model for each turn of the loop above. Every step is the subject of
a later doc; this section gives you the map.

1. **Tokenize.** The text is cut into tokens, and each token is replaced by its integer ID in a
   fixed vocabulary. "Why was I charged" becomes a short list of integers such as `[3750, 471, 306, 20139]` (the
   exact IDs depend on the tokenizer; these are illustrative). Mosswood's model
   has a vocabulary of 32,000 tokens (doc 03).
2. **Embed.** Each token ID is used as a row number into a big table of numbers, the **embedding
   table**. Each row is a list of 4,096 numbers — a **vector** — that the model learned to use as
   that token's starting representation. Now the input is a grid: one row of 4,096 numbers per
   token (doc 04).
3. **Mix information between tokens with attention.** In each layer, every token's vector looks at
   the vectors of the tokens before it and pulls in information from the ones that are relevant.
   The vector for "fee" can pull in information from "late" and "invoice 1042". This step,
   **attention**, is the transformer's central idea (doc 05).
4. **Transform each token with a feed-forward network.** Each token's vector, now enriched with
   context, passes through a small neural network of its own. This is where much of the model's
   stored knowledge appears to live (doc 06).
5. **Repeat steps 3 and 4 many times.** A **transformer block** is one attention step plus one
   feed-forward step, with some plumbing (doc 06). Mosswood's model stacks 32 of these blocks.
   Each block refines every token's vector a little further.
6. **Turn the last token's vector into scores.** After the last block, the vector at the final
   position is multiplied by a matrix that produces one score per vocabulary entry — 32,000
   scores, called **logits**. A function called **softmax** turns these scores into probabilities
   that add up to 1 (docs 02 and 08).
7. **Choose a token and loop.** Code outside the model picks the next token from those
   probabilities, appends it, and the whole process repeats (doc 08).

```mermaid
flowchart LR
    T["Text so far"] --> TK["1 Tokenize\ntext to token IDs"]
    TK --> EM["2 Embed\nIDs to vectors"]
    EM --> BL["3 and 4 Transformer block\nattention, then feed-forward"]
    BL --> RP["5 Repeat for\n32 blocks"]
    RP --> LG["6 Logits and softmax\none probability\nper vocabulary entry"]
    LG --> SM["7 Choose one token"]
    SM -->|"append and loop"| T
```

The only learned parts of this picture are the numbers in the embedding table, in each block, and
in the final scoring matrix. Mosswood's model has 6,738,415,616 of them; doc 01 shows where that
number comes from and doc 06 counts them block by block. Everything else — tokenizing, choosing,
looping — is ordinary code you could read.

---

## A short history: why the transformer won

You do not need history to use an LLM, but a little of it explains *why* the design looks the way
it does. Each step below fixed a specific problem with the step before.

**Counting (n-gram models).** For decades, language models were tables of counts: how often does
"invoice" follow "your"? These **n-gram** models (an n-gram is a run of n words) work for short
contexts but cannot generalise. If "your bill is overdue" appeared in the data and "your invoice is
overdue" did not, the table has nothing to say about the second, because it has no idea that
"bill" and "invoice" mean similar things [2][22].

**Neural language models and embeddings.** In 2003, Bengio and colleagues replaced the count table
with a small neural network that learned a vector for each word [3]. Words used in similar ways end
up with similar vectors, so what the model learns about "bill" transfers to "invoice". Mikolov and
colleagues' word2vec (2013) made learning such vectors cheap and showed how much meaning they
capture [4]. Doc 04 covers this idea, which survives unchanged inside every modern LLM.

**Recurrent networks.** Language is a sequence, so the next design read it as one: a **recurrent
neural network** (RNN) reads one word at a time and carries a running summary, a single vector,
from each word to the next. The LSTM variant (1997) made that summary much better at remembering
across long gaps [18]. In 2014, Sutskever, Vinyals and Le used two LSTMs — one to read a sentence
in one language, one to write it in another — and matched the best translation systems of the day
[5]. But recurrence has two costs. First, the whole input must squeeze through one fixed-size
summary vector, which loses detail in long inputs. Second, word 500 cannot be processed until word
499 is done, so training cannot be spread across the thousands of parallel arithmetic units in a
GPU.

**Attention.** Also in 2014, Bahdanau, Cho and Bengio let the translating network *look back* at
every input word, with learned weights for how much each one matters for the word being written
now [6]. This removed the single-summary bottleneck. It was added on top of the recurrent network,
so the sequential-processing cost remained.

**The transformer.** In 2017, Vaswani and colleagues asked what would happen if you kept attention
and threw away recurrence entirely. Their paper, titled "Attention Is All You Need", introduced the
**transformer** [7]. Because no step depends on the previous word's result, all positions in a
training example can be processed at the same time. That single change made training on GPUs
dramatically faster, which meant models could be trained on far more data. The transformer also
matched or beat the best translation quality of the day at a fraction of the training cost [7].

**Pretraining at scale.** In 2018, OpenAI's GPT (Generative Pre-trained Transformer) showed that a
transformer trained only to predict the next token on a large amount of unlabelled text could then
be adapted cheaply to many tasks [8]. Google's BERT, the same year, did the same with a different
training task and dominated language-understanding benchmarks [9]. GPT-2 (2019) showed that a
larger model could perform some tasks with no adaptation at all, just from a well-phrased prompt
[10]. GPT-3 (2020), with 175 billion parameters, showed that giving the model a few examples inside
the prompt — **in-context learning** — worked well enough to replace task-specific training for
many problems [11]. The same year, Kaplan and colleagues measured how a model's error falls
smoothly and predictably as you increase its size, its data and its training compute; these
**scaling laws** turned model building into something closer to engineering than guesswork [12].

**Assistants.** A model trained only on next-token prediction continues text; it does not follow
instructions. In 2022, OpenAI's InstructGPT work showed that fine-tuning on human-written examples
and then on human preference ratings — a method called **reinforcement learning from human
feedback** (RLHF) — produced a model people strongly preferred, even when it was much smaller [13].
ChatGPT, released in November 2022, applied this to a conversational interface and brought LLMs to
a mass audience [14]. Doc 10 explains these post-training methods.

**Open weights and reasoning models.** In 2023, Meta's LLaMA release put capable model weights in
the hands of researchers and companies [15], which is why a company like Mosswood can run and
adapt its own model today. Since late 2024, a new class of **reasoning models** has been trained,
largely with reinforcement learning, to produce a long chain of intermediate reasoning before
answering, and to get better as they are allowed to "think" longer [16][17]. Doc 18 covers this and
the other active directions.

```mermaid
timeline
    title From counting words to reasoning models
    1948 to 1951 : Shannon estimates the statistics of English
    2003 : Neural language model with learned word vectors
    2013 : word2vec
    2014 : Sequence-to-sequence with LSTMs : Attention for translation
    2017 : The transformer
    2018 : GPT and BERT
    2020 : GPT-3 and in-context learning : Scaling laws
    2022 : InstructGPT and RLHF : ChatGPT
    2023 : Open-weight LLaMA
    2024 to 2025 : Reasoning models
```

The thread through all of this: **every winning step made it possible to learn from more data with
more compute.** Embeddings let knowledge transfer between similar words. Attention removed the
memory bottleneck. The transformer removed the sequential bottleneck, so GPUs could be used fully.
Scaling laws told people how much to spend. That is the real reason the transformer won — not that
it is the cleverest possible design, but that it is the design that best turns money and data into
capability on today's hardware.

---

## The three lives of a model, and which ones you will touch

Every LLM goes through three stages. They differ in cost by many orders of magnitude, and knowing
which stage you are in tells you which docs matter.

**Pretraining** teaches the model language and knowledge by next-token prediction over trillions
of tokens. It takes thousands of GPUs for weeks or months. The base model Mosswood builds on needed
about 8 × 10²² arithmetic operations, which doc 01 converts to roughly 57,000 GPU-hours. Very few
organisations do this. Doc 09 explains it so that you understand what the model learned and why it
fails the way it does.

**Post-training** turns the pretrained "base model", which only continues text, into an assistant
that follows instructions, holds a conversation and refuses harmful requests. It uses far less
compute than pretraining but a great deal of carefully built data. Model providers do the general
version (doc 10). Companies like Mosswood often do a narrow version, called **fine-tuning**, on
their own examples; Mosswood's fine-tune takes under two GPU-hours (docs 01 and 11).

**Inference** is running the finished model to answer requests. It happens millions of times a day,
each time in a fraction of a second to a few seconds. This is where most engineering effort in
industry goes: serving the model fast and cheaply (doc 12), feeding it the right context (docs 13
and 14), letting it act through tools (doc 15), and checking that its answers are good and safe
(docs 16 and 17).

```mermaid
flowchart LR
    P["Pretraining\nnext-token prediction\non trillions of tokens\nweeks, thousands of GPUs"] --> B["Base model\ncontinues text"]
    B --> PT["Post-training\ninstructions and\npreferences\ndays to weeks"]
    PT --> I["Instruction-tuned model\nfollows requests"]
    I --> FT["Optional fine-tuning\non your own examples\nhours"]
    FT --> INF["Inference\nevery request\nmilliseconds to seconds"]
    I --> INF
```

If you are a software engineer joining an AI team, you will most likely spend your time in
inference and fine-tuning, while needing to understand pretraining well enough to reason about the
model's behaviour. Doc 23 maps these stages to job roles.

---

## The vocabulary

These terms are used throughout without re-definition. Each is defined in plain words here, then
in full in the doc that owns it.

**Token.** A piece of text — a word, part of a word, a digit, a punctuation mark — that the model
reads and writes as a single unit. Each token has an integer ID. Prices, speed and context limits
are all measured in tokens. Doc 03.

**Vocabulary.** The fixed list of all tokens a model knows. Mosswood's model has 32,000. Doc 03.

**Vector.** An ordered list of numbers, such as `[0.12, -0.87, 0.33, …]`. The model represents
every token, at every layer, as a vector. The number of entries is the vector's **dimension**.
Doc 04.

**Matrix.** A grid of numbers. Multiplying a vector by a matrix produces a new vector; this is the
single most common operation inside a neural network. Doc 02.

**Embedding.** The vector that represents a token (or, in search, a whole passage). Similar
meanings end up as similar vectors. Doc 04.

**Parameter (weight).** One learned number inside the model. "A 7B model" means a model with about
seven billion of them. Training changes them; inference only reads them. Doc 02.

**Layer / block.** One stage of processing. In a transformer, a **block** is one attention step
plus one feed-forward step. Models are described by how many blocks they stack. Doc 06.

**Attention.** The mechanism that lets each token's vector gather information from other tokens'
vectors, weighted by relevance. Doc 05.

**Logits.** The raw scores the model outputs, one per vocabulary entry, before they are turned into
probabilities. Doc 08.

**Softmax.** The function that turns a list of scores into probabilities that are all positive and
add up to 1. Doc 02.

**Context window.** The maximum number of tokens the model can take into account at once — prompt
plus generated answer. Mosswood's model has 4,096. Docs 01 and 13.

**Prompt and completion.** The prompt is everything you send to the model; the completion (or
output, or response) is what it generates.

**Training and inference.** Training adjusts the parameters using data. Inference uses fixed
parameters to produce outputs. Doc 09 and doc 12.

**Base model and instruction-tuned (chat) model.** A base model has only been pretrained and
continues text. An instruction-tuned model has also been post-trained to follow requests. Doc 10.

**Fine-tuning.** Further training of an existing model on a smaller, specific dataset. Doc 11.

**Hallucination.** Output that is fluent and confident but not supported by fact or by the
provided sources. Doc 16.

**GPU.** Graphics processing unit: a chip with thousands of arithmetic units and very fast memory,
which is what makes training and serving these models practical. Mosswood uses NVIDIA H100s.
Docs 01 and 12.

**FLOP.** One floating-point arithmetic operation, such as a multiplication or an addition. Model
compute is counted in FLOPs; hardware speed in FLOPs per second. Doc 09.

---

## Why this field is hard for an experienced software engineer

You already know how to build large systems. Some of that knowledge transfers directly; some of it
will actively mislead you. These are the differences that trip up experienced engineers most often.

1. **The behaviour is learned, not written.** There is no line of code that decided to add a
   1.5% fee. You cannot set a breakpoint on the model's reasoning. You change behaviour by changing
   data, prompts or training, and you find out whether it worked by measuring.
2. **Outputs are probabilistic.** The same input can produce different outputs (doc 08). Code that
   calls a model has to handle a range of possible answers, including malformed ones.
3. **Correctness is statistical.** A unit test checks one input. A model change can improve 40
   answers and break 3 others. You need an evaluation set of hundreds of examples and a way to
   score them (doc 16) — closer to a load test than a unit test.
4. **The bottlenecks are unfamiliar.** Serving a model is usually limited not by arithmetic but by
   how fast the GPU can read its own memory (doc 12). Intuitions from CPU-bound web services do not
   transfer.
5. **The vocabulary comes from mathematics and research papers.** "Logits", "embeddings", "cross-
   entropy" are simple ideas with intimidating names. This primer defines every one.
6. **The field moves fast, and most of the motion is noise.** New models appear monthly. The ideas
   in this primer — tokens, attention, the key-value cache, retrieval, evaluation — have been stable
   for years and will outlast any particular model. Learn those, then treat each new model as a new
   set of numbers plugged into the same ideas.
7. **Demos are easy and production is hard.** A prototype that answers ten hand-picked questions
   takes an afternoon. Knowing how it behaves on the ten-thousandth real question, at peak load,
   under adversarial input, after the provider updates the model, is the actual job — and it is
   where your existing engineering discipline is most valuable.

---

## How this primer names failures

Docs 03 and 08–17 contain **failure scenarios**: specific, recognisable ways an LLM system goes
wrong. Each has a stable ID made of a letter and a number. The letter names the doc that owns the
scenario:

| Letter | Doc | Area |
|---|---|---|
| `K` | 03 | Tokenization |
| `D` | 08 | Decoding and sampling |
| `T` | 09 | Pretraining |
| `L` | 10 | Post-training and alignment |
| `F` | 11 | Fine-tuning |
| `S` | 12 | Inference and serving |
| `P` | 13 | Prompting and context |
| `R` | 14 | Retrieval |
| `A` | 15 | Tools and agents |
| `E` | 16 | Evaluation and hallucination |
| `X` | 17 | Safety and security |
| `CS` | 20 | Case studies that combine several scenarios |

Every scenario has the same five parts:

- **What you see** — the symptom, as a user or an on-call engineer would first notice it.
- **Mechanism** — what is actually happening inside the model or the system, explained from the
  ideas in the doc.
- **Confirm it** — how to check that this is really the cause, with something you can run or
  measure.
- **Recover** — what to do right now.
- **Prevent** — what to change so that it does not happen again.

The [README's scenario index](README.md#scenario-index) lists every scenario with its title.

---

## The stance this primer takes

Three habits of thought run through every later doc.

**Separate the three places a problem can come from.** When an answer is wrong, ask in order: was
it something the model *could not know or do* (a training question — docs 09–11), something it
*was not given* (a context question — docs 13–15), or something that went wrong *turning its
probabilities into text and actions* (a decoding or orchestration question — docs 08 and 15)? Most
production problems are the second kind, and they are the cheapest to fix.

**Count before you build.** Tokens per request, requests per second, bytes per token of cache,
parameters times bytes per parameter: almost every design decision in this field becomes obvious
once the numbers are written down. Doc 01 shows how, and every later doc reuses its numbers.

**Measure, do not argue.** Two engineers can argue for a week about whether a prompt change helped.
An evaluation set of a few hundred examples settles it in minutes. Doc 16 shows how to build one.

```mermaid
flowchart TD
    W["A wrong or bad answer"] --> Q1{"Could the model\nhave known or done this\nwith perfect context?"}
    Q1 -->|"no"| TR["Training question\ndocs 09 to 11\nfine-tune, change model"]
    Q1 -->|"yes"| Q2{"Was the needed information\nin the prompt, clearly placed?"}
    Q2 -->|"no"| CX["Context question\ndocs 13 to 15\nretrieval, prompt, tools"]
    Q2 -->|"yes"| DC["Decoding or orchestration question\ndocs 08 and 15\nsampling, parsing, loop logic"]
```

---

## Seven questions to ask of any LLM feature

Use these in a design review, or when you inherit an LLM feature and want to know where it will
break.

1. **What is the token budget of one request, and what does a request cost?** System prompt,
   retrieved context, history, tool results and output, each in tokens. (Docs 01, 03 and 13.)
2. **Where does the model get the facts it states?** From its training data, which may be stale or
   absent, or from text you put in the prompt? (Docs 14 and 16.)
3. **What happens when the model is wrong?** Who sees the wrong answer, what can it cause, and how
   would you find out? (Docs 15, 16 and 17.)
4. **How do you know a change made things better?** Is there an evaluation set, and is it run on
   every prompt change and every model change? (Doc 16.)
5. **What can a malicious user, or a malicious document, make it do?** (Doc 17.)
6. **What limits latency and cost at peak, and how much headroom is there?** (Doc 12.)
7. **What happens when the model provider changes the model?** (Docs 16 and 20.)

---

## What to take away

1. **A language model is one function: tokens in, a probability for every next token out.**
   Generation is that function called in a loop, with ordinary code choosing one token each time.
2. **It is trained to produce likely text, not true text.** Hallucination follows directly from
   that, and most of the techniques in Part 4 exist to close the gap.
3. **One forward pass is seven steps**: tokenize, embed, attention, feed-forward, repeat across
   blocks, score with logits and softmax, choose. Only the embedding table, the blocks and the final
   scoring matrix are learned.
4. **The transformer won because it turns compute and data into capability efficiently on GPUs**,
   by processing all positions in parallel during training, not because it is the only design that
   could work.
5. **A model has three lives — pretraining, post-training, inference — separated by orders of
   magnitude in cost.** Most engineering work happens in inference and fine-tuning.
6. **Your engineering experience transfers, with corrections**: behaviour is learned, outputs are
   probabilistic, correctness is statistical, and the bottleneck is usually memory bandwidth.
7. **Scenario IDs are stable.** The letter names the owning doc; every scenario has the same five
   parts.

Next: [01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md), which
introduces Mosswood — the company every example in this primer comes from — and derives every
number the later docs reuse.

---

## Sources and further reading

**Good first reads for a beginner:** [19] for intuition about neural networks and attention through
animation, [20] for a guided build of a GPT from scratch in code, and [21] for an illustrated walk
through the transformer.

1. Shannon, C. E. (1948). "A Mathematical Theory of Communication." *Bell System Technical
   Journal*, 27(3), 379–423. https://doi.org/10.1002/j.1538-7305.1948.tb01338.x
2. Shannon, C. E. (1951). "Prediction and Entropy of Printed English." *Bell System Technical
   Journal*, 30(1), 50–64. https://doi.org/10.1002/j.1538-7305.1951.tb01366.x
3. Bengio, Y., Ducharme, R., Vincent, P., & Jauvin, C. (2003). "A Neural Probabilistic Language
   Model." *Journal of Machine Learning Research*, 3, 1137–1155.
   https://www.jmlr.org/papers/v3/bengio03a.html
4. Mikolov, T., Chen, K., Corrado, G., & Dean, J. (2013). "Efficient Estimation of Word
   Representations in Vector Space." arXiv:1301.3781. https://arxiv.org/abs/1301.3781
5. Sutskever, I., Vinyals, O., & Le, Q. V. (2014). "Sequence to Sequence Learning with Neural
   Networks." arXiv:1409.3215. https://arxiv.org/abs/1409.3215
6. Bahdanau, D., Cho, K., & Bengio, Y. (2014). "Neural Machine Translation by Jointly Learning to
   Align and Translate." arXiv:1409.0473. https://arxiv.org/abs/1409.0473
7. Vaswani, A., Shazeer, N., Parmar, N., Uszkoreit, J., Jones, L., Gomez, A. N., Kaiser, Ł., &
   Polosukhin, I. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762
8. Radford, A., Narasimhan, K., Salimans, T., & Sutskever, I. (2018). "Improving Language
   Understanding by Generative Pre-Training." OpenAI.
   https://cdn.openai.com/research-covers/language-unsupervised/language_understanding_paper.pdf
9. Devlin, J., Chang, M.-W., Lee, K., & Toutanova, K. (2018). "BERT: Pre-training of Deep
   Bidirectional Transformers for Language Understanding." arXiv:1810.04805.
   https://arxiv.org/abs/1810.04805
10. Radford, A., Wu, J., Child, R., Luan, D., Amodei, D., & Sutskever, I. (2019). "Language Models
    are Unsupervised Multitask Learners." OpenAI.
    https://cdn.openai.com/better-language-models/language_models_are_unsupervised_multitask_learners.pdf
11. Brown, T. B., et al. (2020). "Language Models are Few-Shot Learners." arXiv:2005.14165.
    https://arxiv.org/abs/2005.14165
12. Kaplan, J., et al. (2020). "Scaling Laws for Neural Language Models." arXiv:2001.08361.
    https://arxiv.org/abs/2001.08361
13. Ouyang, L., et al. (2022). "Training language models to follow instructions with human
    feedback." arXiv:2203.02155. https://arxiv.org/abs/2203.02155
14. OpenAI (2022, November 30). "Introducing ChatGPT." https://openai.com/index/chatgpt/
15. Touvron, H., et al. (2023). "LLaMA: Open and Efficient Foundation Language Models."
    arXiv:2302.13971. https://arxiv.org/abs/2302.13971
16. OpenAI (2024, September 12). "Learning to Reason with LLMs."
    https://openai.com/index/learning-to-reason-with-llms/
17. DeepSeek-AI (2025). "DeepSeek-R1: Incentivizing Reasoning Capability in LLMs via Reinforcement
    Learning." arXiv:2501.12948. https://arxiv.org/abs/2501.12948
18. Hochreiter, S., & Schmidhuber, J. (1997). "Long Short-Term Memory." *Neural Computation*, 9(8),
    1735–1780. https://doi.org/10.1162/neco.1997.9.8.1735
19. Sanderson, G. (3Blue1Brown). "Neural Networks" video series, including "Transformers, the tech
    behind LLMs" and "Attention in transformers, visually explained."
    https://www.3blue1brown.com/topics/neural-networks
20. Karpathy, A. "Neural Networks: Zero to Hero" (video course), especially "Let's build GPT: from
    scratch, in code, spelled out." https://karpathy.ai/zero-to-hero.html
21. Alammar, J. (2018). "The Illustrated Transformer."
    https://jalammar.github.io/illustrated-transformer/
22. Jurafsky, D., & Martin, J. H. *Speech and Language Processing* (3rd edition draft), chapters on
    n-gram language models, neural networks and transformers. https://web.stanford.edu/~jurafsky/slp3/
