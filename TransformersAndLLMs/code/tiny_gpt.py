"""tiny_gpt.py: a complete character-level GPT, small enough to train on a laptop CPU.

Run:  python tiny_gpt.py
Needs: Python 3.9+ and PyTorch (pip install torch). No downloads.
"""
import math
import random

import torch
import torch.nn as nn
import torch.nn.functional as F

# ---------------------------------------------------------------- settings
SEED = 1337
BLOCK_SIZE = 64      # context window, in characters
BATCH_SIZE = 32      # sequences per training step
N_EMBD = 64          # width of each token's vector (d_model)
N_HEAD = 4           # attention heads per block
N_LAYER = 4          # transformer blocks
DROPOUT = 0.0
LEARNING_RATE = 1e-3
MAX_STEPS = 3000
EVAL_EVERY = 250
EVAL_BATCHES = 20
CAUSAL = True        # exercise: set to False and watch validation loss
USE_POSITION = True  # exercise: set to False and see what the model loses

torch.manual_seed(SEED)
random.seed(SEED)

# ---------------------------------------------------------------- data
def make_corpus(n_sentences=6000):
    """Deterministic, Mosswood-style help-centre sentences."""
    rng = random.Random(SEED)
    things = ["invoice", "bill", "payment", "estimate", "receipt"]
    numbers = [str(n) for n in range(1001, 1100)]
    days = ["3", "7", "10", "14", "21", "30"]
    months = ["January", "March", "June", "September", "November"]
    templates = [
        "Your {t} {n} is due on {d} {m}.",
        "Invoice {n} was paid {d} days late, so a late fee was added.",
        "A late fee is added after {d} days.",
        "You can change late fees under Settings, Invoices, Reminders and fees.",
        "To send {t} {n} again, open it and choose Send.",
        "Payment for {t} {n} was received on {d} {m}.",
        "Reminders are sent {d} days before the due date.",
        "If {t} {n} is overdue, the customer sees a reminder.",
    ]
    lines = []
    for _ in range(n_sentences):
        tpl = rng.choice(templates)
        lines.append(tpl.format(t=rng.choice(things), n=rng.choice(numbers),
                                d=rng.choice(days), m=rng.choice(months)))
    return "\n".join(lines) + "\n"

text = make_corpus()
chars = sorted(set(text))
vocab_size = len(chars)
stoi = {ch: i for i, ch in enumerate(chars)}   # character -> token ID
itos = {i: ch for ch, i in stoi.items()}       # token ID -> character

def encode(s):
    return [stoi[c] for c in s]

def decode(ids):
    return "".join(itos[i] for i in ids)

data = torch.tensor(encode(text), dtype=torch.long)
split = int(0.9 * len(data))
train_data, val_data = data[:split], data[split:]

def get_batch(which):
    source = train_data if which == "train" else val_data
    starts = torch.randint(len(source) - BLOCK_SIZE - 1, (BATCH_SIZE,))
    x = torch.stack([source[s:s + BLOCK_SIZE] for s in starts])
    y = torch.stack([source[s + 1:s + BLOCK_SIZE + 1] for s in starts])
    return x, y   # y is x shifted left by one: the "next character" at every position

# ---------------------------------------------------------------- model
class CausalSelfAttention(nn.Module):
    def __init__(self):
        super().__init__()
        self.qkv = nn.Linear(N_EMBD, 3 * N_EMBD)   # queries, keys, values in one matrix
        self.proj = nn.Linear(N_EMBD, N_EMBD)      # combines the heads' outputs
        mask = torch.tril(torch.ones(BLOCK_SIZE, BLOCK_SIZE))
        self.register_buffer("mask", mask.view(1, 1, BLOCK_SIZE, BLOCK_SIZE))

    def forward(self, x):
        B, T, C = x.shape                          # batch, time (positions), channels
        q, k, v = self.qkv(x).split(N_EMBD, dim=2)
        hs = C // N_HEAD                           # head size
        q = q.view(B, T, N_HEAD, hs).transpose(1, 2)   # (B, heads, T, hs)
        k = k.view(B, T, N_HEAD, hs).transpose(1, 2)
        v = v.view(B, T, N_HEAD, hs).transpose(1, 2)
        att = (q @ k.transpose(-2, -1)) / math.sqrt(hs)   # (B, heads, T, T) scores
        if CAUSAL:
            att = att.masked_fill(self.mask[:, :, :T, :T] == 0, float("-inf"))
        att = F.softmax(att, dim=-1)               # each row now sums to 1
        y = att @ v                                # weighted average of values
        y = y.transpose(1, 2).contiguous().view(B, T, C)   # glue heads back together
        return self.proj(y)

