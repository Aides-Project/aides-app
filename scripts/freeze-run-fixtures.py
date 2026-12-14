#!/usr/bin/env python3
"""Capture a9990cd once. Restore or verify the checked-in bytes without invoking Swift."""
import argparse
import hashlib
import http.client
import json
from pathlib import Path
import runpy
import shutil
import sqlite3
import tempfile
from contextlib import closing
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
FROZEN = ROOT / "Tests/Fixtures/RunsV1"
context = runpy.run_path(str(ROOT / "scripts/test-context.py"))
Client, Server, require, uid = (context[k] for k in ("Client", "Server", "require", "uid"))
add_model, wait_for_task = (context["fixtures"][k] for k in ("add_model", "wait_for_task"))


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def checksums(folder):
    return "".join(f"{digest(p)}  {p.relative_to(folder)}\n" for p in sorted(folder.rglob("*"))
                   if p.is_file() and p.name not in {"README.md", "SHA256SUMS", ".DS_Store"})


def backup(server, path, edit=None):
    # SQLite backup includes committed WAL pages. Preserve BLOBs byte-for-byte, including
    # the checkpoint bytes that sync_v1_summary authenticates.
    url = (server.data / "aides.sqlite3").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(url, uri=True)) as src, closing(sqlite3.connect(":memory:")) as db:
        src.backup(db)
        if edit:
            state = json.loads(db.execute("SELECT payload FROM state WHERE id=1").fetchone()[0])
            edit(state)
            db.execute("UPDATE state SET payload=? WHERE id=1", (json.dumps(state).encode(),))
            db.commit()
        path.write_text("\n".join(db.iterdump()) + "\n")


def legacy(state, ids):
    # Derive from the completed pre-component snapshot. Every case gets distinct stable
    # IDs. Only one defect is introduced per anomalous pair. No private grant is minted.
    app = state["app"]
    control = app["tasks"][0]
    ids["completed"] = control["id"]
    now = control["createdAt"]
    memory = dict(id=uid(), key="archived", value="LOCAL-MEMORY-11", scope="global",
                  source="fixture", sensitivity="localOnly", updatedAt=now)
    schedule = dict(id=uid(), title="Retired schedule", kind="reminder", repeatRule="once",
                    timeZone="UTC", firstRun=now, paused=True)
    state.update(memory=[memory], toolkitAudit=[{"label": "OLD-AUDIT-12"}], computerRuns=[{"id": uid()}])
    app["schedules"].append(schedule)

    def pair(case, **extra):
        chat, origin, task = uid(), uid(), uid()
        ids[case] = task
        text = "Input " + case
        answer = "Result " + case
        user = dict(id=origin, role="user", text=text, createdAt=now)
        messages = [user, dict(id=task, role="assistant", text=answer, createdAt=now)]
        record = dict(control, id=task, threadID=chat, title=case, instruction=text, result=answer)
        record.update(extra)
        if case == "missingInput":
            messages.pop(0)
        if case == "resultOnly":
            messages.pop()
        if case == "wrongInput":
            user["text"] = "Different user text"
        if case == "wrongRole":
            user["role"] = "assistant"
        if case == "wrongChat":
            record["threadID"] = control["threadID"]
        if case == "wrongResult":
            messages[-1]["text"] = "Different assistant text"
        if case == "noRequest":
            messages.pop()
            record.pop("result")
        if case != "missingMapping":
            state["replyMessages"].extend([task, origin])
        app["threads"].append(dict(id=chat, role="task", title=case, messages=messages, modelID=record["modelID"]))
        app["tasks"].append(record)

    for case in ("missingInput", "missingMapping", "resultOnly", "wrongInput", "wrongRole", "wrongChat", "wrongResult"):
        pair(case)
    pair("noRequest", status="waiting")
    pair("toolkit", toolkitGrant={"label": "OLD-GRANT-13"})
    pair("mail", kind="mail", toolkitMailGrant={"label": "OLD-MAIL-14"})
    pair("computer", computerObservationID=uid())
    pair("worker", parentID=control["id"])
    pair("schedule", scheduleID=schedule["id"], scheduledAt=now)
    pair("sharedMemory", sharedMemories=[memory])


