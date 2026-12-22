# Transformers and Large Language Models — A Primer

A collection that teaches how transformers and large language models (LLMs) work, starting from a
very basic idea of what a neural network is and ending at the level a senior software engineer
needs to build, run, evaluate and debug LLM features in production: what a token is and why it
matters to your bill; what "attention" actually computes, worked by hand on a four-word sentence;
how a 6.7-billion-parameter model is put together, counted parameter by parameter; how such a model
is trained, then taught to follow instructions, then adapted to one company's data; why serving it
is limited by memory bandwidth rather than arithmetic; and how retrieval, tools, evaluation and
security turn a model into a product. The last doc is a month-by-month plan for moving from senior
software engineering into AI/ML work.

Most material on this subject is either a stack of research papers, which assume you already speak
the language, or a list of API calls, which teaches you nothing that survives the next model
release. Neither helps when the assistant confidently quotes a late fee that does not exist, when
time-to-first-token triples every afternoon at 2 p.m., or when a fine-tuned model stops saying "I
don't know". Those problems come from a small number of ideas — next-token prediction, attention,
the key-value cache, the difference between what a model was trained to do and what you asked it
to do — and this primer teaches those ideas first and the tools second.

The organising idea:

> **A large language model is one function: given a sequence of tokens, it returns a probability
> for every possible next token. Everything else — chat, reasoning, retrieval, tools, agents — is
> built around calling that function in a loop and choosing what to feed it. When an LLM feature
> misbehaves, the cause is almost always in one of three places: what the function learned
> (training), what you fed it (context), or how you turned its probabilities into text and actions
> (decoding and orchestration).**

## Who this is for

Read this if two or more are true:

- You understand, roughly, that a neural network is layers of numbers adjusted by training, but
  could not explain what a transformer layer computes or why it needs "queries", "keys" and
  "values".
- You call an LLM API at work and cannot predict what a request will cost, how long it will take,
  or why the same prompt sometimes gives a different answer.
- You have been asked to "add AI" to a product and want to know which of prompting, retrieval,
  fine-tuning and agents is the right tool, and what each one costs to run.
- You are a senior software engineer thinking about moving into AI/ML engineering and want a map of
  what to learn, in what order, and what you already know that transfers.
- You are preparing for an interview where "explain attention" or "how would you serve a 7B model"
  will be asked.

**If you only need to call a hosted LLM API well, read docs 00, 03, 08, 13, 14 and 16, then
stop.** Learn what a token is, what temperature does, how to structure a prompt, how retrieval
grounds an answer, and how to build an evaluation set. Everything else in this primer is what
happens inside the model and inside the serving system — valuable for understanding and for a
career move, but not required to ship a good feature on top of someone else's API.

## How this relates to the other collections

- [`../AISystemDesign/GroundedRAG`](../AISystemDesign/GroundedRAG/) is a full system design of a
  retrieval-augmented assistant at 120 million chunks. **This primer's doc 14 teaches the ideas
  that design assumes** — embeddings, chunking, vector search, reranking — at beginner level. Read
  doc 14 first, then the design.
- [`../LangChain/primer`](../LangChain/primer/README.md) teaches LangChain and LangGraph, the
  orchestration libraries. This primer's doc 15 explains what tool calling and agents are *at the
  model level*, so that the frameworks stop looking like magic.
- [`../AISystemDesign/ModelTiering`](../AISystemDesign/ModelTiering/) studies how to route
  requests between models of different sizes. Doc 01 and doc 12 here derive the cost and capacity
  numbers that make routing worthwhile.
- [`../VectorDB`](../VectorDB/) is a small working vector-search program in Go. It is a concrete
  companion to doc 14.

## Start here, in this order

1. **[00-what-a-language-model-is-and-why-transformers-won.md](00-what-a-language-model-is-and-why-transformers-won.md)**
   — read this first. It explains what a language model is, walks one request from text to answer,
   gives a short history of why transformers replaced everything before them, defines the
   vocabulary, and names the scenario letters every later doc uses.
2. **[01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md)** — the
   company every example comes from, with every number derived in visible steps: Mosswood's
   assistant, its 6,738,415,616-parameter model, 336,000 model calls a day, a 0.5 MiB key-value
   cache per token, and why eight GPUs serve the whole product.
3. **[02-neural-networks-refresher-for-engineers.md](02-neural-networks-refresher-for-engineers.md)**
   — if your memory of neural networks is vague, read this before doc 05. It rebuilds neurons,
   loss, gradients and backpropagation with a network small enough to compute by hand.
4. **[05-attention-from-scratch.md](05-attention-from-scratch.md)** — if you read only one doc about
   the transformer itself, read this one.
