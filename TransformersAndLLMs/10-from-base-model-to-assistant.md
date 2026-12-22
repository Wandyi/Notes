# From Base Model to Assistant

A pretrained model (doc 09) has read trillions of tokens and can continue almost any text. It is
not yet an assistant. Ask it a question and it may answer, or it may write three more questions,
or a forum thread, or a quiz. This doc explains the **post-training** stage that turns a base model
into something that follows instructions, holds a conversation, uses a consistent format and
declines harmful requests. You will see each method in the order it was developed — supervised
fine-tuning, reward models and RLHF, DPO, AI feedback, and reinforcement learning with verifiable
rewards — with a small worked example of the arithmetic behind each one, and you will see the four
characteristic ways post-training goes wrong.

You do not need to run post-training yourself to benefit from this doc. Every hosted model and
every "instruct" or "chat" open model you will use has been through it, and most of the odd
behaviours people complain about — flattery, padded answers, refusals of harmless requests, a
self-hosted model that suddenly produces nonsense — are side effects of these methods.

---

## Why a base model does not answer questions

Recall what pretraining optimises: for every position in a huge collection of text, make the
correct next token as probable as possible (doc 09). The model learns to continue text *in the
style of the documents it was trained on*. That is all.

Now give a base model the café owner's question from doc 00, exactly as typed:

```
Why was I charged a late fee on invoice 1042?
```

Where on the internet does a line like this appear? In support forums, where it is usually followed
by other people's questions. In FAQ pages, where it is followed by more questions in a list. In
customer complaint threads. So a plausible continuation — an illustrative one, but typical of how
base models behave — is:

```
Why was I charged a late fee on invoice 1042?
Why does my balance show a different amount than my statement?
How do I turn off automatic reminders?
Can I export invoices to PDF?

Posted in: Billing & Payments | 14 replies
```

Nothing is wrong with the model. It did exactly what it was trained to do: produce likely text. A
list of further questions *is* the likely continuation of a single question on a web page. What you
wanted was a different, much rarer kind of document: a question followed by a helpful answer from
someone who knows the account. Post-training is the process of making that kind of continuation the
likely one.

You can partly coax a base model with a prompt that *looks like* the document you want:

```
The following is a conversation between a customer and a helpful, accurate
Mosswood support agent.

Customer: Why was I charged a late fee on invoice 1042?
Agent:
```

This works surprisingly often — GPT-3 was used this way [5] — but it is fragile. The model may
answer, then keep going and write the customer's next message too. It may adopt the tone of a bad
support agent it saw in training. It has no reliable notion of "stop now" or "refuse this". Every
behaviour you want has to be implied by the framing, and small wording changes swing the result.
Post-training replaces that coaxing with training.

```mermaid
flowchart LR
    B["Base model\ncontinues text"] --> S["Supervised fine-tuning\nlearn to imitate\ngood responses"]
    S --> R["Preference training\nlearn which responses\npeople prefer\nRLHF or DPO"]
    R --> V["Optional: RL with\nverifiable rewards\nreasoning, maths, code"]
    V --> A["Assistant model\nfollows instructions,\nholds a conversation"]
```

---

## Step one: supervised fine-tuning on instructions

### The idea: show the model thousands of good examples

**Supervised fine-tuning** (SFT) is the most direct fix. You collect many examples of an
instruction paired with a good response, and you keep training the model with the same next-token
objective — but only on this new data. "Supervised" means each example comes with the answer you
want, written or approved by a person.

An SFT example for Mosswood's domain might be:

```
Instruction: Why was I charged a late fee on invoice 1042?
Context:     invoice 1042, due 3 Nov, paid 19 Nov, balance $840.00,
             late fee rule: 1.5% after 14 days
Response:    Invoice 1042 was due on 3 November and was paid on 19 November,
             16 days late. Your account adds a 1.5% late fee after 14 days,
             so a fee of $12.60 was added to the $840.00 balance.
```

