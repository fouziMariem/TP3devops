#!/usr/bin/env bash
# Deploie Prometheus/Grafana, les microservices, Beyla et le dashboard.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELM="${HELM:-helm}"

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

echo "==> Installation de kube-prometheus-stack (release 'monitoring')"
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring --create-namespace \
  --values "${ROOT}/helm/kube-prometheus-stack-values.yaml" \
  --wait --timeout 15m

echo "==> Deploiement des microservices et de Beyla"
kubectl apply -k "${ROOT}/k8s"

echo "==> Import du dashboard Grafana"
"${ROOT}/scripts/06-import-dashboard.sh"

kubectl -n perf-lab rollout status deployment/order-api --timeout=180s
kubectl -n perf-lab rollout status deployment/pricing-engine --timeout=180s
kubectl -n beyla rollout status daemonset/beyla --timeout=180s

echo "==> Etat du cluster"
kubectl -n perf-lab get pods -o wide
kubectl -n beyla get pods -o wide
kubectl -n monitoring get pods
