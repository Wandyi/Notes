# Generating Text: Decoding and Sampling

The model never writes text. At each step it hands back one score for every token in its
vocabulary, and a few lines of ordinary code outside the model decide which token to emit. This doc
is about those few lines. It shows how scores become probabilities, how the generation loop works,
what the settings you see in every LLM API — temperature, top-k, top-p, max tokens, stop sequences,
penalties — actually do to the numbers, how you can force the output into a fixed shape such as
JSON, and why the same request can return different text even when you asked for none of that
variation.

This is the doc that turns "the model said something odd" into a question you can answer. A
surprising share of production problems are not about what the model learned but about how its
probabilities were turned into text. Every number below is computed in small steps, and you can
redo all of it with a calculator.

---

## From the last vector to a score for every token

Doc 00 described the seven steps of one pass through the model. The last two are the subject of
this doc. After the 32nd block, the model has a vector of 4,096 numbers at every position. Only the
vector at the **last** position matters for choosing the next token. It is multiplied by the
**output matrix** — 4,096 rows by 32,000 columns in Moss-7B (doc 01 counted its 131,072,000
parameters) — and the result is a list of 32,000 numbers, one per vocabulary entry.

Those numbers are called **logits**. A logit is a raw, unbounded score: it can be any real number,
positive or negative, and the scores do not add up to anything in particular. A higher logit means
"the model favours this token more". On its own, a logit is not a probability.

To keep the arithmetic readable, this doc pretends that only five tokens are in the running. In
reality all 32,000 get a logit, but most are so low that they barely matter. Suppose Mosswood's
assistant has written

```
Your invoice is
```

and the model produces these logits for the five strongest candidates (a toy example that belongs
to this doc):

| Candidate token | Logit |
|---|---|
| ` overdue` | 3.2 |
| ` due` | 2.9 |
| ` paid` | 2.4 |
| ` attached` | 1.9 |
| ` ready` | 1.5 |

(Doc 00 showed illustrative probabilities for this same phrase with the other 31,995 tokens
included. The numbers here differ because only five candidates are kept.)

---

## Softmax turns scores into probabilities

You need probabilities: positive numbers that add up to exactly 1, so you can say "pick ` overdue`
37.8% of the time". The function that does this is **softmax**, introduced in doc 02. It has two
steps.

**Step 1: make every score positive** by raising the number *e* (about 2.718) to the power of each
logit. Exponentiation keeps the order (a higher logit still gives a bigger number) and turns
negative scores into small positive numbers.

```
e^3.2 = 24.533   (overdue)
e^2.9 = 18.174   (due)
e^2.4 = 11.023   (paid)
e^1.9 =  6.686   (attached)
e^1.5 =  4.482   (ready)
          ------
  sum = 64.897
```

**Step 2: divide each by the sum**, so they add up to 1:

```
overdue   24.533 ÷ 64.897 = 0.378
due       18.174 ÷ 64.897 = 0.280
paid      11.023 ÷ 64.897 = 0.170
attached   6.686 ÷ 64.897 = 0.103
ready      4.482 ÷ 64.897 = 0.069
                            -----
                            1.000
```

Notice what exponentiation did. The logits 3.2 and 2.9 differ by only 0.3, but ` overdue` ends up
35% more likely than ` due` (0.378 ÷ 0.280 = 1.35, which is e^0.3). **A fixed difference in logits
always means a fixed ratio of probabilities**, no matter how large the logits are. That fact is
what makes temperature, below, work.

Real implementations subtract the largest logit from every logit before exponentiating (so the
largest becomes e^0 = 1). This changes nothing in the result, because the ratios are the same, but
it stops e^x from overflowing when logits are large. You will see this trick in every serious
implementation, including doc 19's.

---

## Generation is a loop around one function

Now you have one probability per token. Generating a full answer means repeating the whole pass
once per token, appending each choice to the input. In Python-like pseudocode:

