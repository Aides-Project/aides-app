"""Offline, concurrent ChatGPT subscription handoff for synthetic Tasks and Notes.

Run with a private CPU DEBUG AidesServerTests.xctest clone and its executable SHA-256.
Each STEP line identifies one independent pending request. In a second terminal use
'answer STEP_DIRECTORY' (exact UTF-8 on stdin) or 'fail STEP_DIRECTORY'. Any order
is valid. --show-bodies also prints the corresponding HTTP JSON, never headers.
DIAGNOSTIC with a nonzero exit is not a verified model exchange. In particular,
grantRejected means the host refused the synthetic read-only authorization.
No alternative permissions or model will be tried.
"""
import argparse
from contextlib import contextmanager
from hashlib import sha256
from importlib import util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
spec = util.spec_from_file_location("home_research", HERE / "home-research.py")
home = util.module_from_spec(spec)
spec.loader.exec_module(home)
PREFIX = "aides-subagents-"
STEP = re.compile(r"step-([1-9][0-9]{0,2})-[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}")
LIMIT = 65_536
SANDBOX = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)"]


@contextmanager
def directory(path, parent=None):
    fd = os.open(path, home.READ | os.O_DIRECTORY, dir_fd=parent)
    try:
        home.check_private(os.fstat(fd), stat.S_IFDIR | 0o700)
        yield fd
    finally:
        os.close(fd)


def read_file(fd, name, limit=2 ** 20):
    with os.fdopen(os.open(name, home.READ, dir_fd=fd), "rb") as source:
        info = os.fstat(source.fileno())
        home.check_private(info, stat.S_IFREG | 0o600)
        data = source.read(limit + 1)
        if not 0 < len(data) <= limit or len(data) != info.st_size:
            raise SystemExit("Invalid exchange file size.")
        return data


def valid_text(data, limit=LIMIT):
    try:
        return 0 < len(data) <= limit and b"\0" not in data and bool(data.decode("utf-8").strip())
    except UnicodeError:
        return False


def submit(path, data=None):
    if (path.parent.parent != home.PRIVATE or not re.fullmatch(PREFIX + r"[a-zA-Z0-9_-]{8,64}", path.parent.name)
            or not STEP.fullmatch(path.name)):
        raise SystemExit("Use an absolute directory printed after STEP.")
    if data is not None and not valid_text(data):
        raise SystemExit("Expected 1 to 65536 nonblank UTF-8 bytes without NUL.")
    with directory(path.parent) as root, directory(path.name, root) as fd:
        def check_open():
            if ({"summary.json", "diagnostic.json", "cancel"}.intersection(os.listdir(root))
                    or {"response.txt", "failure.txt", "finished.txt"}.intersection(os.listdir(fd))):
                raise SystemExit("This request is closed.")
        check_open()
        read_file(fd, "request.json")
        # One persistent marker elects one writer across both answer and fail.
        os.mkdir("submitting", 0o700, dir_fd=fd)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        with os.fdopen(os.open("pending", flags, 0o600, dir_fd=fd), "wb") as out:
            out.write(b"fail" if data is None else data)
        check_open()
        name = "failure.txt" if data is None else "response.txt"
        os.rename("pending", name, src_dir_fd=fd, dst_dir_fd=fd)
    if data is not None:
        return sha256(data).hexdigest()


class Diagnostic(SystemExit):
    """Exit without a SUMMARY. Keep errors and raw model material out of diagnostics."""
    def __init__(self, kind, **fields):
        self.fields = dict(kind=kind, **fields)
        super().__init__(2)


