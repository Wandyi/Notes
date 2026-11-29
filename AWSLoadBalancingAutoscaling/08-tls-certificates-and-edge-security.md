# TLS, Certificates, and Edge Security — Where Encryption Ends, Who Can Reach the Origin, and What the Firewall Actually Sees

TLS on a load balancer is usually treated as a checkbox: attach a certificate, pick a security
policy, move on. In a design review or a staff interview, that checkbox opens into three questions
that have nothing to do with cryptography and everything to do with how production systems fail:

1. **Where does each encrypted session begin and end, and what does each one cost?** A request to
   Riverbend's storefront passes through up to three separate TLS sessions, and each one has a
   different owner, a different certificate, and a different bill.
2. **What keeps certificates valid without a human remembering to do something?** Almost every
   certificate outage is an expiry, and almost every expiry is a renewal that silently stopped
   working months earlier.
3. **Who can reach your load balancer without passing through your controls?** A web application
   firewall (WAF) in front of a load balancer protects you only if the load balancer cannot be
   reached any other way — and only if the WAF can see the real client address.

The thread through this doc is that **most edge-security incidents are not cryptographic failures.**
They are a validation record somebody deleted, an old client nobody inventoried, a load balancer
reachable from the whole internet, and a rate limit counting the wrong IP address. Each of those is
in the failure catalogue at the end, with the arithmetic that shows when it bites.

Terms used throughout, defined once here:

- **TLS termination** — the point where an encrypted connection is decrypted. Whatever sits there
  holds the private key and sees plaintext.
- **Certificate** — a public key plus the names it is valid for, signed by a certificate authority
  (CA). **ACM** (AWS Certificate Manager) issues and renews certificates for use on AWS load
  balancers and CloudFront; you never see the private key.
- **SNI** (Server Name Indication) — the hostname a client puts in its first TLS message so that a
  server hosting many names can pick the right certificate.
- **Security policy** — on an ALB or NLB listener, the named set of TLS protocol versions and cipher
  suites the listener will agree to.
- **Origin** — the server CloudFront fetches from when it cannot answer from cache. For Riverbend,
  the origin is `rb-public-alb`.
- **WAF** — AWS WAF, a rules engine attached to a CloudFront distribution, an ALB, or an API Gateway
  stage, which inspects each HTTP request and allows, blocks, counts, or challenges it.

## The three TLS sessions in Riverbend's request path

Start by drawing the path, because "do we use TLS?" has three separate answers on it. The diagram
below shows a browser request to `shop.riverbend.com`. Look at where each session starts
and ends, and which certificate each one presents.

```mermaid
flowchart LR
    B["Browser"] -->|"TLS session 1\ncert: shop.riverbend.com"| CF["CloudFront edge"]
    CF -->|"TLS session 2\ncert: origin.shop.riverbend.com"| ALB["rb-public-alb\n(us-east-1)"]
    ALB -->|"session 3: plain HTTP\ninside the VPC"| P1["checkout-api pod"]
    ALB -->|"session 3: plain HTTP"| P2["catalog-search instance"]
    subgraph Edge["Owned by CloudFront"]
        CF
    end
    subgraph Region["Owned by Riverbend's VPC"]
        ALB
        P1
        P2
    end
```

Reading it left to right:

- **Session 1, browser → CloudFront.** The browser validates the certificate for
  `shop.riverbend.com`. This certificate lives in ACM in `us-east-1` (CloudFront only accepts ACM
  certificates from that Region). CloudFront terminates TLS here, so it sees every request in
  plaintext — which is what lets it cache, compress, and run WAF rules.
- **Session 2, CloudFront → ALB.** CloudFront opens its own TLS connection to the origin domain
  name, `origin.shop.riverbend.com`, and validates the ALB's certificate against that name. If the
  name does not match, CloudFront refuses the connection and the browser sees a 502 (`T-07`).
  CloudFront keeps these connections open and reuses them across many browser requests, which
  matters for cost below.
- **Session 3, ALB → targets.** Riverbend sends plain HTTP inside the VPC. That is a deliberate
  choice, not an omission: the traffic never leaves Riverbend's private subnets, and re-encrypting
  it costs CPU on 3,100 pods. Teams with a compliance requirement for "encryption in transit
  everywhere" use HTTPS target groups instead.

⚠️ **The ALB does not validate the certificate a target presents.** If you configure an HTTPS
target group, the ALB encrypts the hop but accepts a self-signed or expired target certificate. So
re-encryption to targets gives you confidentiality on the wire, not proof that you are talking to
the right target. If an auditor asks whether the ALB authenticates its backends, the accurate answer
is no; authentication between services is a job for a service mesh or application-level mTLS.

### When to terminate TLS on an NLB instead, or not at all

A Network Load Balancer gives you a choice the ALB does not: it can terminate TLS (a TLS listener)
or pass encrypted bytes straight through to the target (a TCP listener on port 443). The decision
is about who needs to see plaintext and whether the client's certificate must reach the application.

