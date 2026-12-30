#!/usr/bin/env python3
"""Offline CPU DEBUG replay of 1,000 storage reads, using the ordinary chat planner.

run --question TEXT --catalogs all|none|0,4,...
demo --scenario discover|direct|none|wrong|stop|withheld
Both commands require --bundle ABSOLUTE_PATH --sha256 HEX.
Use answer STEP_DIRECTORY, or answer STEP_DIRECTORY --raw, on stdin.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

import subagents as handoff

ALL = list(range(10))
DEMO = {"discover": ALL, "direct": [0], "none": [], "wrong": ALL, "stop": ALL, "withheld": [0]}


def selection(value):
    if value == "all":
        return ALL
    if value == "none":
        return []
    items = value.split(",")
    if not all(len(i) == 1 and i in "0123456789" for i in items) or len(set(items)) != len(items):
        raise argparse.ArgumentTypeError("Choose all, none or distinct comma-separated digits.")
    return sorted(map(int, items))


def check(condition, detail):
    if not condition:
        raise SystemExit("Directory check failed: " + detail)


def example_reply(scenario, n, body):
    """Only the deterministic demonstration reads handles. Manual frames pass through unchanged."""
    request = json.loads(body)
    parts = request["input"][0]["content"]
    marker = "Context data (use only for its stated purpose):\n"
    blocks = [json.loads(p["text"][len(marker):]) for p in parts if p["text"].startswith(marker)] if isinstance(parts, list) else []
    offers = [offer for block in blocks for offer in block.get("offers", [])]
    references = [b["text"] for b in blocks if b.get("kind") == "reference"]
    planning = '{"action":"answer"}' in request["instructions"]
    direct = scenario == "direct"
    label = "Catalog 0 · Item 0000" if direct else "Catalog 9 · Item 0999"
    found = [o["handle"] for o in offers if o["op"] == "read_operation" and o["name"].startswith(label + " ")]
    check(all(o["op"] in {"read_operation", "search_operations"} for o in offers), "unexpected operation")
    if not planning:
        check(not offers, "final frame contains handles")
        if scenario in ("discover", "direct"):
            expected = "Badge-0-1" if direct else "Badge-9-1"
            check(any(expected in r for r in references), "requested title missing from final evidence")
            check("internal-" not in str(references), "private storage ID in final evidence")
            return expected
        check(not references, "unexpected evidence")
        return "No storage row was read."
    if scenario == "none":
        raise SystemExit("Unexpected discovery with no permission.")
    if scenario == "stop" or (direct and n > 1):
        return '{"action":"answer"}'
    if scenario == "wrong":
        item = dict(op="read_operation", handle="o-invalid", input=dict(limit=1), column="title")
    elif not direct and n == 1:
        check(not found, "last operation unexpectedly on first page")
        return json.dumps({"requests": [dict(op="search_operations", query="课表0999"),
                                        dict(op="search_components", query="keyword0999")]}, ensure_ascii=False)
    elif scenario == "withheld":
        check(not found and not any(o["name"] == "Catalog 9" for o in offers), "unapproved catalog returned")
        return '{"action":"answer"}'
    else:
        check(len(found) == 1, "target handle missing or ambiguous")
        if not direct and n == 2:
            check(any(o["op"] == "search_operations" and o["name"] == "Catalog 9" for o in offers),
                  "component handle missing")
            item = dict(op="describe_operation", handle=found[0])
        else:
            if not direct:
                check(n == 3 and any("input {" in b["text"] and "limit" in b["text"] for b in blocks),
                      "description missing")
            item = dict(op="read_operation", handle=found[0], input=dict(limit=1), column="title")
    return json.dumps({"requests": [item]})


def demonstrate(child, path, scenario, timeout):
    n = 1
    until = time.monotonic() + timeout + 30
    with handoff.directory(path) as root:
        while child.poll() is None:
            check(time.monotonic() < until, "demonstration timed out")
            names = [s for s in os.listdir(root) if handoff.STEP.fullmatch(s) and s.startswith(f"step-{n}-")]
            if not names:
                time.sleep(0.05)
                continue
            check(n <= 4 and len(names) == 1, "unexpected frame")
            with handoff.directory(names[0], root) as fd:
                if "request.json" not in os.listdir(fd):
                    time.sleep(0.05)
                    continue
                body = handoff.read_file(fd, "request.json")
            handoff.require_api_request(body)
            answer = example_reply(scenario, n, body)
            handoff.submit(path / names[0], answer.encode())
            print("DEMO_RESPONSE", n, answer, flush=True)
            n += 1
            until = time.monotonic() + timeout + 30


def run(args):
    if args.scenario:
        args.catalogs = DEMO[args.scenario]
        target = "Catalog 0, Item 0000" if args.scenario == "direct" else "Catalog 9, Item 0999"
        args.question = f"Read the first title for {target}."
    question = args.question.encode()
    check(handoff.valid_text(question, 4096) and args.question == args.question.strip(), "use a short synthetic question")
    check(1 <= args.timeout <= 600, "timeout must be between 1 and 600 seconds")
    command = handoff.command(handoff.home.verified_binary(args.bundle, args.sha256))
    command[command.index("--filter") + 1] = "AgentDirectoryReplayTests/handoff"
    with tempfile.TemporaryDirectory(dir=handoff.home.PRIVATE, prefix=handoff.PREFIX) as tmp:
        path = Path(tmp)
        home = path / "home"
        home.mkdir(mode=0o700)
        (path / "question.txt").write_bytes(question)
        # The shared mailbox expects a mirror path. This fixture installs only
        # its own generated packages and neither opens nor creates that path.
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
                   TMPDIR=tmp + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
                   GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1", GIT_TERMINAL_PROMPT="0",
                   AIDES_REAL_COMPONENTS=str(path / "mirror"), AIDES_SUBAGENT_HANDOFF="synthetic",
                   AIDES_SUBAGENT_ROOT=tmp, AIDES_SUBAGENT_TIMEOUT=str(args.timeout),
                   AIDES_SUBAGENT_GRANTS="none", AIDES_SUBAGENT_SOLO="1", AIDES_SUBAGENT_ROUTE="openai",
                   AIDES_OPERATION_DIRECTORY="synthetic-v1", AIDES_CATALOGS=json.dumps(args.catalogs))
        if args.realtime:
            env["AIDES_SUBAGENT_REALTIME"] = "1"
        if not args.catalogs:
            env["AIDES_SUBAGENT_NO_LOOKUP"] = "1"
        child = subprocess.Popen(command, cwd=handoff.home.REPO, env=env, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            if args.scenario:
                demonstrate(child, path, args.scenario, args.timeout)
            report = handoff.monitor(child, path, args.timeout, args.show_bodies, api=True,
                                     realtime=args.realtime, no_lookup=not args.catalogs)
        finally:
            if child.poll() is None:
                (path / "cancel").touch(mode=0o600)
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.terminate()
                    child.wait()
        check(report.pop("grants") == "none" and report["solo"] is True, "unexpected Tasks/Notes or team grant")
        with handoff.directory(path) as root:
            directory = json.loads(handoff.read_file(root, "directory.json"))
        check(directory["approved"] == args.catalogs and directory["available"] == 100 * len(args.catalogs),
              "different scope at dispatch")
        if args.scenario:
            expected = {"discover": ["read0999"], "direct": ["read0000"]}.get(args.scenario, [])
            check(report["status"] == "completed" and directory["deliveredOperations"] == expected
                  and len(report["receipts"]) == len(expected), "terminal status or evidence")
            if args.scenario == "discover":
                check(len(report["frames"]) == 4, "expected three planning frames and a reply")
        print("SUMMARY", json.dumps(dict(report, directory=directory, binarySHA256=args.sha256),
                                    sort_keys=True, ensure_ascii=False), flush=True)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for mode in ("run", "demo"):
        command = commands.add_parser(mode, allow_abbrev=False)
        command.add_argument("--bundle", type=Path, required=True)
        command.add_argument("--sha256", required=True)
        command.add_argument("--timeout", type=int, default=300)
        command.add_argument("--show-bodies", action="store_true")
        command.add_argument("--realtime", action="store_true")
        if mode == "demo":
            command.add_argument("--scenario", choices=DEMO, default="discover")
        else:
            command.add_argument("--catalogs", type=selection, required=True)
            command.add_argument("--question", required=True)
            command.set_defaults(scenario=None)
    answer = commands.add_parser("answer")
    answer.add_argument("step", type=Path)
    answer.add_argument("--raw", action="store_true")
    commands.add_parser("fail").add_argument("step", type=Path)
    args = parser.parse_args()
    if args.command == "answer":
        limit = handoff.RAW_LIMIT if args.raw else handoff.LIMIT
        digest = handoff.submit(args.step, sys.stdin.buffer.read(limit + 1), raw=args.raw)
        print("RESPONSE_SHA256", digest)
    elif args.command == "fail":
        handoff.submit(args.step)
    else:
        run(args)


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(128 + signum)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        main()
    except handoff.Diagnostic as issue:
        print("DIAGNOSTIC", json.dumps(issue.fields, sort_keys=True))
        raise
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError):
        raise SystemExit("Offline directory replay failed. Check the bundle, private paths and response.") from None
