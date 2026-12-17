# Pod Networking and the CNI

Rule 2 of the Kubernetes network model says every pod can reach every other pod in the cluster by its
address, without address translation. Kubernetes itself does nothing to make that true. It calls a
plugin, and the plugin does the work: gives the pod an address, connects the pod's namespace to the
node, and makes sure that the address is reachable from every other node. That plugin is the **CNI
plugin**, and this doc is about what it does, the three broad ways it can do it, how the AWS VPC CNI
and Cilium do it at Copperline, and how each design runs out of addresses, mishandles packet sizes,
or fails on a single node.

The failure catalogue at the end (`P-01` to `P-08`) is where the most expensive failure in this
primer lives: one zone's pod subnet running out of address prefixes during a failover, derived in
doc 01 and revisited here in full.

---

## What happens when a pod starts

The sequence matters for debugging, because a failure at each step produces a different symptom.

```mermaid
sequenceDiagram
    participant S as Scheduler
    participant K as kubelet on the node
    participant R as containerd
    participant C as CNI plugin binary
    participant D as CNI agent, aws-node or cilium
    participant V as VPC and EC2 API
    S->>K: pod bound to this node
    K->>R: create the pod sandbox
    R->>R: create a network namespace and the pause container
    R->>C: CNI ADD with the namespace path and pod name
    C->>D: ask for an address for this pod
    D-->>C: address from the warm pool
    D->>V: in the background, attach more prefixes if the pool is low
    C->>C: create veth pair, move one end into the pod, set address and routes
    C-->>R: result with the pod address
    R-->>K: sandbox ready
    K->>R: start the init containers and app containers
    K->>K: report the pod address in the pod status
```

Step by step:

1. The **scheduler** picks a node based on CPU, memory and constraints. It knows nothing about
   addresses, except through the node's configured maximum pod count.
2. The **kubelet** on that node asks the container runtime (**containerd**) for a **pod sandbox**.
3. containerd creates the network namespace and starts the "pause" container that holds it.
4. containerd runs the **CNI plugin binary** named in the node's CNI configuration
   (`/etc/cni/net.d/`), passing it the command `ADD`, the namespace's path and the pod's identity. A
   CNI plugin is literally an executable that is run once per pod start and once per pod deletion
   (with `DEL`).
5. The binary asks a long-running **agent** on the node — the VPC CNI's `aws-node` (whose address
   manager is called `ipamd`) or the Cilium agent — for an address. The agent hands one out from a
   pool of addresses it has already attached to the node.
6. The binary creates the veth pair, moves one end into the pod's namespace, configures the address,
   the default route and the neighbour entry described in doc 02, and adds the host route on the node.
7. Only then do the pod's containers start.

The consequence: **if the CNI step fails, the pod never gets further than `ContainerCreating`**, and
the reason is written into the pod's events, not into the application's logs (it has not started):

```bash
kubectl --context use1-prod-b -n catalog describe pod catalog-svc-6b8d4-9hq2w | tail -5
```

```
Warning  FailedCreatePodSandBox  12s (x14 over 3m)  kubelet  Failed to create pod sandbox:
  rpc error: ... failed to setup network for sandbox "...": plugin type="aws-cni" name="aws-cni"
  failed (add): add cmd: failed to assign an IP address to container
```

That message means the agent's pool was empty and it could not get more addresses. The question is
always *why* — and the answer is almost always in the agent's own logs or in the subnet, not in
Kubernetes.

A second consequence: **an already running pod does not depend on the CNI agent.** Its namespace,
veth, routes and address were set up when it started; the kernel keeps forwarding its packets even if
the agent crashes. A dead CNI agent breaks *new* pods on that node, not existing ones. Keep that in
mind for `P-03`.

---

## Three ways to make a pod address reachable

Every CNI plugin must solve the same problem: a packet addressed to `100.64.41.7` leaves a node, and
the network between nodes must deliver it to the node that hosts that pod. There are three families
of answers.

### Overlay: hide pod addresses inside node-to-node packets

The plugin wraps each pod-to-pod packet in an outer packet addressed from the source node to the
destination node, and the destination node unwraps it. The network between nodes only ever sees node
addresses. The wrapping formats are VXLAN, Geneve, IP-in-IP and WireGuard (which also encrypts).

- *Good:* pod addresses can be anything, and the underlying network needs no knowledge of them. Easy
  to run anywhere.
