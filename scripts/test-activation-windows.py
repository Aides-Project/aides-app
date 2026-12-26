#!/usr/bin/env python3
"""Drive actual area selection, activation, repair and navigation via native AX buttons."""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import sys
import tempfile

pairs = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
fixture = pairs["fixture"]
uid, edit, call, binding = (pairs[k] for k in ("uid", "edit", "call", "binding"))


def scenario(products, output, root, legacy, local, limited=False):
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == pairs["archive_hash"]
    output.mkdir(parents=True, exist_ok=True)
    bundle = products / "AidesDesktopTests.xctest"
    (root / "AidesPackageTests.xctest").symlink_to(bundle if bundle.exists() else products / "AidesPackageTests.xctest")
    server = fixture["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        peer = stack.enter_context(pairs["desktop"](root, server, "observer"))
        area = uid()
        for key, name in [(area, "Work · 工作"), (uid(), "Home · 家庭")]:
            peer.ask("area", body=dict(id=key, name=name, icon="book"))
        receipt = edit(peer, "install", zip=base64.b64encode(archive).decode())
        scope = dict(area=area, installation=receipt["installation"])
        if legacy:
            edit(peer, "join", **scope, workspaceID=peer.workspace, generation=receipt["generation"])
            edit(peer, "bind", binding=dict(scope, kind="connector", entry="calendar",
                 operations=["list", "commit", "agenda"], timeZone="UTC"))
            source = binding(call(peer, "catalog", area=area), "connector")
            edit(peer, "bind", binding=dict(scope, kind="widget", entry="agenda", connector=source["id"]))
        before = call(peer, "catalog", area=area)
        assert not before["datasets"] and len(before["bindings"]) == (2 if legacy else 0)
        env = dict(AIDES_PEER_CA=str(root / "observer/ca.der"), AIDES_PEER_PORT=str(peer.link.server_port),
                   AIDES_ACTIVATION_WINDOW=str(output), AIDES_TEST_AREA=area,
                   AIDES_LIMIT=str(int(limited)), AIDES_DARK=str(int(local != legacy)), AIDES_LOCAL=str(int(local)))
        with fixture["worker"](root, root, "AidesDesktopTests.ActivationWindowTests/testJoinOrRepair",
                               "AIDES_ACTIVATION_PIPE", env) as (pipe, _):
            assert pipe.write(server.invite().encode()) == 64
            assert pipe.readline() == b"opened\n", output.name
        after = call(peer, "catalog", area=area)
        assert after["revision"] == before["revision"] + 1
        assert len(after["bindings"]) == 4 and len(after["datasets"]) == 1
        assert not after["rules"]
        connector, widget = (binding(after, k) for k in ("connector", "widget"))
        assert set(connector["operations"]) == ({"list", "commit", "agenda"} if (legacy or limited) else
                                               {"list", "commit", "agenda", "schedule"})
        if legacy:
            assert connector["id"] == source["id"]
            assert widget["id"] == binding(before, "widget")["id"] and not widget.get("widgetLayout")
        else:
            assert widget["widgetLayout"]["hidden"]
        assert pairs["events"](peer, binding(after, "view"))["total"] == 0
        print(output.name, "area → confirm → open; peer read empty page; revision",
              before["revision"], "→", after["revision"], "operations", sorted(connector["operations"]), flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-activation-windows.py DEBUG_PRODUCTS OUTPUT")
    os.umask(0o077)
    for local in (False, True):
        for legacy in (False, True):
            name = ("local" if local else "remote") + ("-repair" if legacy else "-new")
            with tempfile.TemporaryDirectory(prefix="aides-activation-", dir="/private/tmp") as folder:
                scenario(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() / name, Path(folder), legacy, local)
    with tempfile.TemporaryDirectory(prefix="aides-activation-", dir="/private/tmp") as folder:
        scenario(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() / "limited", Path(folder),
                 legacy=False, local=False, limited=True)
