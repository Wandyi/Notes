# Observability and Triage — Reading What the Load Balancer and the Autoscaler Are Telling You

Every request Riverbend serves passes through `rb-public-alb`. That makes the load balancer the
single best vantage point you have: it sees all 18,000 requests per second at the evening peak, it
times each of them, and it records which of them failed and who failed them. No application
dashboard can match that coverage, because an application only sees the requests that reached it.

The difficulty is that the load balancer measures **specific things at specific places**, and
most of the misreadings in this document come from not knowing which place a number was measured
at. "The ALB is returning 502s" sounds like a statement about the load balancer. It is almost
always a statement about a target. "Latency is fine" sounds reassuring. During an outage it can be
fine *because* the failing requests are excluded from the latency metric. "No alarms fired" sounds
like nothing happened. If traffic stopped altogether, there were no error metrics to alarm on.

The autoscaler has the same problem in a different form. An Auto Scaling group that is pinned at
its maximum looks perfectly healthy on most dashboards — every instance is in service, every
health check passes — while the service it is meant to protect slowly drowns. A group whose
launches are failing shows a desired capacity that looks right and an in-service count that never
catches up, and nobody alarms on the difference.

This document teaches you to read both systems precisely: what each metric measures and where,
what the access log adds that metrics cannot, how to go from "users are seeing errors" to "this
target, this AZ, this mechanism" in a few minutes, and which alarms catch the failures that the
earlier documents in this collection describe. It ends with twelve observability failures — the
ways teams look at the right system and still draw the wrong conclusion.

## Where each number is measured

Start with the path of one request and mark where each family of metrics is recorded. The picture
below is the single most useful thing to have in your head during triage, because every metric
name in the ALB namespace belongs to one of these three places.

```mermaid
flowchart LR
    C["Client or CloudFront"] -->|"1 connect and send"| N["ALB node in use1-az2"]
    N -->|"2 match rule, pick target"| P["checkout-api pod 10.40.33.17"]
    P -->|"3 response headers"| N
    N -->|"4 response"| C
    N --- MA["Measured at the ALB node:\nRequestCount, NewConnectionCount,\nActiveConnectionCount, RejectedConnectionCount,\nHTTPCode_ELB_4XX and 5XX, ConsumedLCUs"]
    P --- MB["Measured between node and target:\nTargetResponseTime, HTTPCode_Target_2XX to 5XX,\nTargetConnectionErrorCount, Healthy and UnHealthyHostCount"]
    C --- MC["Not visible to the ALB at all:\nDNS failures, CloudFront errors,\nrequests that never arrived"]
```

Read the three boxes as three questions.

**What the node measured** is about the conversation between the client and the load balancer.
`RequestCount` counts requests the node received. `NewConnectionCount` and
`ActiveConnectionCount` count TCP connections from clients (for Riverbend, mostly CloudFront's
origin connections, which are long-lived — that is why new connections are only 1,150 per second
at peak against 18,000 requests per second). `RejectedConnectionCount` counts connections the node
refused because it was at its connection limit. And `HTTPCode_ELB_5XX_Count` counts 5xx responses
that **the load balancer generated itself** — it is the single most misread metric in AWS, and
`O-01` is about it.

**What was measured between the node and the target** is about the target. `TargetResponseTime`
is the time from the node sending the request to the target until the target started sending
response headers — it is the target's latency as the load balancer experienced it, including the
network hop. `HTTPCode_Target_5XX_Count` counts 5xx responses the **target** sent.
`TargetConnectionErrorCount` counts times the node could not open a connection to the target at
all. `HealthyHostCount` and `UnHealthyHostCount` come from the health checker, not from real
traffic, which matters for `H-03` in [doc 05](05-health-checks-and-what-healthy-means.md).

**What the ALB cannot see** is everything before a request arrives. If DNS for
`shop.riverbend.com` fails, if CloudFront cannot reach the origin, if a client's TLS handshake
fails before the request is parsed, the ALB records nothing — or records a *drop* in
`RequestCount`, which no error alarm watches. `O-06` is about this blind spot.

### Dimensions: the same metric at three zoom levels

A CloudWatch *dimension* is a label that splits one metric into several series. ALB metrics are
published with up to three dimensions, and choosing the right one is half of triage:

- `LoadBalancer` — the whole ALB, all 52 target groups and all three AZs added together.
- `TargetGroup` (together with `LoadBalancer`) — one service. Target-side metrics such as
`HTTPCode_Target_5XX_Count`, `TargetResponseTime`, `RequestCountPerTarget` and
`HealthyHostCount` exist at this level.
- `AvailabilityZone` (together with the others) — one AZ's slice of either.

⚠️ The ELB-generated codes (`HTTPCode_ELB_5XX_Count`, `HTTPCode_ELB_502_Count`, and their
siblings) are published per load balancer and per AZ, **not per target group** — confirm the
dimension list in your own console, but plan on it. That means CloudWatch can tell you
`rb-public-alb` generated 1,800 bad-gateway responses in a minute but cannot tell you which of the
52 services caused them. For that you need the access log, which records the `target_group_arn`
of every request. This one fact shapes the whole alarm design later in this document.

### Statistics: choose the one that answers your question

Each metric can be read with several *statistics* — `Sum`, `Average`, `Minimum`, `Maximum`,
`SampleCount`, and percentiles such as `p99`. The wrong statistic gives you a correct number that
answers the wrong question:

| Metric | Statistic to use | Why |
|---|---|---|
| `RequestCount`, `HTTPCode_*_Count` | `Sum` | They are counts per period; an average of counts is meaningless |
| `TargetResponseTime` | `p99` and `p50` | `Average` is pulled down by the fast majority and hides the tail (`O-02`, `O-05`) |
| `HealthyHostCount` per AZ | `Minimum` | You care about the worst moment in the minute, when an AZ dropped to zero |
| `UnHealthyHostCount` | `Maximum` | Same reasoning, opposite direction |
| `ConsumedLCUs` | `Sum` per hour, or `Maximum` per minute for capacity | Billing is hourly; capacity questions are per minute |

### The NLB's metrics speak about flows, not requests

`rb-partner-nlb` is a Layer 4 balancer: it never parses HTTP, so it has no status codes and no
response times. Its vocabulary is flows (one TCP connection or one UDP conversation) and packets:

- `NewFlowCount` and `ActiveFlowCount` (with `_TCP`, `_TLS`, `_UDP` variants) — connections
opened per minute and connections open.
- `ProcessedBytes` and `PeakPacketsPerSecond` — throughput.
- `TCP_Client_Reset_Count`, `TCP_Target_Reset_Count`, `TCP_ELB_Reset_Count` — TCP resets, split
by **who sent them**. `O-10` is about misattributing these.
- `ClientTLSNegotiationErrorCount` and `TargetTLSNegotiationErrorCount` — failed TLS handshakes on
each side, which matters because `rb-partner-nlb` terminates TLS for 1,900 seller integrations.
- `HealthyHostCount` and `UnHealthyHostCount`, per target group and per AZ, as for the ALB.

When a logistics partner says "your API is slow", the NLB cannot confirm or deny it — it does not
know what a request is. You need `partner-gateway`'s own latency metrics, and the NLB tells you
only whether connections were opened, held, and closed cleanly.

## The access log: one line per request, five minutes late

