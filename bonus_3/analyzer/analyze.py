#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Сбор и анализ результатов экспериментов entropymon."""

import argparse
import csv
import glob
import json
import os
import re
import statistics
import sys

FLAG_LOGGED = 0x4

THRESHOLDS = [650, 675, 700, 725, 750, 775, 790]
DELTA = 150


def read_kv(path):
    data = {}
    if not os.path.exists(path):
        return data
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line or "=" not in line:
                continue
            key, val = line.split("=", 1)
            data[key] = val
    return data


def read_events(path):
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
        reader = csv.DictReader(fh)
        for row in reader:
            try:
                rows.append({
                    "ts_ns": int(row.get("ts_ns") or 0),
                    "pid": int(row.get("pid") or 0),
                    "uid": int(row.get("uid") or 0),
                    "comm": row.get("comm") or "",
                    "path": row.get("path") or "",
                    "h_before": float(row.get("h_before") or 0),
                    "h_after": float(row.get("h_after") or 0),
                    "delta": float(row.get("delta") or 0),
                    "bytes": int(row.get("bytes") or 0),
                    "flags": int(row.get("flags") or 0),
                })
            except ValueError:
                continue
    return rows


def alerts(rows):
    return [r for r in rows if not (r["flags"] & FLAG_LOGGED)]


def unique_paths(rows):
    return sorted(set(r["path"] for r in rows if r["path"]))


def read_encrypt_log(path):
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
        reader = csv.DictReader(fh)
        for row in reader:
            try:
                rows.append({
                    "name": row.get("name") or "",
                    "bytes": int(row.get("bytes") or 0),
                    "start_ns": int(row.get("start_ns") or 0),
                    "end_ns": int(row.get("end_ns") or 0),
                    "pid": int(row.get("pid") or 0),
                })
            except ValueError:
                continue
    return rows


def official_metrics(events, enc_rows):
    ev = alerts(events)
    expected = [r["name"] for r in enc_rows if r["name"]]
    seen = set()
    latencies = []
    false_alerts = 0

    for row in enc_rows:
        name = row["name"]
        if not name:
            continue
        matches = [e for e in ev if e["path"].endswith("/" + name) or
                   e["path"] == name]
        if matches:
            seen.add(name)
            first = min(matches, key=lambda e: e["ts_ns"])
            if first["ts_ns"] >= row["start_ns"]:
                latencies.append((first["ts_ns"] - row["start_ns"]) / 1e6)

    names = set(expected)
    for e in ev:
        base = os.path.basename(e["path"])
        if base not in names:
            false_alerts += 1

    total = len(expected)
    detected = len(seen)
    res = {
        "files": total,
        "detected": detected,
        "dr": (detected / total) if total else None,
        "latency_ms": latencies,
        "latency_median_ms": statistics.median(latencies) if latencies else None,
        "latency_min_ms": min(latencies) if latencies else None,
        "latency_max_ms": max(latencies) if latencies else None,
        "false_alerts": false_alerts,
    }
    return res


def sweep_metrics(sweep_dirs):
    samples = {}
    per_block = []

    for directory in sweep_dirs:
        info = read_kv(os.path.join(directory, "info.env"))
        block = int(info.get("block") or 0)
        rows = read_events(os.path.join(directory, "events.csv"))
        for row in rows:
            if not (row["flags"] & FLAG_LOGGED):
                continue
            base = os.path.basename(row["path"])
            match = re.search(r"_(text|random)_\d+\.bin$", base)
            if not match:
                continue
            pattern = match.group(1)
            key = (block, pattern)
            samples.setdefault(key, []).append(row)

    blocks = sorted(set(k[0] for k in samples))
    table = []
    dr = {}
    fp = {}

    for block in blocks:
        text_rows = samples.get((block, "text"), [])
        rand_rows = samples.get((block, "random"), [])
        text_h = [r["h_after"] for r in text_rows if r["h_after"] > 0]
        rand_h = [r["h_after"] for r in rand_rows if r["h_after"] > 0]
        table.append({
            "block": block,
            "text_n": len(text_h),
            "random_n": len(rand_h),
            "text_mean": (sum(text_h) / len(text_h)) if text_h else None,
            "random_mean": (sum(rand_h) / len(rand_h)) if rand_h else None,
            "text_max": max(text_h) if text_h else None,
            "random_min": min(rand_h) if rand_h else None,
        })

        dr[str(block)] = {}
        fp[str(block)] = {}
        for thr in THRESHOLDS:
            thr_bits = thr / 100.0

            def rule(rows):
                hit = 0
                for r in rows:
                    if r["h_after"] < thr_bits:
                        continue
                    if r["flags"] & 0x1:  # baseline unknown
                        hit += 1
                    elif (r["h_after"] - r["h_before"]) * 100.0 >= DELTA:
                        hit += 1
                return (hit / len(rows)) if rows else None

            dr[str(block)][str(thr)] = rule(rand_rows)
            fp[str(block)][str(thr)] = rule(text_rows)

    return {
        "blocks": blocks,
        "thresholds": THRESHOLDS,
        "table": table,
        "dr": dr,
        "fp": fp,
    }


