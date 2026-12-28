#!/usr/bin/env python3
"""Opt-in, offline comparison. No production export hook or corpus discovery."""
import argparse
import collections
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import re
import shutil
import subprocess
import tempfile
import time

import compiled_probe

HERE = Path(__file__).resolve().parent
REPLY_WINDOWS = (4096, 8192, 16384, 32768, 65536, 131072, 262144)
SEED = 270126
TIMEOUT = 35


def load(path):
    return json.loads(path.read_text())


def save(path, value):
    with path.open("x") as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2)


def expand(row):
    turns = []
    for item in row["turns"]:
        if isinstance(item, list):
            assert len(item) in (2, 3) and all(isinstance(x, str) and x for x in item)
            turns.append(item)
        elif "fill" in item:
            for _ in range(item["fill"]):
                i = len(turns)
                turns.append([f"中间记录 {i}", ("sample " * 740) + str(i)])
        else:
            turns.append(["Background. " * 36 + "\n" + item["tail"], "Noted."])
    return dict(row, turns=turns)


def validate_methods(row):
    """Keep the legacy single-method corpus unchanged. Never default incomplete grants to full access."""
    if not {"skills", "selectedSkill", "grants"}.intersection(row):
        return
    methods = row.get("skills")
    if (set(row) - {"id", "ask", "turns", "skills", "selectedSkill", "accounts", "grants", "binding", "secondList"}
            or not isinstance(methods, list) or not 2 <= len(methods) <= 3):
        raise SystemExit("Use two or three synthetic skills without legacy fields or scoring data.")
    names = set()
    for method in methods:
        if (not isinstance(method, dict) or set(method) - {"id", "name", "description", "rule", "supplement", "manual", "enabled"}
                or not all(isinstance(method.get(k), str) and method[k].strip() for k in ("id", "name", "description", "rule"))
                or not re.fullmatch("[a-z][a-z0-9-]{0,30}", method["id"]) or method["id"] in names
                or not all(type(method.get(k, False)) is bool for k in ("manual", "enabled"))
                or "supplement" in method and not isinstance(method["supplement"], str)):
            raise SystemExit("Invalid synthetic skill or duplicate ID.")
        names.add(method["id"])
    accounts = row.get("accounts", ["Maple"])
    if (not isinstance(accounts, list) or not accounts or not all(
            isinstance(x, str) and re.fullmatch("[a-zA-Z0-9_]{1,40}", x) for x in accounts)
            or len(set(accounts)) != len(accounts) or "binding" in row and row["binding"] not in accounts
            or "selectedSkill" in row and not any(m["id"] == row["selectedSkill"] and m.get("enabled", True)
                                                  for m in methods)):
        raise SystemExit("Check the synthetic accounts and active selection.")
    if "grants" in row:
        grants = row["grants"]
        lists = {"samples", "cards"} if row.get("secondList") else {"samples"}
        if (not isinstance(grants, dict) or set(grants) != set(accounts)
                or not all(isinstance(g, list) and g and all(isinstance(x, str) for x in g)
                           and set(g) <= lists and len(set(g)) == len(g) for g in grants.values())):
            raise SystemExit("Declare the permitted lists for each synthetic account.")


def validate_edits(row, fitted_history):
    if "edits" not in row:
        return
    if not fitted_history or not isinstance(row["edits"], list):
        raise SystemExit("A list of synthetic memory edits requires export --fitted-history.")
    previous = 0
    for edit in row["edits"]:
        if not isinstance(edit, dict):
            raise SystemExit("Expected a memory edit object.")
        after, action = edit.get("after"), edit.get("action")
        if type(after) is not int or not previous <= after <= len(row["turns"]):
            raise SystemExit("Edits must be ordered by the number of completed, expanded turns.")
        previous = after
        if action in ("pause", "resume") and set(edit) == {"after", "action"}:
            continue
        target = edit.get("turn")
        if (action not in ("exclude", "restore", "confirm", "forget") or
                set(edit) != {"after", "action", "turn"} or type(target) is not int or not 1 <= target <= after):
            raise SystemExit("Expected a supported edit and a one-based completed turn number.")


