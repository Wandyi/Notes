# REST API Design — a primer on the principles that matter while you design an API

**What this is:** one long page that teaches you how to design an HTTP API that other people's code
will call, from the first resource you name to the day you retire version 1. It is written for an
engineer who has *used* plenty of REST APIs and now has to *design* one, and who wants to know not
just the conventions but why each one exists and what breaks when you ignore it.

**What this is not:** a style guide to memorise. Every rule here comes with the failure that
motivated it, so that when you meet a situation the rule does not cover, you can reason from the
failure instead of guessing.

---

## How to read this document

The method is the same one used in the other long documents in this repository. Each part shows the
naive design first, follows it until it breaks on a concrete request, and only then introduces the
principle that fixes it. Every number is derived in small steps rather than stated. Every example
uses one running system, described in Part 1, so that you are always reasoning about a specific
order for a specific restaurant and never about `foo` calling `bar`.

That running system is **Harbor**, the same food distribution platform used in
[ErrorHandling.md](ErrorHandling.md). That document is about what happens *inside* the service when
something fails. This one is about the *contract on the outside* — the URLs, methods, status codes,
and JSON that callers depend on. Where the two meet (error responses, retries, idempotency) this
document links to the relevant part of the other rather than repeating it.

Parts 0 to 2 set up the ideas. Parts 3 to 8 are the everyday decisions every API makes: resources,
methods, status codes, errors, JSON shape, and lists. Parts 9 to 12 are about the network being
unreliable and slow: retries, concurrent edits, caching, and work that takes longer than one request.
Parts 13 and 14 are about time and trust: changing the API without breaking anyone, and making sure
callers can only do what they are allowed to. Parts 15 to 18 cover hypermedia, the design-first
workflow, when REST is the wrong tool, and a checklist.

If you only have an hour, read Parts 0, 3, 5, 9, and 13. Those five contain the decisions that are
hardest to undo.

---

## Index

