# A Neural-Network Refresher for Engineers

This doc rebuilds, from nothing, the handful of neural-network ideas that the rest of the primer
depends on: what a single artificial neuron computes, why a layer of neurons is just a matrix
multiplication, what an activation function is for, how a network measures its own mistakes with a
loss, how gradient descent and backpropagation reduce that mistake, and how softmax and
cross-entropy turn raw scores into probabilities and a training signal. Every idea is worked by hand
on a network small enough to fit on a napkin — and then checked against PyTorch, the library most
LLM work is done in, so you can see that the library does exactly what you did by hand.

If you already know these ideas well, skim the section headings and the "What to take away" list,
then move on to doc 03. If any heading surprises you, read that section: later docs use every one
of these ideas without re-explaining them.

---

## The task: is this support message about billing?

Keep one small, concrete problem in mind throughout. Mosswood (doc 01) receives thousands of
support messages a day. Before Mosswood Assist existed, a simple program sorted each message into a
queue: billing, payroll, bank sync or login. Suppose you want a program that answers just one
question: **is this message about billing?**

The ordinary software-engineering approach is to write rules:

```python
def is_billing(message: str) -> bool:
    words = message.lower()
    return "invoice" in words or "fee" in words or "charge" in words
```

This works for "Why was I charged a late fee on invoice 1042?". It fails for "my client says she
already sent the money but it still shows unpaid" — no keyword, clearly billing. It also fails the
other way for "I was charged with setting up payroll for the new hire", which contains "charge" but
is about payroll. Every rule you add fixes one case and breaks another. After a few hundred rules,
nobody understands the function.

A neural network takes the opposite approach. Instead of writing the rule, you write a function
with many adjustable numbers in it, show it thousands of labelled examples, and let an automatic
procedure adjust the numbers until the function gets the examples right. The rule is *learned*.
Everything in this doc is about how that adjustment works.

For the worked examples, the message will be described by just two numbers, called **features**:

- **x₁ = 1.0**, because the message contains a money word such as "fee".
- **x₂ = 0.5**, because it mentions a document number such as an invoice ID (scaled to 0.5).

Real language models do not use hand-made features like these; they learn their own from raw text,
and doc 04 shows how. Two hand-made features keep the arithmetic small enough to do by hand.

---

## A neuron is a weighted sum followed by a simple function

An artificial **neuron** does two things.

First, it computes a **weighted sum** of its inputs plus a constant. Each input is multiplied by its
own **weight** — a number that says how much that input matters and in which direction — and a
**bias** — a constant that shifts the result — is added:

```
z = w₁·x₁ + w₂·x₂ + b
```

Second, it passes `z` through a fixed, simple function called an **activation function** (the next
section explains why). Call that function `f`:

```
output = f(z)
```

Take a neuron with weights w₁ = 0.5, w₂ = 0.2 and bias b = 0.1, applied to our message:

```
z = 0.5 × 1.0 + 0.2 × 0.5 + 0.1
  = 0.5 + 0.1 + 0.1
  = 0.7
```

The weights and the bias are the neuron's **parameters**: the numbers training will adjust. This
neuron has three. Moss-7B has 6,738,415,616 (doc 01). The difference between them is scale, not
kind — every one of Moss-7B's parameters is a weight or a bias (or a closely related scale factor)
inside a calculation exactly like this one.

---

## A layer of neurons is a matrix multiplication

Put two neurons side by side, both reading the same two inputs. Neuron 1 has weights (0.5, 0.2) and
bias 0.1. Neuron 2 has weights (−0.3, 0.8) and bias 0.1:

```
z₁ =  0.5 × 1.0 + 0.2 × 0.5 + 0.1 =  0.5 + 0.1 + 0.1 = 0.7
z₂ = −0.3 × 1.0 + 0.8 × 0.5 + 0.1 = −0.3 + 0.4 + 0.1 = 0.2
```

Writing each neuron out separately does not scale to 11,008 neurons. Stack the weights into a grid
— a **matrix** — with one row per neuron, and the inputs into a column — a **vector**:

```
W = [  0.5   0.2 ]      x = [ 1.0 ]      b = [ 0.1 ]
    [ -0.3   0.8 ]          [ 0.5 ]          [ 0.1 ]
```

Then the whole layer is one expression:

```
z = W x + b
```

**Matrix-vector multiplication** means: for each row of `W`, multiply it element by element with
`x` and add up the products. Row 1 gives 0.5 × 1.0 + 0.2 × 0.5 = 0.6; add the bias 0.1 and you get
0.7. Row 2 gives 0.2. That is exactly what you computed neuron by neuron. A **layer** is this
calculation: a matrix multiply, plus a bias vector, followed by an activation function applied to
each entry.

