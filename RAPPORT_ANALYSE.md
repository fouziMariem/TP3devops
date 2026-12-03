# Rapport d'analyse — Chaîne de microservices observée par eBPF

**TP DevOps — Grafana Beyla / OBI — cluster `kind` local, mesures du 3 décembre 2026**

---

## 1. Architecture et instrumentation eBPF

`k6` appelle `POST /order` sur **order-api (A)**, qui appelle `GET /price` sur
**pricing-engine (B)**. Les deux services sont des applications **FastAPI /
Python 3.12** qui n'importent **aucun SDK d'observabilité** : ni
`prometheus-client`, ni OpenTelemetry. Toute la télémétrie est extraite du noyau
par Beyla.

<img src="docs/architecture.svg" alt="Schéma d'architecture et points d'interception eBPF" width="860">

Beyla tourne en DaemonSet avec `hostPID` et les capacités `BPF`, `SYS_PTRACE`,
`SYS_ADMIN`, `NET_ADMIN` (`SYS_ADMIN` est nécessaire sur `kind` pour rejoindre
les *network namespaces*). Il attache des **uprobes** sur Python et OpenSSL,
qui décodent le HTTP applicatif (route, méthode, code), et des **kprobes** sur
les sockets/TCP pour le réseau. Il en sort les histogrammes
`http_server_request_duration_seconds_*` (A et B) et
`http_client_request_duration_seconds_*` (appel A→B), exposés sur `:9090/metrics`
et scrapés via un `ServiceMonitor`. Le label Beyla
`k8s_namespace_name="perf-lab"` est recopié en `namespace="perf-lab"` par
`metricRelabeling`. Les sondes *readiness/liveness* sont en TCP : elles ne
polluent pas les statistiques HTTP.

## 2. Protocole expérimental

| Élément | Configuration |
|---|---|
| Hôte / noyau | Windows 11, Docker Desktop 29.6.1 (WSL2), noyau `6.18.58.1`, BTF |
| Cluster | `kind` 0.24.0, nœud `v1.31.0`, 12 vCPU / 15,5 Gio |
| Stack | kube-prometheus-stack 94.4.1 — Prometheus 3.16.0, Grafana 13.3.2 |
| Sonde | Beyla 3.46.0 en DaemonSet (`beyla`), apps dans `perf-lab` |
| Charge | k6 2.4.0 : 50 RPS constant / 3 min ; rampe 10 → 150 RPS |
| Limites | A et B : 500 m CPU / 256 Mi ; **B : 100 m** en saturation |

Quatre régimes : **nominal** (15 ms, 0 % erreur), **erreurs** (10 % de 500 sur
B), **tail** (95 % à 15 ms, 5 % à 600 ms) et **saturation** (100 m CPU, 2 ms de
calcul, rampe 10 → 150 RPS). Chaque régime attend 20 s après redéploiement
(redécouverte Beyla + scrape 15 s). Les valeurs eBPF sont des instantanés
Prometheus sur 1 min en fin de tir ; les valeurs k6 couvrent tout le tir, d'où
quelques ms d'écart sur les percentiles rapides.

## 3. Tableau comparatif

| Régime | Charge visée | RPS A / B | 5xx A / B | Moyenne A | p50 A | p95 A | p99 A | CPU B | Throttle | L(B) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Nominal | 50 RPS | 50,0 / 50,0 | 0 / 0 % | 24,1 ms | 20,7 ms | 45,8 ms | 49,2 ms | 58 m | 0 % | 0,83 |
| Erreurs 500 | 50 RPS | 50,0 / 50,0 | **10,8 / 10,6 %** | 24,2 ms | 21,1 ms | 46,1 ms | 49,2 ms | 80 m | 0 % | 0,84 |
| Tail 5 % | 50 RPS | 48,4 / 48,4 | 0 / 0 % | 53,2 ms | 22,8 ms | 49,9 ms | **697 ms** | 90 m | 0 % | 2,17 |
| Saturation | 10 → 150 RPS | **25,8 / 27,9** | 0 / 0 % | **18 648 ms** | 10 000\* | 10 000\* | 10 000\* | **89 m** | **86,5 %** | **254** |

