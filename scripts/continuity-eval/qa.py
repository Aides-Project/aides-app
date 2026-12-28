#!/usr/bin/env python3
"""Independent synthetic questions against one verified, offline MLX snapshot."""
import argparse
import json
import os
import re
from pathlib import Path
import tempfile

import compiled_probe

from run import HERE, REPLY_WINDOWS, expand, isolated_repo, load, mlx_options, run_probe, save


def inputs(path, final=False, limit=None, raw_turns=False):
    rows = load(path)
    if not isinstance(rows, list) or not rows:
        raise SystemExit("Expected a non-empty array of synthetic questions.")
    rows = rows[:limit]
    seen = set()
    for row in rows:
        if (not isinstance(row, dict)
                or type(row.get("id")) not in (str, int) or row["id"] == "" or row["id"] in seen
                or not isinstance(row.get("ask"), str) or not row["ask"].strip()):
            raise SystemExit("Each question needs a unique string or integer id and a nonempty ask.")
        seen.add(row["id"])
        if raw_turns:
            if (set(row) - {"id", "ask", "turns", "peer"} or not isinstance(row.get("turns"), list)
                    or type(row.get("peer", False)) is not bool
                    or any(not isinstance(pair, list) or len(pair) != 2
                           or any(not isinstance(text, str) or not text.strip() for text in pair)
                           for pair in row["turns"])):
                raise SystemExit("--raw-turns takes only id, ask, optional peer and explicit [user, assistant] pairs.")
            continue
        if not final:
            if set(row) != {"id", "ask"}:
                raise SystemExit("Independent QA takes only id and ask.")
            continue
        if (set(row) - {"id", "ask", "turns", "peer", "documents"} or not isinstance(row.get("turns"), list)
                or type(row.get("peer", False)) is not bool):
            raise SystemExit("--final needs id, ask, turns and optional peer/documents. Do not pass answer keys.")
        if "documents" in row:
            documents = row["documents"]
            if (not isinstance(documents, list) or not 1 <= len(documents) <= 4
                    or any(not isinstance(doc, dict) or set(doc) != {"name", "text"}
                           or not isinstance(doc["name"], str)
                           or not re.fullmatch(r"[\w-]{1,48}\.(?:md|txt)", doc["name"])
                           or not isinstance(doc["text"], str) or not doc["text"].strip()
                           or "\0" in doc["text"] or len(doc["text"].encode()) > 32768
                           for doc in documents)
                    or len({doc["name"].casefold() for doc in documents}) != len(documents)):
                raise SystemExit("Supply 1–4 distinct synthetic .md or .txt names and inline UTF-8 text up to 32 KiB each.")
        for turn in row["turns"]:
            if isinstance(turn, list) and len(turn) in (2, 3) and all(isinstance(x, str) and x for x in turn):
                continue
            if isinstance(turn, dict):
                if set(turn) == {"fill"} and type(turn["fill"]) is int and turn["fill"] >= 0:
                    continue
                if set(turn) == {"tail"} and isinstance(turn["tail"], str):
                    continue
            raise SystemExit("Expected [user, assistant, optional text attachment] or fill/tail.")
    return rows