def capture(server, folder, *, v2=False):
    anonymous = server.start()

    def pair(name):
        return Client(server.port, anonymous.post("/pair", {"code": server.invite(), "name": name})["token"])

    owner, peer = pair("Synthetic owner"), pair("Synthetic peer")
    http_dir = folder / "http"
    http_dir.mkdir()

    def freeze(name, route):
        with closing(http.client.HTTPConnection("127.0.0.1", server.port, timeout=16)) as conn:
            conn.request("GET", "/api/v1" + route, headers={"Authorization": "Bearer " + peer.token})
            response = conn.getresponse()
            require(response.status == 200, route)
            data = response.read()
        (http_dir / (name + ".json")).write_bytes(data)
        return json.loads(data)

    ids, legacy_ids = {}, {}
    model = add_model(owner, "Direct", "mock", "context-fixture")
    owner.post("/settings", {"preference": "Synthetic preference"})
    chat = uid()
    owner.post("/threads", {"id": chat, "title": "Completed", "role": "task"})
    cursor = freeze("baseline", "/sync/bootstrap")["cursor"]
    direct = owner.post(f"/threads/{chat}/messages", {"modelID": model, "text": "Hello fixture"})["tasks"][-1]["id"]
    ids["completed"] = direct
    wait_for_task(peer, direct, "completed")
    freeze("changes", "/sync/changes?after={workspaceID}.{generation}.{position}".format(**cursor))
    if not v2:
        backup(server, folder / "legacy.sql", lambda state: legacy(state, legacy_ids))

    area, project, binding = uid(), uid(), uid()
    owner.post("/areas", {"id": area, "name": "Synthetic area", "icon": "book"})
    owner.post("/projects", {"id": project, "areaID": area, "name": "Synthetic project"})
    docs = server.data.parent / "sources"
    docs.mkdir()
    (docs / "验收标准.md").write_text("离线启动、断网恢复")
    (docs / "report.md").write_text("重新连接用时两秒")
    revision = 0
    for action, args in [
        ("install", [context["stage"](server, ROOT / "Components/library")]),
        ("bind", [dict(id=binding, area=area, component="library", kind="connector", entry="documents",
                       enabled=True, manual=False, eligible=False, version=0, projects=[])]),
        ("importFiles", [binding, context["stage"](server, docs)]),
    ]:
        change = {action: {"_" + str(i): arg for i, arg in enumerate(args)}}
        revision = owner.post("/context/components", {"revision": revision, "change": change})["revision"]

    prompt = "对照规范和验收记录，检查断网恢复是否达标，列出还缺的证据"
    task, _, _, _ = context["interrupt_lookup"](server, owner, peer, project, prompt)
    ids["waiting"] = task
    freeze("progress", f"/tasks/{task}/progress?after=0")
    pause = add_model(owner, "Blocked stream", "mock", "context-pause-fixture")

    def send(case, selected, attachment=False):
        thread = uid()
        owner.post("/chats", {"id": thread, "role": "task", "title": case})
        payload = {"modelID": selected, "text": "Synthetic " + case}
        if attachment:
            payload["attachments"] = [dict(id=uid(), kind="file", name="synthetic.txt", text="LOCAL-FILE-78")]
        route = "attachment-messages" if attachment else "messages"
        ids[case] = owner.post(f"/chats/{thread}/{route}", payload)["tasks"][-1]["id"]

    send("cancelled", pause)
    require(peer.request("GET", "/reply-preview", timeout=15)["preview"]["id"] == ids["cancelled"], "Missing draft")
    peer.post("/tasks/" + ids["cancelled"] + "/cancel", {})
    wait_for_task(owner, ids["cancelled"], "cancelled")
    send("running", pause)
    freeze("preview", "/reply-preview")
    send("queued1", model, attachment=True)
    send("queued2", model)
    freeze("state", "/state")
    freeze("bootstrap", "/sync/bootstrap")
    backup(server, folder / "workspace.sql")
    for path in ["Components/library", "Context/Libraries"]:
        shutil.copytree(server.data / path, folder / "assets" / path, ignore=shutil.ignore_patterns("*.fts5"))
    (folder / "ids.json").write_text(json.dumps({"workspace": ids, **({} if v2 else {"legacy": legacy_ids})}, indent=2) + "\n")
    for file in folder.rglob("*"):
        if file.is_file():
            raw = file.read_bytes()
            for token in (owner.token.encode(), peer.token.encode()):
                require(token not in raw and token.hex().upper().encode() not in raw, "Unexpected bearer")
    (folder / "SHA256SUMS").write_text(checksums(folder))


def restore(folder, target, name):
    target.mkdir(mode=0o700)
    with closing(sqlite3.connect(target / "aides.sqlite3")) as db:
        db.executescript((folder / (name + ".sql")).read_text())
        require(db.execute("PRAGMA integrity_check").fetchone() == ("ok",), "Invalid SQLite snapshot")
    if name == "workspace":
        shutil.copytree(folder / "assets", target, dirs_exist_ok=True)