Metrics are aggregates. They tell you *how many* and *how slow*, never *which*. The ALB access
log is the opposite: one line per request, written to S3, with everything the node knew about
that request. Enable it on every production ALB:

```bash
aws elbv2 modify-load-balancer-attributes \
  --load-balancer-arn arn:aws:elasticloadbalancing:us-east-1:418272790011:loadbalancer/app/rb-public-alb/7f3c2a1b9d8e6f45 \
  --attributes Key=access_logs.s3.enabled,Value=true \
               Key=access_logs.s3.bucket,Value=rb-prod-alb-logs-use1 \
               Key=access_logs.s3.prefix,Value=rb-public-alb
```

Here is one real-shaped line from the evening peak, wrapped for reading:

```
https 2026-11-20T01:14:07.482911Z app/rb-public-alb/7f3c2a1b9d8e6f45
203.0.113.77:51834 10.40.33.17:8080 0.000 -1 -1 502 - 912 272
"POST https://shop.riverbend.com:443/api/checkout/confirm HTTP/1.1" "Amazon CloudFront"
ECDHE-RSA-AES128-GCM-SHA256 TLSv1.2
arn:aws:elasticloadbalancing:us-east-1:418272790011:targetgroup/rb-checkout-api/2b9e4d71c0a3f512
"Root=1-673d3a2f-5c1e9b0a7d3f2e4c6b8a9d01" "shop.riverbend.com" "arn:aws:acm:..." 12
2026-11-20T01:14:07.482000Z "forward" "-" "-" "10.40.33.17:8080" "-" "-" "-" TID_8f2c...
```

The fields that matter during triage, in the order they appear:

- `client:port` — who connected to the ALB. Behind CloudFront this is a CloudFront edge address;
the real user is in `X-Forwarded-For`, which the log does not include.
- `target:port` — which target the node chose. `-` means it never chose one.
- `request_processing_time`, `target_processing_time`, `response_processing_time` — three
durations in seconds, explained below. `-1` is a signal, not a duration.
- `elb_status_code` — the status the ALB sent to the client.
- `target_status_code` — the status the target sent to the ALB. `-` means the target never sent
one.
- `target_group_arn` — which service, which is how you attribute ELB-generated errors (`O-08`).
- `trace_id` — the `X-Amzn-Trace-Id` value, which joins this line to the application's own logs
(`O-12`).
- `matched_rule_priority` — which of the 64 listener rules routed it; invaluable for `A-04`.
- `error_reason` — populated for some ALB-generated failures, mostly authentication actions and
Lambda targets (codes such as `LambdaUnhandled` or `AuthInvalidIdToken`). For a 502 from an IP
target it is usually empty, and the diagnosis comes from the timing fields instead.

### The three timing fields, and what `-1` means

The three durations split one request into the parts the ALB can observe. Look at the order of
events in the diagram and notice that each field starts and stops at a different event.

```mermaid
sequenceDiagram
    participant C as CloudFront
    participant A as ALB node
    participant T as checkout-api pod
    C->>A: request arrives
    Note over A: request_processing_time — from receiving the request to sending it to a target
    A->>T: forward request
    Note over A,T: target_processing_time — from sending to the target until response headers start
    T-->>A: response headers and body
    Note over A: response_processing_time — from receiving response headers to starting to send them on
    A-->>C: response
```

In a healthy request the first and third fields are about a millisecond and the second is the
target's real latency. The line above, with `0.000 -1 -1 502 -`, reads as: the node received the
request and dispatched it immediately (`0.000`), but the target never produced response headers
(`-1`), so there was no response to process (`-1`), the target sent no status (`-`), and the ALB
generated a 502. AWS documents `-1` in these fields as "the load balancer could not dispatch the
request to a target, or the target closed the connection before the idle timeout, or the client
sent a malformed request". Combined with a real target address and a near-zero first field, it
means **the target closed or reset the connection** — the signature of the keep-alive race in
`C-01` ([doc 07](07-connections-timeouts-keepalive-and-draining.md)).

⚠️ Never average these fields without filtering out `-1`. A query that computes
`avg(target_processing_time)` over a minute with 300 failed requests at `-1` will report a latency
lower than reality, and the more requests fail, the better the latency looks. `O-05` is the
metric version of the same trap.

### Querying the log with Athena

The access log is gzip-compressed text in S3, one object per node per five minutes. Athena reads
it in place. Create the table once, with *partition projection* so Athena computes the S3 prefix
for each day instead of you running `ALTER TABLE ADD PARTITION` forever:

```sql
CREATE EXTERNAL TABLE alb_access_logs (
  type string, time string, elb string,
  client_ip string, client_port int, target_ip string, target_port int,
  request_processing_time double, target_processing_time double, response_processing_time double,
  elb_status_code int, target_status_code string,
  received_bytes bigint, sent_bytes bigint,
  request_verb string, request_url string, request_proto string,
  user_agent string, ssl_cipher string, ssl_protocol string,
  target_group_arn string, trace_id string, domain_name string, chosen_cert_arn string,
  matched_rule_priority string, request_creation_time string, actions_executed string,
  redirect_url string, error_reason string, target_port_list string,
  target_status_code_list string, classification string, classification_reason string,
  conn_trace_id string
)
PARTITIONED BY (day string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.RegexSerDe'
WITH SERDEPROPERTIES (
  'serialization.format' = '1',
  'input.regex' = '<copy the current regex from the AWS Athena documentation page "Query Application Load Balancer logs">'
)
LOCATION 's3://rb-prod-alb-logs-use1/rb-public-alb/AWSLogs/418272790011/elasticloadbalancing/us-east-1/'
TBLPROPERTIES (
  'projection.enabled' = 'true',
  'projection.day.type' = 'date',
  'projection.day.range' = '2026/01/01,NOW',
  'projection.day.format' = 'yyyy/MM/dd',
  'projection.day.interval' = '1',
  'projection.day.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://rb-prod-alb-logs-use1/rb-public-alb/AWSLogs/418272790011/elasticloadbalancing/us-east-1/${day}'
);
```

The regex is deliberately not reproduced here: it is several hundred characters long, AWS extends
it when new fields are added to the log format, and a stale copy silently returns `NULL` for every
column after the first field it fails to match. Copy it fresh from the documentation.

With the table in place, the first query of any 5xx investigation classifies the errors by the
three things that distinguish their causes — who generated the status, whether the target
answered, and whether the timing points at the idle timeout. Riverbend's evening peak of
20:00–21:00 US Eastern is 01:00–02:00 UTC in November, and log timestamps are UTC:

```sql
SELECT elb_status_code,
       target_status_code,
       CASE WHEN target_processing_time = -1 THEN 'no response from target'
            WHEN target_processing_time >= 59 THEN 'near the 60 s idle timeout'
            ELSE 'target responded' END                     AS timing_class,
       regexp_extract(target_group_arn, 'targetgroup/([^/]+)/', 1) AS target_group,
       count(*)                                             AS requests
FROM alb_access_logs
WHERE day = '2026/11/20'
  AND from_iso8601_timestamp(time) >= timestamp '2026-11-20 01:00:00 UTC'
  AND from_iso8601_timestamp(time) <  timestamp '2026-11-20 02:00:00 UTC'
  AND elb_status_code >= 500
GROUP BY 1, 2, 3, 4
ORDER BY requests DESC
LIMIT 25;
```

Then, depending on what the first query shows, one of these:

