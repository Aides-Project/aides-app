#!/usr/bin/env python3
"""Exercise paired Home API boundaries on a new, loopback-only server."""
import argparse
import datetime
import fcntl
import json
import time
import runpy
import tempfile
import uuid
from pathlib import Path

fixtures = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (fixtures[key] for key in ("Client", "IsolatedServer", "require"))


def check_answers(a, b, workspace, model):
    """Record only synthetic answer text and latency, never device or task tokens."""
    def ask(thread, name, prompt, language="en"):
        query = dict(workspaceID=workspace, action="ask", question=prompt,
                     language=language, conversationID=thread)
        start = time.monotonic()
        result = a.request("POST", "/home/action", query, timeout=105)
        ms = round((time.monotonic() - start) * 1000)
        turn = next(row for row in result["conversations"] if row["id"].lower() == thread.lower())["turns"][-1]
        text = turn["answer"]
        require(text.strip() and "<think" not in text.lower() and "</think" not in text.lower(),
                "Unusable Home answer")
        print("SYNTHETIC", json.dumps(dict(name=name, elapsedMS=ms, answer=text, sources=len(turn.get("tasks", []))),
                                      ensure_ascii=False), flush=True)
        require(not b.request("GET", "/home")["conversations"], "Home answers crossed devices")
        return turn

    # One explicitly provided scenario, then a correction in the same private thread.
    private = str(uuid.uuid4())
    ask(private, "before", "现在是 09:05。西厅的麦克风已经验收。东厅必须场地和麦克风两项均验收后才能开放。"
        "东厅场地已验收，但麦克风还没收到检测结果。现在能开放东厅吗？接下来先做什么？", "zh")
    ask(private, "after", "更正，09:10 东厅麦克风也已验收通过，其他条件不变。现在东厅能开放了吗？", "zh")
    ask(str(uuid.uuid4()), "detail", "Describe four different ways to organize a bookshelf. "
        "Give one numbered line for each, with an advantage and disadvantage.")

    # Create two real task receipts. Check source identity after interpretation
    # and fail closed after archiving the referenced chat on the other device.
    for title in ["Lantern layout", "Maple index"]:
        chat = next(c for c in a.post("/chats", dict(title=title, role="task"))["threads"] if c["title"] == title)
        a.post(f'/chats/{chat["id"]}/messages', dict(text="Prepare " + title, modelID=model))
        fixtures["wait_for_reply"](a, chat["id"], "Test model received: Prepare " + title)
    work = a.state()
    thread = str(uuid.uuid4())
    first = ask(thread, "list", "Which tasks just finished?")
    require(len(first.get("tasks", [])) == 2, "Expected two current sources")
    ref = first["tasks"][1]
    latest = ask(thread, "detail-source", "What should I do about the second one?")
    require(latest.get("tasks") == [ref], "The second source changed across turns")
    check = dict(workspaceID=workspace, action="openTask", conversationID=thread, task=ref)
    a.post("/home/action", check)
    require(a.state()["tasks"] == work["tasks"], "Home changed the original tasks")
    b.post(f'/chats/{ref["chatID"]}/archive', {})
    a.post("/home/action", check, status=409)
    require(all(row["id"].lower() != thread for row in a.request("GET", "/home")["conversations"]),
            "The archived source remained visible in an earlier answer")
    print("PASS synthetic answers, source identity, authorized lookup and paired withdrawal")


