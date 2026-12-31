#!/usr/bin/env python3
"""Replay one synthetic ordinary or dedicated turn with an offline receiver and inert tools."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import tempfile

from dialogue_probe import cpu_runner, read, respond, unique_keys


def validate_response(text):
    def invalid_number(token):
        raise ValueError("Non-finite number in response")

    value = json.loads(text, object_pairs_hook=unique_keys, parse_constant=invalid_number)
    if isinstance(value, dict):
        if not isinstance(value.get("status"), str):
            raise SystemExit("A full response must include its original status.")
        value = value.get("output")
    if not isinstance(value, list) or not all(isinstance(item, dict) for item in value):
        raise SystemExit("Supply a complete Responses output array or response body.")


def handoff(args):
    if args.response_file is None:
        return respond(args)
    cpu_runner().check_private(args.out.lstat(), stat.S_IFDIR | 0o700)
    if (args.out / "result.json").exists():
        raise SystemExit("This trial has ended.")
    case = json.loads(load_case(args.out / "story.json"))
    if case["route"] == "local" or case.get("event") in ("refusal", "mixedRefusal") or "scripts" in case:
        raise SystemExit("Use a paused cloud case without an injected refusal.")
    prefix = f"{int(args.step):02d}"
    request = read(args.out / (prefix + ".request.json"), 2 * 1024 * 1024)
    json.loads(request)
    digest = sha256(request).hexdigest()
    if digest != args.request_sha256:
        raise SystemExit("Request changed.")
    if not all(0 <= n <= 1_000_000 for n in (args.input_tokens, args.output_tokens)):
        raise SystemExit("Usage is outside the receiver limits.")
    text = read(args.response_file, 32768).decode("utf-8")
    validate_response(text)
    envelope = dict(responseFormat="responses-v1", requestSHA256=digest, text=text,
                    inputTokens=args.input_tokens, outputTokens=args.output_tokens)
    with tempfile.NamedTemporaryFile(dir=args.out) as stream:
        stream.write(json.dumps(envelope, ensure_ascii=False).encode())
        stream.flush()
        os.link(stream.name, args.out / (prefix + ".proposal.json"))


def load_case(path, *, expected_command=None, expected_input=None):
    data = read(path, 256 * 1024)
    case = json.loads(data, object_pairs_hook=unique_keys)
    if (not isinstance(case, dict) or set(case) - {"ask", "route", "web", "terminal", "scripts", "event", "requester",
                                                    "pageWindow", "responseScripts", "expectedCommand", "expectedInput", "terminalVersion"}
            or ("event" in case and case["event"] not in ("peerProof", "spentProof", "revokeFirst", "cancelSecond", "approve", "deny", "refusal", "mixedRefusal"))
            or case.get("route") not in ("local", "api", "subscription")
            or type(case.get("web")) is not bool or type(case.get("terminal")) is not bool
            or not isinstance(case.get("ask"), str) or not case["ask"].strip()
            or len(case["ask"].encode()) > 20_000):
        raise SystemExit("Expected a synthetic question, route, web and terminal flags.")
    if "terminalVersion" in case and (not case["terminal"] or type(case["terminalVersion"]) is not int or case["terminalVersion"] != 2):
        raise SystemExit("Version 2 requires explicit terminal permission.")
    ordinary = not (case["web"] or case["terminal"])
    requester = case.get("requester", "host")
    if requester not in ("host", "peer") or (requester == "peer" and not ordinary):
        raise SystemExit("Use host or peer for ordinary turns. Dedicated grants require host.")
    if case.get("event") in ("approve", "deny") and case["web"] != case["terminal"]:
        raise SystemExit("Review an ordinary turn or select both dedicated tools.")
    if ordinary and case.get("event") in ("spentProof", "peerProof"):
        raise SystemExit("Desktop proof controls require a dedicated tool grant.")
    if "pageWindow" in case:
        if (type(case["pageWindow"]) is not int or case["pageWindow"] not in (16384, 32768)
                or case["route"] != "subscription"):
            raise SystemExit("Long result fixtures need a 16384 or 32768 subscription window.")
    if case.get("event") in ("refusal", "mixedRefusal") and case["route"] == "local":
        raise SystemExit("Provider refusal controls require a simulated cloud route.")
    if "scripts" in case:
        scripts = case["scripts"]
        if (not isinstance(scripts, list) or not scripts
                or not all(isinstance(t, str) and t.strip() and len(t.encode()) <= 32768 for t in scripts)):
            raise SystemExit("Provide one raw string per frame within the approved budget, or omit scripts to pause.")
    if "responseScripts" in case:
        if (case["responseScripts"] is not True or "scripts" not in case or case["route"] == "local"
                or case.get("event") in ("refusal", "mixedRefusal")):
            raise SystemExit("responseScripts requires cloud scripts without an injected refusal.")
        for item in case["scripts"]:
            validate_response(item)
    for field, value in (("expectedCommand", expected_command), ("expectedInput", expected_input)):
        if value is not None:
            if field in case:
                raise SystemExit(f"Provide {field} in the case or on the command line, once.")
            case[field] = value
        if field in case:
            text = case[field]
            if not case["terminal"] or "pageWindow" in case:
                raise SystemExit("Terminal expectations require the interactive fake terminal.")
            if not isinstance(text, str) or "\0" in text or not 1 <= len(text.encode()) <= 3072:
                raise SystemExit(f"{field} needs 1–3072 UTF-8 bytes without NUL.")
    if expected_command is not None or expected_input is not None:
        data = json.dumps(case, ensure_ascii=False).encode()
        if len(data) > 256 * 1024:
            raise SystemExit("Synthetic case with terminal expectations is too large.")
    return data


def launch(args):
    cpu = cpu_runner()
    binary = cpu.verified_binary(args.bundle, args.sha256)
    command = cpu.command(binary)
    command[command.index("--filter") + 1] = "AgentToolReplayTests/replay"
    data = load_case(args.case, expected_command=getattr(args, "expected_command", None),
                     expected_input=getattr(args, "expected_input", None))
    case = json.loads(data)
    strict = bool({"expectedCommand", "expectedInput"} & case.keys())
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
    if not case["web"] and not case["terminal"] and (
            result.get("requester") != case.get("requester", "host") or result.get("executor") != "host"):
        raise SystemExit("Use a matching bundle with paired requester support.")
    for i, expected in enumerate(result["frames"]):
        actual = read(folder / f"{i:02d}.request.json", 2 * 1024 * 1024)
        response = json.loads(read(folder / f"{i:02d}.proposal.json", 131072))
        if expected != sha256(actual).hexdigest() or response["requestSHA256"] != expected:
            raise SystemExit("A request or corresponding proposal changed.")
    summary = dict(stage=result["stage"], status=result.get("status"), rejection=result.get("rejection"),
                   requester=result.get("requester"), executor=result.get("executor"),
                   actions=result["actions"], reviews=len(result["reviews"]), frames=len(result["frames"]),
                   received=result["received"], tasks=result["tasks"])
    if strict:
        if result.get("terminalChecked") is not True:
            raise SystemExit("Use a matching bundle with strict terminal replay support.")
        summary["terminalMismatch"] = result.get("terminalMismatch")
    print(json.dumps(summary, sort_keys=True))
    if strict and summary["terminalMismatch"] is not None:
        raise SystemExit(1)


def frame_index(value):
    if not value.isascii() or not value.isdecimal():
        raise argparse.ArgumentTypeError("Use a nonnegative frame number.")
    return int(value)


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
    run.add_argument("--expected-command", help="Require one exact synthetic terminal command.")
    run.add_argument("--expected-input", help="Require one exact synthetic write, including any trailing newline.")
    reply = modes.add_parser("respond", help="Submit assistant text or a Responses payload bound to a paused request.")
    reply.set_defaults(action=handoff)
    reply.add_argument("--out", required=True, type=Path)
    reply.add_argument("--step", required=True, type=frame_index)
    reply.add_argument("--request-sha256", required=True)
    source = reply.add_mutually_exclusive_group(required=True)
    source.add_argument("--text-file", type=Path)
    source.add_argument("--response-file", type=Path)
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
