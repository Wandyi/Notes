# Glossary, Numbers Worth Remembering, and Checklists

This doc is the reference you keep open while reading the rest of the primer or while working. It
has three parts. The **glossary** defines every term the primer uses, in plain words, with a pointer
to the doc that explains it properly. The **numbers worth remembering** section collects the handful
of general rules of thumb that let you size almost any LLM system, followed by Mosswood's own
numbers, each with its one-line derivation. The **checklists** turn the primer's lessons into steps
you can follow when choosing an approach, launching a feature, changing a model, debugging a bad
answer, planning capacity or reviewing security.

Nothing here is new: every entry is explained in full elsewhere. Read the glossary entry to remind
yourself what a word means; follow the doc pointer when you need to understand *why*.

---

## Part 1 — Glossary

Terms are in alphabetical order. "Doc NN" names the doc that explains the term in depth. For
longer textbook treatments of the machine-learning terms, see [9], [10] and [11].

**Activation.** The output of a layer (or of one neuron) for a given input. During training,
activations from the forward pass are stored so that backpropagation can use them, which is one
reason training needs much more memory than inference. Doc 02.

**Activation function.** A simple non-linear function applied after a weighted sum, such as ReLU,
GELU or SiLU. Without it, any stack of layers would collapse into one linear transformation.
Doc 02.

**AdamW.** The optimiser most LLMs are trained with. It adapts the step size for each weight using
running averages of the gradient and of its square, and applies weight decay separately from the
gradient update. Its two running averages are why mixed-precision training needs about 16 bytes per
parameter. Docs 09 and 11.

**Agent.** A system in which the model decides, step by step, which tools to call and when to stop,
rather than following a fixed sequence written in code. Doc 15.

**Alignment.** Training a model so that its behaviour matches what its developers intend: helpful,
honest and harmless. In practice, the post-training stage. Doc 10.

**Approximate nearest neighbour (ANN) search.** Finding vectors close to a query vector without
comparing against every stored vector, trading a little accuracy for a large speed-up. HNSW is the
most common method. Doc 14.

**Attention.** The mechanism by which each token's vector gathers information from other tokens'
vectors, weighted by how relevant each one is, computed as softmax(QKᵀ / √d_k) · V. Doc 05.

**Attention head.** One independent attention computation with its own query, key and value
matrices. Moss-7B has 32 heads of 128 numbers each per block. Doc 06.

**Autoregressive generation.** Producing text one token at a time, where each new token is predicted
from all the tokens before it, including the model's own earlier output. Doc 00 and doc 08.

**Backpropagation.** The algorithm that computes the gradient of the loss with respect to every
weight by applying the chain rule backward through the network. Doc 02.

**Base model.** A model that has been pretrained on next-token prediction but not post-trained. It
continues text rather than following instructions. Doc 10.

**Batch.** A group of examples processed together. In training, the gradient is averaged over a
batch. In serving, batching many requests lets one read of the weights serve all of them. Docs 02
and 12.

**Beam search.** A decoding method that keeps the several most probable partial outputs at each step
instead of just one. Common in translation; rarely used for chat because it produces bland,
repetitive text. Doc 08.

**bf16 (bfloat16).** A 16-bit floating-point format with the same exponent range as 32-bit floats
but less precision. Each number takes 2 bytes. The default format for training and serving LLMs.
Docs 01 and 09.

**BM25.** A classic keyword-ranking function that scores documents by how often the query's words
appear in them, adjusted for word rarity and document length. Used alongside vector search in hybrid
retrieval. Doc 14.

**BPE (byte-pair encoding).** The most common way to build a tokenizer's vocabulary: start from
single characters or bytes and repeatedly merge the most frequent adjacent pair into a new token.
Doc 03.

**Causal mask.** A mask that prevents each position in a decoder from attending to later positions,
by setting those attention scores to minus infinity before softmax. It makes training match
left-to-right generation. Doc 05.

**Chain-of-thought.** Prompting or training a model to write out intermediate reasoning steps before
its final answer, which improves accuracy on multi-step problems. Doc 13.

**Chat template.** The exact format, including special tokens, used to mark system, user and
assistant messages when a conversation is turned into one token sequence. Using a different template
from the one the model was trained on degrades it badly (L-04). Docs 03 and 10.

**Checkpoint.** A saved copy of a model's weights (and, during training, optimiser state) at a point
in time, used to resume training or roll back. Doc 09.

**Chinchilla scaling.** The finding that, for a fixed training budget, the best model uses about 20
training tokens per parameter. Doc 09.

**Chunk.** A passage of a document, typically a few hundred tokens, that is embedded and retrieved
as one unit. Mosswood uses 500-token chunks with 50 tokens of overlap. Doc 14.

**Citation (in RAG).** A reference in the model's answer to the retrieved source that supports a
claim, which code can check against the retrieved text. Doc 14.

**Context engineering.** Deciding what goes into the prompt — instructions, examples, retrieved text,
history, tool results — and in what order and size. Doc 13.

**Context window.** The maximum number of tokens, prompt plus output, the model can consider at once.
Moss-7B's is 4,096. Doc 13.

**Contamination.** Test or benchmark examples appearing in a model's training data, which inflates
its scores (T-03). Docs 09 and 16.