```mermaid
flowchart TD
    Q1{"Does anything in front of the\napp need to read HTTP?\n(routing, WAF, auth)"} -->|yes| ALB1["Terminate on ALB\n(HTTPS listener)"]
    Q1 -->|no| Q2{"Must the app itself see the\nclient certificate or own the key?"}
    Q2 -->|yes| TCP["NLB TCP listener on 443\npass-through, app terminates"]
    Q2 -->|no| Q3{"Need static IPs or\nnon-HTTP protocol?"}
    Q3 -->|yes| TLS["NLB TLS listener\n(ACM cert on the NLB)"]
    Q3 -->|no| ALB1
    TCP --> N1["Note: you lose NLB TLS metrics\nand must rotate certs in the app"]
    TLS --> N2["Note: TLS listener idle timeout\nis fixed at 350 s, see N-02"]
```

Riverbend uses all three branches. The storefront terminates on the ALB because it needs
path-based routing across 52 target groups. The partner API (`rb-partner-nlb`) uses an NLB TLS
listener because 1,900 seller integrations allowlist its three static Elastic IPs — an ALB's IP
addresses change as it scales (`L-01` in [doc 02](02-the-elb-family-and-how-each-is-built.md)). The
logistics partners on PrivateLink are being moved to TCP pass-through so that their application can
verify client certificates itself.

## What a TLS handshake costs, and why CloudFront in front of the ALB changes the bill

A TLS handshake is the expensive part of a connection: an asymmetric key exchange and, for a new
session, certificate validation. The ALB does this work for you, but AWS charges for it through the
**new connections** dimension of the Load Balancer Capacity Unit (LCU — the unit ALB usage is billed
in; one LCU covers 25 new connections per second, 3,000 active connections per minute, 1 GB of
processed bytes per hour, or 1,000 rule evaluations per second, and you pay for whichever dimension
is highest).

Compare two designs for Riverbend's evening peak. The numbers for the CloudFront design come from
[doc 01](01-the-running-systems-and-their-numbers.md); the browser-facing numbers rest on one stated
assumption — that a browser connection carries about 10 requests before it closes.

```
Edge request rate at peak                        64,300 req/s
Requests per browser connection (assumption)          10
New browser TLS handshakes per second   64,300 / 10 =  6,430 /s

Design A — browsers connect straight to the ALB
  new-connection LCU           6,430 / 25            =    257 LCU

Design B — CloudFront terminates browsers, reuses origin connections
  new connections to the ALB (measured, doc 01)      =  1,150 /s
  new-connection LCU           1,150 / 25            =     46 LCU
```

So CloudFront absorbs about **82%** of the handshake load (`1 − 1,150/6,430 = 0.82`) before you count
caching at all. It does this because it keeps a pool of long-lived, reused connections to the origin
instead of one connection per browser. (Riverbend's ALB bill is actually set by the rule-evaluation
dimension, 972 LCU at peak — `M-01` in [doc 18](18-cost-of-load-balancing-and-scaling.md) — so this
saving shows up as headroom on the connection dimension rather than as dollars. The point here is
the mechanism: putting a connection-pooling edge in front of a load balancer converts many short
handshakes into few long ones.)

On an NLB TLS listener the arithmetic is similar but the unit is smaller. A Network LCU (NLCU) covers
**50** new TLS connections per second. `rb-partner-nlb` sees about 180 new TLS connections per second
at peak from seller integrations that reconnect for every batch, which is `180 / 50 = 3.6` NLCU on that
dimension — small, but it doubles every time a large seller's integration library stops reusing
connections.

The diagram below shows where, inside a single handshake, the ALB decides which certificate to
present. That decision is what the next section is about.

```mermaid
sequenceDiagram
    participant C as Client
    participant A as rb-public-alb listener 443
    participant ACM as ACM key store
    C->>A: ClientHello (SNI = origin.shop.riverbend.com, TLS 1.3, ciphers)
    A->>A: Match SNI against listener certificates
    alt exact or wildcard match found
        A->>ACM: Use private key for the matched certificate
    else no SNI or no match
        A->>ACM: Use the listener's default certificate
    end
    A->>A: Pick protocol and cipher allowed by the security policy
    A-->>C: ServerHello + certificate chain
    C->>C: Validate chain and hostname
    C->>A: Finished
    Note over C,A: Policy mismatch fails here, counted in ClientTLSNegotiationErrorCount
```

## Certificates on the listener: SNI, the default certificate, and the quota

An HTTPS listener on an ALB has one **default certificate** and can hold additional certificates
selected by SNI. When a ClientHello arrives, the ALB picks the best match for the requested name —
an exact name beats a wildcard — and, if the client supports it, prefers an ECDSA certificate over an
RSA one when both match. Clients that send **no** SNI, or a name that matches nothing, get the
default certificate.

Riverbend's storefront listener holds 14 certificates: `*.shop.riverbend.com` as the default, the
apex `shop.riverbend.com`, `origin.shop.riverbend.com` for CloudFront, and eleven country-specific
marketplace domains. The default quota is **25 certificates per ALB** excluding the default one
(adjustable; check Service Quotas for your account). Riverbend is at 14 of 25, which is fine — but a
plan to add 20 more country domains would hit the quota, and the usual fixes (a SAN certificate
covering several names, or a second ALB) both have consequences worth deciding deliberately rather
than at the moment the 26th certificate fails to attach.

⚠️ **The default certificate is what non-SNI clients see.** Very old HTTP libraries, some embedded
devices, and some monitoring probes do not send SNI. If your default certificate does not cover the
name they connect to, they get a name-mismatch error that nobody else sees (`T-09`).

## ACM: how managed renewal actually works

ACM's promise is that you never renew a certificate by hand. That promise has conditions, and the
outages happen when a condition quietly stops being true.