def verify(folder):
    require((folder / "SHA256SUMS").read_text() == checksums(folder), "Fixture digest mismatch")
    all_ids = json.loads((folder / "ids.json").read_text())
    ids = all_ids["workspace"]
    wire = {p.stem: json.loads(p.read_bytes()) for p in (folder / "http").glob("*.json")}
    require(wire["preview"]["preview"]["id"] == ids["running"], "Wrong draft owner")
    require(wire["progress"]["summary"]["reason"] == "deliveryUnknown", "Missing interrupted lookup")
    require(wire["state"]["tasks"] == wire["bootstrap"]["state"]["tasks"], "Snapshot mismatch")
    require("LOCAL-FILE-78" not in json.dumps(wire), "Private attachment in API")
    with tempfile.TemporaryDirectory() as tmp:
        for name, cases in all_ids.items():
            target = Path(tmp) / name
            restore(folder, target, name)
            with closing(sqlite3.connect(target / "aides.sqlite3")) as db:
                state = json.loads(db.execute("SELECT payload FROM state").fetchone()[0])
                if "legacy" not in all_ids:
                    require(state.get("schemaVersion") == 2, "Expected pre-operation v2 database")
                    records = state["runs"]
                    require(all("operationSeal" not in task for task in records), "Unexpected operation authority")
                    checkpoint = json.loads(db.execute("SELECT payload FROM sync_v1_checkpoint").fetchone()[0])
                    require(checkpoint["format"] == 1 and "decision" in checkpoint, "Expected frozen decision")
                else:
                    records = state["app"]["tasks"]
                require([t["id"] for t in records] == list(cases.values()), "Unexpected order")
                require(len(state["tokenOwners"]) == 2, "Missing pairing")
                if name == "legacy":
                    continue
                require([t["status"] for t in records] ==
                        ["completed", "waiting", "cancelled", "running", "queued", "queued"], "Unexpected state")
                calls, checkpoint = context["task_records"](SimpleNamespace(data=target), ids["waiting"])
                require(len(calls) == 2 and all(c["purpose"] == "lookup" and "dispatchedAt" in c for c in calls.values())
                        and sum("receivedAt" in c for c in calls.values()) == 1, "Wrong quota")
                summary = db.execute("SELECT payload FROM sync_v1_summary WHERE task=?", (ids["waiting"],)).fetchone()
                require(hashlib.sha256(checkpoint).hexdigest() == json.loads(summary[0])["checkpointDigest"],
                        "Checkpoint changed")
                require(any("task" in c for (row,) in db.execute("SELECT payload FROM sync_v1_log")
                            for c in json.loads(row)["changes"]), "Old journal entry missing")
    print("PASS frozen SQLite, pairing hashes, API bodies, private rows, checkpoint, queue and journal")


def replay(server, folder, name):
    # Always use a disposable restore. The original two bearer tokens were discarded.
    restore(folder, server.data, name)
    ids = json.loads((folder / "ids.json").read_text())[name]
    guest = server.start()
    invite = guest.post("/pair", {"code": server.invite(), "name": "Replay peer"})
    client = Client(server.port, invite["token"])
    state = client.state()
    require(len(state["devices"]) == 3, "Lost original pairing")
    completed = wait_for_task(client, ids["completed"], "completed")
    require(completed["instruction"] == "Hello fixture" and completed["result"] == "模拟回复 · Hello fixture",
            "Missing legacy snapshot body")
    client.post("/toolkit/invocations", {}, status=404)
    client.post("/threads/" + completed["threadID"] + "/messages",
                {"toolkitResourceID": uid(), "text": "Retired tool"}, status=400)
    if name == "legacy":
        wait_for_task(client, ids["noRequest"], "waiting")
        retired = {ids[k] for k in ["toolkit", "mail", "computer", "worker", "schedule", "sharedMemory"]}
        require(all(t["id"] not in retired for t in state["tasks"]), "Retired task exposed as a reply")
        require(not state["schedules"] and len(state["threads"]) == len(ids), "Missing history")
        print("PASS legacy snapshot, original chats, old waiting reply and retired tool rejection")
        return

    for key, status in [("cancelled", "cancelled"), ("running", "waiting"), ("queued1", "completed"),
                        ("queued2", "completed"), ("waiting", "waiting")]:
        wait_for_task(client, ids[key], status)
    cursor = json.loads((folder / "http/baseline.json").read_text())["cursor"]
    page = client.request("GET", "/sync/changes?after={workspaceID}.{generation}.{position}".format(**cursor))
    require(not page["reset"], "Old journal was lost")
    messages = [p["message"] for c in page["commits"] for p in c["patches"]
                if p["chatID"] == completed["threadID"] and "message" in p]
    require([m["role"] for m in messages] == ["user", "assistant"] and messages[-1]["id"] == ids["completed"],
            "Legacy journal replay missed the direct reply")
    task = ids["waiting"]
    progress = client.request("GET", f"/tasks/{task}/progress?after=0")
    require(progress == json.loads((folder / "http/progress.json").read_text()), "Waiting progress changed")
    client.post(f"/tasks/{task}/resume?after={progress['summary']['sequence']}", {})
    answer = wait_for_task(client, task, "completed")
    require("重新连接用时两秒" in answer["result"], "Restored lookup lost original sources")
    calls, checkpoint = context["task_records"](server, task)
    require(sorted(c["purpose"] for c in calls.values()) == ["lookup"] * 3 + ["reply"] and checkpoint is None,
            "Wrong resumed lookup budget or stale checkpoint")
    require(sum(m["id"] == task for t in client.state()["threads"] for m in t["messages"]) == 1,
            "Missing or duplicate final message")
    print("PASS interrupted stream, queue, old cursor, explicit resume, one remaining lookup and one final answer")