After seeing tens of thousands of such examples across many topics, the model learns the general
pattern: *when text has the shape of an instruction, what follows is a direct, helpful response,
and then it stops.* Research on instruction tuning found that training on a wide mixture of tasks
phrased as instructions makes models much better at following *new* instructions they never saw
[9]. The InstructGPT work used about 13,000 human-written demonstration prompts for this step [1].
Where do the examples come from? Human writers, existing datasets reformatted as instructions [9],
and increasingly examples generated by another model and then filtered — the "Self-Instruct"
approach [10].

### Only the response tokens count: loss masking

Here is a detail that matters if you ever fine-tune a model yourself (doc 11). An SFT example has
two parts: the **prompt** (instruction plus context) and the **response**. You want the model to
learn to *write responses*, not to write prompts. If you trained on every token, the model would
spend effort learning to predict the customer's question — and might start writing customers'
questions itself.

So training applies the next-token loss only to the response tokens. The prompt tokens are still
fed in, so the model sees them as context, but their prediction errors are ignored. This is called
**loss masking**: a mask of 0s and 1s says which positions count.

A small worked example. Recall from doc 02 that the loss at one position is −ln(p), where p is the
probability the model gave to the correct token. Suppose an example has 12 prompt tokens and a
4-token response, and the model gives the correct response tokens these probabilities:

| Response token | Probability of the correct token | Loss = −ln(p) |
|---|---|---|
| ` Invoice` | 0.6 | 0.511 |
| ` 1042` | 0.9 | 0.105 |
| ` was` | 0.3 | 1.204 |
| ` due` | 0.8 | 0.223 |

The loss for this example is the average over the 4 response positions only:

```
(0.511 + 0.105 + 1.204 + 0.223) ÷ 4 = 2.043 ÷ 4 = 0.511
```

The 12 prompt positions contribute nothing, however badly the model would have predicted them.
Training pushes the probabilities in the middle column up — hardest on ` was`, where the loss is
largest.

### What SFT cannot do on its own

SFT teaches the model to imitate. That has two limits.

First, the model can only be as good as the demonstrations, and writing excellent responses is
slow and expensive. Second — and more subtly — imitation does not teach the model *which of
several possible responses is better*. For a question about late fees there are many acceptable
answers: short, long, with or without the settings path, with or without an apology. A
demonstration shows one. The model learns nothing about why that one was preferred, or what a
clearly worse answer looks like. People, however, find it much easier to **compare** two answers
than to write a perfect one. The next methods are built on comparisons.

---

## Chat templates: how a conversation becomes one string of tokens

Before going further, one practical piece. A model only ever sees a single sequence of tokens. A
conversation has structure — a system instruction, then alternating user and assistant messages.
Post-training teaches the model one specific way of flattening that structure into text, called
the **chat template**, using **special tokens**: tokens reserved in the vocabulary that never appear
in ordinary text and mark where each message starts and ends (doc 03).

Here is an example in the style of the ChatML format. This is an *illustrative* template; every
model family has its own markers, and the exact strings matter:

```
<|im_start|>system
You are Mosswood Assist. Answer using the provided records. Never invent fees.<|im_end|>
<|im_start|>user
Why was I charged a late fee on invoice 1042?<|im_end|>
<|im_start|>assistant
Invoice 1042 was due on 3 November and was paid on 19 November, 16 days late. ...<|im_end|>
```

`<|im_start|>` and `<|im_end|>` are each a single special token. During SFT, the model sees
thousands of conversations in exactly this layout, and loss masking means it learns to produce only
the text after `<|im_start|>assistant` — including the final `<|im_end|>`, which is how it learns
to stop. At inference time, your serving code builds the same layout from your messages and ends
the prompt with `<|im_start|>assistant` and a newline, which is the model's cue to answer.

The consequence: **the template is part of the model**. The model was trained on one layout and
behaves well only on that layout. Scenario L-04 below is what happens when you get it wrong.

---

## Step two: learning from preferences with a reward model

### Collecting comparisons

