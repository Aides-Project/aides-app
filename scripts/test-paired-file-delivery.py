#!/usr/bin/env python3
"""Run the desktop file-delivery test against a disposable loopback workspace.

Use prebuilt CPU products. No model, account, keychain or installed server is needed.
Example: python3 -B scripts/test-paired-file-delivery.py BUILD/AidesServer
         --package PACKAGE --bundle BUILD/AidesDesktopTests.xctest --restart
"""

import argparse
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import time
import uuid


api = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (api[name] for name in ("Client", "IsolatedServer", "require"))
LOCK = "/Users/yijiang/Desktop/aides/with-aides-lock"
DEVELOPER = "/Applications/Xcode.app/Contents/Developer"
PLATFORM = DEVELOPER + "/Platforms/MacOSX.platform/Developer"
HELPER = DEVELOPER + "/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"


def prepare(server):
    invite = server.invite()
    anonymous = server.start()
    host = anonymous.post("/pair", dict(code=invite, name="Fixture host"))
    owner = Client(server.port, host["token"])
    workspace = api["register_local_desktop"](server, owner, host["deviceID"])
    peer = anonymous.post("/pair", dict(code=owner.post("/pair/invites", {})["code"], name="Fixture laptop"))
    laptop = Client(server.port, peer["token"])
    require(peer["deviceID"] != host["deviceID"] and
            laptop.request("GET", "/sync/bootstrap")["cursor"]["workspaceID"] == workspace,
            "Expected two distinct devices in the isolated workspace")
    area, project, chat = (str(uuid.uuid4()).upper() for _ in range(3))
    owner.post("/areas", dict(id=area, name="Delivery fixture", icon="book"))
    owner.post("/projects", dict(id=project, areaID=area, name="Synthetic project"))
    owner.post("/chats", dict(id=chat, projectID=project, title="F1", role="task"))
    model = api["add_model"](owner, "Offline fixture", "mock", "mock-delivery")
    prompt = "Synthetic delivery 交付测试."
    turn = api["mock_turn"](model, "mock-delivery", prompt)
    state = laptop.post(f"/chats/{chat}/messages", turn)
    task, = [row for row in state["tasks"] if row.get("threadID") == chat]
    api["wait_for_task"](laptop, task["id"], "completed")
    reply = api["wait_for_reply"](laptop, chat, "Test model received: " + prompt)
    pair = dict(workspace=workspace, area=area, project=project, chat=chat, run=task["id"],
                host=host, peer=peer, port=server.port, artifact=reply["id"])
    return pair, reply["text"].encode("utf-8")


def test_command(args):
    options = ["--skip-build", "--no-parallel", "--filter", "pairedFileDelivery"]
    if args.bundle:
        bundle = args.bundle.resolve(strict=True)
        binary = bundle / "Contents/MacOS" / bundle.stem
        require(bundle.name in {"AidesDesktopTests.xctest", "AidesPackageTests.xctest"} and binary.is_file(),
                "Expected a prebuilt desktop Swift Testing bundle")
        return [LOCK, "/usr/bin/env", "DYLD_FRAMEWORK_PATH=" + PLATFORM + "/Library/Frameworks",
                "DYLD_LIBRARY_PATH=" + PLATFORM + "/usr/lib", HELPER, "--test-bundle-path", str(binary),
                *options, str(binary), "--testing-library", "swift-testing"]
    scratch = (args.scratch_path or args.package / ".build").resolve(strict=True)
    require(scratch.is_dir(), "Expected a prebuilt scratch directory")
    return [LOCK, "swift", "test", "--disable-automatic-resolution", "--skip-update",
            "--scratch-path", str(scratch), *options]


def exercise(args, command, server, root):
    pair, expected = prepare(server)
    home = root / "desktop"
    home.mkdir(mode=0o700)
    fixture = home / "pair.json"
    with fixture.open("x") as output:
        json.dump(pair, output)
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
               TMPDIR=str(home) + "/", LANG="en_US.UTF-8", AIDES_ENABLE_MLX="0", AIDES_ENABLE_SPARKLE="0",
               AIDES_FILE_PAIR=str(fixture), GIT_ALLOW_PROTOCOL="file", GIT_NO_LAZY_FETCH="1",
               NO_PROXY="127.0.0.1")
    if args.restart:
        env["AIDES_FILE_RESTART"] = "1"
    report = home / "MacBook/received.md"
    restarted = False
    deadline = time.monotonic() + 180
    test_log = root / "desktop.log"
    with test_log.open("xb") as log:
        child = subprocess.Popen(command, env=env, cwd=args.package, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        try:
            while child.poll() is None:
                require(time.monotonic() < deadline, "Timed out waiting for the locked desktop test")
                if args.restart and not restarted and (home / "awaiting-ack").is_file():
                    require(report.read_bytes() == expected, "Saved bytes differ before the receipt")
                    server.stop()
                    server.start()
                    (home / "restarted").touch(exist_ok=False)
                    restarted = True
                time.sleep(0.05)
        finally:
            if child.poll() is None:
                child.terminate()  # The wrapper forwards SIGTERM and restores Package.resolved.
                child.wait()
    output = test_log.read_text(errors="replace")
    for identity in (pair["host"], pair["peer"]):
        output = output.replace(identity["token"], "[fixture token]")
    print(output.rstrip(), flush=True)
    require(child.returncode == 0 and "PASS D2 F2" in output, "Desktop test failed or did not run")
    require(restarted == args.restart, "Missing restart handshake")
    require(report.read_bytes() == expected, "Final file does not match the original mock reply")
    owner = Client(server.port, pair["host"]["token"])
    board = owner.post("/device-files", dict(action="poll", workspace=pair["workspace"]))["board"]
    target = api["find"](board["profiles"], id=pair["peer"]["deviceID"])
    require(target and not target.get("grant") and not target.get("folderRequest"), "Folder remained shared")
    tickets = [row for row in board["tickets"] if row["basis"]["run"] == pair["run"]]
    require([row["status"] for row in tickets] == ["verified", "failed", "verified", "denied", "denied"],
            "Unexpected save, conflict, private read, cancel or revoke receipt")
    require(tickets[0]["basis"]["artifact"] == pair["artifact"], "Unexpected saved message")
    print(f"PASS loopback desktop delivery, mock reply {len(expected)} bytes, restart={restarted}, five receipts")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, help="Built AidesServer")
    parser.add_argument("--package", type=Path, default=Path(__file__).resolve().parents[1])
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--scratch-path", type=Path, help="SwiftPM scratch path for swift test --skip-build")
    source.add_argument("--bundle", type=Path, help="Prebuilt desktop .xctest, bypassing SwiftPM resolution")
    parser.add_argument("--restart", action="store_true", help="Restart the server between file write and receipt")
    args = parser.parse_args()
    os.umask(0o077)
    if not args.binary.is_file() or not (args.package / "Package.swift").is_file():
        parser.error("Expected a built AidesServer and Swift package root")
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        command = test_command(args)
        with tempfile.TemporaryDirectory(prefix="aides-file-pair-", dir="/private/tmp") as folder:
            root = Path(folder)
            host = root / "host"
            host.mkdir(mode=0o700)
            server = Server(args.binary.resolve(), host)
            try:
                exercise(args, command, server, root)
            finally:
                server.stop()
    except api["SmokeFailure"] as error:
        sys.exit(f"FAIL {error}")
    except (OSError, KeyError, ValueError, TypeError, subprocess.SubprocessError) as error:
        sys.exit(f"FAIL paired file delivery ({type(error).__name__})")


if __name__ == "__main__":
    main()