**Continuous batching.** A serving technique that adds new requests to the running batch at every
decoding step as others finish, instead of waiting for a whole batch to complete. Doc 12.

**Cosine similarity.** A measure of how similar two vectors' directions are: their dot product
divided by the product of their lengths. Ranges from −1 to 1. The usual similarity measure for
embeddings. Doc 04.

**Cross-entropy loss.** The negative logarithm of the probability the model assigned to the correct
next token, averaged over positions. What pretraining minimises. Doc 02 and doc 09.

**Data parallelism.** Training with a full copy of the model on each GPU, each processing a different
slice of the batch, and averaging gradients. Doc 09.

**Decode (phase).** The part of inference that generates output tokens one at a time. It is limited
by memory bandwidth and sets time per output token. Doc 12.

**Decoder-only model.** A transformer that uses only causal self-attention and is trained to predict
the next token, such as GPT models and Moss-7B. Doc 07.

**Distillation.** Training a smaller "student" model to imitate a larger "teacher" model's outputs.
Doc 18.

**Dot product.** Multiplying two vectors entry by entry and adding the results. A single number that
is large when the vectors point the same way. Doc 04.

**DPO (direct preference optimisation).** A post-training method that learns directly from pairs of
preferred and rejected answers with a simple classification-style loss, without a separate reward
model or reinforcement-learning loop. Doc 10.

**Dropout.** A regularisation method that randomly zeroes some activations during training so the
network cannot rely on any single path. Doc 02.

**Embedding.** A vector that represents a token, or in search a whole passage, so that similar
meanings have similar vectors. Doc 04.

**Embedding model.** A model, usually encoder-style, that turns a passage into a single vector for
search. Mosswood's produces 1,024-number vectors. Doc 14.

**Embedding table.** The matrix with one learned row per vocabulary token; looking up a token's row
is the model's first step. Moss-7B's is 32,000 × 4,096. Docs 04 and 06.

**Encoder.** A transformer stack in which every token can attend to every other token in both
directions; it produces representations rather than generating text. Doc 07.

**Encoder-decoder model.** A transformer with an encoder that reads the input and a decoder that
generates the output while attending to the encoder's output, such as T5. Doc 07.

**Epoch.** One complete pass through the training dataset. Mosswood fine-tunes for 3 epochs. Doc 02.

**Evaluation set (eval set).** A fixed set of inputs with reference answers or grading rules, used
to score every change before release. Mosswood's has 600 questions. Doc 16.

**Few-shot prompting.** Including a few worked examples of the task in the prompt so the model
copies the pattern. Doc 13.

**Feed-forward network (FFN).** The small neural network applied to each token's vector
independently inside every transformer block. It holds about two-thirds of each Moss-7B block's
parameters. Doc 06.

**Fine-tuning.** Further training of an existing model on a smaller, task-specific dataset. Doc 11.

**FlashAttention.** An implementation of exact attention that avoids writing the full score matrix
to slow GPU memory, making attention much faster and less memory-hungry at long contexts. Docs 12
and 18.

**FLOP.** One floating-point operation. Compute budgets are counted in FLOPs; hardware speed in
FLOPs per second (FLOPS). Doc 09.

**Forward pass.** Running inputs through the network to produce outputs, without updating weights.
Doc 02.

**fp16.** A 16-bit floating-point format with a narrow exponent range; prone to overflow in training
(T-02), which is why bf16 is usually preferred. Doc 09.

**Frontier model.** One of the most capable models available, usually offered through a paid API.
Doc 01.

**Function calling.** See *tool calling*.

**GPU.** A processor with thousands of arithmetic units and very fast memory, used for training and
serving neural networks. Mosswood uses NVIDIA H100s. Docs 01 and 12.

**GQA (grouped-query attention).** An attention variant in which groups of query heads share one key
head and one value head, shrinking the KV cache. With 8 key-value heads, Moss-7B's cache would be
four times smaller. Doc 12.

**Gradient.** For each weight, how much the loss would change if that weight were nudged slightly.
Training moves weights against the gradient. Doc 02.

**Gradient accumulation.** Adding up gradients over several small batches before updating weights,
to simulate a larger batch with less memory. Doc 11.

**Gradient checkpointing.** Storing only some activations during the forward pass and recomputing the
rest during the backward pass, trading extra compute for less memory. Doc 11.

**Gradient clipping.** Capping the size of the gradient before each update to prevent unstable
jumps. Doc 09.

**Gradient descent.** Repeatedly adjusting weights a small step in the direction that reduces the
loss. Doc 02.

**Greedy decoding.** Always choosing the single most probable next token. Deterministic in principle,
but prone to repetition (D-02). Doc 08.

**Grounding.** Making the model's answer depend on supplied sources rather than on its memory. Docs
14 and 16.

**Guardrail.** A check outside the model — on input, output or tool calls — that blocks or modifies
unsafe or invalid behaviour. Doc 17.

**Hallucination.** Fluent, confident output that is not supported by fact or by the provided sources.
Doc 16.

**HNSW (hierarchical navigable small world).** A graph-based index for approximate nearest neighbour
search, used by most vector databases. Doc 14.

**Hybrid search.** Combining keyword search (such as BM25) and vector search, then merging their
results. Fixes exact-identifier misses (R-04). Doc 14.

