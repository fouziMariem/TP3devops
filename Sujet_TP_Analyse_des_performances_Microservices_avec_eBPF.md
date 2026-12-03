# Travaux Pratiques — Ingénierie DevOps & Observabilité Cloud-Native

# Analyse des indicateurs de performance sur une chaîne de microservices avec eBPF

| Public cible | Durée estimée | Stack |
|---|---|---|
| 5ᵉ année Génie Logiciel, spécialité Ingénierie DevOps | 3h30 à 4h00, travail en binôme | Open Source (budget : 0 €) : Kubernetes (`kind`), Grafana Beyla / OBI, Prometheus, Grafana, k6 |

---

## 1. Objectifs pédagogiques

À l'issue de cette séance de travaux pratiques, vous serez en mesure de :

- Mesurer et interpréter les indicateurs **RED** (Rate, Errors, Duration) sur une architecture distribuée.
- Collecter automatiquement ces métriques au niveau du noyau Linux grâce à **eBPF** (Grafana Beyla / OpenTelemetry eBPF Instrumentation), sans ajouter de SDK ni modifier le code source des services.
- Décomposer la latence de bout en bout entre deux microservices chaînés (**A → B**) afin de distinguer le temps de traitement interne du temps d'attente lié aux appels réseau.
- Analyser les percentiles de latence (p50, p95, p99) et diagnostiquer les phénomènes de **tail latency** (latence de traîne) et de **saturation CPU**.

---

## 2. Architecture cible et prérequis techniques

L'architecture étudiée repose sur deux microservices communiquant de manière synchrone en HTTP :

- **Microservice A** (`order-api` — Python FastAPI ou Node.js) : point d'entrée exposé au client (`POST /order`). Il valide la commande reçue, interroge le microservice B via HTTP interne, puis consolide et renvoie la réponse.
- **Microservice B** (`pricing-engine` — Go ou Python) : moteur de calcul tarifaire (`GET /price`). Il accepte des variables d'environnement permettant d'injecter une charge CPU, une latence aléatoire ou un taux d'erreur HTTP 500.

```
Client (k6) ──▶ [ Service A : order-api ] ──▶ [ Service B : pricing-engine ]
```

> **Contrainte stricte d'architecture :** Aucun des deux microservices ne doit importer de bibliothèque d'observabilité (ni `prometheus-client`, ni SDK OpenTelemetry). Toute la télémétrie doit être extraite de manière transparente par les sondes eBPF dans le noyau Linux.

**Environnement requis :** Machine Linux (Ubuntu 22.04 / 24.04 LTS ou WSL2) disposant d'un noyau ≥ 5.15 avec support BTF (BPF Type Format) activé, ainsi que les outils `docker`, `kubectl`, `helm`, `kind` et `k6`.

---

## 3. Déroulement du TP

### Partie 1 : Déploiement de la chaîne applicative et de la stack métrique (45 min)

1. Créer un cluster Kubernetes local avec `kind` et isoler vos ressources dans un namespace dédié nommé `perf-lab`.
2. Déployer la stack de collecte et de visualisation Prometheus + Grafana (via le chart Helm `kube-prometheus-stack` en configuration minimale).
3. Conteneuriser et déployer `order-api` (Service A) et `pricing-engine` (Service B) dans le namespace `perf-lab`, chacun exposé par un Service Kubernetes `ClusterIP`.
4. Valider le fonctionnement nominal de la chaîne complète avec une requête `curl` sur l'endpoint `POST /order`.

### Partie 2 : Auto-instrumentation eBPF sans modification de code (45 min)

1. Déployer Grafana Beyla / OBI sous forme de **DaemonSet** disposant des capacités Linux requises (`BPF`, `SYS_PTRACE`, `NET_ADMIN`) afin qu'il attache ses sondes eBPF (kprobes et uprobes sur les sockets et bibliothèques HTTP) aux processus du namespace `perf-lab`.
2. Configurer Beyla pour exposer ses métriques au format Prometheus sur le port `:9090/metrics` et déclarer la cible de collecte dans Prometheus (`ServiceMonitor` ou configuration `scrape_configs`).
3. **Vérification :** Interroger directement l'endpoint `/metrics` du pod Beyla et constater la génération automatique des histogrammes OpenTelemetry standard :
   - `http_server_request_duration_seconds_bucket` (requêtes reçues par A et par B)
   - `http_client_request_duration_seconds_bucket` (requêtes émises par A vers B)

