"""One offline reply for a fixed Home research question, macOS CPU DEBUG only.

In the isolated checkout, with a verified clone in a private (0700) directory:
  python3 -B scripts/continuity-eval/home-research.py run --bundle /private/tmp/.../AidesServerTests.xctest --sha256 HEX [--comparison]
Read the one BODY line (actual HTTP JSON, no headers). In a second terminal:
  python3 -B scripts/continuity-eval/home-research.py answer STEP_DIRECTORY < synthetic-reply.txt
The input is 1..16384 bytes of plain UTF-8, including any trailing newline.
The session is temporary. Retain stdout for the request and verified receipt.
Neither command contacts a model. Only the answer command reads standard input.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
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

REPO = Path(__file__).resolve().parents[2]
LOCK = "/Users/yijiang/Desktop/aides/with-aides-lock"
DEVELOPER = "/Applications/Xcode.app/Contents/Developer"
PLATFORM = DEVELOPER + "/Platforms/MacOSX.platform/Developer"
HELPER = DEVELOPER + "/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
PRIVATE = Path("/private/tmp")
PREFIX = "aides-home-research-"
LIMIT = 16_384
READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def check_private(info, mode):
    if (info.st_uid != os.getuid() or info.st_mode != mode or
            stat.S_ISREG(mode) and info.st_nlink != 1):
        raise SystemExit("Expected an owned, private, non-linked exchange.")


@contextmanager
def session(path):
    if path.parent != PRIVATE or not re.fullmatch(PREFIX + r"[a-zA-Z0-9_-]{8,64}", path.name):
        raise SystemExit("Use the absolute directory printed after STEP.")
    fd = os.open(path, READ | os.O_DIRECTORY)
    try:
        check_private(os.fstat(fd), stat.S_IFDIR | 0o700)
        yield fd
    finally:
        os.close(fd)


def read_file(fd, name):
    with os.fdopen(os.open(name, READ, dir_fd=fd), "rb") as source:
        info = os.fstat(source.fileno())
        check_private(info, stat.S_IFREG | 0o600)
        data = source.read(65_537)
        if not 0 < len(data) <= 65_536 or len(data) != info.st_size:
            raise SystemExit("Invalid exchange file size.")
        return data


def answer(path, data):
    try:
        valid = 0 < len(data) <= LIMIT and b"\0" not in data and data.decode("utf-8").strip()
    except UnicodeError:
        valid = False
    if not valid:
        raise SystemExit("Expected 1 to 16384 nonblank UTF-8 bytes without NUL.")
    with session(path) as fd:
        read_file(fd, "request.json")
        if {"response.txt", "summary.json", "cancel"}.intersection(os.listdir(fd)):
            raise SystemExit("This session is already closed.")
        # One writer wins, even if two operators respond at once. The marker
        # survives publication. An interrupted write cannot turn into a retry.
        os.mkdir("submitting", 0o700, dir_fd=fd)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open("pending", flags, 0o600, dir_fd=fd), "wb") as out:
            out.write(data)
        os.rename("pending", "response.txt", src_dir_fd=fd, dst_dir_fd=fd)
    return sha256(data).hexdigest()


def verified_binary(bundle, expected):
    if (not bundle.is_absolute() or bundle.name != "AidesServerTests.xctest" or
            bundle.resolve(strict=True) != bundle or not re.fullmatch(r"[0-9a-f]{64}", expected)):
        raise SystemExit("Supply a private AidesServerTests.xctest clone and the executable SHA-256.")
    check_private(bundle.parent.lstat(), stat.S_IFDIR | 0o700)
    binary = bundle / "Contents/MacOS/AidesServerTests"
    for path in (bundle, bundle / "Contents", binary.parent, binary):
        info = path.lstat()
        shape = (stat.S_ISREG(info.st_mode) and info.st_nlink == 1) if path == binary else stat.S_ISDIR(info.st_mode)
        if not shape or info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise SystemExit("Unsafe test bundle or executable.")
    digest = sha256()
    with binary.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if not os.access(binary, os.X_OK) or digest.hexdigest() != expected:
        raise SystemExit("Executable missing or SHA-256 does not match.")
    return str(binary)


def command(binary):
    return [LOCK, "/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)",
            "/usr/bin/env", "DYLD_FRAMEWORK_PATH=" + PLATFORM + "/Library/Frameworks",
            "DYLD_LIBRARY_PATH=" + PLATFORM + "/usr/lib", HELPER, "--test-bundle-path", binary,
            "--skip-build", "--no-parallel", "--filter", "HomeResearchReceiverTests/offlineResearchHandoff",
            binary, "--testing-library", "swift-testing"]


def wait_for_step(child, root, timeout):
    request = None
    deadline = time.monotonic() + timeout + 30
    while child.poll() is None:
        if time.monotonic() > deadline:
            raise SystemExit("Offline handoff timed out.")
        if request is None and (root / "request.json").exists():
            with session(root) as fd:
                request = read_file(fd, "request.json")
            print("STEP", root, flush=True)
            print("BODY", request.decode("utf-8"), flush=True)
        time.sleep(0.1)
    if child.returncode or not request or not (root / "summary.json").exists():
        raise SystemExit("No verified report. Check the CPU DEBUG clone, timeout and reply format.")
    with session(root) as fd:
        summary = json.loads(read_file(fd, "summary.json"))
    if (summary.get("requestSHA256") != sha256(request).hexdigest() or summary.get("calls") != 1 or
            summary.get("status") != "completed" or summary.get("reopenedSameTask") is not True):
        raise SystemExit("Invalid task or receipt.")
    return summary


def run(args):
    binary = verified_binary(args.bundle, args.sha256)
    if not 1 <= args.timeout <= 600:
        raise SystemExit("Use a timeout of 1 to 600 seconds.")
    with tempfile.TemporaryDirectory(dir=PRIVATE, prefix=PREFIX) as tmp:
        root = Path(tmp)
        home = root / "home"
        home.mkdir(mode=0o700)
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   AIDES_RESEARCH_HANDOFF="synthetic", AIDES_RESEARCH_SESSION=tmp,
                   AIDES_RESEARCH_CASE="comparison" if args.comparison else "single",
                   AIDES_RESEARCH_TIMEOUT=str(args.timeout), GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="file")
        child = subprocess.Popen(command(binary), cwd=REPO, env=env, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            summary = wait_for_step(child, root, args.timeout)
        finally:
            if child.poll() is None:
                try:
                    with (root / "cancel").open("xb"):
                        pass
                except FileExistsError:
                    pass
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.terminate()  # The lock wrapper forwards SIGTERM before restoring Package.resolved.
                    child.wait()
        if summary.get("sources") != (2 if args.comparison else 0):
            raise SystemExit("The requested and approved source counts differ.")
        print("SUMMARY", json.dumps(dict(summary, binarySHA256=args.sha256), sort_keys=True), flush=True)


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = cli.add_subparsers(dest="cmd", required=True)
    runner = actions.add_parser("run")
    runner.add_argument("--bundle", type=Path, required=True)
    runner.add_argument("--sha256", required=True)
    runner.add_argument("--comparison", action="store_true")
    runner.add_argument("--timeout", type=int, default=300)
    actions.add_parser("answer").add_argument("step", type=Path)
    args = cli.parse_args()
    if args.cmd == "answer":
        digest = answer(args.step, sys.stdin.buffer.read(LIMIT + 1))
        print("RESPONSE_SHA256", digest)
    else:
        run(args)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit("Offline handoff failed: " + str(error)) from None