**Hyperparameter.** A setting chosen by people rather than learned, such as learning rate, batch size,
number of epochs or LoRA rank. Doc 11.

**Idempotency key.** A unique identifier sent with a request so that a retried request is recognised
and not executed twice. Essential for tools with side effects (A-03). Doc 15.

**In-context learning.** A model performing a new task from instructions or examples in the prompt,
without any change to its weights. Docs 00 and 13.

**Inference.** Running a trained model to produce outputs. Weights are only read, never changed.
Doc 12.

**Instruction tuning.** Supervised fine-tuning on examples of instructions and good responses, so a
base model learns to follow requests. Doc 10.

**Key (in attention).** The vector each token offers to be matched against other tokens' queries —
"what I contain". Doc 05.

**KV cache (key-value cache).** The stored keys and values of all earlier tokens, kept in GPU memory
so they need not be recomputed for each new token. For Moss-7B, 0.5 MiB per token. Doc 12.

**Latency percentiles.** Measures such as p50 and p95 latency: the time within which 50% or 95% of
requests complete. Doc 12.

**Layer.** One stage of processing in a network. In a transformer, often used to mean one block.
Doc 06.

**LayerNorm (layer normalisation).** Rescaling each vector so its entries have mean 0 and variance 1,
then applying learned scale and shift. Keeps activations stable through deep networks. Doc 06.

**Learning rate.** The size of each gradient-descent step. Too large causes instability (T-01); too
small makes training slow. Docs 02 and 09.

**Learning-rate schedule.** How the learning rate changes during training — typically a short warm-up
followed by gradual decay. Doc 09.

**LLM-as-a-judge.** Using a language model to grade another model's outputs against a rubric. Useful
but biased toward longer answers and its own model family (E-03). Doc 16.

**Logits.** The raw scores the model outputs, one per vocabulary entry, before softmax turns them into
probabilities. Doc 08.

**Long context.** Context windows much larger than a few thousand tokens, and the techniques that
make them work. Doc 18.

**LoRA (low-rank adaptation).** Fine-tuning by freezing the original weights and training two small
matrices whose product is added to selected weight matrices. Rank 16 on Moss-7B's attention matrices
trains 0.25% of the parameters [4]. Doc 11.

**Loss.** A single number measuring how wrong the model's outputs are on some data; training
minimises it. Doc 02.

**MCP (Model Context Protocol).** An open protocol that standardises how applications expose tools,
data and prompts to models, so one tool server can work with many model clients. Doc 15.

**MFU (model FLOPs utilisation).** The fraction of a GPU's peak arithmetic speed that a training or
serving job actually achieves. About 40% is typical for large training runs. Docs 01 and 09.

**Mixed precision.** Doing most arithmetic in a 16-bit format while keeping a 32-bit master copy of
the weights for updates. Doc 09.

**MoE (mixture of experts).** A design in which each block has many feed-forward networks
("experts") and a router sends each token to only a few of them, so a model can have many parameters
while using only some per token. Doc 18.

**MQA (multi-query attention).** An attention variant in which all query heads share a single key
head and value head; the extreme case of GQA. Doc 12.

**Multi-head attention.** Running several attention heads in parallel and combining their outputs.
Doc 06.

**Multimodal model.** A model that takes or produces more than text — images, audio, video. Doc 18.

**Next-token prediction.** The training objective of decoder language models: predict each token
from the tokens before it. Doc 09.

**Normalisation layer.** LayerNorm or RMSNorm; rescales vectors to keep training stable. Doc 06.

**One-hot vector.** A vector of zeros with a single 1 marking which vocabulary entry it represents.
The starting point that embeddings improve on. Doc 04.

**Optimiser.** The algorithm that turns gradients into weight updates, such as SGD or AdamW. Doc 09.

**Overfitting.** Fitting the training data so closely that performance on new data gets worse (F-03).
Doc 02.

**Paged attention.** Storing the KV cache in fixed-size blocks, like virtual-memory pages, to avoid
fragmentation and allow sharing. Introduced with vLLM [7]. Doc 12.

**Parameter (weight).** One learned number in the model. Moss-7B has 6,738,415,616. Doc 02.

**Perplexity.** The exponential of the average cross-entropy loss; roughly, how many tokens the model
is choosing between on average. Lower is better. Doc 09.

**Pipeline parallelism.** Splitting a model's blocks across GPUs and streaming small batches through
them in sequence. Doc 09.

**Positional encoding.** Information about each token's position added to the model, because
attention alone ignores order. Doc 06.

**Post-training.** All training after pretraining: supervised fine-tuning, preference training and
reinforcement learning. Doc 10.

**Precision (metric).** Of the items a classifier flagged, the fraction that were correct. Doc 16 and
doc 21.

**Prefill (phase).** The part of inference that processes the whole prompt in parallel. It is limited
by arithmetic speed and sets time to first token. Doc 12.

**Prefix caching / prompt caching.** Reusing the computed KV cache for a prompt prefix shared across
requests, such as a system prompt, so it is not processed again. Docs 12 and 13.

**Pretraining.** The first and most expensive training stage: next-token prediction over trillions
of tokens. Doc 09.

**Prompt.** Everything sent to the model for one call. Doc 13.

