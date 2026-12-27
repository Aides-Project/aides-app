#!/usr/bin/env python3
"""Synthetic loopback clients. Real files and sandbox, controlled main inference."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tempfile
import threading
from contextlib import closing
import time

context = runpy.run_path(str(Path(__file__).with_name("test-context.py")))
Server, Client, uid, require, fixtures = (context[k] for k in ("Server", "Client", "uid", "require", "fixtures"))
find, wait = fixtures["find"], fixtures["wait_for_task"]
script = 'test 4 -eq $((2 + 2))\nprintf "OUTPUT-SENTINEL\\n"\n'


class VMObserver:
    """Sample only children of this throwaway host. Never inspect arguments."""
    def __init__(self, pid):
        self.pid = pid
        self.seen = set()
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.observe, daemon=True)
        self.thread.start()

    def observe(self):
        while not self.done.wait(0.025):
            rows = subprocess.run(["/usr/bin/pgrep", "-P", str(self.pid), "-x", "AidesLinuxVM"],
                                  capture_output=True, text=True, timeout=2)
            self.seen.update(rows.stdout.splitlines())

    def stop(self):
        self.done.set()
        self.thread.join(timeout=3)
        require(not self.thread.is_alive(), "VM observation did not stop")


def reject_old_writer(server, previous):
    # A disposable database copy preserves the private request and checkpoint.
    # Only the synthetic SQLite database is copied, without the project folder.
    with tempfile.TemporaryDirectory() as base:
        old = Server(previous.resolve(), Path(base))
        old.data.mkdir()
        copy = old.data / "aides.sqlite3"
        with closing(sqlite3.connect((server.data / copy.name).as_uri() + "?mode=ro", uri=True)) as src:
            with closing(sqlite3.connect(copy)) as dest:
                src.backup(dest)

        def dump():
            with closing(sqlite3.connect(copy)) as db:
                return sorted(db.iterdump())

        before = dump()
        try:
            old.start()
        except fixtures["SmokeFailure"]:
            require(old.process.poll() not in (None, 0) and "context authorization" in old.log_path.read_text().lower(),
                    "Older server failed for an unrelated reason")
        else:
            raise AssertionError("Old server accepted operation-bearing workspace")
        finally:
            old.stop()
        require(before == dump(), "Older server changed the isolated copy")
        print("PASS pre-operation server rejects versioned approval and leaves the copy unchanged")


def exercise(server, root, preview, linux, reviewer, previous):
    public = server.start()
    owner, guest = (public.post("/pair", {"code": server.invite(), "name": name})
                    for name in ("Operation Preview", "Paired reviewer"))
    client, peer = (Client(server.port, member["token"]) for member in (owner, guest))
    model = fixtures["add_model"](client, "Operation fixture", "mock", "context-fixture")
    area = uid()
    client.post("/areas", {"id": area, "name": "Coding", "icon": "hammer"})

    def bind(platform="trustedMac", text=script):
        project, ticket = uid(), uid()
        folder = root / project
        folder.mkdir()
        (folder / "check.sh").write_text(text)
        client.post("/projects", {"id": project, "areaID": area, "name": "Checks " + platform})
        (server.data / "ProjectChoices").mkdir(exist_ok=True)
        (server.data / "ProjectChoices" / ticket).write_text(json.dumps({
            "project": project, "area": area, "path": str(folder.resolve()), "device": owner["deviceID"],
            "platform": platform, "canReport": True, "createdAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}))
        route = f"/projects/{project}/check-folder"
        peer.post(route, {"ticket": ticket}, 403)
        state = client.post(route, {"ticket": ticket})
        client.post(route, {"ticket": ticket}, 403)
        binding = find(state["projects"], id=project)["checkBinding"]["id"]
        return project, folder, binding

    def start(name, mode="ask", source=None, bad=None):
        project, folder, binding = source or local
        chat = uid()
        client.post("/chats", {"id": chat, "projectID": project, "title": name, "role": "task"})
        intent = {"binding": binding, "runCheck": True, "report": name}
        if mode != "ask":
            route = f"/chats/{chat}/approval"
            if mode == "full":
                client.post(route, {"mode": mode, "confirmed": False}, 403)
            changed = client.post(route, {"mode": mode, "confirmed": True})
            intent["policy"] = find(changed["threads"], id=chat)["approval"]["version"]
        message = {"modelID": model, "text": f"Run check.sh and create {name}", "operation": intent}
        state = client.post(f"/chats/{chat}/messages", message, bad or 200)
        if not bad:
            return state["tasks"][-1]["id"], chat, folder / name

    def details(task):
        return peer.request("GET", f"/tasks/{task}/operations?review=1")

    def check_visibility(task):
        route = f"/tasks/{task}/operations"
        review = details(task)
        require(review["entries"] and review["originDevice"] == owner["deviceID"]
                and client.request("GET", route) == review, "Origin and explicit peer review disagree")
        # Opening a review must not opt other requests into receiving private content.
        metadata = {"sequence", "originDevice", "executionDevice", "approver", "decisionStatus"}
        summary = {key: value for key, value in review.items() if key in metadata}
        # The public progress projection contains the sealed action sequence.
        # Check its complete shape before comparing every recipient's summary.
        plan = review["plan"]
        require(plan["taskID"] == task and plan["sequence"] == review["sequence"]
                and set(plan) <= {"workspaceID", "taskID", "chatID", "originMessageID", "attemptID",
                                   "sequence", "status", "steps"}
                and all(set(step) <= {"id", "action", "status", "exitCode"}
                        and ("exitCode" not in step or (step["action"] == "validate" and step.get("status") == "verified"))
                        for step in plan["steps"]), "Unexpected private fields in public progress")
        summary["plan"] = plan
        summary["entries"] = []
        for reader, query in ((peer, ""), (peer, "?review=0"), (peer, "?pending=1"),
                              (peer, "?pending=1&review=1"), (client, "?pending=1")):
            require(reader.request("GET", route + query) == summary, "Operation details leaked into a summary")
        return review["entries"][-1]

    def pending(task, action):
        wait(peer, task, "waiting")
        result = details(task)
        require(result["entries"], f"Missing review for {action}")
        item = result["entries"][-1]
        require(item["status"] == "pending" and item["action"] == action, f"Expected pending {action}")
        return {"sequence": result["sequence"], "approve": True, "id": item["id"], "fingerprint": item["fingerprint"]}

    def completed(task, chat, target, code=0, reviews=0):
        wait(peer, task, "completed")
        entries = details(task)["entries"]
        require([x["action"] for x in entries] == ["inspect", "validate", "createReport", "verifyReport"]
                and all(x["status"] == "verified" for x in entries) and entries[1]["exitCode"] == code,
                "Incomplete or incorrect receipts")
        events = peer.request("GET", f"/tasks/{task}/progress?after=0")
        messages = find(peer.state()["threads"], id=chat)["messages"]
        report = target.read_text()
        require(len(messages) == 2 and messages[-1]["id"] == task and f"exit {code}" in str(messages[-1])
                and "verified its identity" in str(messages[-1]), "Missing final observation or duplicate response")
        require(entries[2]["id"] in report and f"Exit status {code}" in report and
                ("Result PASS" if code == 0 else "Result FAIL") in report, "Incorrect report")
        require("OUTPUT-SENTINEL" not in str([messages, entries, events, report])
                and not any(token in str(events) for token in (target.name, "check.sh", entries[1]["fingerprint"])),
                "Private material leaked to progress or context")
        calls, checkpoint = context["task_records"](server, task)
        require(not checkpoint and sorted(x["purpose"] for x in calls.values()) == ["reply"] + ["review"] * reviews,
                "Extra inference or checkpoint")
        return entries

    observer = VMObserver(server.process.pid) if linux else None
    local = bind()
    if reviewer:
        route = "/local-models/operation-reviewer"
        selection = client.post(route, {"action": "enable", "model": reviewer})["selection"]

        def ready():
            status = peer.request("GET", route)
            require(status["selection"] == selection, "Reviewer selection changed")
            return status["state"] == "ready"

        fixtures["wait_for"](ready, "Reviewer not ready", 120)
        server.stop()
        server.start()
        fixtures["wait_for"](ready, "Reviewer did not return after restart", 120)
        turn = start("review.md", "delegate")
        task = turn[0]
        # A model suggestion can never authorize the process.
        first = pending(task, "validate")
        decision = f"/tasks/{task}/operations/decision"
        peer.post(decision, first)
        result = fixtures["wait_for"](
            lambda: find([x for x in client.state()["tasks"] if x["status"] in ("waiting", "failed", "completed")],
                         id=task), "No reviewer outcome", 30)
        if result["status"] == "waiting":
            peer.post(decision, pending(task, "createReport"))
        completed(*turn, reviews=2)
        calls = context["task_records"](server, task)[0].values()
        receipts = [c for c in calls if c["purpose"] == "review"]
        require(all(c.get("receivedAt") and c.get("operationReview") and c["networkBytes"] == 0 for c in receipts)
                and len({c["operationReview"]["operationID"] for c in receipts}) == 2,
                "Expected two distinct, local-only review receipts")
        client.post(route, {"action": "disable", "expectedID": selection["id"]})
        require(peer.request("GET", route)["state"] == "disabled", "Reviewer not disabled")
        print("PASS real MLX", reviewer, "prewarm, restart, 2 reviews, real check, report decision",
              "manual" if result["status"] == "waiting" else "delegated")
        return
    sample = start("verified.md", "full")
    completed(*sample)
    check_visibility(sample[0])
    stdout = b"OUTPUT-SENTINEL\n"
    framed = f"Aides-stdio-v1:{len(stdout)}:".encode() + stdout
    require(hashlib.sha256(framed).hexdigest() in sample[2].read_text(), "Wrong process output hash")
    print("PASS automatic inspect → real Seatbelt check → exclusive create → reopen → one answer")
    requested = start("approval.md")
    task, chat, target = requested
    decision = f"/tasks/{task}/operations/decision"
    first = pending(task, "validate")
    route = f"/tasks/{task}/operations"
    public.request("GET", route, status=401)
    public.request("GET", route + "?review=1", status=401)
    public.post(decision, first, 401)
    if preview:
        (server.data / "preview.json").write_text(json.dumps({"port": server.port, "credential": owner}))
        print("Preview ready", root, flush=True)
        return
    if previous:
        reject_old_writer(server, previous)
    temporary = public.post("/pair", {"code": server.invite(), "name": "Temporary reviewer"})
    retired = Client(server.port, temporary["token"])
    require(retired.request("GET", route + "?review=1") == details(task), "Paired review missing")
    client.request("DELETE", "/devices/" + temporary["deviceID"])
    retired.request("GET", route, status=401)
    retired.request("GET", route + "?review=1", status=401)
    retired.post(decision, first, 401)
    require(pending(task, "validate") == first, "Unauthorized request changed a pending decision")
    print("PASS unpaired and revoked clients cannot read or decide even with the exact proposal")
    # Waiting releases the serial queue. A greeting needs no capabilities.
    greeting = uid()
    client.post("/chats", {"id": greeting, "title": "Hello", "role": "task"})
    reply = client.post(f"/chats/{greeting}/messages", {"modelID": model, "text": "Hello"})["tasks"][-1]["id"]
    wait(client, reply, "completed")
    require(not details(reply)["entries"] and len(context["task_records"](server, reply)[0]) == 1,
            "Plain greeting used a planner or project capability")
    client.post(f'/tasks/{task}/resume?after={first["sequence"]}', {}, 409)
    client.post(decision, {**first, "fingerprint": "0" * 64}, 409)
    require(not target.exists(), "Effects before consent")

    def decide(c):
        try:
            c.post(decision, first)
            return 200
        except fixtures["SmokeFailure"] as error:
            if "got 409" in str(error):
                return 409
            raise

    with ThreadPoolExecutor(2) as pool:
        require(sorted(pool.map(decide, (client, peer))) == [200, 409], "Approval race")
    second = pending(task, "createReport")
    proposal = check_visibility(task)
    require(proposal["id"] == second["id"] and second["id"] in proposal["changes"],
            "Explicit review omitted the proposed report")
    peer.post(decision, first, 409)
    require(not target.exists() and second["sequence"] > first["sequence"], "Approval crossed operations")
    peer.post(decision, second)
    completed(*requested)
    require(target.read_text() == proposal["changes"], "Written report differs from the reviewed change")
    print("PASS private peer summaries, explicit review and exact report across devices")
    client.post(decision, second, 409)
    print("PASS two devices, one winning approval per action, no replay")
    task, chat, target = start("denied.md", "delegate")
    request = pending(task, "validate")
    peer.post(f"/tasks/{task}/operations/decision", {**request, "approve": False})
    wait(client, task, "cancelled")
    require(not target.exists() and details(task)["entries"][-1]["status"] == "denied", "Denial lost")
    print("PASS missing local reviewer requires manual approval, denial has no effect")
    start("../escape.md", bad=400)
    victim = local[1] / "existing.md"
    victim.write_text("ORIGINAL")
    alias = local[1] / "alias.md"
    alias.symlink_to(victim)
    for name in (victim.name, alias.name):
        conflict = start(name, "full")[0]
        wait(client, conflict, "waiting")
        require(victim.read_text() == "ORIGINAL" and alias.is_symlink(), "Existing report or link was changed")
        client.post(f"/tasks/{conflict}/cancel", {})
    print("PASS existing report and symlink cannot be overwritten")
    other = bind()
    task, _, target = start("changed.md", source=other)
    decision = pending(task, "validate")
    (other[1] / "check.sh").write_text("exit 7\n")
    peer.post(f"/tasks/{task}/operations/decision", decision, 409)
    client.post(f"/tasks/{task}/cancel", {})
    require(not target.exists(), "Changed script executed")
    print("PASS changed script and invalid destination rejected")
    blocked, _, no_file = start("untrusted.md", "full", bind("untrustedMac"))
    wait(peer, blocked, "waiting")
    info = details(blocked)
    require(not no_file.exists() and info["entries"][-1]["reason"] == "requiresMacIsolation",
            "Untrusted Mac execution did not fail closed")
    peer.post(f'/tasks/{blocked}/resume?after={info["sequence"]}', {}, 409)
    peer.post(f"/tasks/{blocked}/cancel", {})
    print("PASS incompatible Mac payload paused without offering a weaker execution mode")
    # In Full access, a Linux process still requires a human approval.
    vm_source = bind("linux", 'test "$(uname -s)" = Linux\ntest "$(id -u)" = 65534\n'
                              'test "$(ls /sys/class/net)" = lo\nprintf guest-only\nexit 13\n')
    vm_turn = start("guest.md", "full", vm_source)
    task = vm_turn[0]
    approval = pending(task, "validate")
    require(details(task)["entries"][-1]["environment"] == "linuxVM", "Linux lost its isolation floor")
    if observer:
        require(not observer.seen, "Linux helper launched before approval")
    peer.post(f"/tasks/{task}/operations/decision", approval)
    if linux:
        completed(*vm_turn, code=13)
        observer.stop()
        require(len(observer.seen) == 1, "Expected exactly one isolated guest helper")
        print("PASS observed zero helpers before Linux approval and one for the Linux operation")
        require(hashlib.sha256(b"guest-only").hexdigest() in vm_turn[2].read_text(), "Wrong guest output")
        print("PASS real Linux guest → bounded exit and digest → separately verified host report")
    else:
        wait(client, task, "failed")
        require(not vm_turn[2].exists() and details(task)["entries"][-1]["status"] == "failed", "VM fell back")
        print("PASS missing VM capability cannot fall back to host execution")
    for case in ("match", "absent", "cancel"):
        match = case == "match"
        server.stop()
        server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
        server.start()
        turn = start(f"crash-{case}.md", "full")
        task, _, target = turn
        require(server.process.wait(timeout=20) == 86 and target.exists(), "Fault injection missed create")
        inode = target.stat().st_ino
        if case == "absent":
            target.rename(target.with_suffix(".moved"))
        server.stop()
        del server.environment["AIDES_TEST_CRASH_AFTER_REPORT"]
        server.start()
        wait(peer, task, "waiting")
        before = details(task)
        if case == "cancel":
            peer.post(f"/tasks/{task}/cancel", {})
            wait(client, task, "cancelled")
            saved = details(task)["entries"][-1]
            require(saved["status"] == "verified" and saved["action"] == "createReport"
                    and target.stat().st_ino == inode, "Cancellation hid the existing artifact")
            continue
        peer.post(f'/tasks/{task}/resume?after={before["sequence"]}', {})
        if match:
            receipts = completed(*turn)
            require(receipts[2]["id"] == before["entries"][2]["id"] and target.stat().st_ino == inode, "Repeated write")
        else:
            wait(client, task, "waiting")
            require(not target.exists() and details(task)["entries"][-1]["status"] == "unknown", "Blind retry")
            client.post(f"/tasks/{task}/cancel", {})
    print("PASS post-create crash, exact reconciliation, cancellation audit and no replay on missing result")
    # A policy change is versioned even if the user later selects the original mode.
    task, chat, target = start("revoked.md")
    old = pending(task, "validate")
    changed = client.post(f"/chats/{chat}/approval", {"mode": "full", "confirmed": True})
    version = find(changed["threads"], id=chat)["approval"]["version"]
    client.post(f"/chats/{chat}/approval", {"mode": "ask", "previous": version, "confirmed": False})
    peer.post(f"/tasks/{task}/operations/decision", old, 409)
    peer.request("GET", f"/tasks/{task}/operations", status=403)
    peer.request("GET", f"/tasks/{task}/operations?review=1", status=403)
    peer.post(f"/tasks/{task}/cancel", {})
    require(not target.exists(), "Replacing the policy reauthorized an old proposal")
    # Disabling the loop while waiting must stop both new operations and old approvals.
    task, _, target = start("disabled.md")
    old = pending(task, "validate")
    server.stop()
    server.environment["AIDES_DISABLE_AGENT_LOOP"] = "1"
    server.start()
    peer.post(f"/tasks/{task}/operations/decision", old, 409)
    start("no-loop.md", "full", bad=403)
    require(not target.exists(), "Disabled execution continued")
    peer.post(f"/tasks/{task}/cancel", {})
    server.stop()
    del server.environment["AIDES_DISABLE_AGENT_LOOP"]
    server.environment["AIDES_DISABLE_SYNC"] = "1"
    server.start()
    fallback = start("no-sync.md")
    task = fallback[0]
    for action in ("validate", "createReport"):
        approval = pending(task, action)
        client.post(f"/tasks/{task}/operations/decision", approval)
    wait(peer, task, "completed")
    require(fallback[2].is_file(), "Disabled sync suppressed authorized checks")
    print("PASS authority changed, loop disabled and approval without incremental sync")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--preview", action="store_true")
    parser.add_argument("--linux", action="store_true")
    parser.add_argument("--previous-server", type=Path, help="Test refusal by the signed pre-operation v2 server")
    parser.add_argument("--review-cache", type=Path, help="Existing isolated temporary MLX model cache")
    parser.add_argument("--reviewer", choices=["qwen3.5-4b-4bit", "qwen3.5-9b-4bit"])
    args = parser.parse_args()
    if args.reviewer or args.review_cache:
        if not (args.reviewer and args.review_cache) or args.preview or args.linux:
            parser.error("Supply both reviewer flags for a standalone real review run")
        cache = args.review_cache.resolve(strict=True)
        variant = cache / args.reviewer
        if (not cache.is_relative_to(Path("/private/tmp")) or variant.is_symlink()
                or not (variant / ".aides-ready").is_file()):
            parser.error("Use a verified reviewer under /private/tmp")
    tmp = None if args.preview else tempfile.TemporaryDirectory()
    root = Path(tempfile.mkdtemp(prefix="aides-context-preview-", dir="/private/tmp") if args.preview else tmp.name)
    server = Server(args.binary.resolve(), root)
    try:
        if args.reviewer:
            server.environment["AIDES_MODEL_CACHE_DIR"] = str(cache)
        exercise(server, root, args.preview, args.linux, args.reviewer, args.previous_server)
    finally:
        server.stop()
        if tmp:
            tmp.cleanup()
