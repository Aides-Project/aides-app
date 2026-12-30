#!/usr/bin/env python3
"""Drive a single, offline, synthetic, host-encoded conversation. No provider client."""
import argparse
from collections import Counter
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
    if story.get("grant", {}).get("version") not in {"synthetic-chat-v1","synthetic-chat-v2","synthetic-chat-v3","synthetic-chat-v4","synthetic-chat-v4-local","synthetic-chat-v5","synthetic-chat-v5-local","synthetic-chat-v6","synthetic-chat-v6-local"}:
        raise SystemExit("Explicit versioned synthetic chat scope required.")
    args.out.mkdir(mode=0o700)
    with (args.out / "story.json").open("xb") as stream:
        stream.write(data)
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME") if k in os.environ}
    env.update(AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file",
               AIDES_DIALOGUE_PROBE="synthetic", AIDES_DIALOGUE_DIR=str(args.out.resolve(strict=True)))
    if args.diagnose:
        env["AIDES_DIALOGUE_DIAGNOSTICS"] = "1"
    # Same package lock, deny-network sandbox and Swift Testing runner as the Home receiver.
    subprocess.run(command, check=True, env=env, cwd=cpu.REPO)
    result = json.loads(read(args.out / "result.json", 256 * 1024))
    print(json.dumps({"stage": result["stage"], "stopped": result.get("stopped"),
                      "frames": len(result["frames"])}, sort_keys=True))


def current(args):
    """Replay only the v13 current-chat subscription through its real owner admission."""
    cpu = cpu_runner()
    command = cpu.command(cpu.verified_binary(args.bundle, args.sha256))
    command[command.index("--filter") + 1] = "CurrentChatReplayTests/replayCurrentChat"
    data = read(args.case, 16 * 1024 * 1024)
    case = json.loads(data, object_pairs_hook=unique_keys)
    if not isinstance(case, dict) or set(case) - {"grant", "ask", "turns", "window", "scripts"}:
        raise SystemExit("Expected a synthetic current-chat case.")
    grant = case.get("grant")
    if (not isinstance(grant, dict) or set(grant) != {"version", "first", "last", "approved"}
            or grant["version"] != "synthetic-current-v13" or type(grant["approved"]) is not bool
            or type(grant["first"]) is not int or type(grant["last"]) is not int):
        raise SystemExit("Supply the independent synthetic owner choice, including both endpoints.")
    args.out.mkdir(mode=0o700)
    path = args.out.resolve(strict=True)
    cpu.check_private(path.lstat(), stat.S_IFDIR | 0o700)
    with (path / "story.json").open("xb") as stream:
        stream.write(data)
    with tempfile.TemporaryDirectory() as home:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, TMPDIR=home + "/", CFFIXED_USER_HOME=home,
                   LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0", GIT_ALLOW_PROTOCOL="file",
                   GIT_NO_LAZY_FETCH="1", AIDES_SYNTHETIC_CURRENT=str(path))
        subprocess.run(command, check=True, env=env, cwd=cpu.REPO)
    result = json.loads(read(path / "result.json", 256 * 1024), object_pairs_hook=unique_keys)
    print(json.dumps({k: result.get(k) for k in ("stage", "stopped", "lookups", "runtimeMS", "verifiedSources")}))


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


def unique_keys(items):
    result = dict(items)
    if len(result) != len(items):
        raise SystemExit("Duplicate key in input. Inject the original model response as a string.")
    return result


def indexed(path, keys):
    rows = json.loads(read(path, 16 * 1024 * 1024), object_pairs_hook=unique_keys)
    if not isinstance(rows, list) or not rows:
        raise SystemExit("Expected a nonempty array.")
    by_id = {}
    for row in rows:
        if (not isinstance(row, dict) or set(row) - keys or type(row.get("id")) not in (int, str)
                or row["id"] == "" or row["id"] in by_id):
            raise SystemExit("Use unique ids and only the documented synthetic fields.")
        by_id[row["id"]] = row
    return by_id


def manifest(args):
    stories = indexed(args.cases, {"id", "ask", "turns", "peer"})
    rows = []
    for uid, row in stories.items():
        turns = row.get("turns")
        if (row.get("peer", True) is not True or not isinstance(row.get("ask"), str) or not row["ask"].strip()
                or not isinstance(turns, list) or not 1 <= len(turns) <= 1024
                or any(not isinstance(pair, list) or len(pair) != 2
                       or any(not isinstance(s, str) or not s.strip() for s in pair) for pair in turns)):
            raise SystemExit("Use synthetic paired turns and an original question.")
        snapshot = sha256(f"peer/subscription/{args.window}/".encode())
        for text in [row["ask"]] + [s for pair in turns for s in pair]:
            data = text.encode()
            snapshot.update(str(len(data)).encode() + b":" + data)
        rows.append({"id": uid, "questionSHA256": sha256(row["ask"].encode()).hexdigest(),
                     "snapshot": snapshot.hexdigest()})
    return list(stories.values()), rows


def prepare_ranges(args):
    _, rows = manifest(args)
    with args.out.open("x") as dst:
        json.dump(rows, dst, indent=2, ensure_ascii=False)


