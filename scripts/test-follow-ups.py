#!/usr/bin/env python3
"""Run paired, local Queue and Steer races against the debug App Server.

Only the model is scripted. The barrier is the durable dispatch of lookup 2,
after the first verified hit and before its proposed follow-up is returned.
"""
import argparse
import json
from pathlib import Path
import runpy
import tempfile
import time

base = runpy.run_path(str(Path(__file__).with_name("test-context.py")))
fixtures = base["fixtures"]
require, uid = base["require"], base["uid"]
wait, find, terminal = (fixtures[name] for name in ("wait_for", "find", "wait_for_task"))
Client, Server, stage = (base[name] for name in ("Client", "Server", "stage"))
model_name = "loop-preview-fixture"
narrow = "只用第一份，不再读报告。"


def setup(server, root):
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data.resolve())
    anonymous = server.start()
    owner, other = [anonymous.post("/pair", {"name": name, "code": server.invite()})
                    for name in ("Follow-up fixture", "Follow-up peer")]
    client, peer = [Client(server.port, device["token"]) for device in (owner, other)]
    model = fixtures["add_model"](client, "Follow-up checks", "mock", model_name)
    workspace = fixtures["register_local_desktop"](server, client, owner["deviceID"])
    area, project, binding = uid(), uid(), uid()
    client.post("/areas", dict(id=area, name="Follow-ups", icon="hammer"))
    client.post("/projects", dict(id=project, areaID=area, name="Synthetic"))
    package = Path(__file__).resolve().parents[1] / "Tests/Fixtures/Components/library"
    client.post("/context/components", dict(revision=0, change={"install":{"_0":stage(server, package)}}))
    install = client.post("/components/manage", dict(action="catalog"))["installations"][0]
    client.post("/components/manage", dict(action="join", workspaceID=workspace, revision=1, area=area,
                                            installation=install["id"], generation=install["generation"]))
    connector = dict(id=binding, area=area, component="library", kind="connector", entry="documents",
                     enabled=True, manual=False, eligible=False, version=0, projects=[])
    client.post("/context/components", dict(revision=2, change={"bind":{"_0":connector}}))
    folder = root / "synthetic"
    folder.mkdir()
    (folder / "验收标准.md").write_text("离线启动、断网恢复")
    (folder / "report.md").write_text("重新连接用时两秒")
    response = client.post("/context/components", dict(revision=3,
                           change={"importFiles":{"_0":binding, "_1":stage(server, folder)}}))
    docs = {d["name"]:d["id"] for d in response["documents"]}
    method = dict(connector, id=uid(), kind="skill", entry="review-spec", manual=True)
    client.post("/context/components", dict(revision=4, change={"bind":{"_0":method}}))
    return client, peer, workspace, project, model, docs


def receipt(state, task, text):
    rows = [r for r in state.get("chatFollowUps", []) if r["taskID"] == task and r["text"] == text]
    require(len(rows) == 1, "Expected exactly one server receipt for this input")
    return rows[0]


def request(workspace, chat, model, progress, mode, text):
    return dict(workspaceID=workspace, chatID=chat, taskID=progress["id"],
                originMessageID=progress["originMessageID"], attemptID=progress["attemptID"],
                requestID=uid(), mode=mode, text=text, approveCloud=False,
                expectedRoute=dict(modelID=model, kind="mock", model=model_name))


