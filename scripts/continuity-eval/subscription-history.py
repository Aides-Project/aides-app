#!/usr/bin/env python3
"""Replay synthetic conversations through the production subscription adapter and a local receiver."""
import argparse
import collections
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from qa import inputs
from run import isolated_repo

WINDOWS = (32768, 65536, 131072)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--archive-revision", help="Full SHA for an isolated Git-free archive")
    parser.add_argument("--lock", type=Path, required=True)
    parser.add_argument("--cases", type=Path, required=True, help="Unscored synthetic JSON array only")
    parser.add_argument("--out", required=True, type=Path, help="New local JSONL evidence file")
    parser.add_argument("--window", type=int, choices=WINDOWS, action="append", help="Repeat to select tiers")
    parser.add_argument("--capture-input", action="store_true",
                        help="Include the synthetic role text sent to the local receiver")
    parser.add_argument("--review-position", nargs=2, action="append", metavar=("OFFSET", "QUERY"),
                        help="Simulate choosing an exact eligible earlier message from page search in each case")
    parser.add_argument("--review-interval", nargs=2, type=int, metavar=("START", "END"),
                        help="Explicit synthetic contiguous turns, zero-based, END exclusive (5 to 18 turns)")
    parser.add_argument("--review-whole-chat", action="store_true",
                        help="Explicitly select all 5 to 18 complete turns in each synthetic case")
    parser.add_argument("--allow-lookups", action="store_true",
                        help="Explicitly approve this turn's lookups on the synthetic subscription only")
    args = parser.parse_args()
    if sum(map(bool, [args.allow_lookups, args.review_position, args.review_whole_chat, args.review_interval])) > 1:
        parser.error("Use separate controls for search approval and hand-selected references")
    repo, revision = isolated_repo(args)
    if repo != Path(__file__).resolve().parents[2]:
        parser.error("Run the copy inside the specified isolated package")
    if not args.lock.is_absolute() or not args.lock.is_file() or args.lock.name != "with-aides-lock":
        parser.error("Specify the absolute workspace with-aides-lock script")
    if not args.out.parent.is_dir() or os.path.lexists(args.out):
        parser.error("Specify a fresh output path in an existing directory")
    windows = args.window or list(WINDOWS)
    if len(set(windows)) != len(windows):
        parser.error("Duplicate window")
    rows = inputs(args.cases, raw_turns=True)
    source = json.dumps(rows, ensure_ascii=False, separators=(",", ":")).encode()
    cases_hash = hashlib.sha256(source).hexdigest()
    target = repo / "Package.resolved"
    before = target.read_bytes()
    with tempfile.TemporaryDirectory(prefix="aides-local-receiver-") as tmp:
        cases = Path(tmp) / "synthetic.json"
        output = Path(tmp) / "report.jsonl"
        cases.write_bytes(source)
        env = {k: v for k, v in os.environ.items() if not k.startswith("AIDES_")}
        env.update(AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file",
                   SWIFTPM_MAX_CONCURRENT_OPERATIONS="2", MAXIMUM_CONCURRENT_JOBS="2",
                   AIDES_SUBSCRIPTION_HISTORY_CASES=str(cases),
                   AIDES_SUBSCRIPTION_HISTORY_OUTPUT=str(output),
                   AIDES_SUBSCRIPTION_HISTORY_WINDOWS=",".join(map(str, windows)))
        if args.review_interval or args.review_whole_chat:
            for row in rows:
                first, end = args.review_interval or (0, len(row["turns"]))
                if not (0 <= first < end <= len(row["turns"]) and 5 <= end - first <= 18):
                    parser.error("All intervals must be consecutive slices of 5 to 18 turns")
            env["AIDES_SUBSCRIPTION_INTERVAL"] = "all" if args.review_whole_chat else f"{first}:{end}"
        if args.review_position:
            picks = [{"position": int(i), "query": q} for i, q in args.review_position]
            if (len(picks) > 8 or len({p["position"] for p in picks}) != len(picks)
                    or any(not p["query"].strip() or p["position"] < 0 or
                           any(p["position"] >= len(r["turns"]) * 2 for r in rows) for p in picks)):
                parser.error("Select up to eight distinct positions present in every story, with search terms")
            review = Path(tmp) / "selected.json"
            review.write_text(json.dumps(picks), encoding="utf-8")
            env["AIDES_SUBSCRIPTION_REVIEW"] = str(review)
        if args.allow_lookups:
            env["AIDES_SUBSCRIPTION_HISTORY_LOOKUP"] = "1"
        if args.capture_input:
            env["AIDES_SUBSCRIPTION_HISTORY_TEXT"] = "1"
        command = [str(args.lock), "swift", "test", "--disable-automatic-resolution", "-j", "2",
                   "--no-parallel", "--filter", "SubscriptionHistoryReplayTests/batch"]
        try:
            result = subprocess.run(command, cwd=repo, env=env, check=False)
        finally:
            if target.read_bytes() != before:
                raise SystemExit("Package.resolved changed")
        if not output.is_file():
            raise SystemExit("The test did not produce any evidence")
        observed = [json.loads(line) for line in output.read_text().splitlines() if line.strip()]
        expected = collections.Counter((row["id"], w) for row in rows for w in windows)
        if collections.Counter((row["id"], row["window"]) for row in observed) != expected:
            raise SystemExit("The receiver did not report the requested case/window combinations")
        with open(args.out, "x", encoding="utf-8", opener=lambda path, flags: os.open(path, flags, 0o600)) as f:
            for row in observed:
                row.update(replayRevision=revision, casesSHA256=cases_hash)
                print(json.dumps(row, ensure_ascii=False, separators=(",", ":")), file=f)
        failures = sum(row.get("ok") is not True for row in observed)
        print(f"{len(observed)} case/window results in {args.out}, {failures} incomplete")
        if failures or result.returncode:
            raise SystemExit("Replay did not pass. See errorStage and the test log.")


if __name__ == "__main__":
    main()