```python
def generate(model, prompt_tokens, max_tokens, stop_sequences):
    tokens = list(prompt_tokens)
    output = []
    for step in range(max_tokens):
        logits = model.forward(tokens)[-1]       # 32,000 scores for the last position
        probs = softmax(adjust(logits, output))  # adjust = temperature, top-k, top-p, penalties
        next_token = sample(probs)               # weighted random draw
        if next_token == END_OF_SEQUENCE:
            return output, "stop"
        tokens.append(next_token)
        output.append(next_token)
        if ends_with_any(output, stop_sequences):
            return output, "stop"
    return output, "length"                      # ran out of budget mid-answer
```

Four details in this loop come back throughout the doc:

1. **`adjust`** is where all the API settings live. Each one is a small transformation of the
   32,000 logits before the draw.
2. **`sample`** is a weighted random draw: a random number between 0 and 1 picks a token by walking
   the cumulative probabilities. With the probabilities above, a random number below 0.378 picks
   ` overdue`, one between 0.378 and 0.658 picks ` due`, and so on.
3. **The loop stops for one of three reasons**: the model emitted its special end-of-sequence
   token, the output ended with a stop sequence you supplied, or `max_tokens` ran out. The second
   value returned — `"stop"` or `"length"` — is what APIs report as the **finish reason**. You
   should always log it (scenario D-03).
4. **Each step is a full trip through the model.** Mosswood's average answer of 250 tokens means
   250 passes. Doc 12 explains why each pass is expensive and how the key-value cache avoids
   recomputing the prompt every time.

```mermaid
flowchart TD
    P["Prompt tokens"] --> F["Forward pass\nthrough 32 blocks"]
    F --> L["32,000 logits\nfor the last position"]
    L --> A["Adjust: penalties,\ntemperature, top-k, top-p,\ngrammar mask"]
    A --> S["Softmax, then\nweighted random draw"]
    S --> C{"End token, stop\nsequence, or\nmax_tokens reached?"}
    C -->|"no"| AP["Append token"]
    AP --> F
    C -->|"yes"| R["Return text and\nfinish reason"]
```

---

## Greedy decoding: always pick the top token, and why that disappoints

The most obvious rule is to skip the random draw and always take the highest-probability token.
This is **greedy decoding** (textbooks treat it alongside the sampling methods below [10]). With the probabilities above, greedy always writes ` overdue`.

Greedy decoding is attractive to engineers because it is deterministic (in principle — see D-04)
and seems to give the model's "best" answer. It has two problems.

**Problem 1: the best next token does not lead to the best whole answer.** Suppose the assistant is
starting a reply and the two strongest first tokens are `Your` (probability 0.5) and `Invoice`
(probability 0.4). Greedy takes `Your`. But look one step further:

| First token | Its probability | Best second token | Its probability | Probability of the pair |
|---|---|---|---|---|
| `Your` | 0.5 | ` invoice` | 0.3 | 0.5 × 0.3 = 0.15 |
| `Invoice` | 0.4 | ` 1042` | 0.9 | 0.4 × 0.9 = 0.36 |

The path through `Invoice` is more than twice as likely overall, but greedy never sees it because
it committed after one step. The probability of a sequence is the *product* of its step
probabilities, and maximising each factor separately does not maximise the product.

**Problem 2: greedy text gets stuck in loops.** Holtzman and colleagues showed that when a model
always takes its top choice, it tends to fall into repetition: once a phrase has been written, the
model sees it in the context and becomes more confident that it should come again, so the
probability of repeating grows with every repeat [1]. The result is text like "To change your late
fee, go to Settings. To change your late fee, go to Settings. To change…". Scenario D-02 is this
failure.

Greedy is still the right choice in some places — classifying a request, extracting one field,
choosing a route — where the answer is a single short token sequence and variety is worthless.
For anything a person reads, you usually want a controlled amount of randomness. The next three
settings control it.

---

## Temperature reshapes the distribution before the draw

**Temperature** is a single number *T* that divides every logit before softmax:

