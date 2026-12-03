#!/usr/bin/env bash
# Expose localement l'API (8080), Grafana (3000) et Prometheus (9090).
set -euo pipefail

PIDS=()
cleanup() {
  kill "${PIDS[@]}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

kubectl -n perf-lab port-forward svc/order-api 8080:8000 &
PIDS+=($!)
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80 &
PIDS+=($!)
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090 &
PIDS+=($!)

echo "API       : http://localhost:8080/order"
echo "Grafana   : http://localhost:3000  (admin / admin)"
echo "Prometheus: http://localhost:9090"
echo "Ctrl+C pour arreter les port-forwards."
wait