**Prompt injection.** Text that the model treats as instructions when it should be treated as data.
Direct when it comes from the user (X-01), indirect when it comes from retrieved content or tool
results (X-02). Doc 17.

**QLoRA.** LoRA fine-tuning with the frozen base model stored in 4-bit precision. Moss-7B's frozen
weights take 3.37 GB this way. Doc 11.

**Quantisation.** Storing weights, and sometimes activations or the KV cache, in fewer bits — such as
8 or 4 — to save memory and speed up decoding. Can degrade quality unevenly (S-03). Doc 12.

**Query (in attention).** The vector a token uses to search other tokens — "what I am looking for".
Doc 05.

**RAG (retrieval-augmented generation).** Retrieving relevant passages from your own documents and
putting them in the prompt so the model answers from them [5]. Doc 14.

**Rank (of a matrix).** The number of independent directions a matrix can represent. A low-rank
matrix can be written as the product of two thin matrices, which is the idea behind LoRA. Doc 11.

**ReAct.** A prompting pattern that interleaves reasoning ("I need the invoice record") with actions
(tool calls) and observations (tool results). Doc 15.

**Reasoning model.** A model trained, largely with reinforcement learning, to produce extended
intermediate reasoning before answering, and to improve when allowed more reasoning tokens. Docs 10
and 18.

**Recall (metric).** Of the truly positive items, the fraction a classifier flagged. In retrieval,
"recall at k" is the fraction of questions whose correct chunk appears in the top k results. Docs 14
and 16.

**Red-teaming.** Deliberately attacking a system to find unsafe or insecure behaviour before others
do. Doc 17.

**Regularisation.** Any technique that discourages overfitting, such as dropout, weight decay or
early stopping. Doc 02.

**Reranker.** A more precise, slower model that rescores the top candidates from a first retrieval
step. Doc 14.

**Residual connection.** Adding a sub-layer's input to its output, giving information and gradients
a direct path through a deep network. Doc 06.

**Reward hacking.** A model learning to score highly on a reward model in ways that do not reflect
real quality, such as writing longer answers (L-02). Doc 10.

**Reward model.** A model trained on human comparisons to predict which of two answers people prefer;
used to guide reinforcement learning in RLHF. Doc 10.

**RLHF (reinforcement learning from human feedback).** Post-training in which a reward model learned
from human preferences guides reinforcement-learning updates to the model. Doc 10.

**RLVR (reinforcement learning with verifiable rewards).** Reinforcement learning on tasks whose
answers can be checked automatically, such as maths or code tests. Doc 10.

**RMSNorm.** A simpler normalisation than LayerNorm that only rescales by the root mean square,
without subtracting the mean. Used by Moss-7B. Doc 06.

**RoPE (rotary position embedding).** Encoding position by rotating query and key vectors by
position-dependent angles, so attention scores depend on relative distance. Doc 06.

**Router.** In Mosswood's system, the component that sends routine questions to Moss-7B and hard ones
to the frontier model (doc 01). In mixture-of-experts models, the part that picks experts for each
token (doc 18).

**Sampling.** Choosing the next token by a random draw weighted by the model's probabilities,
usually after adjusting them with temperature, top-k or top-p. Doc 08.

**Scaling laws.** Empirical relationships showing that loss falls smoothly and predictably as model
size, data and compute increase. Doc 09.

**Self-attention.** Attention in which queries, keys and values all come from the same sequence.
Doc 05.

**SFT (supervised fine-tuning).** Training on example inputs paired with desired outputs. The first
stage of post-training. Doc 10.

**Softmax.** The function that turns a list of scores into positive probabilities that add up to 1.
Doc 02.

**Special token.** A token with a reserved meaning, such as beginning of text, end of text or a
message-role marker, which is not ordinary text. Doc 03.

**Speculative decoding.** Using a small draft model to propose several tokens that the large model
verifies in one pass, producing the large model's exact output distribution faster. Doc 12.

**State-space model.** A family of sequence models, such as Mamba, that replace attention with a
recurrence whose cost grows linearly with length. Doc 18.

**Stop sequence.** A string that, when generated, ends generation. Doc 08.

**Structured output.** Constraining or instructing the model to produce output in a fixed format,
such as JSON matching a schema. Docs 08 and 13.

**SwiGLU.** A feed-forward variant with three matrices, where one projection, passed through the SiLU
function, gates another elementwise. Used by Moss-7B. Doc 06.

**Sycophancy.** A model agreeing with whatever the user says, even when the user is wrong (L-01).
Doc 10.

**System prompt.** Fixed instructions placed at the start of every conversation to set the
assistant's role and rules. Mosswood's is 900 tokens. Doc 13.

**Temperature.** A number that divides the logits before softmax. Below 1 makes the distribution
sharper and output more predictable; above 1 makes it flatter and output more varied. Doc 08.

**Tensor.** A multi-dimensional array of numbers — a vector is a 1-dimensional tensor, a matrix a
2-dimensional one. The basic data type of deep-learning libraries. Doc 02.

**Tensor parallelism.** Splitting individual matrix multiplications across several GPUs, usually
inside one server. Doc 09.

**Test-time compute.** Spending more computation at inference — longer reasoning, multiple samples,
search — to get better answers. Doc 18.

**Throughput.** Work completed per unit time, such as tokens per second per GPU. Doc 12.