When you request a public certificate and choose **DNS validation**, ACM gives you a CNAME record for
each name on the certificate — for example:

```
_1a2b3c4d5e6f.shop.riverbend.com.  CNAME  _9f8e7d6c5b4a.zfyfvmchrl.acm-validations.aws.
```

You publish it in your DNS. ACM checks it, issues the certificate, and **keeps checking it for the
life of the certificate.** When renewal time arrives, ACM re-validates every name by looking up the
same CNAME. If the record is there and the certificate is in use (associated with a load balancer,
CloudFront distribution, or other integrated service), ACM issues a new certificate and swaps it in
behind the same ARN. Nothing on your listener changes; no deploy happens.

The flowchart below is the renewal decision as it actually runs. The failure exits on the right are
the ones that cause outages.

```mermaid
flowchart TD
    S["Renewal window opens\n(weeks before NotAfter)"] --> U{"Certificate in use by\nan integrated service?"}
    U -->|no| X1["Not renewed automatically\nACM notifies, cert will expire"]
    U -->|yes| V{"Validation method?"}
    V -->|email| X2["Waits for a human to click\nthe approval email"]
    V -->|DNS| R{"Every name's validation\nCNAME still resolves?"}
    R -->|yes| OK["New cert issued behind\nthe same ARN, no deploy"]
    R -->|"no (record deleted)"| P["RenewalStatus = PENDING_VALIDATION\nACM retries and emits events"]
    P --> F{"Record restored\nbefore NotAfter?"}
    F -->|yes| OK
    F -->|no| X3["Certificate expires\nevery client fails TLS"]
```

Three details matter for operating this at Riverbend's scale:

- **Certificates are getting shorter-lived.** ⚠ **version** — under CA/Browser Forum ballot SC-081,
  the maximum lifetime of publicly trusted certificates drops to 200 days from 15 March 2026, 100 days
  from March 2027, and 47 days from March 2029. ACM handles the renewals, so the work does not grow,
  but **the time between a broken renewal condition and an outage shrinks.** With 13-month
  certificates, a validation record deleted today might not cause an outage for a year — long enough
  that nobody connects the two. With 200-day certificates it happens within months; with 47-day
  certificates, within weeks. Check ACM's documentation for the current renewal window, because it
  moves with the lifetime.
- **ACM publishes the signals you need.** The `DaysToExpiry` metric in the `AWS/CertificateManager`
  namespace, one per certificate, and EventBridge events when a certificate approaches expiry or when
  renewal needs action. An alarm on `DaysToExpiry < 30` turns a silent failure into a ticket a month
  ahead.
- **Imported certificates are never renewed by ACM.** If a team imported a certificate from another
  CA (common for extended-validation certificates or names ACM cannot validate), ACM stores it and
  attaches it but will let it expire (`T-06`).

This alarm is the single highest-value line of TLS configuration you can write:

```bash
aws cloudwatch put-metric-alarm \
  --alarm-name acm-days-to-expiry-shop-wildcard \
  --namespace AWS/CertificateManager \
  --metric-name DaysToExpiry \
  --dimensions Name=CertificateArn,Value=arn:aws:acm:us-east-1:412398765432:certificate/7c1e0b2a-5d4f-4a8e-9b61-2f3c4d5e6a7b \
  --statistic Minimum --period 86400 --evaluation-periods 1 \
  --threshold 30 --comparison-operator LessThanThreshold \
  --alarm-actions arn:aws:sns:us-east-1:412398765432:platform-oncall
```

## Security policies: what the listener agrees to speak

A security policy is a named list of protocol versions and cipher suites. Changing it is a one-line
change with an unbounded blast radius, because the people it breaks are clients you do not control
and probably have not inventoried.

The policies you will meet:

| Policy | Protocols | When to use |
|---|---|---|
| `ELBSecurityPolicy-TLS13-1-2-2021-06` | TLS 1.3 and 1.2 | The console's recommended default for new listeners; right for public web traffic |
| `ELBSecurityPolicy-TLS13-1-3-2021-06` | TLS 1.3 only | Internal or partner traffic where you control every client |
| `ELBSecurityPolicy-TLS13-1-2-Res-2021-06` | TLS 1.3 and 1.2, restricted ciphers | Compliance regimes that ban CBC-mode ciphers |
| FIPS variants | as above, FIPS-validated | Government workloads |
| Policies whose names contain `PQ` | as above, plus hybrid post-quantum key exchange | ⚠ **version** — added in 2025; check `describe-ssl-policies` for the exact current names |
| `ELBSecurityPolicy-2016-08` | TLS 1.0, 1.1, 1.2 | Legacy. Historically the policy a listener got when created through the API or CloudFormation without one specified |

⚠️ That last row is the foot-gun. Listeners created years ago by infrastructure-as-code that never
set `SslPolicy` are often still on a 2016 policy that accepts TLS 1.0, and nobody chose that. Find out
what you actually have before changing anything:

```bash
aws elbv2 describe-listeners \
  --load-balancer-arn arn:aws:elasticloadbalancing:us-east-1:412398765432:loadbalancer/net/rb-partner-nlb/5e3f1a2b9c8d7e6f \
  --query 'Listeners[].{Port:Port,Protocol:Protocol,Policy:SslPolicy}' --output table
```