```
probability of token i = e^(logit_i / T) ÷ sum over all tokens of e^(logit_j / T)
```

The name comes from physics, where the same formula describes how particles spread across energy
levels at different temperatures; machine-learning papers adopted both the formula and the name
[5]. You do not need the physics. You need to see what it does.

Dividing by *T* scales every *difference* between logits. Recall that a fixed difference in logits
means a fixed ratio of probabilities. With *T* = 0.5, the 0.3 gap between ` overdue` and ` due`
becomes a 0.6 gap, so their probability ratio grows from e^0.3 = 1.35 to e^0.6 = 1.82. With
*T* = 1.5, the gap shrinks to 0.2 and the ratio to e^0.2 = 1.22.

Here are the five candidates at three temperatures, computed with the formula above:

| Token | Logit | *T* = 0.5 | *T* = 1.0 | *T* = 1.5 |
|---|---|---|---|---|
| ` overdue` | 3.2 | 0.538 | 0.378 | 0.318 |
| ` due` | 2.9 | 0.295 | 0.280 | 0.260 |
| ` paid` | 2.4 | 0.109 | 0.170 | 0.186 |
| ` attached` | 1.9 | 0.040 | 0.103 | 0.134 |
| ` ready` | 1.5 | 0.018 | 0.069 | 0.102 |

Working the *T* = 0.5 column for ` overdue`: the scaled logits are 6.4, 5.8, 4.8, 3.8 and 3.0;
e^6.4 = 601.8 and the sum of all five exponentials is 1,118.5, so ` overdue` gets
601.8 ÷ 1,118.5 = 0.538.

Read the table across:

- **Low temperature (below 1) sharpens** the distribution. The favourite gets more of the
  probability; unlikely tokens almost vanish. At *T* = 0.1 (not shown), ` overdue` gets 0.952.
- **Temperature 1 leaves the model's distribution unchanged.** This is the distribution the model
  was trained to produce (doc 09).
- **High temperature (above 1) flattens** it. Unlikely tokens get chosen more often. Above about
  1.5, the long tail of the 32,000-token vocabulary starts to get picked, and text drifts into
  nonsense.
- **Temperature 0** would mean dividing by zero. APIs treat it as "use greedy decoding".

Temperature does not change the *order* of the candidates — ` overdue` is always first — only how
often the lower ones win the draw.

**When not to raise temperature:** when the answer contains facts. A low-probability token in a
late-fee explanation is not "creative"; it is more likely to be a wrong number. Mosswood's customer
answers use low temperature for exactly this reason (the settings table at the end of this doc).

---

## Top-k: cut off everything but the k best

Temperature never removes a token; it only makes it rarer. Across a 32,000-token vocabulary, even
tiny probabilities add up: if 31,000 junk tokens each have probability 0.000005, together they have
0.155 — a one-in-six chance that each step picks something absurd. Over a 250-token answer, some
junk is almost guaranteed.

**Top-k sampling** fixes this bluntly: keep only the *k* tokens with the highest probability, set
every other token's probability to zero, and **renormalise** — divide the survivors by their total
so they add up to 1 again. Fan, Lewis and Dauphin popularised it for story generation [2].

With *k* = 3 at temperature 1:

```
kept:  overdue 0.378, due 0.280, paid 0.170
total: 0.378 + 0.280 + 0.170 = 0.828

overdue  0.378 ÷ 0.828 = 0.457
due      0.280 ÷ 0.828 = 0.338
paid     0.170 ÷ 0.828 = 0.205
```

` attached` and ` ready` can no longer be chosen.

The weakness of top-k is that *k* is fixed, but the shape of the distribution is not. After "Your
invoice number is", the model may be 99% sure of one token; *k* = 40 still lets 39 bad candidates
share the remaining 1%. After "Thanks, and", dozens of continuations are equally reasonable; *k* = 3
throws most of them away. A fixed count is too loose in one place and too tight in the other.

---

## Top-p: keep just enough tokens to cover most of the probability

