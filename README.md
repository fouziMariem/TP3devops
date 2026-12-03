# TP3 — Analyse des performances d'une chaîne de microservices avec eBPF

Ce dépôt contient l'intégralité du TP : les deux microservices (sans aucun SDK
d'observabilité), l'infrastructure Kubernetes, la sonde eBPF Grafana Beyla/OBI,
la stack Prometheus + Grafana, les scénarios de charge k6 et le rapport
d'analyse.

> **Contrainte respectée :** `order-api` et `pricing-engine` n'importent ni
> `prometheus-client`, ni SDK OpenTelemetry. Toutes les métriques RED sont
> extraites dans le noyau par les sondes eBPF (kprobes/uprobes) de Beyla.

---

## 1. Architecture

```
                    eBPF (kprobes / uprobes)
        ┌──────────────────────────────────────────────┐
        │                                              │
 Client │        POST /order          GET /price       │
  k6 ───┼──▶ [ order-api : A ] ───▶ [ pricing-engine : B ]
        │         :8000                   :8000        │
        │                                              │
        └──────────────────────────────────────────────┘
                 │                            │
                 └────────────┬───────────────┘
                              ▼
                 Beyla DaemonSet (namespace beyla)
                 /metrics :9090 (format Prometheus)
                              │
                              ▼
                 Prometheus ──▶ Grafana (dashboards RED)
```

- **order-api** (Python/FastAPI) : valide la commande, appelle B en HTTP,
  consolide la réponse. Un travail CPU local (`INTERNAL_WORK_MS`) représente
  le temps de traitement interne de A.
- **pricing-engine** (Python/FastAPI) : calcule le prix. Quatre leviers
  d'injection par variables d'environnement : latence de base, queue lente
  (tail latency), taux d'erreur HTTP 500, travail CPU.
- **Beyla** : DaemonSet privilégié/capabilités BPF, `hostPID`, découverte
  Kubernetes limitée au namespace `perf-lab`, export Prometheus sur `:9090`.
- **Prometheus/Grafana** : chart `kube-prometheus-stack`, ServiceMonitor Beyla,
  dashboard provisionné automatiquement (`grafana_dashboard=1`).

## 2. Prérequis

| Outil | Version testée |
|---|---|
| Linux (Ubuntu 22.04/24.04) ou WSL2 | noyau ≥ 5.15 avec BTF (`/sys/kernel/btf/vmlinux`) |
| Docker | 29.x |
| kind | 0.24.0 |
| kubectl | 1.31+ |
| helm | 3.16+ |
| k6 | 0.5x+ |
| Python (collecteur) | 3.10+ |

Sur Windows, Docker Desktop (backend WSL2) fonctionne : kind crée le cluster
dans la VM Linux de Docker Desktop. C'est la configuration utilisée pour les
mesures du rapport.

## 3. Arborescence

```
.
├── services/
│   ├── order-api/            # Service A (FastAPI, sans SDK)
│   └── pricing-engine/       # Service B (FastAPI, scénarios par env)
├── kind/cluster.yaml         # Cluster kind mono-nœud
├── helm/                     # Values kube-prometheus-stack
├── k8s/                      # Namespace, apps, Beyla, ServiceMonitor, kustomize
├── k6/                       # steady-50rps.js, ramp-150rps.js
├── grafana/dashboard-red.json
├── docs/architecture.svg     # schéma repris dans le rapport
├── scripts/                  # Déploiement, scénarios, collecte Prometheus
├── results/                  # Instantanés Prometheus + résumés k6 (mesures réelles)
└── RAPPORT_ANALYSE.md        # Livrable 2 (rapport 4 pages)
```

## 4. Démarrage rapide (Linux / macOS / WSL2)

```bash
make cluster     # crée le cluster kind "perf-lab"
make images      # build + kind load des deux images
make deploy      # Prometheus/Grafana + apps + Beyla + dashboard
make forward     # API :8080, Grafana :3000, Prometheus :9090
```

Puis, dans un second terminal :

```bash
curl -s -X POST http://localhost:8080/order \
  -H 'Content-Type: application/json' \
  -d '{"sku":"SKU-42","quantity":2}' | jq
```

### Démarrage rapide sous Windows (PowerShell)

```powershell
# kind et helm sont fournis dans ./tools (téléchargés pour le TP)
.\tools\kind.exe create cluster --config kind\cluster.yaml --wait 180s
docker build -t order-api:1.0.0 services/order-api
docker build -t pricing-engine:1.0.0 services/pricing-engine
.\tools\kind.exe load docker-image order-api:1.0.0 --name perf-lab
.\tools\kind.exe load docker-image pricing-engine:1.0.0 --name perf-lab
.\tools\helm.exe repo add prometheus-community https://prometheus-community.github.io/helm-charts
.\tools\helm.exe repo update
.\tools\helm.exe upgrade --install monitoring prometheus-community/kube-prometheus-stack `
  --namespace monitoring --create-namespace `
  --values helm\kube-prometheus-stack-values.yaml --wait --timeout 15m
kubectl apply -k k8s
kubectl -n perf-lab create configmap perf-lab-dashboard `
  --from-file=dashboard-red.json=grafana\dashboard-red.json --dry-run=client -o yaml | kubectl apply -f -
