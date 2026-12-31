#!/usr/bin/env python3
"""Exercise three subscribed macOS Dashboards against a disposable debug host.

AIDES_PILOT_PACKS=/path/to/fixtures /usr/bin/python3 -I scripts/test-widget-grid-pairs.py DEBUG_PRODUCTS [SERVER_PRODUCTS]
Uses authenticated desktop transports, native SwiftUI sizing and the real editing
queue; this does not drive pointer gestures or emulate two physical Macs.
"""
import base64
from contextlib import ExitStack, contextmanager
import hashlib
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import threading
import time

lifecycle = runpy.run_path(str(Path(__file__).with_name("test-component-lifecycle.py")))
pairs = lifecycle["pairs"]
uid, call, edit, binding = (pairs[k] for k in ("uid", "call", "edit", "binding"))
FOOTPRINT = {"small": (1, 1), "medium": (1, 2), "large": (2, 2)}
WIDTH = {2: 460, 4: 860}


class Probe:
    """Faults are confined to one paired proxy. Never capture auth headers."""

    def __init__(self):
        self.writes = []
        self.results = []
        self.drop_next = False
        self.held = threading.Event()
        self.release = threading.Event()
        self.release.set()

    def sending(self, op):
        if op["action"] == "widgetLayout":
            self.writes.append(op)
            self.held.set()
            assert self.release.wait(timeout=20)

    def drop_reply(self, op, status):
        self.results.append((op["action"], status, op.get("requestID")))
        if op["action"] == "widgetLayout" and self.drop_next and status == 200:
            self.drop_next = False
            return True
        return False

    @contextmanager
    def delay(self):
        self.held.clear()
        self.release.clear()
        try:
            yield
        finally:
            self.release.set()


def register_host(server, peer):
    proof = subprocess.check_output([str(server.binary), "desktop-proof", peer.workspace, peer.id],
                                    env=server.environment, text=True, timeout=10, stderr=subprocess.PIPE)
    profile = dict(id=peer.id, alias="Same Mac", version=1, lastSeen="2026-01-01T00:00:00Z")
    reply = peer.ask("device", body=dict(action="register", workspace=peer.workspace, profile=profile,
                                          localProof=proof.strip()))
    assert reply["folderProtocol"] == 1 and reply["board"]["host"] == peer.id


def seed(server, archive, a, b):
    register_host(server, a)
    area, other = uid(), uid()
    for key, name in [(area, "Work"), (other, "Home")]:
        a.ask("area", body=dict(id=key, name=name, icon="book"))
    receipt = edit(a, "install", zip=base64.b64encode(archive).decode())
    scope = dict(workspaceID=a.workspace, installation=receipt["installation"], generation=receipt["generation"])
    lifecycle["activate"](a, b, dict(scope, area=other))
    catalog = lifecycle["activate"](b, a, dict(scope, area=area))
    assert binding(catalog, "widget")["widgetLayout"]["hidden"]
    # Two additional authorized instances of the same definition. Leave
    # the three hidden via the legacy writer, then upgrade on first placement.
    for name in ("Second", "Third"):
        edit(b, "bind", binding=dict(area=area, installation=scope["installation"], name=name,
                                     kind="widget", entry="agenda", connector=binding(catalog, "connector")["id"]))
    catalog = call(a, "catalog", area=area)
    rows = [dict(id=item["id"], version=item["version"], name="", size="medium", hidden=True)
            for item in catalog["widgetGrid"]["items"]]
    assert len(rows) == 3
    edit(a, "widgetLayout", area=area, widgetRevision=catalog["widgetRevision"], items=rows)
    return area, other, [item["id"] for item in rows]


def inspect(peer, **fields):
    return peer.ask("windows", grid=fields)["grid"]


def submit(peer, *edits, expected=None):
    state = inspect(peer, edits=edits)
    assert state["accepted"] == (expected or [True] * len(edits)), (peer.name, state["accepted"])
    return state


def move(peer, key, row, column):
    return submit(peer, dict(action="move", id=key, row=row, column=column, token=inspect(peer)["token"]))