def rehearse_rollback(candidate, original, folder):
    # Refuse the old writer on a disposable upgraded copy. Restore the *original*
    # backup separately for rollback, never by rewriting the upgraded snapshot.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        upgraded = Server(candidate, root)
        restore(folder, upgraded.data, "legacy")
        try:
            upgraded.start()
        finally:
            upgraded.stop()

        def dump():
            with closing(sqlite3.connect(upgraded.data / "aides.sqlite3")) as db:
                payload = db.execute("SELECT payload FROM state").fetchone()[0]
                require(json.loads(payload).get("schemaVersion") == 2, "Upgrade missing")
                return sorted(db.iterdump())

        before = dump()
        reader = Server(original, root)
        try:
            try:
                reader.start()
            except context["fixtures"]["SmokeFailure"]:
                require(reader.process is not None and reader.process.poll() not in (0, None),
                        "Legacy writer did not reject the database")
                diagnostic = reader.log_path.read_text(errors="replace")
                require(any(key in diagnostic for key in ("keyNotFound", "missing", "decode", "decoding")),
                        "Unexpected reason for legacy writer failure: " + diagnostic[-512:])
            else:
                raise AssertionError("The legacy server opened the upgraded workspace")
        finally:
            reader.stop()
        require(before == dump(), "Legacy writer changed the database")
    with tempfile.TemporaryDirectory() as tmp:
        restored = Server(original, Path(tmp))
        try:
            replay(restored, folder, "legacy")
        finally:
            restored.stop()
    print("PASS original reader rejects upgraded copy unchanged and reopens the independent original backup")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--capture", metavar="A9990CD_SERVER", type=Path)
    mode.add_argument("--capture-v2", metavar="PRE_OPERATION_SERVER", type=Path)
    mode.add_argument("--restore", metavar="NEW_WORKSPACE_DIR", type=Path)
    mode.add_argument("--replay", metavar="DEBUG_SERVER", type=Path)
    mode.add_argument("--verify", action="store_true")
    mode.add_argument("--rollback", nargs=2, metavar=("CANDIDATE", "ORIGINAL"), type=Path)
    parser.add_argument("--folder", type=Path, default=FROZEN)
    parser.add_argument("--legacy", action="store_true")
    args = parser.parse_args()
    folder = args.folder.resolve()
    if args.capture or args.capture_v2:
        folder.mkdir(parents=True)
        with tempfile.TemporaryDirectory() as tmp:
            server = Server((args.capture or args.capture_v2).resolve(), Path(tmp))
            try:
                capture(server, folder, v2=bool(args.capture_v2))
            finally:
                server.stop()
    verify(folder)
    if args.rollback:
        rehearse_rollback(*(path.resolve() for path in args.rollback), folder)
    if args.restore:
        restore(folder, args.restore, "legacy" if args.legacy else "workspace")
    if args.replay:
        for name in json.loads((folder / "ids.json").read_text()):
            with tempfile.TemporaryDirectory() as tmp:
                server = Server(args.replay.resolve(), Path(tmp))
                try:
                    replay(server, folder, name)
                finally:
                    server.stop()


if __name__ == "__main__":
    main()