Then find out **who** depends on the old protocols. ALB access logs record `ssl_protocol` and
`ssl_cipher` on every request; NLB access logs (which exist only for TLS listeners) record
`tls_protocol_version`. With the logs in Athena:

```sql
-- Who is still using TLS 1.0 or 1.1 against the partner NLB? (last 14 days)
SELECT client_ip, tls_protocol_version, count(*) AS connections
FROM nlb_logs
WHERE day BETWEEN '2026/11/04' AND '2026/11/17'
  AND tls_protocol_version IN ('tlsv1', 'tlsv11')
GROUP BY client_ip, tls_protocol_version
ORDER BY connections DESC;
```

This is how `T-02` is prevented: the log query turns "we think nobody uses TLS 1.0" into a list of
41 source IPs that you can map to seller accounts and contact before the change.

## Mutual TLS on the ALB

Ordinary TLS proves the server's identity to the client. **Mutual TLS (mTLS)** also proves the
client's identity to the server: the client presents its own certificate, and the server checks that
a CA it trusts signed it. Riverbend is moving its 1,900 seller integrations from long-lived API keys
to client certificates issued by its own private CA, because a leaked API key works from anywhere and
a client certificate works only with its private key.

⚠ **version** — ALB has supported mTLS since late 2023, in two modes:

- **Passthrough** — the ALB accepts any client certificate, does not verify it, and forwards the
  whole chain to the target in the `X-Amzn-Mtls-Clientcert` header. Your application does all the
  verification. Use this when the application already has the logic, or needs checks the ALB cannot
  do.
- **Verify** — the ALB validates the client certificate against a **trust store** (a CA bundle you
  upload to S3 and register with the ALB, optionally with certificate revocation lists) and rejects
  the handshake if validation fails. The target receives headers such as
  `X-Amzn-Mtls-Clientcert-Subject`, `-Issuer`, `-Serial-Number` and `-Leaf`, and can authorise on the
  subject without doing cryptography.

```mermaid
sequenceDiagram
    participant S as Seller integration
    participant A as Seller API ALB (mTLS verify)
    participant TS as Trust store rb-seller-ca
    participant P as seller-api pod
    S->>A: ClientHello
    A-->>S: ServerHello + server cert + CertificateRequest
    S->>A: Client certificate (CN = seller-48213)
    A->>TS: Chain to a trusted CA? Not revoked? Not expired?
    alt valid
        A->>P: HTTP request + X-Amzn-Mtls-Clientcert-Subject CN=seller-48213
        P->>P: Authorise seller-48213 for this resource
        P-->>A: 200
        A-->>S: 200
    else invalid
        A-->>S: Handshake failure, logged in connection logs
    end
```

Two things catch teams with mTLS. First, rejected handshakes never become HTTP requests, so they do
not appear in access logs; the ALB writes them to separate **connection logs**, which you must enable.
Second, the trust store has its own expiry: the CA certificate inside it. When that CA certificate
expires, or is rotated without overlap, every client is rejected at once (`T-05`).

```bash
aws elbv2 create-trust-store --name rb-seller-ca \
  --ca-certificates-bundle-s3-bucket rb-pki-bundles \
  --ca-certificates-bundle-s3-key seller-ca/2026-11/bundle.pem

aws elbv2 modify-listener \
  --listener-arn arn:aws:elasticloadbalancing:us-east-1:412398765432:listener/app/rb-seller-api/8a7b6c5d/1f2e3d4c \
  --mutual-authentication Mode=verify,TrustStoreArn=arn:aws:elasticloadbalancing:us-east-1:412398765432:truststore/rb-seller-ca/3c4d5e6f
```

## Who can reach the origin: three ways to close the bypass

Every control Riverbend runs at CloudFront — WAF rules, bot detection, caching, the geographic
restrictions — protects the ALB only if requests have to go through CloudFront to reach it. An
internet-facing ALB has a public DNS name and public IP addresses. If its security group allows
`0.0.0.0/0` on port 443, anyone who learns the name can skip every edge control (`T-03`).

There are three ways to close the gap, and they are layers rather than alternatives. The diagram
shows what each one blocks.

```mermaid
flowchart LR
    ATK["Scraper using the\nALB name directly"] -.->|"blocked by layer 1"| SG
    OCF["Someone else's CloudFront\ndistribution"] -.->|"passes layer 1,\nblocked by layer 2"| RULE
    CF["Riverbend's CloudFront\n(adds X-Origin-Verify)"] --> SG
    subgraph L1["Layer 1: security group"]
        SG["Inbound 443 only from managed prefix list\ncom.amazonaws.global.cloudfront.origin-facing"]
    end
    subgraph L2["Layer 2: listener rule"]
        RULE{"X-Origin-Verify header\nmatches current secret?"}
    end
    SG --> RULE
    RULE -->|yes| TG["Forward to target groups"]
    RULE -->|no| DENY["Fixed response 403"]
    subgraph L3["Layer 3: VPC origin (Nov 2024)"]
        INT["Internal ALB in private subnets\nno public IP at all"]
    end
```

- **Layer 1 — restrict the security group to CloudFront.** AWS publishes a managed prefix list,
  `com.amazonaws.global.cloudfront.origin-facing`, containing the addresses CloudFront uses to reach
  origins. Reference it in the ALB's security group instead of `0.0.0.0/0`. ⚠️ It counts as many
  entries against the security group's rule quota (check its maximum entries), and — the subtle part —
  **it admits every CloudFront distribution, including one an attacker creates pointing at your ALB.**
  It also locks out anything else that legitimately reached the ALB from the internet, notably
  Route 53 health checkers (`G-06` in [doc 09](09-global-traffic-route53-global-accelerator-cloudfront.md)).
