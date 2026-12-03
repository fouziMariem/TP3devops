"""pricing-engine — Microservice B (moteur de calcul tarifaire).

Aucun SDK d'observabilite. Toute la telemetrie est capturee par eBPF.

Variables d'environnement de scenarisation :
  BASE_LATENCY_MS   latence nominale par requete           (defaut 15 ms)
  JITTER_MS         gigue uniforme additionnelle           (defaut 0 ms)
  TAIL_PERCENT      pourcentage de requetes "queue lente"  (defaut 0 %)
  TAIL_LATENCY_MS   duree additionnelle de la queue lente  (defaut 600 ms)
  ERROR_RATE        probabilite de reponse HTTP 500        (defaut 0.0)
  CPU_BURN_MS       travail CPU synchrone par requete      (defaut 0 ms)
"""

from __future__ import annotations

import asyncio
import os
import random
import time

from fastapi import FastAPI, Query
from fastapi.responses import JSONResponse

BASE_LATENCY_MS = float(os.getenv("BASE_LATENCY_MS", "15"))
JITTER_MS = float(os.getenv("JITTER_MS", "0"))
TAIL_PERCENT = float(os.getenv("TAIL_PERCENT", "0"))
TAIL_LATENCY_MS = float(os.getenv("TAIL_LATENCY_MS", "600"))
ERROR_RATE = float(os.getenv("ERROR_RATE", "0"))
CPU_BURN_MS = float(os.getenv("CPU_BURN_MS", "0"))
BASE_PRICE = float(os.getenv("BASE_PRICE", "19.99"))

app = FastAPI(title="pricing-engine", version="1.0.0")


def _burn_cpu(milliseconds: float) -> None:
    """Consommation CPU synchrone : simule un calcul tarifaire couteux."""
    if milliseconds <= 0:
        return
    deadline = time.perf_counter() + milliseconds / 1000.0
    accumulator = 0.0
    while time.perf_counter() < deadline:
        accumulator += 1.0


@app.get("/healthz")
async def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/price")
async def price(
    sku: str = Query(default="SKU-001", max_length=64),
    quantity: int = Query(default=1, ge=1, le=100),
):
    # 1. Pause simulee (I/O, verrou, GC...). La queue lente represente 5 % du trafic.
    delay_ms = BASE_LATENCY_MS
    if JITTER_MS > 0:
        delay_ms += random.uniform(0, JITTER_MS)
    if TAIL_PERCENT > 0 and random.random() * 100.0 < TAIL_PERCENT:
        delay_ms += TAIL_LATENCY_MS

    # 2. Travail CPU synchrone : sous faible limite CPU, il provoque de la mise en file.
    _burn_cpu(CPU_BURN_MS)

    if delay_ms > 0:
        await asyncio.sleep(delay_ms / 1000.0)

    # 3. Injection d'erreurs serveur.
    if ERROR_RATE > 0 and random.random() < ERROR_RATE:
        return JSONResponse(
            status_code=500,
            content={"error": "pricing_calculation_failed", "sku": sku},
        )

    # Prix deterministe pour un SKU donne (pas de dependance externe).
    sku_factor = (sum(ord(char) for char in sku) % 500) / 100.0
    unit_price = round(BASE_PRICE + sku_factor + quantity * 0.5, 2)

    return {
        "sku": sku,
        "quantity": quantity,
        "unit_price": unit_price,
        "currency": "EUR",
        "engine": "pricing-engine",
    }
