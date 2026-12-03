#!/usr/bin/env python3
"""Affiche une serie temporelle lisible a partir de range.csv."""

from __future__ import annotations

import argparse
import collections
import csv

COLUMNS = [
    "rps_order_api",
    "rps_pricing_engine",
    "p50_ms_order_api",
    "p95_ms_order_api",
    "p99_ms_order_api",
    "cpu_cores_pricing_engine",
    "cpu_throttle_pct_pricing_engine",
    "little_concurrency_pricing_engine",
]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("csv_file")
    args = parser.parse_args()

    by_metric: dict[str, dict[int, float]] = collections.defaultdict(dict)
    with open(args.csv_file, encoding="utf-8") as handle:
        for row in csv.DictReader(handle):
            by_metric[row["metric"]][int(row["timestamp"])] = float(row["value"])

    timestamps = sorted(by_metric["rps_order_api"])
    t0 = timestamps[0]
    header = "t(s) " + " ".join(f"{name[:18]:>18}" for name in COLUMNS)
    print(header)
    print("-" * len(header))
    for timestamp in timestamps:
        values = " ".join(
            f"{by_metric[name].get(timestamp, float('nan')):18.2f}" for name in COLUMNS
        )
        print(f"{timestamp - t0:4d} {values}")


if __name__ == "__main__":
    main()
