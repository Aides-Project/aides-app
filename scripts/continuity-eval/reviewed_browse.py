#!/usr/bin/env python3
"""Replay one synthetic, owner-approved chat browse turn in the offline CPU bundle."""
import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import tempfile

from agent_tools import validate_response
from dialogue_probe import cpu_runner, read, unique_keys


def load_case(path):
    data = read(path, 16 * 1024 * 1024)
    story = json.loads(data.decode("utf-8"), object_pairs_hook=unique_keys)
    if not isinstance(story, dict) or set(story) - {"ask", "grant", "chats", "scripts", "window", "lookup", "reopen"}:
        raise SystemExit("Expected a synthetic browse case.")
    grant, ask, chats = story.get("grant"), story.get("ask"), story.get("chats")
    if (not isinstance(ask, str) or not 1 <= len(ask.encode()) <= 4096 or ask != ask.strip()
            or not isinstance(grant, dict) or set(grant) - {"version", "reviewedQuestion", "chats", "ranges"}
            or grant.get("version") != "synthetic-reviewed-browse-v1" or grant.get("reviewedQuestion") != ask
            or not isinstance(chats, list) or not 1 <= len(chats) <= 100):
        raise SystemExit("Supply the exact reviewed question and a versioned synthetic chat grant.")
    sizes = {}
    for source in chats:
        if not isinstance(source, dict) or set(source) - {"key", "area", "project", "title", "turns", "restriction"}:
            raise SystemExit("Invalid chat shape.")
        for field in ("key", "title", "area", "project"):
            if field in ("area", "project") and source.get(field) is None:
                continue
            label = source.get(field)
            if not isinstance(label, str) or not 1 <= len(label.encode()) <= 120 or label != label.strip() or len(label.splitlines()) != 1:
                raise SystemExit("Expected a short, nonempty synthetic label.")
        pairs = source.get("turns")
        if (source["key"] in sizes or (source.get("project") is not None and source.get("area") is None)
                or source.get("restriction") not in (None, "disabled")
                or not isinstance(pairs, list) or not pairs
                or any(not isinstance(pair, list) or len(pair) != 2 or
                       not all(isinstance(s, str) and 1 <= len(s.encode()) <= 20_000 and s.strip() for s in pair)
                       or pair[0].strip() != pair[0] for pair in pairs)):
            raise SystemExit("Use unique chat keys and complete synthetic user/assistant pairs.")
        sizes[source["key"]] = len(pairs)
    chosen = grant.get("chats")
    ranges = grant.get("ranges", {})
    if (sum(sizes.values()) > 1024 or not isinstance(chosen, list) or not 1 <= len(chosen) <= 32
            or any(not isinstance(key, str) or key not in sizes for key in chosen)
            or len(set(chosen)) != len(chosen) or not isinstance(ranges, dict)
            or set(ranges) - set(chosen)):
        raise SystemExit("Select up to 32 distinct known chats. Use at most 1024 pairs across the fixture.")
    for key, interval in ranges.items():
        if (not isinstance(interval, list) or len(interval) != 2 or any(type(i) is not int for i in interval)
                or not 1 <= interval[0] <= interval[1] <= sizes[key]):
            raise SystemExit("Ranges use one-based inclusive pair numbers within a selected chat.")
    window = story.get("window", 32768)
    if (type(window) is not int or window not in (8192, 16384, 32768, 65536, 131072)
            or type(story.get("lookup", True)) is not bool or type(story.get("reopen", False)) is not bool):
        raise SystemExit("Invalid window or non-boolean lookup/reopen control.")
    if "scripts" in story:
        scripts = story["scripts"]
        if not isinstance(scripts, list) or not scripts:
            raise SystemExit("Supply one or more Responses JSON strings, or omit scripts for manual steps.")
        for text in scripts:
            if not isinstance(text, str) or not 1 <= len(text.encode()) <= 32768:
                raise SystemExit("Each scripted response must contain 1 to 32768 UTF-8 bytes.")
            validate_response(text)
    return data, "scripts" not in story


def check_folder(folder, cpu):
    if (not folder.is_absolute() or cpu.PRIVATE not in folder.parents
            or folder.resolve(strict=True) != folder):
        raise SystemExit("Use a canonical private directory below /private/tmp.")
    cpu.check_private(folder.lstat(), stat.S_IFDIR | 0o700)


