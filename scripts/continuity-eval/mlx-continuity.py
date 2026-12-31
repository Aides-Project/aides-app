r"""One real, local MLX turn on a disposable Aides host. No paid or online path.

Use a Git-free private temporary package snapshot with prewarmed dependencies.
The SHA names its base. The receipt binds the *actual* source, including edits.
Build with --prepare-probe RECEIPT. Then use --use-probe RECEIPT --trial NAME
--probe-executor /absolute/path/to/mlx-exclusive.py --out NEW_PRIVATE_FILE.
Only --inspect changes the local receiver, so report that route separately.
With --inspect, --direct-reply is a separate MLX template experiment on the
final reply only. See report.inspected[].changedReplyTemplate for actual use.

From the workspace root, with $tmp/app a private archive (NOT a worktree),
and with the current Sources and Tests copied into that archive if needed:

    python3 -B aides-app/scripts/continuity-eval/mlx-continuity.py \
      --repo "$tmp/app" --source-repo "$PWD/aides-app" --archive-revision "$sha" \
      --lock "$PWD/with-aides-lock" --mlx-dir "$PWD/.context08-eval/models/qwen3.5-4b-4bit" \
      --mlx-metal "$PWD/.code4-08/evidence/mlx.metallib" --prepare-probe "$tmp/probe.receipt"

Repeat the same options replacing --prepare-probe and its argument with
--use-probe "$tmp/probe.receipt" --probe-executor "$PWD/.code4-08/mlx-exclusive.py"
--trial ordinary --peer --mlx-window 16384 --out "$tmp/ordinary.json".
An exit status of zero verifies the harness, not the quality of the reply.
Check report.status, calls, receipts, workers and answer together. Timeline
entries reflect actual gateway events. Receipts come from committed excerpts
and are compared with the exact final reference bytes. --variant values and
reverse change only synthetic data or document order. The two *-stage runs
are diagnostics with a preset phase and cannot count as autonomous passes.
documents-input and reverse-input only inspect the initial approved plan.
They do not generate, dispatch, or stand in for an end-to-end model trial.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import subprocess
import sys
import tempfile

import compiled_probe
from run import HERE, isolated_repo, mlx_options
from flagship import SANDBOX

PROBE = "OfflineMLXContinuityProbe"
VERIFY = runpy.run_path(str(HERE / "component-probe.py"))["verify"]


def checked_test(selector, revision, tree, binary):
    # Entered only after both the GPU and package locks have been obtained.
    repo = Path.cwd().resolve()
    if (not re.fullmatch(PROBE + "_[0-9a-f]{24}", selector)
            or tree != compiled_probe.sources(repo, revision) or binary != compiled_probe.bundles(repo)):
        raise SystemExit("Package or bundle changed while waiting.")
    # Use the native testing helper directly to sandbox the first frame too.
    root = Path(os.environ["AIDES_PROBE_INPUT"])
    if (root.parent != Path(tempfile.gettempdir()).resolve() or root.resolve() != root
            or root.stat().st_mode & 0o077 or root.stat().st_uid != os.getuid()
            or (root / ".probe-ticket").read_text() != selector + ":" + os.environ["AIDES_PROBE_NONCE"]):
        raise SystemExit("Wrong private probe directory.")
    toolchain = Path("/Applications/Xcode.app/Contents/Developer")
    platform = toolchain / "Platforms/MacOSX.platform/Developer"
    helper = root / "swiftpm-testing-helper"
    with helper.open("xb") as local, (toolchain / "Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm"
                                      / helper.name).open("rb") as source:
        shutil.copyfileobj(source, local)
    helper.chmod(0o700)
    bundle = (repo / ".build/debug/AidesPackageTests.xctest/Contents/MacOS/AidesPackageTests").resolve(strict=True)
    if repo / ".build" not in bundle.parents:
        raise SystemExit("Invalid native test bundle.")
    # The native MLX library locates kernels beside the loaded Mach-O image
    # (dladdr), not necessarily beside Bundle.main. Leave the signed-off
    # build unchanged and colocate kernels in a per-run APFS clone.
    clone = root / "AidesPackageTests.xctest/Contents/MacOS" / bundle.name
    clone.parent.mkdir(parents=True)
    subprocess.run(["/bin/cp", "-c", bundle, clone], check=True)
    (clone.parent / "mlx.metallib").symlink_to(root / "mlx.metallib")
    os.execv(SANDBOX[0], [*SANDBOX, "/usr/bin/env",
             "DYLD_FRAMEWORK_PATH=" + str(platform / "Library/Frameworks"),
             "DYLD_LIBRARY_PATH=" + str(platform / "usr/lib"), str(helper), "--test-bundle-path",
             str(clone), "--skip-build", "--no-parallel", "--filter", selector, str(clone),
             "--testing-library", "swift-testing"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("repo", "source-repo", "lock", "mlx-dir", "mlx-metal"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--archive-revision", required=True)
    parser.add_argument("--mlx-window", type=int, choices=(16384, 32768), default=16384)
    parser.add_argument("--trial", choices=("ordinary", "team", "translate", "restricted", "pages", "documents"))
    parser.add_argument("--peer", action="store_true")
    parser.add_argument("--variant", default="original",
                        choices=("original", "values", "reverse", "lookup-stage", "documents-stage",
                                 "documents-input", "reverse-input"))
    parser.add_argument("--inspect", action="store_true")
    parser.add_argument("--compare-decoding", action="store_true",
                        help="Two synthetic first-frame generations only. Neither proposal will execute.")
    parser.add_argument("--direct-reply", action="store_true")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--prepare-probe", type=Path)
    mode.add_argument("--use-probe", type=Path)
    parser.add_argument("--probe-executor", type=Path)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    if args.compare_decoding and not (args.use_probe and args.peer and not args.inspect and not args.direct_reply
                                      and args.trial in ("ordinary", "documents")
                                      and args.variant in ("original", "values", "reverse")):
        parser.error("--compare-decoding is a separate paired synthetic first-frame diagnostic.")
    if args.variant != "original":
        expected = "ordinary" if args.variant in ("values", "lookup-stage") else "documents"
        if args.trial != expected or not args.peer or args.direct_reply or args.inspect:
            parser.error("Choose a paired trial matching this variant, without additional overrides.")
        args.inspect = args.variant == "lookup-stage"
    if args.direct_reply and not args.inspect:
        parser.error("--direct-reply is available only for independent --inspect diagnostics.")
    os.umask(0o077)
    os.environ.update(GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0",
                      AIDES_ENABLE_MLX="1", AIDES_ENABLE_SPARKLE="0",
                      HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    repo, revision = isolated_repo(args)
    if repo.parent.stat().st_mode & 0o077 or repo.parent.stat().st_uid != os.getuid():
        parser.error("Expected the archive under an owned private directory.")
    repos = args.source_repo.resolve(strict=True).parent
    if args.lock != repos / "with-aides-lock":
        parser.error("Use the absolute workspace lock.")
    VERIFY(args, repo, revision)
    if args.use_probe:
        if not args.trial or not args.out or args.probe_executor != repos / ".code4-08/mlx-exclusive.py":
            parser.error("Select one trial, an output file and the shared MLX slot.")
        system_temp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True)
        if Path(system_temp.strip()).resolve() != Path(tempfile.gettempdir()).resolve():
            parser.error("Use macOS's per-user TMPDIR when running a compiled probe.")
    else:
        if args.trial or args.out or args.probe_executor or args.inspect or args.peer:
            parser.error("Do not pass a trial or run options when preparing.")
        args.out = args.prepare_probe
    if (args.out.parent.stat().st_mode & 0o077 or args.out.parent.stat().st_uid != os.getuid()
            or args.out.is_symlink() or args.out.exists()):
        parser.error("Expected a new output in an owned private directory.")
    mlx = mlx_options(args, repo)
    process_env = {k: os.environ[k] for k in (
        "HOME", "PATH", "GIT_ALLOW_PROTOCOL", "GIT_NO_LAZY_FETCH", "GIT_TERMINAL_PROMPT",
        "AIDES_ENABLE_MLX", "AIDES_ENABLE_SPARKLE", "HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE")}
    process_env.update(TMPDIR=tempfile.gettempdir() + "/", LANG="en_US.UTF-8")
    probe = (HERE / "MLXContinuity.swift").read_text().replace(
        "// INCLUDE MLX FIXTURE", (HERE / "MLXFixture.swift").read_text())
    selector, body = compiled_probe.source(PROBE, probe, args.probe_revision, process_env)
    tests = repo / "Tests/AidesServerTests"
    target = tests / (PROBE + ".swift")
    with compiled_probe.exclusive(tests), tempfile.TemporaryDirectory(prefix="aides-mlx-turn-") as tmp:
        root = Path(tmp).resolve()
        with target.open("x") as out:
            created = os.fstat(out.fileno())
            out.write(body)
        try:
            tree = compiled_probe.sources(repo, args.probe_revision)
            if args.prepare_probe:
                subprocess.run([args.lock, "swift", "build", "--build-system", "native", "--build-tests",
                                "--disable-automatic-resolution", "-j", "4"], cwd=repo, env=process_env, check=True)
                if tree != compiled_probe.sources(repo, args.probe_revision):
                    raise SystemExit("Source changed during the build.")
            binary = compiled_probe.bundles(repo)
            stamp = f"{selector} {tree} {binary}\n"
            if args.prepare_probe:
                with args.out.open("x") as out:
                    out.write(stamp)
                return
            if args.use_probe.is_symlink() or args.use_probe.read_text() != stamp:
                raise SystemExit("Wrong receipt, sources or test bundle.")
            packages = subprocess.check_output([*SANDBOX, "node", HERE / "component-mirror.mjs", repos,
                                                root / "mirror"], env=process_env, text=True).splitlines()
            (root / "mlx.metallib").symlink_to(args.mlx_metal.resolve(strict=True))
            (root / "mlx.json").write_text(json.dumps(mlx))
            trial = dict(trial=args.trial, variant=args.variant, inspect=args.inspect, directReply=args.direct_reply, peer=args.peer,
                         compareDecoding=args.compare_decoding)
            (root / "trial.json").write_text(json.dumps(trial))
            nonce = secrets.token_hex(16)
            (root / ".probe-ticket").write_text(selector + ":" + nonce)
            home = root / "home"
            home.mkdir(mode=0o700)
            process_env.update(HOME=str(home), CFFIXED_USER_HOME=str(home),
                               AIDES_PROBE_INPUT=str(root), AIDES_PROBE_NONCE=nonce)
            subprocess.run([args.probe_executor, "mlx-continuity-" + args.trial, args.lock,
                            sys.executable, "-B", Path(__file__).resolve(), "_checked", selector,
                            args.probe_revision, tree, binary], cwd=repo, env=process_env, check=True)
            report = json.loads((root / "report.json").read_bytes())
            if report["variant"] != args.variant or report["trial"] != args.trial or report["window"] != args.mlx_window or report["peer"] != args.peer:
                raise SystemExit("Mismatched trial.")
            if bool(report.get("decoding")) != args.compare_decoding:
                raise SystemExit("Mismatched diagnostic mode.")
            if args.compare_decoding and (len(report["decoding"]) != 2 or report["calls"]
                                          or report["workers"] or report["receipts"]):
                raise SystemExit("Expected two non-executing samples.")
            with args.out.open("x") as out:
                json.dump(dict(base=revision, sourceDigest=tree, bundleDigest=binary, packages=packages,
                               modelRevision=mlx["revision"], inspect=args.inspect,
                               directReply=args.direct_reply, report=report),
                          out, ensure_ascii=False, sort_keys=True)
                out.write("\n")
            print(f"{args.trial}: {report['status']}, {len(report['calls'])} dispatched calls, "
                  f"{len(report['receipts'])} list receipts observed, {len(report['workers'])} workers, "
                  f"{report['elapsedMS']} ms")
        finally:
            if (target.is_file() and not target.is_symlink() and os.path.samestat(created, target.stat())
                    and target.read_text() == body):
                target.unlink()
            VERIFY(args, repo, revision)


if __name__ == "__main__":
    if len(sys.argv) == 6 and sys.argv[1] == "_checked":
        checked_test(*sys.argv[2:])
    else:
        main()