```sql
-- Which targets are producing bad gateways? (C-01, crashes, OOM kills)
SELECT target_ip, count(*) AS bad_gateway
FROM alb_access_logs
WHERE day = '2026/11/20' AND elb_status_code = 502 AND target_status_code = '-'
GROUP BY target_ip ORDER BY bad_gateway DESC LIMIT 20;

-- Which AZ is slow? Riverbend's private subnets: 10.40.0.0/19 = use1-az1,
-- 10.40.32.0/19 = use1-az2, 10.40.64.0/19 = use1-az4
SELECT CASE WHEN contains('10.40.0.0/19',  CAST(target_ip AS IPADDRESS)) THEN 'use1-az1'
            WHEN contains('10.40.32.0/19', CAST(target_ip AS IPADDRESS)) THEN 'use1-az2'
            WHEN contains('10.40.64.0/19', CAST(target_ip AS IPADDRESS)) THEN 'use1-az4'
            ELSE 'other' END                                  AS az,
       approx_percentile(target_processing_time, 0.50)       AS p50_s,
       approx_percentile(target_processing_time, 0.99)       AS p99_s,
       count(*)                                              AS requests
FROM alb_access_logs
WHERE day = '2026/11/20' AND target_processing_time >= 0 AND target_ip <> '-'
GROUP BY 1 ORDER BY p99_s DESC;

-- Who is giving up before we answer? (O-09)
SELECT url_extract_path(request_url) AS path, count(*) AS client_closed
FROM alb_access_logs
WHERE day = '2026/11/20' AND elb_status_code = 460
GROUP BY 1 ORDER BY client_closed DESC LIMIT 20;
```

Notice the filter `target_processing_time >= 0` in the latency query: it removes the `-1` rows so
they do not drag the percentile toward zero.

## The 5xx triage tree

Put the metrics and the log together and you get a decision procedure. When users report errors,
walk this tree from the top. Each leaf names the mechanism and the scenario elsewhere in the
collection that explains it.

```mermaid
flowchart TD
    S["Users see 5xx"] --> Q0{"Does the ALB see the failures at all?"}
    Q0 -->|"no — RequestCount dropped"| UP["Failure is upstream of the ALB:\nDNS, CloudFront, client network\nsee O-06"]
    Q0 -->|"CloudFront 504, ALB shows 460"| R460["CloudFront gave up first —\norigin response timeout, O-09"]
    Q0 -->|"yes — ALB counted 5xx"| Q1{"elb_status_code equals target_status_code?"}
    Q1 -->|"yes"| APP["The target generated it.\nApplication error — follow trace_id\ninto app logs, O-12"]
    Q1 -->|"no — target_status_code is -"| Q2{"Which ELB code?"}
    Q2 -->|"502"| Q3{"target_processing_time is -1?"}
    Q3 -->|"yes"| R502A["Target closed or reset the connection:\nkeep-alive race C-01, pod killed\nmid-request I-01, crash or OOM"]
    Q3 -->|"no"| R502B["Target sent something unparseable:\noversized headers, bad HTTP framing"]
    Q2 -->|"503"| R503["Matched target group has no registered\ntargets in an enabled AZ — I-02,\nor capacity shortfall, A-01"]
    Q2 -->|"504"| R504["Target did not answer within the\n60 s idle timeout — C-02"]
    Q2 -->|"500 or 561"| R500["ALB-side action failed:\nauthentication, Lambda target —\nread error_reason"]
```

Two points about reading the tree. First, the branch that most teams reach for first — "is the
application broken?" — is only the `yes` branch at `Q1`, and at Riverbend it accounts for a
minority of 5xx incidents. Second, a 503 does **not** mean "all targets are unhealthy": when every
target in a group fails its health check, the ALB *fails open* and sends traffic to all of them
anyway (`H-01` in [doc 05](05-health-checks-and-what-healthy-means.md)), so you see target errors
or 502s, not 503s. A 503 means the group had nothing registered to send to.

## Watching the autoscaler

The load balancer tells you whether requests are succeeding. The Auto Scaling group tells you
whether capacity is arriving. You need both, because the most dangerous scaling failures are
invisible from the request side until they become request failures.

### Group metrics: turn them on, they are free

An ASG publishes its own state as CloudWatch metrics only if you enable *group metrics
collection*. AWS does not charge for these at one-minute granularity, and there is no reason to
leave them off:

```bash
aws autoscaling enable-metrics-collection \
  --auto-scaling-group-name rb-catalog-search-prod \
  --granularity "1Minute"
```

That gives you, in the `AWS/AutoScaling` namespace: `GroupMinSize`, `GroupMaxSize`,
`GroupDesiredCapacity`, `GroupInServiceInstances`, `GroupPendingInstances`,
`GroupTerminatingInstances`, `GroupStandbyInstances`, `GroupTotalInstances`, and warm-pool
equivalents such as `WarmPoolWarmedCapacity`. Three relationships between them are the whole
story:

- `GroupDesiredCapacity` **equal to** `GroupMaxSize` — the autoscaler wants more but is not
allowed any. This is `O-04`.
- `GroupDesiredCapacity` **above** `GroupInServiceInstances` **for minutes** — the autoscaler asked
for capacity that is not arriving: launches are failing, or instances are stuck in a lifecycle
hook (`E-05`). This is `O-07`.
- `GroupPendingInstances` **high for longer than the measured launch time** — instances exist but
are not yet in service; for `catalog-search` anything above about 7 minutes in `Pending` is
abnormal, since boot plus index load is 5 minutes 30 seconds on the default path (`0:45` launch
  + `1:30` boot + `4:00` index load and warm-up, derived in
  [doc 01](01-the-running-systems-and-their-numbers.md)).

### The scaling activity history: the autoscaler's own diary

Every launch, termination, and failure is recorded as a *scaling activity* with a human-readable
cause. This is the first place to look when capacity did not arrive:

```bash
aws autoscaling describe-scaling-activities \
  --auto-scaling-group-name rb-catalog-search-prod \
  --max-items 10 \
  --query 'Activities[].[StartTime,StatusCode,Description,StatusMessage]' --output text
```

A failed launch during Riverbend's Black Friday peak looked like this:

```
2026-11-28T01:41:12Z  Failed  Launching a new EC2 instance.  Could not launch On-Demand Instances.
InsufficientInstanceCapacity - We currently do not have sufficient r7g.2xlarge capacity in the
Availability Zone you requested (us-east-1d). Our system will be working on provisioning
additional capacity. ...
```

⚠️ Note the AZ *name* `us-east-1d` in the message. Riverbend's dashboards use AZ *IDs*
(`use1-az4`), and the mapping between names and IDs differs between accounts (`Z-04` in
[doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)). Translate before you conclude
which AZ is short of capacity:

```bash
aws ec2 describe-availability-zones --region us-east-1 \
  --query 'AvailabilityZones[].[ZoneName,ZoneId]' --output text
```

### The scaling triage tree

When the complaint is "we did not scale" or "we scaled too late", walk the chain of events in
order. Each step is a place the chain can break, and each has a command that tells you whether it
did.

