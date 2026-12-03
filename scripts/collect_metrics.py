#!/usr/bin/env python3
"""Collecte un instantane des metriques RED eBPF depuis l'API Prometheus.

Usage :
  python3 collect_metrics.py --prometheus http://localhost:9090 \
      --scenario nominal --out results/nominal

Ecrit metrics.json (brut) et metrics.csv (une ligne par serie).
"""

from __future__ import annotations

import argparse
import csv
import json
import time
import urllib.parse
import urllib.request
from pathlib import Path

WINDOW = "1m"
NS = 'namespace="perf-lab"'

QUERIES: dict[str, str] = {
    "rps_order_api": (
        f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="order-api"}}[{WINDOW}]))'
    ),
    "rps_pricing_engine": (
        f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}]))'
    ),
    "rps_client_a_to_b": (
        f'sum(rate(http_client_request_duration_seconds_count{{{NS},service_name="order-api"}}[{WINDOW}]))'
    ),
    "error_ratio_pct_order_api": (
        f'100 * sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="order-api",'
        f'http_response_status_code=~"5.."}}[{WINDOW}])) / clamp_min(sum(rate('
        f'http_server_request_duration_seconds_count{{{NS},service_name="order-api"}}[{WINDOW}])), 1e-9)'
    ),
    "error_ratio_pct_pricing_engine": (
        f'100 * sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine",'
        f'http_response_status_code=~"5.."}}[{WINDOW}])) / clamp_min(sum(rate('
        f'http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}])), 1e-9)'
    ),
    "avg_ms_order_api": (
        f'1000 * sum(rate(http_server_request_duration_seconds_sum{{{NS},service_name="order-api"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_server_request_duration_seconds_count{{{NS},'
        f'service_name="order-api"}}[{WINDOW}])), 1e-9)'
    ),
    "p50_ms_order_api": (
        f'1000 * histogram_quantile(0.50, sum by (le) (rate('
        f'http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))'
    ),
    "p95_ms_order_api": (
        f'1000 * histogram_quantile(0.95, sum by (le) (rate('
        f'http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))'
    ),
    "p99_ms_order_api": (
        f'1000 * histogram_quantile(0.99, sum by (le) (rate('
        f'http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))'
    ),
    "avg_ms_pricing_engine": (
        f'1000 * sum(rate(http_server_request_duration_seconds_sum{{{NS},service_name="pricing-engine"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_server_request_duration_seconds_count{{{NS},'
        f'service_name="pricing-engine"}}[{WINDOW}])), 1e-9)'
    ),
    "p99_ms_pricing_engine": (
        f'1000 * histogram_quantile(0.99, sum by (le) (rate('
        f'http_server_request_duration_seconds_bucket{{{NS},service_name="pricing-engine"}}[{WINDOW}])))'
    ),
    "t_server_ms_order_api": (
        f'1000 * sum(rate(http_server_request_duration_seconds_sum{{{NS},service_name="order-api"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_server_request_duration_seconds_count{{{NS},'
        f'service_name="order-api"}}[{WINDOW}])), 1e-9)'
    ),
    "t_client_ms_a_to_b": (
        f'1000 * sum(rate(http_client_request_duration_seconds_sum{{{NS},service_name="order-api"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_client_request_duration_seconds_count{{{NS},'
        f'service_name="order-api"}}[{WINDOW}])), 1e-9)'
    ),
    "t_internal_ms_order_api": (
        f'1000 * ((sum(rate(http_server_request_duration_seconds_sum{{{NS},service_name="order-api"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_server_request_duration_seconds_count{{{NS},'
        f'service_name="order-api"}}[{WINDOW}])), 1e-9)) '
        f'- (sum(rate(http_client_request_duration_seconds_sum{{{NS},service_name="order-api"}}[{WINDOW}])) '
        f'/ clamp_min(sum(rate(http_client_request_duration_seconds_count{{{NS},'
        f'service_name="order-api"}}[{WINDOW}])), 1e-9)))'
    ),
    "cpu_cores_pricing_engine": (
        f'sum(rate(container_cpu_usage_seconds_total{{{NS},pod=~"pricing-engine-.*",'
        f'container="pricing-engine"}}[{WINDOW}]))'
    ),
    "cpu_throttle_pct_pricing_engine": (
        f'100 * sum(rate(container_cpu_cfs_throttled_periods_total{{{NS},'
        f'pod=~"pricing-engine-.*"}}[{WINDOW}])) / clamp_min(sum(rate('
        f'container_cpu_cfs_periods_total{{{NS},pod=~"pricing-engine-.*"}}[{WINDOW}])), 1e-9)'
    ),
    "little_concurrency_pricing_engine": (
        f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}])) '
        f'* (sum(rate(http_server_request_duration_seconds_sum{{{NS},'
        f'service_name="pricing-engine"}}[{WINDOW}])) / clamp_min(sum(rate('
        f'http_server_request_duration_seconds_count{{{NS},'
        f'service_name="pricing-engine"}}[{WINDOW}])), 1e-9))'
    ),
}


def query(prometheus: str, expr: str) -> list[dict]:
    url = f"{prometheus.rstrip('/')}/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    with urllib.request.urlopen(url, timeout=15) as response:
        payload = json.load(response)
    if payload.get("status") != "success":
        raise RuntimeError(f"Prometheus error: {payload}")
    return payload["data"]["result"]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--prometheus", default="http://localhost:9090")
    parser.add_argument("--scenario", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    snapshot: dict[str, object] = {
        "scenario": args.scenario,
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "window": WINDOW,
        "queries": {},
    }
    rows: list[dict[str, str]] = []

    for name, expr in QUERIES.items():
        result = query(args.prometheus, expr)
        snapshot["queries"][name] = {"expr": expr, "result": result}
        if not result:
            rows.append({"scenario": args.scenario, "metric": name, "labels": "", "value": ""})
            continue
        for series in result:
            labels = ",".join(f"{k}={v}" for k, v in series.get("metric", {}).items())
            rows.append(
                {
                    "scenario": args.scenario,
                    "metric": name,
                    "labels": labels,
                    "value": series["value"][1],
                }
            )
            print(f"{name:38s} {labels:35s} {series['value'][1]}")

    (out_dir / "metrics.json").write_text(json.dumps(snapshot, indent=2), encoding="utf-8")
    with (out_dir / "metrics.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=["scenario", "metric", "labels", "value"])
        writer.writeheader()
        writer.writerows(rows)

    print(f"\nInstantane ecrit dans {out_dir}/metrics.json et metrics.csv")


if __name__ == "__main__":
    main()
