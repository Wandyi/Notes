# Tools, Agents and the Model Context Protocol

This doc teaches how a language model, which can only produce text, comes to "look up an invoice" or
"open a support ticket". You will see that the model never runs anything itself: it writes a
structured request, and ordinary code you control decides whether to run it. From that one idea the
doc builds up the **tool loop** that Mosswood Assist runs on every turn, explains the ReAct pattern,
separates **workflows** (where your code decides the steps) from **agents** (where the model decides),
introduces the **Model Context Protocol** that standardises how tools are connected, and covers the
engineering that keeps side effects safe: read-only tools, idempotency keys, human approval, loop
limits and budgets. It ends with the cases where an agent is the wrong design, and four ways tool use
fails in production.

All examples come from Mosswood (doc 01). The running example is the café owner's question from doc
00: "Why was I charged a late fee on invoice 1042?" The answer the customer saw — due 3 November, paid
19 November, 16 days late, a 1.5% fee after a 14-day grace period, $12.60 on an $840.00 balance — is
built step by step in this doc.

---

## Why retrieval is not enough for this question

Doc 14 showed how to find the right *help article*. The late-fee article says the rule: 1.5% after
14 days. It cannot say when invoice 1042 was due, when this café paid it, or what this account's
late-fee setting is. Those facts are:

- **Private** — they belong to one customer.
- **Live** — the invoice could have been paid five minutes ago.
- **Structured** — they sit in Mosswood's database as rows and fields, not as prose.

The model cannot know any of them from training (doc 09), and they are not in the help centre.

### Naive attempt 1: put the customer's whole account in the prompt

Could you load all of the café's data into every prompt? Count it. The café has used Mosswood for
three years and has about 600 invoices; written out as text, each invoice with its line items and
payment record takes roughly 150 tokens (both numbers introduced here):

```
600 invoices × 150 tokens = 90,000 tokens
90,000 ÷ 4,096 ≈ 22 context windows
```

Invoices alone are 22 times Moss-7B's whole context window, before payments, expenses and settings.
Even on a model with a huge window, you would pay to send 90,000 tokens on every call to answer a
question about one invoice. This is the same problem doc 14 solved for documents: you need to fetch
just the relevant piece.

### Naive attempt 2: let the model write database queries

Could you let the model write SQL and run it? It would work in a demo. In production, a model that
writes arbitrary queries can read other customers' rows if it gets a `WHERE` clause wrong, can run a
query that scans a whole table at peak hour, and can be talked into writing a `DELETE` by a cleverly
worded message (doc 17). You would be handing your database to a component whose outputs are
probabilistic (doc 08).

### The approach that works: a few narrow functions

Instead, you write a small number of ordinary functions, each doing one safe, well-defined thing,
and let the model ask for them by name. Mosswood's four tools, from doc 01, are all read-only:

| Tool | What it returns |
|---|---|
| `get_invoice` | One invoice's dates, amounts, status and fees |
| `list_payments` | Payments received in a date range |
| `explain_charge` | How one charge on the customer's bill was calculated |
| `get_account_settings` | The account's invoice, reminder and fee settings |

Every one of them checks, in your code, that the requested record belongs to the logged-in customer.
The model chooses *which* function and *which arguments*; your code decides what is allowed.

---

## How a model "calls" a function

### The model only writes text

A language model cannot execute code, open a network connection or read a database. It produces one
token at a time (doc 00). So "calling a function" must mean something narrower: **the model writes a
piece of structured text that says which function it wants and with what arguments, and stops.**
Your program — the **orchestrator** — reads that text, decides whether to run the function, runs it,
and sends the result back to the model as a new message. Then the model continues.

```mermaid
flowchart LR
    M["Model writes:\nI want get_invoice\nwith invoice_number 1042"] --> O["Orchestrator\nyour code"]
    O --> CHK{"Allowed?\nBelongs to this\ncustomer?"}
    CHK -->|"yes"| RUN["Run the function\nagainst the database"]
    CHK -->|"no"| ERR["Return an error\nmessage instead"]
    RUN --> RES["Send the result back\nas a tool message"]
    ERR --> RES
    RES --> M2["Model continues\nwith the result\nin its context"]
```

### Telling the model which tools exist