def mlx_options(args, repo):
    if args.mlx_dir is None:
        if args.mlx_metal is not None or args.mlx_window is not None:
            raise SystemExit("--mlx-metal and --mlx-window require --mlx-dir.")
        return None
    if args.mlx_metal is None:
        raise SystemExit("Pass the existing mlx.metallib with --mlx-metal.")
    model = args.mlx_dir.resolve(strict=True)
    marker = model / ".aides-ready"
    metal = args.mlx_metal.resolve(strict=True)
    temporary = Path(tempfile.gettempdir()).resolve()
    if any(path == model or model in path.parents for path in (repo, temporary, args.out.resolve())):
        raise SystemExit("Keep the package, temporary files and output outside the model directory.")
    if (not model.is_dir() or marker.is_symlink() or not marker.is_file()
            or marker.stat().st_size != 40 or not re.fullmatch(rb"[a-f0-9]{40}", marker.read_bytes())):
        raise SystemExit("Use an installed Aides catalog snapshot with its original .aides-ready marker.")
    if not metal.is_file():
        raise SystemExit("Missing mlx.metallib.")
    with metal.open("rb") as stream:
        if stream.read(4) != b"MTLB":
            raise SystemExit("Expected a compiled Metal library.")
    window = 8192 if args.mlx_window is None else args.mlx_window
    if not 512 <= window <= 262144:
        raise SystemExit("Unsupported MLX context length.")
    if temporary.stat().st_dev != model.stat().st_dev:
        raise SystemExit("MLX needs same-volume temporary storage for clonefile.")
    if min(shutil.disk_usage(path).free for path in (temporary, repo)) < 4 << 30:
        raise SystemExit("Less than 4 GiB free for this isolated MLX run.")
    return dict(directory=str(model), revision=marker.read_text(), window=window)


def isolated_repo(args):
    repo = args.repo.resolve()
    if args.archive_revision:
        roots = {Path("/private/tmp")}
        system_tmp = Path(tempfile.gettempdir()).resolve()
        if Path("/private/var/folders") in system_tmp.parents and system_tmp.name == "T":
            roots.add(system_tmp)
        if (not re.fullmatch("[a-fA-F0-9]{40}", args.archive_revision)
                or not any(root in repo.parents for root in roots)
                or any((path / ".git").exists() or (path / ".git").is_symlink()
                       for path in (repo, *repo.parents))):
            raise SystemExit("An archive must be a Git-free copy in the system temporary directory with a full SHA.")
        revision = args.archive_revision.lower()
    elif (repo / ".git").is_file() and not (repo / ".git").is_symlink():
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    else:
        raise SystemExit("Use a dedicated linked worktree or declare a temporary archive revision.")
    for child in ("Package.swift", "Package.resolved", "Sources/AidesServer", "Tests/AidesServerTests"):
        path = repo / child
        if not path.exists() or path.resolve() != path:
            raise SystemExit("Missing or redirected Aides package path: " + child)
    args.probe_revision = ("archive:" if args.archive_revision else "git:") + revision
    return repo, revision


def run_probe(args, repo, directory, probe, src, mlx=None):
    with compiled_probe.exclusive(repo / "Tests/AidesServerTests"):
        _run_probe(args, repo, directory, probe, src, mlx)


