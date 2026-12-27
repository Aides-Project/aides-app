#!/usr/bin/env python3
"""Exercise one Calendar installation in two Areas using isolated paired desktops.

AIDES_PILOT_PACKS=/path/to/fixtures /usr/bin/python3 -I scripts/test-component-lifecycle.py DEBUG_PRODUCTS [PNG_DIR]
Supply PNG_DIR for an additional paired process to cancel and confirm the actual native alerts.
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

pairs = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
fixture = pairs["fixture"]
uid, call, edit, denied, observe = (pairs[k] for k in ("uid", "call", "edit", "denied", "observe"))
binding, page, events = (pairs[k] for k in ("binding", "page", "events"))


def activate(writer, other, scope, **intent):
    review = dict(scope, revision=writer.revision(), version="1.3.0", activationVersion=1, intent=intent)
    plan = call(writer, "activationPreview", **review)
    # Previewing (and abandoning) the change cannot mutate either client.
    previous = call(other, "catalog", area=scope["area"])
    assert other.revision() == review["revision"]
    assert call(writer, "activationPreview", **review)["digest"] == plan["digest"]
    assert call(other, "catalog", area=scope["area"])["bindings"] == previous["bindings"]
    update = dict(review, digest=plan["digest"], requestID=uid())
    assert denied(other, "activate", **update) == 409
    saved = call(writer, "activate", **update)
    assert call(writer, "activationReceipt", **update) == saved
    assert other.revision() == review["revision"] + 1
    return call(other, "catalog", area=scope["area"])


def seed(writer, reviewer, catalog, title):
    view = binding(catalog, "view")
    record = dict(id="example", date="2030-04-01", time="09:15", timeZone="UTC", title=title)
    prior = events(reviewer, view)
    assert prior["total"] == 0
    proposal = call(writer, "invoke", **page(view), requestID=uid(), readOnly=False,
                    operation="commit", input=dict(revision=prior["revision"], records=[record]))
    lookup = dict(page(view), approval=proposal["approval"])
    review = call(reviewer, "approve", **lookup, inspect=True)
    assert review["originDevice"] == writer.id and events(reviewer, view) == prior
    assert call(reviewer, "approve", **lookup, allow=True, reviewDigest=review["reviewDigest"]) == {"status": "ok"}
    assert denied(reviewer, "approve", **lookup, allow=True, reviewDigest=review["reviewDigest"]) == 409
    saved = events(writer, view)
    assert saved["total"] == 1 and saved["items"][0]["title"] == title and events(reviewer, view) == saved
    dataset, = catalog["datasets"]
    return dataset["id"], saved


def confirm(root, server, peer, area, output, action):
    output.mkdir(parents=True, exist_ok=True)
    env = dict(AIDES_PEER_CA=str(root / peer.name / "ca.der"), AIDES_PEER_PORT=str(peer.link.server_port),
               AIDES_LIFECYCLE_WINDOW=str(output), AIDES_TEST_AREA=area, AIDES_LIFECYCLE_ACTION=action)
    before = call(peer, "catalog", area=area)
    with fixture["worker"](root, root, "AidesDesktopTests.ComponentLifecycleWindowTests/testConfirmation",
                           "AIDES_LIFECYCLE_PIPE", env) as (pipe, _):
        assert pipe.write(server.invite().encode()) == 64
        assert pipe.readline() == b"cancelled\n"
        after = call(peer, "catalog", area=area)
        for key in ("revision", "bindings", "installations", "datasets"):
            assert after[key] == before[key], (action, "cancel", key)
        assert pipe.write(bytes([1])) == 1
        assert pipe.readline() == b"confirmed\n"
    assert peer.revision() == before["revision"] + 1
    print(action, "cancel preserved revision and grants; confirmed once", flush=True)


def exercise(products, root, output):
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == pairs["archive_hash"]
    bundle = products / "AidesDesktopTests.xctest"
    (root / "AidesPackageTests.xctest").symlink_to(bundle if bundle.exists() else products / "AidesPackageTests.xctest")
    server = fixture["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        a, b = peers = [stack.enter_context(pairs["desktop"](root, server, name)) for name in "AB"]
        assert a.workspace == b.workspace and a.id != b.id and a.pid != b.pid
        coding, design = uid(), uid()
        for area, name in [(coding, "Coding"), (design, "Design")]:
            a.ask("area", body=dict(id=area, name=name, icon="book"))
        for peer in peers:
            assert peer.ask("openWindows", area=coding, local=peer == a)
        observe(peers, time.monotonic(), "empty", coding, members=0, pages=0)
        assert [p.ask("windows")["local"] for p in peers] == [True, False]
        start = time.monotonic()
        receipt = edit(a, "install", zip=base64.b64encode(archive).decode())
        scope = dict(workspaceID=a.workspace, area=coding, installation=receipt["installation"],
                     generation=receipt["generation"])
        observe(peers, start, "installed", coding, members=0, joined=0)
        start = time.monotonic()
        first = activate(b, a, scope)
        observe(peers, start, "B enabled Coding", coding, members=1, joined=1, pages=1)
        start = time.monotonic()
        second = activate(a, b, dict(scope, area=design))
        observe(peers, start, "A enabled Design", coding, members=1, joined=2, pages=1)
        old_page, other_page = (binding(catalog, "view") for catalog in (first, second))
        old_data, coding_rows = seed(b, a, first, "Coding demo")
        other_data, design_rows = seed(a, b, second, "Design demo")
        assert old_data != other_data

        def check_data():
            for p in peers:
                for key, expected in ((old_data, coding_rows), (other_data, design_rows)):
                    rows = call(p, "export", dataset=key)["data"]["records"]["events"]
                    assert rows == expected["items"]

        def check_design():
            for p in peers:
                current = call(p, "catalog", area=design)
                assert binding(current, "view") == other_page
                assert events(p, other_page) == design_rows

        check_data()
        start = time.monotonic()
        disabled = activate(a, b, scope, repair=True, enabled={"view:calendar": False})
        observe(peers, start, "Coding page off", coding, members=1, joined=2, pages=0)
        assert not binding(disabled, "view")["enabled"]
        for kind in ("widget", "skill", "connector"):
            assert binding(disabled, kind) == binding(first, kind)
        for peer in peers:
            assert denied(peer, "page", **page(binding(disabled, "view"))) == 403
        check_design()
        pairs["reject_retired"](peers, scope)
        start = time.monotonic()
        restored = activate(b, a, scope, repair=True, enabled={"view:calendar": True})
        observe(peers, start, "Coding page on", coding, members=1, joined=2, pages=1)
        assert events(a, binding(restored, "view")) == coding_rows
        assert denied(b, "page", **page(old_page)) == 403
        for kind in ("widget", "skill", "connector"):
            assert binding(restored, kind) == binding(first, kind)
        check_design()
        check_data()
        start = time.monotonic()
        if output:
            confirm(root, server, b, coding, output, "leave")
        else:
            edit(b, "leave", **scope)
        left = observe(peers, start, "removed from Coding", coding, members=0, joined=1, pages=0)
        assert not left["bindings"] and len(left["installations"]) == 1
        check_design()
        check_data()
        start = time.monotonic()
        edit(a, "join", **scope)
        joined = observe(peers, start, "rejoined without grants", coding, members=1, joined=2, pages=0)
        assert not joined["bindings"]
        for peer in peers:
            assert denied(peer, "page", **page(old_page)) == 403
        check_design()
        start = time.monotonic()
        if output:
            confirm(root, server, a, coding, output, "uninstall")
        else:
            edit(a, "uninstall", installation=scope["installation"])
        cleared = observe(peers, start, "workspace uninstall", coding, members=0, joined=0, pages=0)
        assert not cleared["installations"] and not cleared["bindings"]
        for peer in peers:
            assert not call(peer, "catalog", area=design)["bindings"]
            assert denied(peer, "page", **page(other_page)) == 403
        check_data()
        print("PASS: both clients exported both distinct approved records after uninstall", flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) not in (2, 3):
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-component-lifecycle.py DEBUG_PRODUCTS [PNG_DIR]")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-lifecycle-", dir=os.environ.get("TMPDIR", "/private/tmp")) as temp:
        exercise(Path(sys.argv[1]).resolve(), Path(temp), Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else None)
