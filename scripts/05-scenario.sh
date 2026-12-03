#!/usr/bin/env bash
# Applique un regime au microservice pricing-engine.
# Usage : ./05-scenario.sh nominal|errors|tail|cpu
set -euo pipefail

MODE="${1:-nominal}"

wait_rollout() {
  kubectl -n perf-lab rollout status deployment/pricing-engine --timeout=180s >/dev/null
  # Laisse Beyla decouvrir le nouveau processus et Prometheus scraper.
  sleep 20
}

case "${MODE}" in
  nominal)
    kubectl -n perf-lab set env deployment/pricing-engine \
      BASE_LATENCY_MS=15 JITTER_MS=0 TAIL_PERCENT=0 TAIL_LATENCY_MS=600 \
      ERROR_RATE=0 CPU_BURN_MS=0 >/dev/null
    kubectl -n perf-lab set resources deployment/pricing-engine \
      -c=pricing-engine --limits=cpu=500m,memory=256Mi >/dev/null
    ;;
  errors)
    kubectl -n perf-lab set env deployment/pricing-engine \
      BASE_LATENCY_MS=15 JITTER_MS=0 TAIL_PERCENT=0 TAIL_LATENCY_MS=600 \
      ERROR_RATE=0.10 CPU_BURN_MS=0 >/dev/null
    kubectl -n perf-lab set resources deployment/pricing-engine \
      -c=pricing-engine --limits=cpu=500m,memory=256Mi >/dev/null
    ;;
  tail)
    kubectl -n perf-lab set env deployment/pricing-engine \
      BASE_LATENCY_MS=15 JITTER_MS=0 TAIL_PERCENT=5 TAIL_LATENCY_MS=600 \
      ERROR_RATE=0 CPU_BURN_MS=0 >/dev/null
    kubectl -n perf-lab set resources deployment/pricing-engine \
      -c=pricing-engine --limits=cpu=500m,memory=256Mi >/dev/null
    ;;
  cpu)
    kubectl -n perf-lab set env deployment/pricing-engine \
      BASE_LATENCY_MS=5 JITTER_MS=0 TAIL_PERCENT=0 TAIL_LATENCY_MS=600 \
      ERROR_RATE=0 CPU_BURN_MS=2 >/dev/null
    kubectl -n perf-lab set resources deployment/pricing-engine \
      -c=pricing-engine --limits=cpu=100m,memory=256Mi >/dev/null
    ;;
  *)
    echo "Mode inconnu: ${MODE} (attendu: nominal|errors|tail|cpu)" >&2
    exit 1
    ;;
esac

wait_rollout
echo "Regime '${MODE}' applique."
kubectl -n perf-lab get deployment/pricing-engine \
  -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}{"\n"}'