### Shapes are the first thing to check

The **shape** of a matrix is its number of rows and columns. `W` has shape (2, 2): 2 neurons, each
reading 2 inputs. In general, a layer that reads `n` inputs and has `m` neurons has a weight matrix
of shape (m, n) and a bias of shape (m). The multiply only makes sense if the inner sizes agree: a
(m, n) matrix can multiply a vector of length n, and produces a vector of length m.

Scale this up to Moss-7B. Inside each block, the feed-forward network (doc 06) reads a token's
vector of 4,096 numbers and produces 11,008 numbers. Its first matrix therefore connects 4,096
inputs to 11,008 neurons: 4,096 × 11,008 = 45,088,768 weights, as doc 01 counted.

And a real model does not process one token at a time during training or prefill. It stacks all the
tokens of a prompt into one matrix, one row per token, and multiplies the whole stack at once. For
Mosswood's 3,600-token prompt:

```
(3,600 × 4,096)  times  (4,096 × 11,008)  gives  (3,600 × 11,008)
 tokens × width          width × neurons          tokens × neurons
```

That one multiplication needs 3,600 × 4,096 × 11,008 = 162,319,564,800 multiply-and-add steps.
This is why GPUs matter: they are machines built to do enormous matrix multiplications quickly
(doc 12). When your code fails with an error such as "mat1 and mat2 shapes cannot be multiplied",
the inner sizes did not match — by far the most common bug in neural-network code.

```mermaid
flowchart LR
    X1["x1 = 1.0\nmoney word"] --> H1["Hidden neuron 1\nz = 0.7"]
    X2["x2 = 0.5\ndocument number"] --> H1
    X1 --> H2["Hidden neuron 2\nz = 0.2"]
    X2 --> H2
    H1 --> O["Output neuron\nprobability of billing"]
    H2 --> O
```

---

## Activation functions are what let networks learn curves

### What goes wrong without them

Suppose you skip the activation function and stack two layers: `z = W₂ (W₁ x + b₁) + b₂`. Multiply
it out and you get `(W₂ W₁) x + (W₂ b₁ + b₂)` — which is just one matrix times `x`, plus one
constant vector. **Two layers without an activation collapse into one layer.** So would a hundred.
A stack of matrix multiplications can only ever draw straight-line (more precisely, flat)
boundaries between "billing" and "not billing", no matter how deep it is.

An activation function is a simple *non-linear* function — one whose graph is not a straight line —
applied to every entry after each layer. It breaks the collapse, and that is what lets a deep
network represent complicated, curved relationships.

### The three you will meet

**ReLU** (rectified linear unit): keep positive numbers, replace negative ones with zero.

```
ReLU(z) = max(0, z)
```

**Sigmoid**: squash any number into the range 0 to 1, which makes it useful for a probability.

```
sigmoid(z) = 1 / (1 + e^(−z))
```

**GELU** (Gaussian error linear unit): a smooth version of ReLU that lets small negative values
through slightly. It is what the original GPT models and BERT used [6], and its close relative
SiLU (also called swish) is what Moss-7B's feed-forward network uses (doc 06).

Some values, so you can see the shapes:

| z | ReLU(z) | GELU(z) | sigmoid(z) |
|---|---|---|---|
| −2.0 | 0 | −0.0455 | 0.1192 |
| −1.0 | 0 | −0.1587 | 0.2689 |
| −0.5 | 0 | −0.1543 | 0.3775 |
| 0.0 | 0 | 0 | 0.5 |
| 0.5 | 0.5 | 0.3457 | 0.6225 |
| 1.0 | 1.0 | 0.8413 | 0.7311 |
| 2.0 | 2.0 | 1.9545 | 0.8808 |

GELU is defined as z times the probability that a standard normal random variable is below z; you
do not need the formula, only the shape: close to zero for negative inputs, close to z for positive
ones, smooth in between.

---

## The full forward pass of a tiny network

Now assemble a complete network: 2 inputs, a hidden layer of 2 neurons with ReLU, and 1 output
neuron with sigmoid. The output is the network's probability that the message is about billing.
Running inputs through the network to get an output is called the **forward pass**.

The parameters (chosen by hand for this example — a real network starts from small random numbers):

```
Hidden layer:  W₁ = [  0.5   0.2 ]     b₁ = [ 0.1 ]
                    [ -0.3   0.8 ]          [ 0.1 ]
Output layer:  w₂ = [ 0.6  -0.4 ]      b₂ = 0.05
```

