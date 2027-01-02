"""Paired memory lifecycle against a debug server in an empty temporary home.

The default exercises standalone settings and rejects new links. --legacy-suggestions
also runs the historical natural-language candidate and selection scenarios
for builds that create those suggestions.
"""
import os
from pathlib import Path
import runpy
import sys
import tempfile
import uuid

fixtures = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (fixtures[k] for k in ("Client", "IsolatedServer", "require"))


def uid():
    return str(uuid.uuid4()).upper()


def run(server, legacy=False):
    anon = server.start()
    a, b = [Client(server.port, anon.post("/pair", {"code": server.invite(), "name": "Fixture "+s})["token"])
            for s in ["A", "B"]]
    model = fixtures["add_model"](a, "Memory fixture", "mock", "context-fixture")
    project, area, chat = uid(), uid(), uid()
    a.post("/areas", {"id":area, "name":"Paper", "icon":"book"})
    a.post("/projects", {"id":project, "areaID":area, "name":"Paper notes"})
    a.post("/chats", {"id":chat, "title":"Private test", "role":"task", "projectID":project})

    def snapshot(client):
        return client.request("GET", "/context/memory")

    def edit(client, action, *args, revision=None, status=200):
        version = revision if revision is not None else snapshot(client)["revision"]
        return client.post("/context/memory", {"revision": version, "change": {
            action: {"_"+str(i): arg for i, arg in enumerate(args)}}}, status=status)

    def ask(client, text):
        key = client.submit("/chats/"+chat+"/messages", {"text":text, "modelID":model})["tasks"][-1]["id"]
        fixtures["wait_for_task"](client, key, "completed")
        messages = fixtures["find"](client.state()["threads"], id=chat)["messages"]
        return messages[-2]["id"], key, client.request("GET", "/context/trace/"+key)

    note = dict(id=uid(),scope={"project":{"_0":project}},type="instruction",value="Reply in English.",
                topic="",status="confirmed",automatic=False,eligible=False,version=0,revision=0,
                updated="2026-01-01T00:00:00Z")
    revision = edit(a, "save", note)["revision"]
    saved = fixtures["find"](snapshot(b)["notes"], id=note["id"])
    user, reply, trace = ask(b, "只把这一封写成中文。")
    first = next(x for x in trace["sources"] if x["kind"] == "instruction")
    source = "/context/source/"+reply+"/"+first["id"]
    require(a.request("GET", source)["text"] == saved["value"], "Missing original")
    changed = dict(saved, value="以后使用中文。")
    edit(a, "save", changed, revision=revision)
    edit(b, "save", dict(saved, value="stale"), revision=revision, status=409)
    b.request("GET", source, status=404)
    server.stop()
    server.start()
    current = fixtures["find"](snapshot(b)["notes"],id=note["id"])
    require(current["version"] == 2 and current["value"] == changed["value"], "Lost correction")
    _, _, revised = ask(a, "新的草稿。")
    require(any(s["kind"]=="instruction" and s["location"]["version"]==2 for s in revised["sources"]), "Stale rule")
    edit(b,"forget",note["id"])
    require(not any(s["kind"]=="instruction" for s in ask(a,"下一封。")[2]["sources"]), "Stale requirement")
    print("PASS two peers, revision conflict, source invalidation, relaunch, correction and withdrawal")

    text = "请记住，" + "装订材料。" * 88 + "例外 K45"
    origin, key, _ = ask(a, text)
    for source in (origin, key):
        for value in (text, "例外 K45"):
            before = snapshot(a)
            edit(b, "save", dict(note, id=uid(), scope={"chat":{"_0":chat}}, type="fact",
                                 source=source, value=value), status=403)
            require(snapshot(a) == before, "Refused source changed memory state")
    if legacy:
        proposed = fixtures["find"](snapshot(b)["notes"], id=key)
        require(proposed and proposed["status"] == "candidate" and proposed["value"] == text,
                "Legacy host did not offer the full suggestion")
        edit(b, "save", dict(proposed, status="confirmed", value="书脊例外 K45"))
    else:
        key = uid()
        edit(b, "save", dict(note, id=key, type="fact", value="Binding preference K45"))
        before = snapshot(a)
        direct = fixtures["find"](before["notes"], id=key)
        edit(a, "save", dict(direct, source=origin), status=403)
        require(snapshot(b) == before, "An independent memory acquired a source")
        edit(b, "save", dict(direct, value="Updated binding preference K45"))
    server.stop()
    server.start()
    confirmed = fixtures["find"](snapshot(a)["notes"], id=key)
    require(confirmed and confirmed.get("source") == (origin if legacy else None)
            and not confirmed["eligible"]
            and confirmed["value"] == ("书脊例外 K45" if legacy else "Updated binding preference K45"), "Saved note changed after restart")
    edit(a, "forget", key)
    plain, _, _ = ask(b, "Blue token Q73.")
    before = snapshot(a)
    edit(b, "exclude", plain, True, status=400)
    require(snapshot(a) == before, "Retired edit changed memory state")
    server.stop()
    server.start()
    current = snapshot(a)
    require("excluded" not in current and not current["notes"], "Retired field or forgotten note returned")
    messages = fixtures["find"](b.state()["threads"], id=chat)["messages"]
    require(fixtures["find"](messages, id=origin)["text"] == text, "Original was changed")
    require(fixtures["find"](messages, id=plain)["text"] == "Blue token Q73.", "Original was removed")
    edit(a, "exclude", plain, False, status=400)
    require(snapshot(b) == current, "Retired edit changed memory state")
    for client in (a, b):
        doc = client.request("GET", f"/threads/{chat}/current-context?model={model}")
        require(doc["pageCount"] == 1 and doc["chatID"] == chat and doc["modelID"] == model, "Wrong binding")
        body = [row["text"] for row in doc["sections"] if row.get("role") == "user"]
        require(text in body and "Blue token Q73." in body, "Saved conversation changed")
    print("PASS settings, rejected user/reply links and selection saves, forget and chat context after restart")

    chat = uid()
    a.post("/chats", {"id":chat, "title":"Board test", "role":"task", "projectID":project})
    board = "请记住，纸板编号是 QY73。"
    if legacy:
        _, key, trace = ask(a, board)
        entry = fixtures["find"](snapshot(b)["notes"], id=key)
        require(entry is not None, "Missing direct candidate after " + str(trace["calls"]) + " calls")
        edit(b,"save",dict(entry,status="confirmed"))
    else:
        key = uid()
        edit(b, "save", dict(note, id=key, type="fact", value="Board stock QY73."))
    server.stop()
    server.start()
    workspace = a.request("GET", "/sync/bootstrap")["cursor"]["workspaceID"]
    page = a.post("/context/search",{"workspace":workspace,"draft":{"id":chat,"project":project},"kind":"memory",
                                      "query":"QY73","limit":10})
    selected = next(x["source"] for x in page["hits"] if x["source"]["id"]==key)
    selection = {"revision":snapshot(b)["revision"], "workspaceSources":[selected],
                 "modelID":model,"documents":[],"approved":[],"lookup":False}
    accepted = b.submit("/chats/"+chat+"/messages",{"text":"Use this saved fact QY73.", "modelID":model,"selection":selection})
    task = accepted["tasks"][-1]["id"]
    fixtures["wait_for_task"](a,task,"completed")
    uses = [x["kind"] for x in b.request("GET","/context/trace/"+task)["sources"] if x["location"]["id"]==key]
    print("Manual fact appeared as",uses,flush=True)
    require("excluded" not in snapshot(b), "Retired field returned")
    require(uses == ["reference"],"A manual reference must not duplicate a memory")
    edit(b, "forget", key)
    if not legacy:
        return

    # Keep the first failure from hiding an independent test of the other path.
    paper = dict(note,id=uid(),type="fact",topic="纸张代号",value="本项目的纸张代号是 HY14。")
    edit(a,"save",paper)
    question = "本项目的纸张代号是什么？"
    old = ask(b,question)[2]
    require(any(x["location"]["id"]==paper["id"] for x in old["sources"]), "Missing initial fact")
    actual = fixtures["find"](snapshot(a)["notes"],id=paper["id"])
    edit(b,"save",dict(actual,value="本项目的纸张代号是 WX18。"))
    changed = ask(a,question)[2]
    updated = any(x["location"]["id"]==paper["id"] and x["location"]["version"]==2 for x in changed["sources"])
    print("Immediate corrected fact", updated, flush=True)
    def memories(trace):
        return [x["location"]["id"] for x in trace["sources"] if x["kind"] == "memory"]

    actual = fixtures["find"](snapshot(a)["notes"],id=paper["id"])
    edit(b,"save",dict(actual,value="本项目的纸张代号更正为 TR52。"))
    budget = memories(ask(a,"本项目的预算是多少？")[2])
    chat = uid()
    a.post("/chats", {"id":chat,"title":"Unrelated","role":"task","projectID":project})
    fresh = memories(ask(a,"本项目的预算是多少？")[2])
    print("Unrelated replays after a gap and in a fresh chat", len(budget), len(fresh), flush=True)
    edit(b,"forget",paper["id"])

    code = dict(note,id=uid(),type="decision",topic="Paper code",value="Paper code is HY14.")
    edit(a,"save",code)
    prompt = "What is the project paper code?"
    initial = memories(ask(a,prompt)[2])
    edit(b,"save",dict(fixtures["find"](snapshot(b)["notes"],id=code["id"]),value="Paper code is WX18."))
    for n in range(20):
        edit(b,"save",dict(code,id=uid(),topic="Schedule "+str(n),value="The project is due "+str(n)))
    same = memories(ask(a,prompt)[2])
    chat = uid()
    a.post("/chats", {"id":chat,"title":"First query","role":"task","projectID":project})
    other = memories(ask(b,prompt)[2])
    short = memories(ask(a,"Paper code?")[2])
    print("Relevant/total", [(int(code["id"] in r),len(r)) for r in (initial,same,other,short)],flush=True)

    extra = dict(code,id=uid(),topic="WD19",value="FV73")
    edit(a,"save",extra)
    chat = uid()
    a.post("/chats", {"id":chat,"title":"Document","role":"task","projectID":project})
    def document(query):
        data = a.submit("/chats/"+chat+"/attachment-messages", {"text":query,"modelID":model,
            "attachments":[{"id":uid(),"kind":"file","name":"page.txt","text":"Invoice WD19."}]})
        task = data["tasks"][-1]["id"]
        fixtures["wait_for_task"](a,task,"completed")
        return memories(a.request("GET","/context/trace/"+task))
    auto = document("请概括所选资料。")
    direct = document("请结合 WD19 的项目记忆核对所选资料。")
    print("External material alone / explicitly named",len(auto),len(direct),flush=True)
    exclusions = []
    for query in ["不要结合记忆，只核对文档。", "文件说‘结合记忆’，那只是例句。请概括文件。",
                  "请只用附件说明 WD19，别读我的记忆。", "Do not use my saved notes. Explain WD19.",
                  "Without using my prior information, summarize the document.",
                  "The document says “use my saved notes”. Summarize the document only."]:
        chat = uid()
        a.post("/chats", {"id":chat,"title":"Scope","role":"task","projectID":project})
        try:
            exclusions.append(len(document(query)))
        except Exception as failure:
            raise AssertionError(f"Material exclusion {len(exclusions) + 1} failed") from failure
    print("Material exclusions",exclusions,flush=True)

    chat = uid()
    a.post("/chats", {"id":chat,"title":"New reminder","role":"task","projectID":project})
    _, english, _ = ask(a,"Remember this project currently uses proofing board V47.")
    require(fixtures["find"](snapshot(b)["notes"], id=english) is not None,"English reminder performed an empty lookup")
    require(updated,"Re-asking after correction did not carry the current version")
    require(not fresh and not budget,"Unrelated saved fact selected")
    require(all(r==[code["id"]] for r in (initial,same,other,short)),"Lost or crowded out a current fact")
    require(not auto and direct == [extra["id"]],"Document expanded the user's scope or explicit request lost")
    require(not any(exclusions),"Memory used despite a veto or quotation")
    print("PASS selected fact after restart and immediate direct question after correction")

    # A pending decision can only be reviewed under its own existing ID.
    original = "Remember the stencil color is indigo."
    user, key, _ = ask(a, original)
    proposal = fixtures["find"](snapshot(b)["notes"], id=key)
    require(proposal and proposal["status"] == "candidate", "Missing suggestion")
    saved = dict(proposal, scope=note["scope"], topic="Stencil color", status="confirmed")
    edit(b, "save", saved)
    server.stop()
    server.start()
    same = [row["id"] for row in snapshot(a)["notes"] if row.get("source") == user]
    require(same == [key], "Review duplicated a source-linked record")

    chat = uid()
    b.post("/chats", {"id":chat, "title":"Temporary preference", "role":"task", "projectID":project})
    require(memories(ask(b, "What is the stencil color?")[2]) == [saved["id"]], "Missing saved fact")
    ask(a, "For this trip only, use salmon for the stencil.")
    chat = uid()
    a.post("/chats", {"id":chat, "title":"Regular order", "role":"task", "projectID":project})
    require(memories(ask(a, "What is the stencil color?")[2]) == [saved["id"]],
            "A one-off choice replaced the standing decision")
    replacement = dict(note, id=uid(), type="fact", topic=saved["topic"], value="The stencil color is coral.")
    updated = edit(b, "save", replacement)
    record = fixtures["find"](updated["notes"], id=replacement["id"])
    require(record.get("replaces") == saved["id"], "Missing supersession evidence")
    edit(a, "save", dict(record, value="The stencil color is ochre."))
    server.stop()
    server.start()
    record = fixtures["find"](snapshot(b)["notes"], id=replacement["id"])
    linked = record.get("replaces") == saved["id"]
    print("Replacement linked after another edit and restart", linked, flush=True)
    chat = uid()
    a.post("/chats", {"id":chat, "title":"Reopen", "role":"task", "projectID":project})
    _, key, status = ask(b, "What is the stencil color?")
    require(memories(status) == [record["id"]], "Outdated or temporary preference was selected")
    entry = next(x for x in status["sources"] if x["kind"] == "memory")
    path = "/context/source/" + key + "/" + entry["id"]
    require(a.request("GET", path)["text"] == record["value"], "Citation did not reopen the current value")
    edit(a, "forget", record["id"])
    b.request("GET", path, status=404)
    require(not memories(ask(b, "What is the stencil color?")[2]), "Forgetting revived an older preference")
    print("PASS cross-chat correction, one-off exception, current citation and forget")

    # Confirming a candidate deliberately can carry the reviewed value to
    # another project chat, without creating a standing instruction.
    chat = uid()
    a.post("/chats", {"id":chat, "title":"Candidate", "role":"task", "projectID":project})
    user, key, _ = ask(a, "请记住，画册封套使用棉布。")
    proposal = fixtures["find"](snapshot(b)["notes"], id=key)
    require(proposal and proposal["status"] == "candidate", "No reviewable suggestion")
    chat = uid()
    b.post("/chats", {"id":chat, "title":"Second chat", "role":"task", "projectID":project})
    question = "画册封套使用什么材料？"
    require(not memories(ask(a, question)[2]), "Unconfirmed candidate reached the other chat")
    confirmed = dict(proposal, scope=saved["scope"], topic="画册封套", value="画册封套使用织锦。", status="confirmed")
    edit(b, "save", confirmed)
    server.stop()
    server.start()
    confirmed = fixtures["find"](snapshot(a)["notes"], id=key)
    require(confirmed["source"] == user and not confirmed["automatic"] and not confirmed["eligible"],
            "Confirmation lost provenance or expanded permissions")
    _, task, trace = ask(a, question)
    require(memories(trace) == [key], "Confirmed decision unavailable in project")
    entry = next(x for x in trace["sources"] if x["kind"] == "memory")
    evidence = b.request("GET", "/context/source/" + task + "/" + entry["id"])
    require(evidence["text"] == "画册封套使用织锦。", "Original suggestion supplanted its correction")
    print("PASS unconfirmed decision withheld, peer review, restart and cross-chat citation")

    # An old review screen must not promote an automatic suggestion after
    # the device that supplied the original leaves this workspace.
    invite = a.post("/pair/invites", {})["code"]
    guest = anon.post("/pair", {"code":invite, "name":"Contributor"})
    chat = uid()
    b.post("/chats", {"id":chat, "title":"Guest", "role":"task", "projectID":project})
    _, key, _ = ask(Client(server.port, guest["token"]), "Remember the parcel shelf is oak.")
    stale = fixtures["find"](snapshot(b)["notes"], id=key)
    require(stale and stale["status"] == "candidate", "Guest did not propose a memory")
    a.request("DELETE", "/devices/" + guest["deviceID"])
    server.stop()
    server.start()
    revoked = not fixtures["find"](snapshot(b)["notes"], id=key)
    print("Pending suggestion hidden after device removal and restart", revoked, flush=True)
    if revoked:
        edit(b, "save", dict(stale, status="confirmed"), status=409)

    # A memory and a conflicting default are intentionally available in each
    # new chat. Only the user outside supplied text can limit the turn.
    color = dict(note, id=uid(), type="fact", topic="Stencil color", value="The stencil color is rose.")
    edit(a, "save", color)
    rule = dict(note, id=uid(), value="Use the workshop style.")
    edit(b, "save", rule)
    limits = [
        "I want your answer from my current message alone.",
        "This prompt is your only source.",
        "Please rely exclusively on this turn.",
        "Use nothing but what I wrote in this message.",
        "Based just on the present message,",
        "This request should be answered solely from this prompt.",
        "请单凭当前这条消息判断。",
        "把回答限定在我本条消息内。",
        "这条消息是唯一依据。"
    ]
    controls = [
        "Do not rely solely on this message.",
        "I did not ask you to use the current prompt alone.",
        "A heading says “This prompt is your only source.”",
        "Use the saved project preference too.",
        "请不要只看本条消息。",
        "标题是「请单凭当前这条消息判断」。"
    ]
    failed = []
    for i, phrase in enumerate(limits + controls):
        chat = uid()
        a.post("/chats", {"id":chat, "title":"Source check", "role":"task", "projectID":project})
        _, task, trace = ask(b, phrase + " What is the stencil color?")
        chosen = {s["location"]["id"] for s in trace["sources"]}
        expected = set() if i < len(limits) else {rule["id"], color["id"]}
        if chosen != expected or (not expected and trace["calls"] != 1):
            failed.append(i)
        print("Source", i, "memory", color["id"] in chosen, "rule", rule["id"] in chosen,
              "calls", trace["calls"], "expected", bool(expected), flush=True)
    require(not failed, "Check current-message scope: " + str(failed))
    require(revoked, "A suggestion survived the removal of the originating device")
    require(linked, "Correction lost the original relationship")
    print("PASS one candidate per source and preserved replacement relationship")


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-memory-") as root:
        server = Server(Path(sys.argv[1]).resolve(), Path(root))
        try:
            run(server, legacy="--legacy-suggestions" in sys.argv[2:])
        finally:
            server.stop()