- *Cost:* every packet carries extra headers, so the pod's usable packet size is smaller than the
  node's. VXLAN adds **50 bytes** (an outer Ethernet header of 14, an outer IP header of 20, a UDP
  header of 8 and a VXLAN header of 8). On a network with a 1,500-byte MTU, pods must use
  1,500 − 50 = **1,450**; on a 9,001-byte VPC, 9,001 − 50 = **8,951**. Get that wrong and you get
  `P-04`. The underlying network also cannot see or filter by pod address, so cloud security groups
  and flow logs only show node addresses.
- *Examples:* Flannel, Calico in VXLAN or IP-in-IP mode, Cilium in tunnel mode.

### Routed: teach the network where each node's pod range is

Each node is given a block of pod addresses, and the plugin advertises "this block is behind this
node" to the network's routers, usually with BGP. Packets travel unwrapped.

- *Good:* no encapsulation overhead; pod addresses are visible to the network.
- *Cost:* you need routers that will accept the routes, which public clouds generally do not offer for
  VPC routing at this scale.
- *Examples:* Calico in BGP mode, Cilium with native routing and BGP, on premises.

### Cloud-native: make pod addresses real addresses in the cloud network

The plugin asks the cloud provider to attach pod addresses directly to the node's virtual network
interfaces. The cloud network then knows natively which node owns each address.

