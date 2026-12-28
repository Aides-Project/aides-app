"""Optional split build and checked execution of a synthetic SwiftPM probe."""
from contextlib import contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
from types import SimpleNamespace


@contextmanager
def exclusive(directory):
    # Different selectors still share one SwiftPM test bundle.
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Another synthetic probe owns this checkout.") from None
        if any(directory.glob("Offline*Probe.swift")) or any(directory.glob("OfflineContinuityExport.swift")):
            raise SystemExit("A prior synthetic test file remains. Check its owner before continuing.")
        yield
    finally:
        os.close(fd)


def options(parser):
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--compiled-probe", action="store_true", help="Build before acquiring the optional model slot")
    mode.add_argument("--prepare-probe", type=Path, help="Build only and write a new test-bundle receipt")
    mode.add_argument("--use-probe", type=Path, help="Require this matching receipt and skip compilation")
    parser.add_argument("--probe-executor", type=Path, help="Absolute executable taking a label and command argv")
    parser.add_argument("--probe-label", help="Experiment label for the model slot")


def enabled(args):
    active = getattr(args, "compiled_probe", False) or getattr(args, "use_probe", None)
    if getattr(args, "probe_executor", None):
        if not active or not args.probe_executor.is_absolute() or not args.probe_executor.is_file():
            raise SystemExit("Use an absolute model-slot executable with --compiled-probe or --use-probe.")
        if args.probe_label and not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}", args.probe_label):
            raise SystemExit("Use a short alphanumeric experiment label.")
    elif getattr(args, "probe_label", None):
        raise SystemExit("--probe-label requires --probe-executor.")
    return active or getattr(args, "prepare_probe", None)


# Both the outer XCTest launcher and the offline MLX child must see the
# current run's private directory. Never compile in a batch path or payload.
DIRECTORY = r"""
private func checkedProbeDirectory() throws -> String {
    let env = ProcessInfo.processInfo.environment
    let path = try #require(env["AIDES_PROBE_INPUT"])
    let nonce = try #require(env["AIDES_PROBE_NONCE"])
    let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let ticket = root.appending(path: ".probe-ticket")
    guard path.hasPrefix("/"), root.deletingLastPathComponent().path == temporary.path,
          nonce.count == 32, nonce.allSatisfy(\.isHexDigit),
          try String(contentsOf: ticket, encoding: .utf8) == "PROBE_SELECTOR:" + nonce else {
        throw StorageError("Stale or mismatched synthetic probe input.")
    }
    return path
}
"""


def source(probe, src, revision, env):
    flags = [env.get(k, "") for k in ("AIDES_ENABLE_MLX", "AIDES_ENABLE_SPARKLE", "DEVELOPER_DIR", "SDKROOT")]
    stamp = hashlib.sha256(repr((revision, probe, src, DIRECTORY, flags)).encode()).hexdigest()
    selector = probe + "_" + stamp[:24]
    body = src.replace(probe, selector).replace("__SYNTHETIC_DIRECTORY__", "try checkedProbeDirectory()")
    return selector, body + DIRECTORY.replace("PROBE_SELECTOR", selector)


def digest(repo, roots):
    result = hashlib.sha256(str(repo).encode())
    for root in roots:
        if not root.exists() or root.resolve() != root:
            raise SystemExit("Missing or redirected probe input: " + str(root))
        for path in sorted(root.rglob("*")) if root.is_dir() else [root]:
            if path.is_symlink():
                raise SystemExit("Redirected probe input: " + str(path))
            if not path.is_dir():
                if not path.is_file():
                    raise SystemExit("Expected a regular file: " + str(path))
                result.update(str(path.relative_to(repo)).encode() + b"\0")
                file = hashlib.sha256()
                with path.open("rb") as stream:
                    for part in iter(lambda: stream.read(1 << 20), b""):
                        file.update(part)
                result.update(file.digest())
    return result.hexdigest()


def sources(repo, revision):
    from run import isolated_repo
    kind, sha = revision.split(":")
    if isolated_repo(SimpleNamespace(repo=repo, archive_revision=sha if kind == "archive" else None)) != (repo, sha):
        raise SystemExit("The test checkout changed revision.")
    return digest(repo, [repo / name for name in ("Package.swift", "Package.resolved", "Sources", "Tests", "Vendor")])


def bundles(repo):
    # SwiftPM's debug alias points into the active architecture directory.
    debug = (repo / ".build/debug").resolve(strict=True)
    tests = sorted(debug.glob("*.xctest/Contents/MacOS/*"))
    if repo / ".build" not in debug.parents or not tests:
        raise SystemExit("Missing local SwiftPM macOS test bundle. Prepare the probe again.")
    return digest(repo, tests)


def execute(args, repo, root, lock, env, selector, revision):
    if root.is_symlink() or root.resolve().parent != Path(tempfile.gettempdir()).resolve() or root.stat().st_mode & 0o077:
        raise SystemExit("Expected a private temporary probe directory.")
    if args.prepare_probe and args.prepare_probe.resolve() in {
            path.resolve() for path in (args.out, getattr(args, "finals", None)) if path}:
        raise SystemExit("Use a separate new path for the test-bundle receipt.")
    tree = sources(repo, revision)
    if not args.use_probe:
        subprocess.run([lock, "swift", "build", "--build-tests", "--disable-automatic-resolution", "-j", "2"],
                       cwd=repo, check=True, env=env)
        if tree != sources(repo, revision):
            raise SystemExit("Package changed while building the probe.")
    binary = bundles(repo)
    receipt = f"{selector} {tree} {binary}\n"
    if args.prepare_probe:
        with args.prepare_probe.open("x") as out:
            out.write(receipt)
        print("Probe built without inference:", selector)
        return
    if args.use_probe and (args.use_probe.is_symlink() or not args.use_probe.is_file()
                           or args.use_probe.read_text() != receipt):
        raise SystemExit("Probe, source or test bundle changed. Prepare the probe again.")
    nonce = secrets.token_hex(16)
    with (root / ".probe-ticket").open("x") as out:
        out.write(selector + ":" + nonce)
    env.update(AIDES_PROBE_INPUT=str(root.resolve()), AIDES_PROBE_NONCE=nonce)
    command = [lock, sys.executable, "-B", Path(__file__).resolve(), selector, revision, tree, binary]
    if args.probe_executor:
        command = [args.probe_executor, args.probe_label or selector, *command]
    subprocess.run(command, cwd=repo, check=True, env=env)


if __name__ == "__main__":
    # Recheck after both waits, under with-aides-lock, then inherit its
    # working directory, environment and signal handling for swift test.
    selector, revision, tree, binary = sys.argv[1:]
    repo = Path.cwd().resolve()
    if (not re.fullmatch(r"Offline\w+_[0-9a-f]{24}", selector)
            or tree != sources(repo, revision) or binary != bundles(repo)):
        raise SystemExit("Package or test bundle replaced while waiting for the model slot.")
    os.execvp("swift", ["swift", "test", "--skip-build", "--disable-automatic-resolution",
                       "--no-parallel", "--filter", selector])