def verify_frames(root, requests, frames, *, timed_out=False):
    if (not isinstance(frames, list) or len(frames) != len(requests)
            or not all(isinstance(row, dict) and isinstance(row.get("name"), str) for row in frames)
            or {row["name"] for row in frames} != set(requests)):
        raise SystemExit("Missing or duplicate frame in the host report.")
    if any(row.get("status") == "timeout" for row in frames) != timed_out:
        raise SystemExit("Unexpected operator timeout state.")
    for frame in frames:
        name = frame["name"]
        with directory(name, root) as fd:
            if (frame.get("requestSHA256") != requests[name]
                    or sha256(read_file(fd, "request.json")).hexdigest() != requests[name]):
                raise SystemExit("Incomplete or changed request.")
            status = home.read_file(fd, "finished.txt")
            if status not in (b"ok", b"failed", b"cancelled", b"timeout") or frame.get("status") != status.decode():
                raise SystemExit("Invalid frame status.")
            if status == b"ok":
                if sha256(home.read_file(fd, "response.txt")).hexdigest() != frame.get("responseSHA256"):
                    raise SystemExit("Response digest does not match the host receipt.")
            elif frame.get("responseSHA256") is not None or (
                    status == b"failed" and home.read_file(fd, "failure.txt") != b"fail"):
                raise SystemExit("Invalid failed or cancelled frame.")


def verified_summary(root, requests):
    summary = json.loads(read_file(root, "summary.json"))
    if not requests or not isinstance(summary, dict) or not summary.get("status"):
        raise SystemExit("Missing frames or status in the host report.")
    verify_frames(root, requests, summary.get("frames"))
    return summary


def verified_diagnostic(root, requests):
    # Never echo diagnostic.json. Only constrained enums, counts and flags may leave the session.
    row = json.loads(read_file(root, "diagnostic.json"))
    if not isinstance(row, dict) or type(row.get("dispatched")) is not int or row["dispatched"] != len(requests):
        raise SystemExit("Invalid diagnostic receipt.")
    kind = row.get("kind")
    verify_frames(root, requests, row.get("frames"), timed_out=kind == "operatorTimeout")
    if kind in ("grantRejected", "sourceConflict", "notAdmitted", "notClaimed"):
        if requests or set(row) != {"kind", "frames", "dispatched"}:
            raise SystemExit("Invalid admission receipt.")
        return Diagnostic(kind, dispatched=0)
    status, paired = row.get("status"), row.get("pairedReply")
    if (kind not in ("noFrameReply", "noFrameClarification", "noFrameStopped", "operatorTimeout")
            or status not in ("completed", "waiting", "waitingApproval", "failed", "cancelled")
            or type(paired) is not bool or paired != (status == "completed")
            or (kind != "operatorTimeout" and (requests or paired != (kind in ("noFrameReply", "noFrameClarification"))))):
        raise SystemExit("Invalid runtime receipt.")
    return Diagnostic(kind, dispatched=len(requests), status=status, pairedReply=paired)


def monitor(child, path, timeout, show_bodies):
    requests = {}
    deadline = time.monotonic() + timeout + 30
    with directory(path) as root:
        while True:
            exited = child.poll() is not None
            for name in sorted(os.listdir(root)):
                if name in requests or not STEP.fullmatch(name):
                    continue
                with directory(name, root) as fd:
                    if "request.json" not in os.listdir(fd):
                        continue  # Published atomically after progress.json.
                    body = read_file(fd, "request.json")
                    read_file(fd, "progress.json")
                requests[name] = sha256(body).hexdigest()
                print("STEP", path / name, flush=True)
                if show_bodies:
                    print("BODY", body.decode("utf-8"), flush=True)
                deadline = time.monotonic() + timeout + 30
            if exited:
                break
            if time.monotonic() > deadline:
                if requests:
                    raise Diagnostic("handoffTimeout")
                raise Diagnostic("hostTimeout" if "started.txt" in os.listdir(root) else "startupTimeout")
            time.sleep(0.05)
        files = os.listdir(root)
        if child.returncode or not {"summary.json", "diagnostic.json"}.intersection(files):
            raise Diagnostic("hostFailed" if requests or "started.txt" in files else "startupFailed")
        if "diagnostic.json" in files:
            if "summary.json" in files or home.read_file(root, "started.txt") != b"started":
                raise SystemExit("Conflicting or unbound reports.")
            raise verified_diagnostic(root, requests)
        return verified_summary(root, requests)