5. Then read in whatever order matches your gap. The docs cross-reference by scenario ID and by
   doc number rather than assuming you read them in sequence.

If you **want to change careers**, read 00 and 01, then go straight to
[23-transition-roadmap-from-senior-swe-to-ai-ml.md](23-transition-roadmap-from-senior-swe-to-ai-ml.md);
it tells you which of the other docs to read in which month.

If something in your **LLM feature is broken right now**, go to
[20-case-studies.md](20-case-studies.md) and the scenario index below.

If you have **one evening before an interview**, read 00, 05, 06, 08, 12, 14, then
[21-interview-questions-and-self-check.md](21-interview-questions-and-self-check.md).

```mermaid
flowchart TD
    A["00 What a language model is"] --> B["01 Mosswood and its numbers"]
    B --> C["02 Neural network refresher"]
    C --> D["03 Tokens"]
    D --> E["04 Embeddings"]
    E --> F["05 Attention"]
    F --> G["06 The transformer block"]
    G --> H["07 Three families"]
    G --> I["08 Decoding and sampling"]
    I --> J["09 Pretraining"]
    J --> K["10 Post-training"]
    K --> L["11 Fine-tuning and LoRA"]
    I --> M["12 Inference and serving"]
    I --> N["13 Prompting and context"]
    N --> O["14 Retrieval"]
    N --> P["15 Tools and agents"]
    O --> Q["16 Evaluation"]
    P --> Q
    Q --> R["17 Safety and security"]
    L --> S["18 The frontier"]
    M --> S
    G --> T["19 Build a tiny GPT"]
    R --> U["20 Case studies"]
    U --> V["21 Interview questions"]
    V --> W["22 Glossary and checklists"]
    W --> X["23 Transition roadmap"]
```

## Topics

### Part 1 — Foundations

| Doc | Covers |
|-----|--------|
| [00-what-a-language-model-is-and-why-transformers-won.md](00-what-a-language-model-is-and-why-transformers-won.md) | Next-token prediction; one request from text to answer in seven steps; a short history from n-grams to reasoning models; the three lives of a model; the vocabulary; why this field is hard for software engineers; scenario letters; seven questions for any LLM feature |
| [01-the-running-system-and-its-numbers.md](01-the-running-system-and-its-numbers.md) | Mosswood and its assistant; Moss-7B's shape and parameter count; the prompt budget; traffic and tokens per day; API cost; the help-centre corpus; GPU memory, the key-value cache and serving capacity; the base model's training compute; fine-tuning memory; the evaluation set |
| [02-neural-networks-refresher-for-engineers.md](02-neural-networks-refresher-for-engineers.md) | Neurons as weighted sums; layers as matrix multiplication; activation functions; loss; gradient descent; backpropagation worked by hand; softmax and cross-entropy; batches, epochs and learning rates; overfitting; tensors and shapes; a first look at PyTorch |
| [03-tokens-and-tokenization.md](03-tokens-and-tokenization.md) | `K-…`: why models read tokens, not characters or words; byte-pair encoding worked step by step; vocabulary size trade-offs; tokens per word across languages and code; special tokens and chat templates; counting tokens and estimating cost |
| [04-embeddings-and-the-geometry-of-meaning.md](04-embeddings-and-the-geometry-of-meaning.md) | One-hot vectors and why they fail; the embedding table as a lookup; dot product and cosine similarity; how meaning becomes direction; word2vec's idea; contextual versus static embeddings; why the model also needs position; sentence embeddings for search |

### Part 2 — The transformer

| Doc | Covers |
|-----|--------|
| [05-attention-from-scratch.md](05-attention-from-scratch.md) | The problem recurrent networks had; attention as a soft dictionary lookup; queries, keys and values; scaled dot-product attention computed by hand on four tokens; the causal mask; what attention costs as context grows |
| [06-multi-head-attention-and-the-transformer-block.md](06-multi-head-attention-and-the-transformer-block.md) | Multiple heads and why; the feed-forward network; residual connections; layer normalisation and RMSNorm; positional encodings from sinusoids to RoPE; the full decoder block; stacking 32 of them; counting Moss-7B's parameters layer by layer |
| [07-the-three-transformer-families.md](07-the-three-transformer-families.md) | The original encoder-decoder; encoder-only models (BERT) and what they are for; decoder-only models (GPT) and why they won for generation; encoder-decoder models (T5); which family to pick for classification, search, translation and chat |
| [08-generating-text-decoding-and-sampling.md](08-generating-text-decoding-and-sampling.md) | `D-…`: logits to probabilities; the autoregressive loop; greedy decoding; temperature; top-k and top-p; stop sequences and length limits; repetition penalties; constrained and structured output; why outputs vary between runs |