- [Part 0 — What you are designing when you design an API](#part-0--what-you-are-designing-when-you-design-an-api)
- [Part 1 — The running system: Harbor's public API](#part-1--the-running-system-harbors-public-api)
- [Part 2 — What REST actually means, and which parts of it you will use](#part-2--what-rest-actually-means-and-which-parts-of-it-you-will-use)
- [Part 3 — Resources: modelling your domain as things, not actions](#part-3--resources-modelling-your-domain-as-things-not-actions)
- [Part 4 — HTTP methods: the promise each method makes](#part-4--http-methods-the-promise-each-method-makes)
- [Part 5 — Status codes: telling the caller what to do next](#part-5--status-codes-telling-the-caller-what-to-do-next)
- [Part 6 — Error responses: one shape, stable codes, every problem at once](#part-6--error-responses-one-shape-stable-codes-every-problem-at-once)
- [Part 7 — Representations: JSON decisions that are expensive to change later](#part-7--representations-json-decisions-that-are-expensive-to-change-later)
- [Part 8 — Collections: pagination, filtering, and sorting](#part-8--collections-pagination-filtering-and-sorting)
- [Part 9 — Idempotency: making POST safe to retry](#part-9--idempotency-making-post-safe-to-retry)
- [Part 10 — Concurrency: stopping two editors from overwriting each other](#part-10--concurrency-stopping-two-editors-from-overwriting-each-other)
- [Part 11 — Caching: letting HTTP skip the work](#part-11--caching-letting-http-skip-the-work)
- [Part 12 — Work that outlives a request: async operations and webhooks](#part-12--work-that-outlives-a-request-async-operations-and-webhooks)
- [Part 13 — Versioning: changing an API without breaking its callers](#part-13--versioning-changing-an-api-without-breaking-its-callers)
- [Part 14 — Security and limits are part of the design](#part-14--security-and-limits-are-part-of-the-design)
- [Part 15 — Hypermedia: where links in responses earn their place](#part-15--hypermedia-where-links-in-responses-earn-their-place)
- [Part 16 — Design first: the contract, the review, and the tooling](#part-16--design-first-the-contract-the-review-and-the-tooling)
- [Part 17 — When REST is the wrong choice](#part-17--when-rest-is-the-wrong-choice)
- [Part 18 — A design-review checklist](#part-18--a-design-review-checklist)
- [What to take away](#what-to-take-away)

---

## Part 0 — What you are designing when you design an API

### 0.1 An API is a promise to code you will never see

Start with something you already know well: a function inside your own service. Suppose `orderd` has
a Go function `func TotalFor(o Order) float64`, and you decide the return type should be a decimal
instead of a `float64`. You change the signature, the compiler lists every caller that no longer
compiles, you fix all of them, and you merge one commit. The change is finished in an afternoon,
because every caller lives in the same repository and the compiler can find them.

Now suppose the same value is exposed as a field in an HTTP API: `"total": 148.2`. You decide it
should be a string, `"total": "148.20"`. This time there is no compiler. The callers are:

- a mobile app installed on tens of thousands of phones, some of which have not updated in a year;
- integrations written by other companies, some by a contractor who has since left;
- scripts that a restaurant's accountant wrote and forgot about.

None of their code is in your repository. You cannot see it, test it, or fix it. When your change
ships, each of them breaks at some later moment — when that code path next runs — and the first you
hear of it is a support ticket.

That is the defining property of an API: **it is an interface whose callers you cannot enumerate and
cannot change.** Everything in this document follows from taking that seriously.

### 0.2 Callers depend on everything they can observe, not just what you documented

You might think the contract is what you wrote in the documentation. In practice the contract is
everything a caller can *observe*, because some caller will eventually depend on each observable
behaviour, documented or not. This is known as **Hyrum's Law**, after the Google engineer Hyrum
Wright who stated it: with enough users, every observable behaviour of your system will be depended
on by somebody.

A concrete example from Harbor. `GET /v1/orders` happened to return orders newest-first, because
that was the order of the database index it used. Nobody wrote that down. An integrator who syncs
orders into a restaurant's accounting package wrote code that takes the first element of the list as
"the most recent order". A year later someone adds a new index, the database picks it, and the
default order changes to oldest-first. Nothing in the documentation changed. The integrator's nightly
sync now records a two-year-old order as "latest", and the restaurant's books are wrong for a week
before anyone notices.

The lesson is not "never change anything". It is: **decide deliberately what is observable, and
specify it.** If the default sort order is newest-first, document it as a promise. If it is not a
promise, make it visibly arbitrary or require the caller to choose. Part 8 returns to this.

### 0.3 Adding is cheap, removing is expensive — so start small

Because you cannot change callers, the costs of API changes are lopsided:

- **Adding** a field, an endpoint, or an optional parameter costs almost nothing. Old callers ignore
  it; new callers use it.
- **Removing or changing** something costs a deprecation announcement, a waiting period measured in
  months, outreach to callers who did not read the announcement, and support tickets from the ones
  you missed. Part 13 works through the numbers for Harbor and arrives at roughly eighteen months.

So every field you expose is a small permanent liability. The design principle that follows is to
**start with the smallest API that serves the known use cases**, and add when a real caller asks. A
field you did not ship can be added in a week. A field you shipped and regret is with you for years.

### 0.4 The three properties this document is built on

Everything in the parts that follow serves one of three properties. It is worth stating them now so
you can see why each rule exists.

1. **Predictable.** A caller who has learned one part of your API should be able to guess the rest:
   the URL of a resource they have not used yet, the shape of its errors, how its lists paginate. An
   API where every endpoint is slightly imperfect *in the same way* is easier to use than one where
   every endpoint is locally optimal and different. Parts 3 to 8 are mostly about predictability.
2. **Honest about the network.** Every request your API receives might be a retry of one that
   already succeeded, might race with another caller's edit, and might time out on the caller's side
   while still completing on yours. HTTP already has vocabulary for saying what is safe to retry,
   what changed since you last looked, and what to do next. Using that vocabulary correctly is most
   of what "good REST design" means. Parts 4, 5, and 9 to 12 are about this.
3. **Evolvable.** You will add fields, states, and resources for as long as the API exists. Whether
   those additions are safe depends on decisions you make on the first day — whether IDs are
   strings, whether lists are wrapped in an object, whether callers were told to expect new enum
   values. Parts 7 and 13 are about this.

---

## Part 1 — The running system: Harbor's public API

**Harbor** is a business-to-business food distribution platform. Restaurants place wholesale orders
through Harbor; Harbor reserves stock from suppliers' warehouses, charges the restaurant's card, and
hands the order to a delivery pipeline. Part 1 of [ErrorHandling.md](ErrorHandling.md) describes the
internals of the order service, `orderd`. This document designs the **public API** that sits in front
of it and of Harbor's other services.

### 1.1 Who calls the API

There are four kinds of caller, and they differ in exactly the ways that matter for API design: how
quickly they update, how well they handle errors, and how much traffic they send.

1. **The Harbor mobile app** (iOS and Android), used by restaurant staff to place and track orders.
   About **31,000 active installs**. Harbor ships it, but cannot force people to update it. Measured
   install ages: **22%** of active installs run a version more than 6 months old, **6%** more than
   12 months old, **2%** more than 18 months old. The app gives up on a request after **2 seconds**.
2. **The Harbor web app**, used by restaurant managers. Harbor deploys it, and every browser picks up
   the new version within an hour. This is the only caller Harbor fully controls.
3. **Kitchen tablets.** About **12,000 restaurants** keep a tablet open on a price-list screen that
   refreshes the product catalogue **every 60 seconds** during opening hours. One catalogue response
   is about **180 KB** of JSON.
4. **Third-party integrations — about 1,400 of them.** Point-of-sale systems, restaurant accounting
   packages, and inventory tools, written by other companies, that call the API on a restaurant's
   behalf. Some are well maintained. Some were written once by a contractor and have not been touched
   since.

Internal services do not use this API. `orderd` talks to the `inventory` service over gRPC, which is
covered in [grpcConcepts/](grpcConcepts/00-README-index.md). Part 17 explains why the internal and
external choices differ.

```mermaid
flowchart LR
    APP["Mobile app<br/>31,000 installs<br/>2 s timeout"] --> GW
    WEB["Web app<br/>deployed by Harbor"] --> GW
    TAB["Kitchen tablets<br/>12,000, poll every 60 s"] --> GW
    INT["1,400 third-party<br/>integrations"] --> GW
    GW["API gateway<br/>api.harbor.example/v1<br/>auth, rate limits"] --> ORD["orderd"]
    GW --> CAT["catalog"]
    GW --> INV["invoicing"]
    ORD -->|"gRPC"| INVT["inventory"]
    ORD -->|"Kafka orders.v1"| FUL["fulfilment"]
```

### 1.2 The objects every example uses

The API lives at `https://api.harbor.example/v1`. (`.example` is a domain reserved for documentation,
so none of these URLs point anywhere real.) The objects that appear again and again below:

- **Restaurant** `rst_4c1a7e` — Acme Foods, the tenant called `acme-foods` in ErrorHandling.md. Its
  time zone is `America/Chicago`.
- **Products** `prd_31b7c2` (Roma tomatoes, priced per kg at **$2.13**) and `prd_9e04d5` (olive oil,
  priced per case at **$5.25**).
- **Order** `ord_8f2a91` — 40 kg of tomatoes and 12 cases of olive oil. The total, derived:
  40 × $2.13 = $85.20 for the tomatoes, 12 × $5.25 = $63.00 for the oil, and $85.20 + $63.00 =
  **$148.20**.
- **Delivery date** 2 December 2026, in the restaurant's local time zone.

Real IDs would be longer — 16 or more random characters after the prefix — but these are shortened
so that they are readable. Part 3.5 explains why IDs look like this at all.

### 1.3 The numbers the derivations depend on

| Quantity | Value |
|---|---|
| Peak order submissions | 400 per second |
| Order submissions per day | about 9.5 million |
| Acme Foods' order history | 52,000 orders |
| Mobile app timeout | 2 seconds |
| Mobile network round trip, typical | 300 ms |
| Payment vendor latency | 300 ms median, 4 s at the 99th percentile |
| Catalogue response size | 180 KB of JSON |
| Catalogue changes | about 6 times a day |

You do not need to memorise these. Each part restates the ones it uses.

---

## Part 2 — What REST actually means, and which parts of it you will use

### 2.1 Where the word comes from

**REST** stands for *Representational State Transfer*. It is not a protocol or a standard. It is the
name Roy Fielding gave, in his 2000 PhD dissertation, to the *architectural style* of the Web — a set
of constraints that, he argued, explain why the Web scaled to billions of documents and clients
without central coordination.

The words in the name are worth unpacking once, because they appear throughout this document:

- A **resource** is any named thing the server can tell you about: an order, a product, a list of
  orders. It has an identity — a URL — that stays the same while its contents change.
- A **representation** is one particular encoding of a resource's current state, sent over the wire.
  The order `ord_8f2a91` is the resource. The JSON document describing it, as it was at 14:05 today,
  is a representation. The same resource could also have a PDF representation (the invoice view).
- **State transfer** means clients change things by sending representations back — "here is what this
  order should now look like" — rather than by calling procedures on the server.

### 2.2 The six constraints, and what each one buys you

Fielding's style is defined by six constraints. You do not need to apply all of them strictly, but
you should know what each one gives you so that you know what you lose when you skip it.

1. **Client–server.** The client (app, integration) and the server (Harbor) are separate programs
   that only communicate through the interface. *What it buys:* the mobile app and the server can be
   rewritten independently as long as the interface holds.

2. **Stateless.** Each request carries everything the server needs to understand it: who is
   calling, which page of results they want, which version they expect. The server keeps no memory
   of a conversation *between* requests. This does not mean the server has no database — orders are
   obviously stored. It means there is no per-client session that request number 2 relies on request
   number 1 having created.

   *What it buys:* any server instance can handle any request. To see why that matters, imagine the
   opposite. Suppose the API kept a login session in the memory of whichever of its 12 pods handled
   your first request, and routed you back to that pod with a "sticky" cookie. When one pod restarts,
   the 1 in 12 — about 8.3% — of users whose sessions lived on it are logged out. A rolling deploy
   restarts all 12 pods in turn, so every deploy logs out every user once. With stateless requests
   (the credential is a token sent in every request) a restart affects nobody.

3. **Cacheable.** Every response says whether it may be reused, and for how long. *What it buys:*
   repeated reads can be answered without doing the work again. Part 11 shows this cutting the
   catalogue traffic from 36 MB/s to 50 KB/s.

4. **Uniform interface.** Every resource is manipulated through the same small set of operations
   (`GET`, `PUT`, `POST`, `DELETE`, and so on), identified the same way (by URL), and described the
   same way (by headers such as `Content-Type`). *What it buys:* software that knows nothing about
   food distribution — load balancers, caches, HTTP client libraries, monitoring tools, `curl` —
   can still do the right thing with your API, because they understand the methods and status codes.
   This is the constraint that matters most in practice, and Parts 4 and 5 are about it.

5. **Layered system.** The client cannot tell whether it is talking to the origin server or to
   something in between (a gateway, a cache, a CDN). *What it buys:* you can put a gateway or a cache
   in front of the API without changing any client.

6. **Code on demand** (optional). The server may send code for the client to run, like JavaScript to
   a browser. It is irrelevant for APIs consumed by programs, and you can ignore it.

Fielding's description of the uniform interface also includes **hypermedia as the engine of
application state**, usually shortened to **HATEOAS**: responses contain links that tell the client
what it can do next, so that the client navigates the API the way you navigate a website, by
following links rather than building URLs. Very few JSON APIs do this fully, for reasons Part 15
explains, and that part also shows the few places where it is worth doing.

### 2.3 A practical ladder: the Richardson Maturity Model

Most APIs that call themselves REST do not satisfy all of Fielding's constraints, and arguing about
whether an API is "really REST" is not a productive use of a design review. A more useful frame is
the ladder that Leonard Richardson described and Martin Fowler popularised. It describes how much of
HTTP an API actually uses.

- **Level 0 — one URL, one method.** Everything is `POST /api` with the operation named inside the
  body: `{"action": "getOrder", "id": "ord_8f2a91"}`. HTTP is only a transport pipe. SOAP services
  and many early JSON-RPC services look like this. Nothing between the client and the server can tell
  a read from a write, so nothing can cache, retry, or monitor intelligently.
- **Level 1 — resources.** Separate URLs for separate things (`/orders/ord_8f2a91`), but still one
  method for everything, usually `POST`.
- **Level 2 — HTTP methods and status codes.** `GET` to read, `POST` to create, `PATCH` to change,
  `DELETE` to remove, and status codes that mean what HTTP says they mean. This is where nearly every
  well-regarded public API sits.
- **Level 3 — hypermedia controls.** Responses include links to related resources and available
  actions.

**This document aims for Level 2 done thoroughly, plus a few Level 3 touches where they pay for
themselves.** That is the working definition of REST used from here on:

> A REST API is a resource-oriented HTTP API that uses HTTP's own methods, status codes, and headers
> the way the HTTP specification (RFC 9110) defines them, instead of tunnelling a private protocol
> through HTTP.

The reason this definition matters is the uniform-interface argument from 2.2. Every piece of
software between your caller and your server already reads HTTP semantics and acts on them. If you
use them correctly, you get correct caching, retrying, and monitoring without writing any of it. If
you misuse them — a `GET` that changes data, a `200 OK` that carries an error — those same pieces
of software act on false information. Parts 4 and 5 show both outcomes concretely.

---

## Part 3 — Resources: modelling your domain as things, not actions

### 3.1 Start from what callers need to do, not from your database tables

The tempting first design is to expose what you already have. Harbor's order data lives in tables
called `order_header`, `order_line_item_v2`, and `order_status_history`, so the first draft of the API
offers:

```
GET /v1/order_header/50112
GET /v1/order_line_item_v2?order_header_id=50112
GET /v1/order_status_history?order_header_id=50112
```

Follow this design until it breaks. Three things go wrong.

1. **Callers have to know your join logic.** To show one order on screen, the mobile app needs three
   requests and has to know that line items connect to headers through `order_header_id`. That is
   your internal knowledge, now copied into every client.
2. **Your storage is now frozen.** When the database team splits `order_line_item_v2` into two tables
   for performance, the API changes too, because the API *is* the tables. A storage refactor has
   become a breaking change for 1,400 integrations.
3. **Internal names leak.** `_v2` is a fact about Harbor's migration history. Callers should not have
   to know it, and once they depend on it you cannot rename it.

The better starting point is to list the **jobs callers need to do**, in the callers' own words:

- A restaurant places an order for tomatoes and olive oil, for delivery on 2 December.
- A kitchen tablet shows today's prices.
- A point-of-sale system pulls yesterday's orders into its reports.
- An accounting package downloads this month's invoices.
- An integration finds out when an order has been delivered.

Then look for the **nouns** in those jobs: *order*, *product*, *price*, *invoice*, *delivery*. Those
are candidate resources. A resource is a thing the caller thinks about, with an identity and a
lifecycle. It may be stored across several tables (an order is a header, lines, and a status history)
or it may be one view of a single table. The API models the caller's world; the database models
yours; the service code translates between them. That translation layer is what lets you change
storage without changing the API.

### 3.2 Two URL shapes: the collection and the item

Almost every resource in a REST API appears at two kinds of URL:

- A **collection** URL names the set: `/v1/orders`.
- An **item** URL names one member of the set: `/v1/orders/ord_8f2a91`.

The method you use on each shape says what you want to do. For orders:

```
GET    /v1/orders                list orders (filtered and paginated — Part 8)
POST   /v1/orders                create a new order
GET    /v1/orders/ord_8f2a91     read one order
PATCH  /v1/orders/ord_8f2a91     change some fields of one order
```

There is no `DELETE` on orders, deliberately; 3.6 explains why. The point to notice is what this
regularity buys. Once a caller has used orders, they can guess the URLs and behaviour for invoices
(`/v1/invoices`, `/v1/invoices/inv_0b3d5f`) and products without reading the documentation. That is
the predictability property from Part 0.4, and it comes almost entirely from applying the same two
shapes everywhere.

### 3.3 Naming rules, and the reason behind each

These are the conventions most public APIs converge on. Each one prevents a specific problem.

- **Plural nouns for collections** — `/orders`, not `/order`. The item URL is then the collection URL
  plus an ID, and nobody has to remember whether this particular resource is singular or plural.
- **No verbs in paths** — not `/getOrder` or `/createOrder`. The HTTP method is the verb. A path with
  a verb in it is usually a sign that the method is being ignored (Level 0 or 1 from Part 2.3).
- **Lowercase, with hyphens between words** — `/order-imports`, `/webhook-endpoints`. URL paths are
  case-sensitive (RFC 3986 makes only the scheme and host case-insensitive), so a mixed-case path
  like `/orderImports` invites `404`s from callers who typed `/orderimports`. Use the same separator
  everywhere; hyphens are the most common choice in paths.
- **No file extensions** — not `/orders/ord_8f2a91.json`. The format is negotiated with the `Accept`
  and `Content-Type` headers, so the same URL can return JSON to the app and a PDF to a browser.
- **One rule for trailing slashes** — decide whether `/orders/` is the same as `/orders`, and enforce
  it at the gateway. Inconsistency here produces confusing `404`s and redirect loops.

### 3.4 Nesting: express ownership once, then stop

Some resources only exist inside another one. An order's **lines** — "40 kg of tomatoes", "12 cases
of olive oil" — have no meaning outside their order, and callers always look at them in the context
of that order. Nesting them is natural:

```
GET  /v1/orders/ord_8f2a91/lines
POST /v1/orders/ord_8f2a91/lines
```

The naive extension is to nest everything along the ownership chain:

```
GET /v1/restaurants/rst_4c1a7e/orders/ord_8f2a91/lines/ln_02/adjustments/adj_5
```

This breaks in two ways. First, to address one adjustment, a caller now needs four ancestor IDs. A
webhook that tells an integration "adjustment `adj_5` was created" must carry all four, or the
integration cannot fetch it. Second, ownership changes. When Acme Foods opens a second site and
Harbor moves some orders to the new restaurant record, every URL containing `rst_4c1a7e` for those
orders is now wrong, and every integration that stored those URLs is broken.

The rule most APIs settle on:

- **Nest at most one level**, and only for things that genuinely cannot exist without the parent.
- **Give every resource a globally unique ID and a top-level URL**, so it can be fetched without
  knowing its ancestors: `GET /v1/orders/ord_8f2a91`.
- **Express other relationships as filters on the top-level collection**, not as nested paths:
  `GET /v1/orders?restaurant_id=rst_4c1a7e` rather than `GET /v1/restaurants/rst_4c1a7e/orders`.

### 3.5 Identifiers: opaque, prefixed strings

The obvious ID is the database's auto-incrementing integer: `/v1/orders/50112`. Four things go wrong.

1. **It leaks your business volume.** A competitor places one order on a Monday and gets ID 50,112.
   They place another the next Monday and get 53,912. They now know that 53,912 − 50,112 = 3,800
   orders were placed on Harbor that week. (During the Second World War, Allied statisticians
   estimated German tank production the same way, from the serial numbers of captured tanks.)
2. **It makes enumeration trivial.** Anyone can loop from 50,000 to 50,200 and request each order.
   If a single endpoint is missing its authorization check (Part 14.2), that loop turns one bug into a
   breach of every order. Random IDs do not fix a missing check, but they stop it from being
   exploited by counting.
3. **It ties you to one database.** When you shard orders across two databases, or merge with another
   company's system, two different orders can have ID 50,112.
4. **Different types are indistinguishable.** `50112` could be an order, a product, or an invoice. A
   caller who passes a product ID where an order ID belongs gets back some unrelated order, not an
   error.

Harbor uses **opaque, prefixed, random string IDs**: `ord_8f2a91`, `prd_31b7c2`, `inv_0b3d5f`,
`rst_4c1a7e`. *Opaque* means callers must not parse them or derive meaning from their structure;
the only thing they may do with an ID is store it and send it back. The prefix fixes problem 4 — the
server can reply "`prd_31b7c2` is a product ID, not an order ID" instead of returning the wrong order
— and it makes IDs self-describing in logs and support tickets. The randomness fixes problems 1 to 3.
Part 7.2 explains why IDs must be JSON strings even if they look numeric.

One addition that saves integrators a great deal of work: let callers attach **their own reference**
to Harbor objects. A point-of-sale system creating an order can send `"external_ref": "POS-77812"`,
and later find it with `GET /v1/orders?external_ref=POS-77812`. Without this, every integration has to
maintain its own mapping table from its IDs to Harbor's, and those tables drift out of sync.

### 3.6 Actions that are not create, read, update, or delete

Some operations do not fit the four basic methods. Cancelling an order is the standard example. It is
not a deletion — the order must stay on record for accounting, and Harbor never deletes orders. It is
not a plain field update either, because it has side effects: the inventory reservation must be
released and the card charge refunded. There are three ways to model it.

**Option 1 — make the status field writeable.**

```
PATCH /v1/orders/ord_8f2a91
{"status": "cancelled"}
```

This looks tidy and breaks in two ways. If `status` is writeable, callers will try writing other
values — `"status": "delivered"` from an integration that wants to mark an order delivered in its own
system — and you have to validate every possible transition inside a generic update handler. And a
cancellation needs input (a reason) and produces output (a refund ID), neither of which fit naturally
into a field update. Avoid this for any transition with side effects.

**Option 2 — a custom action on the item.**

```
POST /v1/orders/ord_8f2a91/cancel
{"reason": "duplicate_order"}
```

This is explicit and honest: it is a procedure, and `POST` is the method for operations that are not
safe and not idempotent. Google's API design guide formalises this pattern with a colon,
`POST /v1/orders/ord_8f2a91:cancel`, to make clear that `cancel` is a method and not a sub-resource.
Either spelling works; pick one and use it everywhere.

**Option 3 — model the action as a resource of its own.**

```
POST /v1/orders/ord_8f2a91/cancellations
{"reason": "duplicate_order"}

201 Created
Location: /v1/orders/ord_8f2a91/cancellations/cnl_6a90f3
{"id": "cnl_6a90f3", "reason": "duplicate_order", "refund_id": "ref_e1c442", "created_at": "..."}
```

This is sometimes called *reifying* the action — turning a verb into a noun. It pays off when the
action has data and a life of its own: a refund that can be looked up later, a return that has its
own status as the goods come back, an approval that can be listed and audited.

**Which to use:** Option 3 when the action produces something that callers will want to read, list,
or track later. Option 2 for simple state transitions that produce nothing to track. Option 1 only
for fields that are genuinely just data, with no side effects and no rules about which values may
follow which.

The same thinking applies to operations that compute something without storing it, such as asking
"what would this order cost if delivered on Saturday?". You can model it as a resource
(`POST /v1/quotes`, which returns a quote with an ID and an expiry time that a later order can
reference) or as a custom action (`POST /v1/orders:estimate`). The resource version is usually more
useful, because the quote can then be honoured by ID when the order is placed.

---

## Part 4 — HTTP methods: the promise each method makes

### 4.1 Two properties: safe and idempotent

Every HTTP method carries two promises, defined in RFC 9110. They are the most important thing to
understand about methods, because other software makes decisions based on them.

- A method is **safe** if the caller is not asking for anything to change. `GET` is safe: reading an
  order should not alter it. (The server may still write a log line or bump a metrics counter; "safe"
  is about what the *caller* requested, not about the server's internal bookkeeping.)
- A method is **idempotent** if sending the same request twice has the same effect on the server as
  sending it once. `DELETE /v1/webhook-endpoints/whe_19c3` is idempotent: after the first call the
  endpoint is gone, and after the second call it is still gone. The *responses* may differ — the
  second call may return `404` — but the state of the server is the same. Idempotency is about
  effect, not about getting an identical reply.

| Method | Safe | Idempotent | What Harbor uses it for |
|---|---|---|---|
| `GET` | yes | yes | Read an order; list orders |
| `HEAD` | yes | yes | Same as `GET` without the body — check whether something exists or has changed |
| `PUT` | no | yes | Replace a whole resource at a URL the caller already knows |
| `DELETE` | no | yes | Remove something the caller owns, such as a webhook endpoint |
| `PATCH` | no | not guaranteed | Change some fields of a resource |
| `POST` | no | no | Create something whose ID the server chooses; run an action |

**Why these promises matter in practice.** Three kinds of software act on them without asking you:

1. **Anything that follows links** — browsers that prefetch, link-preview bots in chat apps, search
   crawlers, email security scanners — assumes `GET` is safe and fetches URLs freely.
2. **HTTP client libraries and proxies** may automatically resend an idempotent request when a
   connection drops before the response arrives. RFC 9110 permits this for idempotent methods and
   discourages it for others. Go's `net/http` client, for instance, will transparently retry a `GET`
   on certain connection errors, but not a `POST` (unless the request carries an `Idempotency-Key`
   header — Part 9 explains that header).
3. **Your own callers' retry logic** is usually written as "retry `GET`, `PUT`, and `DELETE` on
   timeouts and `503`s; do not retry `POST`". If your methods do not keep their promises, that logic
   does the wrong thing.

### 4.2 `GET` must never change anything

Here is a design that seems convenient. Restaurant managers get an email when a large order needs
approval, and the email contains a link:

```
https://api.harbor.example/v1/orders/ord_8f2a91/approve?token=apv_77e0c1
```

Clicking the link sends a `GET`, which approves the order. It works in testing. In production, orders
start getting approved within seconds of the email being sent, before any manager has opened it. The
cause is that corporate email security gateways commonly fetch every link in every incoming email to
check the destination for malware. The scanner sent the `GET`, and the `GET` approved the order.

The scanner did nothing wrong: it relied on `GET` being safe, as HTTP promises. The fix is to make the
link open a page that *shows* the order and has an "Approve" button, and to make the button send a
`POST`. The general rule has no exceptions: **if a request changes state, it is not a `GET`.**

### 4.3 `POST` creates things whose ID the server chooses

When a restaurant places an order, it does not know the order's ID yet; Harbor assigns it. That is
what `POST` to a collection is for:

```http
POST /v1/orders HTTP/1.1
Content-Type: application/json

{
  "restaurant_id": "rst_4c1a7e",
  "delivery_date": "2026-12-02",
  "lines": [
    {"product_id": "prd_31b7c2", "quantity": "40"},
    {"product_id": "prd_9e04d5", "quantity": "12"}
  ]
}
```

```http
HTTP/1.1 201 Created
Location: /v1/orders/ord_8f2a91
Content-Type: application/json

{"id": "ord_8f2a91", "status": "pending", "total": {"amount": "148.20", "currency": "USD"}, ...}
```

Three details are worth copying. The status is `201 Created`, not `200 OK`, which tells the caller
something new exists. The `Location` header gives the new resource's URL. And the body contains the
full created resource, so the caller does not need a second request to see what the server filled in
(the ID, the computed total, the initial status).

`POST` is not idempotent. If the caller sends this request twice, two orders exist. Since networks
make that likely — the caller times out and retries while the first request is still running — every
`POST` that creates something needs an explicit defence. That defence is the subject of Part 9.

### 4.4 `PUT` replaces the whole resource — which is dangerous for an API that grows

`PUT` means "make the resource at this URL look exactly like the body I am sending". Anything missing
from the body is removed or reset. That makes `PUT` idempotent — sending the same full document twice
leaves the same result — and it is a good fit for small resources that callers always handle as a
whole, such as a restaurant's delivery preferences:

```http
PUT /v1/restaurants/rst_4c1a7e/delivery-preferences
Content-Type: application/json

{"preferred_window": "06:00-09:00", "leave_at_back_door": true}
```

Now follow `PUT` through one ordinary evolution of the API. In March, Harbor adds a new field,
`dock_door`, so restaurants with loading docks can say which door the driver should use. Acme Foods
sets `"dock_door": "B"` through the web app.

The mobile app version from January does not know about `dock_door`. When a chef changes the
preferred window in that app, it does what `PUT` requires: it fetches the preferences, changes the
window, and sends the whole document back. But the app's data model has no `dock_door` field, so the
value was dropped when the app decoded the response, and the document it sends back does not contain
it. The server, obeying `PUT`, resets `dock_door` to empty. Nobody receives an error. The next
delivery goes to the wrong door.

Remember that 22% of installs run an app version more than six months old. Every one of them would
silently erase every field added after their app was built, every time they save. **`PUT` makes every
added field a data-loss risk for older clients.** That is why most evolving APIs use `PATCH` for
updates and keep `PUT` for the rare cases where full replacement is exactly what is meant.

### 4.5 `PATCH` changes only the fields you send

`PATCH` sends only the changes. The most widely used format for those changes is **JSON Merge
Patch** (RFC 7396), identified by the content type `application/merge-patch+json`. Its rules fit in
four lines:

- A field present in the patch replaces the current value.
- A field absent from the patch is left unchanged.
- A field set to `null` is removed (or cleared).
- Nested objects are merged by the same rules; arrays are replaced as a whole.

Changing the delivery date of order `ord_8f2a91`:

```http
PATCH /v1/orders/ord_8f2a91
Content-Type: application/merge-patch+json

{"delivery_date": "2026-12-03"}
```

The January app that does not know about `dock_door` cannot erase it, because it never mentions it.
That is the whole advantage.

Merge Patch has two limitations you should know before choosing it. First, `null` means "remove", so
you cannot use a patch to set a field to a literal `null` value distinct from "absent" — in practice
this rarely matters if your API treats the two the same (Part 7.6). Second, arrays are replaced whole,
so you cannot change one line of an order without resending all of them. The usual answer is the one
from Part 3.4: if callers need to edit elements of a list one at a time, make the elements a
sub-resource with their own IDs:

```http
PATCH /v1/orders/ord_8f2a91/lines/ln_01
Content-Type: application/merge-patch+json

{"quantity": "45"}
```

The alternative format, **JSON Patch** (RFC 6902), sends a list of operations —
`{"op": "replace", "path": "/lines/0/quantity", "value": "45"}` — and can express array edits and even
a `test` operation that aborts the patch if a value is not what the caller expected. It is more
powerful and noticeably harder for callers to construct correctly. Use Merge Patch by default and
reach for JSON Patch only when callers genuinely need its operations.

Is `PATCH` idempotent? A Merge Patch that sets fields to values is idempotent in effect: applying
`{"delivery_date": "2026-12-03"}` twice gives the same result. But HTTP does not promise it in general
— a JSON Patch that appends to an array adds a second element on retry — so clients and proxies will
not retry `PATCH` automatically. If you want your `PATCH` requests to be safely retryable, say so in
your documentation and keep them to set-this-field semantics.

### 4.6 `DELETE` is idempotent even though the second response differs

`DELETE /v1/webhook-endpoints/whe_19c3` returns `204 No Content` the first time. A retry returns
`404 Not Found`, because the endpoint no longer exists. Some people worry that this violates
idempotency. It does not: idempotency is about the state of the server, and that state is identical
after one call or two. **Callers retrying a `DELETE` should treat `404` as success.** Document that,
because otherwise a caller whose first `DELETE` timed out will see `404` on the retry and report a
failure that did not happen.

Only offer `DELETE` for things the caller truly owns and that nothing else refers to. Orders are not
deleted at Harbor: invoices, payments, and deliveries refer to them, and tax law requires keeping
them. Callers cancel orders (Part 3.6) instead.

---

## Part 5 — Status codes: telling the caller what to do next

### 5.1 A status code is an instruction, not a description

It is natural to think of a status code as a report of what happened on the server. A more useful way
to think of it is as an **instruction to the caller about what to do next**. Every well-written client
branches on the status code before it reads anything else, and that branch decides whether it shows
the result, asks the user to fix their input, refreshes a token, waits and retries, or gives up.
[ErrorHandling.md Part 0](ErrorHandling.md#part-0--what-staff-level-means-for-error-handling) makes the
same point: returning `503` tells thousands of clients to retry; returning `400` tells them to stop.
Choosing between them is a capacity decision, not a matter of taste.

You do not need most of the codes in the HTTP specification. This table covers what a typical API
uses, organised by the instruction each one gives. (A table is the right tool here, because it is a
genuine side-by-side comparison.)

| Code | Name | What it tells the caller to do | Harbor example |
|---|---|---|---|
| `200` | OK | Use the body. | `GET /v1/orders/ord_8f2a91` |
| `201` | Created | Use the body; the new thing lives at `Location`. | `POST /v1/orders` |
| `202` | Accepted | Not finished yet; check the URL in `Location` later. | `POST /v1/order-imports` (Part 12) |
| `204` | No Content | Done; there is nothing to read. | `DELETE /v1/webhook-endpoints/whe_19c3` |
| `304` | Not Modified | Your cached copy is still correct; use it. | Catalogue refresh (Part 11) |
| `400` | Bad Request | The request is malformed. Fix it; resending it unchanged will fail again. | Body is not valid JSON |
| `401` | Unauthorized | Authenticate (or refresh your token), then retry once. | Access token expired |
| `403` | Forbidden | You are authenticated but not allowed. Do not retry. | Token lacks the `orders:write` scope |
| `404` | Not Found | It does not exist, as far as you are concerned. Do not retry. | Unknown or inaccessible order ID |
| `405` | Method Not Allowed | This URL does not support this method. | `DELETE /v1/orders/ord_8f2a91` |
| `409` | Conflict | The resource's current state prevents this. Re-read it and decide. | Cancelling an order already delivered |
| `412` | Precondition Failed | Your copy is out of date. Re-read, re-apply your change, retry. | `If-Match` did not match (Part 10) |
| `415` | Unsupported Media Type | Send a `Content-Type` this endpoint accepts. | XML sent to a JSON endpoint |
| `422` | Unprocessable Content | The request is well-formed but its values are invalid. Fix the values. | Quantity of −3 |
| `429` | Too Many Requests | Slow down; wait at least `Retry-After` seconds. | Rate limit exceeded (Part 14.6) |
| `500` | Internal Server Error | Something broke on the server. Retry only if the operation is idempotent. | An unhandled bug |
| `502` | Bad Gateway | A gateway got a bad answer from the server behind it. Temporary. | `orderd` pod crashed mid-response |
| `503` | Service Unavailable | Temporarily unable to serve; retry after `Retry-After`. | Overload, maintenance |
| `504` | Gateway Timeout | A gateway gave up waiting. The operation **may have completed**. | `orderd` took over 30 s |

### 5.2 The pairs people confuse, and why the difference matters

**`401` versus `403`.** `401` means "I do not know who you are" — the credential is missing, invalid,
or expired. The correct client reaction is to obtain a fresh token and retry once. `403` means "I know
who you are, and you may not do this" — retrying with a fresh token will produce the same answer. The
cost of mixing them up is concrete: Harbor's mobile app treats any `401` as "session expired" and logs
the user out. If the server returned `401` when a junior staff member tried to view invoices they lack
permission for, the app would log them out every time they tapped the invoices tab. (A `401` response
should also include a `WWW-Authenticate` header naming the authentication scheme, as HTTP requires.)

**`403` versus `404` for something that belongs to someone else.** If an integration acting for
another restaurant asks for `GET /v1/orders/ord_8f2a91`, which belongs to Acme Foods, return `404`,
not `403`. A `403` confirms that order `ord_8f2a91` exists, which is information the caller has no
right to. From that caller's point of view the order does not exist, and `404` says exactly that.

**`400` versus `422`.** Use `400` when the server cannot make sense of the request at all: the body is
not valid JSON, a field has the wrong type, a required header is missing. Use `422` when the request
is understood but its contents break a rule: a quantity of zero, a delivery date in the past, a
product that is discontinued. Many APIs use `400` for both, and that is acceptable *if it is
consistent*, because the machine-readable error code (Part 6) carries the precise reason either way.
What is not acceptable is using `400` in some endpoints and `422` in others for the same situation.

**`409` versus `412` versus `422`.** All three reject a change, for different reasons. `422` means the
request is wrong no matter what state the resource is in (quantity −3 is never valid). `409` means
the request would be fine for a resource in a different state (cancelling a `pending` order is fine;
cancelling a `delivered` one conflicts). `412` means the caller made the request conditional on the
resource being at a particular version, and it is not (Part 10).

**`500` versus `503`, and what `504` really means.** `500` is an unexpected failure — a bug. `503` is
an expected, temporary condition — overload or maintenance — and should come with a `Retry-After`
header so callers back off by the right amount. `502` and `504` come from a gateway or load balancer
in front of the service, not from the service itself. `504` deserves special care: the gateway gave
up waiting, but the service behind it may still be working on the request and may finish it. For a
`POST /v1/orders`, a `504` means "the order may or may not exist". A timeout is the *absence* of
information, not evidence that nothing happened — this idea is developed fully in
[ErrorHandling.md Part 3](ErrorHandling.md#part-3--the-only-classification-that-matters-whose-fault-and-can-i-try-again),
and Part 9 below is the API-design answer to it.

### 5.3 Never return `200 OK` with an error inside

A pattern that appears in many APIs, usually because a framework made it easy:

```http
HTTP/1.1 200 OK
Content-Type: application/json

{"success": false, "error": "Not enough stock for prd_31b7c2"}
```

Follow it through the systems that read status codes.

1. **Monitoring.** Harbor's dashboards compute the error rate from status codes, as nearly every
   monitoring tool does. Suppose 4% of order submissions fail for stock reasons at the 400-per-second
   peak. That is 400 × 0.04 = 16 failed orders every second, and the dashboard shows an error rate of
   zero, because every response was `200`. The alert that should fire never fires.
2. **Caches.** A `200` response to a `GET` may be stored and reused. If the catalogue endpoint returns
   `200 {"success": false}` during a brief database outage, a cache can keep serving that error for
   the full cache lifetime after the database recovers.
3. **Generic clients and SDKs.** Retry policies, circuit breakers, and SDK error handling all key off
   the status code. A temporary failure reported as `200` is never retried, and a permanent one is
   passed to application code as if it were data.

Use the status code for the category of outcome and the body for the details. That is what both are
for.

---

## Part 6 — Error responses: one shape, stable codes, every problem at once

### 6.1 Every error in the API should have the same shape

Harbor's first API had errors designed separately by each team. Orders returned
`{"error": "..."}`, invoices returned `{"message": "...", "code": 12}`, the catalogue returned
`{"errors": [...]}`, and the load balancer, when a pod was down, returned an HTML page saying
"502 Bad Gateway". Every client had to contain four error parsers. The mobile app contained three,
because nobody had thought about the load balancer, and it crashed when it tried to parse that HTML
page as JSON — which happened during exactly the outages when a clear error message mattered most.

The fix is to define **one error shape for the whole API**, and to configure the gateway and load
balancer to return that shape for the errors *they* generate as well. The clients then need one parser,
and it works during outages.

### 6.2 A standard shape: Problem Details (RFC 9457)

There is an IETF standard for this shape, **Problem Details for HTTP APIs** (RFC 9457, which replaced
the earlier RFC 7807). It defines a content type, `application/problem+json`, and five standard
fields, and it allows you to add your own. Using the standard means generic tools and libraries
already understand your errors. Here is Harbor's response when there is not enough stock:

```http
HTTP/1.1 409 Conflict
Content-Type: application/problem+json

{
  "type": "https://docs.harbor.example/errors/insufficient-stock",
  "title": "Not enough stock to fill the order",
  "status": 409,
  "detail": "Only 25 kg of Roma tomatoes are available at warehouse wh-03. You asked for 40 kg.",
  "instance": "/v1/orders",
  "code": "insufficient_stock",
  "retryable": false,
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
  "details": {
    "product_id": "prd_31b7c2",
    "available_quantity": "25",
    "requested_quantity": "40"
  }
}
```

The first five fields come from the standard:

- **`type`** — a URL that identifies the kind of problem and, ideally, leads to documentation about
  it. It is stable: the same kind of problem always has the same `type`.
- **`title`** — a short human-readable summary of that kind of problem. Also stable.
- **`status`** — the HTTP status code, repeated in the body so it survives if the body is logged or
  forwarded without its headers.
- **`detail`** — a human-readable explanation of *this particular* occurrence. It may contain
  specifics and its wording may change between releases.
- **`instance`** — which request or resource the problem concerns.

The remaining fields are Harbor's extensions, and they match the error contract described in
[ErrorHandling.md Part 12](ErrorHandling.md#part-12--the-error-contract-you-expose-to-callers):

- **`code`** — a short, stable, machine-readable string for programs to branch on. It carries the
  same information as `type` in a form that is easier to use in a `switch` statement. Many APIs keep
  both.
- **`retryable`** — an explicit answer to the question every client has to ask, so that clients do
  not have to infer it from the status code.
- **`trace_id`** — the link between this response and Harbor's internal logs. A restaurant reads it to
  support, and support finds the exact request.
- **`details`** — structured data about the problem. Here, the available quantity lets the app offer
  "order 25 kg instead?" without parsing any text.

**The rule that keeps this shape stable over time:** programs may depend on `type`, `code`, `status`,
`retryable`, and the fields inside `details`. They must never parse `title` or `detail`. Hyrum's Law
(Part 0.2) says that if you let someone parse `detail`, someone will, and you will no longer be able to
fix a typo in an error message. State the rule in your documentation, and make sure your own SDKs
follow it. Error codes are API: renaming `insufficient_stock` is as much a breaking change as renaming
a JSON field.

### 6.3 Validation errors: report every problem at once, and say where each one is

The naive validation handler stops at the first problem. A chef submits an order form with three
mistakes — a zero quantity on one line, a discontinued product on another, and a delivery date in the
past. The server reports the zero quantity. The chef fixes it and resubmits; the server reports the
discontinued product. A third submission reveals the date. Three round trips, and a frustrated user,
for problems the server could have found in the first pass.

Report all of them, each with a pointer to the exact field:

```json
{
  "type": "https://docs.harbor.example/errors/validation-failed",
  "title": "The request has invalid fields",
  "status": 422,
  "code": "validation_failed",
  "retryable": false,
  "trace_id": "0af7651916cd43dd8448eb211c80319c",
  "errors": [
    {"pointer": "/lines/0/quantity", "code": "must_be_positive",
     "detail": "Quantity must be greater than zero."},
    {"pointer": "/lines/1/product_id", "code": "product_discontinued",
     "detail": "Product prd_77aa01 is no longer sold."},
    {"pointer": "/delivery_date", "code": "date_in_past",
     "detail": "Delivery date 2026-11-28 is in the past."}
  ]
}
```

`pointer` is a **JSON Pointer** (RFC 6901): a path into the request body, where `/lines/0/quantity`
means "the `quantity` field of the first element of `lines`". It lets the app put each message next to
the right input field without any guessing. Each entry also has its own stable `code`, for the same
reason the top-level error does.

### 6.4 What never goes into an error response

Stack traces, SQL statements, internal hostnames, internal service names, and raw exception messages
never cross the API boundary. Beyond being useless to callers, they are a reconnaissance tool for
attackers. Authentication failures in particular must look identical whatever the reason — "unknown
key" and "revoked key" should produce the same response — or the error messages become a way to test
which keys exist. [ErrorHandling.md 12.3](ErrorHandling.md#123-what-never-crosses-the-boundary) covers
this, including the rule that the public message is always generated from the error's classification,
never copied from the internal error text.

---

## Part 7 — Representations: JSON decisions that are expensive to change later

Every decision in this part is cheap to make on the first day and very expensive to change after
callers depend on it, because changing it is a breaking change to every response.

### 7.1 One naming style, and suffixes that tell the reader the type

Choose `snake_case` or `camelCase` for field names. Either is fine. Mixing them is not, because callers
then have to check every field name in the documentation instead of guessing it. Harbor uses
`snake_case` throughout, for JSON fields and query parameters.

Then adopt a few suffix conventions, so that a field's name tells the reader what kind of value it
holds:

- `_id` for identifiers: `restaurant_id`, `product_id`.
- `_at` for instants in time: `created_at`, `delivered_at`.
- `_date` for calendar dates with no time of day: `delivery_date`.
- `is_` or `has_` for booleans: `is_active`, `has_dock`.
- `_count` for counts: `line_count`.

A caller who sees `cancelled_at` for the first time knows it is a timestamp, and that it is probably
`null` until the order is cancelled, without opening the documentation.

### 7.2 IDs are strings, even when they look like numbers

Suppose an ID were sent as a JSON number, and a caller's code is JavaScript, as every browser client
and many integrations are. JavaScript stores all numbers as 64-bit floating-point values, which can
represent every integer exactly only up to 2^53 = 9,007,199,254,740,992. Beyond that, integers are
rounded to the nearest value the format can hold. Parse an ID one larger than that limit:

```js
JSON.parse('{"id": 9007199254740993}').id
// → 9007199254740992
```

The ID has silently become a different number. The caller's next request fetches a different order,
or a `404`, and nothing in the code looks wrong. Database-generated 64-bit IDs (for example, Twitter's
"snowflake" IDs) pass this limit routinely. RFC 7493, which profiles JSON for interoperable use,
recommends keeping integers within ±(2^53 − 1) for exactly this reason. The simple, permanent fix is
to send every ID as a string. Harbor's prefixed IDs (Part 3.5) are strings by construction.

### 7.3 Money is never a floating-point number

Order `ord_8f2a91` includes 40 kg of tomatoes at $2.13 per kg. Compute the line total the way most
languages do by default, in 64-bit floating point:

```js
40 * 2.13
// → 85.19999999999999
```

The value $2.13 cannot be represented exactly in binary floating point, so the result is very slightly
less than $85.20. A client that formats this by truncating to two decimals displays **$85.19**. A
client that sums many such values accumulates the error. An accounting integration that reconciles
Harbor's invoice total against its own sum of line totals finds a one-cent mismatch and flags the
invoice for manual review.

There are two safe representations, and both are common:

- **An integer count of the currency's smallest unit**: `{"amount": 14820, "currency": "USD"}` for
  $148.20. Exact, but the caller must know how many decimal places each currency has. ISO 4217 lists
  them: US dollars have 2, Japanese yen have 0, Kuwaiti dinars have 3. A caller who assumes 2 for
  every currency shows a ¥14,820 order as ¥148.20.
- **A decimal string**: `{"amount": "148.20", "currency": "USD"}`. Exact, readable, and needs no
  table of decimal places. The caller must parse it into a decimal type, not into a float — which
  most languages make easy (`decimal.Decimal` in Python, `BigDecimal` in Java, `shopspring/decimal` in
  Go).

Harbor uses decimal strings, for money and for quantities that can be fractional (weights in kg).
Whichever you choose, **always send the currency with the amount**, even if you only operate in one
currency today. When Harbor expands into Canada, a field that has always said `"currency": "USD"` can
start saying `"CAD"` for Canadian restaurants. An amount with no currency field has taught every caller
to assume US dollars, and that assumption is now in code you cannot change.

### 7.4 Time: instants in UTC, calendar dates as dates

An **instant** is a specific moment, the same everywhere in the world: when the order was created, when
it was delivered. Send instants as RFC 3339 strings in UTC, marked with `Z`:

```json
"created_at": "2026-11-30T14:05:12Z"
```

Avoid Unix timestamps in public APIs. `1796047512` is unreadable in a log, and callers regularly
confuse seconds with milliseconds (`1796047512000`) — an error that produces dates either in 1970 or
tens of thousands of years in the future.

A **calendar date** is not an instant. The delivery date "2 December 2026" means a day *in the
restaurant's time zone*, not a moment. Look at what happens if you encode it as an instant at midnight
UTC, `"2026-12-02T00:00:00Z"`. Acme Foods is in `America/Chicago`, six hours behind UTC in December.
Midnight UTC on 2 December is 18:00 on **1 December** in Chicago. The mobile app, correctly converting
the instant to local time, tells the chef the delivery is on 1 December. Send calendar dates as plain
dates, and send the time zone they are relative to where it matters:

```json
"delivery_date": "2026-12-02",
"restaurant": {"id": "rst_4c1a7e", "time_zone": "America/Chicago"}
```

### 7.5 Enumerated values are lowercase strings

Fields with a fixed set of values — order status, unit of measure — should be strings like
`"confirmed"` or `"kg"`, never numbers like `2`. Strings are readable in logs, they survive
reordering of your internal enum, and a value of `"confirmed"` cannot be confused with a quantity.

There is one more decision about enums that has to be made on the first day: whether callers must be
prepared for values that do not exist yet. Part 13.3 shows how a single new status value took down a
mobile app's order list, and why the defence has to be in place from version 1.

### 7.6 Decide once what `null` and a missing field mean

If some endpoints omit fields that have no value and others send them as `null`, callers must write
defensive code for both everywhere. Harbor's rule:

- **In responses**, every field defined for the resource is always present. A field with no value is
  `null`: `"delivered_at": null` until the order is delivered. Callers can rely on the key existing.
- **In `PATCH` requests**, a missing field means "leave it unchanged" and `null` means "clear it",
  which are exactly the JSON Merge Patch rules from Part 4.5.

### 7.7 A single resource is a bare object; a list is always wrapped in an object

When you return one order, the top-level JSON value is the order itself. When you return a list, it is
tempting to return a JSON array:

```json
[{"id": "inv_0b3d5f", ...}, {"id": "inv_2e81a7", ...}]
```

Six months later, restaurants have accumulated thousands of invoices and the list needs pagination
(Part 8). The response must now say whether there are more results and how to fetch them, and a bare
array has nowhere to put that. The only options are a breaking change to an object, or hiding the
pagination information in response headers that half the callers will not notice. Wrap every list in
an object from the first day, even when you do not need any metadata yet:

```json
{
  "data": [{"id": "inv_0b3d5f", ...}, {"id": "inv_2e81a7", ...}],
  "has_more": true,
  "next_cursor": "eyJjIjoiMjAyNi0xMS0zMFQxNDowNToxMloiLCJpIjoiaW52XzJlODFhNyJ9"
}
```

An object can gain new fields without breaking anyone. An array cannot.

### 7.8 Shape responses around what callers actually do with them

The order detail screen in the mobile app shows the order, its lines, its delivery status, and whether
it has been invoiced. Suppose each of those is a separate resource, and each must be fetched
separately, and some depend on IDs from earlier responses (you need the order to learn the delivery
ID). The app makes four sequential requests. On a mobile network with a 300 ms round trip, that is
4 × 300 ms = 1.2 seconds of waiting before the screen can render — more than half of the app's
2-second budget, spent on latency alone, before the server has done any work.

There are two tools for this, used together:

- **Embed what is small, bounded, and almost always needed.** An order's lines are part of the order
  in every caller's mind, and an order has at most a few hundred of them. Include them in the order
  representation.
- **Let callers request related resources explicitly** with an `expand` parameter:
  `GET /v1/orders/ord_8f2a91?expand=delivery,invoice` returns the order with the delivery and invoice
  objects inlined in place of their IDs. One round trip, 300 ms.

The opposite failure is embedding too much. If `GET /v1/orders` embedded all lines for each order in
a list of 100 orders averaging 40 lines each, every list request would return 4,000 lines, most of
which the caller does not want. So `expand` should be limited: an allowlist of what can be expanded on
each resource, and a maximum depth (Harbor allows two levels, as in `expand=invoice.payments`), so
that one request cannot ask the server to assemble an unbounded graph.

---

## Part 8 — Collections: pagination, filtering, and sorting

### 8.1 Every list is paginated from the first version

Acme Foods has 52,000 orders in its history. At roughly 2 KB of JSON per order, an unpaginated
`GET /v1/orders` would return 52,000 × 2 KB ≈ 104 MB in one response — too large for a phone, slow for
the database, and a single request that can occupy a server for seconds.

It is tempting to ship the first version without pagination because today's lists are short, and add
it "when needed". Consider what adding it later does. A caller wrote code that fetches `/v1/orders` and
assumes the response contains *all* orders. When pagination arrives, that same request returns only the
first page, with no error. The caller's code keeps running and silently processes 25 orders out of
52,000. Retrofitting pagination is a breaking change that does not look like one, which is the worst
kind. Paginate every list endpoint from the first release, even the ones that return three items today.

### 8.2 Offset pagination, and the two ways it breaks

The familiar design is **offset pagination**: the caller says how many items to skip.

```
GET /v1/orders?limit=50&offset=100
```

The server runs something like `ORDER BY created_at DESC LIMIT 50 OFFSET 100`. It is easy to build and
easy to understand, and it supports "jump to page 37". It breaks in two ways once lists grow and
change.

**It gets slower the deeper you go.** A database cannot jump to the 49,950th row; it has to find and
discard the first 49,950 rows to return the next 50. Consider an integration that syncs all 52,000 of
Acme Foods' orders in pages of 50. That is 52,000 ÷ 50 = 1,040 pages. Page *k* (counting from 0) makes
the database read 50*k* rows to skip plus 50 rows to return. Summed over all pages:

- rows skipped = 50 × (0 + 1 + 2 + … + 1,039) = 50 × (1,039 × 1,040 ÷ 2) = 50 × 540,280 = 27,014,000
- rows returned = 52,000
- total rows read ≈ **27.07 million** to deliver 52,000 rows — about **520 times** more work than the
  data itself

And the last pages, where most of that cost is concentrated, are the slowest requests in the whole API.

**It skips and repeats items when the list changes during paging.** Orders are listed newest-first. An
integration reads page 1 (orders 1 to 50) at 09:00:00. At 09:00:01, three new orders are placed. They
go to the front of the list, pushing everything else back by three. At 09:00:02 the integration
requests page 2 with `offset=50`. Position 51 now holds what used to be position 48, so the first three
orders on page 2 are the last three from page 1 — the integration sees them twice. If items are
*removed* instead (or the list is oldest-first and something before the current position is deleted),
everything shifts the other way and items are **skipped**, never returned at all. Duplicates are
annoying; skips are dangerous, because nobody notices. An accounting integration that skips an invoice
simply never records it.

### 8.3 Cursor pagination anchors each page to a value, not a position

**Cursor pagination** fixes both problems. Instead of "skip 100 items", the caller says "continue after
the last item I saw". The server returns an opaque token, the **cursor**, that encodes the sort key of
the last item on the page:

```http
GET /v1/orders?limit=50

200 OK
{
  "data": [ ...50 orders... ],
  "has_more": true,
  "next_cursor": "eyJjIjoiMjAyNi0xMS0zMFQxNDowNToxMloiLCJpIjoib3JkXzNkOWIxNCJ9"
}

GET /v1/orders?limit=50&cursor=eyJjIjoiMjAyNi0xMS0zMFQxNDowNToxMloiLCJpIjoib3JkXzNkOWIxNCJ9
```

Inside, that cursor is just the last order's creation time and ID,
`{"c":"2026-11-30T14:05:12Z","i":"ord_3d9b14"}`, encoded so callers are not tempted to read it. The
server turns it into a query that seeks straight to that point:

```sql
SELECT id, status, total, created_at
FROM   orders
WHERE  restaurant_id = $1
  AND  (created_at, id) < ($2, $3)      -- strictly after the last row the caller saw
ORDER  BY created_at DESC, id DESC
LIMIT  51;                               -- one extra row, to know whether there is a next page
```

With an index on `(restaurant_id, created_at DESC, id DESC)`, every page costs the same — one index
seek plus 51 rows — whether it is page 1 or page 1,040. The full sync now reads about 52,000 rows, not
27 million.

Three details make this correct:

- **The `id` tie-breaker.** Two orders can have the same `created_at` to the millisecond. If the cursor
  held only the timestamp, an order sharing the boundary timestamp could be skipped. Sorting by
  `(created_at, id)` makes every position unique.
- **`LIMIT 51`.** Fetching one more row than the page size tells you whether `has_more` is true without
  running a separate `COUNT(*)`. Return 50; if the 51st exists, include a `next_cursor`.
- **Inserts no longer shift anything.** The cursor says "older than this specific order", and new
  orders are newer, so they do not affect later pages.

**Treat the cursor as opaque in the contract.** Document it as "a string you pass back unchanged". If
callers are allowed to decode it, they will, and you can never change its format. Bind the cursor to
the filters and sort it was created with: if a caller sends a cursor from a `status=confirmed` query
along with `status=delivered`, reject it with `400` and the code `invalid_cursor` rather than
returning a confusing page.

**When offset pagination is still fine:** an admin screen over a small, slowly changing list where
users really do want "page 3 of 7". The problems above grow with list size and change rate. For a list
of 200 rarely changing items, offset is simpler and adequate.

### 8.4 Filtering and sorting: one grammar for the whole API

Filters are query parameters named after the fields they filter:

```
GET /v1/orders?status=confirmed&restaurant_id=rst_4c1a7e
```

Range filters need an operator. Choose a single syntax and use it everywhere. Harbor uses a bracket
suffix:

```
GET /v1/orders?created_at[gte]=2026-11-01T00:00:00Z&created_at[lt]=2026-12-01T00:00:00Z
```

(`gte` is "greater than or equal to", `lt` is "less than". HTTP clients percent-encode the brackets,
which is harmless.) Sorting uses one parameter, with a leading minus sign for descending order:
`?sort=-created_at`.

Two rules keep filters and sorts from becoming a performance problem:

- **Allow only the filters and sorts you have indexes for.** If any field can be sorted, a caller will
  sort 52,000 orders by `total`, which has no index, and every such request scans the whole table.
  Publish an allowlist and reject the rest with `400`.
- **Document the default sort as a promise.** This is the Hyrum's Law example from Part 0.2. Harbor's
  documentation states that `GET /v1/orders` without `sort` returns newest first, and that is now a
  guarantee, tested in CI.

### 8.5 Page sizes and totals

Set a default page size and a maximum: Harbor uses 25 by default and 100 at most. When a caller asks
for `limit=1000`, return `400` with an error that states the maximum. Silently returning 100 instead is
the alternative some APIs choose, but a caller who asked for 1,000 and received 100 may conclude there
are only 100 results, especially if their code checks the length of `data` instead of `has_more`.

Be careful with **total counts**. A `"total_count": 52000` field looks free but costs a `COUNT(*)` on
every page request, and for a large restaurant that count can cost more than the page itself. It is
also out of date by the time the caller reaches the last page. If callers genuinely need it, offer it
as an opt-in (`?include=total_count`) so that only the requests that need it pay for it.

### 8.6 "Everything that changed since yesterday" is its own problem

What most integrations actually want is not "all orders" but "every order that changed since my last
sync". The obvious design is a filter on the update time:

```
GET /v1/orders?updated_at[gte]=2026-11-29T02:00:00Z&sort=updated_at
```

This has a subtle gap. `updated_at` is set when a database transaction *starts* writing the row, but the
row only becomes visible to readers when that transaction *commits*. A transaction that sets
`updated_at = 02:00:00.900` and commits at `02:00:01.200` is invisible to a sync that ran at
`02:00:01.000`. The integration records "synced up to 02:00:01" and, on its next run, asks for changes
after that time. The order's `updated_at` is earlier than that, so it is never returned. The order is
missed permanently.

Two fixes are common. The simpler one is to re-read an overlap window — each sync asks for changes
since five minutes before its last high-water mark and discards anything it has already seen (by ID and
version). The more robust one is a dedicated **event feed**, `GET /v1/events?after=evt_...`, where each
event gets a strictly increasing sequence number assigned at commit time, so ordering by that number
can never miss a committed change. Part 12.4 shows the same events delivered as webhooks.

---

## Part 9 — Idempotency: making POST safe to retry

### 9.1 The duplicate-order problem, with numbers

Placing an order (`POST /v1/orders`) reaches the payment vendor, which takes 300 ms at the median and
4 seconds at the 99th percentile. The mobile app gives up after 2 seconds. Suppose measurement shows
that 1.5% of order submissions take longer than 2 seconds at peak.

At 400 submissions per second, that is 400 × 0.015 = **6 submissions every second** where the app
times out. In almost all of them, the server keeps working after the app gives up, and the order is
created and the card charged. The app, seeing only a timeout, shows "Something went wrong — try
again", and the chef taps the button again. If every one of those were retried, a three-hour lunch peak
would produce 6 × 10,800 seconds = **64,800 duplicate orders**, each with a duplicate card charge.

The app cannot avoid this by being careful, because it cannot know whether the first request
succeeded. A timeout means "I did not hear back", which is different from "it failed".
[ErrorHandling.md Part 3](ErrorHandling.md#part-3--the-only-classification-that-matters-whose-fault-and-can-i-try-again)
develops this idea in depth: **whether a retry is safe is a property of the operation, not of the
failure**. `POST` is not idempotent, so a retried `POST` is a second order. The API has to provide a
way to make it idempotent.

### 9.2 Why the server cannot detect duplicates by looking at the content

The first idea is usually: "if the same restaurant submits the same items within five minutes, treat it
as a duplicate". This fails because identical orders are often deliberate. Acme Foods has two kitchens,
and both chefs may order 40 kg of tomatoes within the same minute. The server cannot tell "the same
order sent twice" from "two orders that look the same". Only the **caller** knows whether this request
is a new intention or a repeat of an earlier one. So the caller has to say so.

### 9.3 The `Idempotency-Key` header

The caller generates a unique value for each *intention* — each time the chef taps "Place order" for a
new order — and sends it with that request and with every retry of it:

```http
POST /v1/orders HTTP/1.1
Idempotency-Key: idem_c41d0e77
Content-Type: application/json

{"restaurant_id": "rst_4c1a7e", "delivery_date": "2026-12-02", "lines": [...]}
```

A new order gets a new key. A retry of the same order reuses the same key. The key can be any unique
string; a random UUID is typical. This header is the subject of an IETF draft standard and is already
used by most large payment and commerce APIs, so callers are likely to recognise it.

### 9.4 What the server does with the key

The server records each key along with what happened, and uses that record to recognise retries:

1. **Look up the key**, scoped to the caller (two different integrations can never collide on a key).
2. **Not found:** insert a record — key, a fingerprint of the request (a SHA-256 hash of the method,
   path, and body), and status `in_progress`. The insert relies on a unique constraint, so if two
   copies of the same request arrive at the same instant, only one insert succeeds. Then do the work,
   save the response status and body in the record, and mark it `completed`.
3. **Found and `completed`, with the same fingerprint:** do nothing new. Return the saved response —
   the same status code and the same body as the first time — with a header such as
   `Idempotent-Replayed: true` so the caller can tell.
4. **Found, but with a different fingerprint:** the caller reused a key for a different request, which
   is a bug in the caller. Return `422` with code `idempotency_key_reused`. Never return the old
   response for a different request.
5. **Found and still `in_progress`:** the first attempt is still running. Return `409` with code
   `request_in_progress` and `Retry-After: 1`. The caller waits and tries again, and gets the final
   answer from step 3.

```mermaid
sequenceDiagram
    participant App as Mobile app
    participant API as Harbor API
    participant DB as Postgres
    participant PAY as Payment vendor
    App->>API: POST /v1/orders, Idempotency-Key idem_c41d0e77
    API->>DB: insert key idem_c41d0e77, status in_progress
    API->>PAY: charge 148.20 USD with the same key
    Note over App: 2 seconds pass, the app times out
    App->>API: retry POST /v1/orders, same key
    API->>DB: look up idem_c41d0e77
    DB-->>API: in_progress
    API-->>App: 409 request_in_progress, Retry-After 1
    PAY-->>API: charged
    API->>DB: insert order ord_8f2a91 and save the 201 response in one transaction
    App->>API: retry POST /v1/orders, same key
    API->>DB: look up idem_c41d0e77
    DB-->>API: completed, saved 201 response
    API-->>App: 201 Created ord_8f2a91, Idempotent-Replayed true
```

Two implementation details decide whether this actually works.

**Save the order and the response together.** If the server writes the order, then crashes before
saving the response in the key record, the retry finds an `in_progress` record with no answer. Write
the order row and the completed key record in **the same database transaction**, so they either both
exist or neither does.

**Make every step inside the operation idempotent too.** The card charge happens outside the database
transaction, at the payment vendor. If the server crashes after charging but before committing the
order, a later retry must not charge again. Harbor passes the same idempotency key on to the payment
vendor, whose own idempotency handling returns the existing charge instead of creating a new one.
That lets Harbor treat an `in_progress` record older than 60 seconds as abandoned and safely re-run the
whole operation. The key propagates through the chain; each link deduplicates.

### 9.5 How long to keep keys, and what that costs

Keys cannot be kept forever, and they do not need to be: they only need to outlive any reasonable
retry. Harbor keeps them for **24 hours** and documents that a key may be reused after that (callers
generate fresh random keys anyway, so this never happens in practice).

The storage cost, derived:

- Harbor receives about **9.5 million** order submissions a day.
- Each key record holds the key (about 36 bytes), the fingerprint (32 bytes), status and timestamps,
  and the saved response (about 1.2 KB of JSON) — call it **1.4 KB** with overhead.
- 9.5 million × 1.4 KB ≈ **13.3 GB** held at any time, since records older than 24 hours are deleted as
  new ones arrive.

That fits comfortably in a Postgres table partitioned by day (dropping yesterday's partition is far
cheaper than deleting 9.5 million rows) or in Redis with a 24-hour expiry.

### 9.6 Which endpoints need it

Every `POST` that creates something or moves money should accept an `Idempotency-Key`. For endpoints
where a duplicate is costly — orders, payments, refunds — Harbor **requires** it and rejects requests
without one with `400`. `PUT` and `DELETE` are already idempotent by definition and do not need it. A
`PATCH` that only sets fields is idempotent in effect (Part 4.5).

Ship the client side with the server side. Harbor's SDKs generate a key automatically when a create
method is called and reuse it on their own retries, so integration developers get correct behaviour
without having to understand any of this.

---

## Part 10 — Concurrency: stopping two editors from overwriting each other

### 10.1 The lost update, step by step

Idempotency protects against one caller sending the same request twice. A different problem arises when
two callers change the same resource at the same time.

At 09:00:00, Acme Foods' head chef and its manager both open order `ord_8f2a91` on different devices.
Both see version 7 of the order: tomatoes 40 kg, delivery on 2 December.

- At 09:00:20, the head chef changes the tomatoes to 50 kg, because a large booking just came in.
  The order is now version 8.
- At 09:00:25, the manager, still looking at version 7, changes the tomatoes to 30 kg, because a
  delivery from another supplier just arrived. The manager's change is saved. The order is now
  version 9, with 30 kg.

The head chef's change has disappeared. Neither person received an error. Each believes their own
number is in the order. This is called a **lost update**: the second write was based on a stale read,
and silently overwrote a change its author never saw.

`PATCH` instead of `PUT` (Part 4.4) narrows the problem — if the two people had changed *different*
fields, both changes would survive — but it cannot solve it when they change the same field, as here.

### 10.2 ETags and `If-Match`: "only apply this if nothing has changed since I looked"

HTTP has a built-in mechanism for this, called **conditional requests**. It works in two halves.

First, every response for a resource includes an **ETag** (entity tag) header — a string that changes
whenever the resource changes. Harbor uses the order's version number:

```http
GET /v1/orders/ord_8f2a91

200 OK
ETag: "7"
{"id": "ord_8f2a91", "lines": [...], ...}
```

Second, when the caller sends a change, it includes the ETag it last saw in an `If-Match` header. This
means "apply this change only if the resource is still at the version I saw":

```http
PATCH /v1/orders/ord_8f2a91/lines/ln_01
If-Match: "7"
Content-Type: application/merge-patch+json

{"quantity": "30"}
```

The server performs the check and the write atomically, in one statement, so that no other write can
slip in between them:

```sql
UPDATE orders
SET    ..., version = version + 1
WHERE  id = 'ord_8f2a91' AND version = 7;
-- 0 rows updated means someone else changed it first → 412 Precondition Failed
```

Replay the story with this in place:

```mermaid
sequenceDiagram
    participant Chef as Head chef
    participant Mgr as Manager
    participant API as Harbor API
    Chef->>API: GET order ord_8f2a91
    API-->>Chef: 200, ETag "7", tomatoes 40 kg
    Mgr->>API: GET order ord_8f2a91
    API-->>Mgr: 200, ETag "7", tomatoes 40 kg
    Chef->>API: PATCH tomatoes to 50 kg, If-Match "7"
    API-->>Chef: 200, ETag "8"
    Mgr->>API: PATCH tomatoes to 30 kg, If-Match "7"
    API-->>Mgr: 412 Precondition Failed, current ETag is "8"
    Mgr->>API: GET order ord_8f2a91
    API-->>Mgr: 200, ETag "8", tomatoes 50 kg
    Note over Mgr: The app shows that the chef changed it to 50 kg, and the manager decides
```

The manager's app now *knows* the order changed underneath it. It can show "This order was changed by
the head chef a moment ago — tomatoes are now 50 kg" and let the manager decide. No change is lost
without someone seeing it.

### 10.3 Making the check mandatory where it matters

`If-Match` is optional by default: a caller who omits it gets the old last-write-wins behaviour. For
resources where a lost update is costly, the server can require it. A request without `If-Match`
receives `428 Precondition Required`, a status code that exists for exactly this purpose.

Requiring `If-Match` on an endpoint that previously did not is a breaking change, because older clients
do not send it. Introduce it as optional, update your own apps and SDKs to always send it, measure how
many requests still arrive without it, and make it mandatory in the next major version (Part 13).

### 10.4 A trap: weak ETags, and proxies that create them

ETags come in two kinds. A **strong** ETag, `"7"`, promises the representation is byte-for-byte
identical. A **weak** ETag, `W/"7"`, only promises the two are equivalent in meaning. HTTP requires
`If-Match` to use *strong* comparison, which means a weak ETag never matches anything.

Here is how that becomes an outage. Harbor's API returns strong ETags. One day, someone enables gzip
compression at the nginx reverse proxy in front of the API, to reduce bandwidth. Because compressing a
response changes its bytes, nginx correctly downgrades the ETag to weak: `"7"` becomes `W/"7"`. Clients
store the weak ETag and send it back in `If-Match`. Every single conditional update now fails with
`412`, because a weak ETag can never satisfy a strong comparison. The change was "just compression",
made in a proxy configuration, by someone with no reason to think about concurrency control.

Two defences: test conditional updates end to end through the real proxy chain, not just against the
service; and generate ETags from a version number the server can compare itself (`version = 7`)
rather than from a hash of the body bytes, so the server can choose to accept `W/"7"` as meaning
version 7 if a proxy weakens it.

### 10.5 When you can skip it

Resources that are only ever appended to (events, audit records) and resources with a single writer (a
restaurant's notification settings, edited by one owner) gain little from conditional updates. The cost
of adding ETags is small, so many APIs add them everywhere for uniformity; but if you must prioritise,
start with resources that several people or systems edit — orders, lines, delivery details.

---

## Part 11 — Caching: letting HTTP skip the work

### 11.1 Two mechanisms: freshness and validation

HTTP caching, specified in RFC 9111, gives you two separate tools.

- **Freshness** — the server says how long a response stays valid: `Cache-Control: max-age=60`. For
  the next 60 seconds the client (or a cache in between) reuses the stored copy *without contacting
  the server at all*.
- **Validation** — after a stored copy's freshness runs out, or when the server says it must always
  check, the client asks "has this changed since the version I have?" by sending the stored ETag in an
  `If-None-Match` header. If nothing has changed, the server answers `304 Not Modified` with no body,
  and the client keeps using its copy.

Freshness saves the request entirely. Validation still makes the request, but saves the response body
and, if you implement it well, most of the server's work.

### 11.2 The kitchen tablets, with numbers

Recall the kitchen tablets: 12,000 restaurants, each refreshing the catalogue every 60 seconds, each
response 180 KB.

**Without caching:**

- Requests: 12,000 ÷ 60 s = **200 requests per second**.
- Bandwidth: 200 × 180 KB = **36 MB/s**, which is 36 × 8 = **288 Mbit/s**, all day.
- Server work: building and serialising a 180 KB catalogue 200 times a second.

Yet the catalogue changes only about six times a day. Almost every one of those 200 responses per second
is identical to the one the same tablet received a minute earlier.

**With validation (ETag and `If-None-Match`):**

```mermaid
sequenceDiagram
    participant Tab as Kitchen tablet
    participant API as Harbor API
    Tab->>API: GET /v1/catalog
    API-->>Tab: 200, ETag "pl-1842", 180 KB body
    Note over Tab: 60 seconds later
    Tab->>API: GET /v1/catalog, If-None-Match "pl-1842"
    API-->>Tab: 304 Not Modified, no body
    Note over API: price list changes, version becomes 1843
    Tab->>API: GET /v1/catalog, If-None-Match "pl-1842"
    API-->>Tab: 200, ETag "pl-1843", 180 KB body
```

- A `304` response is only headers, roughly **250 bytes**.
- Nearly all of the 200 requests per second now get a `304`: 200 × 250 bytes = **50 KB/s**, down from
  36 MB/s — over 700 times less.
- Server work also drops, *if* the ETag can be computed without building the body. Harbor's ETag is the
  restaurant's price-list version number (`"pl-1842"`), which is a single indexed lookup. The server
  compares it to `If-None-Match` and, if they match, returns `304` without touching the 180 KB
  catalogue at all. If instead the ETag were a hash of the response body, the server would have to
  build the whole body just to hash it, saving bandwidth but none of the work.

Compression is the other, independent saving: JSON typically shrinks 5 to 10 times under gzip, so the
remaining full `200` responses get smaller too. Support `Accept-Encoding: gzip` on every endpoint.

### 11.3 `private`, `public`, and the leak that `public` can cause

There are two kinds of cache between a caller and your server. A **private** cache belongs to one user —
the HTTP cache inside the mobile app or a browser. A **shared** cache serves many users — a CDN, or a
company's outbound proxy. The `Cache-Control` directives `private` and `public` say which may store a
response.

Harbor's catalogue is not the same for everyone: each restaurant has negotiated prices. The restaurant
is identified from the access token, not from the URL, so every restaurant requests the same URL,
`/v1/catalog`. Now suppose an engineer, trying to get the CDN to cache the catalogue and reduce load,
adds `Cache-Control: public, max-age=60`. The CDN stores Acme Foods' catalogue — with Acme's negotiated
prices — under the URL `/v1/catalog`. The next restaurant to request `/v1/catalog` within 60 seconds is
served Acme's prices, from the CDN, without the request ever reaching Harbor. That is a confidentiality
breach caused by a one-word header change.

The HTTP specification anticipates this. By default a shared cache must not reuse a response to a
request that carried an `Authorization` header — unless the response explicitly allows it with
`public`, `s-maxage`, or `must-revalidate`. So adding `public` "to make caching work" is precisely the
action that switches the protection off.

The directives Harbor uses, and why:

- **Per-restaurant data** (catalogue with prices, orders): `Cache-Control: private, no-cache` plus an
  ETag. `private` keeps it out of shared caches. `no-cache` — a misleading name — means "you may store
  this, but must check with the server before each reuse", which is exactly the validation flow above.
- **Sensitive data** (invoices with payment details): `Cache-Control: no-store`. This means "do not
  write it anywhere at all", including the device's disk cache.
- **Genuinely public, unchanging data** (product images at versioned URLs such as
  `/images/prd_31b7c2/v3.jpg`): `Cache-Control: public, max-age=31536000, immutable`. Because the URL
  changes whenever the image changes, the content at any given URL never changes, so it can be cached
  for a year.

### 11.4 Other things to know about caching

- **`Vary`** tells caches which request headers change the response. `Vary: Accept-Encoding` is
  standard, so a gzip response is not served to a client that cannot decompress it. Avoid
  `Vary: Authorization` as a way to make shared caching "safe" for per-user data; it creates one cache
  entry per user, which gives almost no benefit, and it relies on every cache in the chain honouring
  it correctly.
- **Do not cache server errors.** A `500` or `503` should carry `Cache-Control: no-store`, so a
  momentary failure is not served for the next minute.
- **Only `GET` and `HEAD` responses are cached in practice.** Caching is another reason why reads must
  be `GET`: a read tunnelled through `POST` can never be cached by any standard cache.

<!-- CONTINUE-3 -->