- **Layer 2 — require a secret header.** Configure CloudFront to add a custom origin header such as
  `X-Origin-Verify: <random 32 bytes>`, and make the ALB's highest-priority rule return 403 when the
  header is missing or wrong. To rotate without an outage, the rule accepts two values during the
  overlap: add the new value to the ALB rule, switch CloudFront to send it, wait for the CloudFront
  deployment to complete everywhere, then remove the old value.
- **Layer 3 — make the ALB unreachable from the internet.** ⚠ **version** — since November 2024,
  CloudFront **VPC origins** let CloudFront reach an *internal* ALB in private subnets. There is no
  public IP to find, so the bypass class disappears rather than being filtered. It requires
  re-creating the ALB as internal, which for `rb-public-alb` means a migration with a DNS cut-over,
  so Riverbend runs layers 1 and 2 today and has VPC origins on the roadmap.

When not to bother: an ALB that is already internal (east-west traffic, or reached only through
PrivateLink) has no bypass problem, and adding a secret header there adds rotation work for nothing.

## WAF and Shield: what the firewall can see at each layer

AWS WAF evaluates rules against each request. The question that decides whether a rule works is
**which client IP address the rule sees**, and that depends on where you attach the web ACL.

```mermaid
flowchart LR
    U["Shopper at 203.0.113.45"] --> CF["CloudFront edge\nWAF here sees 203.0.113.45"]
    CF -->|"new TCP connection from\nCloudFront origin-facing IP 130.176.x.x\nadds X-Forwarded-For: 203.0.113.45"| ALB["rb-public-alb\nWAF here sees 130.176.x.x\nunless told to read X-Forwarded-For"]
    ALB --> APP["Application reads\nX-Forwarded-For"]
```

A web ACL on the CloudFront distribution sees the shopper's address as the source IP. A web ACL on
the ALB sees the address of the CloudFront server that opened the origin connection — one address
standing for thousands of shoppers. WAF rules can be told to read the client address from a header
instead (**forwarded IP configuration**, normally `X-Forwarded-For`), but a header is only
trustworthy if nobody can reach the ALB except CloudFront; otherwise an attacker sets the header to
whatever they like. That is why `T-03` and `T-04` are really one design decision.

The rule types that matter for an edge:

- **Rate-based rules** count requests per **aggregation key** over an evaluation window (1, 2, 5, or
  10 minutes; 5 is the default) and act when a key exceeds the limit. The key is the source IP by
  default; it can be the forwarded IP, or custom keys such as a header, cookie, query argument, or a
  label from an earlier rule.
- **Managed rule groups** — AWS's core rule set, known-bad-inputs, IP reputation, and Bot Control —
  catch common attacks without you writing signatures.
- **Challenge and CAPTCHA actions** make a client prove it runs a browser before the request reaches
  the origin.

**AWS Shield Standard** is on for every customer at no charge and absorbs network- and
transport-layer floods against CloudFront, Route 53, and ELB. **Shield Advanced** (about $3,000 a
month per organisation on a one-year commitment, plus data-transfer fees — check current pricing)
adds a response team, automatic application-layer mitigation, and **DDoS cost protection**: credits
for the scaling charges a DDoS causes on protected resources.

That last feature connects to the theme of this collection. **An application-layer flood is a
capacity problem that your own autoscaling will try to solve.** The ALB adds nodes and charges LCUs,
the Auto Scaling group launches instances, Karpenter launches nodes — all correctly, in response to
real requests. Without an edge control, the attacker decides how big your fleet is (`T-08`).

## The failure catalogue

### T-01 · ACM renewal fails because the validation record was deleted

**What you see.** Weeks of nothing. Then, on a single day, every client fails with a certificate
error: browsers show `NET::ERR_CERT_DATE_INVALID`, API clients log `certificate has expired`, and
CloudFront returns 502 to every viewer if the expired certificate is the origin's. ALB metrics show
request count collapsing while `ClientTLSNegotiationErrorCount` climbs. Nothing was deployed.

**Mechanism.** In Riverbend's case, a DNS clean-up script deleted records whose names began with an
underscore and that "no service queried" — which described every ACM validation CNAME. The
certificate kept working, because validation is only checked at renewal. When the renewal window
opened, ACM could not validate `*.shop.riverbend.com`, set `RenewalStatus` to
`PENDING_VALIDATION`, and retried. Nobody was subscribed to the events. The timeline:

```mermaid
gantt
    title T-01 timeline for a 200-day certificate (illustrative dates)
    dateFormat YYYY-MM-DD
    axisFormat %d %b
    section Latent fault
    Validation CNAME deleted by clean-up script :done, d1, 2026-04-02, 1d
    Certificate keeps working, nothing checks DNS :active, d2, 2026-04-03, 2026-08-20
    section Renewal
    Renewal window open, PENDING_VALIDATION, events unread :crit, r1, 2026-08-20, 2026-09-18
    section Outage
    NotAfter passes, every TLS handshake fails :crit, o1, 2026-09-18, 1d
```

The gap between the cause (April) and the effect (September) is what makes this incident hard to
diagnose: the person who ran the clean-up script has no reason to connect it to a certificate error
five months later.

