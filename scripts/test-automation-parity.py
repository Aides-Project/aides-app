#!/usr/bin/env python3
"""Three isolated desktop transports, one debug host, no real services.

AIDES_PILOT_PACKS=/path/to/fixtures python3 -I scripts/test-automation-parity.py DEBUG_PRODUCTS
"""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time

center = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
fixtures = center["fixture"]
uid, call, edit = (center[key] for key in ("uid", "call", "edit"))
wait_for = runpy.run_path(str(Path(__file__).with_name("test-server.py")))["wait_for"]


def exercise(root, products, windows):
    calendar = Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip"
    archive = calendar.read_bytes()
    assert hashlib.sha256(archive).hexdigest() == center["archive_hash"]
    bundle = products / "AidesDesktopTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesPackageTests.xctest"
    assert bundle.is_dir()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    server = fixtures["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        local = stack.enter_context(ExitStack())
        a = local.enter_context(center["desktop"](root, server, "A"))
        b, c = [stack.enter_context(center["desktop"](root, server, n)) for n in "BC"]
        peers = [a, b, c]
        assert len({p.id for p in peers}) == len({p.pid for p in peers}) == 3
        assert len({p.workspace for p in peers}) == 1
        proof = subprocess.check_output([str(server.binary), "desktop-proof", a.workspace, a.id],
                                        env=server.environment, text=True, timeout=10, stderr=subprocess.PIPE)
        profile = dict(id=a.id, alias="Same Mac", version=1, lastSeen="2026-01-01T00:00:00Z")
        reply = a.ask("device", body=dict(action="register", workspace=a.workspace, profile=profile,
                                           localProof=proof.strip()))
        assert reply["folderProtocol"] == 1 and reply["board"]["host"] == a.id
        area = uid()
        a.ask("area", body=dict(id=area, name="Synthetic", icon="book"))
        receipt = edit(a, "install", zip=base64.b64encode(archive).decode())
        review = dict(area=area, workspaceID=a.workspace, installation=receipt["installation"],
                      generation=receipt["generation"], version="1.3.0", activationVersion=1,
                      revision=b.revision(), intent={})
        preview = call(b, "activationPreview", **review)
        call(b, "activate", digest=preview["digest"], requestID=uid(), **review)
        catalog = call(c, "catalog", area=area)
        source = center["binding"](catalog, "connector")
        view = center["binding"](catalog, "view")
        before = center["events"](a, view)
        row = dict(date="2030-04-01", title="Synthetic", id="test", time="09:15", timeZone="UTC")
        intent = call(b, "invoke", **center["page"](view), requestID=uid(), readOnly=False, operation="commit",
                      input=dict(records=[row], revision=before["revision"]))
        approval = dict(center["page"](view), approval=intent["approval"])
        review = call(c, "approve", **approval, inspect=True)
        call(c, "approve", **approval, allow=True, reviewDigest=review["reviewDigest"])
        expected = center["events"](c, view)
        assert expected["total"] == 1

        def rules(peer):
            return call(peer, "catalog", area=area)["rules"]

        def observed(start, stage, count, results):
            if windows:
                center["wait_windows"](peers, start, stage, windows=2, connected=True, interrupted=False,
                                       rules=count, automationResults=results)

        if windows:
            for peer in peers:
                assert peer.ask("openWindows", area=area, local=peer == a)
            observed(time.monotonic(), "initial", 0, 0)
            assert [p.ask("windows")["local"] for p in peers] == [True, False, False]

        for creator, runner, label in [(a, b, "A/B"), (b, a, "B/A"), (a, b, "A exited/B")]:
            start = time.monotonic()
            edit(creator, "automate", binding=source["id"], operation="list", timeZone="UTC",
                 trigger="manual", name="Synthetic", budget=3, input={}, workspaceID=a.workspace,
                 expectedHost=a.id)
            observed(start, label + " create", 1, 0)
            rule, = rules(c)
            assert rule["creator"] == creator.id and rule["executor"] == a.id
            if label == "A exited/B":
                local.close()
                peers = [b, c]
            request = dict(rule=rule["id"], requestID=uid(), ruleVersion=rule["version"], workspaceID=a.workspace)
            start = time.monotonic()
            assert call(runner, "runRule", **request)["status"] == "queued"
            assert call(c, "runRule", **request)["status"] == "duplicate"
            observed(start, label + " saved", 1, 1)
            wait_for(lambda: rules(c)[0]["status"] == "completed", "Missing persisted result")
            for peer in peers:
                saved, = rules(peer)
                assert saved["result"] == expected and saved["spent"] == 1 and saved["modelCalls"] == 0
                assert not {"workspaceResultPin", "events", "lock", "input"}.intersection(saved)
            if len(peers) == 2:
                server.stop()
                server.start()
                assert all(rules(p)[0]["result"] == expected for p in peers)
            start = time.monotonic()
            edit(c, "pauseRule", rule=rule["id"], ruleVersion=1, enabled=False)
            observed(start, label + " pause", 1, 0)
            for peer in peers:
                paused, = rules(peer)
                assert paused["editedBy"] == c.id and paused["version"] == 2
                assert not paused["enabled"] and "result" not in paused
            runner.reject("runRule", **request)
            runner.reject("pauseRule", rule=rule["id"], ruleVersion=1, enabled=True,
                          revision=runner.revision())
            edit(runner, "pauseRule", rule=rule["id"], ruleVersion=2, enabled=True)
            resumed, = rules(c)
            assert resumed["editedBy"] == resumed["approvedBy"] == runner.id
            assert resumed["enabled"] and resumed["version"] == 3 and "result" not in resumed
            start = time.monotonic()
            edit(c, "removeRule", rule=rule["id"], ruleVersion=3)
            observed(start, label + " remove", 0, 0)
            assert all(not rules(p) for p in peers)
            assert center["events"](runner, view) == expected
            print("PASS", label, "C reconciled single execution, identical data, pause/resume/delete", flush=True)
        b.ask("revoke", id=c.id)
        assert c.send("manage", operation="catalog", body=dict(area=area)) == {"http": 401}
        print("PASS host restart without desktop A, C revoked, synthetic workspace only", flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aides-automation-", dir="/private/tmp") as folder:
        exercise(Path(folder), Path(sys.argv[1]).resolve(), "--transport-only" not in sys.argv)
