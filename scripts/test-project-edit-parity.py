#!/usr/bin/env python3
"""Check project preview, decisions, writes and undo from three isolated TLS clients.

Uses synthetic files only. The native selection handoff is staged as if selected
by the resource Mac. Pass a debug AidesServer binary with the mock model.
"""
from contextlib import contextmanager, ExitStack
import http.client
import http.server
import json
import multiprocessing
from pathlib import Path
import runpy
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid

tls = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))
devices = runpy.run_path(str(Path(__file__).with_name("test-device-access.py")))


def uid():
    return str(uuid.uuid4()).upper()


PRESENTATION = "X-Aides-Message-Presentation"
EDIT = "X-Aides-Project-Edit"
TURN = "X-Aides-Chat-Turn"


class Proxy(http.server.BaseHTTPRequestHandler):
    """Loopback TLS bridge. Drop a specified committed reply, never the request."""
    def log_message(self, *args):
        pass

    def forward(self):
        assert self.path.startswith("/api/v1/")
        headers = {k: self.headers[k] for k in ["Content-Type", "Authorization", "Accept",
                   PRESENTATION, EDIT, TURN] if k in self.headers}
        conn = http.client.HTTPConnection("127.0.0.1", self.server.upstream, timeout=25)
        try:
            conn.request(self.command, self.path, self.rfile.read(int(self.headers.get("Content-Length", 0))), headers)
            response = conn.getresponse()
            data = response.read()
            if self.server.drop == self.path and response.status == 200:
                self.server.drop = None
                self.close_connection = True
                return
            self.send_response(response.status)
            for key in ("Content-Type", EDIT, TURN):
                if response.getheader(key):
                    self.send_header(key, response.getheader(key))
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        finally:
            conn.close()

    do_GET = do_POST = do_DELETE = forward


@contextmanager
def https_proxy(root, upstream):
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as proxy:
        proxy.upstream = upstream
        proxy.drop = None
        proxy.socket = tls["make_tls"](root).wrap_socket(proxy.socket, server_side=True)
        thread = threading.Thread(target=proxy.serve_forever, daemon=True)
        thread.start()
        try:
            yield proxy
        finally:
            proxy.shutdown()
            thread.join()


def process(channel, port, certificate):
    context = ssl.create_default_context(cafile=certificate)
    headers = {"Content-Type": "application/json", "Accept": "application/json",
               PRESENTATION: "1"}
    while True:
        message = channel.recv()
        if message is None:
            break
        path, body, method, legacy, omit = message
        negotiated = headers.copy()
        if not legacy:
            negotiated.update({EDIT: "1", TURN: "1"})
        for field in omit:
            del negotiated[field]
        connection = http.client.HTTPSConnection("127.0.0.1", port, context=context, timeout=30)
        try:
            connection.request(method or ("GET" if body is None else "POST"), "/api/v1" + path,
                               None if body is None else json.dumps(body), negotiated)
            response = connection.getresponse()
            raw = response.read()
            value = json.loads(raw) if response.status == 200 else None
            if path == "/pair" and value:
                headers["Authorization"] = "Bearer " + value.pop("token")
            channel.send((response.status, value, response.getheader(EDIT)))
        except http.client.RemoteDisconnected:
            channel.send((0, None, None))
        finally:
            connection.close()


@contextmanager
def peer(root, proxy, server, *, legacy=True):
    context = multiprocessing.get_context("spawn")
    parent, child = context.Pipe()
    # run_path keeps this spawn target importable from sibling script fixtures.
    actor = context.Process(target=runpy.run_path, args=(__file__,), kwargs=dict(
        run_name="__tls_peer__", init_globals=dict(peer_args=(child, proxy.server_port, str(root / "ca.pem")))))
    actor.start()
    child.close()

    def call(path, body=None, status=200, *, legacy=legacy, method=None, omit=()):
        parent.send((path, body, method, legacy, omit))
        if not parent.poll(35):
            raise RuntimeError("TLS client timed out")
        code, result, call.version = parent.recv()
        call.status = code
        if code not in (status if isinstance(status, tuple) else (status,)):
            raise RuntimeError(f"Unexpected HTTP status {code}, expected {status}")
        if not legacy and code == 200 and ("/edit-results" in path or path.endswith("/edit-folder")):
            assert call.version == "1"
        return result

    call.pid = actor.pid
    try:
        call.device = call("/pair", {"name": "Same Mac", "code": server.invite()})["deviceID"]
        call.workspace = call("/sync/bootstrap")["cursor"]["workspaceID"]
        yield call
    finally:
        if actor.is_alive():
            parent.send(None)
        parent.close()
        actor.join(4)
        if actor.is_alive():
            actor.terminate()
            actor.join()


def host(a, helper, server, *, legacy_device=False):
    proof = subprocess.check_output([str(helper), "desktop-proof", a.workspace, a.device],
                                    env=server.environment, text=True, timeout=10).strip()
    profile = dict(id=a.device, alias="Same Mac", version=1, lastSeen="2025-01-01T00:00:00Z")
    if legacy_device:  # Only the pre-edit compatibility fixture decodes a required legacy field.
        profile["enabled"] = False
    reply = a("/device-files", dict(action="register", workspace=a.workspace, profile=profile, localProof=proof))
    assert legacy_device or reply["folderProtocol"] == 1
    assert reply["board"]["host"] == a.device