- *Good:* no encapsulation, full packet size, pod addresses work in cloud security groups, flow logs
  and load balancers (which is why Copperline's ALBs can target pods directly, doc 06).
- *Cost:* every pod consumes an address from a real cloud subnet, so you inherit the subnet's size
  limits; how many addresses a node can hold depends on the instance type's interface limits; and
  attaching addresses means calls to a cloud API that is rate-limited.
- *Examples:* the AWS VPC CNI, Cilium in ENI mode, Azure CNI, GKE's VPC-native mode.

Copperline uses the third family in all four clusters: the AWS VPC CNI in the three general clusters
and Cilium's ENI mode in `use1-pci`. The rest of this doc focuses there, with overlays mentioned where
their failure modes differ.

---

## The AWS VPC CNI, piece by piece

### Network interfaces and the addresses they carry

An EC2 instance has one or more **elastic network interfaces** (ENIs). Each ENI has a primary private
address and can carry a number of additional ("secondary") private addresses. Both limits depend on
the instance type. For Copperline's general nodes, `m6i.4xlarge`: **8 ENIs**, **30 IPv4 addresses per
ENI**.

In the CNI's original mode, **secondary-IP mode**, each pod gets one secondary address. The usual
formula for the most pods a node can hold:

```
ENIs × (addresses per ENI − 1) + 2
```

The `− 1` is each ENI's primary address, which is not given to pods; the `+ 2` allows for two
host-network pods (such as `aws-node` and `kube-proxy`) that need no pod address. For an
`m6i.4xlarge`:

```
Secondary-IP mode:                         8 × (30 − 1) + 2            = 234 pods
Secondary-IP mode with custom networking:  (8 − 1) × (30 − 1) + 2      = 205 pods
```

The second line is lower because **custom networking** (explained below) does not put pods on the
primary ENI.

### Prefix delegation

Each secondary-address slot on an ENI can instead hold a whole **/28 prefix** — 16 consecutive
addresses — attached in one API call. That is **prefix delegation**:

```
Prefix slots with custom networking:       (8 − 1) × (30 − 1)          = 203 prefixes
Addresses they could hold:                 203 × 16                    = 3,248
```

No node runs 3,248 pods; the kubelet would not cope. AWS's guidance for EKS is to cap pods per node at
**110** for instance types with fewer than 30 vCPUs and 250 for larger ones, and Copperline uses 110.
The cap is set as the kubelet's `maxPods`, which is the only number the scheduler sees.

Prefix delegation has two benefits — fewer API calls, so pods start faster, and far more addresses
per node — and one cost that dominates this doc: **addresses are taken from the subnet in blocks of
16, and each block must be aligned and entirely free.**

### Warm pools

Attaching an address or prefix takes an EC2 API call, which takes from hundreds of milliseconds to a
few seconds and is rate-limited per account. So `ipamd` keeps a **warm pool** — addresses attached
to the node but not yet given to a pod — and refills it in the background. Settings on the `aws-node`
DaemonSet control the pool: `WARM_PREFIX_TARGET` in prefix mode, and `WARM_IP_TARGET`,
`MINIMUM_IP_TARGET` and `WARM_ENI_TARGET` in secondary-IP mode.

Copperline uses `WARM_PREFIX_TARGET=1`, which doc 01 turned into the number that matters:

```
Prefixes per node at 64 pods:      ⌈64 ÷ 16⌉ + 1 warm                  = 5
Addresses reserved per node:       5 × 16                              = 80
```

A warm pool is a trade between start-up speed and address consumption. With 150 nodes, the warm
prefixes alone reserve 150 × 16 = **2,400** addresses that no pod is using (introduced here). That is
cheap when the subnet is half empty and expensive when it is nearly full.

### Custom networking: pods on their own subnets

By default, the VPC CNI gives pods addresses from the same subnet as their node. **Custom networking**
lets pods use different subnets, described per Availability Zone by an `ENIConfig` object:

```yaml
apiVersion: crd.k8s.amazonaws.com/v1alpha1
kind: ENIConfig
metadata:
  name: use1-az4                     # matched to the node's zone by label
spec:
  subnet: subnet-0c3e9a17f2d4b6a80   # 100.64.64.0/19, the pod subnet for use1-az4
  securityGroups:
    - sg-0a71e4c2b9d3f5e18           # applied to the pods' ENIs, not the node's
```

Copperline uses it so that pods live in `100.64.0.0/16` (a secondary range added to every VPC) and
nodes live in the `10.x` ranges. Two details become failure modes later:

- The `ENIConfig` is **per zone**, so each zone has its own pod subnet and its own address budget.
  Addresses cannot be borrowed across zones. That is why `P-01` happens in one zone while the others
  have room.
- The `ENIConfig` names the **security groups for pod traffic**. Pods' packets are filtered by those
  groups, not by the node's. If they differ from what you expect, traffic is blocked in ways that
  inspecting the node does not reveal. `P-07`.

### Source NAT

Doc 02 explained that the VPC CNI source-NATs pod traffic leaving the VPC's ranges to the node's
primary address (controlled by `AWS_VPC_K8S_CNI_EXTERNALSNAT`, default `false`, meaning "the CNI does
the SNAT"). For Copperline that is essential, because the `100.64` pod range exists in every VPC and
cannot be routed between them.

### Cilium in ENI mode, in `use1-pci`

Cilium's ENI mode does the same job differently. The **Cilium operator** (a cluster-wide deployment,
not a per-node agent) talks to the EC2 API, creates ENIs and attaches addresses for every node; the
per-node agent hands them to pods. Copperline runs it without prefix delegation on `m6i.2xlarge`
nodes, which have **4 ENIs** of **15 addresses**:

```
Max pods:                          4 × (15 − 1) + 2                    = 58
Pod addresses per node:            4 × (15 − 1)                        = 56
```

Two practical differences from the VPC CNI matter when debugging:

- Address allocation decisions are made by the operator. If the operator is down or throttled by the
  EC2 API, nodes do not get more addresses, even though every per-node agent is healthy.
- Cilium shows its own view of address state:

```bash
kubectl --context use1-pci get ciliumnodes ip-10-40-12-77.ec2.internal \
  -o jsonpath='{.status.ipam}' | head -c 600
kubectl --context use1-pci -n kube-system exec ds/cilium -- cilium-dbg status --verbose | grep -A3 IPAM
```

---

## Where addresses run out: per zone, and in blocks

Doc 01 derived the budget for each general cluster. The short version:

```
Pod subnet per zone:               /19 = 8,192 addresses, 8,187 usable after AWS reserves 5
Usable /28 prefixes per zone:      512 − 2                             = 510
Prefixes per node:                 5
Nodes a zone can hold:             510 ÷ 5                             = 102
Normal peak per zone:              50 nodes → 250 prefixes             = 49%
Failover, evenly spread:           100 nodes → 500 prefixes            = 98%
Failover with 45% in use1-az4:     135 nodes wanted, 102 possible      → 33 nodes with no addresses
```

Three properties of this arithmetic are worth stating as rules, because they apply to every
cloud-native CNI:

1. **The budget is per zone, not per cluster.** Copperline has 1,530 usable prefixes per cluster, but
   a node can only use the 510 in its own zone. Cluster-level "address utilisation" is the wrong
   metric.
2. **The budget is counted in nodes, not pods.** Each node takes 5 prefixes whether it runs 49 pods or
   64. Packing pods densely onto fewer nodes saves addresses; spreading them thinly over many small
   nodes wastes them, because every node carries a warm prefix and a partly used one.
3. **The budget is tested only by the largest event the cluster will face.** At normal load, 49% looks
   like plenty. The number to plan against is the failover number, and the one to monitor is the
   per-zone free-prefix count.

You can read the subnet's own count directly:

```bash
aws ec2 describe-subnets --region us-east-1 \
  --filters Name=tag:copperline/cluster,Values=use1-prod-b Name=tag:copperline/role,Values=pods \
  --query 'Subnets[].[AvailabilityZoneId,CidrBlock,AvailableIpAddressCount]' --output table
```

⚠️ `AvailableIpAddressCount` counts free *addresses*, not free *aligned /28 blocks*. A subnet can show
thousands of free addresses and have no free prefix at all. That is `P-02`.

---

## MTU and the size of packets

### What MTU is, and why it matters more with Kubernetes

The **MTU** (maximum transmission unit) of an interface is the largest IP packet it will send. Every
link on a path has one; the smallest along the path is the **path MTU**. A packet larger than a link
can carry must either be split into fragments (if the sender allowed it) or dropped with an ICMP
"fragmentation needed" message sent back to the sender (if the sender set the "don't fragment" bit —
which TCP does on Linux).

TCP chooses its segment size at connection set-up. Each side announces a **maximum segment size**
(MSS), normally its own interface MTU minus 40 bytes of IP and TCP headers:

```
MSS on a 9,001-byte interface:     9,001 − 40                          = 8,961 bytes
MSS that fits an 8,500-byte path:  8,500 − 40                          = 8,460 bytes
```

Both Copperline pods on a cross-region connection have 9,001-byte interfaces, so both announce 8,961.
Neither knows the Transit Gateway in the middle carries at most 8,500. The only way they find out is
**Path MTU Discovery**: the first too-big packet is dropped by the link that cannot carry it, an ICMP
"fragmentation needed" message (type 3, code 4) goes back to the sender, and the sender's kernel
lowers its packet size for that destination.

### Why the failure looks so strange

If the ICMP message is never delivered — a security group or network ACL drops it, or a device on the
path does not send it — the sender keeps retransmitting the same too-big packet forever. The shape of
the failure follows from which packets are large:

- The TCP handshake packets are tiny, so **connections open successfully**.
- Small requests and responses fit in one small packet, so **small calls work**.
- A request or response larger than the path MTU produces a full-size packet, which vanishes, so
  **large calls hang** and then time out.

This is called a **PMTU black hole**, and it is one of the most confusing failures in networking,
because everything that people try first — `ping`, `curl` of a health endpoint, `nc` to the port —
succeeds. Inside a single Copperline VPC every link carries 9,001 bytes, so it cannot happen. It
happens where the path leaves the VPC: across the Transit Gateway (8,500) and to anything on the
internet (usually 1,500). And it happens inside a single cluster with an overlay CNI whose pod MTU was
set without subtracting the encapsulation overhead.

### Testing the path

From inside a pod (an ephemeral debug container) or a node, send pings with the "don't fragment" bit
and a chosen size. The size you give `ping` is the payload; add 8 bytes of ICMP header and 20 of IP
header to get the packet size:

```
Largest payload for an 8,500-byte path:    8,500 − 8 − 20              = 8,472
```

```bash
ping -M do -s 8472 -c 3 10.40.21.15     # 8,500-byte packets: should succeed across the TGW
ping -M do -s 8473 -c 3 10.40.21.15     # 8,501 bytes: should fail with "message too long"
                                        # if an ICMP error came back, or time out if it did not
tracepath -n 10.40.21.15                # reports the path MTU hop by hop, when ICMP works
```

A timeout on the second command, rather than an error message, is a black hole. Doc 11 (`X-02`)
walks through the cross-region version at Copperline; `P-04` below covers the general mechanism.

---

## When one node is different

Many CNI failures affect a single node: its agent is down, its ENIs are not attached, its security
group differs, its kernel settings differ. Two habits help:

- **Look at where the failing pods are scheduled.** `kubectl get pods -o wide` and group by node. If
  every failing pod is on two nodes, it is a node problem.
- **Check the CNI agent pod on that node.** It is a DaemonSet pod, so there is exactly one per node:

```bash
kubectl --context use1-prod-b -n kube-system get pods -l k8s-app=aws-node -o wide \
  --field-selector spec.nodeName=ip-10-20-77-140.ec2.internal
kubectl --context use1-prod-b -n kube-system logs aws-node-7xq2m -c aws-node --tail=50
```

On the node itself, `ipamd` writes detailed logs under `/var/log/aws-routed-eni/` (`ipamd.log` and
`plugin.log`), and exposes metrics on port 61678 — including counts of the addresses it holds and
the addresses it has assigned (names such as `awscni_total_ip_addresses` and
`awscni_assigned_ip_addresses`; check the exact names your version exports). Doc 15 turns those into
per-zone dashboards.

---

## The pod networking failure catalogue

### P-01 · One zone's pod subnet runs out of prefixes: pods stuck in `ContainerCreating`

**What you see.** During a failover from `use1-prod-a` to `use1-prod-b` at peak, `use1-prod-b`'s
autoscalers raise replica counts and Karpenter launches about 150 new nodes. Most new pods start. About
**2,100** do not: they sit in `ContainerCreating` with `failed to assign an IP address to container`.
Every one of them is on a node in `use1-az4`. The new nodes themselves are `Ready`. The other two
zones have hundreds of free prefixes.

**Mechanism.** The derivation from doc 01: each node takes 5 prefixes, each zone has 510, so a zone
holds at most 102 nodes. Karpenter placed 45% of 300 nodes — 135 — in `use1-az4`, because spot
capacity there was cheapest. The first 102 got prefixes; the remaining 33 found the subnet without a
single free aligned /28. Their `ipamd` keeps asking EC2 for a prefix, EC2 keeps refusing, and every pod
the scheduler places there fails at the CNI step:

```
Nodes without addresses:           135 − 102                           = 33
Pods that cannot start:            33 × 64                             ≈ 2,100
```

Nothing in the scheduler's model knows about addresses. It sees 33 nodes with free CPU and memory,
and keeps placing pods on them — making the problem bigger, not smaller, as the autoscalers ask for
more replicas to replace the ones that never became ready.

**Confirm it.**

```bash
# where are the stuck pods?
kubectl --context use1-prod-b get pods -A --field-selector status.phase=Pending -o wide \
  | awk 'NR>1 {print $8}' | sort | uniq -c | sort -rn | head
# which zone are those nodes in?
kubectl --context use1-prod-b get nodes -L topology.kubernetes.io/zone | grep ip-10-20-77-140
# the subnet itself
aws ec2 describe-subnets --subnet-ids subnet-0c3e9a17f2d4b6a80 \
  --query 'Subnets[].AvailableIpAddressCount'
```

Stuck pods concentrated on nodes in one zone, `aws-node` logs on those nodes repeating
`InsufficientCidrBlocks` or failing to allocate a prefix, and that zone's pod subnet near empty confirm
it.

**Recover.** Stop adding nodes in the exhausted zone: change the Karpenter `NodePool` to exclude
`use1-az4` for now, then delete (not just cordon) the 33 addressless nodes so that their pods are
rescheduled into the other zones. ⚠️ Do not lower `WARM_PREFIX_TARGET` to zero in the middle of the
incident in the hope of freeing addresses — it releases only one prefix per node, rolls `aws-node` on
every node in the cluster, and slows every new pod start while you are trying to scale out. If you
have unused space in the VPC's `100.64.0.0/16` (Copperline has a spare /18), add a second pod subnet
for that zone and reference it, but expect that to take tens of minutes to do safely.

**Prevent.** Size pod subnets for the failover case with the skew you have measured, not the average:
at 45% skew and 300 nodes, a zone needs 135 × 5 = 675 prefixes, which a /19's 510 cannot hold, so
Copperline moved to /18 pod subnets (1,022 usable prefixes, introduced here: 16,384 ÷ 16 − 2). Tell the
node autoscaler about the limit — spread constraints across zones on the `NodePool`, or a cap on nodes
per zone. Alert on free prefixes per zone, below the headroom a failover needs. And rehearse failover at
peak load; this failure is invisible at any lower load.

### P-02 · Free addresses but no free /28: prefix fragmentation

**What you see.** Pods in one zone of `euw1-prod-a` cannot get addresses, but
`AvailableIpAddressCount` for that zone's pod subnet reports **3,427 free addresses**. The other two
zones are fine.

**Mechanism.** A prefix must be a whole, aligned, entirely free block of 16. Before Copperline turned on
prefix delegation in `euw1-prod-a`, its nodes ran in secondary-IP mode, taking addresses one at a time
from wherever in the subnet was free. When the cluster migrated, one older node group stayed in
secondary-IP mode for a few weeks. Its scattered individual addresses sat inside blocks that prefixes
needed. In `euw1-az1` (introduced here):

```
Usable /28 blocks:                                                     510
Blocks already attached as prefixes:                                   220   (3,520 addresses)
Blocks containing at least one individually assigned address:          290   (1,240 addresses)
Free whole blocks:                 510 − 220 − 290                     = 0
Free addresses:                    8,187 − 3,520 − 1,240               = 3,427
```

Three thousand free addresses, and not one free prefix. Each individually assigned address "spoils"
the whole block of 16 it sits in.

**Confirm it.** List what holds addresses in the subnet and look for non-prefix assignments:

```bash
aws ec2 describe-network-interfaces --filters Name=subnet-id,Values=subnet-07e1c9b4a2d6f8031 \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,length(PrivateIpAddresses),length(Ipv4Prefixes || `[]`)]' \
  --output text | sort -k2 -n | tail
```

Interfaces with many individual private addresses and no prefixes are the fragmenters.

**Recover.** Migrate or drain the node group that is still in secondary-IP mode; as its nodes go away,
its addresses free up whole blocks.

**Prevent.** Never mix secondary-IP and prefix modes in one subnet. Reserve space for prefixes with an
AWS **subnet CIDR reservation** of type `prefix`, which stops individual addresses from being placed
inside it. Keep other things that take addresses — VPC endpoints, load balancer interfaces, Lambda
functions — out of pod subnets altogether.

### P-03 · The CNI agent is down on one node

**What you see.** Pods scheduled to one node in `use1-prod-a` stay in `ContainerCreating` with
`failed to setup network for sandbox ... connect: connection refused` (the CNI binary cannot reach the
agent). Pods that were already running on that node keep serving traffic normally.

**Mechanism.** The `aws-node` pod on that node is crash-looping. Common causes at Copperline have been:
its IAM role (through IRSA) losing a permission after a policy change; EC2 API throttling during a
mass scale-out, so `ipamd` fails its start-up checks; and a new `aws-node` version rolled to one node
group with a configuration error. Because the data plane for existing pods was programmed when they
started, they are unaffected — a clear example of the control plane failing while the data plane keeps
working.

In `use1-pci`, the equivalent is the Cilium agent crash-looping. Existing pods keep working because
the eBPF programs stay loaded in the kernel; but policy changes and new endpoints on that node are not
programmed, and new pods cannot start.

**Confirm it.**

```bash
kubectl --context use1-prod-a -n kube-system get pods -l k8s-app=aws-node -o wide | grep -v Running
kubectl --context use1-prod-a -n kube-system logs aws-node-4kd8z -c aws-node --previous | tail -30
```

**Recover.** Fix the cause the logs show (permission, configuration), or cordon and replace the node.
Taint the node so that the scheduler stops sending it pods while it is broken; otherwise every
deployment that schedules there stalls.

**Prevent.** Alert on any CNI agent pod not running, per node. Roll CNI agent changes one node group,
then one cluster, at a time (`O-04` in
[16-failure-modes-and-the-operations-playbook.md](16-failure-modes-and-the-operations-playbook.md)).
Monitor EC2 API throttling for the CNI's role.

### P-04 · MTU mismatch: small requests work, large ones hang

**What you see.** Calls between two places work for health checks and small requests, and hang until
timeout for large requests or responses. TLS handshakes sometimes hang too, when the certificate chain
is large. Retries do not help: the same calls fail every time.

**Mechanism.** Some link on the path carries smaller packets than the endpoints believe, and the ICMP
message that would tell them so is not arriving (the black hole described above). Two variants:

1. **Overlay misconfiguration inside one cluster.** A cluster running VXLAN on a 9,001-byte network
   must give pods 8,951. If the pod MTU is left at 9,001, every full-size packet becomes 9,051 bytes
   after encapsulation, too big for the network. (Not possible in Copperline's current clusters, which
   use no overlay; it is the classic form of this failure.)
2. **A smaller link between clusters or to the internet.** Copperline's 9,001-byte pods and the
   8,500-byte Transit Gateway path. The detailed cross-region case is `X-02` in
   [11-cross-cluster-connectivity-gateways-and-identity.md](11-cross-cluster-connectivity-gateways-and-identity.md).

**Confirm it.** Find the size at which `ping -M do` stops working, as shown above. Capture traffic on
the sending side: you see the same large segment retransmitted repeatedly, with no acknowledgement
and no ICMP coming back:

```bash
tcpdump -ni eth0 'host 10.40.21.15 and (tcp or icmp)' -c 200
```

**Recover.** Lower the MTU on the sending side for that path, or clamp the TCP MSS (an iptables
`TCPMSS` rule) so that connections never use segments larger than the path allows. As an emergency
measure on the senders, `net.ipv4.tcp_mtu_probing=1` makes the kernel probe smaller sizes after
repeated loss.

**Prevent.** Allow ICMP type 3 code 4 everywhere on the path — in security groups and network ACLs —
because Path MTU Discovery depends on it. Decide the MTU of every path at design time (doc 11 lists
Copperline's). Include a large-payload test in any new connectivity check, not just a `ping` or a
health-check `curl`.

### P-05 · A pod address is reused while old state still points at it

**What you see.** For a few seconds after a deploy, some calls to `inventory-svc` fail with TLS
handshake errors, or — in a namespace without the mesh — succeed with a `404` from a completely
different application.

**Mechanism.** When a pod is deleted, its address goes back to the node's warm pool, and a new pod on
the same node can receive it within seconds. But state elsewhere still refers to that address as the
*old* pod: kube-proxy rules on other nodes not yet synced (up to 1.1 s at p99), Envoy endpoint lists
not yet updated, conntrack entries for existing flows, client-side DNS caches for headless Services
(`S-08` in [04-services-kube-proxy-and-ebpf-dataplanes.md](04-services-kube-proxy-and-ebpf-dataplanes.md)).
A request meant for `inventory-svc` arrives at, say, a new `promo-engine` pod that now owns the address.

With mutual TLS, the caller's sidecar expects a certificate for `inventory-svc`'s identity and gets
`promo-engine`'s, so the handshake fails: the mesh has turned a silently wrong answer into a visible
error. Without the mesh, the request is simply delivered to the wrong application.

Recent VPC CNI versions keep a released address out of circulation for a **cooldown** period before
reusing it (30 seconds by default; check `IP_COOLDOWN_PERIOD` for your version). That comfortably
covers kube-proxy and Envoy convergence, but not a client that caches DNS answers for longer.

**Confirm it.** Match the failing destination address to the pod that owns it *now*:

```bash
kubectl --context use1-prod-a get pods -A -o wide | grep ' 100.64.41.7 '
```

If it belongs to a different service than the caller intended, and the timing matches a deploy, this
is the cause.

**Recover.** Usually none is needed; the state converges in seconds. If a client has cached the address
for minutes, restart that client.

**Prevent.** Keep the cooldown enabled. Make clients respect DNS TTLs. Use mTLS between services, so
that a misdirected request fails loudly instead of being answered by the wrong application.

### P-06 · The scheduler places pods the node's network cannot serve

**What you see.** In `use1-pci`, after a node-pool change, some nodes have about 56 running pods and a
growing number in `ContainerCreating` with address-allocation errors, while the scheduler keeps
placing more pods there.

**Mechanism.** The scheduler only knows the kubelet's `maxPods`. When `use1-pci`'s Karpenter
`NodePool` was rewritten, its author copied the general clusters' `maxPods: 110`. But `use1-pci` runs
Cilium ENI mode without prefix delegation on `m6i.2xlarge` nodes, which can hold only 56 pod addresses.
The payments pods are small, so CPU and memory allowed more than 56 per node, and the scheduler
placed up to 110:

```
Pods the scheduler may place:      110
Pod addresses the node can have:   4 × (15 − 1)                        = 56
Pods that cannot start, per full node: 110 − 56                        = 54
```

**Confirm it.** Compare the node's allocatable pods with what its network can hold:

```bash
kubectl --context use1-pci get node ip-10-40-12-77.ec2.internal -o jsonpath='{.status.allocatable.pods}'
kubectl --context use1-pci get pods -A -o wide --field-selector spec.nodeName=ip-10-40-12-77.ec2.internal | wc -l
```

**Recover.** Fix `maxPods` in the `NodePool` (58 for this instance type) and replace the affected nodes.

**Prevent.** Derive `maxPods` from the instance type and CNI mode instead of copying it between
clusters; Karpenter and the EKS-optimised images can calculate it if you do not override it. When a
setting is copied from one cluster to another with a different dataplane, review it as a new decision
(`O-01`).

### P-07 · Security groups block pod traffic between nodes

**What you see.** In `use1-prod-b`, pods on nodes in `use1-az4` can reach each other but not pods in
the other two zones, and pods elsewhere cannot reach them. Node-to-node `ping` works. It began when a
new `ENIConfig` was applied for that zone.

**Mechanism.** With custom networking, the security groups on pod ENIs come from the `ENIConfig`, not
from the node. The new `ENIConfig` for `use1-az4` referenced a security group created for a test
cluster, which allowed traffic only from itself. Pods in that zone could talk to each other (same
group) and to nothing else. Node-level checks all passed, because the nodes' own interfaces used the
correct group.

The same pattern appears with **security groups for pods** (individual pods given their own groups
through `SecurityGroupPolicy` objects), where the node's group must also allow the kubelet's probes
to reach the pod.

**Confirm it.** Compare the security groups on a working pod's ENI and a failing one, and check VPC
Flow Logs for `REJECT` records between the pod addresses:

```bash
kubectl --context use1-prod-b get eniconfig use1-az4 -o jsonpath='{.spec.securityGroups}'
aws ec2 describe-network-interfaces --filters Name=addresses.private-ip-address,Values=100.64.70.21 \
  --query 'NetworkInterfaces[].Groups'
```

AWS's Reachability Analyzer (doc 14) will also name the security-group rule that blocks a given path.

**Recover.** Point the `ENIConfig` at the correct group. Existing pod ENIs keep their old group, so
replace the nodes in that zone afterwards.

**Prevent.** Manage `ENIConfig` objects alongside the cluster's infrastructure code, with the security
group referenced by name from the same stack, and test cross-zone pod-to-pod connectivity after any
change to them.

### P-08 · The pod range overlaps a network you need to reach

**What you see.** Copperline's warehouse-management vendor connects over a site-to-site VPN, and its
network uses `100.64.120.0/22`. Pods in `use1-prod-a` cannot reach it, while a test virtual machine
in the same VPC but outside the pod range can — or, depending on how it is routed, can reach it only
from the node, not from pods.

**Mechanism.** `100.64.0.0/10` is shared address space reserved for carrier-grade NAT, and it is
popular: VPN products, mobile carriers and other companies' private networks use it too. Copperline's
pod range `100.64.0.0/16` contains the vendor's `100.64.120.0/22`. To the VPC, any destination inside
its own pod range is local; you cannot point part of your own VPC's range at a VPN. So packets meant
for the vendor are delivered — or dropped — inside Copperline's VPC.

**Confirm it.** Check the overlap arithmetically, then check the route the VPC picks:

```bash
ip route get 100.64.121.10        # from a node: is it local or via the VPN?
aws ec2 describe-route-tables --filters Name=vpc-id,Values=vpc-0b72c1e4d9f3a6185 \
  --query 'RouteTables[].Routes[?DestinationCidrBlock==`100.64.0.0/16`]'
```

**Recover.** Translate the vendor's addresses into a range that does not overlap, on a device that can
do NAT (the VPN appliance, or a NAT instance in a separate subnet), and have pods call the translated
addresses.

**Prevent.** Keep a company-wide register of every address range in use — clusters, VPNs, partners —
and check new connections against it. Choosing a range for pods that overlaps across *your own*
clusters can be a deliberate choice (doc 09, `T-01`); overlapping with *other people's* networks is
never deliberate, and it is permanent unless you renumber.

---

## What to take away

1. **The CNI plugin is called once per pod start.** If it fails, the pod stays in `ContainerCreating`
   and the reason is in the pod's events and the CNI agent's logs, not the application's.
2. **Running pods do not need the CNI agent.** A dead agent breaks new pods on its node; existing pods
   keep working, because their data plane was programmed when they started.
3. **Cloud-native CNIs make every pod consume a real subnet address**, budgeted per zone and, with
   prefix delegation, in aligned blocks of 16. Copperline's zones hold 102 nodes each; failover with a
   45% skew needs 135.
4. **Free addresses are not free prefixes.** Scattered individual assignments can leave thousands of
   addresses and zero usable blocks.
5. **The scheduler knows nothing about addresses** except `maxPods`. Derive it from the instance type and
   CNI mode; never copy it between clusters with different dataplanes.
6. **MTU failures let small things through and stop large things.** Test paths with `ping -M do` at the
   path's real size, and never block ICMP "fragmentation needed".
7. **Overlapping address ranges are permanent.** Register every range, including partners' and VPNs'.

Next: [04-services-kube-proxy-and-ebpf-dataplanes.md](04-services-kube-proxy-and-ebpf-dataplanes.md),
which explains how a stable Service name and virtual address are turned into a changing set of pod
addresses, on every node, and what happens in the seconds after a pod dies.