def check_history(server, a, b, workspace, source):
    """Send synthetic questions only. Never import answers or seed a ledger."""
    prompts = json.loads(source.read_text(encoding="utf-8"))
    require(isinstance(prompts, list) and len(prompts) == 6 and
            all(isinstance(q, str) and 1 <= len(q) <= 4096 for q in prompts),
            "Expected six synthetic questions, up to 4096 characters each")
    thread = str(uuid.uuid4())
    before = a.state()
    observed = []

    def submit(name, question):
        start = time.monotonic()
        query = dict(workspaceID=workspace, action="ask", question=question, language="en", conversationID=thread)
        result = a.request("POST", "/home/action", query, timeout=105)
        elapsed = round((time.monotonic() - start) * 1000)
        turns = next(row for row in result["conversations"] if row["id"].lower() == thread)["turns"]
        require(len(turns) == len(observed) + 1 and turns[:-1] == observed, "A prior Home turn changed")
        latest = turns[-1]
        observed.append(latest)
        require(not latest.get("tasks") and not latest.get("itemVersions"), "Unexpected workspace evidence")
        require(not b.request("GET", "/home")["conversations"], "History crossed devices")
        print("HISTORY", json.dumps(dict(step=name, elapsedMS=elapsed, omitted=latest.get("omittedHistory", False),
                                            replyChars=len(latest["answer"]))), flush=True)
        return latest["answer"]

    for index, question in enumerate(prompts, start=1):
        answer = submit("input-" + str(index), question)
        require(answer.strip() and "local model" not in answer.lower(), "A long question fell back")
    server.stop()
    server.start()
    independent = submit("independent", "What is 14 plus 26? Reply with the number only.")
    require("40" in independent, "Short independent question lost after long history")
    require(any(turn.get("omittedHistory") for turn in observed), "History never exceeded capacity")
    follow = submit("follow", "Add ten to your previous answer. Reply with the number only.")
    require("50" in follow, "Current reply lost after fitting")
    earliest = submit("first", "What was my first question?")
    require("earlier context" in earliest, "Unretained premise treated as current")
    new = submit("fresh", "New topic: What is eight times seven? Reply with only the number.")
    require("56" in new and not observed[-1].get("omittedHistory"), "New topic retained old context")
    after = a.state()
    require(after["threads"] == before["threads"] and after["tasks"] == before["tasks"],
            "Private history test changed ordinary work")
    print("PASS six live Home turns, restart, fit disclosure, last reply, missing premise and new topic")