def _run_probe(args, repo, directory, probe, src, mlx):
    lock = args.lock.resolve(strict=True)
    target = repo / "Tests/AidesServerTests" / (probe + ".swift")
    if "// INCLUDE MLX FIXTURE" in src:
        src = src.replace("// INCLUDE MLX FIXTURE", (HERE / "MLXFixture.swift").read_text())
    if "// INCLUDE FITTED INPUT" in src:
        src = src.replace("// INCLUDE FITTED INPUT", (HERE / "FittedInput.swift").read_text())
    if "// INCLUDE MLX REPLAY" in src:
        src = src.replace("// INCLUDE MLX REPLAY", (HERE / "MLXReplay.swift").read_text())
    environment = dict(os.environ, AIDES_ENABLE_MLX="0")
    for name in ("AIDES_PROBE_INPUT", "AIDES_PROBE_NONCE"):
        environment.pop(name, None)
    if mlx:
        save(directory / "mlx.json", mlx)
        (directory / "mlx.metallib").symlink_to(args.mlx_metal.resolve(strict=True))
        environment.update(AIDES_ENABLE_MLX="1", GIT_ALLOW_PROTOCOL="file",
                           HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    split = compiled_probe.enabled(args)
    if split:
        selector, body = compiled_probe.source(probe, src, args.probe_revision, environment)
    else:
        body = src.replace("__SYNTHETIC_DIRECTORY__", json.dumps(str(directory), ensure_ascii=False))
    with target.open("x") as output:
        identity = os.fstat(output.fileno())
        output.write(body)
    try:
        if split:
            return compiled_probe.execute(args, repo, directory, lock, environment, selector, args.probe_revision)
        subprocess.run([lock, "swift", "test", "--disable-automatic-resolution", "-j", str(getattr(args, "jobs", 6)),
                        "--no-parallel", "--filter", probe], cwd=repo, check=True,
                       env=environment)
    finally:
        if (target.is_file() and not target.is_symlink() and os.path.samestat(identity, target.stat())
                and target.read_text() == body):
            target.unlink()


def export(args):
    planning = args.mode == "plan"
    if planning and args.greedy and not args.mlx_dir:
        raise SystemExit("--greedy requires plan --mlx-dir and cannot be used with --script.")
    probe = "OfflinePlanningProbe" if planning else "OfflineContinuityExport"
    src = (HERE / ("Planning.swift" if planning else "Export.swift")).read_text()
    materials = args.mode == "materials"
    if args.mode == "export":
        if args.compare_refit:
            args.turn_trace = True
        src = src.replace("__TURN_TRACE__", str(args.turn_trace).lower())
        if args.turn_trace:
            src = src.replace("// INCLUDE TURN TRACE", (HERE / "TurnTrace.swift").read_text())
            src = src.replace("__COMPARE_REFIT__", str(args.compare_refit).lower())
        src = src.replace("__CAPTURE_INPUT__", str(args.capture_input).lower())
        src = src.replace("__INITIAL_WINDOW__", str(args.initial_window or "nil"))
        src = src.replace("__FITTED_HISTORY__", str(args.fitted_history).lower())
    if materials:
        probe = "OfflineMaterialsProbe"
        src = (HERE / "Materials.swift").read_text()
        if args.classic:
            src = re.sub(r"// BEGIN NEW.*?// END NEW", "", src, flags=re.S)
        elif args.preview_window is not None and not 512 <= args.preview_window <= 262144:
            raise SystemExit("Preview window outside supported range.")
        src = src.replace("__PREVIEW_WINDOW__", str(args.preview_window or "nil"))
    repo, revision = isolated_repo(args)
    if args.mode == "export" and args.turn_trace:
        session = repo / "Sources/AidesServer/Context/TurnSession.swift"
        if session.is_file() and "var debugSelection: [String: Set<UUID>]?" in session.read_text():
            src = src.replace("// SYNTHETIC SELECTION TRACE", "if final { session.debugSelection = [:] }")
    mlx = mlx_options(args, repo) if planning else None
    if mlx:
        mlx["greedy"] = args.greedy
    cases = load(args.cases)
    if materials:
        fixtures = args.synthetic_dir.resolve(strict=True)
        if not any(root in fixtures.parents for root in (Path("/private/tmp"), Path(tempfile.gettempdir()).resolve())):
            raise SystemExit("Only synthetic fixtures in a temporary directory are supported.")
        for case in cases:
            name = case["file"]
            if not re.fullmatch(r"[A-Za-z0-9_-]{1,80}\.[A-Za-z0-9]{1,8}", name):
                raise SystemExit("Use a single synthetic filename.")
            path = fixtures / name
            if (path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1 or path.stat().st_size > 128 << 20
                    or hashlib.sha256(path.read_bytes()).hexdigest() != case.get("sha256")):
                raise SystemExit("Missing or changed synthetic fixture.")
    else:
        cases = [expand(row) for row in cases]
        if planning:
            for row in cases:
                validate_methods(row)
        if args.mode == "export":
            for row in cases:
                validate_edits(row, args.fitted_history)
    assert len(set(row["id"] for row in cases)) == len(cases)
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        save(directory / "input.json", cases)
        if materials:
            save(directory / "root.json", str(fixtures))
        if planning and args.script:
            save(directory / "script.json", load(args.script))
        run_probe(args, repo, directory, probe, src, mlx)
        if args.prepare_probe:
            return
        samples = load(directory / "samples.json")
        if args.mode == "export" and args.turn_trace:
            if len(samples) != len(cases) or any(len(s.get("turns", [])) != len(c["turns"]) or
                    "trims" not in s or "text" in s for s, c in zip(samples, cases)):
                raise SystemExit("Unexpected turn trace from synthetic probe.")
            save(args.out, {"fittedHistory": args.fitted_history, "turnTrace": samples})
            return
        assert len(samples) == len(cases) * (1 if planning else 2)
        extra = {} if not planning else {"mode": "script" if args.script else "device",
                "date": time.strftime("%Y-%m-%d %H:%M:%S %Z"), "os": platform.mac_ver()[0]}
        if mlx:
            if any(step.get("mlx", {}).get("greedy") is not args.greedy
                   for row in samples for step in row["steps"]):
                raise SystemExit("Unexpected MLX decoding mode in planning observations.")
            extra.update(mode="mlx", modelRevision=mlx["revision"], contextLength=mlx["window"], greedy=args.greedy)
        if args.mode == "export" and args.initial_window:
            extra["initialWindow"] = args.initial_window
        if args.mode == "export" and args.fitted_history:
            if any("historyAudit" not in sample for sample in samples):
                raise SystemExit("Missing fitted history audit.")
            extra["fittedHistory"] = True
        if materials and not args.classic:
            extra["previewWindow"] = args.preview_window
        save(args.out, {**extra, "cases": hashlib.sha256((directory / "input.json").read_bytes()).hexdigest(),
                        "revision": revision, "revisionSource": "declared" if args.archive_revision else "git",
                        "samples": samples})


def call(binary, text, *, materials=False):
    try:
        p = subprocess.run([binary] + (["--materials"] if materials else []),
                           input=text.encode(), capture_output=True, timeout=TIMEOUT)
        if p.returncode:
            return {"status": "systemError", "value": "exit " + str(p.returncode)}
        return json.loads(p.stdout)
    except subprocess.TimeoutExpired:
        return {"status": "timeout"}
    except (ValueError, OSError):
        return {"status": "systemError", "value": "driver"}


def observe(args):
    exports = [load(path) for path in args.exports]
    assert len(set(x["cases"] for x in exports)) == 1
    indexed = [{(s["id"], s["window"]): s for s in x["samples"]} for x in exports]
    assert all(d.keys() == indexed[0].keys() for d in indexed)
    order = sorted(indexed[0])
    rng = random.Random(SEED)
    rng.shuffle(order)
    result = dict(seed=SEED, date=time.strftime("%Y-%m-%d %H:%M:%S %Z"), os=platform.mac_ver()[0],
                  revisions=[x["revision"] for x in exports], corpus=exports[0]["cases"], rows=[])
    if args.materials:
        result["observation"] = "assembled text, no added instructions, 144 tokens"
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "observe"
        subprocess.run(["swiftc", "-parse-as-library", "-target", platform.machine() + "-apple-macosx27.0",
                        HERE / "Observe.swift", "-o", binary], check=True)
        result["availability"] = call(binary, "")
        print(result["availability"], flush=True)
        for key in order:
            variants = list(range(len(exports)))
            rng.shuffle(variants)
            for index in variants:
                row = indexed[index][key]
                now = time.monotonic()
                response = (call(binary, row["text"], materials=args.materials) if row["text"] and not row.get("images")
                            else {"status": "unavailable"})
                result["rows"].append(dict(variant=index, id=key[0], window=key[1],
                                           ms=round((time.monotonic() - now) * 1000), result=response))
                print(index, *key, response["status"], flush=True)
    save(args.out, result)


def score(args):
    key = load(args.key)
    runs = load(args.responses)
    exports = [load(p) for p in args.exports]
    if runs.get("observation") or any("coverage" in s or "evidence" in s
                                      for x in exports for s in x["samples"]):
        raise SystemExit("score accepts only identifier answers from export. Review materials coverage, evidence and responses separately.")
    assert runs["revisions"] == [x["revision"] for x in exports]
    assert all(x["cases"] == runs["corpus"] for x in exports)
    samples = {(i, s["id"], s["window"]): s for i, x in enumerate(exports) for s in x["samples"]}
    summary = collections.defaultdict(collections.Counter)
    details = []
    for row in runs["rows"]:
        s = samples.pop((row["variant"], row["id"], row["window"]))
        group, answer, must, stale, denied = (key[s["id"]] + [[], []])[:5]
        status = row["result"]["status"]
        value = row["result"].get("value", "").strip().upper()
        valid = status == "answer" and bool(value)
        correct = valid and value == answer.upper()
        missing = any(t not in s["text"] for t in must)
        old = any(t in s["text"] for t in stale)
        forbidden = any(t in s["text"] for t in denied)
        truncated = any(x["truncated"] for x in s["sources"])
        label = str(row["variant"]) + "-" + row["window"]
        counts = summary[label]
        counts.update(questions=1, valid=int(valid), correct=int(correct), wrong=int(valid and not correct),
                      expectedNone=int(answer == "NONE"), correctNone=int(correct and answer == "NONE"),
                      missing=int(missing), conflicting=int(old), forbidden=int(forbidden),
                      bytes=s["bytes"], trims=s["trims"], extraCalls=s["extraCalls"], elapsedMS=row["ms"])
        if not valid:
            counts[status if status != "answer" else "empty"] += 1
        reason = ("forbidden" if forbidden else "truncated" if missing and truncated else "absent" if missing else
                  "ok" if correct else "unavailable" if not valid else "staleAnswer" if value in stale else
                  "wrongWithEvidence")
        details.append(dict(variant=row["variant"], window=row["window"], id=row["id"], group=group,
                            status=status, correct=correct, reason=reason, conflicting=old, missing=missing,
                            forbidden=forbidden, bytes=s["bytes"], trims=s["trims"], sources=s["sources"]))
    assert not samples
    save(args.out, {**{k: v for k, v in runs.items() if k != "rows"}, "summary": summary, "checks": details})
    print(json.dumps(summary, indent=2))


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(required=True, dest="mode")
    for mode in ("export", "plan", "materials"):
        x = sub.add_parser(mode)
        compiled_probe.options(x)
        x.add_argument("--jobs", type=int, choices=range(1, 7), default=6,
                       help="Swift jobs for regular builds only (default 6)")
        x.add_argument("--repo", type=Path, required=True)
        x.add_argument("--archive-revision", help="Full declared SHA for an isolated git archive")
        x.add_argument("--lock", type=Path, default=HERE.parents[3] / "with-aides-lock")
        x.add_argument("--cases", type=Path, required=mode == "materials",
                       default=HERE / ("plans.json" if mode == "plan" else "cases.json"))
        if mode == "export":
            x.add_argument("--compare-refit", action="store_true",
                           help="Compare two removal orders on one plan, with only --turn-trace diagnostics")
            x.add_argument("--turn-trace", action="store_true",
                           help="Write only paired history positions and trim steps, superseding --capture-input")
            x.add_argument("--capture-input", action="store_true",
                           help="Include the fitted synthetic role texts and reference metadata (no inference)")
            x.add_argument("--fitted-history", action="store_true",
                           help="Dispatch the local mock, commit actual fitted history and apply synthetic memory edits")
            x.add_argument("--initial-window", type=int, choices=REPLY_WINDOWS,
                           help="Pin the host context length for every turn, including the seeded history")
        if mode == "materials":
            x.add_argument("--synthetic-dir", type=Path, required=True)
            x.add_argument("--classic", action="store_true", help="Use pre-04b file selection")
            x.add_argument("--preview-window", type=int, help="Use the selected model's context length in the pre-send review")
        if mode == "plan":
            route = x.add_mutually_exclusive_group()
            route.add_argument("--script", type=Path, help="Use fixed protocol replies instead of the on-device model")
            route.add_argument("--mlx-dir", type=Path, help="Explicit installed Aides model directory for local MLX")
            x.add_argument("--mlx-metal", type=Path, help="Existing mlx.metallib from the matching Aides build")
            x.add_argument("--mlx-window", type=int, help="MLX context length, default 8192, capped by model")
            x.add_argument("--greedy", action="store_true",
                           help="MLX planning only. Set temperature to zero instead of normal sampling.")
        x.add_argument("--out", type=Path, required=True)
        x.set_defaults(run=export)
    for mode, action in (("observe", observe), ("score", score)):
        y = sub.add_parser(mode)
        y.add_argument("exports", type=Path, nargs="+")
        y.set_defaults(run=action)
        if mode == "observe":
            y.add_argument("--materials", action="store_true", help="Stream the assembled text without an identifier-only prompt")
        if mode == "score":
            y.add_argument("--key", type=Path, default=HERE / "key.json")
            y.add_argument("--responses", type=Path, required=True)
        y.add_argument("--out", type=Path, required=True)
    args = p.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