### Part 3 — How LLMs are made

| Doc | Covers |
|-----|--------|
| [09-pretraining-data-objective-and-compute.md](09-pretraining-data-objective-and-compute.md) | `T-…`: the next-token objective and its loss; where training text comes from and how it is cleaned; the 6ND compute rule; scaling laws and Chinchilla; optimisers and learning-rate schedules; mixed precision; data, tensor and pipeline parallelism; what a training run looks like day to day |
| [10-from-base-model-to-assistant.md](10-from-base-model-to-assistant.md) | `L-…`: why a base model does not answer questions; supervised fine-tuning on instructions; chat templates; reward models and RLHF; DPO; constitutional approaches; reinforcement learning with verifiable rewards and reasoning models |
| [11-fine-tuning-and-lora-in-practice.md](11-fine-tuning-and-lora-in-practice.md) | `F-…`: when to fine-tune and when to prompt or retrieve instead; preparing training data; full fine-tuning and its memory bill; LoRA derived from matrix rank; QLoRA; hyperparameters that matter; evaluating a fine-tune; serving many adapters |

### Part 4 — Building with LLMs

| Doc | Covers |
|-----|--------|
| [12-inference-and-serving.md](12-inference-and-serving.md) | `S-…`: prefill versus decode; the key-value cache and its memory; why decoding is limited by memory bandwidth; batching and continuous batching; paged attention; grouped-query attention; quantisation; speculative decoding; latency metrics; capacity planning for Moss-7B |
| [13-prompting-and-context-engineering.md](13-prompting-and-context-engineering.md) | `P-…`: system, user and assistant messages; instructions, examples and few-shot prompting; chain-of-thought; structured output; the context window as a budget; position effects; prompt caching; managing prompts as code |
| [14-retrieval-augmented-generation.md](14-retrieval-augmented-generation.md) | `R-…`: why models need retrieval; chunking; embedding and vector search; approximate nearest neighbours; keyword search and hybrid retrieval; reranking; putting retrieved text into the prompt; citations; freshness and permissions |
| [15-tools-agents-and-mcp.md](15-tools-agents-and-mcp.md) | `A-…`: how a model "calls" a function; the tool loop; ReAct; workflows versus agents; the Model Context Protocol; idempotency and approval for side effects; when an agent is the wrong design |
| [16-evaluation-and-hallucination.md](16-evaluation-and-hallucination.md) | `E-…`: why unit tests are not enough; public benchmarks and what they measure; building your own evaluation set; graders: exact match, code, humans and LLM judges; what hallucination is and why it happens; measuring and reducing it; regression testing across model versions |
| [17-safety-security-and-guardrails.md](17-safety-security-and-guardrails.md) | `X-…`: direct and indirect prompt injection; data leakage between users; excessive agency; input and output guardrails; rate and cost limits; the OWASP list for LLM applications; red-teaming |
| [18-the-frontier.md](18-the-frontier.md) | Mixture-of-experts; long context; alternatives to attention; reasoning models and test-time compute; multimodal models; small models and distillation; interpretability; how to keep up without drowning |

### Part 5 — Practice and career

| Doc | Covers |
|-----|--------|
| [19-build-a-tiny-gpt.md](19-build-a-tiny-gpt.md) | A complete, runnable character-level GPT in PyTorch, explained line by line; training it on a laptop; reading its loss curve; sampling from it; exercises that connect each line to docs 03–08 |
| [20-case-studies.md](20-case-studies.md) | `CS-1…CS-6`: Mosswood incidents walked from first symptom to root cause, recovery and prevention |
| [21-interview-questions-and-self-check.md](21-interview-questions-and-self-check.md) | Questions with model answers for each part of the primer, the follow-ups a strong answer invites, and what separates a senior answer from a beginner's |
| [22-glossary-numbers-and-checklists.md](22-glossary-numbers-and-checklists.md) | Every term defined in one place; the numbers worth remembering; checklists for choosing an approach, launching an LLM feature, changing a model, and debugging a bad answer |
| [23-transition-roadmap-from-senior-swe-to-ai-ml.md](23-transition-roadmap-from-senior-swe-to-ai-ml.md) | The roles in AI/ML and which suit a senior engineer; what transfers and what does not; a phased twelve-month plan with weekly hours, projects and resources; building a portfolio; moving internally versus externally; interview preparation; common mistakes |

## Scenario index

