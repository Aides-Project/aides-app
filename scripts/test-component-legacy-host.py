#!/usr/bin/env python3
"""Run two current, separately paired desktop clients against a pre-retirement debug host.

AIDES_PILOT_PACKS=/fixtures python3 -I scripts/test-component-legacy-host.py OLD_SERVER NEW_PRODUCTS
"""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time

center = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
server_fixture = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
uid, call, denied = (center[k] for k in ("uid", "call", "denied"))


def exercise(root, old_binary, products):
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == center["archive_hash"]
    bundle = products / "AidesDesktopTests.xctest"
    (root / "AidesPackageTests.xctest").symlink_to(bundle if bundle.exists() else products / "AidesPackageTests.xctest")
    server = server_fixture["IsolatedServer"](old_binary, root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        anonymous = server.start()
        # An actual older client can legally set these restrictions here.
        # A current desktop must never send either action to this host.
        token = anonymous.post("/pair", dict(code=server.invite(), name="Legacy"))["token"]
        legacy = server_fixture["Client"](server.port, token)
        a, b = peers = [stack.enter_context(center["desktop"](root, server, n)) for n in "AB"]
        assert a.workspace == b.workspace and a.id != b.id and a.pid != b.pid
        area = uid()
        a.ask("area", body=dict(id=area, name="Synthetic", icon="book"))
        receipt = center["edit"](a, "install", zip=base64.b64encode(archive).decode())
        scope = dict(area=area, workspaceID=a.workspace)
        member = dict(scope, installation=receipt["installation"], generation=receipt["generation"])
        review = dict(member, revision=b.revision(), version="1.3.0", activationVersion=1, intent={})
        plan = call(b, "activationPreview", **review)
        call(b, "activate", **review, digest=plan["digest"], requestID=uid())
        for peer in peers:
            assert peer.ask("openWindows", area=area, local=peer == a)
        first = center["observe"](peers, time.monotonic(), "legacy initial", area, members=1, pages=1)
        assert first["componentPause"] == 1 and "componentsAlwaysOn" not in first
        for action, target in (("areaEnabled", scope), ("componentEnabled", member)):
            for enabled in (False, True):
                start = time.monotonic()
                revision = a.revision()
                request = dict(target, revision=revision, enabled=enabled)
                legacy.post("/components/manage", dict(request, action=action))
                snapshot = center["observe"](peers, start, f"legacy {action}={enabled}", area,
                                              members=1, pages=int(enabled))
                assert snapshot["revision"] == revision + 1
                for peer in peers:
                    assert denied(peer, action, **dict(request, enabled=not enabled, revision=revision + 1)) == 409
                    assert not peer.link.retired_writes and peer.revision() == revision + 1
        print("PASS old host restrictions reflected on two new clients; 8 stale commands, zero HTTP writes")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("usage: python3 -I scripts/test-component-legacy-host.py OLD_SERVER NEW_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-legacy-") as folder:
        exercise(Path(folder), Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