That is 4 + 2 + 2 + 1 = **9 parameters**.

**Step 1, hidden layer weighted sums** (computed above): z₁ = 0.7, z₂ = 0.2.

**Step 2, ReLU.** Both are positive, so both pass through unchanged: h₁ = 0.7, h₂ = 0.2.

**Step 3, output weighted sum:**

```
z = 0.6 × 0.7 + (−0.4) × 0.2 + 0.05
  = 0.42 − 0.08 + 0.05
  = 0.39
```

**Step 4, sigmoid:**

```
e^(−0.39) = 0.6771
p = 1 / (1 + 0.6771) = 1 / 1.6771 = 0.5963
```

The network says there is a 59.63% chance this message is about billing. It is, so the network is
right, but not very confident. Training will make it more confident on messages like this one.

---

## A loss turns "how wrong" into one number

To improve the network automatically, you need a single number that is large when the network is
wrong and small when it is right. That number is the **loss**.

For a yes/no question with a probability output, the standard choice is **binary cross-entropy**.
If the correct answer is "yes" (label y = 1), the loss is the negative logarithm of the probability
the network gave to "yes":

```
loss = −ln(p)          when y = 1
loss = −ln(1 − p)      when y = 0
```

(Written as one formula: loss = −[y·ln(p) + (1 − y)·ln(1 − p)].)

Why a logarithm? Look at what it does:

| Probability given to the right answer | Loss |
|---|---|
| 0.99 | 0.010 |
| 0.90 | 0.105 |
| 0.5963 (our network) | 0.517 |
| 0.50 | 0.693 |
| 0.10 | 2.303 |
| 0.01 | 4.605 |

Being right and confident costs almost nothing. Being wrong and confident costs a lot, and the cost
keeps growing the more confident the mistake. That is the behaviour you want: the training signal
pushes hardest on confident errors.

For our message: **loss = −ln(0.5963) = 0.5170.**

---

## Gradient descent: walking downhill on the loss

### The idea in one dimension

Imagine a model with just one parameter, `w`, whose loss is `L(w) = (w − 3)²`. The best value is
obviously w = 3, where the loss is zero, but pretend you can only ask two questions at your current
position: "what is the loss here?" and "which way is downhill, and how steeply?"

The answer to the second question is the **derivative** — the slope of the loss at the current
point. For this loss the derivative is 2(w − 3). A positive slope means the loss rises as w grows,
so you should decrease w; a negative slope means the opposite. **Gradient descent** takes a small
step against the slope:

```
w_new = w − learning_rate × slope
```

The **learning rate** sets how big a step to take. Start at w = 0 with a learning rate of 0.1:

```
slope at w = 0:   2 × (0 − 3) = −6
w_new = 0 − 0.1 × (−6) = 0.6        (distance from 3 was 3.0, now 2.4)
slope at w = 0.6: 2 × (0.6 − 3) = −4.8
w_new = 0.6 − 0.1 × (−4.8) = 1.08   (distance now 1.92)
```

Each step closes 20% of the remaining gap. Keep going and w approaches 3.

Now try a learning rate of 1.1:

```
slope at w = 0:   −6
w_new = 0 − 1.1 × (−6) = 6.6        (distance from 3 is now 3.6 — worse)
slope at w = 6.6: 2 × 3.6 = 7.2
w_new = 6.6 − 1.1 × 7.2 = −1.32     (distance now 4.32 — worse again)
```

The steps are so large that each one overshoots the bottom and lands higher up the other side. The
parameter swings back and forth with growing amplitude. This is called **divergence**, and when it
happens in a real training run the loss shoots up or becomes "NaN" (not a number) — scenario T-02
in doc 09 is one version of it. Too small a learning rate wastes compute; too large a one destroys
the run. Choosing it is one of the most consequential decisions in training.

### With many parameters: the gradient

A real network has many parameters, so "the slope" becomes one slope per parameter: how much the
loss changes if you nudge that one parameter and hold all the others still. These are called
**partial derivatives**, written ∂L/∂w, and the list of all of them is the **gradient**. Gradient
descent updates every parameter at once:

```
for every parameter w:   w ← w − learning_rate × ∂L/∂w
```

For Moss-7B that is 6.7 billion partial derivatives per step. The question is how to compute them
all efficiently. That is what backpropagation does.

---

## Backpropagation, worked by hand