**Token.** A piece of text — a word, part of a word, a digit or a punctuation mark — that the model
treats as one unit, with an integer ID. Doc 03.

**Tokenizer.** The component that converts text to token IDs and back. Doc 03.

**Tool calling.** The model emitting a structured request to run a function, which your code
executes and returns the result of. Doc 15.

**Top-k sampling.** Sampling only from the k most probable next tokens. Doc 08.

**Top-p (nucleus) sampling.** Sampling only from the smallest set of most probable tokens whose
probabilities add up to at least p. Doc 08.

**TPOT (time per output token).** The average time between successive generated tokens; set by the
decode step time. About 22.1 ms per step for Moss-7B at a full batch. Doc 12.

**Training.** Adjusting a model's weights using data and a loss. Doc 09.

**Transformer.** The neural-network architecture built from stacked blocks of attention and
feed-forward layers, introduced in 2017. Doc 06.

**Transformer block.** One attention sub-layer and one feed-forward sub-layer, each with
normalisation and a residual connection. Moss-7B stacks 32. Doc 06.

**TTFT (time to first token).** The time from sending a request to receiving the first output token;
set by queueing and prefill. Doc 12.

**Underfitting.** A model too simple, or trained too little, to capture the pattern: high error on
training and new data alike. Doc 02.

**Validation set.** Held-out data used to make training and design choices, such as when to stop.
Docs 02 and 16.

**Value (in attention).** The vector each token hands over when attended to — "what I give if
chosen". Doc 05.

**Vector.** An ordered list of numbers. Doc 04.

**Vector database.** A database specialised in storing vectors and finding nearest neighbours
quickly, often with filtering. Optional at Mosswood's 144 MB index size. Doc 14.

**Vocabulary.** The fixed list of all tokens a model knows. Moss-7B has 32,000. Doc 03.

**Weight decay.** A regularisation that shrinks weights slightly at every step, discouraging large
values. Doc 09.

**Word2vec.** A 2013 method for learning word embeddings from which words appear near each other.
Doc 04.

**ZeRO.** A family of techniques that split optimiser state, gradients and weights across GPUs in
data-parallel training, removing duplicated memory. Doc 09.

**Zero-shot prompting.** Asking the model to do a task with instructions only, no examples. Doc 13.

---

## Part 2 — Numbers worth remembering

### General rules of thumb

These hold for almost any transformer LLM. Each is followed by where it comes from.

| Number | Rule | Why |
|---|---|---|
| 4 / 2 / 1 / 0.5 bytes | Bytes per parameter in fp32 / bf16 or fp16 / int8 / int4 | Bits ÷ 8 |
| 2 bytes × N | Memory to hold an N-parameter model in bf16 | A 7B model ≈ 13.5–14 GB |
| ≈ 2N | Operations per token for one forward pass | One multiply and one add per parameter (docs 01, 09) |
| ≈ 6N × D | Operations to train on D tokens | 2 forward + 4 backward per parameter per token [2] |
| ≈ 16 bytes × N | Memory for full mixed-precision AdamW training, before activations | 2 weights + 2 gradients + 4 master + 4 + 4 Adam [6] |
| ≈ 20 | Compute-optimal training tokens per parameter | Chinchilla [3] |
| ≈ 1.33 | Tokens per English word (about 0.75 words per token) | Typical BPE tokenizers; measure your own (doc 03) |
| 2 × layers × KV heads × head dim × bytes | KV cache bytes per token | One key and one value per layer per token (doc 12) |
| ≈ 12 × d² | Parameters per block with a 4× feed-forward expansion | 4d² attention + 8d² feed-forward (doc 06) |
| √d_k | Attention score scaling | Dot-product variance grows with dimension [1] |
| 80 GB, 3.35 TB/s, 989 TFLOPS | H100 SXM memory, bandwidth, bf16 dense speed | NVIDIA datasheet (doc 01) |
| ≈ 295 | H100 operations per byte of memory read at balance | 989 ÷ 3.35; decode at batch 1 does about 1, so it is memory-bound |
| Bandwidth ÷ weight bytes | Upper bound on single-stream decode speed | Every weight is read once per token |
| 30–50% | Typical utilisation (MFU) of training runs | Doc 09 |
| ≈ 60% | Planning factor for realistic serving efficiency versus ideal | Doc 01 assumption; measure it |

### Mosswood's numbers

Every figure here is derived in doc 01; the second column shows the one-line derivation.

