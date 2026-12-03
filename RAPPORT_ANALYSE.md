# Rapport d'analyse — Chaîne de microservices observée par eBPF

**TP DevOps — Analyse des performances avec Grafana Beyla / OBI**
*3 décembre 2026 — cluster `kind` local, mesures réelles*

---

## 1. Architecture et instrumentation eBPF

La chaîne étudiée est volontairement minimale : `k6` appelle `POST /order` sur
**order-api (A)**, qui appelle `GET /price` sur **pricing-engine (B)**. Les deux
services sont des applications **FastAPI/Python 3.12** qui n'importent **aucun
SDK d'observabilité** : ni `prometheus-client`, ni OpenTelemetry. Toute la
télémétrie est produite par les sondes noyau de Beyla.

![Schéma d'architecture et points d'interception eBPF](docs/architecture.svg)

Beyla s'exécute en DaemonSet avec `hostPID` et les capacités `BPF`,
`SYS_PTRACE`, `SYS_ADMIN`, `NET_ADMIN` (ajout de `SYS_ADMIN` nécessaire sur
`kind` pour rejoindre les *network namespaces*). Il attache :

- des **uprobes** sur l'interpréteur Python et OpenSSL, ce qui lui permet de
  décoder le HTTP applicatif (méthode, route, code de statut) sans plugin ;
- des **kprobes** sur les appels socket/TCP pour mesurer les échanges et
  qualifier les erreurs réseau.

Il en résulte trois familles de métriques, exposées en Prometheus sur
`:9090/metrics` puis scrapées via un `ServiceMonitor` :

| Métrique | Producteur | Usage |
|---|---|---|
| `http_server_request_duration_seconds_*` | A et B | Rate, Errors, Duration côté serveur |
| `http_client_request_duration_seconds_*` | A (appel A→B) | temps de l'appel sortant, base de la décomposition |
| `container_cpu_*`, `container_cpu_cfs_*` | kubelet/cAdvisor | saturation et *throttling* CPU |

Le label natif de Beyla `k8s_namespace_name="perf-lab"` est recopié en
`namespace="perf-lab"` par un `metricRelabeling`, afin que les requêtes PromQL
du sujet fonctionnent sans modification. Les sondes de *readiness/liveness* sont
en TCP : elles ne polluent donc pas les statistiques HTTP.

## 2. Protocole expérimental

| Élément | Configuration |
|---|---|
| Hôte | Windows 11, Docker Desktop 29.6.1 (backend WSL2) |
| Noyau | `6.18.58.1-microsoft-standard-WSL2`, BTF présent |
| Cluster | `kind` v0.24.0, nœud `v1.31.0`, 12 vCPU / 15,5 Gio |
| Stack | kube-prometheus-stack 94.4.1 — Prometheus 3.16.0, Grafana 13.3.2 |
| Sonde | Grafana Beyla 3.46.0, DaemonSet, namespace `beyla` |
| Charge | k6 2.4.0, `constant-arrival-rate` 50 RPS / 3 min et `ramping-arrival-rate` 10 → 150 RPS |
| Limites | A et B : 500 m CPU / 256 Mi ; B passe à **100 m** pour la saturation |

Quatre régimes ont été exécutés, chacun après redéploiement de B et un délai de
20 s (redécouverte du processus par Beyla et stabilisation des scrapes 15 s) :

1. **Nominal** : 15 ms de traitement, 0 % d'erreur, 0 % de queue lente.
2. **Erreurs** : 10 % de réponses HTTP 500 sur B, 50 RPS.
3. **Tail latency** : 95 % à 15 ms, 5 % à 600 ms, 50 RPS.
4. **Saturation** : limite CPU 100 m, 2 ms de calcul par requête, rampe 10 → 150 RPS.

Les valeurs eBPF du tableau ci-dessous sont des instantanés Prometheus (fenêtre
glissante de 1 min en fin de tir) ; les valeurs k6 portent sur la totalité du
tir. Les deux fenêtres ne coïncident pas exactement, d'où des écarts de quelques
millisecondes sur les percentiles rapides.

## 3. Tableau comparatif des régimes

| Régime | Charge visée | RPS servi A / B | 5xx A / B | Moyenne A | p50 A | p95 A | p99 A | CPU B | Throttling B | L(B) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Nominal | 50 RPS | 50,0 / 50,0 | 0 / 0 % | 24,1 ms | 20,7 ms | 45,8 ms | 49,2 ms | 58 m | 0 % | 0,83 |
| Erreurs 500 | 50 RPS | 50,0 / 50,0 | **10,8 / 10,6 %** | 24,2 ms | 21,1 ms | 46,1 ms | 49,2 ms | 80 m | 0 % | 0,84 |
| Tail latency | 50 RPS | 48,4 / 48,4 | 0 / 0 % | 53,2 ms | 22,8 ms | 49,9 ms | **697,2 ms** | 90 m | 0 % | 2,17 |
| Saturation CPU | 10 → 150 RPS | **25,8 / 27,9** | 0 / 0 % | **18 648 ms** | 10 000 ms\* | 10 000 ms\* | 10 000 ms\* | **89 m** (limite 100 m) | **86,5 %** | **254** |