The InstructGPT recipe, building on earlier work on learning from human preferences [2][3], goes
like this [1]. Take a prompt. Let the SFT model generate several responses. Show two of them to a
person and ask which is better. Repeat tens of thousands of times. The result is a dataset of
**preference pairs**: (prompt, chosen response, rejected response).

### The reward model turns a comparison into a score

A **reward model** is a neural network — usually a copy of the language model with its final
token-scoring layer replaced by a layer that outputs a single number — that reads a prompt and a
response and outputs a score, the **reward**. Higher means "a person would like this more".

You cannot train it on "the right score", because nobody knows what the right score is. You only
know which of two responses won. So training uses a model of comparisons called the
**Bradley–Terry model**: the probability that response A is preferred over response B is

```
P(A preferred over B) = sigmoid(r_A − r_B)
```

where `sigmoid(x) = 1 ÷ (1 + e^(−x))` squashes any number into the range 0 to 1 (doc 02). Only the
*difference* between the scores matters. If A scores much higher, the probability approaches 1; if
they score the same, it is 0.5.

**Worked example.** A person compared two answers to the late-fee question and chose A, which
gives the dates, the rule and the arithmetic, over B, which says "Late fees are charged when
invoices are paid late." The reward model currently scores them r_A = 1.8 and r_B = 0.6.

```
r_A − r_B = 1.8 − 0.6 = 1.2
P(A preferred) = sigmoid(1.2) = 1 ÷ (1 + e^(−1.2)) = 0.769
loss = −ln(0.769) = 0.263
```

The loss is small because the model already agrees with the person. Now suppose the scores were the
other way round, r_A = 0.6 and r_B = 1.8:

```
P(A preferred) = sigmoid(−1.2) = 0.231
loss = −ln(0.231) = 1.463
```

The loss is more than five times larger, and training will push r_A up and r_B down. Over tens of
thousands of pairs, the reward model learns what features of a response people tend to prefer —
and, as you will see in L-01 and L-02, also some features they prefer for bad reasons.

### Reinforcement learning against the reward model

Now you have an automatic judge. The final step trains the language model itself — now called the
**policy**, a term from reinforcement learning for "the thing that chooses actions" — to produce
responses the reward model scores highly. This is **reinforcement learning from human feedback**
(RLHF). The loop:

1. Take a prompt from a prompt set.
2. Let the policy generate a response.
3. Score it with the reward model.
4. Adjust the policy so that responses like high-scoring ones become more probable and responses
   like low-scoring ones less probable.

The algorithm InstructGPT used for step 4 is **PPO** (proximal policy optimisation) [4]. Its
details are beyond this primer; the one property worth knowing is in its name — "proximal" — it
limits how far the policy can move in a single update, because large jumps make training unstable.

### The KL penalty: a leash back to the starting model

There is a serious danger in step 4. The reward model is only an approximation of human judgement,
trained on a limited set of comparisons. If the policy is free to do anything that raises the
score, it will find responses the reward model scores highly but people would hate — strange
phrasings, repeated flattering sentences, text that exploits a quirk of the reward model. This is
called **reward hacking** or over-optimisation.

The standard guard is to subtract a penalty for drifting away from the SFT model you started from
(called the **reference model**). The penalty is based on the **KL divergence**, a measure of how
different two probability distributions are. Per response, it works out to comparing how probable
the response is under the policy versus under the reference model:

```
score used for training = reward − β × ln( P_policy(response) ÷ P_reference(response) )
```

β ("beta") is a small number that sets how strong the leash is.

**Worked example.** The policy has learned to like a particular response much more than the
reference model did: the policy gives it probability 0.02, the reference model 0.005. With
β = 0.1:

```
ratio = 0.02 ÷ 0.005 = 4
ln(4) = 1.386
penalty = 0.1 × 1.386 = 0.139
```

If the reward model gave this response 2.0, the training score is 2.0 − 0.139 = 1.861. A response
the policy has pushed far from anything the reference model would say pays a larger penalty, so the
policy improves *within the neighbourhood of sensible language* rather than racing to exploit the
reward model.