def projection(grid):
    """Compare rows by binding identity. Independently validate occupied cells."""
    cells, items = set(), {}
    for item in grid["items"]:
        key = item["id"]
        assert key not in items
        items[key] = (item["size"], item["name"], item["hidden"], item.get("row"), item.get("column"))
        if item["hidden"]:
            continue
        height, width = FOOTPRINT[item["size"]]
        for r in range(item["row"], item["row"] + height):
            for c in range(item["column"], item["column"] + width):
                assert 0 <= c < grid["columns"] and 0 <= r < 4096 and (r, c) not in cells
                cells.add((r, c))
    return items


def await_grid(peer, revision, columns):
    deadline = time.monotonic() + 18
    while True:
        state = peer.ask("windows", grid={})
        grid = state.get("grid", {})
        if (state.get("layout") == revision and grid.get("columns") == columns
                and grid["canEdit"] and not grid["busy"] and not grid["pending"]
                and state["connected"] and not state["interrupted"]):
            return grid
        if time.monotonic() > deadline:
            raise AssertionError((peer.name, revision, columns, state.get("layout"), grid.get("columns"),
                                  grid.get("busy"), grid.get("warning"), state.get("interrupted")))
        time.sleep(.03)


def check(peers, area, revision, stage, preview=None):
    # Wait for the subscription first. No transport call may drive the
    # observed window or advance its cursor as a side effect of the test.
    grids = [await_grid(p, revision, p.columns) for p in peers]
    snapshots = [call(p, "catalog", area=area) for p in peers]
    catalog = snapshots[0]
    stored = catalog["widgetGrid"]
    assert stored["version"] == 2 and catalog["widgetRevision"] == revision
    assert all(s["widgetGrid"] == stored and s["revision"] == catalog["revision"] for s in snapshots)
    expected = projection(stored)
    if preview:
        assert stored["columns"] == preview["columns"] and expected == projection(preview), stage
    seen = {}
    for grid in grids:
        items = projection(grid)
        assert {k: v[:3] for k, v in items.items()} == {k: v[:3] for k, v in expected.items()}
        if grid["columns"] == stored.get("columns"):
            assert items == expected
        assert seen.setdefault(grid["columns"], items) == items
    print(stage, "revision", revision, "stored width", stored.get("columns", "legacy"),
          "columns", *(g["columns"] for g in grids), flush=True)
    return catalog


def resize(peer, columns):
    peer.columns = columns
    inspect(peer, width=WIDTH[columns])


def prepare(peers, area):
    for peer in peers:
        peer.probe = peer.link.grid_probe = Probe()
        assert peer.ask("openWindows", area=area, local=peer == peers[0])
    initial = pairs["observe"](peers, time.monotonic(), "subscribed", area, widgets=0)
    assert [p.ask("windows")["local"] for p in peers] == [True, False, False]
    for peer, columns in zip(peers, (4, 4, 2)):
        resize(peer, columns)
    return initial


def change_other_area(peer, area, previous, expected_revision):
    # The global revision is stale, but this Area has had no intervening
    # edit. Its one authorized instance must remain independent of Work.
    grid = previous["widgetGrid"]
    item, = grid["items"]
    assert item["hidden"] and previous["widgetRevision"] < expected_revision - 1
    row = {key: item[key] for key in ("id", "version", "generation")}
    row.update(name="Other only", hidden=False, size="small", row=0, column=1)
    result = call(peer, "widgetLayout", area=area, revision=previous["revision"], layoutVersion=2,
                  widgetRevision=previous["widgetRevision"], areaRevision=grid["areaRevision"],
                  requestID=uid(), workspaceID=peer.workspace, columns=2, items=[row])
    assert result["areaRevision"] == result["widgetRevision"] == expected_revision
    latest = call(peer, "catalog", area=area)
    assert projection(latest["widgetGrid"]) == {row["id"]: ("small", "Other only", False, 0, 1)}