**Confirm it.**

```bash
aws acm describe-certificate --certificate-arn "$CERT_ARN" \
  --query 'Certificate.{Status:Status,NotAfter:NotAfter,Renewal:RenewalSummary.RenewalStatus,Reason:RenewalSummary.RenewalStatusReason,InUseBy:InUseBy}'

# The CNAME ACM expects, per name:
aws acm describe-certificate --certificate-arn "$CERT_ARN" \
  --query 'Certificate.DomainValidationOptions[].ResourceRecord'

# Does it resolve?
dig +short CNAME _1a2b3c4d5e6f.shop.riverbend.com
```

An empty `dig` answer next to `PENDING_VALIDATION` is the diagnosis.

**Recover.** Re-create the CNAME exactly as `DomainValidationOptions` shows (the record for a given
name in a given account is stable, so it is the same record you deleted). ACM normally re-validates
and issues within hours. If the certificate has already expired and you cannot wait, request a new
ACM certificate for the same names (DNS validation completes in minutes once the record exists) and
swap it onto the listeners and the CloudFront distribution — this is a configuration change, not a
deploy, and CloudFront distribution changes take minutes to propagate.

**Prevent.** Alarm on `DaysToExpiry < 30` for every certificate, routed to a human queue. Subscribe
to ACM's EventBridge events. Protect validation records: manage them in the same infrastructure code
as the certificate, so deleting one is a reviewed change, and exclude `_*.acm-validations.aws`
targets from any DNS clean-up. Treat shrinking certificate lifetimes as a reason to tighten this, not
relax it.

### T-02 · Security policy change breaks old clients

**What you see.** Immediately after a listener's security policy is tightened, a subset of clients
fails. Browser traffic is fine. Some partners' integrations fail with handshake errors,
`ClientTLSNegotiationErrorCount` on the NLB jumps from near zero to a steady rate, and the support
queue fills with sellers whose order sync stopped.

**Mechanism.** Riverbend moved `rb-partner-nlb` from `ELBSecurityPolicy-2016-08` to
`ELBSecurityPolicy-TLS13-1-2-2021-06`, dropping TLS 1.0 and 1.1. Browsers negotiated TLS 1.2 or 1.3
years ago. But 37 of the 1,900 seller integrations (about 2%) ran on old runtimes — a Java 7 order
sync, a .NET Framework 4.5 inventory tool — whose default protocol was TLS 1.0. The handshake fails
before any HTTP exists, so there is no request in the access log and no error in the application.

**Confirm it.** The NLB's `ClientTLSNegotiationErrorCount` rises at the change time. Before the
change, the access-log query in the security-policy section above shows exactly who would break.
From a test host, reproduce a single client:

```bash
openssl s_client -connect api.riverbend.com:443 -servername api.riverbend.com -tls1 </dev/null
# "no protocols available" or "handshake failure" = this client is now locked out
```

**Recover.** Roll the policy back — it is one API call and takes effect in seconds:

```bash
aws elbv2 modify-listener --listener-arn "$LISTENER_ARN" --ssl-policy ELBSecurityPolicy-2016-08
```

Then do the change properly.

**Prevent.** Run the 14-day access-log query first; it produced a list of 41 source IPs that mapped
to 37 seller accounts. Contact them with a deadline. If some cannot upgrade, give them a separate
listener or load balancer on the old policy with its own sunset date, rather than holding the whole
fleet on TLS 1.0. Change the policy during business hours with the rollback command ready.

### T-03 · Origin bypass — the ALB is reachable directly, skipping CloudFront and WAF

**What you see.** Origin load that does not match edge traffic. ALB request count rises while
CloudFront's origin request count does not. Access logs show requests whose `client_ip` is not a
CloudFront address and whose `user_agent` is a scraper. `catalog-search` scales out in the evening
beyond what the forecast expects.

**Mechanism.** `rb-public-alb`'s security group allowed `0.0.0.0/0` on 443, because CloudFront's
addresses change and a previous engineer did not know about the managed prefix list. The origin name
`origin.shop.riverbend.com` was on the ALB's certificate, and every certificate is published in
public Certificate Transparency logs — so anyone enumerating Riverbend's names found it. A scraper
fleet sent **1,400 req/s** straight to the ALB at peak, 1,100 of them uncacheable search queries,
none of them seen by the Bot Control rules on the CloudFront web ACL.

The autoscaler did its job, which is how the attack stayed invisible as an attack:

```
catalog-search target: 170 req/s per instance (doc 01)
Legitimate peak search:            4,560 req/s → 4,560 / 170 = 26.8 → 27 instances
With 1,100 req/s of scraper search: 5,660 req/s → 5,660 / 170 = 33.3 → 34 instances
```

Seven extra `r7g.2xlarge` instances every evening, and a 24% increase in search load, appeared on the
dashboards as growth.

**Confirm it.** Test from outside your network whether the ALB answers directly:

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  -H 'Host: shop.riverbend.com' \
  https://rb-public-alb-1873456201.us-east-1.elb.amazonaws.com/api/search?q=boots