def probe_source(final):
    # Swift Testing can match every test in the generated file, including
    # during the sandboxed relaunch. Register only the requested entry point.
    common, marker, entry = (HERE / "QA.swift").read_text().partition("// INDEPENDENT QA ENTRY\n")
    if not marker:
        raise SystemExit("Missing independent QA entry marker.")
    if final:
        entry = (HERE / "Final.swift").read_text()
    source = common + entry
    if source.count("@Test ") != 1:
        raise SystemExit("Expected exactly one offline QA test.")
    return ("OfflineFinalProbe" if final else "OfflineQAProbe"), source


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    compiled_probe.options(parser)
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--archive-revision", help="Full declared SHA for an isolated git archive")
    parser.add_argument("--lock", type=Path, default=HERE.parents[3] / "with-aides-lock")
    parser.add_argument("--cases", type=Path, required=True)
    parser.add_argument("--mlx-dir", type=Path, required=True)
    parser.add_argument("--mlx-metal", type=Path, required=True)
    parser.add_argument("--variant", help="Expected Aides model ID, otherwise use the verified revision")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--final", action="store_true", help="Replay synthetic Export turns and generate only the final reply")
    mode.add_argument("--raw-turns", action="store_true",
                      help="Use all synthetic user/assistant pairs in order, without host assembly or trimming")
    parser.add_argument("--capture-input", action="store_true",
                        help="With --final, include validated synthetic role texts and references after MLX fitting")
    parser.add_argument("--respect-peer", action="store_true", help="With --final, follow each peer flag instead of always using the peer")
    parser.add_argument("--limit", type=int, help="Use only the first N cases")
    parser.add_argument("--context-length", "--mlx-window", dest="mlx_window", type=int,
                        help="Default 512, 4096 with --final, 8192 with --raw-turns")
    parser.add_argument("--max-output", type=int, help="Default 48, or cap the normal reply limit with --final")
    parser.add_argument("--system", default="", help="Fixed application instructions for every question")
    parser.add_argument("--thinking", choices=("production", "off", "template"), default="production")
    parser.add_argument("--greedy", action="store_true",
                        help="Offline QA only. Set MLX temperature to zero and record greedy=true in each result. "
                             "Default uses normal model sampling (greedy=false), independent of --thinking.")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    if args.thinking == "template" and not args.final:
        parser.error("--thinking template is only a control for --final")
    if args.mlx_window is None:
        args.mlx_window = 4096 if args.final else 8192 if args.raw_turns else 512
    if args.limit is not None and args.limit < 1:
        parser.error("--limit must be positive.")
    if args.final:
        if args.system or args.mlx_window not in REPLY_WINDOWS:
            parser.error(f"--final requires a window from {REPLY_WINDOWS} within the model profile and no --system.")
    else:
        if args.raw_turns and args.system:
            parser.error("--raw-turns uses an empty system message.")
        if args.capture_input:
            parser.error("--capture-input requires --final.")
        if args.respect_peer:
            parser.error("--respect-peer requires --final.")
        if args.max_output is None:
            args.max_output = 48
    if args.max_output is not None and not 1 <= args.max_output <= 131072:
        parser.error("--max-output must be between 1 and 131072")
    if args.out.exists() or args.out.is_symlink() or not args.out.parent.is_dir():
        parser.error("Choose a new output file in an existing directory.")
    repo, revision = isolated_repo(args)
    mlx = mlx_options(args, repo)
    rows = inputs(args.cases, args.final, args.limit, args.raw_turns)
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        # IDs and answer keys cannot enter the test runner or the model.
        batch = dict(variant=args.variant, system=args.system, thinking=args.thinking, greedy=args.greedy,
                     maxOutput=args.max_output, questions=[row["ask"] for row in rows])
        probe, src = probe_source(args.final)
        if args.raw_turns:
            if "let rawTurns:" not in src:
                raise SystemExit("Update QA.swift alongside qa.py before using --raw-turns.")
            batch["rawTurns"] = [row["turns"] for row in rows]
        if args.final:
            batch["captureInput"] = args.capture_input
            batch["histories"] = [dict(turns=expand(row)["turns"], documents=row.get("documents"),
                                       peer=not args.respect_peer or row.get("peer", False))
                                  for row in rows]
        save(directory / "input.json", batch)
        run_probe(args, repo, directory, probe, src, mlx)
        if args.prepare_probe:
            return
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
        if args.raw_turns:
            if any(item.get("rawTurnCount") != len(q["turns"]) for q, item in zip(rows, observations)):
                raise SystemExit("Raw history length mismatch.")
            fields += ("fitted", "inputBytes", "atLimit", "truncated")
        if args.final:
            fields += ("stage", "seeded", "fitted", "refits", "inputBytes", "atLimit", "direct", "assemblyMS")
            if args.capture_input:
                fields += ("fittedInput",)
        with args.out.open("x") as out:
            for question, observation in zip(rows, observations):
                sample = {key: observation.get(key) for key in fields}
                sample.update(id=question["id"], variant=variant, contextLength=mlx["window"],
                              maxOutput=args.max_output, thinking=args.thinking,
                              greedy=args.greedy,
                              modelRevision=mlx["revision"], revision=revision)
                if args.raw_turns:
                    sample.update(mode="raw-turns", turns=observation["rawTurnCount"], peer=question.get("peer", False))
                if args.final:
                    history = batch["histories"][observation["index"]]
                    if history["documents"]:
                        for key in ("verifiedDocuments", "sentDocuments"):
                            sample[key] = observation.get(key)
                    sample.update(turns=len(history["turns"]), peer=history["peer"],
                                  requestedMaxOutput=args.max_output, maxOutput=observation.get("maxOutput"))
                print(json.dumps(sample, ensure_ascii=False), file=out)


if __name__ == "__main__":
    main()