```mermaid
flowchart TD
    A["Capacity did not arrive in time"] --> B{"Did the scaling alarm go to ALARM?"}
    B -->|"no"| B1["Metric missing or wrong:\nINSUFFICIENT_DATA P-04,\nwrong units P-02, wrong signal P-01"]
    B -->|"yes"| C{"Did desired capacity increase?"}
    C -->|"no"| C1["Policy blocked: at max P-06 and O-04,\ncooldown, suspended Launch process E-06"]
    C -->|"yes"| D{"Did launches succeed?"}
    D -->|"no"| D1["Activity history says why:\nInsufficientInstanceCapacity Q-02,\nvCPU quota Q-03, bad launch template E-04"]
    D -->|"yes"| E{"Did instances reach InService?"}
    E -->|"no"| E1["Stuck in Pending:Wait —\nlifecycle hook never completed, E-05"]
    E -->|"yes"| F{"Did targets become healthy in the ALB?"}
    F -->|"no"| F1["Health check failing or slow:\nthresholds H-02, grace period E-01,\nread describe-target-health reasons"]
    F -->|"yes"| G["Capacity arrived, it was just slow:\nadd up the terms — warm pool,\nhealth-check tuning, predictive scaling"]
```

The commands for each step:

```bash
# B — alarm history for the policy's managed alarm
aws cloudwatch describe-alarm-history \
  --alarm-name "TargetTracking-rb-catalog-search-prod-AlarmHigh-3f1c..." \
  --history-item-type StateUpdate --max-items 5

# C, D — what the group did
aws autoscaling describe-scaling-activities --auto-scaling-group-name rb-catalog-search-prod --max-items 10

# E — which instances are where in the lifecycle
aws autoscaling describe-auto-scaling-instances \
  --query 'AutoScalingInstances[?AutoScalingGroupName==`rb-catalog-search-prod`].[InstanceId,AvailabilityZone,LifecycleState,HealthStatus]' \
  --output table

# F — what the ALB thinks of them, with a reason code
aws elbv2 describe-target-health \
  --target-group-arn arn:aws:elasticloadbalancing:us-east-1:418272790011:targetgroup/rb-catalog-search/9a41c0e27d55b310 \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
```

### The Kubernetes side of the same chain

For `checkout-api` on EKS, the chain has the same shape with different nouns. The HPA records its
reasoning in *status conditions*:

```bash
kubectl -n checkout describe hpa checkout-api | sed -n '/Conditions:/,/Events:/p'
```

```
Conditions:
  Type            Status  Reason            Message
  ----            ------  ------            -------
  AbleToScale     True    ReadyForNewScale  recommended size matches current size
  ScalingActive   True    ValidMetricFound  the HPA was able to successfully calculate a replica count
  ScalingLimited  True    TooManyReplicas   the desired replica count is more than the maximum replica count
```

`ScalingLimited True` with `TooManyReplicas` is the HPA's way of saying it is pinned at
`maxReplicas` — the Kubernetes equivalent of `O-04`. For a fleet-wide alarm, kube-state-metrics
exposes the same fact as a time series:

```promql
kube_horizontalpodautoscaler_status_desired_replicas
  >= on (namespace, horizontalpodautoscaler)
kube_horizontalpodautoscaler_spec_max_replicas
```

If pods are scheduled but no node arrives, look at pending pods and Karpenter's events
(`kubectl get events -A --field-selector reason=FailedScheduling` and
`kubectl get nodeclaims`), which is the territory of `K-01` in
[doc 13](13-kubernetes-autoscaling-on-eks.md).

## A dashboard laid out in the order you read it

A dashboard is a triage procedure drawn on a screen. Riverbend's `rb-edge` dashboard is laid out
in four rows, top to bottom, in the order an on-call engineer asks questions. Each row answers one
question and points to the next.

```mermaid
flowchart TB
    subgraph R1["Row 1 — Are users being served?"]
        R1A["Edge RequestCount vs same hour last week"]
        R1B["5xx percent: ELB and Target, separately"]
        R1C["p99 TargetResponseTime, top 8 target groups"]
    end
    subgraph R2["Row 2 — Is it everywhere or one place?"]
        R2A["5xx and p99 split by AvailabilityZone"]
        R2B["HealthyHostCount Minimum per AZ per group"]
        R2C["AnomalousHostCount and TargetConnectionErrorCount"]
    end
    subgraph R3["Row 3 — Is capacity keeping up?"]
        R3A["ASG desired vs in-service vs max"]
        R3B["HPA desired vs max, pending pods"]
        R3C["ConsumedLCUs and RejectedConnectionCount"]
    end
    subgraph R4["Row 4 — Is a dependency the real cause?"]
        R4A["orders-db connections vs 600 limit"]
        R4B["Lambda throttles and SQS backlog age"]
        R4C["NLB resets by side and TLS errors"]
    end
    R1 --> R2 --> R3 --> R4
```

Row 1 is the only row that pages anyone; rows 2–4 are for locating the cause once paged. The
ordering matters because the most common triage mistake is to start at row 4 — "is the database
OK?" — before knowing whether the problem is everywhere or in one AZ, which row 2 answers in
seconds.

### Alarms built from metric math

An *alarm* is a rule on a metric: if the value crosses a threshold for N of M periods, change
state and notify. *Metric math* lets an alarm watch an expression computed from several metrics,
which is how you build ratios. Riverbend's primary edge alarm watches the combined 5xx percentage:

```json
[
  {"Id": "req",  "ReturnData": false,
   "MetricStat": {"Metric": {"Namespace": "AWS/ApplicationELB", "MetricName": "RequestCount",
     "Dimensions": [{"Name": "LoadBalancer", "Value": "app/rb-public-alb/7f3c2a1b9d8e6f45"}]},
     "Period": 60, "Stat": "Sum"}},
  {"Id": "elb5", "ReturnData": false,
   "MetricStat": {"Metric": {"Namespace": "AWS/ApplicationELB", "MetricName": "HTTPCode_ELB_5XX_Count",
     "Dimensions": [{"Name": "LoadBalancer", "Value": "app/rb-public-alb/7f3c2a1b9d8e6f45"}]},
     "Period": 60, "Stat": "Sum"}},
  {"Id": "tgt5", "ReturnData": false,
   "MetricStat": {"Metric": {"Namespace": "AWS/ApplicationELB", "MetricName": "HTTPCode_Target_5XX_Count",
     "Dimensions": [{"Name": "LoadBalancer", "Value": "app/rb-public-alb/7f3c2a1b9d8e6f45"}]},
     "Period": 60, "Stat": "Sum"}},
  {"Id": "err_pct", "Label": "5xx percent",
   "Expression": "100 * (FILL(elb5, 0) + FILL(tgt5, 0)) / req", "ReturnData": true}
]
```

`FILL(elb5, 0)` replaces missing datapoints with zero. It is needed because, as `O-06` explains,
the error-count metrics are simply absent in a minute with no errors, and without `FILL` the
expression would produce no value in exactly the minutes you most want it to read 0.

The threshold comes from the service-level objective rather than from instinct. Riverbend's
storefront has a monthly availability objective of 99.9%, so the *error budget* — the fraction of
requests allowed to fail — is 0.1%. A *burn rate* is how many times faster than "exactly on
budget" you are consuming it:

```
Monthly budget                        = 0.1% of requests
Burn rate 14.4 for 1 hour consumes    = 14.4 × (1 h ÷ 720 h per month) = 2% of the month's budget
Error ratio that means burn rate 14.4 = 14.4 × 0.1% = 1.44%
Burn rate 6 for 6 hours consumes      = 6 × (6 ÷ 720) = 5% of the budget
Error ratio that means burn rate 6    = 6 × 0.1% = 0.6%
```

