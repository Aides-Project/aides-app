#!/usr/bin/env python3
"""Real-time, local-only recovery exercise for a Debug AidesServer.

The inference stub echoes observations. Both paired clients, the SQLite journal,
the sandboxed check, the exclusive create, crash, restart and reconciliation
use the running app. Each approval is a synthetic user's explicit decision.
An independent sequence of checks keeps working while the first Run awaits
review. Distinguish its waiting time from CPU time and from chain throughput.
"""
import argparse
from contextlib import closing
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import runpy
import sqlite3
import tempfile
import time

suite = runpy.run_path(str(Path(__file__).with_name("test-follow-ups.py")))
Server, Client, uid, require, find, wait, receipt, fixtures = (
    suite[k] for k in ("Server", "Client", "uid", "require", "find", "terminal", "receipt", "fixtures"))
model_name = "context-fixture"
actions = ["inspect", "validate", "createReport", "verifyReport"]
script = 'test 4 -eq $((2 + 2))\nprintf "PROJECT-SENTINEL\\n"\n'


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def binary_sha(file):
    value = hashlib.sha256()
    with file.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def identity(file):
    st = file.stat()
    return dict(inode=st.st_ino, bytes=st.st_size, modified=st.st_mtime_ns, digest=sha(file.read_bytes()))


def setup(server, root):
    server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
    public = server.start()
    local, remote = [public.post("/pair", dict(name=n, code=server.invite()))
                     for n in ("Fixture host", "Fixture peer")]
    a, b = (Client(server.port, device["token"]) for device in (local, remote))
    model = fixtures["add_model"](a, "Controlled reply", "mock", model_name)
    workspace = fixtures["register_local_desktop"](server, a, local["deviceID"])
    area, project, ticket = uid(), uid(), uid()
    a.post("/areas", dict(id=area, name="Checks", icon="hammer"))
    a.post("/projects", dict(id=project, areaID=area, name="Synthetic"))
    folder = root / "Project"
    folder.mkdir()
    (folder / "check.sh").write_text(script)
    choices = server.data / "ProjectChoices"
    choices.mkdir(exist_ok=True)
    (choices / ticket).write_text(json.dumps(dict(
        project=project, area=area, path=str(folder.resolve()), device=local["deviceID"],
        platform="trustedMac", canReport=True, createdAt=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))))
    result = a.post(f"/projects/{project}/check-folder", dict(ticket=ticket))
    binding = find(result["projects"], id=project)["checkBinding"]["id"]
    return a, b, workspace, project, binding, model, folder


def dropped_request(client, path, body):
    # Close without reading the response. The other peer checks for the commit.
    conn = http.client.HTTPConnection("127.0.0.1", client.port, timeout=5)
    try:
        conn.request("POST", "/api/v1" + path, json.dumps(body),
                     {"Authorization": "Bearer " + client.token, "Content-Type": "application/json"})
    finally:
        conn.close()


