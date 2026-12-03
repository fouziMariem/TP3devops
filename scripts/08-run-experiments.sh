#!/usr/bin/env bash
# Execute les quatre regimes et collecte les instantanes Prometheus.
# Prerequis : cluster deploye + port-forward actif (make forward).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_URL="${BASE_URL:-http://localhost:8080}"
PROM="${PROM:-http://localhost:9090}"
K6="${K6:-k6}"
mkdir -p "${ROOT}/results"

run_scenario() {
  local name="$1"
  local script="$2"

  echo "=============================================================="
  echo "Regime : ${name}"
  echo "=============================================================="
  "${ROOT}/scripts/05-scenario.sh" "${name}"

  "${K6}" run \
    --summary-export="${ROOT}/results/k6-${name}.json" \
    -e BASE_URL="${BASE_URL}" "${script}"

  python3 "${ROOT}/scripts/collect_metrics.py" \
    --prometheus "${PROM}" \
    --scenario "${name}" \
    --out "${ROOT}/results/${name}"
}

run_scenario nominal "${ROOT}/k6/steady-50rps.js"
run_scenario errors  "${ROOT}/k6/steady-50rps.js"
run_scenario tail    "${ROOT}/k6/steady-50rps.js"
run_scenario cpu     "${ROOT}/k6/ramp-150rps.js"

echo "Termine. Resultats dans ${ROOT}/results/."