def outcome(row, arm):
    if arm not in row:
        return row.get("stage", "absent")
    entry = row[arm]
    stage = entry["stage"]
    failure = entry.get("failure", entry.get("diagnostics", {}).get("failure"))
    if stage == "scope":
        flags = entry["diagnostics"]
        blocked = [key for key, value in (("blocksDiscovery", "yes"), ("chat", "no"),
                   ("excludesHistory", "yes"), ("turnOmission", "yes"), ("deviceTarget", "yes"),
                   ("deviceClarify", "yes")) if flags[key] == value]
        if flags["deviceAction"] != "absent":
            blocked.append("deviceAction=" + flags["deviceAction"])
        if blocked:
            return "scope/" + "+".join(blocked)
    if failure == "boundedRange":
        rules = row["directions"]
        if rules["range"] == "needsReview":
            detail = "combined" if rules["isolatedCounts"] else "unresolved"
        elif arm in ("v4", "ordinary"):
            detail = "noSignedInterval"
        else:
            detail = "signedTailRejected"
        return stage + "/" + failure + "/" + detail
    return stage + ("/" + failure if failure else "")


def compare_ranges(args):
    cases, _ = manifest(args)
    reviews = indexed(args.reviews, {"id", "snapshot", "questionSHA256", "model", "proposal",
                                     "confirm", "decline", "manual", "event"})
    if set(reviews) != {r["id"] for r in cases}:
        raise SystemExit("Case ids and review ids must agree exactly.")
    for review in reviews.values():
        if (not isinstance(review.get("snapshot"), str)
                or type(review.get("decline", False)) is not bool
                or review.get("decline") and "confirm" in review
                or "proposal" in review and (not isinstance(review["proposal"], str)
                                              or not isinstance(review.get("questionSHA256"), str))
                or review.get("event", "normal") not in ("normal", "reopen", "revokeAfterReview", "revokeQueued")):
            raise SystemExit("Check the review snapshot, raw proposal and explicit choices.")
        for key in ("manual", "confirm"):
            if key in review:
                choice = review[key]
                if not isinstance(choice, list) or len(choice) != 2 or any(type(i) is not int for i in choice):
                    raise SystemExit("Every selected interval needs two integer endpoints.")
    if os.path.lexists(args.out):
        raise SystemExit("Use a new output file.")
    batch = {"cases": cases, "reviews": [reviews[row["id"]] for row in cases], "window": args.window,
             "controlV4": args.control_v4, "ordinary": args.ordinary}
    cpu = cpu_runner()
    command = cpu.command(cpu.verified_binary(args.bundle, args.sha256))
    command[command.index("--filter") + 1] = "SubscriptionHistoryReplayTests/rangeComparison"
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME") if k in os.environ}
    with tempfile.TemporaryDirectory(dir=args.out.parent.resolve(strict=True)) as root:
        src, dst = Path(root) / "batch.json", Path(root) / "report.jsonl"
        src.write_bytes(json.dumps(batch, ensure_ascii=False, allow_nan=False).encode())
        env.update(AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file", AIDES_SYNTHETIC_RANGES=str(src),
                   AIDES_SYNTHETIC_RANGES_OUTPUT=str(dst))
        subprocess.run(command, check=True, env=env, cwd=cpu.REPO)
        rows = [json.loads(line) for line in read(dst, 32 * 1024 * 1024).splitlines()]
        if [r["id"] for r in rows] != [r["id"] for r in cases]:
            raise SystemExit("Incomplete replay.")
        os.link(dst, args.out)
    arms = ["v4", "confirmed", "manual"] + (["ordinary"] if args.ordinary else [])
    counts = Counter(tuple(outcome(row, arm) for arm in arms) for row in rows)
    print(json.dumps({"cases": len(rows), "byStage": [dict(zip(arms, key), count=n)
                                                     for key, n in sorted(counts.items())]}, sort_keys=True))


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    active = modes.add_parser("current", help="Offline v13 current-chat subscription, with a separate owner grant.")
    active.set_defaults(action=current)
    active.add_argument("--bundle", required=True, type=Path)
    active.add_argument("--sha256", required=True)
    active.add_argument("--case", required=True, type=Path)
    active.add_argument("--out", required=True, type=Path)
    run = modes.add_parser("run")
    run.set_defaults(action=drive)
    run.add_argument("--bundle", required=True, type=Path)
    run.add_argument("--sha256", required=True)
    run.add_argument("--case", required=True, type=Path)
    run.add_argument("--diagnose", action="store_true", help="Include frozen scope flags in the local result only.")
    run.add_argument("--out", required=True, type=Path)
    for name, action in (("range-index", prepare_ranges), ("ranges", compare_ranges)):
        sub = modes.add_parser(name)
        sub.set_defaults(action=action)
        sub.add_argument("--cases", required=True, type=Path)
        sub.add_argument("--out", required=True, type=Path)
        sub.add_argument("--window", type=int, default=32768, choices=(16384, 32768, 65536, 131072))
    sub.add_argument("--reviews", required=True, type=Path)
    sub.add_argument("--bundle", required=True, type=Path)
    sub.add_argument("--sha256", required=True)
    sub.add_argument("--control-v4", action="store_true", help="Also run the separately approved old lookup experiment.")
    sub.add_argument("--ordinary", action="store_true", help="Also run a separate ordinary request without a selection or search.")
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
