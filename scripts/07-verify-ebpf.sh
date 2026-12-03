#!/usr/bin/env bash
# Verifie que Beyla expose bien les histogrammes OpenTelemetry attendus.
set -euo pipefail

kubectl -n beyla port-forward daemonset/beyla 19090:9090 >/dev/null 2>&1 &
PF_PID=$!
trap 'kill ${PF_PID} 2>/dev/null || true' EXIT
sleep 2

echo "== Cibles Prometheus =="
curl -s 'http://localhost:19090/metrics' \
  | grep -E '^http_(server|client)_request_duration_seconds_(bucket|count)' \
  | head -20

echo
echo "== Services detectes =="
curl -s 'http://localhost:19090/metrics' \
  | grep -oE 'service_name="[^"]+"' \
  | sort -u