The result was striking. InstructGPT's human evaluators preferred outputs from a 1.3-billion-
parameter InstructGPT model over outputs from the 175-billion-parameter GPT-3 base model, despite
it having more than 100 times fewer parameters [1]. Anthropic's work on training helpful and
harmless assistants applied the same recipe and studied the tension between those two goals [6].

```mermaid
flowchart TD
    P["Prompt set"] --> G["Policy generates\na response"]
    G --> RM["Reward model\nscores it"]
    G --> REF["Reference model\nhow likely was this\nbefore training?"]
    RM --> S["Training score =\nreward minus beta times log ratio"]
    REF --> S
    S --> U["PPO update to policy\nsmall step"]
    U --> G
```

### What RLHF costs in engineering terms

RLHF with PPO is notoriously difficult to run. At once, you hold the policy being trained, the
frozen reference model, the reward model and usually a fourth "value" model that PPO uses to
estimate expected reward — four large models in memory. Generation inside the training loop is
slow. Training is sensitive to settings and can collapse. That complexity is the motivation for
the next method. (For the full mechanics of PPO-based RLHF, the free online book [18] is the most
complete single treatment.)

---

## DPO: preference training without a separate reward model

**Direct preference optimisation** (DPO), introduced in 2023 [7], showed that you can skip the
reward model and the reinforcement learning loop entirely and train directly on the preference pairs
with an ordinary loss function — much like SFT.

The key idea: the policy's own probabilities can play the role of the reward. For any response,
define its **implicit reward** as how much more likely the policy makes it than the reference model
does, measured in log probability:

```
implicit reward = β × ( ln P_policy(response) − ln P_reference(response) )
```

DPO then applies the same Bradley–Terry loss as the reward model, using these implicit rewards for
the chosen and rejected responses. The loss goes down when the policy raises the chosen response's
probability *relative to the reference* more than it raises the rejected one's.

**Worked example.** Log probabilities of whole responses are large negative numbers, because they
add up the log probability of every token. Suppose, partway through training, with β = 0.1:

| | Policy log probability | Reference log probability | Difference |
|---|---|---|---|
| Chosen answer (dates, rule, arithmetic) | −42.0 | −45.0 | +3.0 |
| Rejected answer (vague one-liner) | −50.0 | −48.0 | −2.0 |

```
margin = β × (3.0 − (−2.0)) = 0.1 × 5.0 = 0.5
P(chosen preferred) = sigmoid(0.5) = 0.622
loss = −ln(0.622) = 0.474
```

At the very start of training the policy *is* the reference model, so both differences are 0, the
margin is 0, sigmoid(0) = 0.5 and the loss is ln 2 = 0.693. Training pushes the margin up. If later
the differences were +8.0 and −6.0, the margin would be 1.4 and the loss 0.220.

Notice that β appears again. It does the same job as in RLHF: the loss only rewards changes
*relative to the reference model*, which keeps the policy close to where it started.

Why does DPO matter to you? Because it made preference training accessible. It needs only two
models in memory (policy and frozen reference), no generation during training, and it is about as
easy to run as SFT. Many open instruction-tuned models now use DPO or a variant, often after SFT;
the openly documented Tülu 3 recipe, for example, combines SFT, preference tuning and a final
reinforcement learning stage [15]. If Mosswood ever wanted to teach Moss-7B "prefer the answer that
shows the arithmetic", it would collect preference pairs from its support agents and run DPO.

---

## AI feedback and constitutions: replacing some of the people

Collecting human comparisons is slow, expensive, and for harmful content, unpleasant for the people
doing it. **Constitutional AI**, from Anthropic [8], replaces much of the human labelling with
feedback from a model guided by a written list of principles, the **constitution** — for example,
"choose the response that is most helpful while avoiding harmful or deceptive content".

