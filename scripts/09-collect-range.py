#!/usr/bin/env python3
"""Exporte des series temporelles Prometheus (query_range) en JSON/CSV.

Utile pour tracer le point d'inflexion du scenario de saturation.

Usage :
  python3 09-collect-range.py --prometheus http://localhost:9090 \
      --minutes 6 --step 15 --out results/saturation-range
"""

from __future__ import annotations

import argparse
import csv
import json
import time
import urllib.parse
import urllib.request
from pathlib import Path

NS = 'namespace="perf-lab"'
WINDOW = "1m"

QUERIES = {
    "rps_order_api": f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="order-api"}}[{WINDOW}]))',
    "rps_pricing_engine": f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}]))',
    "p50_ms_order_api": f'1000 * histogram_quantile(0.50, sum by (le) (rate(http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))',
    "p95_ms_order_api": f'1000 * histogram_quantile(0.95, sum by (le) (rate(http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))',
    "p99_ms_order_api": f'1000 * histogram_quantile(0.99, sum by (le) (rate(http_server_request_duration_seconds_bucket{{{NS},service_name="order-api"}}[{WINDOW}])))',
    "cpu_cores_pricing_engine": f'sum(rate(container_cpu_usage_seconds_total{{{NS},pod=~"pricing-engine-.*",container="pricing-engine"}}[{WINDOW}]))',
    "cpu_throttle_pct_pricing_engine": f'100 * sum(rate(container_cpu_cfs_throttled_periods_total{{{NS},pod=~"pricing-engine-.*"}}[{WINDOW}])) / clamp_min(sum(rate(container_cpu_cfs_periods_total{{{NS},pod=~"pricing-engine-.*"}}[{WINDOW}])), 1e-9)',
    "little_concurrency_pricing_engine": f'sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}])) * (sum(rate(http_server_request_duration_seconds_sum{{{NS},service_name="pricing-engine"}}[{WINDOW}])) / clamp_min(sum(rate(http_server_request_duration_seconds_count{{{NS},service_name="pricing-engine"}}[{WINDOW}])), 1e-9))',
}


def query_range(base: str, expr: str, start: float, end: float, step: int) -> list:
    params = urllib.parse.urlencode(
        {"query": expr, "start": start, "end": end, "step": step}
    )
    url = f"{base.rstrip('/')}/api/v1/query_range?{params}"
    with urllib.request.urlopen(url, timeout=30) as response:
        payload = json.load(response)
    if payload.get("status") != "success":
        raise RuntimeError(payload)
    return payload["data"]["result"]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--prometheus", default="http://localhost:9090")
    parser.add_argument("--minutes", type=int, default=6)
    parser.add_argument("--step", type=int, default=15)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    end = time.time()
    start = end - args.minutes * 60
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    snapshot = {"start": start, "end": end, "step": args.step, "queries": {}}
    rows: list[dict[str, object]] = []

    for name, expr in QUERIES.items():
        result = query_range(args.prometheus, expr, start, end, args.step)
        snapshot["queries"][name] = {"expr": expr, "result": result}
        for series in result:
            labels = ",".join(f"{k}={v}" for k, v in series.get("metric", {}).items())
            for ts, value in series["values"]:
                rows.append(
                    {
                        "metric": name,
                        "labels": labels,
                        "timestamp": int(float(ts)),
                        "value": value,
                    }
                )
        print(f"{name:40s} {len(result)} serie(s)")

    (out_dir / "range.json").write_text(json.dumps(snapshot, indent=2), encoding="utf-8")
    with (out_dir / "range.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(
            handle, fieldnames=["metric", "labels", "timestamp", "value"]
        )
        writer.writeheader()
        writer.writerows(rows)
    print(f"Series ecrites dans {out_dir}/")


if __name__ == "__main__":
    main()
