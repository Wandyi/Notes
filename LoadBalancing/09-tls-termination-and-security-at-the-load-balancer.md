# TLS Termination and Security at the Load Balancer

Every connection to Larkspur begins with a TLS handshake, and the load balancer is usually where that
handshake ends. That makes the load balancer three things at once: the place where encryption stops
and plaintext begins, the most CPU-intensive point in the connection's life, and the first machine
an attacker on the internet can reach. Decisions that look like performance tuning — where to
terminate TLS, which certificate key type to use, whether nodes share session-ticket keys — turn out
to be security decisions, and decisions that look like security policy — which TLS versions to
accept, whether to verify backend certificates — turn out to break production in ways that look
like networking problems.

This doc covers the three places TLS can end (at the load balancer, at the backend, or both); what
a TLS 1.3 handshake does and what it costs in CPU, derived for Larkspur's 2,080 full handshakes per
second; session resumption, and why it only works if every load-balancer node shares the same keys;
how a load balancer picks a certificate, and how certificates expire; mutual TLS and forwarding the
client's identity safely; tightening TLS policy without locking out old clients; and the load
balancer's role as a shield — absorbing floods and making sure nobody can walk around it to the
origin.

The idea the doc keeps returning to:

> **The load balancer is the system's trust boundary. Everything behind it believes what the load
> balancer tells it — about who the client is, whether the connection was encrypted, and whether the
> request was allowed through — so every shortcut taken at the boundary is inherited by every
> service behind it.**

This doc owns the `T-` scenarios, `T-01` to `T-08`. For AWS depth — ACM renewal mechanics, ALB
security policies, ALB mutual TLS, WAF and Shield — see
[`../AWSLoadBalancingAutoscaling/08-tls-certificates-and-edge-security.md`](../AWSLoadBalancingAutoscaling/08-tls-certificates-and-edge-security.md);
⚠️ that collection's `T-` IDs mean different things, so citations name the collection.

---

## Three places TLS can end

**TLS** (Transport Layer Security) wraps a TCP connection in encryption and proes to the client that  
it is talking to the server it asked for. The proof is a **certificate**: a public key plus a name,
signed by a certificate authority the client trusts. The server proves it owns the certificate by
signing part of the handshake with the matching **private key**. Whoever holds the private key is,
as far as clients are concerned, the server.

A load balancer can handle TLS in three ways, and the choice decides what the load balancer can see,
what it can do, and where the private key must live.

```mermaid
flowchart LR
    subgraph T["Terminate"]
        direction LR
        c1["Client"] -->|"TLS"| lb1["Load balancer\nholds the private key"]
        lb1 -->|"plain HTTP"| b1["Backend"]
    end
    subgraph P["Pass through"]
        direction LR
        c2["Client"] -->|"TLS"| lb2["Load balancer\nforwards bytes, sees only SNI"]
        lb2 -->|"same TLS session"| b2["Backend\nholds the private key"]
    end
    subgraph R["Re-encrypt"]
        direction LR
        c3["Client"] -->|"TLS session 1"| lb3["Load balancer\nholds public cert key"]
        lb3 -->|"TLS session 2"| b3["Backend\nholds internal cert key"]
    end
```

**Terminate.** The load balancer completes the handshake, decrypts, and forwards plain HTTP (or
plain TCP) to the backend. This is the only mode in which a layer-7 load balancer can do its job —
it cannot route on a URL path it cannot read (doc 04). It also concentrates the handshake CPU and
the certificates on a small number of machines that are built for it. The cost: traffic between the
load balancer and the backend is unencrypted, and the load balancer holds the private key, so it is
the most valuable machine to compromise.

**Pass through.** The load balancer forwards the encrypted bytes without decrypting them; the backend
completes the handshake. The load balancer is now a layer-4 device for this traffic: it can balance
connections but not requests, and it can see only what is visible in the clear part of the
handshake — chiefly the **SNI** (Server Name Indication, the hostname the client asks for, sent
unencrypted in the first message). Use it when the backend must see the client's TLS session
itself: when the backend verifies client certificates, when **end-to-end encryption is a contractual**
promise, or when the load balancer should never hold the key.

**Re-encrypt.** The load balancer terminates the client's TLS, does its layer-7 work, and opens a
*second* TLS connection to the backend. You get layer-7 routing and encryption on every hop. You pay
for two handshakes per back-end connection — which is why connection pooling (doc 08) matters so
much here — and you must decide whether the load balancer actually *verifies* the backend's
certificate, which is `T-04`.

Larkspur uses all three:

| Traffic | Data centres | AWS | Why |
|---|---|---|---|
| `api.larkspur.example` | terminate on HAProxy | `lk-api-alb` re-encrypts to `docs-api` and the other services (introduced here) | path routing needs plaintext; on AWS, customer contracts promise encryption on every hop that carries document content |
| `sync.larkspur.example` | pass through the layer-4 nodes to `sync-gw`, which terminates (introduced here) | `lk-sync-nlb` TLS listener terminates (doc 01) | in the data centres, `sync-gw` held the certificate from before the layer-4 tier existed; on AWS, the NLB takes the handshake load off `sync-gw` |

When **not** to terminate at the load balancer: if the backend needs the client's certificate and
your load balancer cannot forward it safely, or if regulation says the key must live in a specific
place. Otherwise, terminate (or re-encrypt) at the load balancer, because everything else in this
primer from doc 04 onwards needs layer 7.

---

## What happens in a TLS 1.3 handshake, and where the CPU goes

Follow one new connection from a Larkspur browser to an HAProxy node in `dc-east`. TLS 1.3, the
current version, needs one round trip before the client can send its first request:

```mermaid
sequenceDiagram
    participant C as Browser
    participant H as HAProxy node, dc-east
    C->>H: ClientHello — SNI api.larkspur.example, ALPN h2, X25519 key share, signature algorithms
    Note over H: choose certificate by SNI
    Note over H: ECDHE — make own key share, derive shared secret (≈ 0.08 ms CPU)
    Note over H: sign the handshake transcript with the private key (RSA-2048 ≈ 0.67 ms, ECDSA P-256 ≈ 0.03 ms)
    H-->>C: ServerHello + key share, then encrypted — Certificate, CertificateVerify, Finished
    Note over C: verify certificate chain, hostname and signature
    C->>H: Finished, then the first HTTP request
    H-->>C: NewSessionTicket — lets this client resume later without a signature
    Note over C,H: from here on, symmetric encryption only (AES-GCM or ChaCha20)
```

Three kinds of work happen, and they cost very different amounts:

1. **Key exchange (ECDHE).** Client and server each generate a temporary key pair and combine them

   into a shared secret that nobody watching the wire can compute. Because the keys are thrown away
    afterwards, recording the traffic and stealing the server's private key later does not decrypt
    it — that property is **forward secrecy**. With the X25519 curve this costs the server two fast
    elliptic-curve operations.
2. **Authentication (the signature).** The server signs the handshake transcript with its

   certificate's private key, in the `CertificateVerify` message. This is the expensive step, and its
    cost depends almost entirely on the **key type** of the certificate. It happens only on a
    **full** handshake.
3. **Bulk encryption.** After the handshake, every byte is encrypted with a symmetric cipher.

   Modern CPUs have instructions for AES and encrypt several gigabytes per second per core, so for
    Larkspur's 180 MB/s (doc 01) bulk encryption is a rounding error.

So the CPU question reduces to: how many full handshakes per second, times the cost of one
signature with your key type.

### Measuring the signature cost

Signature speed varies by CPU, by OpenSSL version and by build, so do not trust anyone's table,
including this one. Measure it on the hardware you will run:

```bash
openssl speed rsa2048 ecdsap256      # single core; add -multi N to use N cores
```

The output reports signatures per second (`sign/s`) for each algorithm. On a recent x86 server core,
expect numbers of roughly these orders of magnitude, which the derivations below use:

```
RSA-2048 sign         ≈ 1,500 per second per core      (low thousands)
ECDSA P-256 sign      ≈ 30,000 per second per core     (tens of thousands)
RSA-4096 sign         ≈ 250 per second per core        (hundreds)
X25519 operation      ≈ 25,000 per second per core
```

### Turning 2,080 handshakes per second into cores

Recall from doc 01: Larkspur's API sees 5,200 new connections per second at peak, 60% of which
resume, leaving **2,080 full handshakes per second** — 1,040 per data centre, **87 per HAProxy
node**. Start with the signature alone, because it is the part the key type changes:

```
Signing cost, fleet-wide, at 2,080 full handshakes/s:
  RSA-2048       2,080 ÷ 1,500 per core       ≈ 1.39 cores
  ECDSA P-256    2,080 ÷ 30,000 per core      ≈ 0.069 cores
  Ratio                                       ≈ 20×
```

That is [doc 01](01-the-running-systems-and-their-numbers.md)'s "factor of about twenty". Now the whole handshake, adding the work the key type
does not change — two X25519 operations, plus parsing, transcript hashing, key derivation and
system calls, which this doc estimates at 0.1 ms (introduced here):

```
Per full handshake:
                     signature    ECDHE (2 × 0.04 ms)   other      total
  RSA-2048           0.67 ms      0.08 ms               0.10 ms    ≈ 0.85 ms
  ECDSA P-256        0.03 ms      0.08 ms               0.10 ms    ≈ 0.21 ms
  RSA-4096           4.0 ms       0.08 ms               0.10 ms    ≈ 4.2 ms

Per HAProxy node at 87 full handshakes/s:
  RSA-2048           87 × 0.85 ms      ≈ 74 ms of CPU per second    ≈ 0.074 cores
  ECDSA P-256        87 × 0.21 ms      ≈ 18 ms of CPU per second    ≈ 0.018 cores

Resumed handshakes (no signature, still ECDHE), 3,120/s fleet-wide:
                     3,120 × 0.18 ms   ≈ 0.56 cores fleet-wide
```

The honest conclusion is that **at Larkspur's steady peak, TLS handshakes are not a capacity
problem** — under a tenth of a core per node even with RSA. If someone proposes buying TLS
accelerator cards for the HAProxy tier, this arithmetic is the answer.

Handshake load matters for a different reason: it is proportional to **new connections**, not to
requests, and new connections are the quantity that spikes. Requests per second change by a factor
of 8 over a day; new connections per second can change by a factor of 100 in five seconds when
something closes a lot of connections at once. Stack the multipliers that real incidents combine:

```
Per HAProxy node, full handshakes per second, and cores at RSA-2048 / ECDSA P-256 / RSA-4096:

Steady peak, 60% resumption                       87 /s     0.07 / 0.02 / 0.37 cores
Resumption lost (60% → 0%)                 5,200 ÷ 24 = 217 /s    0.18 / 0.05 / 0.91 cores
All 12 dc-east nodes restart together; all 125,000 clients reconnect within ~5 s,
  ticket keys regenerated so nothing resumes:
                        125,000 ÷ 5 s ÷ 12  ≈ 2,083 /s    1.77 / 0.44 / 8.75 cores
```