def comparison(server, client, peer, workspace, project, model, docs, mode):
    chat = uid()
    client.post("/chats", dict(id=chat, projectID=project, title="Compare", role="task"))
    before = {t["id"] for t in client.state()["tasks"]}
    options = client.post("/context/options", dict(id=chat))
    skill = next(item["id"] for item in options["items"] if item["kind"] == "skill")
    selection = dict(revision=options["revision"], modelID=model, lookup=True, skill=skill, documents=[], approved=[])
    task = client.post(f"/chats/{chat}/messages", dict(modelID=model, selection=selection,
        text="对照规范和验收记录，检查断网恢复是否达标，列出还缺的证据"))["tasks"][-1]["id"]

    def second_dispatched():
        calls, checkpoint = base["task_records"](server, task)
        return (checkpoint and len(calls) == 2 and all(c.get("dispatchedAt") for c in calls.values())
                and sum("receivedAt" in c for c in calls.values()) == 1)

    wait(second_dispatched, "Failed to enter the second lookup")
    progress = peer.request("GET", f"/tasks/{task}/progress?after=0")["summary"]
    require(progress["verified"] and progress["missing"], "The first batch lost its verified hit or gap")
    progress["id"] = task
    path = f"/chats/{chat}/follow-ups"
    accepted, applied, child = None, None, None
    scoped = mode == "steer"
    question = mode == "question"
    if mode != "control":
        text = {"interject":"目前到哪一步？请继续原核对，末尾写出进度。",
                "question":"插问：10 个苹果吃掉 3 个还剩几个？"}.get(mode, narrow)
        payload = request(workspace, chat, model, progress, "queue" if mode == "queue" else "steer", text)
        start = time.monotonic()
        state = peer.post(path, payload)
        accepted = round((time.monotonic() - start) * 1000)
        row = receipt(state, task, text)
        if mode == "interject":
            detail = row["progress"]
            require(detail["verified"] and detail["missing"], "Progress lost the verified hit or evidence gap")
        child = row.get("queuedTaskID")
        require(row["mode"] == payload["mode"] and bool(child) == (mode == "queue"), "Changed input mode")
        require(row["status"] in (["queued"] if child else ["received", "applied"]), "Bad initial receipt")
        require(receipt(peer.post(path, payload), task, text)["id"] == row["id"], "Retry duplicated input")
        peer.post(path, dict(payload, text="A mutated retry"), status=409)
        require(receipt(client.state(), task, text)["sequence"] == 1, "Receipt not visible to the other peer")
        if question:
            # The fixture echoes its actual input. A host progress string is
            # not an answer to this question even though it mentions "还剩".
            require(not row.get("answer"), "An arithmetic question received a canned progress update")
            rejected = request(workspace, chat, model, progress, "steer", "插问：月亮用英语怎么说？")
            client.post(path, rejected, status=409)
            queued = request(workspace, chat, model, progress, "queue", "请在核对完后写一句总结。")
            successor = receipt(client.post(path, queued), task, queued["text"])
            require(successor["sequence"] == 2 and successor["status"] == "queued",
                    "A rejected second question took a slot or made the queue run early")
        if not child:
            def was_applied():
                state = client.state()
                row = receipt(state, task, text)
                run = find(state["tasks"], id=task)
                require(row["status"] == "applied" or run["status"] in ("running", "queued"),
                        f"{mode} {row['status']} at {run['status']} ({run.get('error')})")
                return row["status"] == "applied"
            wait(was_applied, "Steer never applied")
            applied = round((time.monotonic() - start) * 1000)
    result = terminal(peer, task, "completed")
    trace = client.request("GET", "/context/trace/" + task)
    require(any(r["kind"] == "skill" for r in trace["sources"]), "Explicit Skill was lost")
    sources = [r for r in trace["sources"] if r["kind"] == "reference"]
    expected = {"验收标准.md":"断网恢复"}
    if not scoped:
        expected["report.md"] = "重新连接"
    require(len(sources) == len(expected), "Unexpected number of references")
    for name, marker in expected.items():
        ref = next(r for r in sources if r["location"]["id"] == docs[name])
        data = peer.request("GET", f"/context/source/{task}/" + ref["id"])
        require(marker in data["text"] and marker in result["result"], "Actual lookup data or reply is missing")
    require(("重新连接" in result["result"]) != scoped, "A stale report was used or the first task was abandoned")
    calls, checkpoint = base["task_records"](server, task)
    require(not checkpoint and len(calls) == trace["calls"] and all(c.get("receivedAt") for c in calls.values()),
            "Trace differs from durable deliveries")
    if question:
        require(sum(c.get("purpose") == "reply" for c in calls.values()) == 2,
                "Expected an independent delivery and one original reply")
        child, text_of_child = successor["queuedTaskID"], queued["text"]
        terminal(client, child, "completed")
        server.stop()
        server.start()
        for device in (client, peer):
            snapshot = device.state()
            item = receipt(snapshot, task, text)
            require(item["id"] == row["id"] and item.get("answer") == "模拟回复 · " + text.split("：", 1)[1]
                    and item["status"] == "applied" and item.get("continued"),
                    "The actual independent answer was not retained after reconnect")
            require(receipt(snapshot, task, text_of_child)["status"] == "started", "Queue did not run")
            require(not any(i["text"] == rejected["text"] for i in snapshot["chatFollowUps"]),
                    "Rejected question appeared after restart")
            require(find(snapshot["tasks"], id=task)["result"] == result["result"], "Original answer replaced")
        require(base["task_records"](server, task) == (calls, checkpoint), "Restart redelivered a reply")
    elif child:
        terminal(client, child, "completed")
        require(receipt(client.state(), task, text)["status"] == "started", "Queued message never started")
    final = client.state()
    require({t["id"] for t in final["tasks"]} - before == ({task, child} if child else {task}),
            "Unexpected cancellation, retry, or implicit queue")
    if mode != "control":
        peer.post(path, dict(payload, requestID=uid()), status=409)
        require(receipt(peer.post(path, payload), task, text)["id"] == row["id"], "Late retry duplicated input")
        if mode == "interject":
            applied_row = receipt(final, task, text)
            answer = applied_row.get("answer", "")
            require(applied_row.get("continued") and f"已核验 {detail['verified']} 项" in answer
                    and f"尚缺 {detail['missing']} 项" in answer,
                    "No user-visible progress answer from the accepted checkpoint")
        events = peer.request("GET", f"/tasks/{task}/progress?after=0")
        require(text not in json.dumps(events, ensure_ascii=False), "Follow-up text leaked to progress")
    print("PASS", mode, "receipt ms", accepted, "observed application ms", applied,
          "parent calls", len(calls), "references", len(sources), flush=True)
    return len(calls)


