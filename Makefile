SHELL := /usr/bin/env bash
K6 ?= k6
BASE_URL ?= http://localhost:8080
SCENARIO ?= nominal

.PHONY: cluster images deploy forward nominal errors tail cpu steady ramp collect

cluster:
	./scripts/01-create-cluster.sh

images:
	./scripts/02-build-load-images.sh

deploy:
	./scripts/03-deploy.sh

forward:
	./scripts/04-port-forward.sh

nominal:
	./scripts/05-scenario.sh nominal

errors:
	./scripts/05-scenario.sh errors

tail:
	./scripts/05-scenario.sh tail

cpu:
	./scripts/05-scenario.sh cpu

steady:
	$(K6) run --summary-export=results/k6-nominal.json -e BASE_URL=$(BASE_URL) k6/steady-50rps.js

ramp:
	$(K6) run --summary-export=results/k6-saturation.json -e BASE_URL=$(BASE_URL) k6/ramp-150rps.js

collect:
	python3 scripts/collect_metrics.py --scenario $(SCENARIO) --out results/$(SCENARIO)