class FeedForward(nn.Module):
    def __init__(self):
        super().__init__()
        self.net = nn.Sequential(
            nn.Linear(N_EMBD, 4 * N_EMBD), nn.GELU(),
            nn.Linear(4 * N_EMBD, N_EMBD), nn.Dropout(DROPOUT))

    def forward(self, x):
        return self.net(x)

class Block(nn.Module):
    def __init__(self):
        super().__init__()
        self.ln1 = nn.LayerNorm(N_EMBD)
        self.attn = CausalSelfAttention()
        self.ln2 = nn.LayerNorm(N_EMBD)
        self.ffwd = FeedForward()

    def forward(self, x):
        x = x + self.attn(self.ln1(x))   # pre-norm, then residual add
        x = x + self.ffwd(self.ln2(x))
        return x

class TinyGPT(nn.Module):
    def __init__(self):
        super().__init__()
        self.tok_emb = nn.Embedding(vocab_size, N_EMBD)
        self.pos_emb = nn.Embedding(BLOCK_SIZE, N_EMBD)
        self.blocks = nn.Sequential(*[Block() for _ in range(N_LAYER)])
        self.ln_f = nn.LayerNorm(N_EMBD)
        self.head = nn.Linear(N_EMBD, vocab_size)

    def forward(self, idx, targets=None):
        B, T = idx.shape
        x = self.tok_emb(idx)                                    # (B, T, C)
        if USE_POSITION:
            x = x + self.pos_emb(torch.arange(T, device=idx.device))
        x = self.blocks(x)
        logits = self.head(self.ln_f(x))                         # (B, T, vocab)
        loss = None
        if targets is not None:
            loss = F.cross_entropy(logits.view(B * T, -1), targets.view(B * T))
        return logits, loss

    @torch.no_grad()
    def generate(self, idx, max_new_tokens, temperature=1.0, top_k=None):
        for _ in range(max_new_tokens):
            context = idx[:, -BLOCK_SIZE:]                       # crop to the window
            logits, _ = self(context)
            logits = logits[:, -1, :] / temperature              # last position only
            if top_k is not None:
                kth = torch.topk(logits, top_k).values[:, -1, None]
                logits[logits < kth] = float("-inf")
            probs = F.softmax(logits, dim=-1)
            next_id = torch.multinomial(probs, num_samples=1)    # draw one token
            idx = torch.cat([idx, next_id], dim=1)               # append and loop
        return idx

# ---------------------------------------------------------------- training
@torch.no_grad()
def estimate_loss(model):
    model.eval()
    out = {}
    for which in ("train", "val"):
        losses = [model(*get_batch(which))[1].item() for _ in range(EVAL_BATCHES)]
        out[which] = sum(losses) / len(losses)
    model.train()
    return out

def main():
    model = TinyGPT()
    n_params = sum(p.numel() for p in model.parameters())
    print(f"characters in corpus: {len(text):,}   vocabulary: {vocab_size}")
    print(f"parameters: {n_params:,}   ln(vocab) = {math.log(vocab_size):.3f}")
    optimizer = torch.optim.AdamW(model.parameters(), lr=LEARNING_RATE)
    for step in range(MAX_STEPS + 1):
        if step % EVAL_EVERY == 0:
            losses = estimate_loss(model)
            print(f"step {step:5d}   train loss {losses['train']:.3f}   val loss {losses['val']:.3f}")
        if step == MAX_STEPS:
            break
        x, y = get_batch("train")
        _, loss = model(x, y)
        optimizer.zero_grad(set_to_none=True)
        loss.backward()
        optimizer.step()
    prompt = torch.tensor([encode("Invoice 10")], dtype=torch.long)
    for temperature in (0.5, 1.0, 1.5):
        out = model.generate(prompt, 160, temperature=temperature, top_k=None)
        print(f"\n--- temperature {temperature} ---\n{decode(out[0].tolist())}")

if __name__ == "__main__":
    main()