def exercise(server, peers, area, other, ids):
    a, b, c = peers
    x, y, z = ids
    initial = prepare(peers, area)
    other_snapshot = call(c, "catalog", area=other)
    rev = initial["widgetRevision"]
    check(peers, area, rev, "three hidden")
    placements = [dict(action="place", id=key, size=size) for key, size in zip(ids, FOOTPRINT)]
    preview = submit(b, placements[0], *placements, expected=[True, False, True, True])
    assert set(preview["pending"]) == set(ids)
    rev += 3
    first = check(peers, area, rev, "three placements; one duplicate suppressed", preview)
    assert len(b.probe.writes) == 3
    assert not a.probe.writes and not c.probe.writes
    assert [projection(preview)[key][3:] for key in ids] == [(0, 0), (0, 1), (1, 0)]
    legacy = [{key: row[key] for key in ("id", "version", "size", "hidden", "name")}
              for row in first["widgetGrid"]["items"]]
    assert pairs["denied"](b, "widgetLayout", area=area, revision=initial["revision"],
                           widgetRevision=rev, items=legacy) == 409
    # The two-column peer must reflow the medium card without writing it.
    assert projection(inspect(c))[y][3:] != projection(preview)[y][3:]
    token = inspect(c)["token"]
    resize(c, 4)
    check(peers, area, rev, "widen restores anchors", preview)
    submit(c, dict(action="move", id=x, row=4, column=3, token=token), expected=[False])
    resize(c, 2)
    check(peers, area, rev, "narrow projection only", preview)
    assert not c.probe.writes

    moved = move(a, z, 0, 0)
    assert all(projection(moved)[k] != projection(preview)[k] for k in ids)
    rev += 1
    check(peers, area, rev, "host displaced two neighbours", moved)
    assert inspect(a)["canUndo"] and not inspect(b)["canUndo"]
    restored = submit(a, dict(action="undo"))
    assert projection(restored) == projection(first["widgetGrid"])
    rev += 1
    check(peers, area, rev, "host undo restored every coordinate", restored)

    b.probe.drop_next = True
    offset = len(b.probe.results)
    moved = move(b, x, 0, 3)
    rev += 1
    check(peers, area, rev, "paired move; reply dropped after commit", moved)
    request = b.probe.writes[-1]
    request_id = request["requestID"]
    assert b.probe.results[offset:] == [("widgetLayout", 200, request_id), ("widgetLayoutReceipt", 200, request_id)]
    assert inspect(b)["canUndo"] and not inspect(b)["warning"]
    lookup = dict(workspaceID=b.workspace, area=area, requestID=request_id)
    assert pairs["denied"](a, "widgetLayoutReceipt", **lookup) == 409
    assert pairs["denied"](b, "widgetLayoutReceipt", **dict(lookup, area=other)) == 409
    saved = call(b, "widgetLayoutReceipt", **lookup)
    assert saved["areaRevision"] == rev and saved["widgetRevision"] == rev
    # Replay is an explicit test of the API, not a retry from the native queue.
    assert call(b, "widgetLayout", **{k: v for k, v in request.items() if k != "action"}) == saved
    renamed = submit(a, dict(action="rename", id=y, name="计划"))
    rev += 1
    check(peers, area, rev, "rename invalidates paired undo", renamed)
    old_count = len(b.probe.writes)
    submit(b, dict(action="undo"), expected=[False])
    assert len(b.probe.writes) == old_count
    # Freeze both writes before forwarding either to force a common base.
    with a.probe.delay(), b.probe.delay():
        attempts = [move(a, x, 2, 3), move(b, x, 3, 3)]
        assert all(peer.probe.held.wait(6) for peer in (a, b))
        assert a.probe.writes[-1]["areaRevision"] == b.probe.writes[-1]["areaRevision"] == rev
    rev += 1
    conflicted = check(peers, area, rev, "concurrent move")
    winner, = [i for i, grid in enumerate(attempts) if projection(grid) == projection(conflicted["widgetGrid"])]
    for i, peer in enumerate((a, b)):
        status, = [status for op, status, key in peer.probe.results if op == "widgetLayout"
                   and key == peer.probe.writes[-1]["requestID"]]
        assert status == (200 if i == winner else 409)
        assert inspect(peer)["canUndo"] == (i == winner)
        assert inspect(peer)["warning"] == (i != winner)

    rev += 1
    change_other_area(c, other, other_snapshot, rev)
    unchanged = check(peers, area, rev, "other Area accepts unrelated global drift", attempts[winner])
    assert unchanged["widgetGrid"] == conflicted["widgetGrid"] and inspect(peers[winner])["canUndo"]

    # A disconnected observer should recover the latest committed positions.
    c.link.offline = True
    start = time.monotonic()
    hidden = submit(b, dict(action="hide", id=y))
    rev += 1
    check([a, b], area, rev, "hide while C offline", hidden)
    pairs["wait_windows"]([c], start, "offline", interrupted=True)
    c.link.offline = False
    check(peers, area, rev, "C recovered", hidden)
    narrow = submit(c, dict(action="place", id=y, size="medium"))
    rev += 1
    check(peers, area, rev, "narrow edit sets the new shared column count", narrow)
    resized = submit(a, dict(action="resize", id=x, size="medium"))
    rev += 1
    last = check(peers, area, rev, "host resized in wide window", resized)
    for field in ("revision", "datasets", "rules"):
        assert last[field] == initial[field], field
    assert binding(last, "connector") == binding(initial, "connector")
    assert {r["id"]: r["version"] for r in initial["bindings"]} == {r["id"]: r["version"] for r in last["bindings"]}

    # Delay C's next write until the device is revoked by B. Even though the
    # request was valid at send time it must not change the persisted grid.
    with c.probe.delay():
        move(c, x, 8, 0)
        assert c.probe.held.wait(6)
        b.ask("revoke", id=c.id)
    pairs["wait_windows"]([c], time.monotonic(), "C revoked", connected=False, installed=0)
    assert c.send("manage", operation="catalog", body=dict(area=area)) == {"http": 401}
    assert ("widgetLayout", 401, c.probe.writes[-1]["requestID"]) in c.probe.results
    assert "grid" not in c.ask("windows", grid={})
    check([a, b], area, rev, "revoked in-flight write rejected", resized)
    assert all(p.link.changes > 0 for p in peers)

    server.stop()
    server.start()
    assert call(b, "widgetLayoutReceipt", **lookup) == saved
    check([a, b], area, rev, "restarted server and recovered receipt", resized)

    # Removing one binding invalidates the pending full-grid update and
    # its recovery ledger. The two unaffected anchors must survive.
    with b.probe.delay():
        move(b, y, 6, 0)
        assert b.probe.held.wait(6)
        edit(a, "remove", binding=y)
    pairs["wait_windows"]([a, b], time.monotonic(), "detach", widgets=2, revision=a.revision())
    final = check([a, b], area, rev, "stale binding rejected")
    expected = projection(resized)
    del expected[y]
    assert projection(final["widgetGrid"]) == expected
    assert ("widgetLayout", 409, b.probe.writes[-1]["requestID"]) in b.probe.results
    assert b.send("manage", operation="widgetLayoutReceipt", body=lookup) == {"http": 404}

    # Keep the window's frame constant while replacing its Area session.
    # The new layout queue must inherit the measured width, not the four
    # columns persisted by a wider client.
    writes = len(b.probe.writes)
    resize(b, 2)
    narrow = await_grid(b, rev, 2)
    b.ask("windows", area=other)
    pairs["wait_windows"]([b], time.monotonic(), "other area", widgets=1)
    assert projection(await_grid(b, rev, 2)) == projection(call(b, "catalog", area=other)["widgetGrid"])
    b.ask("windows", area=area)
    pairs["wait_windows"]([b], time.monotonic(), "reopen", widgets=2)
    check([a, b], area, rev, "reopened Dashboard")
    assert projection(inspect(b)) == projection(narrow) and len(b.probe.writes) == writes


def run(products, host_products, root):
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == pairs["archive_hash"]
    bundle = products / "AidesDesktopTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesPackageTests.xctest"
    assert bundle.exists()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    server = pairs["fixture"]["Server"](host_products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        peers = [stack.enter_context(pairs["desktop"](root, server, name)) for name in "ABC"]
        assert len({p.workspace for p in peers}) == 1 and len({p.id for p in peers}) == len({p.pid for p in peers}) == 3
        area, other, ids = seed(server, archive, *peers[:2])
        exercise(server, peers, area, other, ids)
    print("PASS isolated native desktop peers, authenticated loopback, no physical second Mac")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) not in (2, 3):
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-widget-grid-pairs.py DEBUG_PRODUCTS [SERVER_PRODUCTS]")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="widget-grid-", dir=os.environ.get("TMPDIR", "/private/tmp")) as folder:
        run(Path(sys.argv[1]).resolve(), Path(sys.argv[-1]).resolve(), Path(folder))