At the bottom row, an RSA-4096 certificate turns a restart into about ++nine cores of pure handshake
work per node++, on machines that normally spend about a third of one core on it. What happens next is the
part that turns a spike into an outage: handshakes queue behind each other, clients' handshake
timeouts fire after a few seconds, ++clients retry — and every retry is another full handshake++. The
storm sustains itself after its cause is gone. That is `T-02`. The mitigations are visible in the
table: keep resumption working (next section), prefer ECDSA certificates, and never restart every
node at once ([doc 16](16-failure-modes-and-the-operations-playbook.md)'s `O-04`).

Most load balancers can hold **both** an ECDSA and an RSA certificate for the same name and choose
per client: modern clients get ECDSA, and the rare client that only supports RSA still connects.
HAProxy, NGINX and Envoy all support this (check your version's syntax). It removes the only
argument for staying RSA-only.

---

## Session resumption, and why every node must share the keys

A **resumed** handshake skips the signature. At the end of a full handshake the server sends a
**session ticket**: a blob containing the session's secret, encrypted with a key only the server
knows — the **ticket key** (often written STEK, session ticket encryption key). Next time, the client
presents the ticket; if the server can decrypt it, both sides derive new keys from the stored secret
(plus a fresh ECDHE exchange, preserving forward secrecy) and no certificate or signature is needed.
That is what Larkspur's 60% resumption rate saves: 3,120 signatures per second.

An older mechanism, **session IDs**, has the server remember sessions in a local cache instead of
handing out tickets. Tickets replaced it for multi-node deployments because a cache lives on one
machine, while a ticket can be decrypted by any machine that has the key.

### The naive deployment: each node has its own key

HAProxy, NGINX and most TLS libraries generate a random ticket key at startup if you do not give them
one. Each node then issues tickets only it can decrypt. Now recall how a client reaches an HAProxy
node in Larkspur's data centres: the layer-4 tier picks a node by hashing the connection's five-tuple
(doc 03), and a reconnecting browser uses a new source port, so its new connection lands on an
effectively random one of the 12 nodes:

```
Clients that would resume if any node could decrypt the ticket     60%
Chance the new connection lands on the node that issued it         1 ÷ 12
Resumption actually achieved                                       60% × 1/12   = 5%
Full handshakes per second, fleet-wide                             5,200 × 0.95 ≈ 4,940 /s
                                                                   (2.4× the 2,080 planned)
```

The same applies across data centres: when the global load balancer moves a client from `dc-west`
to `dc-east` (doc 11), its ticket resumes only if the two sites share keys.

```mermaid
flowchart LR
    A["Browser reconnects\nnew source port"] --> L4["L4 tier hashes five-tuple"]
    L4 --> N3["HAProxy node 3"]
    L4 --> N9["HAProxy node 9\nissued the ticket"]
    N3 --> Q{"Can node 3 decrypt\nthe ticket?"}
    Q -->|"own random key: no"| F["Full handshake\n(signature)"]
    Q -->|"shared key file: yes"| R["Resumed handshake\n(no signature)"]
```

### Shared keys, and rotating them

The fix is to give every node the same ticket keys, from a file distributed by your configuration
system or a secrets store, and to **rotate** them: a ticket key that never changes is a standing
risk, because anyone who steals it can decrypt every session resumed with it — resumption with a
long-lived key quietly gives up the forward secrecy that ECDHE provided. The usual scheme keeps
three keys: one that encrypts new tickets, plus the previous one or two so that tickets issued
before the last rotation still decrypt. Rotate on a schedule measured in hours, and distribute the
new key to every node *before* any node starts encrypting with it.

```
# HAProxy: every node loads the same file; one key encrypts, the others still decrypt
bind :443 ssl crt /etc/haproxy/certs/ tls-ticket-keys /etc/haproxy/tls-ticket-keys.txt
#   (check your version's documentation for which line in the file encrypts)

# NGINX: the first key encrypts new tickets; the rest only decrypt
ssl_session_ticket_key /etc/nginx/tickets/current.key;
ssl_session_ticket_key /etc/nginx/tickets/previous.key;
```

Envoy takes a list of session ticket keys in its TLS context, with the first used for encryption.
Managed load balancers (ALB, NLB TLS listeners) handle ticket keys for you.

⚠️ Two ways to lose resumption without noticing, both of which feed `T-02`:

- **A deploy that regenerates keys.** If the shared key file is missing from a new node image, or a
restart falls back to a random key, every outstanding ticket becomes undecryptable at once.
- **A load-balancer change that reshuffles clients.** Moving from 12 to 16 nodes, or changing the
layer-4 hash, does not break resumption *if* keys are shared — and drops it to near zero if they
are not.

Watch the resumption rate as a first-class metric. HAProxy reports it in `show info` as
`SslFrontendSessionReuse_pct`, alongside `SslFrontendKeyRate` (full handshakes per second, the
number that costs CPU). A fall from 60% to 5% is an incident before it is an outage.

One more thing resumption enables, with a warning: TLS 1.3 **0-RTT** ("early data") lets a resuming
client send its first request *with* the ticket, saving a round trip. ⚠️ An attacker who records
that first flight can replay it, so early data must only ever carry requests that are safe to
repeat. Most load balancers leave 0-RTT off by default; leave it off unless you have checked every
route it would apply to.

---

## Picking a certificate: SNI and multiple names

One HAProxy listener on port 443 in `dc-east` serves `api.larkspur.example`, `app.larkspur.example`
and `status.larkspur.example`, each with its own certificate. The client tells the server which
name it wants in the **SNI** field of the ClientHello, before any encryption, and the load balancer
picks the matching certificate. If no certificate matches, or the client sends no SNI at all, the
load balancer presents a **default certificate** — in HAProxy, typically the first one it loaded.

Almost every modern client sends SNI. The ones that do not are exactly the ones you forget: old
Java and embedded HTTP libraries, scripts that connect to an IP address, some monitoring probes and
health checkers, and network devices that inspect traffic. For them, the default certificate is
what they see. If the default is `status.larkspur.example`, an old integration client connecting to
`api.larkspur.example` without SNI gets a certificate for the wrong name and fails validation (or,
worse, has validation turned off). That is `T-03`.

SNI also matters in passthrough mode, where it is the *only* thing a layer-4 load balancer can route
on. HAProxy in TCP mode can read it (`req.ssl_sni`) and send different hostnames to different
backends without decrypting anything — so a client without SNI is not just shown the wrong
certificate; it is sent to the wrong backend.

Rules that prevent most SNI trouble:

- Make the default certificate the one for your highest-traffic name — `api.larkspur.example` —
so a client without SNI at least gets the right certificate for the most likely destination.
- Where an unknown name should be refused rather than served a default, HAProxy's `strict-sni`
rejects handshakes whose SNI matches no loaded certificate.
- Log the SNI value (`ssl_fc_sni` in HAProxy) so you can count how many connections arrive without
one before deciding.

---

## Certificates expire, and the window is shrinking

A certificate has a validity period, and when it ends every client refuses the connection at once.
There is no gradual degradation: at 00:00:01 on the expiry date, 100% of handshakes fail. `T-01` is
almost always the same story — renewal was automated for the places someone remembered, and manual
for the place nobody did.

The validity periods are getting shorter, which makes manual renewal impossible rather than merely
risky. ⚠ Under CA/Browser Forum ballot SC-081 (adopted 2025), the maximum lifetime of a publicly
trusted TLS certificate falls in steps: 200 days from March 2026, 100 days from March 2027, and 47
days from March 2029. Work out what that means for Larkspur's handful of public certificates:

```
Public certificates (api, app, status, sync, two customer-facing vanity names)   6 (introduced here)
Renewal cadence at a 47-day maximum, renewing with a week of margin               ≈ every 40 days
Renewals per year                         6 × 365 ÷ 40                            ≈ 55
                                                                                  ≈ one a week
```

A weekly manual task with a hard deadline will be missed. Automate every one of them:

- **ACME** is the protocol Let's Encrypt and other authorities use to issue and renew certificates
automatically; a client on (or near) the load balancer proves control of the domain and fetches
the new certificate before the old one expires.
- **AWS Certificate Manager (ACM)** issues and renews certificates for ALB, NLB and CloudFront, as
long as its DNS validation record stays in place. Certificates you *import* into ACM are never
renewed by ACM. The AWS collection's doc 08 covers both failure modes.
- **Loading the new certificate without dropping connections.** HAProxy can replace a certificate
in a running process through its runtime API (`set ssl cert` followed by `commit ssl cert`);
Envoy fetches certificates dynamically through its secret discovery service; NGINX picks up new
files on reload. A process restart works too, but see `T-02` for what restarting every node at once
does.

And monitor from the outside, the way a client sees it, for every hostname on every endpoint —
including the standby nodes doc 10 warns about, and `sync-gw` in the data centres, which holds its
own copy of the Sync certificate:

```bash
# Days of validity left on what api.larkspur.example actually serves, with SNI
echo | openssl s_client -connect api.larkspur.example:443 -servername api.larkspur.example 2>/dev/null \
  | openssl x509 -noout -enddate
```

Alert at 21 days and page at 7. Check the intermediate certificates in the chain too: an expired
intermediate breaks clients exactly as an expired leaf does.

---

## Mutual TLS: when the client proves who it is

Ordinary TLS authenticates the server to the client. **Mutual TLS** (mTLS) also authenticates the
client to the server: the client presents its own certificate, and the server verifies that a
trusted authority signed it. Larkspur offers mTLS to integration customers who want stronger
authentication than an API key; Halvorsen, the logistics firm sending 6,000 requests per second,
uses it (introduced here). Each customer is issued client certificates from Larkspur's own
integration certificate authority, with the customer's organisation ID in the certificate's
subject.

When the load balancer terminates TLS, the backend never sees the client certificate — the TLS
session ended at the load balancer. So the load balancer must do two jobs: **verify** the
certificate, and **tell the backend who the client is**, usually by adding HTTP headers.

```mermaid
flowchart LR
    H["Halvorsen integration\nclient certificate"] -->|"mTLS"| LB["HAProxy\n1. verify against integration CA\n2. check revocation list\n3. delete incoming identity headers\n4. add verified identity headers"]
    X["Attacker without certificate\nsends a forged X-Client-Subject"] -->|"TLS, no client cert"| LB
    LB -->|"X-Client-Subject: org=halvorsen\nX-Client-Verify: SUCCESS"| D["docs-api\ntrusts headers only from the LB"]
```

Step 3 is the one that gets forgotten. If the load balancer only *adds* the identity header when a
certificate is present, a client without a certificate can send the header itself, and the backend
— which trusts that header — believes it. The load balancer must **delete** any incoming copy of
every identity header on every request, and only then add its own. It is the same mistake as
trusting a client-supplied `X-Forwarded-For` ([doc 04](04-layer-7-load-balancing-proxies-and-http.md)'s `P-03`).

```
frontend api_https
    bind :443 ssl crt /etc/haproxy/certs/ ca-file /etc/haproxy/integration-ca.pem verify optional crl-file /etc/haproxy/integration-ca.crl
    # Never trust identity headers from the client
    http-request del-header X-Client-Subject
    http-request del-header X-Client-Verify
    # Add them only from what HAProxy itself verified
    http-request set-header X-Client-Subject %[ssl_c_s_dn]  if { ssl_c_used } { ssl_c_verify 0 }
    http-request set-header X-Client-Verify  SUCCESS        if { ssl_c_used } { ssl_c_verify 0 }
```

`verify optional` lets clients without certificates (browsers) still connect, which is why the
header deletion is mandatory rather than defensive. Two further things must also hold:

- **Revocation.** When a customer reports a leaked private key, Larkspur's CA revokes the
certificate — but revocation only takes effect where something checks it. A load balancer that
verifies signatures but never loads the CA's revocation list (`crl-file` above) keeps accepting the
leaked certificate until it expires. Distribute the revocation list to every node, refresh it on a
schedule, and alert if it goes stale.
- **The backend must only accept those headers from the load balancer.** If `docs-api` is reachable
directly — from another service, or from outside — the headers prove nothing. That is the origin
question at the end of this doc.

On AWS, an ALB supports mTLS in two modes: *verify*, where the ALB checks the client certificate
against a trust store (with optional revocation lists) and passes the verified details in headers,
and *passthrough*, where it forwards the whole client certificate chain in a header for the backend
to verify. The AWS collection's doc 08 covers both.

---

## TLS policy, and the clients it locks out

A **TLS policy** (AWS calls it a *security policy*) is the list of protocol versions and cipher
suites a listener will accept. Tightening it — dropping TLS 1.0 and 1.1, dropping ciphers without
forward secrecy or without authenticated encryption — is correct and overdue almost everywhere. It
is also the security change most likely to cause an outage, because the clients it locks out are
the ones nobody is watching: an integration written in 2016 running on an old runtime, a customer's
scanner appliance, a partner's middleware.

The clients cannot tell you in advance, so you measure before you change. HAProxy can log the
negotiated version and cipher for every connection (`ssl_fc_protocol`, `ssl_fc_cipher`); a week of
logs grouped by version, cipher and client identity tells you exactly who will break. When Larkspur
measured before dropping TLS 1.1:

```
Integration connections negotiating TLS 1.1 (measured over 7 days)     0.3%
Distinct customers behind them                                          14 (introduced here)
Browser connections negotiating TLS 1.1                                 ≈ 0
```

0.3% sounds like nothing, and it is 14 customers whose integrations would stop working at the moment
of the change, each with a support ticket and some with contracts. The playbook that avoids `T-05`:

1. Measure, by client identity, for at least a week (monthly batch jobs exist).
2. Contact each affected customer with a date.
3. If some cannot upgrade in time, give them a temporary separate hostname with the old policy, so

   the main hostname can be tightened on schedule, and put an expiry date on the exception.
4. Change the policy, then watch handshake failures by client identity for the first days.

On AWS, handshake failures appear as `ClientTLSNegotiationErrorCount` on an ALB; in HAProxy, as
connection errors in the logs with no request.

---

## The load balancer as a shield

Because the load balancer is the first machine an internet client reaches, it is also the first
machine an attacker reaches. A good load-balancer tier absorbs a large class of attacks cheaply,
provided you know which layer each attack targets — because each layer has its own defence, and a
defence at the wrong layer does nothing.

```mermaid
flowchart TB
    V["Volumetric floods\n(gigabits of junk)"] --> D1["Upstream scrubbing or\nprovider DDoS protection"]
    S["SYN floods\n(half-open connections)"] --> D2["SYN cookies in the kernel\n(W-07 in doc 02)"]
    CF["Connection floods\n(completed, idle connections)"] --> D3["maxconn, per-source limits,\nshort request timeouts"]
    TH["TLS handshake floods\n(cheap hellos, costly signatures)"] --> D4["ECDSA certificates,\nhandshake rate limits"]
    L7["Request floods and slow clients\n(valid HTTP)"] --> D5["Rate limits per API key,\nWAF rules, timeout http-request"]
```

**Volumetric floods** — enough traffic to fill your links — cannot be stopped by any machine behind
the link they fill. They are stopped upstream, by a scrubbing service or your cloud provider's
network (AWS Shield on AWS).

**SYN floods** send connection openings with forged source addresses and never complete the
handshake, trying to fill the table of half-open connections. Linux's **SYN cookies** encode the
connection state in the sequence number instead of storing it, so the table cannot fill;
`net.ipv4.tcp_syncookies` is enabled by default and switches on when the queue overflows. Doc 02
owns this, as `W-07`.

**Connection floods** complete the TCP handshake from real addresses and then hold the connections
open doing nothing, trying to exhaust the load balancer's connection slots. HAProxy's `maxconn` caps
connections per process so that the machine stays up when the cap is reached; a short
`timeout http-request` closes connections that do not send a complete request quickly ([doc 04](04-layer-7-load-balancing-proxies-and-http.md)'s
slow-client scenario, `P-04`); and per-source limits cap what one address can hold.

**TLS handshake floods** exploit an asymmetry. In TLS 1.3 the server signs in its very first reply,
before the client has proved anything, while the attacker's cost to send a ClientHello is a few
hundred bytes — it can even reuse the same key share for every hello. Compare the costs:

```
Attacker: one core sending ClientHellos with fresh X25519 key shares     ≈ 25,000 /s
          (and far more if it reuses a single key share)
Server CPU to answer them:
  RSA-2048         25,000 × 0.85 ms      ≈ 21 cores
  ECDSA P-256      25,000 × 0.21 ms      ≈ 5.3 cores
```

One attacker core can occupy twenty server cores with an RSA certificate, about five with ECDSA.
This is the security reason to prefer ECDSA, on top of the capacity reason. The attacker does have
to complete a real TCP handshake first, so it cannot forge source addresses — which is what makes
per-source rate limits useful here.

**Request floods** send valid HTTP. Only layer 7 can tell them apart from real traffic, using rate
limits, a **WAF** (web application firewall, which matches requests against attack patterns), and
bot detection. And here Larkspur's numbers contain a trap:

```
Halvorsen                         6,000 req/s from 3 source IPs (doc 01)
Per source IP                     6,000 ÷ 3                       = 2,000 req/s
A "sensible" per-IP limit of      500 req/s
Halvorsen's traffic rejected      (2,000 − 500) ÷ 2,000          = 75%
```

⚠️ A per-IP rate limit sized for a typical client blocks three-quarters of your largest customer's
traffic, and every company whose employees share one corporate NAT address looks like one very busy
client. Rate-limit per API key or per authenticated customer where you can; where you must limit
per IP, set the limit from measured per-IP traffic and keep an allowlist for known integration
addresses.

HAProxy implements per-source tracking with **stick tables** — in-memory tables keyed by source
address (or any other key) that count connections and request rates:

```
frontend api_https
    # Count new connections and requests per source over 10 s windows
    stick-table type ip size 1m expire 60s store conn_rate(10s),conn_cur,http_req_rate(10s)
    tcp-request connection track-sc0 src
    # Known integration NAT addresses are exempt; the list is maintained from measured traffic
    tcp-request connection accept if { src -f /etc/haproxy/integration-ips.lst }
    tcp-request connection reject if { sc0_conn_cur gt 500 } || { sc0_conn_rate gt 300 }
    http-request deny deny_status 429 if { sc0_http_req_rate gt 5000 }
```

The thresholds above are illustrations; set yours from a week of measured per-source traffic at the
95th or 99th percentile, with headroom.

---

## Protecting the origin: nobody walks around the shield

Every protection at the load balancer — the WAF rules, the rate limits, the mTLS identity, the TLS
policy — applies only to traffic that passes through the load balancer. If a backend, or a second
load balancer, is reachable by another path, an attacker uses that path instead. The machine behind
the shield is called the **origin**, and **origin bypass** — reaching it without going through the
protections in front of it — is `T-07`.

The defences, from strongest to weakest:

1. **Network reachability.** The origin accepts connections only from the load balancer. In the data

   centres that is a firewall rule allowing only the HAProxy nodes to reach the backends. On AWS, the
    backends' security group allows inbound traffic only from the ALB's security group; an ALB that
    sits behind a CDN allows only the CDN's published address ranges (AWS publishes a managed prefix
    list for CloudFront).
2. **A secret the load balancer adds.** The CDN or front load balancer adds a header with a secret

   value, and the origin rejects requests without it. Rotate the secret like a password. It is a
    useful second layer, but on its own it is only as good as the secret's confidentiality.
3. **Authentication at the origin**, such as mTLS from the load balancer to the backend, so that only

   holders of the load balancer's client certificate are accepted.

Larkspur's version of the bypass came from its migration, not from a misconfiguration anyone made on
purpose. When `api.larkspur.example` moved to `lk-api-alb` with AWS WAF rules attached, the
data-centre VIPs stayed up for rollback — and an old `api-dc.larkspur.example` record still pointed
at them. The data-centre stack had no WAF. Anyone who found the record (and old DNS records are easy
to find) could send traffic that the new rules would have blocked. The fix is to treat every address
that reaches an origin as part of the attack surface, and to retire or protect old paths as part of
the migration checklist, not after it.

---

## The TLS and security failure catalogue

| Group | Scenarios |
|---|---|
| Certificates and names | `T-01`, `T-03`, `T-05` |
| Handshake capacity and floods | `T-02`, `T-08` |
| Trust and identity | `T-04`, `T-06`, `T-07` |

### T-01 · Certificate expiry

**What you see.** At one moment, every new connection to one hostname fails. Browsers show a
certificate error; integrations log "certificate has expired" or a generic handshake failure;
existing connections keep working until they reconnect. For Sync, 420,000 agents fail to reconnect
and retry, which adds `C-03`'s storm to the outage.

**Mechanism.** A certificate's validity ended and renewal did not happen, or happened but the new
certificate was not loaded everywhere. Typical gaps: an endpoint outside the automated set (Larkspur's
`sync-gw` in the data centres held its own copy), a standby node never updated ([doc 10](10-high-availability-of-the-load-balancer-tier.md)'s `R-07`), an
ACM import that ACM never renews, an expired intermediate in the chain.

**Confirm it.** `openssl s_client -connect <host>:443 -servername <host>` piped into
`openssl x509 -noout -enddate` against every node's address, not just the DNS name, because the
expired copy may be on one node. Handshake-failure counts by listener jump from zero to most
connections at a precise time.

**Recover.** Install a valid certificate on every endpoint that serves the name — through the
runtime API, or with a rolling restart. ⚠️ Do not restart every node at once to load it; that adds a
reconnect storm with no resumption (`T-02`). For Sync, expect agents to return over minutes as their
backoff expires.

**Prevent.** Automate issuance and renewal (ACME or ACM) for every certificate, monitor expiry from
outside for every hostname on every endpoint, alert at 21 days and page at 7. With public
certificate lifetimes falling to 47 days by 2029, about one renewal a week for Larkspur: manual
steps are not an option. Cost: building and testing the automation once.

### T-02 · Handshake CPU saturation after session resumption is lost

**What you see.** After a deploy, a load-balancer change, or a mass reconnect, load-balancer CPU
jumps and stays high; handshake latency climbs; clients time out during connection setup while
requests on existing connections are fine. The resumption rate metric has fallen sharply.

**Mechanism.** Every connection that cannot resume needs a signature. Resumption falls from 60% to
near zero when nodes stop sharing ticket keys (5% with 12 nodes each holding its own key) or when a
restart regenerates them. Full handshakes per HAProxy node go from 87 per second to 217 at steady
peak, and to about 2,083 if all 12 `dc-east` nodes restart together — 1.8 cores at RSA-2048 and
8.75 cores at RSA-4096 per node. Clients that time out retry with new full handshakes, so the
overload sustains itself. Derived in the handshake and resumption sections.

**Confirm it.** HAProxy `show info`: `SslFrontendSessionReuse_pct` (resumption) and
`SslFrontendKeyRate` (full handshakes per second) — a falling first and rising second together is
this. Check that every node's ticket key file has the same checksum. Test from a client:
`openssl s_client -sess_out` on one connection, then `-sess_in` on a second, which reports whether
the session was reused.

**Recover.** Restore shared ticket keys on every node (identical file, reload one node at a time).
Shed new connections at the edge with a per-source handshake rate limit so existing users stay
served, rather than letting every handshake queue. ⚠️ Do not restart all nodes to "reset" them; each
restart regenerates nothing useful and causes another full-handshake storm.

**Prevent.** Shared, rotated ticket keys distributed before use, across nodes and across sites;
ECDSA certificates (with RSA only as a fallback for old clients); restarts and reloads spread over
time (HAProxy's soft stop with `close-spread-time`); and an alert on the resumption rate. Cost: a
key-distribution job and a rotation procedure.

### T-03 · Missing SNI → clients get the default certificate

**What you see.** A specific set of clients — an old integration library, a monitoring probe, a
partner's appliance — fails with a hostname-mismatch error, or is routed to the wrong backend in
passthrough mode, while browsers work.

**Mechanism.** These clients send no SNI (or connect by IP address), so the load balancer presents
its default certificate, which is for a different name, or a passthrough load balancer cannot choose
a backend by name. Described in the SNI section.

**Confirm it.** Log `ssl_fc_sni` in HAProxy and count connections where it is empty, grouped by
source. Reproduce with `openssl s_client -connect <ip>:443` *without* `-servername` and check which
certificate comes back.

**Recover.** Make the default certificate the one the SNI-less clients need (usually the main API
name), or give the old clients a dedicated address whose only certificate is the right one.

**Prevent.** Choose the default certificate deliberately, log missing SNI, and use `strict-sni` on
listeners where an unknown name should be refused. Cost: little; the hard part is finding the
clients.

### T-04 · Re-encryption without verifying backend certificates

**What you see.** Usually nothing — which is the problem. A security review or a penetration test
finds that the load balancer would happily complete TLS with any server presenting any certificate
on a backend's address.

**Mechanism.** Re-encryption encrypts the back-end hop, but if the load balancer does not verify the
backend's certificate, it protects only against passive eavesdropping. Anyone able to redirect
traffic inside the network — a compromised host taking over an address, a poisoned internal DNS
record — can impersonate a backend and read everything. In HAProxy the setting is `verify none` on a
server line, often added to silence the error HAProxy gives when verification is on and no CA file
is configured. An AWS ALB does not validate target certificates at all, by design, relying on the
VPC's network isolation.

**Confirm it.** Read the server lines: `ssl verify none`, or `ssl` with no `ca-file`. Point one
backend address at a host with a self-signed certificate in a test environment and see whether the
load balancer still sends it traffic.

**Recover.** Nothing urgent breaks, so fix it properly rather than quickly: issue backend
certificates from an internal CA and switch to `verify required ca-file <internal-ca>` with a name
check (`verifyhost`), one backend pool at a time.

**Prevent.** An internal CA with automated issuance, verification on by default in the load-balancer
template, and — on AWS, where the ALB will not verify — network controls that ensure only the ALB
can reach the targets, or a service mesh with mTLS between services (doc 12). Cost: running a CA
and its automation.

### T-05 · Tightening the TLS policy breaks old clients

**What you see.** Immediately after a TLS policy change, a small number of customers report that
their integrations fail with handshake errors. Your overall error rate barely moves; your support
queue fills.

**Mechanism.** The new policy no longer offers any version or cipher those clients support. At
Larkspur, dropping TLS 1.1 would have cut off 0.3% of integration connections, belonging to 14
customers. Described in the TLS-policy section.

**Confirm it.** Handshake failures by client identity or source address since the change (ALB
`ClientTLSNegotiationErrorCount`; HAProxy connection errors with no request). From a test machine,
`openssl s_client -connect <host>:443 -tls1_1` succeeds before and fails after.

**Recover.** Restore the previous policy, or — better — serve the affected clients from a temporary
separate hostname with the old policy, so the main listener stays tightened. ⚠️ Rolling back the main
listener re-opens the weaker protocol for everyone; prefer the separate hostname.

**Prevent.** Measure negotiated versions and ciphers by client for a week before any change, contact
the clients, give a date, and put an expiry on every exception. Cost: a week of logs and some
customer communication.

### T-06 · mTLS client identity not forwarded, spoofable, or never revoked

**What you see.** One of three things. Backends cannot tell which customer a certificate-authenticated
request came from. Or a security test shows that a request *without* a client certificate is
treated as a known customer. Or a customer reports a leaked key, the certificate is revoked, and the
leaked certificate still works.

**Mechanism.** The load balancer terminates mTLS, so only it sees the certificate. If it does not add
identity headers, backends know nothing; if it adds them without first deleting client-supplied
copies, anyone can forge them (with `verify optional`, browsers without certificates can connect and
send any header they like); if it never loads the CA's revocation list, revocation has no effect.
Described in the mTLS section.

**Confirm it.** Send a request with no client certificate and a forged `X-Client-Subject` header to a
test endpoint that echoes headers; if the forged value arrives, the strip is missing. Check that the
`crl-file` (or the ALB trust store's revocation list) exists, is current, and contains a known
revoked serial; then connect with that revoked test certificate.

**Recover.** Add `http-request del-header` for every identity header before any `set-header`, and
deploy the current revocation list to every node.

**Prevent.** A load-balancer template that always strips then sets identity headers; revocation
lists distributed on a schedule, with an alert when they are older than their refresh interval;
backends that accept identity headers only from load-balancer addresses. Cost: small, plus the CRL
distribution job.

### T-07 · Origin bypass around the CDN or WAF

**What you see.** Traffic reaching backends that does not appear in the WAF's or CDN's logs; attacks
the WAF should block succeeding; or a security scan that reaches a backend or an old load balancer
directly from the internet.

**Mechanism.** The origin is reachable by a path that does not pass through the protections. At
Larkspur, the data-centre VIPs stayed up during the AWS migration with an old DNS record pointing at
them, and the data-centre stack had no WAF. Described in the origin section.

**Confirm it.** From outside your network, connect directly to every backend address and every old
load-balancer address you know of; any `200` is an open bypass. Compare request counts at the origin
with request counts at the protecting layer — a gap is traffic coming another way.

**Recover.** Restrict the origin's network access to the protecting layer's addresses (security
group, firewall), then remove stale DNS records.

**Prevent.** Origins accept connections only from the load balancer or CDN, as a network rule; a
secret header as a second layer; and an inventory of every address that reaches an origin, reviewed
at every migration step. Cost: maintaining the allowlists as the protecting layer's addresses change.

### T-08 · Connection flood or L7 DDoS exhausts the load balancer

**What you see.** Load-balancer connection counts at their limit (`maxconn`), CPU high with handshake
work, new legitimate connections refused or slow, while backend load may even be *lower* than usual
because the load balancer is busy with traffic that never becomes a valid request.

**Mechanism.** Attackers complete TCP handshakes from real addresses and either hold connections idle
or force full TLS handshakes, which cost the server about 20 times what they cost the attacker with
an RSA certificate. Or they send valid HTTP at a rate that exhausts backends. A short request timeout
helps by forcing the attacker to keep paying: holding 355,000 idle connections against a 10-second
`timeout http-request` costs it 35,500 new connections per second, each with a handshake — about 0.6
cores per HAProxy node with ECDSA, 2.5 with RSA — and that rate is what per-source limits catch.

**Confirm it.** Per-source connection counts and rates from the stick table (`show table` on the
HAProxy runtime API); a large number of connections that never send a request (logged as client
timeouts in the request phase, termination state `cR`); a request mix that does not match normal
traffic.

**Recover.** Engage upstream scrubbing or the provider's DDoS response for volumetric traffic; tighten
per-source connection and handshake limits; lower `timeout http-request`; add WAF rules matching the
attack's requests. ⚠️ Before tightening per-IP limits, exempt known integration NAT addresses —
Halvorsen alone sends 2,000 requests per second from each of three addresses.

**Prevent.** Defences at each layer (scrubbing, SYN cookies, `maxconn`, per-source limits, short
request timeouts, rate limits per API key, WAF), ECDSA certificates to shrink the handshake
asymmetry, and load-balancer capacity sized for a flood on top of peak, not just for peak. Cost:
capacity held in reserve, and maintaining the integration allowlist.

---

## What to take away

1. **Terminate, pass through, or re-encrypt is a choice about what the load balancer can see and

   where the private key lives.** Layer-7 routing needs termination; end-to-end promises need
    passthrough or re-encryption; re-encryption without verification protects only against
    eavesdropping.
2. **A handshake's CPU is almost all the signature, and the certificate's key type sets it.**

   RSA-2048 costs about 20 times ECDSA P-256 to sign — measure with `openssl speed` on your own
    hardware — and RSA-4096 several times more again.
3. **At steady state, handshakes are cheap; in storms, they are the bottleneck.** Larkspur's 87 full

   handshakes per second per HAProxy node cost under a tenth of a core, but a restart of every node
    with lost resumption asks for about 2,083 per second per node.
4. **Resumption only works if every node can decrypt every ticket.** With 12 nodes and unshared keys,

   a 60% resumption rate becomes 5%. Share ticket keys across nodes and sites, rotate them, and watch
    the resumption rate as a metric.
5. **The default certificate is what clients without SNI see.** Choose it on purpose and log missing

   SNI.
6. **Certificate expiry is a hard cliff, and lifetimes are shrinking to 47 days.** Automate every

   certificate, including the ones on the endpoints nobody remembers, and monitor expiry from
    outside on every node.
7. **A load balancer that forwards client identity must delete incoming copies of the identity

   headers first,** and must load the revocation list, or mTLS proves nothing to the backend.
8. **Measure who negotiates which TLS version before tightening policy.** 0.3% of connections can be

   14 customers.
9. **Each kind of attack has a defence at its own layer.** Rate limits keyed on IP addresses will block

   your largest customers before they block an attacker; key them on identity where you can.
10. **The shield only protects traffic that passes through it.** Origins must accept connections only

    from the load balancer, and every old path — including the ones left up for rollback — is part
      of the attack surface.

Next: [10-high-availability-of-the-load-balancer-tier.md](10-high-availability-of-the-load-balancer-tier.md),
which asks what happens when the load balancer itself fails, and how a tier of load balancers is
kept available.