Every failure scenario, by ID. Use it to jump from a scenario cited elsewhere to the doc that owns
it. Every scenario has the same five parts: **What you see**, **Mechanism**, **Confirm it**,
**Recover**, **Prevent**.

| ID | Doc | Scenario |
|---|---|---|
| `K-01` | 03 | The bill is higher than the word count predicted |
| `K-02` | 03 | The model cannot count the letters in a word or reverse it |
| `K-03` | 03 | A long number or ID is split into pieces and copied back wrong |
| `K-04` | 03 | Special tokens typed by a user break the chat template |
| `D-01` | 08 | The same question gives a different answer each time |
| `D-02` | 08 | The output repeats itself in a loop |
| `D-03` | 08 | The answer stops in the middle of a sentence |
| `D-04` | 08 | Temperature zero is still not deterministic |
| `T-01` | 09 | Training loss spikes and does not recover |
| `T-02` | 09 | Loss becomes NaN after a precision change |
| `T-03` | 09 | Evaluation scores look too good because test data leaked into training |
| `T-04` | 09 | The model reproduces training text word for word |
| `L-01` | 10 | The assistant agrees with whatever the user says |
| `L-02` | 10 | Reward hacking: answers get longer, not better |
| `L-03` | 10 | The assistant refuses harmless requests |
| `L-04` | 10 | A chat-template mismatch makes a good model look broken |
| `F-01` | 11 | Fine-tuning taught the style but not the facts |
| `F-02` | 11 | The fine-tuned model lost general skills it used to have |
| `F-03` | 11 | Training loss falls while evaluation scores get worse |
| `F-04` | 11 | Full fine-tuning runs out of GPU memory |
| `S-01` | 12 | Time to first token is fine at night and terrible at peak |
| `S-02` | 12 | The server runs out of key-value cache memory and evicts requests |
| `S-03` | 12 | Quantisation quietly degrades answers on one kind of question |
| `S-04` | 12 | One tenant's very long prompts slow everyone down |
| `P-01` | 13 | Long conversations silently lose their beginning |
| `P-02` | 13 | An instruction in the middle of a long prompt is ignored |
| `P-03` | 13 | JSON output is almost valid and the parser fails |
| `P-04` | 13 | A prompt change that fixed one case broke three others |
| `R-01` | 14 | The right article exists but is never retrieved |
| `R-02` | 14 | The right text is retrieved but the answer ignores it |
| `R-03` | 14 | Stale chunks answer with last year's prices |
| `R-04` | 14 | Exact codes and IDs do not match in vector search |
| `R-05` | 14 | A document the user may not see appears in the answer |
| `A-01` | 15 | The agent calls the same tool over and over |
| `A-02` | 15 | The model invents a tool argument |
| `A-03` | 15 | A side effect runs twice after a retry |
| `A-04` | 15 | With too many tools, the agent picks the wrong one |
| `E-01` | 16 | A fluent, confident, wrong answer |
| `E-02` | 16 | Benchmark scores rise and users are no happier |
| `E-03` | 16 | The LLM judge prefers longer answers and answers from its own model family |
| `E-04` | 16 | A provider's model update changes behaviour overnight |
| `X-01` | 17 | Direct prompt injection reveals the system prompt |
| `X-02` | 17 | Indirect prompt injection through a retrieved document |
| `X-03` | 17 | The assistant reveals another customer's data |
| `X-04` | 17 | One user runs up the bill |
| `CS-1` | 20 | The assistant quoted a late fee that does not exist |
| `CS-2` | 20 | Peak-hour latency after the retrieved context was doubled |
| `CS-3` | 20 | The fine-tune that forgot how to say "I don't know" |
| `CS-4` | 20 | A help article that told the assistant to issue refunds |
| `CS-5` | 20 | The Spanish-language bill |
| `CS-6` | 20 | The silent model update |

## Conventions used in every doc

- **Every number is derived.** Numbers about Mosswood come from doc 01; a number first used
  elsewhere is marked "introduced here". If you change an assumption, the arithmetic shows you what
  else moves.
- **Every claim from outside the primer is cited.** Each doc ends with a **Sources and further
  reading** section. Inline markers such as [3] point to its numbered entries. Papers link to their
  arXiv abstract page where one exists; books and courses link to their official pages. Where a
  doc says a source is a good *first* read for a beginner, it says so explicitly.
- **Prices are illustrative.** GPU-hour and per-token prices change every few months. Doc 01 states
  the assumed prices once; substitute your own and the derivations still hold.
- **Toy examples are local.** Small hand-computed examples (a four-token sentence, a five-word
  vocabulary) belong to the doc that introduces them. Only Mosswood's numbers are shared across
  docs.