\* Histogramme Beyla plafonné au bucket fini de 10 s. Le résumé k6, non
plafonné, donne **29,0 RPS servis**, moyenne 13 650 ms, **p50 16 923 ms**, p95
23 368 ms, p99 24 836 ms, 94 échecs (1,44 %) et **11 813 itérations
abandonnées** (600 VUs insuffisants à 17 s de latence).

À 50 RPS la chaîne est stable (p99 < 50 ms). Les 10 % d'erreurs de B se
retrouvent à 10,8 % sur A. La queue lente fait passer la moyenne de 24 à 53 ms
et le p99 de 49 à 697 ms, sans déplacer le p50. À 100 m, le débit plafonne vers
**30 RPS** au lieu de 150, le p50 réel atteint **16,9 s** et le conteneur est
*throttlé* 83 à 93 % du temps.

## 4. Décomposition de la latence A / B

$$T_{interne}(A) = T_{serveur}(A) - T_{client}(A \rightarrow B)$$

| Régime | T_serveur(A) | T_client(A→B) | T_interne(A) | Interprétation |
|---|---:|---:|---:|---|
| Nominal | 24,1 ms | 17,8 ms | **6,3 ms** | 2 × 1 ms de calcul local + validation/sérialisation |
| Erreurs | 24,2 ms | 17,9 ms | **6,3 ms** | les 500 de B n'ajoutent pas de latence |
| Tail | 53,2 ms | 46,1 ms | **7,1 ms** | les 600 ms sont portés par l'appel A→B |
| Saturation | 18 648 ms | 10 734 ms | **7 913 ms** | attente dans la boucle d'événements de A |

Au nominal, B répond en 16,6 ms côté serveur, A mesure 17,8 ms pour son appel
(≈ 1 ms de réseau/keep-alive) et il reste 6,3 ms de traitement propre. En tail,
le résidu reste à 7 ms : la dégradation est intégralement imputable au chemin
A→B, ce qui valide la décomposition. En saturation, le résidu de 7,9 s n'est
pas du calcul : la formule est appliquée à des **moyennes de populations
différentes** (timeouts à 10 s, 502, fenêtres décalées) et la boucle
d'événements de A est saturée par ~250 requêtes concurrentes. C'est une
approximation d'ingénierie, pas une mesure par requête ; elle localise
néanmoins la composante dominante : **le temps est dans B et dans la file, pas
dans le code métier de A**.

## 5. Réponses aux questions d'analyse

### Q1 — p50 ≈ 20 ms mais p99 > 600 ms

La distribution est **bimodale** : 95 % des requêtes suivent le chemin rapide
(15 ms + ~5 ms d'overhead ≈ 20 ms), 5 % suivent le chemin lent (600 ms + ~20 ms
≈ 620 ms). Le p50 tombe dans le mode rapide, le p99 dans le mode lent, et il
n'y a presque aucune observation entre les deux. Les mesures le confirment :
p50 = 22,8 ms, p95 = 49,9 ms (déjà contaminé par la frontière des 5 %),
p99 = 697 ms.

La moyenne vaut `0,95 × 20 + 0,05 × 620 ≈ 50 ms` (mesuré : 53,2 ms). Elle décrit
un utilisateur « moyen » qui n'existe pas : elle mélange 19 utilisateurs rapides
et 1 utilisateur qui attend 0,6 s. **Un utilisateur sur vingt** subit la queue
lente, soit 2,5 requêtes/s à 50 RPS (~450 sur 3 min). Pour une page qui enchaîne
4 appels, la probabilité de rencontrer au moins une lenteur est
`1 − 0,95⁴ ≈ 18,5 %`. La moyenne masque donc la dégradation ; c'est le p99
(et le p99,9) qu'il faut mettre dans le SLO.

