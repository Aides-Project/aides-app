#!/usr/bin/env python3
"""Calendar 1.4.0 dual-source isolation using an ephemeral host and a synthetic Apple bridge."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time

paired = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
api = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
uid, call, edit, denied, page, events = (paired[k] for k in ("uid", "call", "edit", "denied", "page", "events"))
operations = ["list", "get", "create", "update", "delete"]


class CalendarTarget:
    """No EventKit or system account. This peer can only answer one synthetic request at a time."""
    def __init__(self, server, anon, workspace):
        session = anon.post("/pair", dict(name="Same Mac", code=server.invite()))
        self.api = api["Client"](server.port, session["token"])
        self.id = session["deviceID"]
        self.workspace = workspace
        self.session = uid()

    def post(self, action, **fields):
        return self.api.post("/apple-bridge", dict(version=1, workspace=self.workspace, session=self.session,
                                                   action=action, **fields))

    def register(self, access):
        self.session = uid()
        service = dict(profile="apple.calendar", access=access, operations=operations)
        self.post("register", capabilities=dict(os="Synthetic", session="interactive", version="0.8.2", services=[service]))

    def reply(self, origin, operation, value, approver=None, expected=None):
        ticket = api["wait_for"](lambda: self.post("poll").get("ticket"), "No Apple request", timeout=4)
        claim = self.post("claim", ticket=ticket)
        request = claim["invocation"]
        assert request["profile"] == "apple.calendar" and request["operation"] == operation
        assert request["target"] == self.id and request["origin"] == origin.id
        assert request["authorization"] == (operation == "selectSource")
        assert request["mutation"] == bool(approver) and request.get("approver") == (approver and approver.id)
        assert not request["resource"] if request["authorization"] else request["resource"] == "opaque-test"
        if expected is not None:
            assert request["input"] == expected
        self.post("check", ticket=ticket, lease=claim["lease"])
        if callable(value):
            value = value()
        self.post("complete", ticket=ticket, lease=claim["lease"], result=dict(value=value))


def exercise(root, products):
    data = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.4.0.zip").read_bytes()
    assert hashlib.sha256(data).hexdigest() == "e2dc2b7fbab16f483c695a7941f0a911365c1c1082d2c1b674afc540155fa3b9"
    server = api["IsolatedServer"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    bundle = products / "AidesDesktopTests.xctest"
    (root / "AidesPackageTests.xctest").symlink_to(bundle if bundle.is_dir() else products / "AidesPackageTests.xctest")
    with ExitStack() as stack:
        stack.callback(server.stop)
        anon = server.start()
        a, b, c = [stack.enter_context(paired["desktop"](root, server, n)) for n in "ABC"]
        area = uid()
        a.ask("area", body=dict(id=area, name="Synthetic", icon="book"))
        target = CalendarTarget(server, anon, a.workspace)
        for p in (a, b, c):
            p.ask("openWindows", area=area, local=p == a)
        start = time.monotonic()
        package = edit(b, "install", zip=base64.b64encode(data).decode())
        setup = dict(activationVersion=1, version="1.4.0", workspaceID=a.workspace, area=area,
                     installation=package["installation"], generation=package["generation"], revision=b.revision(),
                     intent={})
        preview = call(b, "activationPreview", **setup)
        sources = {row["entry"]: row for row in preview["entries"] if row["kind"] == "connector"}
        assert sources["calendar"]["status"] == "ready" and sources["applecalendar"]["status"] == "needsChoice"
        call(b, "activate", **setup, digest=preview["digest"], requestID=uid())
        catalog = paired["observe"]([b, a, c], start, "local ready, Apple pending", area, pages=1, members=1)
        view = paired["binding"](catalog, "view")
        assert view["entry"] == "calendar"
        revision = catalog["revision"]
        scope = dict(installation=package["installation"], area=area, operations=operations, enabled=True,
                     eligible=False, projects=[], kind="connector", entry="applecalendar", appleCloud=False)
        def select(origin, failure=None):
            ticket = origin.manage("appleSelect", scope=scope, target=target.id, revision=revision,
                                    hostCapabilities={"apple": 1}, generation=package["generation"])["ticket"]
            if not failure:
                target.reply(origin, "selectSource", {"resourceID": "opaque-test", "label": "Synthetic"})
            def complete():
                state = origin.manage("applePoll", ticket=ticket)
                assert state["target"] == target.id and "resourceID" not in state
                return state if state.get("failure") or state.get("label") else None
            result = api["wait_for"](complete, "No selection status", timeout=4)
            assert result.get("failure") == failure
            assert events(c, view)["total"] == 0 and origin.revision() == revision
            return ticket
        for status, failure in [(None, "offline"), ("denied", "unauthorized")]:
            if status:
                target.register(status)
            for actor in (a, b):
                select(actor, failure)
            print("A+B Apple", failure, "local reads unaffected", flush=True)
        target.register("authorized")
        ticket = select(b)
        setup.update(revision=revision, intent=dict(operations=dict(applecalendar=operations),
                     sources=dict(applecalendar=dict(scope, appleTicket=ticket))))
        preview = call(b, "activationPreview", **setup)
        commit = dict(setup, digest=preview["digest"], requestID=uid())
        assert denied(a, "activate", **commit) in (403, 409)
        # Leave the selected device idle past the server's heartbeat lifetime.
        time.sleep(12.3)
        denied(b, "activate", **commit)
        assert b.revision() == revision and events(a, view)["total"] == 0
        print("expired target heartbeat blocked activation, workspace retained", flush=True)
        target.register("authorized")
        b.manage("appleCancel", ticket=ticket)
        setup["intent"]["sources"]["applecalendar"]["appleTicket"] = select(b)
        preview = call(b, "activationPreview", **setup)
        start = time.monotonic()
        call(b, "activate", **setup, digest=preview["digest"], requestID=uid())
        catalog = paired["observe"]([b, a, c], start, "source recovered", area, pages=3, members=1)
        system, = [r for r in catalog["bindings"] if r["entry"] == "systemcalendar"]
        workspace, = [r for r in catalog["bindings"] if r["kind"] == "view" and r["entry"] == "calendar"]
        connector, = [r for r in catalog["bindings"] if r["entry"] == "applecalendar"]
        assert connector["apple"]["device"] == target.id and "resource" not in connector["apple"]
        assert workspace["id"] == view["id"] and events(c, workspace)["total"] == 0
        rows = [dict(id=hashlib.sha256(uid().encode()).hexdigest(), revision=hashlib.sha256(uid().encode()).hexdigest(),
                     title="Synthetic", start="2030-04-01T09:00:00Z", end="2030-04-01T09:30:00Z", timeZone="UTC",
                     location="", allDay=False, recurring=False, invitation=False, writable=True) for _ in range(2)]
        with ThreadPoolExecutor(1) as pool:
            def read_rows(actor):
                query = dict(start="2030-04-01", end="2030-04-02")
                read = pool.submit(actor.manage, "invoke", **page(system), requestID=uid(), readOnly=True,
                                   source="events", operation="list", input=query)
                target.reply(actor, "list", dict(items=rows), expected=query)
                assert read.result()["data"] == {"items": rows}
            for actor, other in ((a, b), (b, a)):
                read_rows(actor)
                row = rows[0]
                delete = dict(id=row["id"], revision=row["revision"], currentTitle=row["title"],
                              currentStart=row["start"], currentEnd=row["end"], currentTimeZone="UTC",
                              currentAllDay=False, span="this")
                proposal = actor.manage("invoke", **page(system), requestID=uid(), readOnly=False,
                                        source="remove", operation="delete", input=delete)
                lookup = dict(page(system), approval=proposal["approval"])
                review = c.manage("approve", inspect=True, **lookup)
                assert review["originDevice"] == actor.id and target.post("poll").get("ticket") is None
                decision = dict(lookup, reviewDigest=review["reviewDigest"], allow=True)
                result = pool.submit(c.manage, "approve", **decision)
                def remove():
                    assert rows.pop(0) == row
                    return dict(status="verified", readBack=True)
                target.reply(actor, "delete", remove, approver=c, expected=delete)
                assert result.result() == {"status": "ok"}
                c.reject("approve", **decision)
                assert target.post("poll").get("ticket") is None
                read_rows(other)
                print("Apple delete", actor.name, "review C, execution once, observed on", other.name, flush=True)
        assert not rows
        target.post("disconnect")
        assert events(c, workspace)["total"] == 0
        print("PASS three native clients, authorized host simulator on fourth identity, local calendar retained", flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-center-apple-calendar.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-center-apple-", dir="/private/tmp") as folder:
        exercise(Path(folder), Path(sys.argv[1]).resolve())