def read_bench(path):
    if not os.path.exists(path):
        return None
    with open(path, "r", encoding="utf-8", errors="replace", newline="") as fh:
        reader = csv.DictReader(fh)
        for row in reader:
            try:
                return {
                    "elapsed_ms": float(row.get("elapsed_ms") or 0),
                    "mbps": float(row.get("mbps") or 0),
                    "block": int(row.get("block") or 0),
                    "count": int(row.get("count") or 0),
                    "pattern": row.get("pattern") or "",
                }
            except ValueError:
                continue
    return None


def read_scenario(root, name):
    directory = os.path.join(root, "scenarios", name)
    info = read_kv(os.path.join(directory, "info.env"))
    events = read_events(os.path.join(directory, "events.csv"))
    return {
        "dir": directory,
        "info": info,
        "events": len(events),
        "alerts": len(alerts(events)),
        "paths": unique_paths(alerts(events)),
        "bench": read_bench(os.path.join(directory, "bench.csv")),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--run", required=True)
    parser.add_argument("--json", default=None)
    parser.add_argument("--md", default=None)
    args = parser.parse_args()

    run_dir = os.path.abspath(args.run)
    env = read_kv(os.path.join(run_dir, "env.txt"))
    phases = []
    phases_path = os.path.join(run_dir, "phases.tsv")
    if os.path.exists(phases_path):
        with open(phases_path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 3:
                    phases.append({
                        "phase": parts[0],
                        "status": parts[1],
                        "duration": parts[2],
                        "note": parts[3] if len(parts) > 3 else "",
                    })

    scenarios = {}
    for name in ("text", "copy", "archive"):
        scenarios[name] = read_scenario(run_dir, name)

    official_dir = os.path.join(run_dir, "scenarios", "official")
    official_events = read_events(os.path.join(official_dir, "events.csv"))
    official_enc = read_encrypt_log(os.path.join(official_dir, "encrypt.csv"))
    official = official_metrics(official_events, official_enc)

    parallel_dir = os.path.join(run_dir, "scenarios", "parallel")
    parallel_events = read_events(os.path.join(parallel_dir, "events.csv"))
    parallel_enc = read_encrypt_log(os.path.join(parallel_dir, "encrypt.csv"))
    parallel = official_metrics(parallel_events, parallel_enc)

    sweep_dirs = sorted(glob.glob(os.path.join(run_dir, "scenarios", "sweep_*")))
    sweep = sweep_metrics(sweep_dirs)

    overhead_none = read_bench(os.path.join(run_dir, "scenarios",
                                            "overhead_none", "bench.csv"))
    overhead_on = read_bench(os.path.join(run_dir, "scenarios",
                                          "overhead_on", "bench.csv"))
    overhead = {
        "without": overhead_none,
        "with": overhead_on,
        "ratio": None,
        "loss_pct": None,
    }
    if overhead_none and overhead_on and overhead_none["mbps"] > 0:
        ratio = overhead_on["mbps"] / overhead_none["mbps"]
        overhead["ratio"] = ratio
        overhead["loss_pct"] = (1.0 - ratio) * 100.0

    result = {
        "run_dir": run_dir,
        "env": env,
        "phases": phases,
        "scenarios": {
            name: {
                "events": s["events"],
                "alerts": s["alerts"],
                "unique_paths": len(s["paths"]),
                "info": s["info"],
            }
            for name, s in scenarios.items()
        },
        "official": official,
        "parallel": parallel,
        "sweep": sweep,
        "overhead": overhead,
    }

    json_path = args.json or os.path.join(run_dir, "metrics.json")
    with open(json_path, "w", encoding="utf-8") as fh:
        json.dump(result, fh, ensure_ascii=False, indent=1)

    md_path = args.md or os.path.join(run_dir, "metrics.md")
    lines = []
    lines.append("# Результаты экспериментов entropymon")
    lines.append("")
    lines.append("Стенд: %s, ядро %s, CPU %s, RAM %s." % (
        env.get("os", "?"), env.get("kernel", "?"),
        env.get("cpu", "?"), env.get("ram", "?")))
    lines.append("")
    lines.append("## Сценарии")
    lines.append("")
    lines.append("| Сценарий | События | Тревоги | Файлов |")
    lines.append("|---|---|---|---|")
    for name in ("text", "copy", "archive"):
        s = result["scenarios"][name]
        lines.append("| %s | %d | %d | %d |" % (
            name, s["events"], s["alerts"], s["unique_paths"]))
    lines.append("")
    lines.append("## Официальный прогон (1 файл/мин)")
    lines.append("")
    lines.append("- Файлов: %s" % official["files"])
    lines.append("- Обнаружено: %s" % official["detected"])
    lines.append("- Доля обнаружения: %s" % (
        "%.1f%%" % (official["dr"] * 100.0) if official["dr"] is not None else "н/д"))
    lines.append("- Медиана задержки: %s" % (
        "%.1f мс" % official["latency_median_ms"]
        if official["latency_median_ms"] is not None else "н/д"))
    lines.append("- Ложных тревог: %s" % official["false_alerts"])
    lines.append("")
    lines.append("## Параллельный прогон")
    lines.append("")
    lines.append("- Файлов: %s, обнаружено: %s, DR=%s" % (
        parallel["files"], parallel["detected"],
        "%.1f%%" % (parallel["dr"] * 100.0) if parallel["dr"] is not None else "н/д"))
    lines.append("")
    lines.append("## Влияние размера блока")
    lines.append("")
    lines.append("| Блок | H(text), ср. | H(random), ср. | min H(random) | max H(text) |")
    lines.append("|---|---|---|---|---|")
    for row in sweep["table"]:
        lines.append("| %d | %s | %s | %s | %s |" % (
            row["block"],
            "%.3f" % row["text_mean"] if row["text_mean"] is not None else "н/д",
            "%.3f" % row["random_mean"] if row["random_mean"] is not None else "н/д",
            "%.3f" % row["random_min"] if row["random_min"] is not None else "н/д",
            "%.3f" % row["text_max"] if row["text_max"] is not None else "н/д"))
    lines.append("")
    lines.append("## DR/FP по порогам (модульное правило)")
    lines.append("")
    header = "| Блок | " + " | ".join("%.2f" % (t / 100.0)
                                       for t in sweep["thresholds"]) + " |"
    lines.append(header)
    lines.append("|---|" + "---|" * len(sweep["thresholds"]))
    for block in sweep["blocks"]:
        cells = []
        for thr in sweep["thresholds"]:
            d = sweep["dr"].get(str(block), {}).get(str(thr))
            f = sweep["fp"].get(str(block), {}).get(str(thr))
            cells.append("%s/%s" % (
                "%.2f" % d if d is not None else "-",
                "%.2f" % f if f is not None else "-"))
        lines.append("| %d | %s |" % (block, " | ".join(cells)))
    lines.append("")
    lines.append("## Накладные расходы")
    lines.append("")
    if overhead_none and overhead_on:
        lines.append("- Без мониторинга: %.1f MiB/s" % overhead_none["mbps"])
        lines.append("- С мониторингом: %.1f MiB/s" % overhead_on["mbps"])
        lines.append("- Потеря пропускной способности: %.1f%%" % overhead["loss_pct"])
    else:
        lines.append("- Нет данных.")
    lines.append("")

    with open(md_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")

    print("analyze: %s" % json_path)
    print("analyze: %s" % md_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
