#!/usr/bin/env python3
"""Replay one synthetic ordinary agent turn with offline receiver and tool fixtures."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile

from dialogue_probe import cpu_runner, read, respond, unique_keys


def load_case(path):
    data = read(path, 256 * 1024)
    case = json.loads(data, object_pairs_hook=unique_keys)
    if (not isinstance(case, dict) or set(case) - {"ask", "route", "web", "terminal", "scripts", "event", "pageWindow"}
            or ("event" in case and case["event"] not in ("peerProof", "spentProof", "revokeFirst", "cancelSecond", "approve", "deny", "refusal", "mixedRefusal"))
            or case.get("route") not in ("local", "api", "subscription")
            or type(case.get("web")) is not bool or type(case.get("terminal")) is not bool
            or not isinstance(case.get("ask"), str) or not case["ask"].strip()
            or len(case["ask"].encode()) > 20_000):
        raise SystemExit("Expected a synthetic question, route, web and terminal flags.")
    if case.get("event") in ("approve", "deny") and not (case["web"] and case["terminal"]):
        raise SystemExit("A cross-tool review needs both synthetic grants.")
    if "pageWindow" in case:
        if (type(case["pageWindow"]) is not int or case["pageWindow"] not in (16384, 32768)
                or case["route"] != "subscription"):
            raise SystemExit("Long result fixtures need a 16384 or 32768 subscription window.")
    if case.get("event") in ("refusal", "mixedRefusal") and case["route"] == "local":
        raise SystemExit("Provider refusal controls require a simulated cloud route.")
    if "scripts" in case:
        scripts = case["scripts"]
        if (not isinstance(scripts, list) or not 1 <= len(scripts) <= 7
                or not all(isinstance(t, str) and t.strip() and len(t.encode()) <= 32768 for t in scripts)):
            raise SystemExit("Provide one to seven raw assistant strings, or omit scripts to pause.")
    return data


def launch(args):
    cpu = cpu_runner()
    binary = cpu.verified_binary(args.bundle, args.sha256)
    command = cpu.command(binary)
    command[command.index("--filter") + 1] = "AgentToolReplayTests/replay"
    data = load_case(args.case)
    args.out.mkdir(mode=0o700)
    folder = args.out.resolve(strict=True)
    with (folder / "story.json").open("xb") as stream:
        stream.write(data)
    # Use the same network-denying sandbox and package-lock wrapper as the
    # dialogue replay. The child receives no provider credentials or user home.
    with tempfile.TemporaryDirectory(prefix="aides-tool-replay-", dir=cpu.PRIVATE) as tmp:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=tmp, CFFIXED_USER_HOME=tmp,
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1",
                   AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   AIDES_AGENT_TOOL_REPLAY="synthetic", AIDES_AGENT_TOOL_DIRECTORY=str(folder))
        child = subprocess.Popen(command, cwd=cpu.REPO, env=env, start_new_session=True, stdin=subprocess.DEVNULL)
        try:
            if child.wait() != 0:
                raise SystemExit("The offline receiver failed.")
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait()
    result = json.loads(read(folder / "result.json", 512 * 1024))
    for i, expected in enumerate(result["frames"]):
        actual = read(folder / f"{i:02d}.request.json", 2 * 1024 * 1024)
        response = json.loads(read(folder / f"{i:02d}.proposal.json", 131072))
        if expected != sha256(actual).hexdigest() or response["requestSHA256"] != expected:
            raise SystemExit("A request or corresponding proposal changed.")
    print(json.dumps(dict(stage=result["stage"], status=result.get("status"), rejection=result.get("rejection"),
                          actions=result["actions"], reviews=len(result["reviews"]), frames=len(result["frames"]), received=result["received"],
                          tasks=result["tasks"]), sort_keys=True))


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    modes = cli.add_subparsers(required=True)
    run = modes.add_parser("run", help="Run a synthetic case. Both tool implementations are inert.")
    run.set_defaults(action=launch)
    run.add_argument("--bundle", required=True, type=Path)
    run.add_argument("--sha256", required=True)
    run.add_argument("--case", required=True, type=Path)
    run.add_argument("--out", required=True, type=Path)
    reply = modes.add_parser("respond", help="Submit one file of assistant text to this exact paused request.")
    reply.set_defaults(action=respond)
    reply.add_argument("--out", required=True, type=Path)
    reply.add_argument("--step", required=True, choices=list("0123456"))
    reply.add_argument("--request-sha256", required=True)
    reply.add_argument("--text-file", required=True, type=Path)
    reply.add_argument("--input-tokens", type=int, default=0)
    reply.add_argument("--output-tokens", type=int, default=0)
    args = cli.parse_args()
    args.action(args)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(f"Offline tool replay failed: {error}") from None