The model can only ask for tools it knows about, so every request includes a description of each
tool. The standard format is a name, a plain-language description, and a **JSON Schema** for the
arguments [13]. JSON Schema is a standard way to describe the shape of a JSON object: which fields
exist, their types, and which are required. Here is Mosswood's `get_invoice`:

```json
{
  "name": "get_invoice",
  "description": "Look up one of the current customer's invoices by its invoice number. Returns the due date, payment date, amounts, status, and any late fee. Use this whenever the customer refers to a specific invoice number. Do not guess invoice numbers; if the customer has not given one, ask, or use list_invoices.",
  "input_schema": {
    "type": "object",
    "properties": {
      "invoice_number": {
        "type": "string",
        "description": "The invoice number exactly as the customer wrote it, for example \"1042\"."
      }
    },
    "required": ["invoice_number"]
  }
}
```

The description is not documentation for humans; it is part of the prompt, and it is how the model
decides when to use the tool. "Use this whenever the customer refers to a specific invoice number" and
"Do not guess invoice numbers" are instructions to the model.

These descriptions take up room. Mosswood's four tool descriptions take about 320 tokens of the
900-token system prompt in doc 01 (doc 13 breaks the system prompt down) — about 80 tokens per tool. That number comes
back in scenario A-04.

### How the model learned to do this

A base model trained only on web text (doc 09) does not reliably produce tool requests in a precise
format. Model providers teach it during post-training (doc 10), using many examples of conversations
in which the assistant emits a tool request, receives a result, and uses it. The request is wrapped
in special tokens defined by the model's **chat template** (doc 03 and doc 10), so that the
orchestrator can find it unambiguously. Research showed early on that models can learn when and how
to call tools such as a calculator or a search engine [2], and that fine-tuning on large collections
of real API descriptions makes models much better at choosing and calling unfamiliar APIs [3][4].
Many serving systems also use **constrained decoding** (doc 08) to guarantee that the arguments are
valid JSON matching the schema.

You do not need to know the special tokens to use tools through an API: providers expose tool calls
as structured fields in their responses [12]. But knowing they exist explains why a fine-tune that
uses the wrong chat template can break tool calling entirely (scenario L-04 in doc 10).

---

## Invoice 1042, message by message

