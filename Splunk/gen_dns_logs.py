#!/usr/bin/env python3
"""Generate dummy DNS query logs (key=value) covering the last 24h. Usage: gen_dns_logs.py [count] > file"""
import random, string, sys
from datetime import datetime, timedelta, timezone

N = int(sys.argv[1]) if len(sys.argv) > 1 else 5000
random.seed(7)
now = datetime.now(timezone.utc)
servers = ["dns-01", "dns-02", "dns-03"]
clients = [f"10.1.{random.randint(1,6)}.{random.randint(2,250)}" for _ in range(40)]
good = ["google.com", "github.com", "office365.com", "slack.com", "amazonaws.com", "infoblox.com",
        "cloudflare.com", "zoom.us", "salesforce.com", "microsoft.com", "internal.corp", "wiki.internal.corp"]
bad = ["malware-c2.ru", "free-crypto.xyz", "phish-login.top"]
qtypes = ["A"] * 6 + ["AAAA"] * 2 + ["MX", "TXT", "PTR", "CNAME"]

def rnd(n): return "".join(random.choices(string.ascii_lowercase + string.digits, k=n))

rows = []
def add(ts, client, qname, qtype, rcode, ms):
    rows.append((ts, f'{ts.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]}Z server={random.choice(servers)} '
                     f'client={client} qname={qname} qtype={qtype} rcode={rcode} '
                     f'response_time_ms={ms} proto={random.choice(["udp"]*9+["tcp"])}'))

for _ in range(N):  # normal traffic
    ts = now - timedelta(seconds=random.uniform(0, 86400))
    nx = random.random() < 0.04
    name = f"{rnd(8)}.{random.choice(good)}" if nx else random.choice(good)
    add(ts, random.choice(clients), name, random.choice(qtypes),
        "NXDOMAIN" if nx else ("SERVFAIL" if random.random() < 0.01 else "NOERROR"),
        int(random.lognormvariate(2.5, 0.8)))

# Anomaly 1: one host spraying random NXDOMAINs (DGA-like) in a 10 min burst
inf = "10.1.3.77"; t0 = now - timedelta(hours=3)
for i in range(400):
    add(t0 + timedelta(seconds=random.uniform(0, 600)), inf, f"{rnd(random.randint(12,20))}.com", "A", "NXDOMAIN", int(random.uniform(5, 40)))
# Anomaly 2: known-bad domains queried by a few hosts
for c in random.sample(clients, 3):
    for _ in range(25):
        add(now - timedelta(seconds=random.uniform(0, 7200)), c, random.choice(bad), "A", "NOERROR", int(random.uniform(10, 60)))
# Anomaly 3: DNS tunneling - long TXT queries to one domain
for _ in range(150):
    add(now - timedelta(seconds=random.uniform(0, 1800)), "10.1.5.9", f"{rnd(55)}.t.exfil-tunnel.net", "TXT", "NOERROR", int(random.uniform(80, 300)))
# Anomaly 4: slow responses from dns-03 window
for _ in range(120):
    add(now - timedelta(minutes=random.uniform(30, 60)), random.choice(clients), random.choice(good), "A", "NOERROR", int(random.uniform(800, 3000)))

for _, line in sorted(rows):
    print(line)