So the fast page is "`err_pct` above 1.44 for 5 of 5 minutes and above 1.44 averaged over the last
hour", and the slow ticket is "above 0.6 over six hours". Both are cheaper to reason about than a
fixed "more than 100 errors" threshold, which means something different at 2,100 requests per
second than at 18,000.

### How an alarm behaves when data is missing

The state machine of a CloudWatch alarm has three states, and the third is where blind spots
live. Look at which transitions depend on the *treat missing data* setting.

```mermaid
stateDiagram-v2
    [*] --> INSUFFICIENT_DATA
    INSUFFICIENT_DATA --> OK: datapoints present and below threshold
    INSUFFICIENT_DATA --> ALARM: datapoints present and breaching
    OK --> ALARM: N of M datapoints breach
    ALARM --> OK: datapoints recover
    OK --> INSUFFICIENT_DATA: metric stops publishing and treatMissingData is missing
    OK --> OK: metric stops publishing and treatMissingData is notBreaching
    OK --> ALARM: metric stops publishing and treatMissingData is breaching
```

The default, `missing`, moves the alarm to `INSUFFICIENT_DATA` when the metric stops arriving — and
almost nobody routes `INSUFFICIENT_DATA` to a pager. For error-count alarms, the right setting is
`notBreaching` (no errors published means no errors happened) combined with `FILL`. For traffic
alarms, it is the opposite: a missing `RequestCount` means no traffic, which is an outage, so the
traffic-floor alarm uses `breaching`.

## The failure catalogue

### O-01 · ELB 5xx and target 5xx misread

**What you see.** At 20:15 US Eastern on a weekday, `HTTPCode_ELB_5XX_Count` on `rb-public-alb`
rises from near zero to 1,800 per minute. `HTTPCode_Target_5XX_Count` is flat. The incident
channel fills with "the ALB is broken" and someone opens an AWS support case at the highest
severity. Twenty-five minutes later the cause turns out to be a `checkout-api` release that
changed the Node.js HTTP server's keep-alive timeout from 75 seconds to 5 seconds.

**Mechanism.** The name `HTTPCode_ELB_5XX_Count` means "5xx responses **generated by** the load
balancer", not "5xx responses **caused by** the load balancer". When a target closes a connection
just as the ALB sends a request down it (`C-01`), the target never sends a status, so the ALB has
to invent one: 502. When a target is too slow (`C-02`), the ALB invents a 504. When a target group
is empty (`I-02`), the ALB invents a 503. In all three the target is the cause and the ALB is the
messenger. The rate is also worth deriving, because it tells you how widespread the problem is:
1,800 per minute is 30 per second, and 30 ÷ 18,000 = 0.17% of all requests — small enough that
only a subset of targets or a subset of connections is affected, which already points away from
"the ALB is broken".

**Confirm it.** Run the classification query from the access-log section. The signature of a
target-caused ELB 502 is `elb_status_code = 502`, `target_status_code = '-'`,
`target_processing_time = -1`, and a real `target_ip` — the ALB chose a target and the target
dropped the request. Group by `target_group_arn` and the 1,800 per minute land on one group,
`rb-checkout-api`. Cross-check with the deploy log: the errors start within a minute of the
release reaching its first pods.

**Recover.** Roll back the release, or set the server's keep-alive timeout above the ALB's idle
timeout (`server.keepAliveTimeout = 65000` in Node.js against the ALB's 60 seconds — the full
reasoning is in `C-01`).

**Prevent.** Never show the two metrics on a dashboard as one "5xx" line, and never label the ELB
line "ALB errors". Riverbend labels them **"5xx the ALB had to generate — usually a target
problem"** and **"5xx the targets sent"**. Add a per-target-group access-log query to the runbook
as the first step, and put the keep-alive rule into the service template (see
[doc 21](21-golden-defaults-and-checklists.md)).

### O-02 · Averages hide one bad target or AZ

**What you see.** The storefront feels slow to customers in some sessions but not others. The
dashboard shows `TargetResponseTime` average at 84 ms, well under the 120 ms alarm threshold.
Nothing fires for an hour.

**Mechanism.** An average over all targets in all AZs blends a small bad population into a large
good one. In this incident the targets in `use1-az4` averaged 156 ms, because a noisy neighbour on
one of that AZ's node groups was stealing CPU, while the other two AZs averaged 48 ms. With
traffic split evenly across three AZs the blended average is:

```
(48 + 48 + 156) ÷ 3 = 84 ms     ← below the 120 ms alarm
```

A third of all requests were nearly twice as slow as the objective allowed, and the metric the
alarm watched could not show it. The same arithmetic hides a single bad target: one of
`checkout-api`'s 41 pods at peak failing every request is 1 ÷ 41 = 2.4% of checkout traffic —
alarming in an error-rate chart, invisible in a latency average, because the failures are fast.

**Confirm it.** Re-plot `TargetResponseTime` at `p99` with the `AvailabilityZone` dimension, one
line per AZ. The bad AZ separates immediately. For a single bad target, use the Athena latency
query grouped by `target_ip`, or `AnomalousHostCount` if the target group uses weighted random
with Automatic Target Weights, which reports targets the ALB has identified as outliers
(`A-02` in [doc 03](03-application-load-balancer-in-depth.md)).

**Recover.** For an AZ-scoped problem, shift traffic away from the AZ with an ARC zonal shift
(`Z-01` in [doc 06](06-availability-zones-cross-zone-and-zonal-shift.md)) while you investigate,
after checking the remaining two AZs have the headroom (`Z-02`). For a single target, deregister
it.

**Prevent.** Alarm on `p99`, not `Average`, and alarm **per AZ**, with a threshold on the *worst*
AZ rather than the blend. In metric math: `MAX([p99_az1, p99_az2, p99_az4])`. Keep a "spread"
panel — worst AZ minus best AZ — because a widening spread is the earliest visible sign of a gray
zonal failure.

### O-03 · Access logs arrive too late for live triage

**What you see.** Ten minutes into an incident, the on-call engineer runs the Athena
classification query for "the last five minutes" and gets zero rows. They conclude the errors have
stopped. They have not.

**Mechanism.** The ALB writes access logs to S3 in intervals of five minutes, per node, after each
interval closes. A request at 01:14:07 UTC belongs to the 01:10–01:15 file, which is written some
time after 01:15 — AWS describes delivery as every five minutes, not as a latency bound, so plan on
the file appearing a few minutes after its interval ends. Add the time for you to notice, open
Athena, and run the query:

```mermaid
gantt
    title When a 01:14:07 request becomes queryable
    dateFormat mm:ss
    axisFormat %M:%S
    section The request
    Request served           :r1, 14:07, 1s
    section Log delivery
    Interval still open      :d1, 14:07, 53s
    File written to S3       :d2, after d1, 3m
    section Triage
    Athena query runs        :q1, after d2, 40s
```

In practice, the newest access-log data is three to ten minutes old. For a problem that started
two minutes ago, the log has nothing yet; for a problem that stopped, the log keeps showing it for
several minutes after the fix. Both mislead.

**Confirm it.** Compare the newest object's `LastModified` time with the clock:

```bash
aws s3api list-objects-v2 --bucket rb-prod-alb-logs-use1 \
  --prefix rb-public-alb/AWSLogs/418272790011/elasticloadbalancing/us-east-1/2026/11/20/ \
  --query 'sort_by(Contents,&LastModified)[-3:].[Key,LastModified]' --output text
```

