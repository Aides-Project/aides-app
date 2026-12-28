#!/usr/bin/env python3
"""Exercise the durable sync protocol against a temporary, signed debug server."""

import argparse
import http.client
import json
import os
from pathlib import Path
import runpy
import tempfile
import time
import uuid
from contextlib import contextmanager

smoke = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, find, require, wait_for = (
    smoke[name] for name in ("Client", "IsolatedServer", "find", "require", "wait_for")
)


def uid():
    return str(uuid.uuid4()).upper()


def changes(cursor):
    return "/sync/changes?after={workspaceID}.{generation}.{position}".format(**cursor)


@contextmanager
def pending(client, route):
    """Keep control of the response boundary, including dropping a page before ack."""
    connection = http.client.HTTPConnection("127.0.0.1", client.port, timeout=20)
    try:
        connection.request("GET", "/api/v1" + route, headers={"Authorization": "Bearer " + client.token})
        yield connection
    finally:
        connection.close()


@contextmanager
def parked(server, peer, cursor):
    # The debug server signals only after an empty read and waiter registration.
    marker = server.data / "sync-waiting"
    marker.unlink(missing_ok=True)
    with pending(peer, changes(cursor)) as connection:
        wait_for(marker.exists, "The server did not register the changes poll")
        yield connection


def catch_up(peer, baseline, head, *, resumed_task=None):
    cursor = baseline["cursor"]
    revision = baseline["state"]["revision"]
    commits = []
    while True:
        page = peer.request("GET", changes(cursor), timeout=20)
        require(not page["reset"] and 0 < len(page["commits"]) <= 100,
                "Expected only complete transactions since the last cursor")
        for commit in page["commits"]:
            # A resume alone must refresh the follow-up target. The queued
            # progress event has no worker and cannot represent that change.
            events = commit["events"]
            resume = (resumed_task is not None and len(events) == 1 and events[0]["taskID"] == resumed_task
                      and events[0]["phase"] == "resumed" and events[0]["status"] == "queued")
            require(commit["invalidate"] == resume and commit["previousRevision"] == revision,
                    f"Unexpected reply invalidation or revision gap after {revision}")
            require(commit["position"] > cursor["position"], "Replay advanced out of order")
            cursor = {**cursor, "position": commit["position"]}
            revision = commit["revision"]
            commits.append(commit)
        require(page["cursor"] == cursor, "Acknowledged beyond the last delivered transaction")
        if not page["hasMore"]:
            break
    require(cursor == head["cursor"] and revision == head["state"]["revision"],
            "Catch-up did not reach the authoritative baseline")
    return commits