**Backpropagation** is a way of computing every partial derivative in one backward sweep through the
network, reusing intermediate results, instead of nudging each parameter separately. It is just the
**chain rule** from calculus applied systematically: if A affects B and B affects C, then how much C
changes per unit of A is (how much C changes per unit of B) × (how much B changes per unit of A).
The method was popularised for multi-layer networks by Rumelhart, Hinton and Williams in 1986 [9];
if you want the general derivation after this worked example, see [8], [10] or [11].

Work through our network from the loss backwards. Keep the forward-pass values in front of you:

```
x = (1.0, 0.5)    z₁ = 0.7, z₂ = 0.2    h₁ = 0.7, h₂ = 0.2
z = 0.39          p = 0.5963            loss = 0.5170       label y = 1
```

### Step 1: the loss with respect to the output's weighted sum

The loss depends on `p`, which depends on `z`. By the chain rule:

```
∂L/∂z = ∂L/∂p × ∂p/∂z
```

- The derivative of −ln(p) with respect to p is −1/p.
- The derivative of the sigmoid has a convenient form: ∂p/∂z = p(1 − p).

Multiply them:

```
∂L/∂z = (−1/p) × p(1 − p) = −(1 − p) = p − 1
```

In general (for either label) this simplifies to **∂L/∂z = p − y** — the predicted probability
minus the correct answer. It is one of the reasons sigmoid and cross-entropy are always used
together: the combination gives a clean, well-behaved error signal. For our message:

```
∂L/∂z = 0.5963 − 1 = −0.4037
```

Negative means: increasing z would decrease the loss. That makes sense — a larger z means a larger
probability of "billing", which is the right answer.

### Step 2: the output layer's parameters

`z = w₂₁·h₁ + w₂₂·h₂ + b₂`, so nudging w₂₁ changes z by h₁ per unit, nudging w₂₂ changes z by h₂,
and nudging b₂ changes z by 1:

```
∂L/∂w₂₁ = ∂L/∂z × h₁ = −0.4037 × 0.7 = −0.2826
∂L/∂w₂₂ = ∂L/∂z × h₂ = −0.4037 × 0.2 = −0.0807
∂L/∂b₂  = ∂L/∂z × 1  = −0.4037
```

### Step 3: pass the error back to the hidden layer

How does the loss depend on each hidden output? Nudging h₁ changes z by w₂₁ = 0.6 per unit; nudging
h₂ changes z by w₂₂ = −0.4:

```
∂L/∂h₁ = ∂L/∂z × w₂₁ = −0.4037 ×  0.6 = −0.2422
∂L/∂h₂ = ∂L/∂z × w₂₂ = −0.4037 × −0.4 =  0.1615
```

This is the "back-propagation" step: the error at the output is sent backwards along each
connection, scaled by that connection's weight.

### Step 4: through the ReLU

ReLU passes its input through unchanged when the input is positive, so its slope there is 1; when
the input is negative its output is stuck at 0, so its slope is 0. Both z₁ = 0.7 and z₂ = 0.2 are
positive, so:

```
∂L/∂z₁ = ∂L/∂h₁ × 1 = −0.2422
∂L/∂z₂ = ∂L/∂h₂ × 1 =  0.1615
```

(If z₂ had been negative, ∂L/∂z₂ would be 0, and neuron 2's weights would receive no update from
this example at all. A neuron that is negative for every example never learns again; this is called
a "dead ReLU", and it is one reason smoother activations like GELU became popular.)

### Step 5: the hidden layer's parameters

z₁ = 0.5·x₁ + 0.2·x₂ + 0.1, so its weights' partial derivatives are ∂L/∂z₁ times the matching input:

```
∂L/∂W₁[1,1] = −0.2422 × 1.0 = −0.2422      ∂L/∂W₁[1,2] = −0.2422 × 0.5 = −0.1211
∂L/∂W₁[2,1] =  0.1615 × 1.0 =  0.1615      ∂L/∂W₁[2,2] =  0.1615 × 0.5 =  0.0807
∂L/∂b₁[1]   = −0.2422                       ∂L/∂b₁[2]   =  0.1615
```

