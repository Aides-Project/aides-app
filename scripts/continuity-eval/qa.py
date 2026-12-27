#!/usr/bin/env python3
"""Independent synthetic questions against one verified, offline MLX snapshot."""
import argparse
import json
import os
from pathlib import Path
import tempfile

from run import HERE, isolated_repo, load, mlx_options, run_probe, save


def inputs(path):
    rows = load(path)
    if not isinstance(rows, list) or not rows:
        raise SystemExit("Expected a non-empty array of synthetic questions.")
    seen = set()
    for row in rows:
        if (not isinstance(row, dict) or set(row) != {"id", "ask"}
                or type(row["id"]) not in (str, int) or row["id"] == "" or row["id"] in seen
                or not isinstance(row["ask"], str) or not row["ask"].strip()):
            raise SystemExit("Each question needs only a unique string or integer id and a nonempty ask.")
        seen.add(row["id"])
    return rows


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--archive-revision", help="Full declared SHA for an isolated git archive")
    parser.add_argument("--lock", type=Path, default=HERE.parents[3] / "with-aides-lock")
    parser.add_argument("--cases", type=Path, required=True)
    parser.add_argument("--mlx-dir", type=Path, required=True)
    parser.add_argument("--mlx-metal", type=Path, required=True)
    parser.add_argument("--variant", help="Expected Aides model ID, otherwise use the verified revision")
    parser.add_argument("--context-length", "--mlx-window", dest="mlx_window", type=int, default=512)
    parser.add_argument("--max-output", type=int, default=48)
    parser.add_argument("--system", default="", help="Fixed application instructions for every question")
    parser.add_argument("--thinking", choices=("production", "off"), default="production")
    parser.add_argument("--greedy", action="store_true",
                        help="Offline QA only. Set MLX temperature to zero and record greedy=true in each result. "
                             "Default uses normal model sampling (greedy=false), independent of --thinking.")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.max_output <= 131072:
        parser.error("--max-output must be between 1 and 131072")
    if args.out.exists() or args.out.is_symlink() or not args.out.parent.is_dir():
        parser.error("Choose a new output file in an existing directory.")
    repo, revision = isolated_repo(args)
    mlx = mlx_options(args, repo)
    rows = inputs(args.cases)
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        # IDs and answer keys cannot enter the test runner or the model.
        save(directory / "input.json", dict(variant=args.variant, system=args.system, thinking=args.thinking,
                                          greedy=args.greedy,
                                          maxOutput=args.max_output, questions=[row["ask"] for row in rows]))
        run_probe(args, repo, directory, "OfflineQAProbe", (HERE / "QA.swift").read_text(), mlx)
        variant = (directory / "variant").read_text()
        if not variant or args.variant is not None and variant != args.variant:
            raise SystemExit("Unexpected model variant.")
        with (directory / "observations.jsonl").open() as stream:
            observations = [json.loads(line) for line in stream]
        if [row["index"] for row in observations] != list(range(len(rows))):
            raise SystemExit("Missing or out-of-order QA observations.")
        if any(item.get("greedy", False) is not args.greedy for item in observations):
            raise SystemExit("Unexpected MLX decoding mode in QA observations.")
        fields = ("result", "inputTokens", "outputTokens", "ms", "ttft", "peakBytes", "error")
        with args.out.open("x") as out:
            for question, observation in zip(rows, observations):
                sample = {key: observation.get(key) for key in fields}
                sample.update(id=question["id"], variant=variant, contextLength=mlx["window"],
                              maxOutput=args.max_output, thinking=args.thinking,
                              greedy=args.greedy,
                              modelRevision=mlx["revision"], revision=revision)
                print(json.dumps(sample, ensure_ascii=False), file=out)


if __name__ == "__main__":
    main()
