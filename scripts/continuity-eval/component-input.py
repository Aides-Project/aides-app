#!/usr/bin/env python3
"""Run only finite local Tasks and Notes questions from a private test directory."""
import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

import compiled_probe
from component_inputs import load_cases, MAX_BYTES
from run import HERE, isolated_repo, mlx_options, run_probe

PROBE = "OfflineComponentInputProbe"
verify = runpy.run_path(str(HERE / "component-probe.py"))["verify"]


def cpu_run(args, repo, root, source):
    # Keep the copy of the test data outside the tree and the Swift source.
    # The CPU path needs neither the inference bundle nor the shared GPU slot.
    folder = repo / "Tests/AidesServerTests"
    target = folder / (PROBE + ".swift")
    source = source.replace("// INCLUDE MLX FIXTURE", (HERE / "MLXFixture.swift").read_text())
    source = source.replace("__SYNTHETIC_DIRECTORY__", json.dumps(str(root.resolve())))
    env = dict(os.environ, AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0")
    extras = []
    if env.get("AIDES_SWIFT_CACHE"):
        extras.extend(["--cache-path", str(Path(env["AIDES_SWIFT_CACHE"]).resolve(strict=True))])
    if any((repo / ".build").glob("*/debug/Modules/MLX.swiftmodule")):
        extras.extend(["--scratch-path", str(repo / ".build/component-cpu")])
    with compiled_probe.exclusive(folder):
        with target.open("x") as output:
            stat = os.fstat(output.fileno())
            output.write(source)
        try:
            subprocess.run([args.lock, "swift", "test", "--build-system", "native", "--skip-update", "-j", "2",
                            *extras, "--no-parallel", "--filter", PROBE], env=env, cwd=repo, check=True)
        finally:
            if (not target.is_symlink() and target.is_file() and os.path.samestat(stat, target.stat())
                    and target.read_text() == source):
                target.unlink()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    compiled_probe.options(parser)
    for key in ("repo", "repos", "lock", "out", "source-repo", "test-dir", "mlx-dir", "mlx-metal"):
        parser.add_argument("--" + key, type=Path, required=key in ("repo", "repos", "lock", "out"))
    parser.add_argument("--input", help="A single JSON filename relative to --test-dir")
    parser.add_argument("--archive-revision")
    parser.add_argument("--mlx-window", type=int)
    parser.add_argument("--cpu", action="store_true")
    parser.add_argument("--cpu-default-build", action="store_true",
                        help="With --cpu use run.py's default SwiftPM Debug build, two jobs, no resolution")
    parser.add_argument("--trace-only", action="store_true",
                        help="CPU only. Report list checks and row IDs without menus, literals or record bodies")
    parser.add_argument("--run-once", action="store_true")
    args = parser.parse_args()
    if sum(bool(v) for v in (args.cpu, args.run_once, args.prepare_probe)) != 1:
        parser.error("Choose CPU, prepare, or one explicit model run.")
    if args.trace_only and not args.cpu:
        parser.error("--trace-only requires --cpu.")
    if args.cpu_default_build and not args.cpu:
        parser.error("--cpu-default-build requires --cpu.")
    if args.cpu and (compiled_probe.enabled(args) or args.mlx_dir or args.mlx_metal or args.mlx_window is not None):
        parser.error("CPU verification does not take model arguments.")
    if args.run_once and not (args.probe_executor and (args.compiled_probe or args.use_probe)):
        parser.error("Use --compiled-probe or --use-probe with the shared model-slot executor.")
    if not args.cpu and not (args.mlx_dir and args.mlx_metal):
        parser.error("Supply an installed model snapshot and Metal library.")
    if args.prepare_probe and (args.input or args.test_dir):
        parser.error("Build without questions. Supply test data only when running.")
    if args.out.is_symlink() or args.out.exists() or not args.out.parent.is_dir():
        parser.error("Choose a new output file in an existing private directory.")
    os.umask(0o077)
    os.environ.update(GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0",
                      HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    for key in ("AIDES_COMPONENT_DIAGNOSTICS", "AIDES_REAL_COMPONENTS", "AIDES_DISABLE_AGENT_LOOP",
                "AIDES_PROBE_INPUT", "AIDES_PROBE_NONCE"):
        os.environ.pop(key, None)
    repo, revision = isolated_repo(args)
    verify(args, repo, revision)
    runner = repo / "Tests/AidesServerTests/ComponentInputTrial.swift"
    if runner.resolve() != runner or not runner.is_file():
        parser.error("The candidate is missing the synthetic trial harness.")
    payload = None
    if not args.prepare_probe:
        if not args.input or not args.test_dir:
            parser.error("Pass --test-dir and --input for a synthetic fixture.")
        try:
            rows = load_cases(args.test_dir, args.input, repo, args.cpu)
            payload = json.dumps(rows, ensure_ascii=False, separators=(",", ":")).encode()
            if len(payload) > MAX_BYTES:
                raise ValueError()
        except (OSError, ValueError, RecursionError):
            parser.error("Invalid or inaccessible test JSON. Check the directory, schema, bounds and mode.")
    source = (HERE / "ComponentInput.swift").read_text().replace("__CPU_ONLY__", "true" if args.cpu else "false")
    source = source.replace("__CPU_TRACE__", str(args.trace_only).lower())
    with tempfile.TemporaryDirectory(prefix="aides-component-input-") as temp:
        root = Path(temp)
        if payload:
            (root / "input.json").write_bytes(payload)
        packages = subprocess.check_output(["node", HERE / "component-mirror.mjs", args.repos,
                                            root / "mirror"], text=True).splitlines()
        try:
            if args.cpu_default_build:
                args.jobs = 2
                run_probe(args, repo, root, PROBE, source)
            elif args.cpu:
                cpu_run(args, repo, root, source)
            else:
                options = mlx_options(args, repo)
                run_probe(args, repo, root, PROBE, source, options)
                if args.prepare_probe:
                    return
        finally:
            verify(args, repo, revision)
        results = json.loads((root / "results.json").read_text())
        mode = "cpu-trace" if args.trace_only else "cpu" if args.cpu else "autonomous"
        if ([r["id"] for r in results] != [r["id"] for r in rows] or any(r["mode"] != mode for r in results)):
            raise SystemExit("Mismatched case IDs or execution route.")
        report = dict(revision=revision, results=results)
        if not args.trace_only:
            report.update(packages=packages)
        if not args.cpu:
            report.update(modelRevision=options["revision"], window=options["window"])
        with args.out.open("x") as output:
            json.dump(report, output, sort_keys=True, ensure_ascii=False)
            output.write("\n")
        print("Completed synthetic measurements:", len(results))


if __name__ == "__main__":
    main()
