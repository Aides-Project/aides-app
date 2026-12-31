#!/usr/bin/env python3
"""Exercise three independent paired desktop clients against a disposable HTTPS workspace."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
import runpy
import sys
import tempfile
import uuid

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))


def ask(peer, action="poll", **fields):
    reply = peer.ask("device", body=dict(action=action, workspace=peer.workspace, **fields))
    assert reply["folderProtocol"] == 1
    return reply["board"]


def alias(board, peer):
    return next(row for row in board["aliases"] if row["id"] == peer.id)


def change(peer, record, name, workspace=None):
    return peer.send("device", body=dict(action="setAlias", workspace=workspace or peer.workspace,
                                         target=record["id"], aliasRevision=record["revision"], name=name))


def exercise(products, root):
    server = helpers["Server"](products / "AidesServer", root)
    # Swift Build emits one bundle per test target. Keep the existing peer harness
    # compatible with both layouts without modifying its debug products.
    bundle = products / "AidesPackageTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesDesktopTests.xctest"
    assert bundle.exists()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    try:
        server.start()
        with helpers["https_proxy"](root, server.port) as proxy, ExitStack() as stack:
            peers = [stack.enter_context(helpers["desktop"](root, root, proxy)) for _ in range(3)]
            for peer in peers:
                peer.pair(server.invite(), "Same")
            assert len({peer.id for peer in peers}) == len({peer.pid for peer in peers}) == 3
            assert len({peer.workspace for peer in peers}) == 1
            a, b, c = peers
            for target, editor in [(a, b), (b, a)]:
                board = ask(editor)
                previous = alias(board, target)
                assert change(editor, previous, "Bad", str(uuid.uuid4())) == {"http": 403}
                assert change(editor, previous, "/invalid") == {"http": 400}
                saved = change(editor, previous, "书房")["ok"]["board"]
                value = alias(saved, target)
                assert value["editor"] == editor.id and value["value"] == "书房"
                assert value["revision"] != previous["revision"]
                assert alias(ask(c), target) == value
                profile = dict(id=target.id, alias="Old", version=1, lastSeen="2025-01-01T00:00:00Z")
                board = ask(target, "register", profile=profile)
                assert next(p for p in board["profiles"] if p["id"] == target.id)["alias"] == "书房"
                with ThreadPoolExecutor(max_workers=3) as pool:
                    futures = [pool.submit(change, peer, value, name) for peer, name in zip(peers, "ABC")]
                    results = [f.result() for f in futures]
                assert sum("ok" in result for result in results) == 1 and results.count({"http": 409}) == 2
                winner = next(result["ok"]["board"] for result in results if "ok" in result)
                assert winner["accessSequence"] == board["accessSequence"] + 1
                assert all(alias(ask(peer), target) == alias(winner, target) for peer in peers)
                assert alias(ask(target, "register", profile=profile), target) == alias(winner, target)
            server.stop()
            server.start()
            assert alias(ask(c), b) == alias(winner, b)
            b.ask("revoke", id=a.id)
            assert change(a, alias(winner, b), "Denied") == {"http": 401}
            assert change(c, alias(winner, a), "Removed") == {"http": 409}
            assert change(c, alias(winner, b), "")["ok"]
            assert alias(ask(b), b)["value"] == ""
    finally:
        server.stop()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aides-device-alias-", dir="/private/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(), Path(directory))
    print("PASS three paired desktop processes over HTTPS, bidirectional aliases, stale heartbeats, race, restart, revoke")