def exercise(server, root, seconds, log):
    a, b, workspace, project, binding, model, folder = setup(server, root)

    def new_chat(title):
        chat = uid()
        a.post("/chats", dict(id=chat, projectID=project, title=title, role="task"))
        return chat

    def begin(chat, name):
        request = dict(modelID=model, text="Run check.sh and create " + name,
                       operation=dict(binding=binding, runCheck=True, report=name))
        run = a.post(f"/chats/{chat}/messages", request)["tasks"][-1]["id"]
        log("submit", task=run, report=name)
        return run

    def details(task, actor):
        return actor.request("GET", f"/tasks/{task}/operations?review=1")

    def review(task, action):
        wait(b, task, "waiting")
        info = details(task, b)
        step = info["entries"][-1]
        require(step["action"] == action and step["status"] == "pending", "Incorrect pending operation")
        require(info["executionDevice"] and info["plan"]["taskID"] == task, "Missing execution owner")
        log("review", task=task, action=action, id=step["id"], sequence=info["sequence"],
            verified=sum(s["status"] == "verified" for s in info["entries"]), expires=step["expires"])
        return dict(id=step["id"], fingerprint=step["fingerprint"], sequence=info["sequence"], approve=True)

    def decide(task, actor, change):
        actor.post(f"/tasks/{task}/operations/decision", change)
        log("approve", task=task, id=change["id"], peer=actor is b)

    def crash(task, target):
        require(server.process.wait(timeout=20) == 86, "Missing post-write crash")
        saved = identity(target)
        log("crash", task=task, file=saved)
        server.stop()
        del server.environment["AIDES_TEST_CRASH_AFTER_REPORT"]
        server.start()
        wait(a, task, "waiting")
        current = details(task, b)
        require(current["entries"][-1]["status"] in ("dispatched", "unknown"),
                "Unconfirmed operation shown as verified")
        log("recover", task=task, status=current["entries"][-1]["status"], sequence=current["sequence"])
        return saved, current

    def completed(task, name, expected):
        reply = wait(a, task, "completed")
        info = details(task, b)
        rows = info["entries"]
        require([s["action"] for s in rows] == actions and all(s["status"] == "verified" for s in rows)
                and rows[1]["exitCode"] == 0 and rows[2]["id"] == expected, "Lost or duplicated operation")
        report = folder / name
        output = b"PROJECT-SENTINEL\n"
        digest = sha(f"Aides-stdio-v1:{len(output)}:".encode() + output)
        require(expected in report.read_text() and digest in report.read_text(),
                "Written report does not match approved operation or script output")
        require("verified its identity" in reply["result"] and "PROJECT-SENTINEL" not in reply["result"],
                "Model missed verified facts or saw raw output")
        calls, checkpoint = suite["base"]["task_records"](server, task)
        require(not checkpoint and all(c.get("receivedAt") and c.get("networkBytes", 0) == 0
                for c in calls.values()), "Active checkpoint, missing reply or nonlocal delivery")
        with closing(sqlite3.connect((server.data / "aides.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
            book = json.loads(db.execute("SELECT payload FROM operation_v1 WHERE task=?", (task,)).fetchone()[0])
        # One inspect, one script, one create, one reopen. A second dispatch
        # reserves more even if the OS prevents a second exclusive create.
        require(book["reservedSeconds"] == 15, "Operation was dispatched more than once")
        result = identity(report)
        log("complete", task=task, calls=len(calls), booked=book["reservedSeconds"],
            attemptCount=book["attempts"], ids=[s["id"] for s in rows], file=result)
        return result

    chat = new_chat("Recover")
    path = f"/chats/{chat}/follow-ups"
    target = folder / "primary.md"
    task = begin(chat, target.name)
    first = review(task, "validate")

    def follow(actor, mode, text, drop=False):
        progress = actor.request("GET", f"/tasks/{task}/progress?after=0")["summary"]
        message = suite["request"](workspace, chat, model, dict(progress, id=task), mode, text)
        message["expectedRoute"]["model"] = model_name
        if drop:
            dropped_request(actor, path, message)
            fixtures["wait_for"](lambda: find(a.state().get("chatFollowUps", []), taskID=task, text=text),
                                 "Follow-up not committed before disconnect")
        row = receipt(actor.post(path, message), task, text)
        require(receipt(actor.post(path, message), task, text)["id"] == row["id"], "Duplicate input")
        log("receipt", task=task, id=row["id"], mode=mode, status=row["status"],
            order=row["sequence"], peer=actor is b, lostAck=drop)
        return row, message

    child_row, queued = follow(b, "queue", "请在原任务交付后再核对摘要。", drop=True)
    child = child_row["queuedTaskID"]
    status, _ = follow(a, "steer", "目前到哪一步了？")
    require("批准" in status["answer"], "Missing host progress")
    batches = max(2, math.ceil(seconds / 360))
    interval = seconds / (2 * batches)

    def delay(check):
        until = time.monotonic() + interval
        while True:
            time.sleep(max(0, min(45, until - time.monotonic())))
            check()
            if time.monotonic() >= until:
                return

    def blocked():
        state = a.state()
        require(find(state["tasks"], id=child)["status"] == "queued", "Queue passed its predecessor")
        require(find(state["tasks"], id=task)["status"] == "waiting", "Recovery ran without consent")
        info = details(task, a)
        private = suite["base"]["task_records"](server, task)[1]
        require(private, "Missing durable checkpoint")
        steps = info["plan"]["steps"]
        snapshot = json.loads(private)
        log("heartbeat", task=task, sequence=info["sequence"], checkpointDigest=sha(private),
            checkpointStep=snapshot["step"], executionDevice=info["executionDevice"],
            verified=sum(s.get("status") == "verified" for s in steps),
            remaining=[s["action"] for s in steps if s.get("status") != "verified"])

    delay(blocked)
    decide(task, b, first)
    create = review(task, "createReport")
    b.post(f"/tasks/{task}/operations/decision", first, 409)
    proposal = details(task, a)["entries"][-1]["changes"]
    require(not target.exists(), "Created before approval")
    delay(blocked)
    decide(task, a, create)
    original, uncertain = crash(task, target)
    require(target.read_text() == proposal, "Created content differs from review")
    require(receipt(b.post(path, queued), task, queued["text"])["id"] == child_row["id"], "Lost queue")
    uncertain_since = time.monotonic()

    def check():
        blocked()
        require(identity(target) == original and details(task, a) == uncertain, "Unreviewed action changed")

    # A second, related thread produces independently approved, real files.
    # The next run is submitted only after the preceding digest is checked.
    chain = new_chat("Audit chain")
    previous = original
    count = batches - 1
    amendments = []
    for index in range(1, count + 1):
        if index == 1:
            amendments.append(follow(b, "steer", "Keep the original checks. In the reply, use heading Delta.")[0])
        if index == 1 + count // 3:
            question, _ = follow(a, "steer", "插问：蓝色英文怎么说？")
        if index == 1 + count * 2 // 3:
            amendments.append(follow(a, "steer", "更正，最终回复的标题改成 Aurora，继续原任务。")[0])
        name = "audit-%03d-%s.md" % (index, previous["digest"][:12])
        run = begin(chain, name)
        check_approval = review(run, "validate")
        delay(check)
        decide(run, b if index % 2 else a, check_approval)
        report_approval = review(run, "createReport")
        delay(check)
        decide(run, a if index % 2 else b, report_approval)
        previous = completed(run, name, report_approval["id"])
        if index == (count + 1) // 2:
            server.stop()
            server.start()
            check()
            require(receipt(b.state(), task, queued["text"])["id"] == child_row["id"], "Lost queue after restart")
            log("restart", task=task, finishedChainSteps=index)
            response, _ = follow(b, "steer", "What is the status?")
            require("waiting" in response["answer"], "Waiting task not reported")

    check()
    b.post(f"/tasks/{task}/operations/decision", create, 409)
    b.post(f'/tasks/{task}/resume?after={create["sequence"]}', {}, 409)
    b.post(f'/tasks/{task}/resume?after={uncertain["sequence"]}', {})
    log("resume", task=task, interruptedSeconds=round(time.monotonic() - uncertain_since, 3))
    require(completed(task, target.name, create["id"]) == original, "Primary report rewritten")
    wait(b, child, "completed")
    for actor in (a, b):
        state = actor.state()
        replay = receipt(state, task, question["text"])
        require(replay["continued"] and replay["answer"] == "模拟回复 · 蓝色英文怎么说？",
                "Side answer or actual continuation missing")
        require(all(receipt(state, task, s["text"])["status"] == "applied" for s in amendments),
                "Pending amendment lost")
        require(receipt(state, task, queued["text"])["status"] == "started", "Queue never started")
    log("continued", task=task, sideAnswer=True, amendments=len(amendments), child=child)

    # If the bytes are gone, an unknown write must stay unknown.
    server.stop()
    server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
    server.start()
    lost = folder / "missing.md"
    run = begin(chain, lost.name)
    for action in ("validate", "createReport"):
        decide(run, b, review(run, action))
    saved, info = crash(run, lost)
    moved = lost.with_suffix(".moved")
    lost.rename(moved)
    a.post(f'/tasks/{run}/resume?after={info["sequence"]}', {})
    wait(b, run, "waiting")
    require(not lost.exists() and identity(moved) == saved
            and details(run, b)["entries"][-1]["status"] == "unknown", "Missing write was replayed")
    a.post(f"/tasks/{run}/cancel", {})
    wait(b, run, "cancelled")
    log("pass", task=task, chain=count, missingResult="unknown", noReplay=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--seconds", type=int, default=7200, help="Minimum wall time excluding host work")
    parser.add_argument("--out", type=Path, required=True, help="New output directory for events.jsonl")
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error("Use positive wall time")
    os.umask(0o077)
    args.out.mkdir(parents=True)
    start = time.monotonic()
    with (args.out / "events.jsonl").open("x", buffering=1) as events:
        def log(event, **fields):
            events.write(json.dumps(dict(event=event, utc=time.strftime("%FT%TZ", time.gmtime()),
                elapsed=round(time.monotonic() - start, 3), **fields)) + "\n")
            if event != "heartbeat":
                print(event, round(time.monotonic() - start, 2), flush=True)
        binary = args.binary.resolve(strict=True)
        log("start", seconds=args.seconds, binarySHA256=binary_sha(binary), fixture="mock",
            transport="loopback", scriptSHA256=sha(Path(__file__).read_bytes()))
        with tempfile.TemporaryDirectory(prefix="aides-long-", dir="/private/tmp") as temp:
            root = Path(temp)
            server = Server(binary, root)
            try:
                exercise(server, root, args.seconds, log)
            except BaseException as error:
                log("failure", kind=type(error).__name__)
                raise
            finally:
                server.stop()


if __name__ == "__main__":
    main()
