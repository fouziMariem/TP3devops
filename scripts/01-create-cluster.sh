#!/usr/bin/env bash
# Cree un cluster Kubernetes local kind nomme "perf-lab".
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if ! command -v kind >/dev/null 2>&1; then
  echo "kind introuvable. Installez-le : https://kind.sigs.k8s.io/docs/user/quick-start/#installation" >&2
  exit 1
fi

kind delete cluster --name perf-lab >/dev/null 2>&1 || true
kind create cluster --config "${ROOT}/kind/cluster.yaml" --wait 180s
kubectl cluster-info --context kind-perf-lab

echo "Cluster kind/perf-lab pret."