### Q2 — Point d'inflexion, mise en file et loi de Little

Les séries temporelles montrent trois phases : (1) à 50 RPS, débit servi =
débit offert, p50 ≈ 24 ms, `L(B) ≈ 2,3`, pas de *throttling* ; (2) vers
180–195 s, le débit servi plafonne à **27–30 RPS** alors que la cible monte
encore, et le p50 passe de 49 ms à 358 ms puis 1 083 ms ; (3) saturation
installée : débit bloqué à ~30 RPS, p50 plafonné à 10 s (16,9 s avec k6),
*throttling* 83–93 %, `L(B)` qui croît de 13 à **274**.

Le point d'inflexion est donc à **≈ 30 RPS utiles**, la capacité `μ` du
conteneur limité à 100 m (0,1 cœur). Au-delà, `λ > μ` : la file ne se vide plus
et la latence diverge.

La loi de Little `L = λ × W` s'observe directement. Au nominal :
`L = 50 × 0,0166 ≈ 0,83`. En saturation, à t = 270 s :
`λ ≈ 30,4 req/s`, `L ≈ 255,6`, donc `W = L/λ ≈ 8,4 s` ; à t = 315 s,
`L ≈ 274` pour `λ ≈ 33,7`, soit `W ≈ 8,1 s`. Entre t = 195 s (`L = 13,2`) et
t = 315 s (`L = 274`), le débit est resté quasi constant (~27–34 RPS) alors que
la concurrence était multipliée par 20 : **toute la dégradation est partie dans
W, pas dans λ**. C'est la signature d'une file saturée à capacité fixe. La
réponse est l'*admission control* / *load shedding* ou l'augmentation de μ
(CPU, réplicas), pas l'optimisation du code de B.

### Propagation des erreurs

Avec 10 % de 500 sur B, eBPF mesure **10,6 % de 5xx sur B** et **10,8 % sur A**,
mais avec des codes différents : B renvoie `500` (erreur racine), A renvoie
`502` (échec de l'appel amont), et la métrique client de A porte le 500 de B.
Le croisement `service_name` × `http_response_status_code` × sens
serveur/client identifie B en quelques secondes : seul service produisant des
500 sans dépendance aval, avec les 502 de A qui pointent vers lui. Aucun SDK ni
identifiant de trace n'a été nécessaire.

## 6. Limites et enseignements

- **Monde local** : un nœud `kind`, CPU partagé avec Docker Desktop, k6 via
  `kubectl port-forward` ; les valeurs absolues ne sont pas transposables.
- **Histogramme borné à 10 s** : les percentiles eBPF saturent à 10 000 ms ;
  k6 fait référence au-delà. En production, augmenter les buckets ou utiliser
  des traces.
- **Moyennes vs percentiles** : la décomposition est exacte par requête,
  approximative sur des moyennes hétérogènes (timeouts, 502).
- **Générateur limité** : à 17 s de latence, 600 VUs ne peuvent offrir que
  ~35 RPS ; les 11 813 itérations abandonnées prouvent que la cible de 150 RPS
  n'était plus atteignable. La saturation réelle est donc au moins aussi sévère.
- **Valeur du sans-SDK** : les métriques RED, la décomposition A/B et
  l'attribution d'erreur ont été obtenues sans modifier le code ni redéployer
  une bibliothèque.

**Conclusion** — La chaîne tient 50 RPS avec un p99 < 50 ms. Une queue lente à
5 % fait exploser le p99 à ~700 ms sans déplacer le p50 : il faut piloter par
percentiles. La limite de 100 m crée un point d'inflexion net vers 30 RPS,
confirmé par le *throttling* (86 %) et la loi de Little (`L` de 13 à 274 à débit
constant). eBPF fournit ces diagnostics au niveau noyau, sans une ligne de code
d'observabilité dans les services.