**Top-p sampling**, also called **nucleus sampling**, adapts to the shape [1]. Sort the tokens by
probability, add them up from the top, and keep the smallest set whose total reaches *p*. Then
renormalise.

The running totals for our five candidates at temperature 1:

```
overdue   0.378   running total 0.378
due       0.280   running total 0.658
paid      0.170   running total 0.828
attached  0.103   running total 0.931
ready     0.069   running total 1.000
```

With *p* = 0.8, the total first reaches 0.8 at ` paid` (0.828), so three tokens are kept — the same
result as *k* = 3 here: 0.457, 0.338, 0.205.

With *p* = 0.9, the total first reaches 0.9 at ` attached` (0.931), so four are kept:

```
total 0.931
overdue  0.378 ÷ 0.931 = 0.406
due      0.280 ÷ 0.931 = 0.301
paid     0.170 ÷ 0.931 = 0.182
attached 0.103 ÷ 0.931 = 0.111
```

Now return to the two situations top-k handled badly. When the model is 99% sure, the first token
alone exceeds *p* = 0.9, so the nucleus is one token — no junk can slip in. When the model is
spread across many reasonable options, the nucleus grows to include them all. That adaptivity is
why top-p is the default in most APIs, often combined with temperature.

### The order in which settings are applied

Most serving software applies the adjustments in a fixed order: penalties (below) first, then
temperature, then top-k, then top-p, then the random draw [7]. The order matters: temperature
changes the probabilities, so it changes which tokens make it into the top-p nucleus. If you set
*T* = 1.5, the flatter distribution means more tokens are needed to reach *p* = 0.9, so the nucleus
grows.

A practical rule: **change temperature or top-p, not both at once**, until you have measured the
effect of one on your evaluation set (doc 16).

---

## Stopping: the end token, stop sequences and max_tokens

A model learns during training (docs 09 and 10) to emit a special **end-of-sequence token** when an
answer is complete. That is the normal way generation ends.

You can also supply **stop sequences**: strings that end generation as soon as they appear in the
output. Mosswood's handoff summariser, which writes a short note for a human agent, stops at the
string `\n\n---`, because the prompt shows the model an example note ending that way.

And there is always **`max_tokens`**: a hard cap on output length. Mosswood sets **`max_tokens` to
400** for customer answers (introduced here) — comfortably above the 250-token average, low enough
that a runaway answer cannot cost much.

Remember that the context window bounds input and output together. Moss-7B's window is 4,096
tokens. With the average 3,600-token prompt from doc 01, at most 4,096 − 3,600 = 496 tokens remain
for the answer, so the 400-token cap fits. But a long conversation with a 3,900-token prompt leaves
only 4,096 − 3,900 = 196 tokens, and many serving systems silently lower the cap to fit. An answer
that needs 250 tokens is then cut off mid-sentence. Scenario D-03 covers this, and doc 13's P-01
covers what happens when the prompt itself does not fit.

---

## Repetition and frequency penalties

Top-p reduces junk but does not stop loops, because a repeated phrase is not junk — the model
genuinely thinks it is likely. **Penalties** directly lower the logits of tokens that have already
appeared.

**The repetition penalty** (from the CTRL paper [3]) divides the logit of every token already in the
text by a factor, typically 1.1 to 1.3. (If the logit is negative, it multiplies instead, so the
token always becomes less likely.) Suppose ` overdue` already appeared earlier in the answer and the
penalty is 1.3:

```
new logit for overdue: 3.2 ÷ 1.3 = 2.46
```

Recomputing softmax with 2.46 in place of 3.2 gives:

| Token | Before | After the penalty |
|---|---|---|
| ` overdue` | 0.378 | 0.225 |
| ` due` | 0.280 | 0.349 |
| ` paid` | 0.170 | 0.212 |
| ` attached` | 0.103 | 0.128 |
| ` ready` | 0.069 | 0.086 |

` overdue` falls from first place to second.

