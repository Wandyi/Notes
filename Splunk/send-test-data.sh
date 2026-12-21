#!/usr/bin/env bash
# Sends N sample JSON events to Splunk HEC. Usage: ./send-test-data.sh [count]
set -euo pipefail
TOKEN="${SPLUNK_HEC_TOKEN:-local-test-token}"
N="${1:-50}"
levels=(INFO INFO INFO WARN ERROR)
svcs=(orderd paymentd inventoryd)
for i in $(seq 1 "$N"); do
  lvl=${levels[$((RANDOM % ${#levels[@]}))]}
  svc=${svcs[$((RANDOM % ${#svcs[@]}))]}
  curl -sk https://localhost:8088/services/collector/event \
    -H "Authorization: Splunk $TOKEN" \
    -d "{\"index\":\"main\",\"sourcetype\":\"_json\",\"source\":\"test-script\",\"event\":{\"level\":\"$lvl\",\"service\":\"$svc\",\"latency_ms\":$((RANDOM % 900)),\"msg\":\"test event $i\"}}" >/dev/null
done
echo "sent $N events"