def exercise(server, installed=None, answers=False, history=None):
    invitation = server.invite()
    anon = server.start()
    anon.request("GET", "/home", status=401)
    owner = anon.post("/pair", dict(code=invitation, name="Synthetic host"))
    a = Client(server.port, owner["token"])
    second = anon.post("/pair", dict(code=a.post("/pair/invites", {})["code"], name="Synthetic peer"))
    b = Client(server.port, second["token"])
    capability = a.request("GET", "/sync/bootstrap")
    require(capability.get("homeAgentVersion") == 1, "Home not advertised")
    workspace = capability["cursor"]["workspaceID"]
    empty = a.request("GET", "/home")
    require(empty["workspaceID"] == workspace and not empty["items"] and not empty["modelAvailable"], "Unexpected initial state")
    require(not a.state()["areas"] and not a.state()["threads"], "Home created ordinary chat or Area")
    print("PASS paired capability, no model, no Area, no ordinary chat")

    def action(client, kind, **fields):
        return client.post("/home/action", dict(workspaceID=workspace, action=kind, **fields))

    custom = dict(empty["settings"], notifications=True)
    written = action(a, "settings", settings=custom)
    require(written["settings"]["notifications"] and not b.request("GET", "/home")["settings"]["notifications"],
            "Device preference crossed a pairing")
    b.post("/home/action", dict(workspaceID=workspace, action="settings", settings=custom), status=409)
    a.post("/home/action", dict(workspaceID=str(uuid.uuid4()), action="clear"), status=409)
    a.post("/home/action", dict(workspaceID=workspace, action="open", itemID="gone", version="old"), status=409)
    print("PASS device-specific notifications, settings conflict, wrong workspace and obsolete item")

    conversation = str(uuid.uuid4())
    cursors = [(client, client.request("GET", "/sync/bootstrap")["cursor"]) for client in (a, b)]
    result = action(a, "ask", question="现在有什么需要处理？", language="zh", conversationID=conversation)
    require("0" in result["conversations"][0]["turns"][0]["answer"], "Unexpected deterministic answer")
    for client, cursor in cursors:
        token = "{workspaceID}.{generation}.{position}".format(**cursor)
        page = client.request("GET", "/sync/changes?after=" + token, timeout=20)
        position = cursor["position"] + 1
        expected = dict(position=position, previousRevision=result["revision"] - 1, revision=result["revision"],
                        events=[], patches=[], invalidate=False)
        require(not page["reset"] and not page["hasMore"] and page["commits"] == [expected] and
                page["cursor"] == dict(cursor, position=position) and page["revision"] == result["revision"],
                "Home write exposed data or requested a full workspace reload")
    print("PASS both HTTP cursors advance by one empty ordinary commit for a private Home answer")
    require(not b.request("GET", "/home")["conversations"], "Private question was exposed to a peer")
    b.post("/home/action", dict(workspaceID=workspace, action="ask", conversationID=conversation,
                               question="Continue"), status=409)
    server.stop()
    server.start()
    require(a.request("GET", "/home")["conversations"] == result["conversations"], "Lost a conversation on recovery")
    require(not a.state()["threads"] and not a.state()["tasks"], "Home polluted chat or task history")
    print("PASS private Home reply, peer isolation, SQLite restart and no ordinary Run")

    model = fixtures["add_model"](a, "Ordinary", "mock", "mock-a")
    action(b, "clear")
    require(a.request("GET", "/home")["conversations"] == result["conversations"], "A peer deleted a private reply")
    chat = a.post("/chats", dict(title="Ordinary conversation", role="task"))["threads"][0]
    a.post(f'/chats/{chat["id"]}/messages', dict(text="An ordinary reply", modelID=model))
    fixtures["wait_for_reply"](a, chat["id"], "Test model received: An ordinary reply")
    require(not a.request("GET", "/home")["modelAvailable"], "Home inherited ordinary chat selection")
    status_id = str(uuid.uuid4())
    progress = action(a, "ask", question="哪些任务刚完成？", language="zh", conversationID=status_id)
    turn = progress["conversations"][0]["turns"][-1]
    require("Ordinary conversation" in turn["answer"] and len(turn["tasks"]) == 1, "No live completed task")
    ref = turn["tasks"][0]
    require(ref["chatID"] == chat["id"], "Incorrect source chat")
    action(a, "openTask", conversationID=status_id, task=ref)
    check = dict(workspaceID=workspace, action="openTask", conversationID=status_id, task=ref)
    b.post("/home/action", check, status=409)
    a.post("/home/action", dict(check, task=dict(ref, version="obsolete")), status=409)
    follow = action(a, "ask", question="What about the first one?", language="en", conversationID=status_id)
    require(follow["conversations"][0]["turns"][-1].get("tasks") == [ref], "Follow-up lost its source")
    def ask_same(text):
        value = action(a, "ask", question=text, language="en", conversationID=status_id)
        thread = next(row for row in value["conversations"] if row["id"].lower() == status_id.lower())
        return thread["turns"][-1]

    mine = ask_same("Are any jobs waiting for me to respond?")
    require("0 matching items waiting for your input" in mine["answer"], "Wrong user review count")
    def one_confirmed_reply(turn):
        return (turn["answer"].startswith("The verified task had a reply.") and
                "Check the original receipt" in turn["answer"] and not turn.get("tasks"))

    theirs = ask_same("Are any jobs waiting for you to respond?")
    require(one_confirmed_reply(theirs),
            "An assistant reply was mistaken for a request for user input")
    proof = ask_same("Can a reply prove an external action was completed?")
    require("does not prove execution" in proof["answer"] and not proof.get("tasks"),
            "A reply was treated as an external action receipt")
    server.stop()
    server.start()
    gaps = ask_same("Only the exceptions")
    require(one_confirmed_reply(gaps),
            "Lost the coverage scope or fabricated an exception on restart")
    require(not b.request("GET", "/home")["conversations"], "Coverage answers crossed devices")
    print("PASS paired Home distinguishes waiting roles, replies and execution, with restart and no model")
    action(a, "delete", conversationID=conversation)
    require(len(a.state()["threads"][0]["messages"]) == 2, "Deleting a Home reply mutated regular chat")
    expected_history = a.request("GET", "/home")["conversations"]
    scope = dict(chat={"_0": chat["id"]})

    def automatic(client, target, enabled):
        revision = client.request("GET", "/context/memory")["revision"]
        client.post("/context/memory", dict(revision=revision, change=dict(automatic={"_0": target, "_1": enabled})))

    automatic(b, scope, False)
    automatic(a, {"global": {}}, False)
    automatic(a, {"global": {}}, True)
    server.stop()
    server.start()
    require(not a.request("GET", "/home")["conversations"], "A parent setting overrode the paused chat")
    a.post("/home/action", check, status=409)
    a.post("/home/action", dict(workspaceID=workspace, action="ask", conversationID=status_id,
                                question="What about the first one?"), status=409)
    require(len(a.state()["threads"][0]["messages"]) == 2, "Pausing a Home source erased its original")
    automatic(b, scope, True)
    require(a.request("GET", "/home")["conversations"] == expected_history, "Pausing erased private Home history")
    require(not b.request("GET", "/home")["conversations"], "Resuming transferred private Home history")
    action(a, "openTask", conversationID=status_id, task=ref)
    print("PASS paired source pause, nested settings, restart, blocked follow-up and authorized recovery")

    automatic(b, {"global": {}}, False)
    a.post(f'/chats/{chat["id"]}/archive', {})
    automatic(b, {"global": {}}, True)
    a.post("/home/action", check, status=409)
    require(not a.request("GET", "/home")["conversations"], "Archived chat leaked through Home")
    print("PASS live task status, authorized jump, bilingual follow-up and immediate source withdrawal")
    if installed:
        profile = fixtures["find"](a.state()["models"], kind="mlx", model=installed, downloadAvailable=True)
        current = a.request("GET", "/home")["settings"]
        active = action(a, "settings", settings=dict(current, modelID=profile["id"]))
        require(active["modelAvailable"], "Installed model is not selectable")
        before = a.state()
        ask_id = str(uuid.uuid4())
        for index, (prompt, expected) in enumerate([
            ("How many minutes are in two hours? Reply with just the number.", "120"),
            ("Add ten to your previous answer. Reply with just the number.", "130")
        ], start=1):
            query = dict(workspaceID=workspace, action="ask", question=prompt, language="en", conversationID=ask_id)
            answer = a.request("POST", "/home/action", query, timeout=105)
            turns = answer["conversations"][0]["turns"]
            require(len(turns) == index and expected in turns[-1]["answer"], "Local multi-turn reply did not match")
            require(not b.request("GET", "/home")["conversations"], "Local response escaped its private thread")
        draft_id = str(uuid.uuid4())
        drafts = []
        for prompt in ["Draft a two-sentence invitation to the Marigold museum open day. Include the venue name.",
                       "Make it shorter. Keep the venue name."]:
            query = dict(workspaceID=workspace, action="ask", question=prompt, language="en", conversationID=draft_id)
            reply = a.request("POST", "/home/action", query, timeout=105)
            text = reply["conversations"][0]["turns"][-1]["answer"]
            require(text.startswith("Draft (not sent)") and "marigold" in text.lower(), "Draft lost its content")
            drafts.append(text)
        require(len(drafts[1]) < len(drafts[0]), "The edited draft did not get shorter")
        after = a.state()
        require(after["threads"] == before["threads"] and after["tasks"] == before["tasks"],
                "Local Home created or changed ordinary work")
        print("PASS unsent draft revision preserves a detail from the preceding turn")
        print("PASS installed local Home model, private multi-turn context and no extra ordinary task")
        if history:
            check_history(server, a, b, workspace, history)
        if answers:
            check_answers(a, b, workspace, model)
    b.request("DELETE", "/devices/" + owner["deviceID"])
    a.request("GET", "/home", status=401)
    print("PASS independent ordinary chat, deletion boundary and membership revocation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--models", type=Path)
    parser.add_argument("--model")
    parser.add_argument("--lock", type=Path)
    parser.add_argument("--check-answers", action="store_true", help="Print synthetic answers and end-to-end latency")
    parser.add_argument("--check-history", type=Path, help="JSON array of six long synthetic questions for a live fit test")
    args = parser.parse_args()
    if args.check_history and (not args.check_history.is_file() or args.check_history.stat().st_size > 200000):
        parser.error("Use a small JSON file of synthetic questions.")
    if (args.check_answers or args.check_history) and not args.model:
        parser.error("Answer evaluation requires an installed local model.")
    if any([args.models, args.model, args.lock]) and not all([args.models, args.model, args.lock]):
        parser.error("Supply --models, --model and --lock together.")
    if args.model and (not args.model.isascii() or not args.model.replace("-", "").replace(".", "").isalnum()):
        parser.error("Use a single model's catalog variant ID.")
    with tempfile.TemporaryDirectory(prefix="aides-home-pair-", dir="/private/tmp") as root:
        server = Server(args.binary.resolve(), Path(root))
        server.command_prefix = [
            "/usr/bin/sandbox-exec", "-p",
            '(version 1) (allow default) (deny network-outbound) (allow network-outbound (remote ip "localhost:*"))',
        ]
        if args.model:
            weights = Path(root) / "weights"
            weights.mkdir()
            clone = runpy.run_path(str(Path(__file__).with_name("home-inference.py")))["clone"]
            clone(args.models / args.model, weights / args.model)
            with args.lock.open("a") as lock:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
                print("MLX acquired", datetime.datetime.now().astimezone().isoformat(), flush=True)
                try:
                    exercise(server, args.model, args.check_answers, args.check_history)
                finally:
                    server.stop()
            print("MLX released", datetime.datetime.now().astimezone().isoformat(), flush=True)
        else:
            try:
                exercise(server)
            finally:
                server.stop()