**Frequency and presence penalties**, offered by several hosted APIs, *subtract* instead of divide.
A **frequency penalty** subtracts a fixed amount for every previous occurrence; a **presence
penalty** subtracts a fixed amount once if the token has appeared at all. With a frequency penalty of
0.5 and ` overdue` already used twice:

```
new logit: 3.2 − (2 × 0.5) = 2.2  →  probability falls from 0.378 to 0.183
```

Penalties are blunt. They know nothing about meaning; they see only token IDs. In Mosswood's
domain, repetition is often *correct*: an answer about invoice 1042 should say "1042" every time it
refers to it, and a penalty that makes the model write "1024" the second time is far worse than a
repeated phrase. Doc 03's scenario K-03 shows why numbers are especially fragile. **Use penalties
lightly, if at all, for factual answers**, and fix persistent looping at its source (doc 11's
fine-tuning data, or a better model).

---

## Beam search, and why chat systems rarely use it

Greedy decoding looks one step ahead. **Beam search** keeps several candidates alive. With a beam
width of *B*, it keeps the *B* most probable partial answers at each step, extends each by every
possible next token, scores each extension by the product of its probabilities (in practice, the
sum of their logarithms), and keeps the best *B* again. In the `Your` / `Invoice` example, a beam of
width 2 keeps both first tokens and finds the 0.36 path that greedy missed.

Beam search works well when there is essentially one right output and the task is to find it, such
as translation; the original transformer paper used a beam of width 4 [9]. For open-ended text,
Holtzman and colleagues found that maximising probability produces text that is bland, generic and
repetitive — human writing is not the most probable sequence, and models rank dull, safe phrases
highest [1]. Beam search also multiplies the work per step by *B*. That is why chat systems sample
instead, and why you will rarely see a beam setting in an LLM API.

---

## Forcing a shape: structured output and constrained decoding

Mosswood's router (doc 01) asks a model to classify each request and reply in JSON:

```json
{"route": "moss7b", "reason": "routine question about late fees"}
```

**The naive approach** is to ask for JSON in the prompt and parse whatever comes back. It works most
of the time. On some fraction of requests, the model adds a friendly sentence before the JSON,
forgets a closing brace, or writes `"route": "moss-7b"` with a hyphen. Doc 13's scenario P-03 is
the resulting parser failure.

**Constrained decoding** fixes the shape at the sampling step, where it belongs. Before each draw, a
small program checks which tokens would keep the output valid according to a schema or grammar, and
sets the logit of every other token to minus infinity. Since e^(−∞) = 0, those tokens get
probability exactly zero, and softmax renormalises over the valid ones.

Walk through it. Suppose the output so far is

```
{"route": "
```

The schema says `route` must be either `moss7b` or `frontier`. Every token that does not begin one
of those strings is masked out. If the model's preferred token was `moss` (the start of `moss7b`)
it is kept; if it wanted `Moss` with a capital M, that token is removed and the probability flows
to the valid alternatives. After `moss7b`, the only valid next token is the closing quote.

Willard and Louf showed this can be done efficiently by compiling a regular expression or JSON
schema into a finite-state machine — a table that, for each position in the grammar, lists the
allowed next tokens — so the check costs almost nothing per step [4]. Many serving systems and
hosted APIs now offer a "structured output" or "JSON schema" mode built on this idea. Tool calling
(doc 15) uses the same mechanism to guarantee that function arguments parse.

Two cautions:

- **A constraint guarantees shape, not truth.** The router can still produce a perfectly valid JSON
  object with the wrong route. Constrained decoding removes parser failures, not wrong answers.
- **Constraints can push the model off its natural path.** If the model "wanted" to start with an
  explanation and the grammar forbids it, the forced first tokens are ones the model rated low, and
  quality can drop. Leaving room in the schema — a `reason` field *before* the decision, for example
  — lets the model write its reasoning inside the allowed shape.

---

## Why outputs vary, even when you asked them not to

There are two distinct sources of variation, and confusing them causes wasted debugging.

