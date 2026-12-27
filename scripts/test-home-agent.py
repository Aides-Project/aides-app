#!/usr/bin/env python3
"""Exercise paired Home API boundaries on a new, loopback-only server."""
import argparse
import runpy
import tempfile
import uuid
from pathlib import Path

fixtures = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (fixtures[key] for key in ("Client", "IsolatedServer", "require"))


def exercise(server):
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
    result = action(a, "ask", question="现在有什么需要处理？", language="zh", conversationID=conversation)
    require("0" in result["conversations"][0]["turns"][0]["answer"], "Unexpected deterministic answer")
    require(not b.request("GET", "/home")["conversations"], "Private question was exposed to a peer")
    b.post("/home/action", dict(workspaceID=workspace, action="ask", conversationID=conversation,
                               question="Continue"), status=409)
    server.stop()
    server.start()
    require(a.request("GET", "/home")["conversations"] == result["conversations"], "Lost a conversation on recovery")
    require(not a.state()["threads"] and not a.state()["tasks"], "Home polluted chat or task history")
    print("PASS private Home reply, peer isolation, SQLite restart and no ordinary Run")

    model = fixtures["add_model"](a, "Ordinary", "mock", "mock-a")
    chat = a.post("/chats", dict(title="Ordinary conversation", role="task"))["threads"][0]
    a.post(f'/chats/{chat["id"]}/messages', dict(text="An ordinary reply", modelID=model))
    fixtures["wait_for_reply"](a, chat["id"], "Test model received: An ordinary reply")
    require(not a.request("GET", "/home")["modelAvailable"], "Home inherited ordinary chat selection")
    action(a, "delete", conversationID=conversation)
    require(len(a.state()["threads"][0]["messages"]) == 2, "Deleting a Home reply mutated regular chat")
    b.request("DELETE", "/devices/" + owner["deviceID"])
    a.request("GET", "/home", status=401)
    print("PASS independent ordinary chat, deletion boundary and membership revocation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-home-pair-", dir="/private/tmp") as root:
        server = Server(args.binary.resolve(), Path(root))
        try:
            exercise(server)
        finally:
            server.stop()
