#!/usr/bin/env bash
# Construit les images des deux microservices et les charge dans kind.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

docker build -t order-api:1.0.0 "${ROOT}/services/order-api"
docker build -t pricing-engine:1.0.0 "${ROOT}/services/pricing-engine"

kind load docker-image order-api:1.0.0 --name perf-lab
kind load docker-image pricing-engine:1.0.0 --name perf-lab

echo "Images construites et chargees dans kind/perf-lab."