**Source 1: sampling.** With temperature above 0, the random draw is the point. The same prompt at
*T* = 1.0 gives ` overdue` 37.8% of the time and something else 62.2% of the time — at *every*
step. Over 250 steps, two runs almost never produce identical text. Some APIs accept a **seed** to
make the random draws repeatable, but that only helps if everything else is identical too (source
2).

**Source 2: the arithmetic itself.** Even at temperature 0, outputs can differ between runs. The
cause is that floating-point addition is not associative: the order in which you add numbers changes
the result [8]. In 32-bit floating point:

```
(100,000,000 + 1) − 100,000,000 = 0
(100,000,000 − 100,000,000) + 1 = 1
```

In the first order, the 1 is lost because 32-bit floats near 100 million can only represent
multiples of 8. A GPU computing a matrix product adds thousands of numbers, and how it splits and
orders those additions can depend on how many requests are in the batch alongside yours. He and
colleagues at Thinking Machines Lab showed that this lack of **batch invariance** — your request's
arithmetic changing because the server's load changed — is the main reason identical requests give
different logits on a busy server [6]. The differences are tiny, in the last digits of the logits.
But whenever two candidate tokens have nearly equal logits, a tiny difference flips which one is on
top. Once one token differs, every later step sees a different context, and the answers diverge
completely.

Mixture-of-experts models (doc 18) add a further source: the choice of which expert processes a
token can depend on the other tokens in the batch, so a busy server can route your token
differently.

The practical consequence: **do not build anything that depends on exact string equality of model
output**, not even at temperature 0. Scenario D-04 explains how to test and cache instead.

---

## Recommended settings for Mosswood's tasks

These are starting points, to be confirmed on the evaluation set (doc 16), not universal truths.

| Task | Temperature | Top-p | max_tokens | Other | Why |
|---|---|---|---|---|---|
| Router classification | 0 | — | 30 | JSON schema constraint | One right answer; shape must parse |
| Tool-call arguments | 0 | — | 100 | Schema constraint (doc 15) | An invented invoice ID is worse than no answer |
| Customer answers | 0.3 | 0.9 | 400 | No penalties | Natural wording, but facts must not drift; "1042" must repeat |
| Handoff summary for agents | 0.2 | 0.9 | 200 | Stop at `\n\n---` | Short, factual, consistent |
| Generating paraphrases for the evaluation set | 1.0 | 0.95 | 100 | — | Variety is the goal |

Notice the pattern: **the more an output is checked against facts or parsed by code, the lower the
temperature and the tighter the constraint.** Variety is only worth buying when variety is the
point.

---

## Failure scenarios

### D-01 · The same question gives a different answer each time

**What you see.** A support lead forwards two transcripts. Two customers asked almost the same
question — "why is there a late fee on my invoice?" — and got answers that differ not just in
wording but in content: one mentions the 14-day grace period, the other does not.

**Mechanism.** Customer answers are sampled at temperature 0.3 with top-p 0.9. At every step there
is some chance of choosing a token other than the favourite. Early choices steer everything after
them: if the second sentence starts with "Your account" instead of "Late fees", the model follows a
different path through what it knows and may never reach the grace-period detail. Small sampling
differences become content differences when the answer is not pinned down by the prompt.

**Confirm it.** Take one logged prompt and resend it 20 times with the production settings. Count
the distinct answers and, more importantly, mark which facts appear in each. If the facts vary, the
answer depends on luck; if only the wording varies, the system is behaving as designed.

**Recover.** For the affected question type, lower the temperature (0.3 → 0.1) and confirm on the
evaluation set that answers become consistent without becoming stilted.

**Prevent.** The real fix is to make the facts *not depend on sampling*: put the grace-period rule
into the prompt via retrieval or the `get_account_settings` tool (docs 14 and 15), so that every
likely path includes it. In evaluation, sample each question several times and score all samples
(doc 16) — a question that passes once and fails twice out of three is a failing question.

### D-02 · The output repeats itself in a loop

