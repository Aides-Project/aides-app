"""Opt-in paired memory lifecycle against a debug server in an empty temporary home."""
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


def run(server):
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
        key = client.post("/chats/"+chat+"/messages", {"text":text, "modelID":model})["tasks"][-1]["id"]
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

    text = "请记住，" + "装订材料。"*88 + "例外 K45"
    origin, key, _ = ask(a, text)
    proposed = fixtures["find"](snapshot(b)["notes"],id=key)
    require(proposed["status"]=="candidate" and proposed["value"]==text, "Truncated suggestion")
    confirmed = dict(proposed,status="confirmed",value="书脊例外 K45")
    edit(b,"save",confirmed)
    edit(a,"forget",key)
    plain, _, _ = ask(b, "Blue token Q73.")
    edit(b,"exclude",plain,True)
    server.stop()
    server.start()
    current = snapshot(a)
    require(plain in current["excluded"] and not current["notes"], "Lost exclusion or restored a memory")
    require(ask(a, "继续。")[2]["omissions"], "Missing context gap")
    messages = fixtures["find"](b.state()["threads"],id=chat)["messages"]
    require(fixtures["find"](messages,id=origin)["text"] == text, "Original was changed")
    require(fixtures["find"](messages,id=plain)["text"] == "Blue token Q73.", "Original was removed")
    edit(a,"exclude",plain,False)
    require(plain not in snapshot(b).get("excluded",[]), "Exclusion did not clear")
    print("PASS full suggestion, confirmation, forget, exclusion, restart, retained chat and explicit restoration")


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-memory-") as root:
        server = Server(Path(sys.argv[1]).resolve(), Path(root))
        try:
            run(server)
        finally:
            server.stop()