def exercise(root, proxy, server, helper, *, actors=None, legacy_device=False):
    with ExitStack() as stack:
        if actors is None:
            actors = [stack.enter_context(peer(root, proxy, server)) for _ in range(3)]
            host(actors[0], helper, server)
        assert len({p.device for p in actors}) == 3 and len({p.workspace for p in actors}) == 1
        a, b, c = actors
        model = a("/models", dict(name="Local", kind="mock", model="fixture", endpoint=""))["models"][-1]["id"]
        area, project, chat = uid(), uid(), uid()
        a("/areas", dict(id=area, name="Coding", icon="hammer"))
        b("/projects", dict(id=project, areaID=area, name="Synthetic"))
        folder = root / "Project"
        folder.mkdir()
        (folder / "check.sh").write_text("exit 0\n")
        (server.data / "Context").mkdir(exist_ok=True)

        def choose(caller, fields, path):
            pending = caller("/resource-choices", dict(op="start", target=a.device, area=area,
                                                       project=project, **fields))
            selection = pending["id"]
            assert pending["requester"] == caller.device and pending["status"] == "pending"
            assert pending in a("/resource-choices", dict(op="list"))["items"]
            ticket = uid()
            staged = server.data / "Context" / (ticket + ".directory")
            handoff = dict(request=selection, path=str(path))
            if fields["purpose"] == "projectEdit":
                parent = folder.stat()
                handoff.update(parent=f"{parent.st_dev}:{parent.st_ino}:{parent.st_gen}", issued=str(time.time()))
                if not fields["folder"]:
                    pin = path.stat()
                    modified = divmod(pin.st_mtime_ns, 10**9)
                    changed = divmod(pin.st_ctime_ns, 10**9)
                    values = (pin.st_dev, pin.st_ino, pin.st_gen, pin.st_size, *modified, *changed)
                    handoff["version"] = ":".join(map(str, values))
            staged.write_text(json.dumps(handoff))
            staged.chmod(0o600)
            a("/resource-choices", dict(op="select", id=selection, ticket=ticket))
            ready = caller("/resource-choices", dict(op="status", id=selection))
            assert ready["status"] == "ready" and str(folder) not in str(ready)
            return selection

        initial = choose(b, dict(purpose="project", platform="trustedMac", canReport=False), folder)
        registered = b(f"/projects/{project}/check-folder", dict(ticket=initial))
        binding = next(row for row in registered["projects"] if row["id"] == project)["checkBinding"]["id"]
        c("/chats", dict(id=chat, projectID=project, title="Synthetic", role="task"))
        for turn, caller in enumerate(actors):
            approver, reviewer = actors[(turn + 1) % 3], actors[(turn + 2) % 3]
            message = (dict(text="Check the proposed files", modelID=model) if legacy_device else
                       tls["mock_turn"](model, "fixture", "Check the proposed files"))
            response = caller(f"/chats/{chat}/messages", message)
            run = response["tasks"][-1]["id"]
            for _ in range(180):
                task = next(row for row in reviewer("/state")["tasks"] if row["id"] == run)
                if task["status"] == "completed":
                    break
                time.sleep(0.08)
            assert task["status"] == "completed"
            base = "/tasks/" + run + "/edits"
            fields = dict(purpose="projectEdit", binding=binding, run=run)
            items, tickets = [], []
            for kind in ("create", "modify", "move", "delete"):
                name = kind + ".txt"
                path = folder / name
                if kind != "create":
                    path.write_text("before")
                tickets.append(choose(caller, dict(fields, folder=kind == "create"),
                                      folder if kind == "create" else path))
                item = dict(id=uid(), kind=kind, name=name, model=False)
                if kind == "move":
                    item["destination"] = "renamed.txt"
                if kind in ("create", "modify"):
                    item["text"] = "after"
                items.append(item)
            submission = dict(binding=binding, target=a.device, items=items, tickets=tickets)
            reviewer(base + "/proposal", submission, 403)
            caller(base + "/proposal", dict(submission, path="/bad"), 400)
            plan = caller(base + "/proposal", submission)
            assert plan["device"] == a.device and all(row["status"] == "pending" for row in plan["items"])
            assert not any(x in str(plan) for x in [str(folder), *tickets])
            caller(base + "/proposal", submission, 409)
            assert reviewer(base)["plans"] == [plan]
            assert not (folder / "create.txt").exists() and (folder / "modify.txt").read_text() == "before"

            def decide(client, value):
                decision = dict(id=value["id"], fingerprint=value["fingerprint"], sequence=value["sequence"],
                                selected=[row["id"] for row in value["items"]])
                receipt = client(base + "/decision", decision)
                assert all(row["status"] == "verified" for row in receipt["items"])
                reviewer(base + "/decision", decision, 409)
                assert all(receipt in p(base)["plans"] for p in actors)

            decide(approver, plan)
            assert all((folder / name).read_text() == "after" for name in ("create.txt", "modify.txt"))
            assert not (folder / "delete.txt").exists() and (folder / "renamed.txt").read_text() == "before"
            inverse = reviewer(base + "/" + plan["id"] + "/undo", {})
            assert inverse["device"] == a.device and inverse["undoOf"] == plan["id"]
            decide(caller, inverse)
            assert not (folder / "create.txt").exists() and not (folder / "renamed.txt").exists()
            assert all((folder / name).read_text() == "before" for name in ("modify.txt", "move.txt", "delete.txt"))
            print(f"PASS {'ABC'[turn]} proposal, {'BCA'[turn]} decision, {'CAB'[turn]} undo preview, "
                  "four verified writes and four verified inverses on A. Replay and ticket theft denied.")


if __name__ == "__tls_peer__":
    process(*peer_args)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    with tempfile.TemporaryDirectory(prefix="aides-project-parity-", dir="/private/tmp") as fixture:
        root = Path(fixture)
        server = tls["Server"](Path(sys.argv[1]).resolve(), root)
        helper = devices["stage_helper"](server, root)
        try:
            server.start()
            with https_proxy(root, server.port) as proxy:
                exercise(root, proxy, server, helper)
        finally:
            server.stop()