**Recover.** During the incident, use one-minute CloudWatch metrics for *whether* and *where*, and
the access log for *which* and *why* once the data has landed. Do not use the log to decide
whether the incident is over.

**Prevent.** Write it into the runbook explicitly: "access logs lag by up to ten minutes; use them
for attribution, never for 'is it still happening'". For the few services where per-request detail
is needed in seconds, the target's own structured logs, shipped to CloudWatch Logs within seconds
by Fluent Bit, are the live source — joined to the ALB by trace ID (`O-12`).

### O-04 · No alarm when scaling is pinned at max

**What you see.** Black Friday, 2026-11-27, 20:40 US Eastern. `catalog-search` p99 climbs from
110 ms to 900 ms over forty minutes. Every instance is healthy, every health check passes, the ASG
reports no failures. The first page is a burn-rate alarm on the storefront's error ratio, by which
time search has been degraded for half an hour.

**Mechanism.** The ASG's maximum is 45 instances. At 170 requests per second per instance (the
target-tracking value derived in [doc 01](01-the-running-systems-and-their-numbers.md)), 45
instances carry 45 × 170 = 7,650 requests per second at the target utilisation. A site-wide
promotion put the search box on the home page, and Black Friday search traffic reached 15,200 per
second — 3.3 times a normal evening peak of 4,560. The autoscaler wanted 15,200 ÷ 170 = 89.4,
rounded up to 90 instances, and was allowed 45. From that moment every instance ran at
15,200 ÷ 45 = 338 requests per second, which is 338 ÷ 380 = 89% of its measured capacity — well
onto the steep part of the utilisation–latency curve, where p99 multiplies (MicroservicesPOF's
[utilisation curve](../MicroservicesPOF/12-capacity-autoscaling-and-noisy-neighbours.md)).
Being at maximum is not an error to the ASG: it is a configured limit being respected, so it
produces no failed activity and no event. (`P-06` in [doc 12](12-scaling-policies-and-the-control-loop.md)
covers why the maximum was set where it was.)

**Confirm it.** Plot `GroupDesiredCapacity` and `GroupMaxSize` together; they are equal from 20:12
onward. In the activity history, the last successful scale-out sets desired to 45 and nothing
follows.

**Recover.** Raise the maximum — after checking that what sits behind `catalog-search` (the index
refresh pipeline, any database it calls) can absorb the extra instances, and that the account's
On-Demand vCPU quota allows them: 95 instances × 8 vCPUs = 760 vCPUs for this group alone
(`Q-03`). Expect the new instances to take the 12 minutes 45 seconds derived in doc 01 to serve,
which is why the maximum is something to review *before* the event:

```bash
aws autoscaling update-auto-scaling-group \
  --auto-scaling-group-name rb-catalog-search-prod --max-size 95
```

**Prevent.** Alarm on the relationship, not the value:

```json
[
  {"Id": "desired", "ReturnData": false, "MetricStat": {"Metric": {"Namespace": "AWS/AutoScaling",
    "MetricName": "GroupDesiredCapacity",
    "Dimensions": [{"Name": "AutoScalingGroupName", "Value": "rb-catalog-search-prod"}]},
    "Period": 60, "Stat": "Maximum"}},
  {"Id": "maxsize", "ReturnData": false, "MetricStat": {"Metric": {"Namespace": "AWS/AutoScaling",
    "MetricName": "GroupMaxSize",
    "Dimensions": [{"Name": "AutoScalingGroupName", "Value": "rb-catalog-search-prod"}]},
    "Period": 60, "Stat": "Maximum"}},
  {"Id": "at_max", "Label": "pinned at max", "Expression": "IF(desired >= maxsize, 1, 0)", "ReturnData": true}
]
```

Fire when `at_max` is 1 for 10 of 10 minutes, as a ticket during normal hours and a page during a
declared peak event. Add the same alarm for every HPA via the PromQL rule shown earlier. And
review the maximum against forecast peaks before every major event, because a maximum set for last
year's traffic is a quiet outage waiting for this year's.

### O-05 · Latency improves during the outage

**What you see.** During a `checkout-api` incident, the p99 `TargetResponseTime` for the checkout
target group *drops* from 310 ms to 90 ms, exactly while the error rate jumps to 9%. A dashboard
reader who only watched latency would conclude the service had become faster.

```mermaid
xychart-beta
    title "checkout target group, p99 TargetResponseTime in ms"
    x-axis ["20:00", "20:01", "20:02", "20:03", "20:04", "20:05", "20:06", "20:07", "20:08", "20:09"]
    y-axis "p99 ms" 0 --> 400
    line [310, 305, 320, 140, 95, 90, 92, 300, 315, 310]
```

```mermaid
xychart-beta
    title "checkout target group, 5xx percent"
    x-axis ["20:00", "20:01", "20:02", "20:03", "20:04", "20:05", "20:06", "20:07", "20:08", "20:09"]
    y-axis "percent" 0 --> 10
    bar [0.1, 0.1, 0.2, 6.5, 8.8, 9.1, 9.0, 0.4, 0.1, 0.1]
```

**Mechanism.** Two effects combine. First, the requests that fail fastest are the ones that never
get a target response at all — ELB-generated 502s and 503s — and they are not included in
`TargetResponseTime`, because there was no target response to time. Second, a broken service
usually fails *quickly*: here the pods had lost their database credentials after a secret rotation
and returned `500` in 4 ms instead of doing 300 ms of real work. Those 4 ms responses are included,
and 9% of the population at 4 ms pulls the 99th percentile down. Latency got better because work
stopped being done.

**Confirm it.** Plot `RequestCount` broken down by status class alongside latency. Or in the
access log, compare the p99 of `target_processing_time` for `target_status_code` 2xx against all
codes: the 2xx p99 is unchanged at about 310 ms; only the blend moved.

**Recover.** Treat the error-rate signal as primary. Fix the cause — here, restart the pods after
the secret propagated.

**Prevent.** Never alarm on latency alone, and where you can, measure latency of **successful**
requests only (an application histogram filtered to 2xx, or a Logs Insights query filtered on
status). Pair every latency panel with an error panel directly beneath it, with the same time axis,
so a drop in one and a jump in the other are seen together.

### O-06 · Sparse metrics make an error alarm blind

**What you see.** At 03:20 US Eastern a bad CloudFront configuration change points the origin of
`shop.riverbend.com` at a staging hostname. For twelve minutes every customer gets an error page
from CloudFront. `rb-public-alb` receives almost nothing. Not one ALB alarm fires.

**Mechanism.** CloudWatch load-balancer metrics are published only when there is something to
report: with no requests there is no `RequestCount` datapoint, and with no errors there is no
`HTTPCode_ELB_5XX_Count` datapoint. Riverbend's error alarm was a ratio of errors to requests. With
both inputs absent, the expression produced no value; the alarm moved to `INSUFFICIENT_DATA`, which
was routed nowhere. The outage existed only as an absence, and the alarm set had no rule for
absence.

**Confirm it.** Look at the raw `RequestCount` for the period: the graph has a gap, not a dip to
zero. Check the alarm history for a transition to `INSUFFICIENT_DATA` at 03:20.

