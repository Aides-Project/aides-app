#!/usr/bin/env python3
"""Offline DEBUG receiver for the single fixed colour exercise. Runs a real PTY."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import tempfile

from dialogue_probe import cpu_runner, read, unique_keys


def server_digest(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
                or info.st_mode & 0o022 or not os.access(path, os.X_OK)):
            raise SystemExit("Expected an owned executable AidesServer beside the test bundle.")
        value = sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
        return value.hexdigest()


def run(args, cpu):
    binary = cpu.verified_binary(args.bundle, args.sha256)
    if server_digest(args.bundle.parent / "AidesServer") != args.server_sha256:
        raise SystemExit("Wrong AidesServer SHA-256.")
    command = cpu.command(binary)
    command[command.index("--filter") + 1] = "AgentTerminalFrameTests/fixedFrames"
    args.out.mkdir(mode=0o700)
    cpu.check_private(args.out.lstat(), stat.S_IFDIR | 0o700)
    with tempfile.TemporaryDirectory(prefix="aides-colour-", dir=cpu.PRIVATE) as tmp:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=tmp, CFFIXED_USER_HOME=tmp,
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1",
                   AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   AIDES_FIXED_PTY="colour-v1", AIDES_FIXED_PTY_DIRECTORY=str(args.out),
                   AIDES_FIXED_PTY_TEST_HASH=args.sha256, AIDES_FIXED_PTY_SERVER_HASH=args.server_sha256)
        child = subprocess.Popen(command, cwd=cpu.REPO, env=env, start_new_session=True, stdin=subprocess.DEVNULL)
        try:
            if child.wait() != 0:
                raise SystemExit("The fixed PTY receiver failed.")
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait()
    result = json.loads(read(args.out / "result.json", 262144), object_pairs_hook=unique_keys)
    frames, responses = result["frames"], result["responses"]
    if not frames or len(frames) != len(responses):
        raise SystemExit("Missing request or response. Inspect the private result.")
    for i, (req, res) in enumerate(zip(frames, responses)):
        body = read(args.out / f"{i:02d}.request.json", 2 * 1024 * 1024)
        reply = json.loads(read(args.out / f"{i:02d}.proposal.json", 131072), object_pairs_hook=unique_keys)
        if sha256(body).hexdigest() != req or reply["requestSHA256"] != req or sha256(reply["text"].encode()).hexdigest() != res:
            raise SystemExit("A frame changed during the handoff.")
    summary = {k: result[k] for k in ("status", "confirmed", "closed", "stoppedByGuard", "received", "delivered")}
    summary.update(frames=len(frames), actions=[row["action"] for row in result["receipts"]])
    print(json.dumps(summary, sort_keys=True))
    if not (result["status"] == "completed" and result["closed"] and result["confirmed"]
            and not result["stoppedByGuard"] and result["received"] == result["calls"] == len(frames)
            and result["delivered"] == len(frames) - 1 == len(result["receipts"])):
        raise SystemExit(1)


def respond(args, cpu):
    cpu.check_private(args.out.lstat(), stat.S_IFDIR | 0o700)
    if (args.out / "result.json").exists():
        raise SystemExit("The trial is closed.")
    req = read(args.out / f"{args.step:02d}.request.json", 2 * 1024 * 1024)
    if args.request_sha256 != sha256(req).hexdigest():
        raise SystemExit("Request does not match the supplied digest.")
    text = read(args.response_file, 32768).decode("utf-8")
    obj = json.loads(text, object_pairs_hook=unique_keys)
    items = obj.get("output") if isinstance(obj, dict) else None
    if (not isinstance(items, list) or len(items) != 1 or not isinstance(items[0], dict)
            or obj.get("status") != "completed" or items[0].get("status") != "completed"
            or items[0].get("type") not in ("function_call", "message")):
        raise SystemExit("Provide a full completed Responses body containing exactly one completed call or message.")
    # Publish complete bytes once. No argument extraction, command flag or scripted text mode.
    envelope = dict(requestSHA256=args.request_sha256, text=text, inputTokens=0, outputTokens=0)
    with tempfile.NamedTemporaryFile(dir=args.out) as stream:
        stream.write(json.dumps(envelope, ensure_ascii=False).encode())
        stream.flush()
        os.link(stream.name, args.out / f"{args.step:02d}.proposal.json")


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    start = modes.add_parser("run")
    start.set_defaults(action=run)
    start.add_argument("--confirm-fixed-pty", required=True, action="store_true")
    start.add_argument("--bundle", type=Path, required=True)
    start.add_argument("--sha256", required=True)
    start.add_argument("--server-sha256", required=True)
    handoff = modes.add_parser("respond")
    handoff.set_defaults(action=respond)
    handoff.add_argument("--step", type=int, choices=range(7), required=True)
    handoff.add_argument("--request-sha256", required=True)
    handoff.add_argument("--response-file", type=Path, required=True)
    for mode in (start, handoff):
        mode.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    cpu = cpu_runner()
    if args.out.parent != cpu.PRIVATE or not re.fullmatch(r"aides-fixed-pty-[a-zA-Z0-9_-]{8,64}", args.out.name):
        raise SystemExit("Use /private/tmp/aides-fixed-pty- followed by 8 to 64 letters, digits, underscores or dashes.")
    args.action(args, cpu)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        raise SystemExit("Invalid or missing private receiver file.") from None