def interrupted(server, client, peer, workspace, project, *_):
    fixture = "context-pause-fixture"
    model = fixtures["add_model"](client, "Follow-up interruption", "mock", fixture)
    chat = uid()
    client.post("/chats", dict(id=chat, projectID=project, title="Interrupt", role="task"))
    task = client.post(f"/chats/{chat}/messages", dict(modelID=model, text="Hello"))["tasks"][-1]["id"]
    draft = peer.request("GET", "/reply-preview", timeout=15)["preview"]
    require(draft["id"] == task, "Unexpected stream")
    path = f"/chats/{chat}/follow-ups"

    def make(mode, text):
        payload = request(workspace, chat, model, draft, mode, text)
        payload["expectedRoute"]["model"] = fixture
        return payload

    update = make("steer", "Keep the original goal and include a brief summary.")
    queue = make("queue", "Read the previous answer.")
    undo = make("queue", "Withdraw this one.")
    other = uid()
    client.post("/chats", dict(id=other, projectID=project, title="Unrelated", role="task"))
    peer.post(f"/chats/{other}/follow-ups", dict(update, chatID=other), status=409)
    for order, (actor, payload) in enumerate(((peer, update), (client, queue), (peer, undo)), 1):
        state = actor.post(path, payload)
        row = receipt(state, task, payload["text"])
        require(row["sequence"] == order, "Incorrect acceptance order across devices")
    withdrawn = dict(workspaceID=workspace, chatID=chat, taskID=task,
                     id=row["id"], queuedTaskID=row["queuedTaskID"])
    peer.post(f"/chats/{chat}/withdraw-follow-up", withdrawn)
    require(receipt(client.state(), task, undo["text"])["status"] == "withdrawn", "Undo missing")
    child = receipt(client.state(), task, queue["text"])["queuedTaskID"]
    server.stop()
    server.start()
    terminal(peer, task, "waiting")
    waiting = client.request("GET", f"/tasks/{task}/progress?after=0")["summary"]
    require(waiting["reason"] == "deliveryUnknown", "Interrupted call was not reconciled")
    require(find(peer.state()["tasks"], id=child)["status"] == "queued", "Queue passed waiting parent")
    require(receipt(peer.post(path, update), task, update["text"])["sequence"] == 1, "Lost retry identity")
    peer.post(f'/tasks/{task}/resume?after={waiting["sequence"]}', {})
    fresh = client.request("GET", "/reply-preview", timeout=15)["preview"]
    require(fresh["id"] == task and fresh["attemptID"] != draft["attemptID"], "Retry ownership lost")
    peer.post(path, dict(update, requestID=uid()), status=409)
    client.post(f"/tasks/{task}/cancel", {})
    terminal(peer, task, "cancelled")
    terminal(client, child, "running")
    require(receipt(peer.state(), task, queue["text"])["status"] == "started", "Parent stop cancelled queue")
    peer.post(f"/tasks/{child}/cancel", {})
    terminal(client, child, "cancelled")
    require(find(client.state()["tasks"], id=withdrawn["queuedTaskID"])["status"] == "cancelled",
            "Withdrawn queue ran after restart")
    print("PASS delivery interruption, restart, deduplication, withdrawal, stale attempt and explicit stop")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    cases = ["control", "queue", "steer", "interject", "question", "restart"]
    parser.add_argument("--cases", nargs="+", choices=cases, default=cases)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-followup-") as temp:
        root = Path(temp)
        server = Server(args.binary.resolve(strict=True), root)
        try:
            inputs = setup(server, root)
            counts = {mode: comparison(server, *inputs, mode) for mode in args.cases if mode != "restart"}
            if "control" in counts and "queue" in counts:
                require(counts["control"] == counts["queue"], "Queue changed the parent model call count")
            if "restart" in args.cases:
                interrupted(server, *inputs)
        finally:
            server.stop()


if __name__ == "__main__":
    main()