**Recover.** Roll back the CloudFront change. CloudFront's own error-rate metrics
(`5xxErrorRate` in the `AWS/CloudFront` namespace, which is published in us-east-1) show the
outage directly.

**Prevent.** Add a **traffic floor** alarm that treats missing data as breaching. The floor comes
from the curve: Riverbend's quietest hour is 04:00 at 2,100 requests per second, which is 126,000
per minute, so alarm on fewer than 40,000 per minute — about a third of the lowest normal value —
for 5 consecutive minutes:

```bash
aws cloudwatch put-metric-alarm \
  --alarm-name rb-public-alb-traffic-floor \
  --namespace AWS/ApplicationELB --metric-name RequestCount \
  --dimensions Name=LoadBalancer,Value=app/rb-public-alb/7f3c2a1b9d8e6f45 \
  --statistic Sum --period 60 --evaluation-periods 5 --datapoints-to-alarm 5 \
  --threshold 40000 --comparison-operator LessThanThreshold \
  --treat-missing-data breaching \
  --alarm-actions arn:aws:sns:us-east-1:418272790011:rb-oncall-page
```

Use `FILL(m, 0)` in every error-ratio expression and `notBreaching` on error-count alarms, so the
two kinds of alarm cover each other: one fires on errors, the other fires on silence. And alarm at
the edge (CloudFront) as well as at the origin, because the edge sees requests the origin never
receives.

### O-07 · Launch failures hidden behind a healthy-looking desired capacity

**What you see.** `GroupDesiredCapacity` for `rb-catalog-search-prod` reads 30 — correct for the
traffic. `GroupInServiceInstances` reads 21, and has for 18 minutes. Nobody notices, because the
dashboard shows desired capacity and the team reads it as "we have 30".

**Mechanism.** Desired capacity is a *request*, not a *fact*. Each launch attempt into the AZ
named `us-east-1d` in this account failed with `InsufficientInstanceCapacity` for r7g.2xlarge
(`Q-02` in [doc 15](15-capacity-planning-headroom-quotas-and-spot.md)). The ASG retries, and each
retry is recorded as a failed activity, but a failed activity is not an alarm. Nine of the 30
instances never existed, so the 21 that did ran at 30 ÷ 21 = 1.43 times their planned load.

**Confirm it.** The activity history shows repeated `Failed` launches with the capacity message.
EventBridge also receives an event for each failure; check whether anything is subscribed:

```bash
aws events list-rules --name-prefix rb-asg-launch-failed
```

**Recover.** Let the ASG launch elsewhere: add instance types to the mixed instances policy
(r7g.2xlarge, r6g.2xlarge, r7i.2xlarge — all with 64 GiB, so the 14 GB index fits on each) so the
failed AZ can be filled from another capacity pool. This is the same diversification `Q-02`
recommends as prevention.

**Prevent.** Alarm on the gap: `GroupDesiredCapacity - GroupInServiceInstances > 0` for 10 of 10
minutes (comfortably longer than the 5½-minute normal launch-to-in-service time). Route the
EventBridge event to the team channel:

```json
{
  "source": ["aws.autoscaling"],
  "detail-type": ["EC2 Instance Launch Unsuccessful"],
  "detail": { "AutoScalingGroupName": ["rb-catalog-search-prod"] }
}
```

### O-08 · The load balancer's total hides one dead service

**What you see.** `seller-onboarding` — the flow new sellers use to open a shop — is completely
down for 47 minutes. The `rb-public-alb` 5xx alarm never fires. The incident is found when the
sales team escalates.

**Mechanism.** `seller-onboarding` serves 40 requests per second of the ALB's 18,000 at peak.
Total failure of that service moves the ALB-level error ratio by:

```
40 ÷ 18,000 = 0.22%    ← below the 0.6% slow-burn and 1.44% fast-burn thresholds
```

An ALB with 52 target groups is 52 services, and an ALB-level alarm is the blended error rate of
all of them. Small services are invisible in it. Worse, the cause here was an ELB-generated 503 —
the target group had been emptied by a mistaken rollout (`I-02`) — and ELB-generated codes are not
published per target group, so even a per-group dashboard built only from CloudWatch showed
nothing.

**Confirm it.** The access log attributes every request to a group:

```sql
SELECT regexp_extract(target_group_arn, 'targetgroup/([^/]+)/', 1) AS target_group,
       count_if(elb_status_code >= 500) * 100.0 / count(*)        AS err_pct,
       count(*)                                                    AS requests
FROM alb_access_logs
WHERE day = '2026/11/20'
GROUP BY 1 HAVING count(*) > 1000
ORDER BY err_pct DESC LIMIT 10;
```

`rb-seller-onboarding` shows 100%. CloudWatch shows the root cause directly:
`HealthyHostCount` for that group was 0 — not "unhealthy", but nothing registered.

**Recover.** Restore the targets (roll back the rollout, or re-register).

**Prevent.** Alarm **per target group** on two things CloudWatch does publish per group:
`HealthyHostCount` `Minimum` below the group's floor (at least 1 per enabled AZ), and the target
5xx ratio `HTTPCode_Target_5XX_Count ÷ RequestCount`. Generate these alarms from the same
infrastructure code that creates the target group, so a new service cannot exist without them.
For ELB-generated errors per group, run the Athena query on a schedule (every 15 minutes is
enough for small services) and alarm on its result.

### O-09 · 460s ignored because they are 4xx

**What you see.** Customers report checkout timing out with a CloudFront error page. The ALB's
5xx metrics are clean. `HTTPCode_ELB_4XX_Count` has risen, but 4xx are "client errors" and are
excluded from every Riverbend alarm.

**Mechanism.** Status 460 is an ALB-specific code meaning **the client closed the connection
before the load balancer could respond**. Here, the client is CloudFront. CloudFront has its own
*origin response timeout* — 30 seconds by default — and when `checkout-api` took longer than that
(a slow payment provider call), CloudFront gave up, closed its connection to the ALB, and returned
a 504 to the customer. The ALB, still waiting for the target, recorded 460 when its client
vanished. The user-facing failure is a 5xx at the edge; the origin's record of it is a 4xx. Depending
on the request method and the distribution's *connection attempts* setting, CloudFront may also
retry the origin, sending more work to a target that was already too slow — check your
distribution's settings rather than assuming either way.

**Confirm it.** The 460 query from the access-log section, grouped by path, shows
`/api/checkout/confirm` dominating. The `target_processing_time` of 460 rows is `-1` (no response
arrived) and the gap between `request_creation_time` and `time` is about 30 seconds — the
CloudFront timeout, not the ALB's 60-second idle timeout.

**Recover.** Fix the slow dependency, or give that path a deadline shorter than CloudFront's so
the application fails cleanly with a retryable error instead of leaving the request hanging.

**Prevent.** Treat 460 as a latency signal and alarm on it separately from other 4xx. Line up the
timeout chain so each layer gives up *before* the one in front of it — application deadline < ALB
idle timeout < CloudFront origin response timeout — as derived in
[doc 07](07-connections-timeouts-keepalive-and-draining.md). And watch CloudFront's own
`5xxErrorRate`, which saw these failures as what they were.

### O-10 · NLB resets attributed to the wrong side

**What you see.** Two of the three logistics partners on the PrivateLink endpoint service report
`connection reset by peer` on pooled connections every few minutes. The `partner-gateway` team
spends a day looking for a bug in their TLS handling.