### Partie 3 : Mesure et interprétation des indicateurs RED sous charge (1h15)

1. Écrire un scénario **k6** générant un trafic constant de **50 requêtes/seconde (RPS)** pendant **3 minutes** sur l'endpoint `POST /order` de `order-api`.
2. Construire un tableau de bord Grafana à l'aide de requêtes PromQL pour analyser les trois piliers RED :

   - **Rate (Débit par service)** : Comparer le débit entrant sur `order-api` et le débit reçu par `pricing-engine` :

     ```promql
     sum(rate(http_server_request_duration_seconds_count{namespace="perf-lab"}[1m])) by (service_name)
     ```

   - **Duration (Latence médiane p50 et percentile p99)** : Calculer les percentiles de temps de réponse sur `order-api` :

     ```promql
     histogram_quantile(0.99,
       sum(rate(http_server_request_duration_seconds_bucket{service_name="order-api"}[1m])) by (le))
     ```

   - **Décomposition de la latence (Service A vs Service B)** : Isoler le temps d'exécution interne de `order-api` en soustrayant la latence de son appel client vers `pricing-engine` de sa latence serveur totale :

     $$T_{interne}(A) = T_{serveur}(A) - T_{client}(A \rightarrow B)$$

   - **Errors (Propagation des erreurs)** : Configurer `pricing-engine` pour renvoyer **10 % d'erreurs HTTP 500**. Observer dans Grafana la propagation de ces erreurs vers `order-api` et expliquer comment les métriques client/serveur eBPF permettent d'isoler immédiatement le service fautif.

### Partie 4 : Diagnostic de Tail Latency et saturation CPU (45 min)

1. **Scénario 1 — Latence de traîne (Tail Latency)** : Configurer `pricing-engine` pour traiter **95 %** des requêtes en **15 ms**, et **5 %** des requêtes en **600 ms** (simulation d'une pause Garbage Collector ou d'un verrou d'entrée/sortie). Relancer le tir k6 à 50 RPS et relever simultanément la moyenne, le p50, le p95 et le p99.

   > **Question d'analyse 1 :** Expliquer pourquoi le p50 reste proche de ~20 ms alors que le p99 dépasse 600 ms, et montrer pourquoi la moyenne arithmétique masque la dégradation réellement subie par 1 utilisateur sur 20.

2. **Scénario 2 — Saturation CPU et point d'inflexion** : Limiter les ressources CPU du conteneur `pricing-engine` à `100m` dans Kubernetes (`resources.limits.cpu: "100m"`) et augmenter progressivement la charge k6 jusqu'à **150 RPS**.

   > **Question d'analyse 2 :** Identifier sur vos courbes Grafana le point d'inflexion où le débit (Rate) plafonne tandis que la latence (Duration) augmente de façon exponentielle. Relier ce comportement au phénomène de mise en file d'attente et à la **loi de Little**.

---

## 4. Livrables attendus

| Livrable | Contenu attendu |
|---|---|
| **1. Dépôt Git du projet** (Code & Infrastructure) | Code source minimal des deux microservices (sans SDK de télémétrie), manifestes Kubernetes complets (incluant le déploiement de Grafana Beyla / OBI), script de charge k6 et export JSON du tableau de bord Grafana. |
| **2. Rapport d'analyse** (4 pages maximum) | <ul><li>Schéma d'architecture expliquant comment eBPF intercepte les requêtes HTTP au niveau noyau.</li><li>Tableau comparatif des métriques (RPS, moyenne, p50, p95, p99, % erreurs) sur les trois régimes testés (nominal, injection d'erreurs / tail latency, saturation CPU).</li><li>Démonstration chiffrée de la décomposition de latence entre `order-api` et `pricing-engine` et réponses détaillées aux questions d'analyse.</li></ul> |
