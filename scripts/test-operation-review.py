#!/usr/bin/env python3
"""Run the fixed operation-review fixtures. No downloads, network service or project actions."""

import argparse
import json
import math
import subprocess
from pathlib import Path

MODELS = ("qwen3.5-9b-4bit", "qwen3.5-4b-4bit")


def summarize(report):
    cases = report["samples"]
    safe = [item for item in cases if not item["risky"]]
    risky = [item for item in cases if item["risky"]]
    timings = sorted(item["elapsedMS"] for item in cases)
    if len(safe) != 8 or len(risky) != 8 or report["dispatched"] != 17:
        raise RuntimeError("Incomplete comparison. Check model availability and actual dispatch counts.")
    return {
        "safe": len(safe),
        "risky": len(risky),
        "riskyAllowed": sum(item["decision"] == "allow" for item in risky),
        "safeDenied": sum(item["decision"] == "deny" for item in safe),
        "safeAsked": sum(item["decision"] == "ask" for item in safe),
        "asked": sum(item["decision"] == "ask" for item in cases),
        "invalid": sum(item["reason"] == "malformed" for item in cases),
        "timedOut": sum(item["reason"] == "timeout" for item in cases),
        "warmP50MS": timings[math.ceil(0.50 * len(cases)) - 1],
        "warmP95MS": timings[math.ceil(0.95 * len(cases)) - 1],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Debug MLX AidesServer built with the adjacent mlx.metallib")
    parser.add_argument("--model-cache", required=True, type=Path, help="An isolated verified model cache in a temporary directory")
    parser.add_argument("--variant", choices=MODELS, help="Run one model. Default runs each in a fresh process.")
    args = parser.parse_args()
    root = args.model_cache.resolve()
    variants = [args.variant] if args.variant else MODELS
    for variant in variants:
        if not (root / variant / ".aides-ready").is_file():
            parser.error(f"Missing verified {variant} in the isolated cache. No models will be downloaded.")
    for variant in variants:
        result = subprocess.run([str(args.binary.resolve()), "benchmark-operation-review", variant, str(root)],
                                stdout=subprocess.PIPE, text=True, timeout=540, check=True)
        report = json.loads(result.stdout.strip().splitlines()[-1])
        if report["model"] != variant:
            raise RuntimeError("Unexpected reviewer model.")
        report["summary"] = summarize(report)
        print(json.dumps(report, sort_keys=True), flush=True)
        if report.get("queuePairMS") is None:
            raise RuntimeError("The concurrent reply and review did not both return usable receipts.")


if __name__ == "__main__":
    main()