**What you see.** An answer ends with the same sentence written four times, and the finish reason is
`"length"`: "To change your late-fee settings, go to Settings → Invoices. To change your late-fee
settings, go to Settings → Invoices. …"

**Mechanism.** Once a phrase is in the context, the model's probability of repeating it rises, and
each repetition raises it further — a self-reinforcing loop [1]. Low temperature makes it worse,
because the slightly-favoured repeat wins every draw. Small models and models fine-tuned on
repetitive data (doc 11) are especially prone.

**Confirm it.** Scan logs for answers with a repeated n-gram — the same run of, say, 8 tokens
appearing three or more times. Check whether those answers have finish reason `"length"`. Replay
one prompt at temperature 0 and watch the per-step probability of the repeated phrase climb.

**Recover.** Add a light repetition or frequency penalty for this answer type only, or raise the
temperature slightly. Truncate looping answers at the first repeat before showing them, and fall
back to the frontier model for that request.

**Prevent.** Track the repeated-n-gram rate as a metric per model version (doc 16). If it rises
after a fine-tune, inspect the training data for repeated boilerplate — the model learned the loop
from examples. Prefer fixing the data or model to relying on penalties, which harm legitimate
repetition of IDs and amounts.

### D-03 · The answer stops in the middle of a sentence

**What you see.** A customer sees "Your late fee was calculated as 1.5% of the outstanding balance
of" and nothing more.

**Mechanism.** Generation hit its token budget. Either the answer genuinely needed more than
`max_tokens` (400), or — more often at Mosswood — a long conversation pushed the prompt to 3,900
tokens and the serving layer reduced the output budget to fit the 4,096-token window, leaving 196
tokens. The loop returned with finish reason `"length"`, and the application displayed the partial
text as if it were complete.

**Confirm it.** Check the finish reason on the logged response. Then check the prompt length: if
prompt plus `max_tokens` exceeded 4,096, the window, not `max_tokens`, cut the answer.

**Recover.** Treat `"length"` as an error, not a success. Either retry with a trimmed prompt
(summarise older history; doc 13), or continue generation by sending the partial answer back and
asking the model to finish it.

**Prevent.** Reserve the output budget when assembling the prompt: Mosswood's prompt builder now
caps input at 4,096 − 400 = 3,696 tokens and trims history to fit. Alert when the rate of
`"length"` finishes rises above a small baseline. Asking for concise answers in the system prompt
(doc 13) also lowers the average length.

### D-04 · Temperature zero is still not deterministic

**What you see.** An engineer writes a regression test: send a fixed prompt at temperature 0 and
compare the output to a saved string. The test passes locally and fails intermittently in the
nightly run against the shared serving cluster.

**Mechanism.** Temperature 0 removes sampling, but not arithmetic differences. On a busy server,
your request is batched with others, and the GPU's addition order — and therefore the last digits of
the logits — depends on the batch [6][8]. When two tokens are nearly tied, the tie flips, and the
rest of the answer diverges. A mixture-of-experts model can also route tokens differently under
different load.

**Confirm it.** Send the identical request 50 times, once on an idle server (batch size 1) and once
under load. Count distinct outputs in each case. If the idle runs agree and the loaded runs do not,
batch-dependent arithmetic is the cause. Logging the top two token probabilities at the point of
divergence usually shows a near-tie.

**Recover.** Change the test to check *properties* rather than exact strings: the answer mentions
invoice 1042, states $12.60, contains no fee not in the account settings. Or score it with the
evaluation graders from doc 16.

**Prevent.** Never design a feature that requires byte-identical model output. If you need the same
answer to be shown twice (an audit trail, for example), store the answer the first time and show the
stored copy. If exact reproducibility is a hard requirement, serving software with batch-invariant
kernels exists [6], at some cost in throughput.

---

## What to take away

1. **The model outputs logits — one unbounded score per token — and softmax turns them into
   probabilities.** A fixed gap between two logits means a fixed ratio between their probabilities.