| Quantity | Derivation | Value |
|---|---|---|
| Model calls per day | 42,000 conversations × 5 turns × 1.6 calls | 336,000 |
| Peak calls per second | 336,000 × 0.8 ÷ 36,000 s × 1.8 | 13.44 |
| Prompt per call | 900 system + 1,600 retrieved + 800 history + 300 tools | 3,600 tokens |
| Total per call | 3,600 input + 250 output | 3,850 tokens |
| Context headroom | 4,096 − 3,850 | 246 tokens |
| Input tokens per day | 336,000 × 3,600 | 1.21 billion |
| Output tokens per day | 336,000 × 250 | 84 million |
| All-frontier API cost | 1,209.6 M × $3 + 84 M × $15 = $4,888.80 per day, × 30 | $146,664 per month |
| Input share of API bill | $3,628.80 ÷ $4,888.80 | 74% |
| Spanish cost premium per word | 1.85 ÷ 1.33 tokens per word | 1.39× |
| Help-centre tokens | 14,000 × 850 words × 1.33 | ≈ 15.9 million |
| Chunks | 15,866,667 ÷ 450-token stride | 35,259 |
| Embedding index | 35,259 × 1,024 × 4 bytes | 144 MB |
| Moss-7B parameters | 131,072,000 + 32 × 202,383,360 + 4,096 + 131,072,000 | 6,738,415,616 |
| Weights in bf16 | × 2 bytes | 13.48 GB |
| KV cache per token | 2 × 32 × 4,096 × 2 bytes | 524,288 bytes (0.5 MiB) |
| KV cache per call | 3,850 × 524,288 | 2.02 GB |
| Free memory for cache | 80 − 13.48 − 4 GB | 62.52 GB |
| Calls per GPU | 62.52 ÷ 2.02 | 30 |
| Single-stream decode | 3.35 TB/s ÷ 13.48 GB | ≈ 249 tokens/s |
| Full-batch step | (13.48 + 30 × 2.02) GB ÷ 3.35 TB/s | 22.1 ms |
| Full-batch throughput | 30 ÷ 0.0221 s; × 0.6 | 1,357 ideal, 814 planned tokens/s |
| Peak decode demand | 13.44 × 250 | 3,360 tokens/s → 4.13 GPUs |
| Peak prefill demand | 13.44 × 3,600 = 48,384 tokens/s × 1.35 × 10¹⁰ ops | 6.52 × 10¹⁴ ops/s → 1.32 GPUs |
| GPUs needed / provisioned | 4.13 + 1.32 | 5.45 / 8 |
| With 8 KV heads (GQA) | 128 KiB per token, 123 calls per GPU | ≈ 4 GPUs |
| Self-hosted cost | 8 × $2.50 × 730 hours | $14,600 per month |
| Routed cost | 20% × $146,664 + $14,600 | $43,933 per month |
| Base-model pretraining | 6 × 6.74 × 10⁹ × 2.0 × 10¹² | 8.09 × 10²² ops ≈ 56,800 H100-hours |
| Chinchilla-optimal tokens | 20 × 6.74 × 10⁹ | 135 billion |
| Fine-tuning tokens | 18,000 × 1,100 × 3 epochs | 59.4 million |
| Fine-tuning compute | 6 × 6.74 × 10⁹ × 5.94 × 10⁷ ÷ 3.96 × 10¹⁴ per s | 1.7 H100-hours |
| Full fine-tuning memory | 6,738,415,616 × 16 bytes | 107.8 GB |
| LoRA rank-16 parameters | 16 × 8,192 × 4 matrices × 32 blocks | 16,777,216 (0.25%) |
| LoRA optimiser memory | 16,777,216 × 16 bytes | 268 MB |
| QLoRA frozen weights | 6,738,415,616 × 0.5 bytes | 3.37 GB |
| Evaluation set | 450 English + 150 Spanish | 600 questions |

---

## Part 3 — Checklists

Each checklist is a list of questions to answer, in order. A "no" or "I don't know" is the finding.

### Checklist 1 — Choosing an approach

Work down this list and stop at the first step that meets your quality bar on the evaluation set.
Each step is more expensive and harder to reverse than the one before.

```mermaid
flowchart TD
    S["A task for an LLM"] --> E["Build an evaluation set first\nat least a few hundred examples"]
    E --> P{"Does prompting alone\nmeet the bar?"}
    P -->|"yes"| SHIP["Ship with prompting"]
    P -->|"no: missing knowledge"| R{"Does retrieval or\ntools supply it?"}
    P -->|"no: wrong behaviour,\nformat or cost"| FT{"Does fine-tuning,\nusually LoRA, fix it?"}
    R -->|"yes"| SHIP2["Ship with RAG or tools"]
    R -->|"no"| FT
    FT -->|"yes"| SHIP3["Ship the fine-tune,\nkeep retrieval for facts"]
    FT -->|"no"| BIG["Try a larger model\nbefore training your own"]
```

1. Have you written down what "good" means and built an evaluation set? (Doc 16.)
2. Have you tried a clear prompt with instructions and a few examples on a capable model? (Doc 13.)
3. Is the gap *knowledge* — facts the model lacks or that change? Use retrieval or tools. (Docs 14,
   15.)
4. Is the gap *behaviour* — format, tone, a narrow skill — or *cost* — a long prompt you want a
   smaller model to absorb? Consider fine-tuning, starting with LoRA. (Doc 11.)
5. Have you tried a larger or newer model before investing in training?
6. Training from scratch: only if you have a reason no available model can meet, and a budget in the
   tens of thousands of GPU-hours or more. (Doc 09.)

### Checklist 2 — Launching an LLM feature

Huyen's book covers each of these concerns at length for foundation-model applications [12].

1. **Budget.** What is the token count of each prompt component and the output, and does the total
   fit the context window with headroom? (Docs 01, 13.)
2. **Cost.** What does one request cost, and the expected monthly volume? Is input or output
   dominant? (Doc 01.)