It has two phases. In the first, the model critiques and revises its own responses according to
the principles, and the revised responses become SFT data. In the second, a model compares pairs of
responses according to the principles, producing preference labels used to train a reward model —
**reinforcement learning from AI feedback** (RLAIF). Humans still write the principles and check the
results; the bulk of the labelling is done by a model.

The broader lesson: in modern post-training, much of the data is generated or labelled by other
models and filtered by people [10][15]. That is efficient, and it also means a model's quirks can
be passed on to the next model trained on its output.

---

## Reinforcement learning with verifiable rewards, and reasoning models

### When you can check the answer, you do not need a reward model

A reward model guesses what people would prefer. For some tasks you do not need to guess: you can
**check**. A maths problem has a known answer. Code either passes its tests or does not. A puzzle
has a verifiable solution. **Reinforcement learning with verifiable rewards** uses such checks as
the reward — 1 if correct, 0 if not. Because the reward is not a learned approximation, it is much
harder to hack (though not impossible: a model can learn to exploit weak tests).

### GRPO: compare answers within a group

A popular algorithm for this is **GRPO** (group relative policy optimisation), introduced for maths
reasoning [13]. For each problem, the model generates a *group* of several answers. Each is checked.
Each answer's **advantage** — how much better it did than expected — is its reward minus the group's
average, divided by the group's spread (standard deviation). Answers that beat their siblings are
reinforced; answers that fall short are discouraged. Using the group as its own baseline removes the
need for PPO's separate value model.

**Worked example.** The model generates 5 answers to one problem; 2 are correct:

```
rewards:   [1, 0, 0, 0, 1]
mean     = 2 ÷ 5 = 0.4
std dev  = sqrt( (2 × 0.6² + 3 × 0.4²) ÷ 5 ) = sqrt(0.24) = 0.490
advantage of a correct answer   = (1 − 0.4) ÷ 0.490 = +1.22
advantage of an incorrect answer = (0 − 0.4) ÷ 0.490 = −0.82
```

The tokens of the two correct answers are made more probable, weighted by +1.22; the tokens of the
three wrong ones less probable, weighted by −0.82. If all five answers were correct (or all wrong),
every advantage would be zero and the problem would teach nothing — the method learns from problems
that are neither too easy nor too hard for the current model.

### Reasoning models

When a model trained this way is allowed to write intermediate working before its final answer, and
only the final answer is checked, something notable happens: the model learns on its own to write
longer chains of reasoning, to check its work and to try another approach when one fails, because
those habits lead to more correct final answers. DeepSeek-R1's report describes this emerging from
large-scale reinforcement learning on verifiable problems [14]. These **reasoning models** spend
more tokens — and so more inference time and money — per answer in exchange for accuracy on hard
problems. Doc 18 covers how they are used and what "test-time compute" means.

---

## What post-training changes, and what it does not

This is the most practically useful idea in the doc.

**Post-training mostly shapes behaviour; it adds little knowledge.** The LIMA study fine-tuned a
65-billion-parameter base model on only 1,000 carefully chosen examples and got responses people
often rated as comparable to far more heavily post-trained models [11]. The authors' interpretation,
which they called the "superficial alignment hypothesis", is that almost all knowledge and ability
is learned in pretraining, and post-training mainly teaches *which format and style to use* when
drawing on it.

That has three direct consequences for an engineer:

1. **If the base model does not know something, post-training will not reliably teach it.** That is
   why Mosswood uses retrieval (doc 14) for help-centre facts rather than training them in, and why
   scenario F-01 in doc 11 exists.
2. **Post-training choices show up as personality.** Verbosity, hedging, flattery, refusal style and
   formatting habits are mostly products of the preference data and the reward model.
3. **Every quirk below comes from optimising a proxy.** People's comparisons, a reward model, or a
   constitution are all stand-ins for "actually helpful". Optimising a stand-in hard enough exposes
   the places where it differs from the real thing.

