#!/usr/bin/env python3
"""Drive a single, offline, synthetic, host-encoded conversation. No provider client."""
import argparse
from hashlib import sha256
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import tempfile


def cpu_runner():
    path = Path(__file__).with_name("home-research.py")
    spec = importlib.util.spec_from_file_location("receiver", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > limit:
            raise SystemExit("Use a small owned synthetic file.")
        value = stream.read(limit + 1)
        if len(value) > limit:
            raise SystemExit("Oversized file.")
        return value


def drive(args):
    cpu = cpu_runner()
    binary = cpu.verified_binary(args.bundle, args.sha256)
    command = cpu.command(binary)
    command[command.index("--filter") + 1] = "DialogueProbeTests/replay"
    data = read(args.case, 16 * 1024 * 1024)
    story = json.loads(data)
    if story.get("grant", {}).get("version") not in {"synthetic-chat-v1","synthetic-chat-v2","synthetic-chat-v3","synthetic-chat-v4","synthetic-chat-v4-local","synthetic-chat-v5","synthetic-chat-v5-local"}:
        raise SystemExit("Explicit versioned synthetic chat scope required.")
    args.out.mkdir(mode=0o700)
    with (args.out / "story.json").open("xb") as stream:
        stream.write(data)
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME") if k in os.environ}
    env.update(AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file",
               AIDES_DIALOGUE_PROBE="synthetic", AIDES_DIALOGUE_DIR=str(args.out.resolve(strict=True)))
    # Same package lock, deny-network sandbox and Swift Testing runner as the Home receiver.
    subprocess.run(command, check=True, env=env, cwd=cpu.REPO)
    result = json.loads(read(args.out / "result.json", 256 * 1024))
    print(json.dumps({"stage": result["stage"], "stopped": result.get("stopped"),
                      "frames": len(result["frames"])}, sort_keys=True))


def respond(args):
    cpu_runner().check_private(args.out.lstat(), stat.S_IFDIR | 0o700)
    if (args.out / "result.json").exists():
        raise SystemExit("This trial has ended.")
    prefix = "sender" if args.step == "sender" else f"{int(args.step):02d}"
    request = read(args.out / (prefix + ".request.json"), 2 * 1024 * 1024)
    json.loads(request)
    digest = sha256(request).hexdigest()
    if digest != args.request_sha256:
        raise SystemExit("Request changed.")
    text = read(args.text_file, 32768).decode("utf-8")
    if not text.strip() or not all(0 <= x <= 1_000_000 for x in (args.input_tokens, args.output_tokens)):
        raise SystemExit("Expected model text and nonnegative usage.")
    proposal = {"requestSHA256": digest, "text": text, "inputTokens": args.input_tokens,
                "outputTokens": args.output_tokens}
    with tempfile.NamedTemporaryFile(dir=args.out) as stream:
        stream.write(json.dumps(proposal, ensure_ascii=False).encode())
        stream.flush()
        os.link(stream.name, args.out / (prefix + ".proposal.json"))


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    run = modes.add_parser("run")
    run.set_defaults(action=drive)
    run.add_argument("--bundle", required=True, type=Path)
    run.add_argument("--sha256", required=True)
    run.add_argument("--case", required=True, type=Path)
    run.add_argument("--out", required=True, type=Path)
    reply = modes.add_parser("respond")
    reply.set_defaults(action=respond)
    reply.add_argument("--out", required=True, type=Path)
    reply.add_argument("--step", required=True, choices=["sender", "0", "1", "2", "3"])
    reply.add_argument("--request-sha256", required=True)
    reply.add_argument("--text-file", required=True, type=Path)
    reply.add_argument("--input-tokens", type=int, default=0)
    reply.add_argument("--output-tokens", type=int, default=0)
    args = parser.parse_args()
    args.action(args)


if __name__ == "__main__":
    main()