3. **Facts.** Where does every factual claim come from? Are answers grounded and cited? (Doc 14.)
4. **Evaluation.** Is there an evaluation set, scored per slice (language, question type), with a
   release threshold? (Doc 16.)
5. **Unknowns.** Does the system say "I don't know" when the sources do not answer the question?
   (Doc 16, CS-3.)
6. **Side effects.** Can the model trigger any action that changes data or money? Is each one
   authorised in code, idempotent and, where needed, approved by a human? (Doc 15.)
7. **Security.** Has the security review in Checklist 6 been done? (Doc 17.)
8. **Latency.** Are p95 time to first token and end-to-end latency within target at peak load, in a
   load test? Is output streamed? (Doc 12.)
9. **Limits.** Are there per-user and per-tenant token and request limits? (Doc 17, X-04.)
10. **Observability.** Are prompts, retrieved chunk IDs, tool calls, outputs, token counts, latency
    and user feedback logged with a trace ID, with personal data handled appropriately?
11. **Fallback.** What happens when the model or provider is slow, down or returns invalid output?
12. **Feedback loop.** How do production failures become new evaluation examples?

### Checklist 3 — Changing a model or provider version

1. Is the current model version pinned, so that "no change" really means no change? (Doc 16, E-04.)
2. Has the new model been run on the full evaluation set with identical prompts and retrieval, and
   compared per slice with confidence intervals?
3. Have you compared output length, refusal rate, tool-call rate, JSON validity and citation
   accuracy, not only quality scores?
4. Does the new model use a different tokenizer? If so, re-measure tokens per request, cost and
   context headroom. (Doc 03.)
5. Does it need a different chat template or system-prompt style? (Doc 10, L-04.)
6. If an LLM judge grades the comparison, is it from a different model family than both candidates,
   and has it been checked against human ratings? (Doc 16, E-03.)
7. Has it run in shadow mode on real traffic before serving users?
8. Is the rollout gradual, with automatic fallback to the old version?
9. For a self-hosted model: has quantisation or a new serving engine been evaluated separately from
   the model change, so you know which caused any difference? (Doc 12, S-03.)

### Checklist 4 — Debugging a bad answer

Work through the three places a problem can come from, in order of how cheap they are to fix
(doc 00).

```mermaid
flowchart TD
    B["A bad answer, with its trace"] --> C1{"Was the needed fact\nin the prompt?"}
    C1 -->|"no"| R1{"Did retrieval or the\ntool return it?"}
    R1 -->|"no"| FIXR["Retrieval or tool problem\nR-01, R-03, R-04, A-02"]
    R1 -->|"yes, but dropped"| FIXC["Context assembly problem\ntruncation P-01"]
    C1 -->|"yes"| C2{"Was it clearly placed\nand not contradicted?"}
    C2 -->|"no"| FIXP["Prompt problem\nP-02, P-04"]
    C2 -->|"yes"| C3{"Does it reproduce\nat temperature 0?"}
    C3 -->|"no, only sometimes"| FIXD["Decoding problem\nD-01, D-02"]
    C3 -->|"yes, consistently"| C4{"Does a stronger model\nanswer correctly with\nthe same prompt?"}
    C4 -->|"yes"| FIXM["Model capability problem\nroute, fine-tune or upgrade"]
    C4 -->|"no"| FIXT["Task or data problem\nrethink the design"]
```

1. Find the full trace: the exact prompt sent, retrieved chunk IDs, tool calls and results, model
   version and sampling settings.
2. **Context first.** Was the fact needed for a correct answer actually in the prompt? If not, did
   retrieval or the tool fail (R-01, R-03, R-04), or did context assembly drop it (P-01)?
3. Was the fact clearly placed, not buried mid-prompt (P-02) and not contradicted by another chunk or
   instruction?
4. Was there injected text in retrieved content or tool output (X-02)?
5. **Decoding next.** Does the problem reproduce at low temperature? Was the answer cut off by a
   length limit (D-03) or a stop sequence? Did a parser reject almost-valid output (P-03)?
6. **Training last.** Does a more capable model answer correctly with the identical prompt? If so,
   it is a capability gap: route that question type, fine-tune or upgrade. If even a strong model
   fails, the task or data needs rethinking.
7. Add the case to the evaluation set before fixing it, so the fix is measured and protected from
   regression (P-04).

### Checklist 5 — Capacity planning for a self-hosted model

1. **Weights.** Parameters × bytes per parameter. Does it fit on one GPU with room for cache? If not,
   how many GPUs per copy with tensor parallelism? (Doc 01: 13.48 GB.)
2. **KV cache per token.** 2 × layers × KV heads × head dimension × bytes. (Doc 01: 524,288 bytes.)
3. **KV cache per request.** Per-token cache × (prompt + output tokens), using a high percentile of
   length, not only the average. (Doc 01: 2.02 GB average.)
4. **Concurrency per GPU.** (GPU memory − weights − working memory) ÷ cache per request. (Doc 01:
   30.)
5. **Decode throughput.** Batch ÷ step time, where step time ≈ (weights + batch × cache) ÷
   bandwidth; multiply by a measured efficiency factor. (Doc 01: 1,357 ideal, 814 planned.)
6. **Prefill load.** Prompt tokens per second × 2N operations ÷ (peak FLOPS × utilisation). (Doc 01:
   1.32 GPUs.)