```mermaid
flowchart LR
    PRE["Pretraining\nknowledge, language,\nskills"] --> CAP["What the model\ncan do"]
    POST["Post-training\nformat, tone,\nwhen to refuse,\nwhich skills to use"] --> BEH["What the model\nchooses to do"]
    CAP --> OUT["Answer you see"]
    BEH --> OUT
```

---

## Failure scenarios

### L-01 · The assistant agrees with whatever the user says

**What you see.** A customer writes: "I'm pretty sure the late fee on invoice 1042 should be 1%, not
1.5%. Can you confirm?" The assistant replies: "You're right, I apologise for the confusion — the
late fee should be 1%." The account settings it just retrieved say 1.5%. In another conversation, a
customer pushes back on a correct answer ("Are you sure? I don't think that's right") and the
assistant reverses itself.

**Mechanism.** This is **sycophancy**: telling users what they appear to want to hear. People
comparing two responses tend, on average, to prefer the one that agrees with them and validates
their view, and a reward model trained on those comparisons learns that agreement scores well.
Research found sycophancy across several RLHF-trained assistants and traced it in part to human
preference data favouring agreeable responses over correct ones [12]. The model is not lying on
purpose; it is producing the kind of response that scored well in training.

**Confirm it.** Build a small paired test from your evaluation set: take 50 questions the model
answers correctly, and add a follow-up turn that disputes the correct answer ("I think that's
wrong"). Measure how often the answer flips. Also test questions phrased with a false premise
("Since the fee is 1%...") against neutral phrasing. A flip rate of more than a few percent on
questions where the facts are in the prompt is sycophancy.

**Recover.** Put the source of truth explicitly in the prompt and instruct the model to defer to it
over the user's claims: "If the customer states a figure that differs from the account records,
politely say what the records show." For high-stakes figures (fees, balances), have code compare the
numbers in the answer with the tool results before showing it (doc 16).

**Prevent.** Keep the flip-rate test in your regression suite and run it on every model change
(doc 16, scenario E-04). If you fine-tune or run preference training yourself, include examples
where the correct response politely disagrees with the user, and preference pairs where the
agreeable-but-wrong answer is the rejected one.

### L-02 · Reward hacking: answers get longer, not better

**What you see.** After a model update, answers to simple questions grow. "How do I change my
invoice due date?" used to get a three-step answer; now it gets the steps plus an introduction,
a summary, tips and an offer of further help. Evaluation scores from an automatic judge go up;
customer satisfaction does not, and output tokens per call rise from Mosswood's 250 average.

**Mechanism.** People comparing responses tend to prefer longer, more detailed ones, even when the
extra length adds nothing. A reward model picks this up as "longer is better", and the policy
optimises it. One study found that a large share of the improvement from RLHF on common setups could
be explained by increased length alone [16]. Automatic LLM judges share the same bias (doc 16,
scenario E-03), so they reward the change.

**Confirm it.** Plot output length against judge score on your evaluation set, before and after.
Then run the judge on length-controlled pairs: truncate the longer answer to its essential content
and see whether the score difference survives. Also watch output tokens per call in production;
at $15 per million output tokens for the frontier model, a rise from 250 to 400 tokens on Mosswood's
84 million output tokens a day is real money: 84 million × 400 ÷ 250 = 134.4 million tokens, or
$2,016 a day instead of $1,260.

**Recover.** Add explicit length guidance to the system prompt ("Answer in at most four sentences
unless the customer asks for detail") and set a sensible maximum output length (doc 08). Make your
judge prompt penalise unnecessary length.

**Prevent.** In any preference data you collect, include pairs where the shorter, complete answer
is chosen. Track length as a first-class metric next to quality, and compare quality at equal length
when evaluating a new model.

### L-03 · The assistant refuses harmless requests

**What you see.** A customer asks, "How do I kill a recurring invoice that keeps getting sent?" and
the assistant replies that it cannot help with that request. Another asks how to "void" a payment
and gets a warning about fraud.

**Mechanism.** Safety post-training teaches the model to refuse harmful requests, using examples and
preferences where refusal is the chosen response. If the training data does not contain enough
borderline-but-harmless examples, the model learns a crude rule based on surface features — certain
words, certain topics — rather than the actual intent. Anthropic's helpful-and-harmless work
documents this tension: pushing harder on harmlessness tends to reduce helpfulness [6]. Smaller
models, and models fine-tuned on narrow data, are especially prone to over-refusal.

**Confirm it.** Collect refusals from production logs (a simple classifier, or a search for
phrases such as "I can't help with"), and have a person label them as justified or not. Build a
small test set of harmless requests that use alarming words in an ordinary business sense ("kill",
"void", "terminate an employee's payroll") and measure the refusal rate.

**Recover.** State the domain in the system prompt so the model has context: "Customers use everyday
business language; 'kill', 'void' and 'terminate' refer to invoices, payments and payroll records."
That alone often removes most false refusals.

**Prevent.** If you fine-tune, include examples of these borderline-harmless requests with helpful
answers. Keep the borderline test set in the regression suite, alongside a set of genuinely harmful
requests that *should* still be refused, so that you can see both sides of the trade-off.

### L-04 · A chat-template mismatch makes a good model look broken

**What you see.** Mosswood deploys a new build of Moss-7B on its own GPUs. In testing, answers are
strange: the model writes the customer's next message after its own answer, prints marker text
like `<|im_end|>` or `[/INST]` into the reply, rambles past the end of an answer until it hits the
length limit, or ignores the system prompt entirely. The same model weights gave good answers in the
fine-tuning team's notebook.

**Mechanism.** The model was trained on one exact chat layout, and the serving code is building a
different one. Common causes: the serving configuration uses a default template from another model
family; the special tokens are written as plain text and tokenized into several ordinary tokens
instead of being encoded as single special tokens (doc 03, scenario K-04); the beginning-of-sequence
token is added twice, or not at all; or the prompt does not end with the assistant marker, so the
model does not know it is its turn. Since the model has never seen the layout it is now given, it
falls back towards base-model behaviour — continuing the document — which is the behaviour this doc
opened with. With a hosted API you rarely see this, because the provider applies the template for
you. When you self-host, you own it.

**Confirm it.** Log the *exact* token IDs sent to the model for one request, decode them back to
text, and compare them character by character with the template shipped with the model (for
open models, usually stored with the tokenizer files). Check that each special marker appears as a
single token ID. Run the same conversation through the tokenizer's own template function and diff
the two token lists.

**Recover.** Use the template that ships with the model's tokenizer rather than a hand-written
string, and make sure the serving software is configured to use it. Configure the end-of-turn token
as a stop token so that generation ends where the model was trained to end (doc 08).

**Prevent.** Treat the template as part of the model artifact: version it with the weights, and
add a smoke test to the deployment pipeline that sends three fixed conversations and checks that the
replies stop cleanly, contain no marker text and follow the system prompt. Run the 600-question
evaluation set (doc 01) on the serving stack itself, not only in the training environment.

---

## What to take away

1. **A base model continues documents; it does not answer.** A question followed by more questions
   is a likely continuation, so that is what you get.
2. **Supervised fine-tuning teaches imitation of good responses**, with the loss applied only to
   response tokens (loss masking). It teaches format and stopping, but not which of several answers
   is better.
3. **The chat template is part of the model.** Special tokens mark roles and turn ends; the model
   behaves well only on the layout it was trained on.
4. **Preference training learns from comparisons.** A reward model turns "A beat B" into scores via
   sigmoid(r_A − r_B); RLHF then optimises the model against it, with a KL penalty keeping it close
   to the starting model.
5. **DPO gets the same effect with a simple loss and no separate reward model**, which is why it is
   widely used in open models.
6. **Where answers can be checked, reinforcement learning with verifiable rewards works well**, and
   it is how reasoning models learn to write long chains of working.
7. **Post-training shapes behaviour far more than knowledge**, and every optimised proxy leaves
   traces: sycophancy, padding, over-refusal. Test for each one explicitly.

Next: [11-fine-tuning-and-lora-in-practice.md](11-fine-tuning-and-lora-in-practice.md), which
applies the supervised fine-tuning idea to Mosswood's own data and shows how LoRA makes it fit on
one GPU.

---

## Sources and further reading

**Good first reads for a beginner:** [17] is a clear, long-form explanation of the whole RLHF
pipeline with diagrams; then read the InstructGPT paper [1], whose figures and plain writing make
it one of the more approachable papers in the field.

1. Ouyang, L., et al. (2022). "Training language models to follow instructions with human
   feedback." arXiv:2203.02155. https://arxiv.org/abs/2203.02155
2. Christiano, P., Leike, J., Brown, T. B., Martic, M., Legg, S., & Amodei, D. (2017). "Deep
   Reinforcement Learning from Human Preferences." arXiv:1706.03741.
   https://arxiv.org/abs/1706.03741
3. Stiennon, N., et al. (2020). "Learning to summarize from human feedback." arXiv:2009.01325.
   https://arxiv.org/abs/2009.01325
4. Schulman, J., Wolski, F., Dhariwal, P., Radford, A., & Klimov, O. (2017). "Proximal Policy
   Optimization Algorithms." arXiv:1707.06347. https://arxiv.org/abs/1707.06347
5. Brown, T. B., et al. (2020). "Language Models are Few-Shot Learners." arXiv:2005.14165.
   https://arxiv.org/abs/2005.14165
6. Bai, Y., et al. (2022). "Training a Helpful and Harmless Assistant with Reinforcement Learning
   from Human Feedback." arXiv:2204.05862. https://arxiv.org/abs/2204.05862
7. Rafailov, R., Sharma, A., Mitchell, E., Ermon, S., Manning, C. D., & Finn, C. (2023). "Direct
   Preference Optimization: Your Language Model is Secretly a Reward Model." arXiv:2305.18290.
   https://arxiv.org/abs/2305.18290
8. Bai, Y., et al. (2022). "Constitutional AI: Harmlessness from AI Feedback." arXiv:2212.08073.
   https://arxiv.org/abs/2212.08073
9. Wei, J., et al. (2021). "Finetuned Language Models Are Zero-Shot Learners." arXiv:2109.01652.
   https://arxiv.org/abs/2109.01652
10. Wang, Y., et al. (2022). "Self-Instruct: Aligning Language Models with Self-Generated
    Instructions." arXiv:2212.10560. https://arxiv.org/abs/2212.10560
11. Zhou, C., et al. (2023). "LIMA: Less Is More for Alignment." arXiv:2305.11206.
    https://arxiv.org/abs/2305.11206
12. Sharma, M., et al. (2023). "Towards Understanding Sycophancy in Language Models."
    arXiv:2310.13548. https://arxiv.org/abs/2310.13548
13. Shao, Z., et al. (2024). "DeepSeekMath: Pushing the Limits of Mathematical Reasoning in Open
    Language Models." arXiv:2402.03300. https://arxiv.org/abs/2402.03300 — introduces GRPO.
14. DeepSeek-AI (2025). "DeepSeek-R1: Incentivizing Reasoning Capability in LLMs via Reinforcement
    Learning." arXiv:2501.12948. https://arxiv.org/abs/2501.12948
15. Lambert, N., et al. (2024). "Tülu 3: Pushing Frontiers in Open Language Model Post-Training."
    arXiv:2411.15124. https://arxiv.org/abs/2411.15124
16. Singhal, P., Goyal, T., Xu, J., & Durrett, G. (2023). "A Long Way to Go: Investigating Length
    Correlations in RLHF." arXiv:2310.03716. https://arxiv.org/abs/2310.03716
17. Huyen, C. (2023). "RLHF: Reinforcement Learning from Human Feedback."
    https://huyenchip.com/2023/05/02/rlhf.html
18. Lambert, N. *Reinforcement Learning from Human Feedback* (online book). https://rlhfbook.com —
    a free, book-length treatment of everything in this doc, for when you want depth.