kubectl -n perf-lab label configmap perf-lab-dashboard grafana_dashboard=1 --overwrite
kubectl -n perf-lab rollout status deploy/order-api
kubectl -n perf-lab rollout status deploy/pricing-engine
kubectl -n beyla rollout status ds/beyla
```

Accès local sous Windows (trois processus `kubectl` séparés) :

```powershell
Start-Process kubectl -ArgumentList '-n','perf-lab','port-forward','svc/order-api','8080:8000'
Start-Process kubectl -ArgumentList '-n','monitoring','port-forward','svc/monitoring-grafana','3000:80'
Start-Process kubectl -ArgumentList '-n','monitoring','port-forward','svc/monitoring-kube-prometheus-prometheus','9090:9090'
```

- API : `http://localhost:8080/order`
- Grafana : `http://localhost:3000` — `admin` / `admin` (dashboard UID `perf-lab-red-ebpf`)
- Prometheus : `http://localhost:9090`
- Métriques brutes Beyla : `kubectl -n beyla port-forward ds/beyla 19090:9090` puis `http://localhost:19090/metrics`


## 5. Scénarios d'expérimentation

Chaque scénario reconfigure `pricing-engine` puis attend le redéploiement et la
redécouverte par Beyla :

```bash
./scripts/05-scenario.sh nominal   # 15 ms, 0 % erreur, 0 % queue lente, CPU 500m
./scripts/05-scenario.sh errors    # 10 % de HTTP 500
./scripts/05-scenario.sh tail      # 95 % à 15 ms + 5 % à 600 ms
./scripts/05-scenario.sh cpu       # limite CPU 100m + 2 ms de calcul/requête
```

Charge :

```bash
k6 run -e BASE_URL=http://localhost:8080 k6/steady-50rps.js   # 50 RPS, 3 min
k6 run -e BASE_URL=http://localhost:8080 k6/ramp-150rps.js    # 10 → 150 RPS
```

Collecte des indicateurs depuis Prometheus (pour le tableau comparatif) :

```bash
python3 scripts/collect_metrics.py --scenario nominal --out results/nominal
```

## 6. Vérification de l'instrumentation eBPF

```bash
# Métriques brutes exposées par Beyla
kubectl -n beyla port-forward ds/beyla 9090:9090
curl -s http://localhost:9090/metrics | grep -E \
  'http_(server|client)_request_duration_seconds_(bucket|count)'

# La cible est-elle scrapée par Prometheus ?
# Grafana > Explore :
#   up{job="beyla-metrics"}
#   http_server_request_duration_seconds_count{namespace="perf-lab"}
```

## 7. Requêtes PromQL du dashboard

- **Rate** : `sum by (service_name) (rate(http_server_request_duration_seconds_count{namespace="perf-lab"}[$__rate_interval]))`
- **Errors** : `100 * sum by (service_name) (rate(http_server_request_duration_seconds_count{namespace="perf-lab",http_response_status_code=~"5.."}[$__rate_interval])) / sum by (service_name) (rate(http_server_request_duration_seconds_count{namespace="perf-lab"}[$__rate_interval]))`
- **Duration p99** : `histogram_quantile(0.99, sum by (le) (rate(http_server_request_duration_seconds_bucket{namespace="perf-lab",service_name="order-api"}[$__rate_interval])))`
- **Décomposition** : `T_interne(A) = T_serveur(A) − T_client(A→B)` (voir dashboard).
- **Saturation** : `container_cpu_cfs_throttled_periods_total / container_cpu_cfs_periods_total`,
  et loi de Little `L = λ × W` sur `pricing-engine`.

## 8. Nettoyage

```bash
kind delete cluster --name perf-lab
```

## 9. Résultats mesurés

Les mesures réelles (instantanés Prometheus et résumés k6) sont conservées dans
`results/`. Elles ont été produites sur le cluster `kind` de ce dépôt.

| Régime | RPS servi A / B | 5xx A / B | Moyenne A | p50 A | p95 A | p99 A | CPU B | Throttling |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Nominal 50 RPS | 50,0 / 50,0 | 0 / 0 % | 24,1 ms | 20,7 ms | 45,8 ms | 49,2 ms | 58 m | 0 % |
| 10 % d'erreurs 500 | 50,0 / 50,0 | 10,8 / 10,6 % | 24,2 ms | 21,1 ms | 46,1 ms | 49,2 ms | 80 m | 0 % |
| Tail 5 % à 600 ms | 48,4 / 48,4 | 0 / 0 % | 53,2 ms | 22,8 ms | 49,9 ms | 697,2 ms | 90 m | 0 % |
| Saturation 100 m | 25,8 / 27,9 | 0 / 0 % | 18 648 ms | 10 000 ms\* | 10 000 ms\* | 10 000 ms\* | 89 m | 86,5 % |