Here is the complete exchange for the café owner's question, as the orchestrator sees it. The
conversation is a list of messages with roles: `system` (Mosswood's instructions), `user` (the
customer), `assistant` (the model) and `tool` (results from Mosswood's code).

**Model call 1.** The orchestrator sends the system prompt (including the four tool descriptions),
any retrieved help-centre excerpts (doc 14), and the customer's message:

```
user: Why was I charged a late fee on invoice 1042?
```

The model does not answer yet. It writes a tool request and stops:

```
assistant → tool request: get_invoice({"invoice_number": "1042"})
```

The orchestrator checks that invoice 1042 belongs to this café, runs the query, and appends the
result:

```json
tool (get_invoice):
{
  "invoice_number": "1042",
  "status": "paid",
  "due_date": "2026-11-03",
  "paid_date": "2026-11-19",
  "balance_before_fee": "840.00",
  "late_fee": "12.60",
  "currency": "USD"
}
```

**Model call 2.** The orchestrator sends everything again, now with the request and the result
added. The model sees a fee of $12.60 but not the rule that produced it, so it asks for the settings:

```
assistant → tool request: get_account_settings({})
```

```json
tool (get_account_settings):
{
  "late_fee_enabled": true,
  "late_fee_percent": "1.5",
  "grace_period_days": 14,
  "settings_path": "Settings → Invoices → Reminders and fees"
}
```

**Model call 3.** With both results in its context, the model writes the answer the customer saw in
doc 00:

```
Invoice 1042 was due on 3 November and was paid on 19 November, 16 days late.
Your account's payment terms add a 1.5% late fee after 14 days, so a fee of
$12.60 was added to the $840.00 balance. You can change your late-fee settings
under Settings → Invoices → Reminders and fees.
```

Every fact in the answer can be traced to a tool result: 19 − 3 = 16 days, which is more than the 14
grace days, and 1.5% × $840.00 = $12.60. The model did the comparison and the arithmetic in text;
the facts came from Mosswood's database. (For arithmetic that matters more, such as a payroll total,
you would have a tool compute it rather than trust the model's arithmetic; doc 16 explains why.)

```mermaid
sequenceDiagram
    participant C as Customer
    participant O as Orchestrator
    participant M as Moss-7B
    participant DB as Mosswood database
    C->>O: Why was I charged a late fee on invoice 1042?
    O->>M: Call 1 - system prompt, tools, question
    M-->>O: Tool request get_invoice 1042
    O->>DB: Check ownership, read invoice 1042
    DB-->>O: Due 3 Nov, paid 19 Nov, fee 12.60
    O->>M: Call 2 - everything so far plus invoice result
    M-->>O: Tool request get_account_settings
    O->>DB: Read account settings
    DB-->>O: 1.5 percent after 14 grace days
    O->>M: Call 3 - everything so far plus settings result
    M-->>O: Final answer text
    O->>C: Invoice 1042 was due on 3 November ...
```

### Parallel tool calls save a round trip

Notice that the model needed both results and could have known that from the start. Most current
models can request **several tools in one turn** [12]. If call 1 had requested `get_invoice` and
`get_account_settings` together, the orchestrator would run both at once and the answer would come
from call 2 instead of call 3 — one fewer full model call, which saves both latency and tokens.
Mosswood's system prompt encourages this: "If you need several independent lookups, request them
together."

---

## The tool loop, and where "1.6 calls per turn" comes from

The orchestrator's logic fits in a few lines. This is simplified Python; real code adds logging,
error handling and timeouts.

```python
MAX_MODEL_CALLS_PER_TURN = 4

def handle_turn(conversation, customer):
    for call_number in range(MAX_MODEL_CALLS_PER_TURN):
        reply = model.generate(system=SYSTEM_PROMPT, tools=TOOLS,
                               messages=conversation)
        conversation.append(reply)

        if not reply.tool_requests:          # the model wrote a final answer
            return reply.text

        for request in reply.tool_requests:  # may be several, run them all
            result = run_tool_safely(request, customer)   # ownership checks inside
            conversation.append(tool_message(request.id, result))

    # The model kept asking for tools: stop and hand off rather than loop forever.
    return handoff_to_human(conversation, reason="tool loop limit reached")
```

Three properties of this loop matter.

1. **The loop is yours.** The model proposes; your code disposes. Every tool request passes through
   `run_tool_safely`, where you enforce ownership, validate arguments and refuse anything not on the
   list.
2. **The loop is bounded.** `MAX_MODEL_CALLS_PER_TURN` guarantees a turn ends. Without it, a model
   that keeps asking for tools runs until something else breaks (scenario A-01).
3. **Every iteration resends everything.** Each model call carries the full prompt plus all earlier
   requests and results. A turn with three calls pays for the prompt three times.

Doc 01 measured **1.6 model calls per turn**. Here is how that average arises from Mosswood's traffic
mix (the breakdown is introduced here):

| Kind of turn | Share of turns | Model calls |
|---|---|---|
| Answered directly from help articles, no tool | 50% | 1 |
| One round of tool requests, then the answer | 40% | 2 |
| Two rounds of tool requests, then the answer | 10% | 3 |

```
0.50 × 1 + 0.40 × 2 + 0.10 × 3 = 0.50 + 0.80 + 0.30 = 1.6 calls per turn
```

Because each call resends the prompt, the average input per *turn* is:

```
1.6 × 3,600 input tokens = 5,760 input tokens per turn
```

That is why parallel tool requests and prompt caching (doc 13) matter: removing one round of tool
calls removes a full 3,600-token prompt from the bill.

---

## ReAct: letting the model reason between actions

In the invoice example, the model's "reasoning" — I have the fee but not the rule, so I need the
settings — happened silently inside the model. **ReAct**, short for "reasoning and acting", makes that
reasoning explicit [1]. The model is prompted to alternate between a written **thought**, an
**action** (a tool request) and the **observation** (the tool result):

```
Thought: The customer asks about a late fee on invoice 1042. I need the invoice's
         dates and fee.
Action: get_invoice({"invoice_number": "1042"})
Observation: due 2026-11-03, paid 2026-11-19, late_fee 12.60, balance 840.00
Thought: Paid 16 days after the due date. I need the account's grace period and
         fee rate to explain why a fee applied.
Action: get_account_settings({})
Observation: late_fee_percent 1.5, grace_period_days 14
Thought: 16 > 14, and 1.5% of 840.00 is 12.60. I can answer.
Answer: Invoice 1042 was due on 3 November ...
```

Yao and colleagues found that interleaving thoughts with actions made models better at multi-step
tasks than either reasoning alone or acting alone, because each thought can react to the latest
observation and plan the next step [1]. It is closely related to chain-of-thought prompting (doc 13).
Later work added a reflection step, in which the model reviews a failed attempt in writing and tries
again with that note in its context [6].

Modern models trained for tool use (doc 10) and reasoning models (doc 18) do much of this internally,
so you rarely write "Thought:" prompts by hand anymore. The idea remains useful for debugging: when a
tool-using system misbehaves, asking the model to write its reasoning before each action often shows
you exactly where its plan went wrong.

---

## Workflows and agents: who decides the steps

The word "agent" is used loosely. A useful distinction, from Anthropic's guide to building agentic
systems [7]:

- A **workflow** is a system in which LLM calls and tools are arranged along paths that **your code
  defines**. The model fills in steps; it does not choose them.
- An **agent** is a system in which **the model decides** which steps to take, which tools to use,
  and when it is finished, in a loop, based on what it observes.

Both are built from the same block: a model that can retrieve information, call tools and keep some
memory — what that guide calls the *augmented LLM*. Mosswood Assist's tool loop is a small, tightly
bounded agent: the model chooses among four read-only tools for at most four calls. Everything around
it — the router, retrieval, the human handoff — is workflow.

### Five workflow patterns, with Mosswood examples

1. **Prompt chaining.** Break a task into fixed steps, each an LLM call that works on the previous
   step's output, with checks in between. *Mosswood:* draft an answer in English → check that every
   number appears in a cited excerpt or tool result → translate to Spanish if the customer wrote in
   Spanish.
2. **Routing.** Classify the input, then send it to a specialised path. *Mosswood:* the router in doc
   01 that sends routine questions to Moss-7B and hard ones to the frontier model; a second router
   that sends payroll questions to a payroll-specific prompt.
3. **Parallelisation.** Run several LLM calls at once, either on different parts of the task
   (sectioning) or on the same task several times to compare (voting). *Mosswood:* while the main
   answer is generated, a separate small model checks the customer's message for prompt-injection
   attempts (doc 17).
4. **Orchestrator–workers.** One LLM call breaks a task into subtasks that cannot be known in
   advance, hands them to worker calls, and combines the results. *Mosswood:* "Why doesn't my bank
   balance match Ledger for October?" — the orchestrator decides which accounts and date ranges to
   examine; workers examine each.
5. **Evaluator–optimiser.** One call produces an answer; another critiques it against criteria; the
   first revises. *Mosswood:* replies that mention money are checked by an evaluator prompt against
   Mosswood's policy ("never promise a refund") and revised if they fail.

```mermaid
flowchart TD
    Q["Customer message"] --> RT{"Router\nworkflow"}
    RT -->|"routine"| LOOP["Bounded tool loop\nMoss-7B, up to 4 calls\nsmall agent"]
    RT -->|"hard"| LOOP2["Bounded tool loop\nfrontier model"]
    LOOP --> EV{"Evaluator:\nnumbers cited,\npolicy respected?"}
    LOOP2 --> EV
    EV -->|"pass"| OUT["Send the answer"]
    EV -->|"fail"| REV["Revise once,\nthen hand off\nif it fails again"]
```

### Why most production systems are mostly workflow

Every decision you hand to the model is a decision that is made probabilistically (doc 08) and must
be evaluated statistically (doc 16). Errors also compound across steps. If each step of an agent's
plan is right 95% of the time and the steps are independent, a ten-step task succeeds only:

```
0.95 ^ 10 ≈ 0.599  →  about 60% of the time
```

Raising each step to 99% gives 0.99 ^ 10 ≈ 0.904 — still one failure in ten. Benchmarks that test
agents on realistic multi-turn tasks with tools and simulated users, such as τ-bench, show large gaps
between single-attempt success and reliable success across repeated attempts [10]; benchmarks of
coding agents on real software issues show similar difficulty [9]. Agents earn their place when the
steps genuinely cannot be known in advance. When they can, write the steps in code.

The [LangChain primer](../LangChain/primer/README.md) shows how orchestration libraries implement
these loops and graphs, and the [support-agent topology study](../AISystemDesign/SupportAgent/)
compares supervisor and swarm designs for multi-agent support systems in depth.

---

## The Model Context Protocol: a standard plug for tools

### The problem it solves

Every AI application that wants to use tools needs code connecting it to each data source. If there
are M applications (a chat app, a coding assistant, Mosswood Assist) and N systems (a database, a
ticketing system, a file store), building each connection separately takes M × N integrations. The
same database connector is rewritten many times, slightly differently.

The **Model Context Protocol** (MCP), introduced by Anthropic in November 2024 as an open standard
[8], defines one way for applications to discover and use tools and data. Write a connector once as an
MCP server, and any application that speaks MCP can use it: M + N pieces instead of M × N.

### The parts MCP standardises

The specification [11] names three roles:

- A **host** is the application the user interacts with — a desktop chat app, an IDE, or Mosswood's
  orchestrator.
- A **client** lives inside the host and holds a connection to one server.
- A **server** is a program that exposes capabilities from one system — for example, a Mosswood
  server exposing a customer's invoices.

And three main kinds of capability a server can offer:

- **Tools** — functions the model can ask to call, described by name, description and JSON Schema,
  exactly like `get_invoice` above.
- **Resources** — data the application can read and supply as context, such as a file or a record,
  identified by a URI.
- **Prompts** — reusable prompt templates the user can invoke, such as "summarise this month's
  overdue invoices".

Messages between client and server use JSON-RPC 2.0, a simple standard for remote procedure calls
encoded as JSON [14], carried either over a local process's standard input and output or over HTTP.
The host discovers a server's tools by asking for a list, and calls one by name with arguments.

```mermaid
flowchart LR
    subgraph H["Host: an AI application"]
        LLM["Model"]
        C1["MCP client"]
        C2["MCP client"]
    end
    C1 <-->|"JSON-RPC"| S1["MCP server:\nMosswood invoices"]
    C2 <-->|"JSON-RPC"| S2["MCP server:\nfile storage"]
    S1 --> DB["Mosswood database"]
    S2 --> FS["Files"]
    LLM <--> C1
    LLM <--> C2
```

### What MCP does not do for you

MCP standardises the *plug*. It does not make a tool safe. Whoever writes the server still decides
what each tool may read and change, how users are authenticated and authorised, and what happens on
retries. A widely shared MCP server that exposes "run any SQL query" is exactly as dangerous as naive
attempt 2 above. And a tool's description, written by the server's author, goes straight into the
model's prompt — so connecting an untrusted server is a prompt-injection risk (doc 17).

**When Mosswood would use it:** Mosswood's own assistant has four tools in one codebase and gains
little from a protocol. But Mosswood is considering publishing an MCP server so that customers can
ask *their own* AI assistants about their books. There, a standard plug is exactly the point.

---

## Side effects: the tools that change things

### Why Mosswood's tools are read-only

A read-only tool that is called wrongly wastes a few hundred milliseconds. A tool that *changes*
something — issues a refund, waives a fee, sends an email — can do damage that cannot be undone, and
the model's decision to call it is a probabilistic choice.

Count what that means. Suppose Mosswood gave the model an `issue_refund` tool, customers asked for a
refund in 2% of the 210,000 daily turns, and the model was wrong just 1% of the time (hypothetical
numbers, introduced here):

```
210,000 turns × 2% = 4,200 refund decisions per day
4,200 × 1% = 42 wrong refunds per day
```

Forty-two wrong refunds every day, from a model that is "99% accurate". This is why Mosswood's data
tools are read-only and refunds go to people (doc 01).

### Pattern: propose, then approve

When a model *should* help with an action, split it in two. The model calls a tool that only creates
a **proposal** — "refund $12.60 on invoice 1042, reason: customer was not sent a reminder" — which
appears in a human agent's queue. The person checks it and clicks approve; only then does ordinary
code issue the refund. The model saves the agent the work of gathering facts; a person keeps the
decision. Doc 17 calls the failure to do this **excessive agency**.

Mosswood's one tool with a side effect works this way. Alongside the four read-only tools from doc
01, the model can call `request_human_agent` (introduced here), which the orchestrator also calls
itself when the tool loop limit is reached. It creates a handoff ticket in the support queue with a summary of the conversation. It changes nothing
in the customer's books, but it does create a record and send the customer a confirmation email —
which is enough to cause trouble if it runs twice (scenario A-03).

### Pattern: idempotency keys

Networks fail and code retries. If the orchestrator sends "create a ticket", the request succeeds,
and the reply is lost, the orchestrator cannot tell whether the ticket exists. Retrying blindly
creates a second one.

An **idempotency key** fixes this. The orchestrator attaches a unique key to each side-effecting
request — the model's tool-request ID is a natural choice, since it is unique per request. The
server stores the key with the result. If the same key arrives again, the server returns the stored
result instead of acting again. An operation that has the same effect whether it runs once or several
times is called **idempotent**, and this makes a non-idempotent operation behave like one.

```python
def request_human_agent(conversation_id, summary, idempotency_key):
    existing = tickets.find_by_key(idempotency_key)
    if existing:
        return existing                      # retry: return the first result, do nothing new
    ticket = tickets.create(conversation_id, summary, key=idempotency_key)
    email.send_confirmation(ticket)
    return ticket
```

---

## Limits and budgets: keeping a loop from running away

A tool loop needs the same protections as any other loop that talks to the network, plus some
specific to language models.

1. **A maximum number of model calls per turn.** Mosswood uses 4. When it is reached, hand off to a
   human rather than failing silently.
2. **A deadline per tool and per turn.** Each tool call gets a timeout; the whole turn gets a total
   deadline so that the customer is not left waiting.
3. **A size limit on tool results.** Doc 01 budgets 300 tokens for tool results on average and leaves
   only 246 tokens of headroom in the 4,096-token window. A `list_payments` call that returns 400
   payments could exceed the whole window by itself. Mosswood's tools return at most 20 records, sorted
   by relevance or date, with a note such as "showing 20 of 412 payments; ask for a narrower date
   range" — text the model can act on.
4. **Clear error messages.** A tool that fails should return a sentence the model can use: "No invoice
   1043 exists for this customer. Their most recent invoices are 1040, 1041, 1042." That turns a dead
   end into a next step.
5. **A token and cost budget per conversation.** It protects against both runaway loops and abusive
   users (doc 17, scenario X-04).

---

## When an agent is the wrong design

Reach for a fixed workflow, or for one model call with good context, instead of an agent when:

- **The steps are known.** "Look up the invoice, look up the settings, explain the fee" is three known
  steps. Code them, and you get predictable latency, cost and behaviour.
- **You need an audit trail of why something happened.** A workflow can log which branch ran and
  why; an agent's choices can only be explained after the fact from its transcript.
- **Latency is tight.** Each extra model call adds a full round trip, typically hundreds of
  milliseconds to seconds.
- **One well-built prompt already works.** If retrieval plus one call answers 95% of questions on
  your evaluation set, a multi-step agent adds cost and failure points for the remaining 5%, which
  might be better handed to a person.
- **The actions are high-stakes.** If a wrong step is expensive, keep a human in the decision.

Agents are the right design when the path genuinely depends on what is discovered along the way and
cannot be listed in advance — investigating a reconciliation mismatch, debugging code, researching an
open question — and when errors are cheap to detect and undo. Lilian Weng's overview of agent
components (planning, memory, tool use) is a good map of the design space [5].

---

## Failure scenarios

### A-01 · The agent calls the same tool over and over

**What you see.** A customer asks "Did the Henderson payment come in?" and waits 20 seconds before
being handed to a human. The trace shows `list_payments` called four times with identical arguments,
then the loop limit.

**Mechanism.** The tool returned an empty list with no explanation, because the payment was recorded
under "Henderson & Co." and the tool matched names exactly. To the model, an empty result after
asking about a payment the customer says exists looks like something went wrong, and the most likely
next action — given everything in its context — is to ask again. Nothing in the context changed
between calls, so the model's choice did not change either.

**Confirm it.** In the turn's trace, count consecutive tool requests with identical name and
arguments. Look at what the tool returned each time: an empty result or a vague error with no
suggested next step is the usual cause.

**Recover.** The loop limit already stopped the turn and handed off. Fix the specific tool behaviour
— here, use partial name matching.

**Prevent.** Make tools return explanatory results ("No payments from a payer named 'Henderson'
between 1 and 30 November. Payers with similar names: Henderson & Co."). Have the orchestrator detect
an identical repeated request and, instead of running it, return a message telling the model it
already has that result. Keep the loop limit, and alert on how often it is reached.

### A-02 · The model invents a tool argument

**What you see.** A customer writes "Why is my last invoice so high?" The assistant explains in detail
the charges on invoice 1043. The customer's last invoice is 1042; invoice 1043 does not exist — or,
worse, exists and belongs to another customer.

**Mechanism.** The model had no invoice number in its context, but the tool schema requires one. The
most likely continuation of "call `get_invoice` with an invoice number" after seeing "1042" earlier in
a different conversation turn, or after seeing sequential numbers elsewhere, is a plausible number.
This is hallucination (doc 16) appearing inside a tool argument instead of inside prose.

**Confirm it.** For every tool argument that is an identifier, check whether that exact value appears
anywhere earlier in the conversation or in a previous tool result. An identifier that appears nowhere
was invented.

**Recover.** Correct the answer with the customer, and check whether any data from another customer
was returned (if so, treat it as scenario X-03 in doc 17).

**Prevent.** Give the model a way to find the identifier instead of guessing it: a `list_invoices`
tool sorted by date, so "my last invoice" becomes a lookup. State in the tool description "Do not
guess invoice numbers". Enforce ownership in `run_tool_safely` so a guessed identifier from another
customer returns "not found". Add "my last invoice"-style questions to the evaluation set and check
the tool arguments, not just the final text.

### A-03 · A side effect runs twice after a retry

**What you see.** A customer receives two "A support agent will contact you" emails, and two agents
pick up two copies of the same handoff ticket.

**Mechanism.** `request_human_agent` took 12 seconds during a slow period in the ticketing system;
the orchestrator's timeout was 10 seconds. The orchestrator treated the call as failed and retried,
but the first call had in fact succeeded. The retry created a second ticket and sent a second email.
The model did nothing wrong; this is an ordinary distributed-systems bug that tool use makes more
common, because every tool call is a network call that may be retried.

**Confirm it.** Find tickets with the same conversation ID created within seconds of each other, and
match them to retry entries in the orchestrator's logs.

**Recover.** Merge the duplicate tickets and send the customer a single correction if needed.

**Prevent.** Attach an idempotency key (the tool-request ID) to every side-effecting call and
deduplicate on the server, as shown above. Set timeouts from measured latency of the downstream
system, and make "unknown outcome" a distinct state that is resolved by checking, not by retrying
blindly.

### A-04 · With too many tools, the agent picks the wrong one

**What you see.** After a product team proposes exposing 60 functions from Mosswood's internal API as
tools (introduced here), the prototype either fails outright on Moss-7B or, on the frontier model,
starts calling `get_invoice_summary` when it needs `get_invoice`, and `list_payments_v2` when only
`list_payments` returns refunds.

**Mechanism.** Two separate problems. **Space:** at about 80 tokens per tool description,

```
60 tools × 80 tokens = 4,800 tokens
```

which is more than Moss-7B's entire 4,096-token context window before the customer has said anything.
**Choice:** even with room, the model must pick among many similar names and overlapping
descriptions. Each extra near-duplicate tool is another plausible wrong answer, and selecting among
many tools is a known weak point that benchmarks with thousands of APIs were built to study [4].

**Confirm it.** Count the tokens taken by tool descriptions in the prompt. In your evaluation set,
record the tool the model chose against the tool it should have chosen, and look for confusion
between similarly named tools.

**Recover.** Remove duplicate and rarely needed tools; merge overlapping ones.

**Prevent.** Design tools for the model, not by mirroring an internal API: few tools, each with a
distinct purpose, a clear name and a description that says when to use it and when not to. If you
truly need many, select a handful per request — for example, by retrieving tool descriptions the same
way doc 14 retrieves chunks, or by routing to a specialised prompt with its own small tool set.

---

## What to take away

1. **A model never runs a tool.** It writes a structured request; your orchestrator decides whether
   to run it, runs it, and returns the result as a message. All safety lives in your code.
2. **Tool descriptions are prompt text.** They take tokens — about 80 each at Mosswood — and their
   wording is how the model decides when to call them.
3. **Invoice 1042's answer came from two tool results and the model's arithmetic**: 16 days late, more
   than 14 grace days, 1.5% of $840.00 = $12.60. Requesting both tools at once saves a full model
   call.
4. **The tool loop must be bounded.** Mosswood allows 4 calls per turn; its 1.6-calls-per-turn average
   comes from 50% of turns using no tool, 40% one round and 10% two rounds.
5. **Workflows put your code in charge of the steps; agents put the model in charge.** Errors compound
   across agent steps (0.95¹⁰ ≈ 0.60), so prefer workflows when the steps are known.
6. **MCP standardises how tools are connected, not whether they are safe.** Authorisation, side
   effects and trust in third-party servers remain your job.
7. **Keep side effects behind people and idempotency keys.** A 1% error rate on 4,200 daily refund
   decisions is 42 wrong refunds a day; propose-then-approve and idempotent retries prevent both kinds
   of damage.

Next: [16-evaluation-and-hallucination.md](16-evaluation-and-hallucination.md), which explains how to
measure whether answers like the one for invoice 1042 are actually right — and what to do about the
ones that are fluent, confident and wrong.

---

## Sources and further reading

**Good first reads for a beginner:** [7] for a practical, example-driven guide to workflows and
agents, [12] for how tool calling looks through a real API, and [5] for an overview of agent
components.

1. Yao, S., Zhao, J., Yu, D., Du, N., Shafran, I., Narasimhan, K., & Cao, Y. (2022). "ReAct:
   Synergizing Reasoning and Acting in Language Models." arXiv:2210.03629.
   https://arxiv.org/abs/2210.03629
2. Schick, T., et al. (2023). "Toolformer: Language Models Can Teach Themselves to Use Tools."
   arXiv:2302.04761. https://arxiv.org/abs/2302.04761
3. Patil, S. G., Zhang, T., Wang, X., & Gonzalez, J. E. (2023). "Gorilla: Large Language Model
   Connected with Massive APIs." arXiv:2305.15334. https://arxiv.org/abs/2305.15334
4. Qin, Y., et al. (2023). "ToolLLM: Facilitating Large Language Models to Master 16000+ Real-world
   APIs." arXiv:2307.16789. https://arxiv.org/abs/2307.16789
5. Weng, L. (2023). "LLM Powered Autonomous Agents."
   https://lilianweng.github.io/posts/2023-06-23-agent/
6. Shinn, N., Cassano, F., Berman, E., Gopinath, A., Narasimhan, K., & Yao, S. (2023). "Reflexion:
   Language Agents with Verbal Reinforcement Learning." arXiv:2303.11366.
   https://arxiv.org/abs/2303.11366
7. Schluntz, E., & Zhang, B. (Anthropic) (2024). "Building effective agents."
   https://www.anthropic.com/engineering/building-effective-agents
8. Anthropic (2024, November). "Introducing the Model Context Protocol."
   https://www.anthropic.com/news/model-context-protocol
9. Jimenez, C. E., et al. (2023). "SWE-bench: Can Language Models Resolve Real-World GitHub Issues?"
   arXiv:2310.06770. https://arxiv.org/abs/2310.06770
10. Yao, S., Shinn, N., Razavi, P., & Narasimhan, K. (2024). "τ-bench: A Benchmark for
    Tool-Agent-User Interaction in Real-World Domains." arXiv:2406.12045.
    https://arxiv.org/abs/2406.12045
11. Model Context Protocol. Specification and documentation. https://modelcontextprotocol.io
    (specification: https://modelcontextprotocol.io/specification)
12. OpenAI. "Function calling" guide (API documentation).
    https://platform.openai.com/docs/guides/function-calling
13. JSON Schema. Specification and documentation. https://json-schema.org
14. JSON-RPC Working Group. "JSON-RPC 2.0 Specification." https://www.jsonrpc.org/specification
