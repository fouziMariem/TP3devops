#!/usr/bin/env bash
# Importe le dashboard JSON dans Grafana via le sidecar de provisioning.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

kubectl -n perf-lab create configmap perf-lab-dashboard \
  --from-file=dashboard-red.json="${ROOT}/grafana/dashboard-red.json" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl -n perf-lab label configmap perf-lab-dashboard \
  grafana_dashboard=1 --overwrite

echo "Dashboard importe (label grafana_dashboard=1)."