**Mechanism.** The NLB splits TCP resets by who sent them. Look at which side originates the reset
in each case:

```mermaid
sequenceDiagram
    participant P as Partner client pool
    participant N as rb-partner-nlb TLS listener
    participant G as partner-gateway pod
    P->>N: request on pooled connection
    N->>G: forwarded
    G-->>N: response
    N-->>P: response
    Note over P,G: connection sits idle for 350 s — partner pool keeps it for 900 s
    N--xP: RST sent by the NLB — counted as TCP_ELB_Reset_Count
    N--xG: RST to the target as well
    Note over P: next request on that connection fails with connection reset by peer
```

`TCP_ELB_Reset_Count` counts resets the **load balancer generated** — for idle timeout expiry,
among other reasons. `TCP_Target_Reset_Count` counts resets the target sent, and
`TCP_Client_Reset_Count` resets the client sent. The partners' pools kept idle connections for 900
seconds; the NLB's TLS listener idle timeout is fixed at 350 seconds and, unlike the TCP listener's,
cannot be raised (`N-02` in [doc 04](04-network-and-gateway-load-balancers.md)). The NLB reset
every connection that sat idle past 350 seconds, and the next request on it failed.
`partner-gateway` was never involved.

**Confirm it.** `TCP_ELB_Reset_Count` on `rb-partner-nlb` rises in step with the partner reports,
while `TCP_Target_Reset_Count` stays flat. That single comparison, made on day one, would have
saved the day of searching.

**Recover.** Ask the partners to set their pool's idle eviction below 350 seconds (300 is a safe
value), or to send TCP keep-alives more often than every 350 seconds.

**Prevent.** Chart the three reset counters as three separately labelled lines, never summed. Put
"fixed 350-second TLS idle timeout" in the partner integration guide, with the required client
setting.

### O-11 · Unhealthy targets with no recorded reason

**What you see.** After a deploy, 6 of `checkout-api`'s 41 targets are `unhealthy`. The dashboard
shows `UnHealthyHostCount = 6` and nothing else. The engineer restarts the six pods; they come back
unhealthy.

**Mechanism.** A count says how many but not why. The ALB knows why for every target, as a
*reason code*, and exposes it only through the API. The reasons distinguish completely different
failures: `Target.Timeout` (the health check got no answer in 5 seconds — the process is overloaded
or stuck), `Target.ResponseCodeMismatch` (it answered, with the wrong status — the endpoint itself
is failing or redirecting), `Target.FailedHealthChecks` (connection-level failure), and
`Elb.InitialHealthChecking` or `Target.DeregistrationInProgress` (not a failure at all — a target
still coming up or going away). In this case the reason was `Target.ResponseCodeMismatch` with the
description "Health checks failed with these codes: [301]": the new release redirected `/healthz`
to `/healthz/` and the matcher accepted only 200.

**Confirm it.**

```bash
aws elbv2 describe-target-health \
  --target-group-arn arn:aws:elasticloadbalancing:us-east-1:418272790011:targetgroup/rb-checkout-api/2b9e4d71c0a3f512 \
  --query 'TargetHealthDescriptions[?TargetHealth.State!=`healthy`].[Target.Id,TargetHealth.Reason,TargetHealth.Description]' \
  --output table
```

**Recover.** Fix the redirect (or, as a stopgap, widen the matcher to `200,301` — and then remove
that again, because a health check that accepts redirects will also accept a misrouted endpoint).

**Prevent.** Put the reason code on the dashboard: a scheduled Lambda that calls
`describe-target-health` once a minute for each target group and publishes a count per reason
code as a custom metric. Riverbend's version publishes about 50 group × reason series, which is
cheap (the cost of custom metrics is worked through in `M-10` of
[doc 18](18-cost-of-load-balancing-and-scaling.md)). Restarting a target before reading its reason
code should be a step the runbook forbids.

### O-12 · No trace ID joining the ALB to the application

**What you see.** The access log shows a 502 on `/api/checkout/confirm` at 01:14:07.482 UTC to
target `10.40.33.17`. The `checkout-api` logs for that pod in that second contain 84 requests. No
one can say which of them, if any, was the failed one.

**Mechanism.** The ALB adds an `X-Amzn-Trace-Id` header to every request it forwards — a value like
`Root=1-673d3a2f-5c1e9b0a7d3f2e4c6b8a9d01` — and records the same value in the access log's
`trace_id` field. If the application logs the header, every ALB log line joins to its application
log lines exactly. If it does not, you are matching on timestamp and IP, which at 84 requests per
second per pod is guesswork.

**Confirm it.** Search the application logs for the trace ID from the access log; zero results
means the header is not being logged.

**Recover.** For the incident in hand, narrow by timestamp and path, and accept the uncertainty.

**Prevent.** Make logging `X-Amzn-Trace-Id` part of the service template (Riverbend's logging
library reads it into a `trace_id` field on every line). With it in place, the join is one Logs
Insights query over the application's log group:

```
fields @timestamp, trace_id, path, status, duration_ms, upstream, pod
| filter trace_id = "Root=1-673d3a2f-5c1e9b0a7d3f2e4c6b8a9d01"
| sort @timestamp asc
```

and the aggregate version that finds which pods are failing, in the live logs, without waiting for
the access log to land (`O-03`):

```
fields @timestamp, status, pod
| filter service = "checkout-api" and status >= 500
| stats count(*) as errors by bin(1m), pod
| sort errors desc
| limit 20
```

If you use X-Ray or OpenTelemetry, propagate the same root ID so traces, application logs, and the
ALB log all share one key.

## What to take away

1. **Know where each metric is measured.** Node metrics describe the client conversation,

   target metrics describe the target, and nothing describes what never reached the ALB. Most
    misreadings are a metric read as if it were measured somewhere else.
2. `HTTPCode_ELB_5XX_Count` **means "the ALB generated the response", not "the ALB is at fault".**

   Most ELB 502s, 503s and 504s are caused by targets. Label the two 5xx lines on every dashboard so
    nobody reads them as one.
3. **The access log answers "which" and "why"; metrics answer "whether" and "where".** Classify 5xx

   by `elb_status_code`, `target_status_code` and the `-1` timing fields, and filter `-1` out of
    every latency calculation.
4. **The log is three to ten minutes behind.** Use it for attribution, never to decide whether an

   incident is still happening.
5. **Averages hide the bad AZ and the bad target.** Use `p99`, split by `AvailabilityZone`, and alarm

   on the worst AZ rather than the blend.
6. **Latency can improve during an outage**, because failed requests are excluded or fast. Pair

   every latency signal with an error signal, and prefer latency of successful requests.
7. **An outage that stops traffic produces no error metrics.** Alarm on a traffic floor with

   missing data treated as breaching, and use `FILL(m, 0)` in error ratios.
8. **An ALB-level alarm is a blend of every service behind it.** Alarm per target group on

   `HealthyHostCount` and target 5xx; use the access log for ELB-generated errors per group.
9. **Watch the autoscaler's relationships, not its values:** desired equal to max (`O-04`), and

   desired above in-service (`O-07`). Neither is an error to the ASG, so neither alerts by default.
10. **Read the reason before you restart.** `describe-target-health` reason codes and the scaling

    activity history state the cause in words; the counts on a dashboard never do.
11. **Log** `X-Amzn-Trace-Id` **in every service.** It is the only exact join between the load

    balancer's view of a request and the application's.