def exercise_replay(server, owner, peer, model, *, restricted):
    chat = uid()
    text = "Review reconnection." if restricted else "Draft a welcome."
    draft = "Unsent draft NK82" if restricted else text
    owner.post("/threads", {"id": chat, "title": draft, "role": "task", "automaticallyTitle": True})
    baseline = peer.request("GET", "/sync/bootstrap")
    cursor = baseline["cursor"]
    require(find(baseline["state"]["threads"], id=chat)["title"] == "New Chat",
            "Pending title exposed the first line to the other device")
    attachment = {"kind": "file", "id": uid(), "name": "sample.txt", "text": "LOCAL-ATTACHMENT-77"}
    if restricted:
        # Duplicate attachment IDs fail validation before the reply can be queued.
        owner.post(f"/threads/{chat}/attachment-messages", {
            "modelID": model, "text": draft, "attachments": [attachment, attachment],
        }, status=400)
        rejected = peer.request("GET", "/sync/bootstrap")
        shell = find(rejected["state"]["threads"], id=chat)
        require(rejected["cursor"] == cursor and shell["title"] == "New Chat" and not shell["messages"]
                and draft not in json.dumps(rejected), "Rejected opening became visible to the peer")
    with pending(peer, "/sync/bootstrap") as connection, connection.getresponse() as delayed:
        require(delayed.status == 200, "Missing baseline response")
        with parked(server, peer, cursor) as poll:
            body = {"modelID": model, "text": text}
            if restricted:
                body["attachments"] = [attachment]
            route = "attachment-messages" if restricted else "messages"
            sent = owner.post(f"/threads/{chat}/{route}", body)
            task = sent["tasks"][-1]["id"]
            with poll.getresponse() as unacknowledged:
                require(unacknowledged.status == 200, "Enqueue did not wake the peer")
                # Drop the entire body. The originating device and server keep running.
        first = json.loads(delayed.read())
        require(first["cursor"] == cursor and not find(first["state"]["tasks"], id=task),
                "A delayed baseline mixed revisions")

    smoke["wait_for_task"](owner, task, "completed")
    title = "New Chat" if restricted else "模拟回复 · " + text
    if not restricted:
        wait_for(lambda: find(owner.state()["threads"], id=chat)["title"] == title, "Automatic title never arrived")
    old = owner.request("GET", f'/events?after={baseline["state"]["revision"]}')
    thread = find(old["threads"], id=chat)
    origin, answer = thread["messages"]
    require(answer["id"] == task and answer["role"] == "assistant", "Wrong final message")
    # Simulate process loss after SQLite commit. The peer has no usable in-memory wake-up.
    server.process.kill()
    server.process.wait(timeout=5)
    server.start()
    head = owner.request("GET", "/sync/bootstrap")
    commits = catch_up(peer, first, head)
    require(catch_up(peer, first, head) == commits, "Replay at a duplicate cursor was not stable")
    if restricted:
        require(draft not in json.dumps([head, commits]), "Rejected opening reappeared on replay")
    patches = [patch for commit in commits for patch in commit["patches"]]
    require([p["message"] for p in patches if "message" in p] == [origin, answer],
            "A dropped page lost or duplicated a message")
    require(all(p["chatID"] == chat and p["originMessageID"] == origin["id"] for p in patches),
            "Missing insertion anchor")
    require(thread["title"] == title and [p["title"] for p in patches if "title" in p] == ([] if restricted else [title]),
            "Wrong title or duplicate automatic title after reconnect")
    metrics = [commit["metrics"] for commit in commits if "metrics" in commit]
    require(metrics[-1]["requests"] == old["metrics"]["requests"] == baseline["state"]["metrics"]["requests"] + (1 if restricted else 2),
            "Reply or title call was duplicated or unaccounted")
    events = [event for commit in commits for event in commit["events"]]
    require([e["sequence"] for e in events] == list(range(1, len(events) + 1))
            and events[0]["status"] == "queued" and events[-1]["status"] == "completed",
            "Broken task sequence across reconnect")
    require(all(e["taskID"] == task and e["workspaceID"] == cursor["workspaceID"] for e in events),
            "Wrong task or workspace in replay")
    final = next(commit for commit in commits if events[-1] in commit["events"])
    require(any(p.get("message") == answer and p["task"]["status"] == "completed" for p in final["patches"])
            and "metrics" in final, "Final body, task and usage were not visible atomically")
    detail = peer.request("GET", f"/tasks/{task}/progress?after=1")
    require(detail["events"] == events[1:] and detail["summary"] == events[-1], "Task gap read diverged")
    require(text not in json.dumps(detail) and "LOCAL-ATTACHMENT-77" not in json.dumps(commits)
            and "OLDER-CHAT-93" not in json.dumps(commits), "Progress or reply replay leaked private content")
    require(find(head["state"]["threads"], id=chat) == thread, "Restart changed the completed reply")
    print("PASS delayed baseline, lost poll, offline completion, restart, replay, title, usage and legacy events")
    return task


def exercise_running(server, owner, peer, model):
    paused = smoke["add_model"](owner, "Pause", "mock", "context-pause-fixture")
    chat = uid()
    owner.post("/chats", {"id": chat, "role": "task", "title": "Interrupted"})
    route = f"/chats/{chat}/messages"
    task = owner.post(route, {"text": "Hello", "modelID": paused})["tasks"][-1]["id"]
    preview = peer.request("GET", "/reply-preview", timeout=15)["preview"]
    running = peer.request("GET", "/sync/bootstrap")
    active = find(running["progress"], taskID=task)
    require(active["attemptID"] == preview["ownerAttemptID"] and preview["streamGeneration"] >= 1
            and active["originMessageID"] == preview["originMessageID"], "Draft has the wrong owner")
    server.process.kill()
    server.process.wait(timeout=5)
    server.start()
    recovered = peer.request("GET", "/sync/bootstrap")
    waiting = find(recovered["progress"], taskID=task)
    require(waiting["status"] == "waiting" and waiting["sequence"] == active["sequence"] + 1,
            "Interrupted task was not recovered into waiting")
    require(not peer.request("GET", "/reply-preview?after=" + preview["attemptID"]).get("preview"),
            "A draft survived server restart")
    later = owner.post(route, {"text": "Another message", "modelID": model})["tasks"][-1]["id"]
    smoke["wait_for_task"](owner, later, "completed")
    require(find(peer.request("GET", "/sync/bootstrap")["progress"], taskID=task) == waiting,
            "A new turn displaced an earlier waiting task")
    resumed = peer.post(f'/tasks/{task}/resume?after={waiting["sequence"]}', {})
    target = find(resumed["tasks"], id=task)["followUpAttemptID"]
    newer = owner.request("GET", "/reply-preview", timeout=15)["preview"]
    refreshed = owner.request("GET", "/sync/bootstrap")
    require(find(refreshed["state"]["tasks"], id=task)["followUpAttemptID"] == target == newer["ownerAttemptID"]
            and target != active["attemptID"] and newer["id"] == task
            and newer["originMessageID"] == active["originMessageID"], "Retry lost identity or reused an attempt")
    peer.post(f"/tasks/{task}/cancel", {})
    peer.post(f"/tasks/{task}/cancel", {})
    end = owner.request("GET", "/sync/bootstrap")
    commits = catch_up(peer, running, end, resumed_task=task)
    require(sum(c["invalidate"] for c in commits) == 1, "Missing or duplicate retry target refresh")
    events = [e for c in commits for e in c["events"] if e["taskID"] == task]
    require(events[0] == waiting and events[-1]["status"] == "cancelled"
            and sum(e["status"] == "cancelled" for e in events) == 1, "Cancellation was not durable and idempotent")
    require([m["role"] for m in find(end["state"]["threads"], id=chat)["messages"]]
            == ["user", "user", "assistant"] and preview["text"] not in json.dumps(commits),
            "A retry or cancellation persisted a draft")
    print("PASS interrupted delivery, waiting, same-chat continuation, retry, peer cancellation and stale draft")