\* L'histogramme eBPF de Beyla s'arrête au bucket fini de 10 s : au-delà,
`histogram_quantile` renvoie 10 000 ms. Le résumé k6, non plafonné, donne pour
ce régime : **29,0 RPS servis**, moyenne 13 650 ms, **p50 16 923 ms**, p95
23 368 ms, p99 24 836 ms, 94 échecs (1,44 %) et **11 813 itérations
abandonnées** (le générateur ne peut plus tenir la cadence avec 600 VUs et 17 s
de latence).

Lecture immédiate :

- à 50 RPS, la chaîne est stable et rapide (p99 < 50 ms hors queue lente) ;
- 10 % d'erreurs sur B se retrouvent à 10,8 % sur A : la propagation est
  mesurée sans instrumentation applicative ;
- 5 % de requêtes lentes font passer la **moyenne de 24 à 53 ms** et le **p99
  de 49 à 697 ms**, alors que le p50 ne bouge presque pas (20,7 → 22,8 ms) ;
- à 100 m de CPU, le débit plafonne autour de **30 RPS** au lieu de 150, le p50
  réel dépasse **16 s**, et le conteneur est *throttlé* **83 à 93 %** du temps.

## 4. Décomposition de la latence A / B

La formule du sujet, appliquée aux moyennes calculées par eBPF :

$$T_{interne}(A) = T_{serveur}(A) - T_{client}(A \rightarrow B)$$

| Régime | T_serveur(A) | T_client(A→B) | T_interne(A) | Interprétation |
|---|---:|---:|---:|---|
| Nominal | 24,1 ms | 17,8 ms | **6,3 ms** | 2 × 1 ms de calcul local + validation/sérialisation + scheduling |
| Erreurs | 24,2 ms | 17,9 ms | **6,3 ms** | identique : les 500 de B n'ajoutent pas de latence |
| Tail | 53,2 ms | 46,1 ms | **7,1 ms** | le surcoût de 600 ms est bien porté par l'appel A→B, pas par A |
| Saturation | 18 648 ms | 10 734 ms | **7 913 ms** | résidu d'attente dans la boucle d'événements de A, pas du calcul |

Le cas nominal est cohérent : B répond en ~16,6 ms côté serveur, A mesure
~17,8 ms pour son appel (dont ~1 ms de réseau/keep-alive), et il reste ~6,3 ms
de traitement propre à A. En tail latency, le résidu reste à 7 ms : la
dégradation est intégralement imputable au chemin A→B, ce qui valide la
décomposition.

En saturation, le résidu de 7,9 s ne signifie pas que A calcule pendant 8 s :
la formule est appliquée à des **moyennes de populations différentes** (les
appels qui expirent à 10 s, les 502, les fenêtres décalées), et la boucle
d'événements de `order-api` est saturée par ~250 requêtes concurrentes. C'est
une approximation d'ingénierie utile pour localiser la composante dominante,
pas une mesure par requête. La leçon reste nette : **le temps est dans B et
dans la file d'attente, pas dans le code métier de A**.

## 5. Réponses aux questions d'analyse

### Q1 — Pourquoi p50 ≈ 20 ms alors que p99 > 600 ms ?

