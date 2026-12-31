#!/usr/bin/env python3
"""Rotate clients on an isolated S with three paired desktop XCTest processes.

Run with /usr/bin/python3 -I scripts/test-workspace-parity.py DEBUG_PRODUCTS.
No credential leaves a client, no downloads, no user workspace or cloud providers.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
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
smoke = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
uid, call, edit, observe = (center[key] for key in ("uid", "call", "edit", "wait_windows"))


def api(peer, path, body=None, *, status=200, after=None):
    fields = {}
    if body is not None:
        fields["body"] = body
    if after is not None:
        fields["after"] = str(after)
    reply = peer.send("workspace", path=path, **fields)
    code = 200 if "ok" in reply else reply.get("http")
    assert code == status, (peer.name, path.split("/")[0], code, status, reply.get("failure"), reply.get("network"))
    return reply.get("ok")


def one(rows, key):
    value, = [row for row in rows if row["id"] == key]
    return value


def counts(state):
    return dict(preferences=state["settings"]["preferenceRevision"], models=len(state["models"]),
                projects=len(state["projects"]), chats=len(state["threads"]), requests=state["metrics"]["requests"],
                messages=sum(len(chat["messages"]) for chat in state["threads"]),
                archives=sum("archivedAt" in chat for chat in state["threads"]))


def check_windows(peers, start, stage, state):
    observe(peers, start, stage, connected=True, interrupted=False, windows=2, **counts(state))
    for p in peers:
        other = p.ask("sync")["state"]
        for field in ("settings", "models", "threads", "projects", "areas"):
            assert other[field] == state[field], (p.name, field)
        for field in ("requests", "inputTokens", "outputTokens"):
            assert other["metrics"][field] == state["metrics"][field]


def settings(peers, ordinal):
    actor, editor = peers[:2]
    start = time.monotonic()
    added = api(actor, "models", dict(name="Mock", kind="mock", model="context-fixture", endpoint=""))
    model = added["models"][-1]["id"]
    expected = added["settings"]
    update = dict(preference="Synthetic %d" % ordinal, defaultModelID=model, expected=expected)
    result = api(editor, "settings", update)
    assert result["revision"] == added["revision"] + 1
    assert result["settings"]["preferenceRevision"] == expected["preferenceRevision"] + 1
    assert result["settings"]["defaultModelID"] == model
    assert result["settings"]["preference"] == update["preference"]
    check_windows(peers, start, "EQ01 models + preference", result)
    reviewer = "local-models/operation-reviewer"
    for p in peers:
        api(p, "settings", dict(update, preference="Stale"), status=409)
        api(p, "settings", dict(defaultModelID=uid()), status=400)
        api(p, "settings", dict(reviewModelID=model), status=400)
        assert api(p, reviewer)["state"] == "disabled"
        api(p, reviewer, dict(action="enable", model="qwen3.5-4b-4bit"), status=409)
        assert api(p, "state")["revision"] == result["revision"]
    print("PASS EQ01", actor.name, editor.name, "stale settings 409, invalid model 400, missing reviewer 409")
    return model


def memory(peers, area, project):
    actor, editor, inspector = peers[0], peers[1], peers[-1]
    path = "context/memory"
    for level, key, kind in [("area", area, "instruction"), ("project", project, "fact")]:
        initial = api(actor, path)["revision"]
        note = dict(id=uid(), scope={level: {"_0": key}}, type=kind, topic="Synthetic",
                    value="Briefing on Friday", status="confirmed", automatic=False, eligible=False,
                    version=0, revision=0, updated="2026-01-01T00:00:00Z")
        save = dict(revision=initial, change={"save": {"_0": note}})
        created = api(actor, path, save)
        revised = dict(one(created["notes"], note["id"]), value="Briefing on Monday")
        modified = api(editor, path, dict(revision=initial + 1, change={"save": {"_0": revised}}))
        assert modified["revision"] == initial + 2
        search = dict(workspace=actor.workspace, draft=dict(id=uid()), query="Briefing", kind="memory")
        hits = api(inspector, "context/search", search)["hits"]
        hit, = hits
        source = hit["source"]
        assert source["id"] == note["id"] and source["area"] == area
        if level == "project":
            assert source["project"] == project
        preview = "context/preview/{id}/{version}".format(**source)
        body = dict(draft=search["draft"], source=source)
        for p in peers:
            assert api(p, "context/search", search)["hits"] == hits
            assert api(p, preview, body)["text"] == revised["value"]
            api(p, path, save, status=409)
        removed = api(inspector, path, dict(revision=initial + 2, change={"forget": {"_0": note["id"]}}))
        assert removed["revision"] == initial + 3
        for p in peers:
            assert api(p, "context/search", search)["total"] == 0
            api(p, preview, body, status=409)
    print("PASS EQ02 area instruction and project memory, search, detail, forget, stale locator 409")


def documents(peers, area, other):
    actor, editor, inspector = peers[0], peers[1], peers[-1]
    initial = actor.revision()
    start = time.monotonic()
    dataset = edit(actor, "createCollection", area=area, name="Synthetic")["dataset"]
    observe(peers, start, "EQ04 collection", revision=initial + 1, datasets=1)
    scope = dict(area=area, dataset=dataset, workspaceID=actor.workspace)
    prior = None
    for version, writer in enumerate([actor, editor]):
        data = ("First" if version == 0 else "Replacement").encode()
        file = dict(name="Synthetic.md", digest=hashlib.sha256(data).hexdigest(),
                    content=base64.b64encode(data).decode())
        body = dict(scope, files=[file], revision=initial + version + 1, version=version)
        for p in peers:
            assert p.send("manage", operation="importDocuments", body=dict(body, area=other)) == {"http": 403}
            assert p.send("manage", operation="importDocuments", body=dict(body, workspaceID=uid())) == {"http": 409}
            assert p.send("manage", operation="importDocuments", body=dict(body, path="/invalid")) == {"http": 400}
        start = time.monotonic()
        assert call(writer, "importDocuments", **body)["imported"] == 1
        observe(peers, start, "EQ04 copy", revision=body["revision"] + 1, datasets=1)
        exported = call(inspector, "export", **scope)["data"]
        doc, = exported["attachments"]
        assert all(doc[k] == value for k, value in file.items())
        detail = dict(scope, document=doc["id"], version=doc["version"])
        for p in peers:
            assert call(p, "export", **scope)["data"] == exported
            assert data.decode() in call(p, "copyDetail", **detail)["text"]
            assert call(p, "copyDetail", **detail, export=True)["content"] == file["content"]
            assert p.send("manage", operation="copyDetail", body=dict(detail, area=other)) == {"http": 403}
            assert p.send("manage", operation="importDocuments", body=body) == {"http": 409}
            if prior:
                assert prior["document"] != detail["document"]
                p.reject("copyDetail", **prior)
        prior = detail
    start = time.monotonic()
    edit(editor, "deleteDataset", **scope)
    observe(peers, start, "EQ04 delete", revision=initial + 4, datasets=0)
    for p in peers:
        assert p.send("manage", operation="export", body=scope) == {"http": 404}
        assert p.revision() == initial + 4
    print("PASS EQ04 4 commits, exact copy/replace/export/delete, path 400, area 403, stale 409, removed 404")


def message(peers, area, project, model):
    actor, editor, inspector = peers[0], peers[1], peers[-1]
    chat = uid()
    start = time.monotonic()
    api(actor, "projects", dict(id=project, areaID=area, name="Shared"))
    api(editor, "chats", dict(id=chat, role="task", projectID=project, title="Synthetic"))
    route = "threads/" + chat
    selected = api(actor, route + "/model", dict(modelID=model))
    assert one(selected["threads"], chat)["areaID"] == area
    check_windows(peers, start, "EQ02 project + chat", selected)
    baseline = inspector.ask("sync")
    kept = dict(id=uid(), name="copy.txt", kind="file", text="KEPT-COPY", keepSnapshot=True)
    transient = dict(id=uid(), name="review.txt", kind="file", text="TRANSIENT-FILE")
    submission = dict(text="Review", attachments=[kept, transient], requestID=uid())
    for p in peers:
        api(p, route + "/messages", submission, status=400)
        assert api(p, "state")["revision"] == baseline["state"]["revision"]
    start = time.monotonic()
    sent = api(editor, route + "/attachment-messages", submission)
    task = sent["tasks"][-1]["id"]
    assert api(editor, route + "/attachment-messages", submission)["tasks"][-1]["id"] == task
    api(editor, route + "/attachment-messages", dict(submission, text="Changed"), status=409)
    def completed():
        state = api(inspector, "state")
        return state if one(state["tasks"], task)["status"] == "completed" else None
    end = smoke["wait_for"](completed, "Missing reply")
    check_windows(peers, start, "EQ02 attachment + reply", end)
    assert end["metrics"]["requests"] == baseline["state"]["metrics"]["requests"] + 1
    original, answer = one(end["threads"], chat)["messages"]
    assert original["role"] == "user" and answer["role"] == "assistant" and answer["id"] == task
    block, = original["presentation"]["blocks"]
    assert block["id"] == kept["id"] and block["kind"] == "file"
    assert len(original["attachments"]) == 2
    locator = dict(workspaceID=actor.workspace, areaID=area, chatID=chat, messageID=original["id"],
                   reference=block["artifact"], purpose="display")
    cursor = "{workspaceID}.{generation}.{position}".format(**baseline["cursor"])
    for p in peers:
        commits = api(p, "sync/changes", after=cursor)["commits"]
        messages = [patch["message"] for commit in commits for patch in commit["patches"] if "message" in patch]
        assert messages == [original, answer]
        assert not any(file["text"] in str(commits) for file in [kept, transient])
        assert p.ask("snapshot", body=locator) == hashlib.sha256(kept["text"].encode()).hexdigest()
        assert p.send("snapshot", body=dict(locator, messageID=task)) == {"http": 404}
        assert p.send("snapshot", body=dict(locator, workspaceID=uid())) == {"http": 404}
    inspector.link.presentation = False
    try:
        legacy = one(api(inspector, "state")["threads"], chat)["messages"]
        assert [m["id"] for m in legacy] == [original["id"], task]
        assert all("presentation" not in m for m in legacy)
        assert inspector.send("snapshot", body=locator) == {"http": 403}
    finally:
        inspector.link.presentation = True
    start = time.monotonic()
    archived = api(actor, route + "/archive", {})
    check_windows(peers, start, "EQ02 archive", archived)
    assert one(archived["threads"], chat)["archivedAt"]
    for p in peers:
        api(p, route + "/messages", dict(text="Archived"), status=404)
        assert one(api(p, "state")["threads"], chat)["messages"] == [original, answer]
    print("PASS EQ02 single request, replay, rich retained copy, wrong owner 404, legacy 403, archive 404")
    return locator


def round_trip(peers, area, other, ordinal):
    actor, editor = peers[:2]
    print("round", ordinal, actor.name, "->", editor.name, flush=True)
    model = settings(peers, ordinal)
    project = uid()
    locator = message(peers, area, project, model)
    memory(peers, area, project)
    documents(peers, area, other)
    return locator


def interrupt(server, peers, area):
    sender, restarter, reviewer = peers
    paused = api(sender, "models", dict(name="Pause", kind="mock", model="context-pause-fixture", endpoint=""))
    chat = uid()
    api(sender, "chats", dict(id=chat, role="task", areaID=area, title="Interrupted"))
    reply = api(sender, f"chats/{chat}/messages", dict(modelID=paused["models"][-1]["id"], text="Hello"))
    task = reply["tasks"][-1]["id"]
    first = api(reviewer, "reply-preview")["preview"]
    assert first["id"] == task
    for p in peers:
        api(p, f"chats/{chat}/archive", {}, status=409)
    server.stop()
    server.start()
    route = f"tasks/{task}"
    summary = api(restarter, route + "/progress", after=0)["summary"]
    assert summary["status"] == "waiting" and summary["reason"] == "deliveryUnknown"
    sequence = summary["sequence"]
    for p in peers:
        api(p, route + "/resume", {}, status=409, after=sequence - 1)
    api(restarter, route + "/resume", {}, after=sequence)
    second = api(reviewer, "reply-preview")["preview"]
    assert first["originMessageID"] == second["originMessageID"] and first["attemptID"] != second["attemptID"]
    api(sender, route + "/resume", {}, status=409, after=sequence)
    start = time.monotonic()
    api(reviewer, route + "/cancel", {})
    state = api(restarter, route + "/cancel", {})
    assert one(state["tasks"], task)["status"] == "cancelled"
    check_windows(peers, start, "EQ02 resumed + cancelled after restart", state)
    for p in peers:
        events = api(p, route + "/progress", after=sequence)["events"]
        for phase in ("resumed", "cancelled"):
            assert sum(e["phase"] == phase for e in events) == 1
        message, = one(api(p, "state")["threads"], chat)["messages"]
        assert message["id"] == first["originMessageID"] and message["role"] == "user"
    print("PASS EQ02", sender.name, restarter.name, reviewer.name, "one resume, one cancel, no draft committed")


def exercise(products, root):
    bundle = products / "AidesDesktopTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesPackageTests.xctest"
    assert bundle.is_dir()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    server = center["fixture"]["Server"](products / "AidesServer", root)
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
        area, other = uid(), uid()
        for key, name in [(area, "Synthetic"), (other, "Other")]:
            api(a, "areas", dict(id=key, name=name, icon="book"))
        for peer in peers:
            assert peer.ask("openWindows", area=area, local=peer == a)
        observe(peers, time.monotonic(), "initial", windows=2, connected=True, interrupted=False, datasets=0)
        assert [p.ask("windows")["local"] for p in peers] == [True, False, False]
        first = round_trip(peers, area, other, 1)
        round_trip([b, a, c], area, other, 2)
        interrupt(server, peers, area)
        interrupt(server, [b, a, c], area)
        expected = api(c, "state")
        with ThreadPoolExecutor(3) as pool:
            def race(peer):
                reply = peer.send("workspace", path="settings", body=dict(
                    preference="Winner " + peer.name, expected=expected["settings"]))
                return 200 if "ok" in reply else reply["http"]
            outcomes = list(pool.map(race, peers))
        assert sorted(outcomes) == [200, 409, 409]
        winner = api(c, "state")
        assert winner["revision"] == expected["revision"] + 1
        assert winner["settings"]["preference"] == "Winner " + peers[outcomes.index(200)].name
        print("PASS EQ11 same settings baseline across three processes, one winner, two conflicts")
        local.close()
        assert server.process.poll() is None
        print("A process exited, S still live", flush=True)
        round_trip([b, c], area, other, 3)
        previous = api(c, "state")
        server.stop()
        server.start()
        for p in [b, c]:
            reopened = api(p, "state")
            for field in ("models", "settings", "threads", "projects", "areas"):
                assert reopened[field] == previous[field]
            assert p.ask("snapshot", body=first) == hashlib.sha256(b"KEPT-COPY").hexdigest()
        b.ask("revoke", id=c.id)
        observe([c], time.monotonic(), "EQ09 revoked", connected=False)
        api(c, "state", status=401)
        api(c, "settings", dict(preference="Blocked"), status=401)
        assert c.send("manage", operation="catalog", body={}) == {"http": 401}
        assert api(b, "state")["settings"] == previous["settings"]
        print("PASS EQ09/EQ11 restart retained settings, history and copy, then revoked peer denied read/write")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-workspace-parity.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-workspace-parity-", dir="/private/tmp") as folder:
        exercise(Path(sys.argv[1]).resolve(), Path(folder))
