#!/usr/bin/env python3
"""Exercise the Home correction wire format against two isolated local hosts."""
import argparse
import runpy
import tempfile
import uuid
from pathlib import Path


fixtures = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (fixtures[key] for key in ("Client", "IsolatedServer", "require"))


def offer(snapshot, thread):
    # Codable encodes a dictionary keyed by UUID as alternating keys and values.
    values = snapshot.get("scopeCorrections") or []
    return next((v for k, v in zip(values[::2], values[1::2]) if k.lower() == thread), None)


def exercise(server, previous):
    invitation = server.invite()
    public = server.start()
    first = public.post("/pair", dict(code=invitation, name="Aspen"))
    a = Client(server.port, first["token"])
    other = public.post("/pair", dict(code=a.post("/pair/invites", {})["code"], name="Driftwood"))
    b = Client(server.port, other["token"])
    thread = str(uuid.uuid4())
    workspace = a.request("GET", "/home")["workspaceID"]
    action = dict(action="ask", workspaceID=workspace, conversationID=thread, language="en")
    if previous:
        edit = dict(turn=1, revision=1, origin={"pending": {}}, target={"unrestricted": {}})
        a.post("/home/action", dict(action, scopeEdit=edit), status=400)
        require(not a.request("GET", "/home")["conversations"], "Old host saved an unknown correction")
        print("PASS old host rejects a bodyless correction without writing")
        return

    def ask(text, destination=thread):
        return a.post("/home/action", dict(action, question=text, conversationID=destination))

    empty = ask("List failed tasks from Aspen.", str(uuid.uuid4()))
    require(not empty.get("scopeCorrections"), "Ordinary zero triggered a correction")
    first_try = ask("List queued tasks from North Pier.")
    require(offer(first_try, thread) is None, "First failure offered an editor")
    second_try = ask("West Pier")
    scope = offer(second_try, thread)
    require(scope and scope["statuses"] == ["queued"], "Lost the requested state")
    require(not b.request("GET", "/home").get("scopeCorrections"), "Cross-device projection")
    require(len(scope["devices"]) == 2, "Unexpected paired device list")
    server.stop()
    server.start()
    current = a.request("GET", "/home")
    saved = offer(current, thread)
    require(saved and saved["initial"]["turn"] == 1, "Editor not restored after restart")
    edit = dict(saved["initial"], origin={"device": {"_0": first["deviceID"]}},
                target={"device": {"_0": other["deviceID"]}})
    body = dict(action, scopeEdit=edit)
    b.post("/home/action", body, status=409)
    a.post("/home/action", dict(body, question="Do not send this"), status=400)
    result = a.post("/home/action", body)
    require(not offer(result, thread), "Resolved search should no longer offer correction")
    turns = result["conversations"][0]["turns"]
    require(len(turns) == 3 and "Aspen" in turns[-1]["question"] and "Driftwood" in turns[-1]["question"],
            "Expected exactly one new turn containing both filters")
    require(not turns[-1].get("tasks"), "Empty workspace produced a source")
    a.post("/home/action", body, status=409)
    require(a.request("GET", "/home")["conversations"][0]["turns"] == turns, "Duplicate write")
    print("PASS owner-only projection, restart, reviewed empty result and stale or mixed retry")

    next_thread = str(uuid.uuid4())
    ask("List failed tasks from North Pier.", next_thread)
    pending = offer(ask("West Pier", next_thread), next_thread)
    require(pending, "Expected another editor")
    stale = dict(pending["initial"], origin={"device": {"_0": other["deviceID"]}})
    a.request("DELETE", "/devices/" + other["deviceID"])
    a.post("/home/action", dict(action, scopeEdit=stale, conversationID=next_thread), status=409)
    latest = a.request("GET", "/home")
    menu = offer(latest, next_thread)
    require(not menu or all(d["id"] != other["deviceID"] for d in menu["devices"]), "Revoked device remained")
    require(not ask("New topic. Why is ice slippery?", next_thread).get("scopeCorrections"), "Topic switch kept an editor")
    print("PASS paired revocation and new topic withdraw old choices")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("server", type=Path)
    parser.add_argument("--previous", type=Path)
    args = parser.parse_args()
    for binary, old in [(args.previous, True), (args.server, False)]:
        if not binary:
            continue
        with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="home-correction-") as root:
            server = Server(binary.resolve(strict=True), Path(root))
            server.command_prefix = ["/usr/bin/sandbox-exec", "-p",
                                     '(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))']
            try:
                exercise(server, old)
            finally:
                server.stop()


if __name__ == "__main__":
    main()