La distribution est **bimodale**. 95 % des requêtes suivent le chemin rapide
(15 ms de pause + ~5 ms d'overhead réseau/serveur ≈ 20 ms) et 5 % suivent le
chemin lent (600 ms supplémentaires + overhead ≈ 620 ms). Le p50 tombe donc
dans le mode rapide, tandis que le p99 tombe dans le mode lent : entre les
deux, il n'y a presque aucune observation. C'est exactement ce que montrent les
mesures : p50 = 22,8 ms, p95 = 49,9 ms (déjà contaminé par la frontière des
5 %), p99 = 697,2 ms.

La moyenne arithmétique vaut environ
`0,95 × 20 ms + 0,05 × 620 ms ≈ 50 ms` (mesuré : 53,2 ms). Elle décrit donc un
utilisateur « moyen » qui n'existe pas : elle mélange 19 utilisateurs rapides et
1 utilisateur qui attend 0,6 s. **Un utilisateur sur vingt** subit la queue
lente, soit 2,5 requêtes par seconde à 50 RPS, ou ~450 requêtes lentes sur les
3 minutes du tir. Pour une page web qui enchaîne 4 appels, la probabilité de
rencontrer au moins une lenteur est `1 − 0,95⁴ ≈ 18,5 %` : le phénomène est
donc bien plus fréquent que ne le suggère la moyenne. La moyenne masque la
dégradation ; le p99 (et le p99,9) est l'indicateur à suivre dans le SLO.

### Q2 — Point d'inflexion, mise en file et loi de Little

Les séries temporelles (pas de 15 s) montrent trois phases :

1. **50 RPS, régime stable** : débit servi = débit offert, p50 ≈ 24 ms,
   concurrence `L(B) ≈ 2,3`, *throttling* nul.
2. **Montée en charge** : vers 180–195 s, le débit servi plafonne autour de
   **27–30 RPS** alors que la cible continue de croître ; le p50 passe de 49 ms
   à 358 ms, puis à 1 083 ms.
3. **Saturation installée** : le débit reste bloqué à ~30 RPS, le p50 atteint
   le plafond de 10 s (16,9 s en mesure k6), le *throttling* CFS monte à
   **83–93 %**, et la concurrence `L(B)` croît de 13 à **274**.

Le point d'inflexion est donc situé autour de **30 RPS utiles** : c'est la
capacité `μ` du conteneur limité à 100 m (0,1 cœur). Au-delà, `λ > μ` :
le système est instable, la file ne se vide plus et la latence diverge.

La loi de Little, `L = λ × W`, s'observe directement. À 50 RPS nominal :
`L = 50 × 0,0166 ≈ 0,83` requête en cours dans B. En saturation, à l'instant
t = 270 s : `λ ≈ 30,4 req/s` et `L ≈ 255,6`, donc
`W = L / λ ≈ 8,4 s` ; à t = 315 s, `L ≈ 274` pour `λ ≈ 33,7`, soit
`W ≈ 8,1 s`. Entre t = 195 s (`L = 13,2`) et t = 315 s (`L = 274`), le débit
est resté quasi constant (~27–34 RPS) alors que la concurrence a été multipliée
par 20 : **toute la dégradation est partie dans W**, pas dans λ. C'est la
signature d'une file d'attente saturée : à capacité fixe, `W = L/λ` augmente
linéairement avec le nombre de requêtes admises, et non parce que le calcul
serait devenu plus lent. La réponse adaptée est l'*admission control* / le
*load shedding*, ou l'augmentation de μ (CPU, réplicas), pas l'optimisation du
code de B.

### Propagation des erreurs : isoler le service fautif

Avec 10 % de 500 sur B, eBPF mesure **10,6 % de 5xx côté serveur B** et
**10,8 % côté serveur A**, mais avec des codes différents : B renvoie `500`
(erreur interne), A renvoie `502` (échec de l'appel amont). La métrique
`http_client_request_duration_seconds` de A porte elle aussi le code 500 de B.
En croisant `service_name`, `http_response_status_code` et le sens
serveur/client, on identifie B en quelques secondes : c'est le seul service qui
produit des 500 « racine » sans dépendance aval, et les 502 de A pointent vers
lui. Aucun SDK, aucun identifiant de trace n'a été nécessaire.

## 6. Limites et enseignements

- **Monde local** : un seul nœud `kind`, CPU partagé avec Docker Desktop, et
  accès k6 via `kubectl port-forward` ; les valeurs absolues ne sont pas
  transposables telles quelles à un cluster de production.
- **Histogramme borné à 10 s** : les percentiles eBPF saturent à 10 000 ms.
  Pour les dépassements, le client k6 est la référence ; en production, il
  faudrait augmenter les buckets ou passer par des exemplaires/traces.
- **Moyennes vs percentiles** : la décomposition `T_interne` est exacte par
  requête, approximative sur des moyennes de populations hétérogènes
  (timeouts, 502). Les conclusions structurelles restent valides.
- **Générateur limité** : à 17 s de latence, 600 VUs ne peuvent offrir que
  ~35 RPS ; les 11 813 itérations abandonnées prouvent que la cible de 150 RPS
  n'était déjà plus atteignable. La saturation réelle est donc au moins aussi
  sévère que mesurée.
- **Valeur du sans-SDK** : les mêmes métriques RED ont été obtenues sur deux
  services non instrumentés, avec une décomposition A/B et une attribution
  d'erreur immédiate. C'est le principal apport d'eBPF : une observabilité
  « par défaut », sans modifier le code ni redéployer une bibliothèque.

**Conclusion** — La chaîne tient 50 RPS avec un p99 inférieur à 50 ms. La queue
lente à 5 % fait exploser le p99 à ~700 ms sans déplacer le p50, ce qui impose
de piloter par percentiles et non par moyenne. La limite de 100 m de CPU crée
un point d'inflexion net vers 30 RPS, confirmé par le *throttling* (86 %) et la
loi de Little (`L` de 13 à 274 à débit constant). eBPF fournit ces diagnostics
au niveau noyau, sans une ligne de code d'observabilité dans les services.
