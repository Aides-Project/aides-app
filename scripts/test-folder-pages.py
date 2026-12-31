#!/usr/bin/env python3
"""Exercise the device-files paging protocol on an isolated TLS loopback.

Three separately paired HTTPS sessions. The resource side supplies synthetic
inventories and receipts here. FolderPageTests covers the native filesystem.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.client
import json
from pathlib import Path
import runpy
import ssl
import sys
import tempfile
import time
import uuid

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))


class Client:
    def __init__(self, proxy, host, root):
        self.port = proxy.server_port
        self.context = ssl.create_default_context(cafile=str(root / "ca.pem"))
        self.headers = {"Content-Type": "application/json", "Accept": "application/json"}
        credential = self.call("/pair", dict(name="Same Mac", code=host.invite()))
        self.headers["Authorization"] = "Bearer " + credential["token"]
        self.id = credential["deviceID"]
        self.workspace = self.call("/sync/bootstrap")["cursor"]["workspaceID"]
        self.device("register", profile=dict(
            id=self.id, alias="Same Mac", version=1,
            lastSeen="2025-01-01T00:00:00Z", folderPaging=True))

    def call(self, path, body=None, status=200):
        connection = http.client.HTTPSConnection("127.0.0.1", self.port, context=self.context, timeout=15)
        try:
            connection.request("GET" if body is None else "POST", "/api/v1" + path,
                               None if body is None else json.dumps(body), self.headers)
            response = connection.getresponse()
            raw = response.read()
            if response.status != status:
                raise RuntimeError(f"Unexpected HTTP status {response.status}, expected {status}")
            return json.loads(raw) if response.status == 200 else None
        finally:
            connection.close()

    def device(self, action, status=200, **fields):
        reply = self.call("/device-files", dict(action=action, workspace=self.workspace, **fields), status)
        if status == 200:
            assert reply["folderProtocol"] == 1
        return reply


def exercise(root, host, proxy):
    a, b, c = [Client(proxy, host, root) for _ in range(3)]
    assert len({a.id, b.id, c.id}) == 3 and a.workspace == b.workspace == c.workspace
    model = a.call("/models", dict(name="Local", kind="mock", model="fixture", endpoint=""))["models"][-1]["id"]
    chat = a.call("/chats", dict(title="Synthetic", role="task"))["threads"][-1]["id"]
    items = [dict(name=f"{i:03}.txt", directory=False, stamp=hashlib.sha256(str(i).encode()).hexdigest())
             for i in range(1, 131)]

    for target in (a, b):
        def profile(board):
            return next(p for p in board["profiles"] if p["id"] == target.id)

        current = profile(target.device("poll")["board"])
        assert current.get("folderPaging"), "Rebuild AidesServer with folder paging support"
        assert not current.get("grant") and not current.get("folderRequest")
        version = current["folderRevision"]
        resource = str(uuid.uuid4()).upper()
        grant = dict(id=resource, version=version, workspace=a.workspace, device=target.id, label="Fixture",
                     listing=items[:64], offset=0, more=True)
        original = target.device("access", edit=dict(action="publishFolder", target=target.id,
                                 revision=version, chat=chat, folder=grant))["board"]

        def exchange(client, action, **fields):
            with ThreadPoolExecutor(1) as pool:
                result = pool.submit(client.device, action, **fields)
                for _ in range(120):
                    if result.done():
                        result.result()
                        raise RuntimeError("A target read was required")
                    probes = target.device("poll").get("pageProbes")
                    if not probes:
                        time.sleep(0.02)
                        continue
                    probe, = probes
                    query = probe["query"]
                    assert probe["requester"] == client.id and query["target"] == target.id
                    assert query["resource"] == resource and query["generation"] == version
                    offset = query["offset"]
                    page = dict(probe=probe, entries=items[offset:offset + 64], more=offset + 64 < len(items))
                    c.device("deliverFolderPage", status=403, pageID=probe["id"], page=page)
                    target.device("deliverFolderPage", pageID=probe["id"], page=page)
                    return result.result()
                raise RuntimeError("No probe delivered to selected device")

        def browse(client, offset):
            query = dict(workspace=a.workspace, target=target.id, chat=chat,
                         resource=resource, generation=version, offset=offset)
            reply = exchange(client, "browseFolder", pageQuery=query)
            assert reply["page"]["entries"] == items[offset:offset + 64]
            assert profile(reply["board"])["grant"] == grant
            assert reply["board"]["accessSequence"] == original["accessSequence"]
            return reply["page"]["probe"]["id"]

        for caller, other in ((b, a), (a, b)):
            browse(other, 0)
            second = browse(caller, 64)
            browse(c, 128)
            for operation in ("read", "rename"):
                message = helpers["mock_turn"](model, "fixture", "Review synthetic files")
                state = caller.call("/chats/" + chat + "/messages", message)
                run = state["tasks"][-1]["id"]
                for _ in range(100):
                    task = next(t for t in caller.call("/state")["tasks"] if t["id"] == run)
                    if task["status"] == "completed":
                        break
                    time.sleep(0.05)
                assert task["status"] == "completed"
                plan = dict(pageID=second, operation=operation, target=target.id, grant=version,
                            source=items[64]["name"], name="Selected.txt", run=run)
                other.device("planFromPage", status=409, **plan)
                pending = exchange(caller, "planFromPage", **plan)["board"]["tickets"][-1]
                assert pending["status"] == "pending" and pending["basis"]["steps"][0]["source"] == items[64]
                assert pending["basis"]["caller"] == caller.id and pending["basis"]["target"] == target.id
                browse(c, 0)
                assert c.device("poll")["board"]["tickets"][-1] == pending

                def submit(client, action, ticket, status=200, **fields):
                    decision = dict(id=ticket["basis"]["id"], sequence=ticket["sequence"],
                                    fingerprint=ticket["fingerprint"], approve=True)
                    if "dispatch" in ticket:
                        fields["dispatch"] = ticket["dispatch"]
                    reply = client.device(action, status=status, decision=decision, **fields)
                    if reply:
                        return reply["board"]["tickets"][-1] if action != "view" else reply["data"]

                approved = submit(c, "decide", pending)
                browse(other, 128)
                submit(c, "claim", approved, status=403)
                live = submit(target, "claim", approved)
                submit(target, "check", live, index=0)
                data = b"fixture"
                fields = dict(data=base64.b64encode(data).decode(), digest=hashlib.sha256(data).hexdigest())
                done = submit(target, "receipt", live, index=0, outcome="done", **(fields if operation == "read" else {}))
                assert done["status"] == "verified"
                if operation == "read":
                    submit(other, "view", done, status=403)
                    assert submit(caller, "view", done) == fields["data"]
            print("PASS HTTPS independent browsing, item 65 read and rename plan, cross-device approval")
        cleared = c.device("access", edit=dict(action="clearFolder", target=target.id,
                                               revision=profile(original)["folderRevision"]))
        after = profile(cleared["board"])
        assert not after.get("grant") and after["samplingID"] == current["samplingID"]
        assert after["folderRevision"] != profile(original)["folderRevision"]
        caller.device("planFromPage", status=409, **plan)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="aides-folder-pages-", dir="/private/tmp") as fixture:
        directory = Path(fixture)
        server = helpers["Server"](Path(sys.argv[1]).resolve(), directory)
        try:
            server.start()
            with helpers["https_proxy"](directory, server.port) as tls:
                exercise(directory, server, tls)
        finally:
            server.stop()
