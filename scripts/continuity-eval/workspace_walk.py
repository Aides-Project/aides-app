#!/usr/bin/env python3
"""Isolated synthetic workspace, DEBUG CPU bundle, no provider or network."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from dialogue_probe import cpu_runner, read, respond, unique_keys


def drive(args):
    cpu = cpu_runner()
    command = cpu.command(cpu.verified_binary(args.bundle, args.sha256))
    command[command.index("--filter") + 1] = "WorkspaceWalkTests/replay"
    data = read(args.case, 16 * 1024 * 1024)
    story = json.loads(data, object_pairs_hook=unique_keys)
    grant = story.get("grant") if isinstance(story, dict) else None
    if (not isinstance(grant, dict) or grant.get("version") not in ("synthetic-workspace-v1", "synthetic-workspace-responses-v1")
            or not grant.get("chats") or grant.get("reviewedQuestion") != story.get("ask")
            or set(grant) != {"version", "reviewedQuestion", "chats"}
            or set(story) - {"ask", "chats", "grant", "window", "scripts", "lookup", "change", "afterStep", "reopen"}
            or not isinstance(story.get("chats"), list)
            or any(not isinstance(c, dict) or set(c) - {"key", "area", "project", "title", "turns", "restriction"}
                   for c in story["chats"])):
        raise SystemExit("Provide a synthetic workspace, exact question and explicit versioned scope.")
    window = story.get("window")
    if window is not None and (type(window) is not int or window not in (8192, 16384, 32768, 65536, 131072)):
        raise SystemExit("Unsupported window. Use 16384, 32768, 65536 or 131072 (8192 for legacy replays).")
    args.out.mkdir(mode=0o700)
    with (args.out / "story.json").open("xb") as stream:
        stream.write(data)
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME") if k in os.environ}
    env.update(AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file", AIDES_WORKSPACE_WALK="synthetic",
               AIDES_WALK_DIR=str(args.out.resolve(strict=True)))
    subprocess.run(command, check=True, env=env, cwd=cpu.REPO)
    report = json.loads(read(args.out / "result.json", 1024 * 1024))
    print(json.dumps({"stage": report["stage"], "stopped": report.get("stopped"),
                      "frames": len(report["frames"]), "reopened": report["reopened"]}, sort_keys=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(required=True)
    run = sub.add_parser("drive")
    run.add_argument("--bundle", type=Path, required=True)
    run.add_argument("--sha256", required=True)
    run.add_argument("--case", type=Path, required=True)
    run.add_argument("--out", type=Path, required=True)
    run.set_defaults(handler=drive)
    send = sub.add_parser("respond")
    send.add_argument("--out", type=Path, required=True)
    send.add_argument("--step", type=int, choices=range(4), required=True)
    send.add_argument("--request-sha256", required=True)
    send.add_argument("--text-file", type=Path, required=True)
    send.add_argument("--input-tokens", type=int, required=True)
    send.add_argument("--output-tokens", type=int, required=True)
    send.set_defaults(handler=respond)
    args = parser.parse_args()
    args.handler(args)


if __name__ == "__main__":
    main()