You now have all nine partial derivatives — the full gradient — from one forward pass and one
backward pass. The backward pass cost about as much arithmetic as the forward pass (in large
networks it costs roughly twice as much; doc 09 uses this to derive the "6 operations per parameter
per token" rule that doc 01 used).

```mermaid
flowchart RL
    L["Loss 0.5170"] -->|"dL/dz = p - y = -0.4037"| Z["Output sum z"]
    Z -->|"times h: -0.2826, -0.0807"| W2["Output weights"]
    Z -->|"times w2: -0.2422, 0.1615"| H["Hidden outputs h"]
    H -->|"ReLU slope 1"| Z1["Hidden sums z1, z2"]
    Z1 -->|"times x"| W1["Hidden weights"]
```

### Step 6: take one gradient-descent step and check it helped

With a learning rate of 0.5, every parameter moves by −0.5 × its partial derivative:

```
w₂  = (0.6, −0.4)   − 0.5 × (−0.2826, −0.0807) = (0.7413, −0.3596)
b₂  = 0.05          − 0.5 × (−0.4037)           = 0.2519
W₁  = row 1: (0.5, 0.2)  − 0.5 × (−0.2422, −0.1211) = (0.6211, 0.2606)
      row 2: (−0.3, 0.8) − 0.5 × (0.1615, 0.0807)   = (−0.3807, 0.7596)
b₁  = (0.1, 0.1)    − 0.5 × (−0.2422, 0.1615)   = (0.2211, 0.0193)
```

Run the forward pass again with the new parameters and the probability of "billing" rises from
**0.5963 to 0.7244**, and the loss falls from **0.5170 to 0.3225**. One step of learning.

Notice how each parameter moved. The output weight from hidden neuron 1 grew, because neuron 1 was
active and pushing in the right direction. The output weight from neuron 2 (which pushed toward
"not billing") became less negative. Neuron 2's own input weights moved to make it *less* active on
this message. Nobody wrote those decisions; they fell out of the chain rule.

Training a real model is this, repeated: forward pass, loss, backward pass, update — billions of
times, over billions of examples.

---

## Checking the hand calculation with PyTorch

**PyTorch** is the Python library in which most LLM research and much production training is
written [3]. Its central feature, **autograd**, does backpropagation for you: you write only the
forward pass, and it records every operation so it can run the chain rule backwards. Here is the
same network:

```python
import torch

x = torch.tensor([1.0, 0.5])                      # the message's two features
y = torch.tensor(1.0)                             # correct label: billing

W1 = torch.tensor([[0.5, 0.2],
                   [-0.3, 0.8]], requires_grad=True)   # shape (2, 2)
b1 = torch.tensor([0.1, 0.1], requires_grad=True)      # shape (2,)
w2 = torch.tensor([0.6, -0.4], requires_grad=True)     # shape (2,)
b2 = torch.tensor(0.05, requires_grad=True)            # a single number

h = torch.relu(W1 @ x + b1)        # hidden layer
p = torch.sigmoid(w2 @ h + b2)     # probability of "billing"
loss = -(y * torch.log(p) + (1 - y) * torch.log(1 - p))

loss.backward()                    # backpropagation, done for you

print(f"p = {p.item():.4f}, loss = {loss.item():.4f}")
print("dL/dw2 =", w2.grad)
print("dL/db2 =", b2.grad)
print("dL/dW1 =", W1.grad)
print("dL/db1 =", b1.grad)
```

Output:

```
p = 0.5963, loss = 0.5170
dL/dw2 = tensor([-0.2826, -0.0807])
dL/db2 = tensor(-0.4037)
dL/dW1 = tensor([[-0.2422, -0.1211],
        [ 0.1615,  0.0807]])
dL/db1 = tensor([-0.2422,  0.1615])
```

Every number matches the hand calculation. `requires_grad=True` tells PyTorch to track a tensor so
it can compute its gradient; `@` is matrix multiplication; `.grad` holds the partial derivatives
after `backward()`.

---

## Softmax and cross-entropy: choosing among many answers

A yes/no question needs one probability. A language model must choose among 32,000 tokens, and
Mosswood's old message router chose among four queues. For that you need a set of probabilities,
one per option, all positive and adding up to 1.

### Softmax

Let the network's final layer produce one raw score per option. These raw scores are called
**logits**. They can be any number — negative, positive, large. Suppose for "Why was I charged a
late fee on invoice 1042?" the four-way router outputs:

| Queue | Logit |
|---|---|
| billing | 2.1 |
| payroll | 0.4 |
| bank sync | −0.3 |
| login | 1.2 |

**Softmax** turns logits into probabilities in two steps: raise e to the power of each logit (which
makes everything positive and stretches the differences), then divide each result by their sum
(which makes them add up to 1):

```
e^2.1  = 8.1662
e^0.4  = 1.4918
e^−0.3 = 0.7408
e^1.2  = 3.3201
sum    = 13.7189

billing   = 8.1662 ÷ 13.7189 = 0.5952
payroll   = 1.4918 ÷ 13.7189 = 0.1087
bank sync = 0.7408 ÷ 13.7189 = 0.0540
login     = 3.3201 ÷ 13.7189 = 0.2420
```

The four probabilities add up to 1 (up to rounding). The largest logit gets the largest
probability, but not all of it: the gap between 2.1 and 1.2 translated into 59.5% versus 24.2%.
This is exactly the function at step 6 of doc 00's seven steps. In Moss-7B, the final layer produces
32,000 logits and softmax turns them into a probability for every token. Doc 08 shows how dividing
the logits by a number called the **temperature** before softmax makes the distribution sharper or
flatter.

### Cross-entropy

The loss for a multi-way choice is **cross-entropy**: the negative logarithm of the probability
given to the correct option. It is the same idea as binary cross-entropy, generalised to many
options.

- If the correct queue is billing: loss = −ln(0.5952) = **0.519**.
- If the correct queue were login: loss = −ln(0.2420) = **1.419**.
- A network that knows nothing and gives each queue 0.25 scores −ln(0.25) = ln 4 = **1.386** on
  every example. That is your baseline: a trained classifier that does not beat 1.386 has learned
  nothing.

The same baseline idea applies to language models. A model that gave every one of Moss-7B's 32,000
tokens equal probability would have a loss of ln(32,000) = **10.37** on every token. An untrained
Moss-7B starts close to that number, and pretraining (doc 09) is the process of driving it down.

### The gradient of softmax plus cross-entropy

Just as sigmoid plus binary cross-entropy gave the clean signal p − y, softmax plus cross-entropy
gives a clean signal for each logit: **its probability minus 1 for the correct option, and its
probability minus 0 for every other option.** With billing correct:

```
∂L/∂logit(billing)   = 0.5952 − 1 = −0.4048   (push this logit up)
∂L/∂logit(payroll)   = 0.1087 − 0 =  0.1087   (push down)
∂L/∂logit(bank sync) = 0.0540 − 0 =  0.0540   (push down)
∂L/∂logit(login)     = 0.2420 − 0 =  0.2420   (push down, hardest of the wrong ones)
```

The wrong option the model was most tempted by gets pushed down hardest. When an LLM is trained on
the sentence "Your invoice is overdue", this exact calculation runs over all 32,000 tokens at every
position: push up ` overdue`, push down everything else in proportion to how much the model wanted
it.

---

## Batches, epochs and the training loop

### Batches

Computing the gradient from one example at a time gives a noisy direction: one message might pull
the weights one way, the next the opposite way. Computing it from all examples at once gives an
accurate direction but takes far too long per step. The compromise is a **batch** (or mini-batch):
compute the loss on a group of examples, average it, and take one step using the gradient of that
average. This is called **stochastic gradient descent** (SGD), "stochastic" meaning that each step
uses a random sample of the data.

Batches also suit GPUs: processing 50 examples stacked into one matrix costs barely more time than
processing one, for the same reason as the 3,600-token matrix multiply above.

### Epochs

One **epoch** is one complete pass through the training data. Doc 01's fine-tuning of Moss-7B ran
3 epochs over 18,000 conversations. If each batch held 16 conversations (an illustrative choice for
this doc):

```
18,000 ÷ 16 = 1,125 steps per epoch
1,125 × 3   = 3,375 steps in total
```

Each step is one forward pass, one backward pass and one parameter update on 16 conversations.

### The loop, in PyTorch

Here is a complete training loop for a four-way topic classifier on made-up data, using PyTorch's
building blocks:

```python
import torch
from torch import nn

torch.manual_seed(0)
# 1,000 fake messages, each described by 8 features; 4 topics
X = torch.randn(1000, 8)
true_W = torch.randn(8, 4)
labels = (X @ true_W).argmax(dim=1)          # shape (1000,), values 0..3

model = nn.Sequential(
    nn.Linear(8, 16),   # weight shape (16, 8), bias shape (16,)
    nn.ReLU(),
    nn.Linear(16, 4),   # weight shape (4, 16), bias shape (4,)  -> 4 logits
)
loss_fn = nn.CrossEntropyLoss()              # softmax + cross-entropy in one
opt = torch.optim.SGD(model.parameters(), lr=0.1)

for epoch in range(5):
    for start in range(0, 1000, 50):         # batches of 50
        xb, yb = X[start:start+50], labels[start:start+50]
        logits = model(xb)                   # shape (50, 4)
        loss = loss_fn(logits, yb)
        opt.zero_grad()                      # clear last step's gradients
        loss.backward()                      # compute new gradients
        opt.step()                           # w = w - lr * gradient
    print(f"epoch {epoch}: loss {loss.item():.3f}")
```

Output:

```
epoch 0: loss 1.287
epoch 1: loss 1.168
epoch 2: loss 1.014
epoch 3: loss 0.848
epoch 4: loss 0.698
```

The loss starts near the ln 4 = 1.386 baseline and falls as the network learns. `nn.Linear(8, 16)`
is exactly the "matrix multiply plus bias" layer from earlier; `nn.CrossEntropyLoss` applies
softmax and cross-entropy together; `opt.step()` is the gradient-descent update. Every LLM training
script, however large, has these same five lines at its centre: forward, loss, zero the gradients,
backward, step. Doc 19 builds a small GPT with exactly this loop.

Real LLM training replaces plain SGD with an optimiser called **AdamW**, which keeps a running
average of each parameter's recent gradients and of their size, and uses them to give every
parameter its own adaptive step size [4][5]. Those two running averages are the "4 + 4 bytes" of
optimiser state per parameter in doc 01's fine-tuning memory calculation.

---

## Overfitting: why you keep a validation set

A network with enough parameters can memorise its training examples instead of learning the general
pattern. Imagine the billing classifier learning that "any message from the account ending 7781 is
billing" because, by chance, every training example from that account was. It scores perfectly on
the training data and fails on new messages. This is **overfitting**: performance on the training
data keeps improving while performance on new data gets worse.

The defence is to hold back some labelled examples that the network never trains on — a
**validation set** — and measure the loss on it regularly. A typical pattern (illustrative numbers):

| Epoch | Training loss | Validation loss |
|---|---|---|
| 1 | 0.90 | 0.92 |
| 2 | 0.55 | 0.60 |
| 3 | 0.38 | 0.47 |
| 4 | 0.24 | 0.49 |
| 5 | 0.13 | 0.58 |

Up to epoch 3, both fall: the network is learning things that generalise. After epoch 3, training
loss keeps falling but validation loss rises: the network has started memorising. You would keep
the parameters from epoch 3. This is scenario F-03 in doc 11, and it is why Mosswood's 600-question
evaluation set (doc 01) is never used for training — the moment it is, it stops telling you how the
model does on new questions (scenario T-03 in doc 09 is the version of this that happens by
accident).

Common defences against overfitting, each of which appears later: more and more varied data;
fewer training epochs; **dropout**, which randomly switches off a fraction of neurons during each
training step so the network cannot rely on any single one [7]; and, for fine-tuning, training only
a small number of new parameters (LoRA, doc 11).

One surprise for engineers: very large language models overfit much less than their parameter
counts would suggest, because they see each pretraining example only about once. Overfitting
matters most when you fine-tune on a small dataset — exactly the situation in doc 11.

---

## Tensors: the data structure everything is built on

A **tensor** is the general name for a grid of numbers with any number of dimensions. A single
number is a 0-dimensional tensor; a vector is 1-dimensional; a matrix is 2-dimensional; and so on.
Every input, parameter, intermediate result and gradient in a neural network is a tensor, and
reading their shapes is the fastest way to understand a model's code.

The shapes you will see constantly in the rest of the primer:

| Tensor | Shape | Example in Moss-7B |
|---|---|---|
| Token IDs for a batch | (batch, sequence length) | (30, 3,850): 30 conversations of 3,850 tokens |
| Token vectors entering a block | (batch, sequence length, d_model) | (30, 3,850, 4,096) |
| One attention weight matrix | (d_model, d_model) | (4,096, 4,096) |
| Logits at the output | (batch, sequence length, vocabulary) | (30, 3,850, 32,000) |

When you read a model's source code, track the shape of the tensor through each line. If you can
say what shape every line produces, you understand the code.

```mermaid
flowchart LR
    A["Token IDs\n(batch, seq)"] --> B["Embedding lookup\n(batch, seq, 4096)"]
    B --> C["32 blocks\nshape unchanged\n(batch, seq, 4096)"]
    C --> D["Output matrix\n(batch, seq, 32000) logits"]
    D --> E["Softmax\nprobabilities per token"]
```

---

## When you do not need a neural network

Neural networks are the right tool when the rule is hard to write down and you have many labelled
examples. They are the wrong tool when the rule is easy to write down ("invoices over 30 days
overdue get a reminder" is a database query), when you have very few examples, or when every
decision must be explained by an exact, auditable rule. Mosswood's late-fee calculation is ordinary
code, and should stay that way; the assistant only *explains* it, using numbers that ordinary code
computed (doc 15). Using a model where a rule would do adds cost, latency and unpredictability for
nothing.

---

## What to take away

1. **A neuron is a weighted sum plus a bias, passed through an activation function.** Its weights
   and bias are parameters; a model's size is the number of them.
2. **A layer is a matrix multiplication plus a bias.** A (m, n) weight matrix connects n inputs to
   m neurons. Checking shapes is the first step in reading or debugging model code.
3. **Activation functions stop layers from collapsing into one.** ReLU, GELU and sigmoid are the
   ones you will meet; without them, depth adds nothing.
4. **A loss is a single number measuring how wrong the network is.** Cross-entropy, the negative
   log of the probability given to the right answer, punishes confident mistakes hardest.
5. **Gradient descent moves every parameter against its partial derivative**, scaled by the
   learning rate. Too large a learning rate makes training diverge.
6. **Backpropagation is the chain rule applied backwards**, computing every partial derivative in
   one sweep. PyTorch's autograd does it for you, and gives exactly the numbers you get by hand.
7. **Softmax turns logits into probabilities; softmax plus cross-entropy gives the gradient
   "probability minus 1 for the right answer, probability minus 0 for the rest."** An LLM is
   trained with exactly this over 32,000 tokens, starting from a loss near ln(32,000) = 10.37.
8. **Keep a validation set the model never trains on.** When training loss falls and validation
   loss rises, the model is memorising.

Next: [03-tokens-and-tokenization.md](03-tokens-and-tokenization.md), which explains how text
becomes the integer IDs that a network can process — and why that choice affects cost, behaviour
and fairness across languages.

---

## Sources and further reading

**Good first reads for a beginner:** [1] for the clearest visual intuition about gradient descent
and backpropagation, [2] for building backpropagation yourself in a few dozen lines of Python, and
[8] for a free, gentle book that goes one step deeper than this doc.

1. Sanderson, G. (3Blue1Brown). "Neural Networks" video series, chapters 1–4: "But what is a neural
   network?", "Gradient descent, how neural networks learn", "Backpropagation, intuitively" and
   "Backpropagation calculus." https://www.3blue1brown.com/topics/neural-networks
2. Karpathy, A. "The spelled-out intro to neural networks and backpropagation: building
   micrograd." Lecture 1 of "Neural Networks: Zero to Hero." https://karpathy.ai/zero-to-hero.html
3. Paszke, A., et al. (2019). "PyTorch: An Imperative Style, High-Performance Deep Learning
   Library." arXiv:1912.01703. https://arxiv.org/abs/1912.01703 — and the official tutorials at
   https://pytorch.org/tutorials/
4. Kingma, D. P., & Ba, J. (2014). "Adam: A Method for Stochastic Optimization." arXiv:1412.6980.
   https://arxiv.org/abs/1412.6980
5. Loshchilov, I., & Hutter, F. (2017). "Decoupled Weight Decay Regularization." arXiv:1711.05101.
   https://arxiv.org/abs/1711.05101 — the AdamW optimiser.
6. Hendrycks, D., & Gimpel, K. (2016). "Gaussian Error Linear Units (GELUs)." arXiv:1606.08415.
   https://arxiv.org/abs/1606.08415
7. Srivastava, N., Hinton, G., Krizhevsky, A., Sutskever, I., & Salakhutdinov, R. (2014).
   "Dropout: A Simple Way to Prevent Neural Networks from Overfitting." *Journal of Machine Learning
   Research*, 15, 1929–1958. https://jmlr.org/papers/v15/srivastava14a.html
8. Nielsen, M. (2015). *Neural Networks and Deep Learning*. Determination Press. Free online:
   http://neuralnetworksanddeeplearning.com/ — chapter 2 derives backpropagation step by step.
9. Rumelhart, D. E., Hinton, G. E., & Williams, R. J. (1986). "Learning representations by
   back-propagating errors." *Nature*, 323, 533–536. https://doi.org/10.1038/323533a0 — the paper
   that popularised backpropagation for training multi-layer networks.
10. Goodfellow, I., Bengio, Y., & Courville, A. (2016). *Deep Learning*. MIT Press. Free online:
    https://www.deeplearningbook.org/ — chapters 6 (feed-forward networks) and 8 (optimisation) for
    the full mathematical treatment.
11. Prince, S. J. D. (2023). *Understanding Deep Learning*. MIT Press. Free online:
    https://udlbook.github.io/udlbook/ — chapters 3–7 cover this doc's material with excellent
    figures.