\* bucket eBPF plafonné à 10 s ; k6 donne p50 = 16,9 s, p95 = 23,4 s,
p99 = 24,8 s et 11 813 itérations abandonnées pour la rampe à 150 RPS.

Décomposition nominale : `T_serveur(A) = 24,1 ms`, `T_client(A→B) = 17,8 ms`,
donc `T_interne(A) = 6,3 ms`. Détails, interprétation et réponses aux questions
d'analyse (p50/p99, loi de Little) dans
[`RAPPORT_ANALYSE.md`](RAPPORT_ANALYSE.md).

Le dashboard est provisionné sous l'UID `perf-lab-red-ebpf` (dossier
*Dashboards > TP3*), avec la variable `datasource` pour rester portable.

## 10. Démonstration express (Windows / PowerShell, 6 à 8 min)

Le helper `scripts/demo.ps1` enchaîne les commandes et rejoue les régimes avec
des tirs k6 courts (40 s au lieu de 3 min, même profil de charge).

| Acte | Commande | Durée | À montrer |
|---|---|---:|---|
| 0. Contrôle | `.\scripts\demo.ps1 check` | 10 s | 3 pods `Running`, cible Beyla `up=1`, dashboard 14 panneaux |
| 1. Accès | `.\scripts\demo.ps1 forward` | 10 s | API 8080, Grafana 3000, Prometheus 9090 |
| 2. Nominal | `.\scripts\demo.ps1 scenario nominal` | 40 s | B repart à 15 ms, 0 % d'erreur |
| 3. Charge | `.\scripts\demo.ps1 run` | 45 s | 50 RPS, p50 ≈ 30 ms, 0 % d'échec |
| 4. Erreurs | `.\scripts\demo.ps1 scenario errors` puis `run` | 1 min 15 | `5xx` à ≈ 10 % sur A et B |
| 5. Saturation | `.\scripts\demo.ps1 scenario cpu` puis `ramp` | 2 min | débit plafonné, p99 qui explose, throttling ≈ 85-90 %, `L` qui croît |
| 6. Retour | `.\scripts\demo.ps1 reset` | 40 s | cluster remis en régime nominal |

Pendant le tir, ouvrir `http://localhost:3000` (`admin` / `admin`), dashboard
`perf-lab-red-ebpf`, fenêtre **Last 15 minutes** : le rafraîchissement est de 5 s.
Les panneaux Rate, Duration p99, Erreurs, Décomposition A/B et Little se
remplissent en direct. `demo.ps1 run` affiche aussi le résumé k6 dans le terminal.

Preuve eBPF sans SDK (à garder pour les questions) :

```powershell
kubectl -n beyla port-forward ds/beyla 19090:9090
# puis http://localhost:19090/metrics : chercher http_server_request_duration_seconds
```

Points à connaître pour être serein :

- **Port-forward** : `kubectl` le lie au pod choisi au démarrage. Après un
  redéploiement, le port reste ouvert mais les requêtes échouent. `run`/`ramp`
  détectent la panne et relancent le forward ; sinon `.\scripts\demo.ps1 forward`.
- **CPU de A** : le helper donne 1 cœur à `order-api` (au lieu de 500 m dans les
  manifestes) pour que 50 RPS reste stable sur une machine chargée. Les chiffres
  du rapport ont été obtenus sans throttling de A.
- **Rétention Prometheus = 2 h** : si le cluster tourne depuis longtemps, les
  courbes de la démo sont absentes. Rejouer `scenario nominal` puis `run` avant
  de projeter.
- **Histogramme eBPF plafonné à 10 s** : en saturation, lire le p99 dans le
  résumé k6, pas dans Prometheus.
- **Erreurs en saturation** : A coupe son appel vers B après 10 s
  (`HTTP_TIMEOUT_S`) et renvoie des 502 ; k6 affiche alors 50 à 60 % d'échecs.
  Ce n'est pas une panne : commenter le débit plafonné, le p99 et le throttling
  de B — les 502 illustrent la propagation de la saturation.
- **Générateur k6** : avec 10 à 17 s de latence, il plafonne vers 30-35 RPS ; c'est une
  limite de la machine de test, à mentionner si on demande pourquoi la rampe
  n'atteint pas 150 RPS.
- Ne pas lancer `scenario cpu` avant d'avoir montré le nominal : le régime reste
  appliqué jusqu'au `reset`.