# 200 = bypass is open. 403 or a timeout = closed.
```

Then compare sources in the access logs: requests whose `client_ip` is not in the CloudFront prefix
list are bypass traffic.

**Recover.** Add the secret-header rule first (it takes effect in seconds and does not risk blocking
CloudFront), then replace `0.0.0.0/0` in the security group with the CloudFront managed prefix list.
Before tightening the security group, list everything else that legitimately reaches the ALB from
the internet — Route 53 health checkers, synthetic monitors, a partner — or you will lock them out
(`G-06`).

**Prevent.** All three layers from the origin-protection section, and a recurring check (a synthetic
probe from outside AWS that expects a 403 from the bare ALB name). Keep origin hostnames off public
certificates where you can — with VPC origins, the origin needs no public name at all.

### T-04 · WAF rate rule keyed on the wrong IP blocks everyone behind CloudFront

**What you see.** A new rate-based rule passes testing in the morning. That evening, once traffic
climbs past a particular level, a large fraction of shoppers receive 403s. The WAF's blocked-request
count tracks total traffic, not any particular attacker. Mornings are fine again.

**Mechanism.** The rule was attached to the web ACL on `rb-public-alb` with the default aggregation
key — source IP — and a limit of 2,000 requests per 5 minutes. On the ALB, the source IP is a
CloudFront origin-facing server, not a shopper. Riverbend's access logs show requests arriving from
about **1,840** distinct CloudFront addresses in a peak hour. Each address therefore carries:

```
Peak:  18,000 req/s × 300 s = 5,400,000 requests per window
       5,400,000 / 1,840 addresses = 2,935 per address  > 2,000 limit → blocked

Morning test at 9,000 req/s:
       9,000 × 300 / 1,840 = 1,467 per address           < 2,000 → no blocks

Traffic level where blocking starts:
       2,000 × 1,840 / 300 = 12,267 req/s
```

So the rule was harmless below 12,267 req/s and blocked most CloudFront addresses above it — which
Riverbend crosses at about 19:10 on a normal weekday. It worked exactly as configured; it was
counting the wrong thing.

**Confirm it.** Look at the sampled blocked requests. If the source IPs are CloudFront's and the
`X-Forwarded-For` values are diverse, the key is wrong:

```bash
aws wafv2 get-sampled-requests --scope REGIONAL \
  --web-acl-arn "$WEB_ACL_ARN" --rule-metric-name RateLimitPerIp \
  --time-window StartTime=2026-11-17T19:00:00Z,EndTime=2026-11-17T19:15:00Z \
  --max-items 50 \
  --query 'SampledRequests[].{ip:Request.ClientIP,xff:Request.Headers[?Name==`X-Forwarded-For`].Value|[0]}'
```

**Recover.** Switch the rule to `Count` (stops blocking immediately while preserving the metric),
then fix the key.

**Prevent.** Put per-client rate limits on the **CloudFront** web ACL, where the source IP is the
shopper. If a rule must live on the ALB, key it on the forwarded IP — and only after `T-03` is closed,
because otherwise the header is attacker-controlled:

```json
{
  "Name": "RateLimitPerClient",
  "Priority": 10,
  "Action": { "Block": {} },
  "Statement": {
    "RateBasedStatement": {
      "Limit": 2000,
      "EvaluationWindowSec": 300,
      "AggregateKeyType": "FORWARDED_IP",
      "ForwardedIPConfig": { "HeaderName": "X-Forwarded-For", "FallbackBehavior": "MATCH" }
    }
  },
  "VisibilityConfig": { "SampledRequestsEnabled": true, "CloudWatchMetricsEnabled": true, "MetricName": "RateLimitPerClient" }
}
```

And test any rate rule at peak volume in `Count` mode for a full day before switching it to `Block`.

### T-05 · The mTLS trust store's CA certificate expires or is rotated without overlap

**What you see.** Every mTLS client fails at the same moment. No requests reach targets, so access
logs go quiet; connection logs fill with verification failures.

**Mechanism.** In verify mode, the ALB checks client certificates against the CA certificates in the
trust store. If the CA certificate expires, or someone replaces the bundle with one containing only
a new CA before clients have certificates from it, no client chain validates.

**Confirm it.** Connection logs show the failure status per handshake. Inspect the bundle:

```bash
aws s3 cp s3://rb-pki-bundles/seller-ca/2026-11/bundle.pem - | openssl x509 -noout -subject -enddate
```

**Recover.** Upload a bundle containing both the old and the new CA and modify the trust store to
point at it; or switch the listener to passthrough mode temporarily if the application can verify.

**Prevent.** Rotate CAs with overlap: add the new CA to the bundle, re-issue client certificates,
then remove the old CA after every client has moved. Alarm on the CA certificate's expiry the same
way as `T-01`.

### T-06 · An imported certificate expires because ACM never renews imports

**What you see.** Identical to `T-01` on the day of expiry, but `RenewalSummary` is absent and the
certificate's `Type` is `IMPORTED`.

**Mechanism.** ACM stores, deploys, and reports on imported certificates but does not renew them. A
team imported an extended-validation certificate for `checkout.riverbend.com` two years ago; the
person who did it has left.

**Confirm it.**

```bash
aws acm list-certificates --includes keyTypes=RSA_2048,EC_prime256v1 \
  --query 'CertificateSummaryList[?Type==`IMPORTED`].[DomainName,NotAfter,InUse]' --output table
