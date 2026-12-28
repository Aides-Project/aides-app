#!/usr/bin/env python3
"""Isolated real-package baseline. No inference unless --run-once is explicit."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import compiled_probe
from run import HERE, isolated_repo, mlx_options, run_probe

GOALS = ("named", "missingSource", "perPage", "total", "atMost", "unrestricted", "chinese", "chineseOnly")
FILTERS = {
    "all": "RealComponentTests",
    "worker": "RealComponentTests.controlledWorker",
    "matrix": "RealComponentTests.compareProposals",
    "titles": "RealComponentTests.controlledTitleAndSource",
    "install": "RealComponentTests.installation",
    "scope": "RealComponentTests.bindingScope",
}


def verify(args, repo, revision):
    if not args.lock.is_absolute() or not os.access(args.lock, os.X_OK):
        raise SystemExit("Provide the absolute workspace with-aides-lock.")
    source = args.source_repo.resolve(strict=True) if args.source_repo else repo
    if args.archive_revision and not args.source_repo:
        raise SystemExit("Pass --source-repo for the local commit behind the archive.")
    for name in ("Package.swift", "Package.resolved"):
        expected = subprocess.check_output(["git", "--no-replace-objects", "-C", source,
                                            "show", revision + ":" + name])
        if (repo / name).read_bytes() != expected:
            raise SystemExit(name + " differs from the declared commit.")
    for name in ("Fixture", "Reads", "Matrix", "Runtime"):
        path = repo / "Tests/AidesServerTests" / ("RealComponent" + name + ".swift")
        if not path.is_file() or path.resolve() != path:
            raise SystemExit("Missing fixture " + path.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    compiled_probe.options(parser)
    for name in ("repo", "repos", "lock", "out"):
        parser.add_argument("--" + name, type=Path, required=True)
    for name in ("source-repo", "mlx-dir", "mlx-metal"):
        parser.add_argument("--" + name, type=Path)
    parser.add_argument("--mlx-window", type=int)
    parser.add_argument("--archive-revision")
    parser.add_argument("--package", choices=["tasks", "notes"])
    parser.add_argument("--goal", choices=GOALS)
    parser.add_argument("--proposal", choices=["natural", "exact", "broad", "other"], default="natural")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--cpu", choices=FILTERS)
    action.add_argument("--run-once", action="store_true", help="Exactly one synthetic chat turn under the model slot")
    args = parser.parse_args()
    if sum(bool(v) for v in (args.cpu, args.run_once, args.prepare_probe)) != 1:
        parser.error("Choose --cpu, --prepare-probe or --run-once.")
    if args.cpu and (compiled_probe.enabled(args) or args.mlx_dir or args.mlx_metal or args.mlx_window):
        parser.error("CPU verification does not take model configuration.")
    if args.proposal != "natural" and (not args.run_once or args.goal != "named"):
        parser.error("Controlled substitutions require --run-once --goal named.")
    if args.run_once and not (args.goal and args.package and args.probe_executor and
                              (args.compiled_probe or args.use_probe)):
        parser.error("Provide a package, goal and shared model-slot executor with --compiled-probe or --use-probe.")
    if not args.cpu and not (args.mlx_dir and args.mlx_metal):
        parser.error("Use a local MLX snapshot and its metallib.")
    if args.out.exists() or args.out.is_symlink() or not args.out.parent.is_dir():
        parser.error("Choose a new output file in a private directory.")
    os.umask(0o077)
    os.environ.update(GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", HF_HUB_OFFLINE="1",
                      TRANSFORMERS_OFFLINE="1", GIT_TERMINAL_PROMPT="0")
    for key in ("AIDES_COMPONENT_DIAGNOSTICS", "AIDES_REAL_COMPONENTS", "AIDES_DISABLE_AGENT_LOOP"):
        os.environ.pop(key, None)
    repo, revision = isolated_repo(args)
    verify(args, repo, revision)
    with tempfile.TemporaryDirectory(prefix="aides-components-") as tmp:
        root = Path(tmp)
        mirror = root / "mirror"
        packs = subprocess.check_output(["node", HERE / "component-mirror.mjs", args.repos, mirror], text=True)
        print(packs, end="", flush=True)
        outcome = 0
        try:
            if args.cpu:
                rows = root / "rows.jsonl"
                env = dict(os.environ, AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                           AIDES_REAL_COMPONENTS=str(mirror), AIDES_COMPONENT_DIAGNOSTICS=str(rows))
                cache = env.get("AIDES_SWIFT_CACHE")
                extras = ["--cache-path", str(Path(cache).resolve(strict=True))] if cache else []
                if any((repo / ".build").glob("*/debug/Modules/MLX.swiftmodule")):
                    extras += ["--scratch-path", str(repo / ".build/component-cpu")]
                with compiled_probe.exclusive(repo / "Tests/AidesServerTests"):
                    outcome = subprocess.run([args.lock, "swift", "test", "--build-system", "native",
                                              "--skip-update", "-j", "2", *extras,
                                              "--no-parallel", "--filter", FILTERS[args.cpu]], cwd=repo, env=env).returncode
                if args.cpu != "install" and not rows.is_file():
                    raise SystemExit("No diagnostic rows. Check the filter, build and test logs.")
                results = [json.loads(line) for line in rows.read_text().splitlines()] if rows.exists() else []
            else:
                options = mlx_options(args, repo)
                (root / "selection.json").write_text(json.dumps(dict(package=args.package, goal=args.goal, proposal=args.proposal)))
                run_probe(args, repo, root, "OfflineComponentProbe", (HERE / "ComponentOffline.swift").read_text(), options)
                if args.prepare_probe:
                    return
                results = [json.loads((root / "result.json").read_text())]
                variant = "" if args.proposal == "natural" else "." + args.proposal
                if results[0]["id"] != args.package + "." + args.goal + variant or results[0]["mode"] != "offline":
                    raise SystemExit("Unexpected result identity.")
        finally:
            verify(args, repo, revision)
        report = dict(revision=revision, packages=packs.splitlines(), swiftExit=outcome, results=results)
        if not args.cpu:
            report.update(modelRevision=options["revision"], window=options["window"])
        with args.out.open("x") as out:
            json.dump(report, out, ensure_ascii=False, sort_keys=True)
            out.write("\n")
        print("Rows:", len(results), "SHA256:", hashlib.sha256(args.out.read_bytes()).hexdigest())
        if outcome:
            raise SystemExit(outcome)


if __name__ == "__main__":
    main()
