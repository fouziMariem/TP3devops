"""order-api — Microservice A (point d'entree client).

IMPORTANT : aucune bibliotheque d'observabilite n'est importee ici.
Les metriques RED (Rate, Errors, Duration) sont collectees de maniere
transparente par les sondes eBPF de Grafana Beyla/OBI, au niveau du noyau.
"""

from __future__ import annotations

import os
import time
import uuid
from contextlib import asynccontextmanager
from typing import Any

import httpx
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

PRICING_URL = os.getenv("PRICING_URL", "http://pricing-engine:8000/price")
INTERNAL_WORK_MS = float(os.getenv("INTERNAL_WORK_MS", "1"))
HTTP_TIMEOUT_S = float(os.getenv("HTTP_TIMEOUT_S", "10"))


class OrderRequest(BaseModel):
    sku: str = Field(default="SKU-001", max_length=64)
    quantity: int = Field(default=1, ge=1, le=100)
    customer_id: str = Field(default="customer-1", max_length=64)


def _burn_cpu(milliseconds: float) -> None:
    """Travail CPU local (validation/consolidation) sans appel systeme bloquant."""
    if milliseconds <= 0:
        return
    deadline = time.perf_counter() + milliseconds / 1000.0
    accumulator = 0.0
    while time.perf_counter() < deadline:
        accumulator += 1.0


@asynccontextmanager
async def lifespan(application: FastAPI):
    # Un client HTTP partage assure le keep-alive vers le service B.
    application.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(HTTP_TIMEOUT_S),
        limits=httpx.Limits(max_connections=500, max_keepalive_connections=200),
    )
    yield
    await application.state.client.aclose()


app = FastAPI(title="order-api", version="1.0.0", lifespan=lifespan)


@app.get("/healthz")
async def healthz() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/order")
async def create_order(order: OrderRequest):
    started = time.perf_counter()

    # 1. Validation / enrichissement local de la commande (temps interne A).
    _burn_cpu(INTERNAL_WORK_MS)

    # 2. Appel synchrone A -> B (visible cote client eBPF).
    params = {"sku": order.sku, "quantity": order.quantity}
    try:
        response = await app.state.client.get(PRICING_URL, params=params)
    except httpx.HTTPError as exc:
        return JSONResponse(
            status_code=502,
            content={"error": "pricing_unavailable", "detail": str(exc)},
        )

    # 3. Propagation des erreurs de B : A renvoie un 5xx observable.
    if response.status_code >= 500:
        return JSONResponse(
            status_code=502,
            content={
                "error": "pricing_failure",
                "upstream_status": response.status_code,
            },
        )
    if response.status_code != 200:
        return JSONResponse(
            status_code=502,
            content={"error": "unexpected_pricing_status", "upstream_status": response.status_code},
        )

    pricing: dict[str, Any] = response.json()
    unit_price = float(pricing["unit_price"])
    total = round(unit_price * order.quantity, 2)

    # 4. Consolidation de la reponse (deuxieme part de temps interne A).
    _burn_cpu(INTERNAL_WORK_MS)

    return {
        "order_id": str(uuid.uuid4()),
        "sku": order.sku,
        "quantity": order.quantity,
        "unit_price": unit_price,
        "total": total,
        "processed_in_ms": round((time.perf_counter() - started) * 1000, 2),
    }