```

**Recover.** Import a renewed certificate into the **same ARN** (`aws acm import-certificate
--certificate-arn …`), which updates every listener using it without touching listener config.

**Prevent.** The `DaysToExpiry` alarm covers imported certificates too. Keep an owner tag on every
imported certificate, and prefer ACM-issued certificates unless there is a specific reason not to.

### T-07 · CloudFront cannot complete TLS to the origin, so every viewer gets a 502

**What you see.** CloudFront returns 502 for all requests to one origin; the ALB sees no traffic at
all from CloudFront. CloudFront's error message mentions an SSL negotiation failure with the origin.

**Mechanism.** CloudFront validates the origin's certificate against the **origin domain name**
configured on the distribution. Riverbend changed the origin from `origin.shop.riverbend.com` to the
raw ALB DNS name to "remove a DNS hop". The ALB's certificate does not cover
`*.elb.amazonaws.com`, so validation fails. The same symptom appears if the origin protocol policy
says HTTPS-only and the ALB has no HTTPS listener, or if the origin certificate has expired (`T-01`
on the origin side).

**Confirm it.**

```bash
openssl s_client -connect rb-public-alb-1873456201.us-east-1.elb.amazonaws.com:443 \
  -servername origin.shop.riverbend.com </dev/null 2>/dev/null | openssl x509 -noout -subject -ext subjectAltName
```

Compare the names to the origin domain configured on the distribution.

**Recover.** Point the origin back at a name the certificate covers.

**Prevent.** Always use an origin hostname you control, covered by a certificate on the ALB, and
validate distribution changes in a staging distribution first.

### T-08 · An application-layer flood scales the ALB and the fleet, and you pay for it

**What you see.** A sudden, sustained rise in origin requests with cache-busting query strings
(`/api/search?q=<random>`), cache hit ratio falling, ALB `ConsumedLCUs` rising, `catalog-search`
scaling to its maximum, and p99 latency degrading once it gets there.

**Mechanism.** Requests that defeat the cache go to the origin; every layer scales to meet them,
because they are real HTTP requests. A 40,000 req/s search flood would need:

```
40,000 / 170 req/s per instance = 235 catalog-search instances
ASG maximum                     = 45 instances  → capped
```

So the ASG maximum acts as both a **cost ceiling** and an **availability limit**: it stops your bill
at 45 instances and guarantees legitimate search degrades once the flood exceeds what 45 instances
serve. On the ALB, rule evaluations alone add `40,000 × 54 / 1,000 = 2,160` LCU while it lasts.

**Confirm it.** Cache hit ratio and origin request rate on the CloudFront distribution; WAF sampled
requests; access-log `user_agent` and `client_ip` distribution (one ASN, or one TLS fingerprint,
dominating).

**Recover.** Add a WAF rule at CloudFront — rate-based per client, a challenge action on the search
path, or a block on the dominant fingerprint — and raise the ASG maximum only if legitimate traffic
is suffering and you accept the cost.

**Prevent.** Rate-based rules and Bot Control on the CloudFront web ACL, set before you need them.
Choose ASG and HPA maximums deliberately as cost ceilings (`P-06` in
[doc 12](12-scaling-policies-and-the-control-loop.md) covers alarming when you hit them). Consider
Shield Advanced for its cost protection if your exposure justifies $3,000 a month.

### T-09 · Clients without SNI get the default certificate

**What you see.** A small set of clients — an old monitoring probe, an embedded device, a legacy
library — reports a hostname mismatch for one domain while every browser works.

**Mechanism.** The client does not send SNI, so the ALB presents the listener's default certificate,
which does not cover the name the client wanted.

**Confirm it.**

```bash
openssl s_client -connect shop-fr.riverbend.com:443 -noservername </dev/null 2>/dev/null \
  | openssl x509 -noout -subject
```

If the subject is the default certificate's, non-SNI clients see that.

**Recover.** Make the default certificate the one covering the name non-SNI clients use, or give
those clients a dedicated listener.

**Prevent.** Choose the default certificate deliberately (the name with the most legacy clients),
and test new domains with `-noservername` as well as with SNI.

## What to take away

1. **Draw the TLS sessions, not "TLS: yes".** Riverbend's storefront request crosses up to three,
   with three owners and three certificates. The ALB never validates a target's certificate, so
   re-encryption gives confidentiality, not authentication.
2. **CloudFront in front of an ALB absorbs most handshake work** — about 82% of new connections in
   Riverbend's numbers — because it reuses a pool of origin connections instead of opening one per
   browser.
3. **ACM renewal has conditions**: the certificate must be in use and every validation CNAME must
   still resolve. A deleted record is a latent fault whose outage date is set by the certificate
   lifetime, and lifetimes are shrinking to 200, then 100, then 47 days. Alarm on `DaysToExpiry`.
4. **Inventory clients from access logs before changing a security policy.** The rollback is one API
   call; the inventory is one Athena query; skipping both is how 2% of your partners break.
5. **A WAF protects an origin only if the origin cannot be reached any other way.** Close the bypass
   with the CloudFront prefix list, a secret header, and eventually VPC origins — and remember the
   prefix list admits any CloudFront distribution, not just yours.
6. **Know which IP each WAF placement sees.** On the ALB behind CloudFront it is CloudFront's; per
   client limits belong on the CloudFront web ACL. Riverbend's rule failed only above 12,267 req/s,
   which is why it passed a morning test.
7. **An application-layer flood is a capacity problem your autoscaler will try to solve.** Your
   maximum replica counts are your cost ceiling; set them deliberately and put the edge controls in
   place before the flood arrives.
