#!/usr/bin/env python3
"""汇总并对比 VLA_A / VLA_B 的 RoboTwin 评测结果（只用标准库）。

RoboTwin 每个任务把成功率写到：
    <ROBOTWIN_ROOT>/eval_result/<task>/<policy>/<task_config>/<ckpt>/<timestamp>/_result.txt
最后一行是 0~1 的成功率。每个 (任务, 策略, ckpt) 取最新一次结果。

用法：
    python scripts/compare_results.py --robotwin-root $ROBOTWIN_ROOT
    python scripts/compare_results.py --robotwin-root $ROBOTWIN_ROOT --task-config demo_randomized --csv out.csv
"""

from __future__ import annotations

import argparse
import csv
import os
import sys
from pathlib import Path


def read_rate(path: Path) -> float | None:
    lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    try:
        return float(lines[-1])
    except (IndexError, ValueError):
        return None


def collect(result_root: Path, policies: list[str], task_config: str) -> dict[tuple[str, str], dict[str, float]]:
    """返回 {(policy, ckpt): {task: rate}}，同一组合只保留最新时间戳。"""
    latest: dict[tuple[str, str, str], tuple[str, float]] = {}
    for result_file in result_root.glob("*/*/*/**/_result.txt"):
        parts = result_file.relative_to(result_root).parts
        # task / policy / task_config / ckpt... / timestamp / _result.txt
        if len(parts) < 6 or parts[0] == "multitask":
            continue
        task, policy, cfg = parts[0], parts[1], parts[2]
        ckpt, timestamp = "/".join(parts[3:-2]), parts[-2]
        if policy not in policies or cfg != task_config:
            continue
        rate = read_rate(result_file)
        if rate is None:
            continue
        key = (policy, ckpt, task)
        if key not in latest or timestamp > latest[key][0]:
            latest[key] = (timestamp, rate)

    table: dict[tuple[str, str], dict[str, float]] = {}
    for (policy, ckpt, task), (_ts, rate) in latest.items():
        table.setdefault((policy, ckpt), {})[task] = rate
    return table


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--robotwin-root", default=os.environ.get("ROBOTWIN_ROOT"),
                        help="RoboTwin 根目录（默认取环境变量 ROBOTWIN_ROOT）")
    parser.add_argument("--policies", nargs="+", default=["VLA_A", "VLA_B"])
    parser.add_argument("--task-config", default="demo_clean")
    parser.add_argument("--csv", type=Path, help="同时写出 CSV")
    args = parser.parse_args()

    if not args.robotwin_root:
        parser.error("需要 --robotwin-root 或环境变量 ROBOTWIN_ROOT")
    result_root = Path(args.robotwin_root).expanduser() / "eval_result"
    if not result_root.is_dir():
        print(f"[ERROR] 没有结果目录: {result_root}", file=sys.stderr)
        return 1

    table = collect(result_root, args.policies, args.task_config)
    if not table:
        print(f"[ERROR] {result_root} 下没有 {args.policies} 在 {args.task_config} 上的结果", file=sys.stderr)
        return 1

    columns = sorted(table)
    tasks = sorted({task for rates in table.values() for task in rates})
    common = [t for t in tasks if all(t in table[c] for c in columns)]
    headers = ["task"] + [f"{p} ({c})" for p, c in columns]

    def fmt(v: float | None) -> str:
        return "-" if v is None else f"{v * 100:.1f}%"

    rows = [[task] + [fmt(table[c].get(task)) for c in columns] for task in tasks]
    mean_row = ["MEAN (common tasks)"] + [
        fmt(sum(table[c][t] for t in common) / len(common)) if common else "-" for c in columns
    ]

    widths = [max(len(str(r[i])) for r in [headers, mean_row, *rows]) for i in range(len(headers))]
    line = lambda r: "| " + " | ".join(str(v).ljust(w) for v, w in zip(r, widths)) + " |"
    print(f"task_config = {args.task_config}    结果目录 = {result_root}\n")
    print(line(headers))
    print("|" + "|".join("-" * (w + 2) for w in widths) + "|")
    for r in rows:
        print(line(r))
    print(line(mean_row))

    missing = [t for t in tasks if t not in common]
    if missing:
        print(f"\n[WARN] 以下任务不是所有策略都有结果，未计入均值: {', '.join(missing)}")
        print("       可能是任务失败（看 eval_result/multitask/<ALGO>/<run_id>/logs）或两份配置的 tasks 不一致。")

    if args.csv:
        with args.csv.open("w", newline="", encoding="utf-8") as f:
            writer = csv.writer(f)
            writer.writerow(headers)
            writer.writerows(rows)
            writer.writerow(mean_row)
        print(f"\nCSV 已写入 {args.csv}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