2. **Generation is a loop of full forward passes**, one per output token, that ends on an
   end-of-sequence token, a stop sequence, or `max_tokens`. Always log the finish reason.
3. **Greedy decoding is not "the best answer".** It misses better whole sequences and falls into
   repetition loops. Use it only for short, single-answer outputs such as classification.
4. **Temperature divides the logits**: below 1 it sharpens the distribution, above 1 it flattens
   it. Top-k keeps a fixed number of candidates; top-p keeps just enough to cover a share of the
   probability, adapting to how confident the model is.
5. **Penalties are blunt** and can damage correct repetition of IDs and amounts; prefer fixing the
   source of loops.
6. **Constrained decoding guarantees the shape of the output, not its correctness**, by giving
   invalid tokens zero probability.
7. **Outputs vary for two reasons — deliberate sampling and batch-dependent floating-point
   arithmetic.** Even temperature 0 is not exactly repeatable on a busy server, so test properties,
   not strings.

Next: [09-pretraining-data-objective-and-compute.md](09-pretraining-data-objective-and-compute.md),
which explains how the model learned the probabilities this doc has been sampling from.

---

## Sources and further reading

**Good first reads for a beginner:** [7] demonstrates greedy, beam, top-k and top-p sampling with
runnable code and side-by-side outputs; [1] is the paper that explains why maximising probability
produces dull, repetitive text, and its first few pages are readable without a research
background.

1. Holtzman, A., Buys, J., Du, L., Forbes, M., & Choi, Y. (2019). "The Curious Case of Neural Text
   Degeneration." arXiv:1904.09751. https://arxiv.org/abs/1904.09751 — introduces nucleus (top-p)
   sampling and analyses repetition in greedy and beam search.
2. Fan, A., Lewis, M., & Dauphin, Y. (2018). "Hierarchical Neural Story Generation."
   arXiv:1805.04833. https://arxiv.org/abs/1805.04833 — uses top-k sampling for open-ended
   generation.
3. Keskar, N. S., McCann, B., Varshney, L. R., Xiong, C., & Socher, R. (2019). "CTRL: A Conditional
   Transformer Language Model for Controllable Generation." arXiv:1909.05858.
   https://arxiv.org/abs/1909.05858 — introduces the repetition penalty.
4. Willard, B. T., & Louf, R. (2023). "Efficient Guided Generation for Large Language Models."
   arXiv:2307.09702. https://arxiv.org/abs/2307.09702 — grammar- and schema-constrained decoding
   via finite-state machines (the Outlines library).
5. Hinton, G., Vinyals, O., & Dean, J. (2015). "Distilling the Knowledge in a Neural Network."
   arXiv:1503.02531. https://arxiv.org/abs/1503.02531 — a widely cited use of temperature in
   softmax to soften or sharpen a model's output distribution.
6. He, H., & Thinking Machines Lab (2025). "Defeating Nondeterminism in LLM Inference." Thinking
   Machines Lab: Connectionism.
   https://thinkingmachines.ai/blog/defeating-nondeterminism-in-llm-inference/ — explains batch
   invariance as the main cause of nondeterministic outputs at temperature 0.
7. von Platen, P. (2020). "How to generate text: using different decoding methods for language
   generation with Transformers." Hugging Face blog. https://huggingface.co/blog/how-to-generate
8. Goldberg, D. (1991). "What Every Computer Scientist Should Know About Floating-Point
   Arithmetic." *ACM Computing Surveys*, 23(1), 5–48. https://doi.org/10.1145/103162.103163
9. Vaswani, A., et al. (2017). "Attention Is All You Need." arXiv:1706.03762.
   https://arxiv.org/abs/1706.03762 — section 6.1 reports beam search with a beam size of 4 for
   translation.
10. Jurafsky, D., & Martin, J. H. *Speech and Language Processing* (3rd edition draft), the
    chapters on large language models and decoding. https://web.stanford.edu/~jurafsky/slp3/
    — a textbook treatment of sampling methods for readers who want the formal version of this
    doc.
