#!/usr/bin/env python3
"""Exercise persistent paired desktop windows against an isolated debug server.

AIDES_PILOT_PACKS=/path/to/repositories /usr/bin/python3 -I scripts/test-center-pairs.py DEBUG_PRODUCTS
Only for mixed-version tests with a pre-retirement desktop, set AIDES_TEST_LEGACY_DESKTOP=1.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import threading
import time
import uuid

fixture = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))
archive_hash = "e104065c3275747caf589a3bbe8562e07176897a819cd248cdba3efd949eb4ee"


def uid():
    return str(uuid.uuid4()).upper()


class Desktop(fixture["Peer"]):
    def send(self, action, **args):
        # Worker channels use unbuffered sockets. A package can be larger
        # than the socket's send buffer, and write() may return short.
        body = memoryview(json.dumps(dict(action=action, **args)).encode() + b"\n")
        while body:
            sent = self.channel.write(body)
            assert sent
            body = body[sent:]
        return json.loads(self.channel.readline())


class Link(http.server.BaseHTTPRequestHandler):
    """Forward the sync stream and business requests. The official index is offline."""
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError):
            # A cancelled SwiftUI task closes its connection during a scope change.
            self.close_connection = True

    def forward(self):
        assert self.path.startswith("/api/v1/")
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length)
        if len(body) != length:
            # SwiftUI may cancel a stale read while it is still uploading.
            # Never forward a partial request.
            self.close_connection = True
            return
        op = json.loads(body) if self.path == "/api/v1/components/manage" else {}
        grid_probe = getattr(self.server, "grid_probe", None)
        if grid_probe and op.get("action") in ("widgetLayout", "widgetLayoutReceipt"):
            grid_probe.sending(op)
        if op.get("action") in ("areaEnabled", "componentEnabled"):
            self.server.retired_writes.append((op["action"], op.get("enabled")))
        if op.get("action") == "index" and not self.server.release.is_set():
            self.server.checking.set()
            if not self.server.release.wait(timeout=20):
                self.server.checking.clear()
        if self.server.offline or op.get("action") in ("index", "center") or (
                op.get("action") == "updates" and not op.get("cachedOnly")):
            self.send_error(503)
            return
        conn = http.client.HTTPConnection("127.0.0.1", self.server.upstream, timeout=40)
        try:
            headers = {key: self.headers[key] for key in ("Accept", "Content-Type", "Authorization") if key in self.headers}
            presentation = "X-Aides-Message-Presentation"
            if self.server.presentation and presentation in self.headers:
                headers[presentation] = self.headers[presentation]
            conn.request(self.command, self.path, body, headers)
            response = conn.getresponse()
            data = response.read()
            if grid_probe and op.get("action") in ("widgetLayout", "widgetLayoutReceipt"):
                if grid_probe.drop_reply(op, response.status):
                    self.close_connection = True
                    return
            if self.server.offline:
                self.send_error(503)
                return
            if response.status == 200:
                if self.path.startswith("/api/v1/sync/changes?"):
                    self.server.changes += 1
                if op.get("action") == "invoke" and op.get("operation") == "list" and op.get("source") == "rows":
                    self.server.page_revision = json.loads(data)["data"]["revision"]
            self.send_response(response.status)
            self.send_header("Content-Length", str(len(data)))
            for key in ("Content-Type", "X-Aides-Artifact", presentation):
                if key == presentation and not self.server.presentation:
                    continue
                if response.getheader(key):
                    self.send_header(key, response.getheader(key))
            self.end_headers()
            self.wfile.write(data)
        except (OSError, http.client.HTTPException):
            self.close_connection = True
        finally:
            conn.close()

    do_POST = do_GET = do_DELETE = do_PUT = do_PATCH = forward


@contextmanager
def desktop(root, server, name, presentation=True):
    folder = root / name
    folder.mkdir()
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Link) as link:
        link.upstream, link.offline, link.changes, link.page_revision = server.port, False, 0, None
        link.presentation = presentation
        link.retired_writes = []
        link.checking, link.release = threading.Event(), threading.Event()
        link.release.set()
        link.socket = fixture["make_tls"](folder).wrap_socket(link.socket, server_side=True)
        thread = threading.Thread(target=link.serve_forever, daemon=True)
        thread.start()
        try:
            env = dict(AIDES_PEER_PORT=str(link.server_port), AIDES_PEER_CA=str(folder / "ca.der"), AIDES_PAIR_WINDOWS="1")
            with fixture["worker"](root, folder, "AidesDesktopTests.PairedOAuthPeer/testPeer", "AIDES_PEER_PIPE", env) as worker:
                peer = Desktop(*worker)
                peer.name, peer.link = name, link
                peer.pair(server.invite(), "Same Mac")
                yield peer
        finally:
            link.shutdown()
            thread.join()


def call(peer, action, **body):
    return peer.ask("manage", operation=action, body=body)


def denied(peer, action, **body):
    result = peer.send("manage", operation=action, body=body)
    assert result.get("http") in (400, 403, 409), (action, result.get("http"))
    return result["http"]


def edit(peer, action, **body):
    return call(peer, action, revision=peer.revision(), **body)


def wait_windows(peers, start, stage, **expected):
    def wait(peer):
        while True:
            values = peer.ask("windows")
            delay = time.monotonic() - start
            if all(values.get(key) == value for key, value in expected.items()):
                return f"{peer.name}={round(delay * 1000)}"
            if delay > 16:
                raise RuntimeError(f"{stage} {peer.name} expected {expected} got {values}")
            time.sleep(.02)
    with ThreadPoolExecutor(len(peers)) as pool:
        times = list(pool.map(wait, peers))
    print(stage, "revision/layout", expected.get("revision", "-"), expected.get("layout", "-"),
          "window ms", *times, flush=True)


def observe(peers, start, stage, area, **expected):
    # Only the writer asks for a reference revision. The receivers must
    # update from their own subscriptions, even after a failed index read.
    catalog = call(peers[0], "catalog", area=area)
    wait_windows(peers, start, stage, windows=2, connected=True, interrupted=False,
                 center=catalog["revision"], revision=catalog["revision"], layout=catalog["widgetRevision"],
                 installed=len(catalog["installations"]), bindings=len(catalog["bindings"]),
                 datasets=len(catalog["datasets"]), enabled=catalog["areaEnabled"], **expected)
    return catalog


def binding(catalog, kind):
    row, = [row for row in catalog["bindings"] if row["kind"] == kind]
    return row


def page(row):
    return dict(area=row["area"], binding=row["id"], version=row["version"], presentationVersion=4)


def events(peer, view):
    # No "source" here. Proxy counters track *only* the window's data source.
    return call(peer, "invoke", **page(view), requestID=uid(), readOnly=True, operation="list", input={})["data"]


def calendar(peers, view):
    writer, editor, reviewer = peers
    record = dict(date="2030-04-01", title="Synthetic", id="test", time="09:15", timeZone="UTC")
    for peer in peers:
        peer.ask("windows", openPage=True)
    wait_windows(peers, time.monotonic(), "open", pageOpen=True)
    initial = events(writer, view)
    assert initial["total"] == 0
    for role, other, label in [(writer, editor, "create"), (editor, writer, "edit")]:
        before = events(other, view)
        if label == "edit":
            record.update(time="09:45", version=before["items"][0]["version"])
        proposal = call(role, "invoke", **page(view), requestID=uid(), readOnly=False, operation="commit",
                        input=dict(records=[record], revision=before["revision"]))
        assert events(other, view) == before
        lookup = dict(page(view), approval=proposal["approval"])
        review = call(reviewer, "approve", **lookup, inspect=True)
        assert review["originDevice"] == role.id
        assert denied(reviewer, "approve", **lookup, allow=True) == 409
        start = time.monotonic()
        result = call(reviewer, "approve", **lookup, reviewDigest=review["reviewDigest"], allow=True)
        assert result == {"status": "ok"}
        assert denied(reviewer, "approve", **lookup, reviewDigest=review["reviewDigest"], allow=True) == 409
        fresh = events(other, view)
        row, = fresh["items"]
        assert fresh["revision"] == before["revision"] + 1 and row["time"] == record["time"]
        assert row["version"] == record.get("version", 0) + 1 and row["id"] == record["id"]
        assert all(events(p, view) == fresh for p in peers)
        deadline = start + 10
        while any(p.link.page_revision != fresh["revision"] for p in peers) and time.monotonic() < deadline:
            time.sleep(.02)
        assert all(p.link.page_revision == fresh["revision"] for p in peers), (
            "Window source did not reload", [p.link.page_revision for p in peers], fresh["revision"])
        print(label, role.name, "approved by C once, three native page reads at revision", fresh["revision"],
              "within ms", round(1000 * (time.monotonic() - start)), flush=True)
    # Calendar 1.3.0 lacks a delete operation. A forged one cannot remove the event.
    statuses = [denied(p, "invoke", **page(view), requestID=uid(), readOnly=False,
                       operation="delete", input={"id": record["id"]}) for p in peers]
    assert statuses == [403, 403, 403] and events(writer, view) == fresh
    print("undeclared deletion denied", *statuses, flush=True)


def install_during_scan(writer, editor, archive):
    # An empty Center cannot check official updates. Hold its real index load
    # instead. Do not release the failed index request until the Area
    # has the new revision from its *real* subscription on the same desktop.
    wait_windows([editor], time.monotonic(), "before scan", installed=0, checking=False, loading=False)
    editor.link.checking.clear()
    editor.link.release.clear()
    try:
        editor.ask("windows", loadIndex=True)
        assert editor.link.checking.wait(timeout=5)
        start = time.monotonic()
        receipt = edit(writer, "install", zip=base64.b64encode(archive).decode())
        wait_windows([editor], start, "scan held", revision=writer.revision())
        assert editor.link.checking.is_set() and not editor.link.release.is_set()
    finally:
        editor.link.release.set()
    wait_windows([editor], start, "scan failed", loading=False, indexUnavailable=True, installed=1)
    return start, receipt


def permissions(peers, review, before):
    writer, editor, observer = peers
    prior = binding(before, "connector")
    selected = set(prior["operations"])
    # schedule proposes commit. Reducing writes must remove both operations.
    for actor, operations in [(editor, selected - {"commit", "schedule"}), (writer, selected)]:
        prepared = dict(review, revision=actor.revision(), intent={"operations": {"calendar": sorted(operations)}})
        preview = call(actor, "activationPreview", **prepared)
        connector = next(row for row in preview["entries"] if row["kind"] == "connector")
        assert connector["status"] == "ready" and set(connector["operations"]) == operations
        start = time.monotonic()
        call(actor, "activate", **prepared, digest=preview["digest"], requestID=uid())
        catalog = observe([actor, *(p for p in peers if p != actor)], start, "commit=" + str("commit" in operations),
                          review["area"], pages=1, members=1)
        current = binding(catalog, "connector")
        assert current["id"] == prior["id"] and set(current["operations"]) == operations
        view = binding(catalog, "view")
        saved = events(observer, view)
        assert saved["total"] == 1
        if "commit" not in operations:
            for peer in peers:
                assert denied(peer, "invoke", **page(view), requestID=uid(), readOnly=False, operation="commit",
                              input=dict(records=[saved["items"][0]], revision=saved["revision"])) == 403
            assert events(writer, view) == saved
    return view


def reject_retired(peers, member):
    area = member["area"]
    before = call(peers[0], "catalog", area=area)
    scope = dict(workspaceID=member["workspaceID"], area=area)
    assert before["areaEnabled"] and before["componentsAlwaysOn"] == 1 and "componentPause" not in before
    assert all(item["pausedComponentAreas"] == [] for item in before["installations"])
    assert all(item["pausedMemberAreas"] == [] for item in call(peers[-1], "catalog")["installations"])
    # A current desktop must stop a stale command before transport. A
    # legacy desktop sends the same four commands to the updated server.
    legacy = os.environ.get("AIDES_TEST_LEGACY_DESKTOP") == "1"
    expected = []
    assert all(legacy or not peer.link.retired_writes for peer in peers)
    offsets = [len(peer.link.retired_writes) for peer in peers]
    for action, fields in (("areaEnabled", scope), ("componentEnabled", member)):
        for enabled in (False, True):
            request = dict(fields, revision=before["revision"], enabled=enabled)
            with ThreadPoolExecutor(len(peers)) as pool:
                results = list(pool.map(lambda p: p.send("manage", operation=action, body=request), peers))
            assert all(result == {"http": 409} for result in results), action
            if legacy:
                expected.append((action, enabled))
            for peer, offset in zip(peers, offsets):
                assert peer.link.retired_writes[offset:] == expected
                after = call(peer, "catalog", area=area)
                for key in ("revision", "widgetRevision", "areaEnabled", "bindings", "datasets", "rules"):
                    assert before[key] == after[key], (peer.name, key)
    print("retired toggle conflicts", len(peers) * 4, "HTTP writes", len(peers) * len(expected),
          "revision unchanged", before["revision"], flush=True)


def change_view(actor, member, enabled):
    review = dict(member, version="1.3.0", activationVersion=1, revision=actor.revision(),
                  intent=dict(repair=True, enabled={"view:calendar": enabled}))
    plan = call(actor, "activationPreview", **review)
    call(actor, "activate", **review, digest=plan["digest"], requestID=uid())


def round_trip(peers, archive, area, other, legacy):
    writer, editor, observer = peers
    print("legacy" if legacy else "fresh", "installer", writer.name, "editor", editor.name, flush=True)
    if legacy:
        start = time.monotonic()
        receipt = edit(writer, "install", zip=base64.b64encode(archive).decode())
    else:
        start, receipt = install_during_scan(writer, editor, archive)
    member = dict(workspaceID=writer.workspace, area=area, installation=receipt["installation"],
                  generation=receipt["generation"])
    catalog = observe(peers, start, "install", area, pages=0, widgets=0, members=0, joined=0, indexUnavailable=True)
    assert len(catalog["installations"]) == 1 and not catalog["bindings"] and not catalog["datasets"]
    if legacy:
        start = time.monotonic()
        edit(writer, "join", **member)
        scope = dict(area=area, installation=receipt["installation"])
        edit(writer, "bind", binding=dict(scope, kind="connector", entry="calendar",
             operations=["list", "commit", "agenda"], timeZone="UTC"))
        source = binding(call(writer, "catalog", area=area), "connector")
        edit(writer, "bind", binding=dict(scope, kind="widget", entry="agenda", connector=source["id"]))
        catalog = observe(peers, start, "incomplete", area, pages=0, widgets=0, repair=0, members=1)
        assert not catalog["datasets"]
        old = binding(catalog, "widget")
        assert old["widgetLayout"]["hidden"]
    review = dict(member, version="1.3.0", activationVersion=1, revision=catalog["revision"],
                  intent={"repair": True} if legacy else {})
    preview = call(writer, "activationPreview", **review)
    commit = dict(review, digest=preview["digest"], requestID=uid())
    assert denied(editor, "activate", **commit) == 409
    assert writer.revision() == review["revision"]
    start = time.monotonic()
    result = call(writer, "activate", **commit)
    assert call(writer, "activationReceipt", **commit) == result
    assert denied(editor, "activationReceipt", **commit) == 409
    catalog = observe(peers, start, "repair" if legacy else "activate", area,
                      pages=1, widgets=0, repair=0, members=1, joined=1)
    assert len(catalog["datasets"]) == 1 and catalog["revision"] == review["revision"] + 1
    dataset = catalog["datasets"][0]["id"]
    card = binding(catalog, "widget")
    connector = binding(catalog, "connector")
    if legacy:
        assert card["id"] == old["id"] and source["id"] == connector["id"]
        assert "schedule" not in connector["operations"]
    else:
        assert set(connector["operations"]) == {"list", "agenda", "commit", "schedule"}
    assert card["widgetLayout"]["hidden"]
    # Both activation and explicit bindings start off the dashboard. Leave
    # the repaired case visible to check that independent edits preserve it.
    changes = [(False, editor), (True, writer)]
    if legacy:
        changes.append((False, editor))
    for hidden, actor in changes:
        start = time.monotonic()
        grid = catalog["widgetGrid"]
        entry, = grid["items"]
        assert entry["binding"] == card["id"]
        row = {key: entry[key] for key in ("id", "binding", "version", "generation", "size")}
        layout = dict(area=area, revision=catalog["revision"], widgetRevision=catalog["widgetRevision"],
                      requestID=uid(), workspaceID=actor.workspace, layoutVersion=3, columns=4,
                      areaRevision=grid["areaRevision"], items=[dict(row, hidden=hidden, row=0, column=0)])
        call(actor, "widgetLayout", **layout)
        assert denied(observer, "widgetLayout", **layout) == 409
        catalog = observe([actor, *(p for p in peers if p != actor)], start, f"hidden={hidden}", area,
                          widgets=int(not hidden), pages=1)
        assert catalog["revision"] == layout["revision"] and catalog["widgetRevision"] == layout["widgetRevision"] + 1
        assert binding(catalog, "connector") == connector
    observer.ask("windows", area=other)
    wait_windows([observer], time.monotonic(), "other area", pages=0, widgets=0, members=0)
    observer.ask("windows", area=area)
    wait_windows([observer], time.monotonic(), "restore area", pages=1, members=1)
    view = binding(catalog, "view")
    calendar(peers, view)
    view = permissions(peers, review, catalog)
    reject_retired(peers, member)
    previous = call(writer, "catalog", area=area)
    start = time.monotonic()
    observer.link.offline = True
    change_view(editor, member, False)
    assert denied(writer, "leave", **member, revision=previous["revision"]) == 409
    disabled = observe([editor, writer], start, "view off", area, widgets=int(legacy), pages=0, pageOpen=False)
    assert disabled["revision"] == previous["revision"] + 1
    assert not binding(disabled, "view")["configuredEnabled"]
    for peer in (writer, editor):
        assert denied(peer, "page", **page(view)) == 403
    wait_windows([observer], start, "C offline", interrupted=True)
    start = time.monotonic()
    change_view(writer, member, True)
    observe([writer, editor], start, "view on", area, pages=1, widgets=int(legacy))
    observer.link.offline = False
    catalog = observe(peers, start, "C recovered", area, pages=1, widgets=int(legacy))
    for snapshot in (disabled, catalog):
        for kind in ("widget", "connector", "skill"):
            assert binding(snapshot, kind) == binding(previous, kind)
        assert snapshot["widgetRevision"] == previous["widgetRevision"]
    assert events(observer, binding(catalog, "view"))["total"] == 1
    assert denied(writer, "page", **page(view)) == 403
    start = time.monotonic()
    # Each sender has a valid request. Exactly one membership edit can win.
    request = dict(member, revision=catalog["revision"])
    with ThreadPoolExecutor(len(peers)) as pool:
        results = list(pool.map(lambda p: p.send("manage", operation="leave", body=request), peers))
    assert sum("ok" in r for r in results) == 1 and results.count({"http": 409}) == 2
    left = observe(peers, start, "leave race", area, pages=0, widgets=0, members=0, joined=0)
    assert left["revision"] == request["revision"] + 1
    start = time.monotonic()
    edit(editor, "join", **member)
    again = observe([editor, writer, observer], start, "rejoin", area, pages=0, widgets=0, members=1, joined=1)
    assert not again["bindings"] and again["datasets"][0]["id"] == dataset
    assert denied(observer, "page", **page(binding(catalog, "view"))) == 403
    start = time.monotonic()
    edit(writer, "uninstall", installation=receipt["installation"])
    catalog = observe(peers, start, "uninstall", area, pages=0, widgets=0, members=0)
    assert not catalog["installations"]
    saved = call(observer, "export", dataset=dataset)["data"]["records"]["events"]
    assert len(saved) == 1 and saved[0]["time"] == "09:45"
    edit(editor, "deleteDataset", dataset=dataset, area=area)
    assert not call(observer, "catalog", area=area)["datasets"]


def run(products, root):
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == archive_hash
    bundle = products / "AidesDesktopTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesPackageTests.xctest"
    assert bundle.exists()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    server = fixture["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        local = stack.enter_context(ExitStack())
        a = local.enter_context(desktop(root, server, "A"))
        b, c = (stack.enter_context(desktop(root, server, n)) for n in "BC")
        peers = [a, b, c]
        assert len({p.id for p in peers}) == len({p.pid for p in peers}) == 3
        assert len({p.workspace for p in peers}) == 1
        area, other = uid(), uid()
        for key, name in [(area, "Work"), (other, "Other")]:
            a.ask("area", body=dict(id=key, name=name, icon="book"))
        for peer in peers:
            assert peer.ask("openWindows", area=area, local=peer == a)
        observe(peers, time.monotonic(), "initial", area, pages=0, widgets=0, members=0)
        assert [p.ask("windows")["local"] for p in peers] == [True, False, False]
        def board(p, action="poll", **fields):
            reply = p.ask("device", body=dict(workspace=p.workspace, action=action, **fields))
            assert reply["folderProtocol"] == 1
            return reply["board"]
        profile = dict(id=b.id, alias="Same Mac", version=1, lastSeen="2026-01-01T00:00:00Z")
        board(b, "register", profile=profile)
        for host in (False, True):
            if host:
                proof = subprocess.check_output([str(server.binary), "desktop-proof", a.workspace, a.id],
                                                env=server.environment, text=True, timeout=10, stderr=subprocess.PIPE)
                board(a, "register", profile=dict(profile, id=a.id), localProof=proof.strip())
            for first, second in [(b, a), (a, b)]:
                for legacy in (False, True):
                    assert all(board(peer).get("host") == (a.id if host else None) for peer in peers)
                    print("resource host", "verified A" if host else "absent", flush=True)
                    round_trip([first, second, c], archive, area, other, legacy)
            receipt = edit(b, "install", zip=base64.b64encode(archive).decode())
            member = dict(area=area, workspaceID=b.workspace, installation=receipt["installation"],
                          generation=receipt["generation"])
            print("restart with open windows", flush=True)
            server.stop()
            server.start()
            start = time.monotonic()
            edit(b, "join", **member)
            observe([b, a, c], start, "restart+join", area, pages=0, members=1)
            edit(a, "leave", **member)
            if not host:
                edit(a, "uninstall", installation=member["installation"])
        assert all(p.link.changes > 0 for p in peers)
        print("successful sync pages", *(p.link.changes for p in peers), flush=True)
        local.close()
        start = time.monotonic()
        edit(b, "join", **member)
        observe([b, c], start, "A closed; B joined", area, pages=0, members=1)
        start = time.monotonic()
        b.ask("revoke", id=c.id)
        wait_windows([c], start, "C revoked", connected=False, installed=0)
        assert c.send("sync") == c.send("manage", operation="catalog", body={}) == {"http": 401}
        edit(b, "leave", **member)
        assert not call(b, "catalog", area=area)["installations"][0]["memberAreas"]
        print("PASS A exited, S live, B still writes; revoked C fails bootstrap and catalog", flush=True)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-center-pairs.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-paired-center-", dir=os.environ.get("TMPDIR", "/private/tmp")) as folder:
        run(Path(sys.argv[1]).resolve(), Path(folder))