def command(binary):
    return [home.LOCK, *SANDBOX, "/usr/bin/env",
            "DYLD_FRAMEWORK_PATH=" + home.PLATFORM + "/Library/Frameworks",
            "DYLD_LIBRARY_PATH=" + home.PLATFORM + "/usr/lib", home.HELPER, "--test-bundle-path", binary,
            "--skip-build", "--no-parallel", "--filter", "SubagentExchange/handoff",
            binary, "--testing-library", "swift-testing"]


def run(args):
    try:
        binary = home.verified_binary(args.bundle, args.sha256)
    except (OSError, SystemExit) as error:
        if isinstance(error, SystemExit) and isinstance(error.code, int):
            raise
        raise Diagnostic("binaryInvalid") from None
    question = args.question.encode("utf-8")
    if not valid_text(question, 4096) or not 1 <= args.timeout <= 600:
        raise SystemExit("Supply 1 to 4096 bytes of synthetic text and a timeout of 1 to 600 seconds.")
    node = shutil.which("node")
    if not node:
        raise Diagnostic("nodeMissing")
    with tempfile.TemporaryDirectory(dir=home.PRIVATE, prefix=PREFIX) as tmp:
        root = Path(tmp)
        user = root / "home"
        user.mkdir(mode=0o700)
        mirror = root / "mirror"
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(user), CFFIXED_USER_HOME=str(user),
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0")
        try:
            subprocess.run([*SANDBOX, node, HERE / "component-mirror.mjs", args.repos.resolve(strict=True), mirror],
                           cwd=home.REPO, env=env, check=True, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        except subprocess.TimeoutExpired:
            raise Diagnostic("mirrorTimeout") from None
        except (OSError, subprocess.CalledProcessError):
            raise Diagnostic("mirrorFailed") from None
        with os.fdopen(os.open(root / "question.txt", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as out:
            out.write(question)
        env.update(AIDES_REAL_COMPONENTS=str(mirror), AIDES_SUBAGENT_HANDOFF="synthetic",
                   AIDES_SUBAGENT_ROOT=tmp, AIDES_SUBAGENT_TIMEOUT=str(args.timeout),
                   AIDES_SUBAGENT_GRANTS=args.grants, AIDES_SUBAGENT_SOLO="1" if args.solo else "0")
        try:
            child = subprocess.Popen(command(binary), cwd=home.REPO, env=env, start_new_session=True,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError:
            raise Diagnostic("startupFailed") from None
        try:
            summary = monitor(child, root, args.timeout, args.show_bodies)
        finally:
            if child.poll() is None:
                (root / "cancel").touch(mode=0o600)
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.terminate()  # The lock wrapper forwards termination before restoring the lock file.
                    child.wait()
        if summary.get("grants") != args.grants or summary.get("solo") is not args.solo:
            raise SystemExit("The reported selection differs from this run.")
        print("SUMMARY", json.dumps(dict(summary, binarySHA256=args.sha256), sort_keys=True), flush=True)


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = cli.add_subparsers(dest="cmd", required=True)
    runner = actions.add_parser("run")
    runner.add_argument("--bundle", type=Path, required=True)
    runner.add_argument("--sha256", required=True)
    runner.add_argument("--question", required=True)
    runner.add_argument("--grants", choices=["both", "tasks", "notes", "none"], default="both")
    runner.add_argument("--solo", action="store_true")
    runner.add_argument("--timeout", type=int, default=300)
    runner.add_argument("--repos", type=Path, default=Path(home.LOCK).parent)
    runner.add_argument("--show-bodies", action="store_true")
    for action in ("answer", "fail"):
        actions.add_parser(action).add_argument("step", type=Path)
    args = cli.parse_args()
    if args.cmd == "run":
        try:
            run(args)
        except Diagnostic as outcome:
            fields = dict(outcome.fields, grants=args.grants, solo=args.solo, authorization="synthetic")
            if fields["kind"] != "binaryInvalid":
                fields["binarySHA256"] = args.sha256
            print("DIAGNOSTIC", json.dumps(fields, sort_keys=True), flush=True)
            raise
    elif args.cmd == "fail":
        submit(args.step)
    else:
        print("RESPONSE_SHA256", submit(args.step, sys.stdin.buffer.read(LIMIT + 1)))


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise SystemExit("Offline handoff failed. Check private files and receipt integrity.") from None