def drive(args):
    cpu = cpu_runner()
    command = cpu.command(cpu.verified_binary(args.bundle, args.sha256))
    command[command.index("--filter") + 1] = "ReviewedBrowseDriverTests/replay"
    data, manual = load_case(args.case)
    check_folder(args.out.parent, cpu)
    args.out.mkdir(mode=0o700)
    check_folder(args.out, cpu)
    # Keep proposals and the local-only story away from retained request files.
    with tempfile.TemporaryDirectory(prefix=".reviewed-", dir=args.out) as exchange, \
         tempfile.TemporaryDirectory(prefix="aides-reviewed-", dir=cpu.PRIVATE) as home:
        folder = Path(exchange)
        with (folder / "story.json").open("xb") as stream:
            stream.write(data)
        if manual:
            (folder / "manual").touch(mode=0o600, exist_ok=False)
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home + "/",
                   LANG="en_US.UTF-8", GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", AIDES_ENABLE_MLX="0",
                   AIDES_ENABLE_SPARKLE="0", AIDES_REVIEWED_BROWSE="synthetic", AIDES_REVIEWED_SESSION=exchange)
        child = subprocess.Popen(command, cwd=cpu.REPO, env=env, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            if child.wait() != 0:
                raise SystemExit("The offline test runner failed.")
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait()
        report = json.loads(read(args.out / "result.json", 128 * 1024), object_pairs_hook=unique_keys)
        for i, frame in enumerate(report["frames"]):
            digest = sha256(read(args.out / f"{i:02d}.request.json", 2 * 1024 * 1024)).hexdigest()
            if digest != frame["requestSHA256"]:
                raise SystemExit("Request changed during replay.")
            proposal = folder / f"{i:02d}.proposal.json"
            if proposal.exists():
                submitted = json.loads(read(proposal, 131072), object_pairs_hook=unique_keys)
                if digest != submitted["requestSHA256"]:
                    raise SystemExit("Proposal was for another frame.")
            elif report["stage"] == "complete":
                raise SystemExit("Missing response.")
    print(json.dumps(dict(stage=report["stage"], stopped=report.get("stopped"), frames=len(report["frames"]),
                          calls=report["calls"], received=report["received"], reopened=report["reopened"],
                          inputLimit=report.get("inputLimit")), sort_keys=True))
    if report.get("stopped") in ("input", "frame", "response", "ledger", "unavailable"):
        raise SystemExit(1)


def respond(args):
    cpu = cpu_runner()
    check_folder(args.out.parent, cpu)
    check_folder(args.out, cpu)
    sessions = list(args.out.glob(".reviewed-*"))
    if len(sessions) != 1 or (args.out / "result.json").exists():
        raise SystemExit("Expected an active manual session.")
    folder = sessions[0]
    check_folder(folder, cpu)
    cpu.check_private((folder / "manual").lstat(), stat.S_IFREG | 0o600)
    if args.step < 0:
        raise SystemExit("Expected a nonnegative step.")
    prefix = f"{args.step:02d}"
    request = read(args.out / (prefix + ".request.json"), 2 * 1024 * 1024)
    digest = sha256(request).hexdigest()
    if digest != args.request_sha256:
        raise SystemExit("Request digest mismatch.")
    if not all(0 <= n <= 1_000_000 for n in (args.input_tokens, args.output_tokens)):
        raise SystemExit("Usage is outside the receiver limits.")
    text = read(args.response_file, 32768).decode("utf-8")
    validate_response(text)
    proposal = dict(requestSHA256=digest, text=text, inputTokens=args.input_tokens, outputTokens=args.output_tokens)
    with tempfile.NamedTemporaryFile(dir=folder) as stream:
        stream.write(json.dumps(proposal, ensure_ascii=False).encode())
        stream.flush()
        os.link(stream.name, folder / (prefix + ".proposal.json"))


def main():
    os.umask(0o077)
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(required=True)
    drive_parser = commands.add_parser("drive", aliases=["run"])
    drive_parser.set_defaults(handler=drive)
    for name in ("bundle", "case", "out"):
        drive_parser.add_argument("--" + name, type=Path, required=True)
    drive_parser.add_argument("--sha256", required=True)
    submit = commands.add_parser("respond")
    submit.set_defaults(handler=respond)
    submit.add_argument("--out", type=Path, required=True)
    submit.add_argument("--step", type=int, required=True)
    submit.add_argument("--request-sha256", required=True)
    submit.add_argument("--response-file", "--text-file", type=Path, required=True)
    submit.add_argument("--input-tokens", type=int, default=0)
    submit.add_argument("--output-tokens", type=int, default=0)
    args = cli.parse_args()
    args.handler(args)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        raise SystemExit("Invalid synthetic file, unsafe location or closed review step.") from None
