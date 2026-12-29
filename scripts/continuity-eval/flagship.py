"""Local relay for the fixed, signed Tasks/Notes subscription fixture. macOS DEBUG only."""
import argparse
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PRIVATE = Path("/private/tmp")
SANDBOX = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)"]


def private(path, mode):
    info = path.lstat()
    if (info.st_uid != os.getuid() or info.st_mode != mode or path != path.resolve()
            or stat.S_ISREG(mode) and info.st_nlink != 1):
        raise SystemExit("Expected private, local, non-redirected exchange.")
    return path


def step_dir(path):
    if (path.parent.parent != PRIVATE or not path.parent.name.startswith("aides-flagship-session-")
            or not re.fullmatch(r"step-[1-4]-(lookup|reply)-[0-9A-F-]{36}", path.name)):
        raise SystemExit("Expected the currently advertised absolute step directory.")
    private(path.parent, stat.S_IFDIR | 0o700)
    private(path, stat.S_IFDIR | 0o700)
    private(path / "request.json", stat.S_IFREG | 0o600)
    return path


def answer(path):
    step_dir(path)
    data = sys.stdin.buffer.read(16385)
    try:
        if not 0 < len(data) <= 16384 or not data.decode("utf-8").strip():
            raise SystemExit("Expected 1 to 16384 nonblank UTF-8 bytes.")
    except UnicodeError:
        raise SystemExit("Expected UTF-8.") from None
    # An exclusive directory elects one writer. The reader sees a complete file only.
    step_dir(path)
    folder = path / "submitting"
    folder.mkdir(mode=0o700)
    pending = folder / "response"
    # Imported callers do not necessarily run main()'s private umask.
    fd = os.open(pending, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
    pending.rename(path / "response.txt")


def fingerprint(scratch):
    from compiled_probe import digest
    binary = (scratch / "debug").resolve(strict=True)
    tests = sorted(binary.glob("*.xctest/Contents/MacOS/*"))
    if not tests or scratch not in binary.parents or (binary / "Modules/MLX.swiftmodule").exists():
        raise SystemExit("Missing CPU-only SwiftPM test bundle.")
    return digest(REPO, [REPO / name for name in
                         ("Package.swift", "Package.resolved", "Sources", "Tests", "Vendor")]) + " " + digest(scratch, tests)


# Only under with-aides-lock, in an isolated checkout. Initializing the unused MLX
# submodule pin otherwise attempts HTTPS even when MLX is disabled.
CPU = [sys.executable, "-B", "-c", """
import os, sys, json
from pathlib import Path
p = Path("Package.resolved")
pins = json.loads(p.read_bytes())
pins["pins"] = [item for item in pins["pins"] if item["identity"] != "mlx-swift"]
p.write_text(json.dumps(pins))
os.execvp("swift", ["swift"] + sys.argv[1:])
"""]


def build(scratch, env, lock):
    manifest = [REPO / name for name in ("Package.swift", "Package.resolved")]
    original = [file.read_bytes() for file in manifest]
    subprocess.run([lock, *CPU, "build", "--build-tests", "--skip-update", "--build-system", "native",
                    "--scratch-path", scratch, "-j", "3"], env=env, cwd=REPO, check=True)
    if original != [file.read_bytes() for file in manifest]:
        raise SystemExit("Package bytes changed during preparation.")
    receipt = scratch / "flagship.receipt"
    if receipt.exists() or receipt.is_symlink():
        private(receipt, stat.S_IFREG | 0o600)
        receipt.unlink()
    with receipt.open("x") as out:
        out.write(fingerprint(scratch))
    print("CPU bundle ready.", flush=True)


def run(args, scratch, env, lock):
    receipt = scratch / "flagship.receipt"
    if private(receipt, stat.S_IFREG | 0o600).read_text() != fingerprint(scratch):
        raise SystemExit("Source or test binary changed. Prepare again.")
    with tempfile.TemporaryDirectory(dir=PRIVATE, prefix="aides-flagship-session-") as tmp:
        root = private(Path(tmp), stat.S_IFDIR | 0o700)
        mirror = root / "mirror"
        env.update(TMPDIR=tmp + "/", AIDES_REAL_COMPONENTS=str(mirror))
        subprocess.run([*SANDBOX, "node", HERE / "component-mirror.mjs", args.repos, mirror], env=env,
                       cwd=REPO, check=True, stdout=subprocess.DEVNULL)
        # One OS network-denying sandbox encloses SwiftPM and its child. macOS
        # cannot install the nested SwiftPM manifest sandbox in that process.
        cmd = [lock, *SANDBOX, *CPU, "test", "--build-system", "native", "--disable-sandbox",
               "--skip-build", "--skip-update", "--scratch-path", scratch,
               "--no-parallel", "--filter"]
        if args.cmd == "matrix":
            env["AIDES_FLAGSHIP_MATRIX"] = "synthetic"
            tests = "FlagshipSingleControls|FlagshipControls|FollowUpCloudTests"
            trial = subprocess.run([*cmd, tests], cwd=REPO, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            lines = trial.stdout.splitlines()
            groups = [[line for line in lines if line.startswith(prefix)]
                      for prefix in (b"FlagshipCPU ", b"FlagshipScope ", b"FlagshipAfter ")]
            if trial.returncode or [len(g) for g in groups] != [34, 12, 2]:
                raise SystemExit("Control matrix failed or incomplete.")
            print("Fixed controls passed", len(groups[0]), flush=True)
            for row in groups[1] + groups[2]:
                sys.stdout.buffer.write(row + b"\n")
            return
        if args.cmd == "controls":
            fixed = subprocess.run([*cmd, "FlagshipControls"], cwd=REPO, env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            rows = [line for line in fixed.stdout.splitlines() if line.startswith(b"FlagshipCPU ")]
            if fixed.returncode or len(rows) != 34:
                raise SystemExit("CPU controls failed or incomplete.")
            for row in rows:
                sys.stdout.buffer.write(row + b"\n")
            return
        if args.cmd == "single":
            # This is the only user-supplied file. It cannot provide a package,
            # an approval token, a menu, responses or a script.
            with (root / "case.json").open("x", encoding="utf-8") as out:
                json.dump(args.single, out, ensure_ascii=False, separators=(",", ":"))
            env.update(AIDES_FLAGSHIP="synthetic", AIDES_FLAGSHIP_ROOT=tmp,
                       AIDES_FLAGSHIP_SINGLE="synthetic", AIDES_FLAGSHIP_SCOPE="connector",
                       AIDES_FLAGSHIP_PACKAGE="tasks", AIDES_FLAGSHIP_QUESTION="unrestricted")
        else:
            env.update(AIDES_FLAGSHIP="synthetic", AIDES_FLAGSHIP_ROOT=tmp,
                       AIDES_FLAGSHIP_SCOPE=("other-connector" if args.other_connector else
                                             "connector" if args.connector_only else "skill"),
                       AIDES_FLAGSHIP_QUESTION=args.question, AIDES_FLAGSHIP_PACKAGE=args.package)
        cmd.append("FlagshipHandoff/handoff")
        # Keep terminal interrupts in the relay. SwiftPM does not always forward
        # termination to its test helper. Let the helper unwind before deleting the session.
        child = subprocess.Popen(cmd, cwd=REPO, env=env, start_new_session=True,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        seen = set()
        try:
            while child.poll() is None:
                for request in root.glob("step-*/request.json"):
                    if request.parent not in seen:
                        try:
                            path = step_dir(request.parent)
                        except FileNotFoundError:
                            continue
                        seen.add(path)
                        print("STEP", path, flush=True)
                time.sleep(0.1)
        finally:
            if child.poll() is None:
                (root / "cancel").touch(exist_ok=False)
                try:
                    child.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    # Only the isolated process group launched above, including the
                    # project wrapper that must restore the dependency lock.
                    try:
                        os.killpg(child.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    child.wait()
        result = root / "summary.json"
        if result.exists():
            report = json.loads(private(result, stat.S_IFREG | 0o600).read_bytes())
            if args.cmd == "single":
                from flagship_single import present
                report = present(report, args.single)
            print("SUMMARY", json.dumps(report, separators=(",", ":"), sort_keys=True), flush=True)
        if child.returncode or not result.exists() or not seen or report["result"]["interrupted"]:
            raise SystemExit("No completed transport. Check the CPU fixture and handoff.")


def main():
    import compiled_probe
    from run import isolated_repo
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="cmd", required=True)
    actions.add_parser("answer").add_argument("step", type=Path)
    for action in ("prepare", "controls", "run", "single", "matrix"):
        p = actions.add_parser(action)
        p.add_argument("--repos", type=Path, required=True)
        p.add_argument("--scratch", type=Path, required=True)
        p.add_argument("--archive-revision")
        if action == "single":
            p.add_argument("--test-dir", type=Path, required=True)
            p.add_argument("--case", required=True)
        if action == "run":
            scope = p.add_mutually_exclusive_group()
            scope.add_argument("--connector-only", action="store_true")
            scope.add_argument("--other-connector", action="store_true",
                               help="Keep the requested Skill but approve only the other table's connector.")
            p.add_argument("package", choices=["tasks", "notes"])
            p.add_argument("question", choices=["named", "perPage", "capped", "directName", "directPages", "directCap", "unrestricted", "withheld"])
    args = parser.parse_args()
    if args.cmd == "run" and args.other_connector and args.question == "withheld":
        parser.error("The withheld question cannot grant any connector.")
    if args.cmd == "answer":
        answer(args.step)
        return
    if args.cmd == "single":
        from flagship_single import load_one
        args.single = load_one(args.test_dir, args.case)
    args.repo = REPO
    isolated_repo(args)
    scratch = args.scratch
    if PRIVATE not in scratch.parents:
        raise SystemExit("Use a dedicated 0700 scratch directory in /private/tmp.")
    if args.cmd == "prepare":
        scratch.mkdir(mode=0o700, exist_ok=True)
    private(scratch, stat.S_IFDIR | 0o700)
    lock = args.repos.resolve(strict=True) / "with-aides-lock"
    env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "TMPDIR", "DEVELOPER_DIR", "LANG",
                                                "SWIFTPM_MODULECACHE_OVERRIDE", "CLANG_MODULE_CACHE_PATH") if k in os.environ}
    env.update(AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0", GIT_NO_LAZY_FETCH="1",
               GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="file", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    with compiled_probe.exclusive(REPO / "Tests/AidesServerTests"):
        if args.cmd == "prepare":
            build(scratch, env, lock)
        else:
            run(args, scratch, env, lock)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    main()