7. **Demand at peak.** Peak requests per second × output tokens, and × input tokens. (Doc 01: 3,360
   and 48,384 tokens per second.)
8. **Fleet.** Decode GPUs + prefill GPUs, plus headroom for spikes, failures and uneven lengths.
   (Doc 01: 5.45 needed, 8 provisioned.)
9. **Levers.** Grouped-query attention, KV-cache or weight quantisation, prefix caching, speculative
   decoding — each re-evaluated for quality. (Doc 12.)
10. **Verify.** Load-test with a realistic length distribution and measure p95 TTFT and TPOT at the
    planned batch size. (Doc 12, S-01.)

### Checklist 6 — Security review for an LLM feature

Organised around the OWASP list for LLM applications [8] and doc 17's scenarios.

1. **Injection.** Which inputs can contain instructions — user messages, retrieved documents, tool
   results, uploaded files, web pages? Is every one treated as untrusted data? (X-01, X-02.)
2. **Privilege.** What is the most damaging thing the model's tools can do? Can that be reduced —
   read-only tools, narrower scopes? (Doc 15.)
3. **Authorisation.** Is every tool call and every retrieval checked in code against the real
   user's identity and tenant, never against anything the model says? (X-03, R-05.)
4. **Human approval.** Do actions involving money, deletion or external messages require a human or
   an explicit user confirmation?
5. **Output handling.** Is model output treated as untrusted before it is rendered as HTML, run as
   code, used in a query or passed to another system?
6. **Secrets and data.** Is there anything in the system prompt or context you would not want shown
   to the user? Assume the system prompt can be extracted. (X-01.)
7. **Consumption.** Are there per-user and per-tenant limits on requests, tokens and tool calls, and
   alerts on spend? (X-04.)
8. **Data handling.** Which personal data reaches the model provider, and is that allowed by your
   contracts and policies? How long are prompts and outputs retained?
9. **Testing.** Has the feature been red-teamed with injection attempts, including indirect ones
   planted in test documents? Are those attempts in the evaluation set? (Doc 17.)
10. **Monitoring and response.** Would you detect a successful attack, and can you disable a tool or
    the whole feature quickly?

---

## What to take away

1. **Use the glossary to decode, and the doc pointers to understand.** Every term has a plain
   definition here and a full explanation elsewhere.
2. **A small set of rules sizes almost anything**: 2 bytes per bf16 parameter, about 2N operations
   per inference token and 6N per training token, about 16 bytes per parameter for full training,
   about 20 tokens per parameter for compute-optimal training, and the KV-cache formula.
3. **Decode speed is bounded by bandwidth divided by bytes read.** That one ratio explains batching,
   quantisation, grouped-query attention and speculative decoding.
4. **Choose approaches in order of cost**: prompt, then retrieval or tools, then fine-tuning, then a
   bigger model — with an evaluation set built first.
5. **Debug context before decoding, and decoding before training.** Most bad answers come from what
   the model was given, which is the cheapest thing to fix.
6. **Security is enforced in code, outside the model.** The model's requests are untrusted input.

Next: [23-transition-roadmap-from-senior-swe-to-ai-ml.md](23-transition-roadmap-from-senior-swe-to-ai-ml.md),
the plan for moving from senior software engineering into AI/ML work.

---

## Sources and further reading

**Good first reads for a beginner:** [9] for the language-model chapters of a standard textbook,
written for newcomers, and [11] for a modern, well-illustrated introduction to deep learning.

1. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762
2. Kaplan, J., et al. (2020). "Scaling Laws for Neural Language Models." arXiv:2001.08361.
   https://arxiv.org/abs/2001.08361
3. Hoffmann, J., et al. (2022). "Training Compute-Optimal Large Language Models."
   arXiv:2203.15556. https://arxiv.org/abs/2203.15556
4. Hu, E. J., et al. (2021). "LoRA: Low-Rank Adaptation of Large Language Models."
   arXiv:2106.09685. https://arxiv.org/abs/2106.09685
5. Lewis, P., et al. (2020). "Retrieval-Augmented Generation for Knowledge-Intensive NLP Tasks."
   arXiv:2005.11401. https://arxiv.org/abs/2005.11401
6. Rajbhandari, S., et al. (2019). "ZeRO: Memory Optimizations Toward Training Trillion Parameter
   Models." arXiv:1910.02054. https://arxiv.org/abs/1910.02054
7. Kwon, W., et al. (2023). "Efficient Memory Management for Large Language Model Serving with
   PagedAttention." arXiv:2309.06180. https://arxiv.org/abs/2309.06180
8. OWASP. "OWASP Top 10 for Large Language Model Applications." https://genai.owasp.org/llm-top-10/
9. Jurafsky, D., & Martin, J. H. *Speech and Language Processing* (3rd edition draft).
   https://web.stanford.edu/~jurafsky/slp3/
10. Goodfellow, I., Bengio, Y., & Courville, A. (2016). *Deep Learning*. MIT Press.
    https://www.deeplearningbook.org
11. Prince, S. J. D. (2023). *Understanding Deep Learning*. MIT Press.
    https://udlbook.github.io/udlbook/
12. Huyen, C. (2025). *AI Engineering: Building Applications with Foundation Models*. O'Reilly
    Media.