def exercise_access(server, owner, peer, device_id, task, model):
    cursor = peer.request("GET", "/sync/bootstrap")["cursor"]
    for wrong in ({"generation": uid()}, {"workspaceID": uid()}, {"position": cursor["position"] + 1}):
        page = peer.request("GET", changes({**cursor, **wrong}))
        require(page["reset"] and not page["commits"], "Foreign or future cursor did not reset")
    owner.post("/settings", {"preference": "SETTINGS-FIXTURE-94"})
    page = peer.request("GET", changes(cursor))
    require(any(c["invalidate"] for c in page["commits"]) and "SETTINGS-FIXTURE-94" not in json.dumps(page),
            "An unsupported edit did not issue a minimal invalidation")
    cursor = peer.request("GET", "/sync/bootstrap")["cursor"]
    with parked(server, peer, cursor) as poll:
        owner.request("DELETE", "/devices/" + device_id)
        with poll.getresponse() as response:
            require(response.status == 401 and b"commits" not in response.read(), "Revoked poll returned changes")
    routes = ["/sync/bootstrap", changes(cursor), f"/tasks/{task}/progress?after=0"]
    for route in routes + ["/events", "/state", "/reply-preview"]:
        peer.request("GET", route, status=401)
    server.stop()
    server.environment["AIDES_DISABLE_SYNC"] = "1"
    anonymous = server.start()
    for route in routes:
        owner.request("GET", route, status=404)
    pairing = anonymous.post("/pair", {"code": owner.post("/pair/invites", {})["code"], "name": "Replacement"})
    replacement = Client(server.port, pairing["token"])
    chat = uid()
    revision = replacement.post("/threads", {"id": chat, "title": "Legacy", "role": "task"})["revision"]
    legacy = owner.post(f"/threads/{chat}/messages", {"text": "Legacy", "modelID": model})["tasks"][-1]["id"]
    smoke["wait_for_task"](owner, legacy, "completed")
    old = replacement.request("GET", f"/events?after={revision}")
    require(find(old["threads"], id=chat)["messages"][-1]["id"] == legacy, "Legacy events lost the final body")
    require(not replacement.request("GET", "/reply-preview?after=" + uid()).get("preview"), "Stale legacy draft")
    server.stop()
    del server.environment["AIDES_DISABLE_SYNC"]
    server.start()
    restored = replacement.request("GET", "/sync/bootstrap")
    require(find(restored["state"]["tasks"], id=legacy)["status"] == "completed", "Re-enabling sync lost data")
    peer.request("GET", changes(cursor), status=401)
    print("PASS cursor reset, invalidation, revocation during registered poll, re-pair and sync-off fallback")
    start = time.monotonic()
    with parked(server, replacement, restored["cursor"]) as idle, idle.getresponse() as response:
        body = response.read()
        elapsed = time.monotonic() - start
        page = json.loads(body)
        require(response.status == 200 and 10 <= elapsed < 20 and len(body) < 512 and not page["commits"]
                and not page["hasMore"] and not page["reset"] and page["cursor"] == restored["cursor"],
                "An idle subscription returned early, advanced its cursor or downloaded a snapshot")
        print(f"PASS idle long poll: {len(body)} bytes after {elapsed:.2f}s")


def exercise(server):
    server.environment["AIDES_TEST_SYNC_WAITING"] = "1"
    anonymous = server.start()
    anonymous.request("GET", "/sync/bootstrap", status=401)
    owner = Client(server.port, anonymous.post("/pair", {"code": server.invite(), "name": "Owner"})["token"])
    second = anonymous.post("/pair", {"code": owner.post("/pair/invites", {})["code"], "name": "Peer"})
    peer = Client(server.port, second["token"])
    model = smoke["add_model"](owner, "Sync", "mock", "context-fixture")
    owner.post("/chats", {"title": "OLDER-CHAT-93", "role": "task"})
    exercise_replay(server, owner, peer, model, restricted=False)
    task = exercise_replay(server, owner, peer, model, restricted=True)
    exercise_running(server, owner, peer, model)
    exercise_access(server, owner, peer, second["deviceID"], task, model)


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-sync-") as directory:
        host = Server(args.binary.resolve(), Path(directory).resolve())
        try:
            exercise(host)
        finally:
            host.stop()
