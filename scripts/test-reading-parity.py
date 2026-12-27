#!/usr/bin/env python3
"""Exercise real edit grants, recovery and version negotiation on loopback."""
from contextlib import ExitStack, contextmanager
import json
from functools import partial
from pathlib import Path
import runpy
import sys
import tempfile
import time

base = runpy.run_path(str(Path(__file__).with_name("test-project-edit-parity.py")))
tls, devices, uid = base["tls"], base["devices"], base["uid"]
https_proxy, host = base["https_proxy"], base["host"]
peer = partial(base["peer"], legacy=False)


def model_fixture(a):
    profile = dict(name="Local", kind="mock", model="reading-fixture", endpoint="")
    return a("/models", profile)["models"][-1]["id"]


@contextmanager
def fixture(binary):
    with tempfile.TemporaryDirectory(prefix="aides-reading-", dir="/private/tmp") as name:
        root = Path(name)
        server = tls["Server"](Path(binary).resolve(), root)
        helper = devices["stage_helper"](server, root)
        try:
            server.start()
            with https_proxy(root, server.port) as proxy, ExitStack() as stack:
                clients = tuple(stack.enter_context(peer(root, proxy, server)) for _ in range(3))
                assert len({p.pid for p in clients}) == len({p.device for p in clients}) == 3
                assert len({p.workspace for p in clients}) == 1
                host(clients[0], helper, server)
                yield root, server, proxy, clients
        finally:
            server.stop()


def access(mode):
    return dict(mode=mode, recursive=True, exclusions=["private"],
                operations=[] if mode == "readOnly" else ["modify", "create"])


def project(clients, label):
    a, b, c = clients
    area, project_id, chat = uid(), uid(), uid()
    a("/areas", dict(id=area, name=label, icon="hammer"))
    b("/projects", dict(id=project_id, areaID=area, name="Same Project"))
    c("/chats", dict(id=chat, projectID=project_id, title="Same Chat", role="task"))
    return area, project_id, chat


def bind(server, clients, area, project_id, folder):
    a, b, c = clients
    endpoint = f"/projects/{project_id}/edit-folder"
    c(endpoint, status=426, legacy=True)
    scope = dict(op="start", purpose="projectEditFolder", target=a.device, area=area,
                 project=project_id, access=access("direct"))
    b("/resource-choices", scope, 426, legacy=True)
    pending = b("/resource-choices", scope)
    assert pending["requester"] == b.device and pending["status"] == "pending"
    assert pending in a("/resource-choices", dict(op="list"))["items"]
    c("/resource-choices", dict(op="list"), 403)
    selection = pending["id"]
    ticket = uid()
    # Simulate only the target's native folder picker and pin handoff.
    parent = folder.stat()
    handoff = dict(path=str(folder), request=selection, issued=str(time.time()),
                   parent=f"{parent.st_dev}:{parent.st_ino}:{parent.st_gen}")
    staged = server.data / "Context" / (ticket + ".directory")
    staged.parent.mkdir(exist_ok=True)
    staged.write_text(json.dumps(handoff))
    staged.chmod(0o600)
    a("/resource-choices", dict(op="select", id=selection, ticket=ticket))
    assert not staged.exists()
    ready = b("/resource-choices", dict(op="status", id=selection))
    assert ready["status"] == "ready" and str(folder) not in str(ready)
    change = dict(area=area, target=a.device, ticket=selection, access=scope["access"], remove=False)
    c(endpoint, change, 403)
    b(endpoint, change, 426, legacy=True)
    saved = b(endpoint, change)
    b(endpoint, change, 409)
    binding = saved["binding"]
    assert saved["available"] and binding["access"] == access("direct") and binding["target"] == a.device
    assert all(client(endpoint) == saved for client in clients)
    assert not any(value in str(saved) for value in (str(folder), selection, ticket, handoff["parent"]))
    return endpoint, binding["revision"]


def wait(client, run, expected="completed"):
    for _ in range(200):
        task = next(row for row in client("/state")["tasks"] if row["id"] == run)
        if task["status"] == expected:
            return task
        if task["status"] in ("completed", "cancelled", "failed", "waiting"):
            raise AssertionError(f"Task {task['status']}, expected {expected}")
        time.sleep(.08)
    raise AssertionError(f"Timeout waiting for {expected}")


def send(caller, viewer, chat, model, text, *, legacy=False, expected="completed", **fields):
    body = dict(text=text, modelID=model, requestID=uid(), **fields)
    endpoint = f"/chats/{chat}/messages"
    state = caller(endpoint, body, legacy=legacy)
    run = state["tasks"][-1]["id"]
    wait(viewer, run, expected)
    return f"/tasks/{run}/edit-results"


def old_server(binary):
    with fixture(binary) as (_, _, _, clients):
        a, b, c = clients
        model = model_fixture(a)
        _, project_id, chat = project(clients, "Archive")
        b(f"/projects/{project_id}/edit-folder", status=404)
        assert b.version is None
        path = send(b, c, chat, model, "Please edit docs/A.md.")
        c(path, status=404)
        assert c.version is None
        assert not a(path.replace("edit-results", "edits"))["plans"]
        print("PASS pre-edit server: no negotiation, new endpoints absent, original review route retained.")


def exercise(binary):
    with fixture(binary) as (root, server, proxy, clients):
        a, b, c = clients
        model = model_fixture(a)
        area, project_id, chat = project(clients, "Work")
        _, _, other = project(clients, "Home")
        folder = root / "Project"
        (folder / "docs").mkdir(parents=True)
        (folder / "private").mkdir()
        protected = folder / "private/A.md"
        protected.write_bytes(b"not in scope: before")
        file = folder / "docs/A.md"
        file.write_bytes(b"Heading\r\nbefore\r\nUnrelated text\r\n")
        initial = file.stat().st_ino, file.read_bytes()
        prompt = "Please edit docs/A.md and replace before with after."
        send(c, a, chat, model, prompt)
        endpoint, revision = bind(server, clients, area, project_id, folder)
        send(a, b, other, model, prompt)
        legacy = send(c, b, chat, model, prompt, legacy=True)
        c(legacy, status=426, legacy=True)
        a(legacy, status=404)
        send(a, b, chat, model, "Preview an edit to docs/A.md.")
        send(b, c, chat, model, "请修改 private/A.md。")
        send(c, a, chat, model, prompt, targetDevice=b.device)
        assert (file.stat().st_ino, file.read_bytes()) == initial
        assert protected.read_bytes() == b"not in scope: before"
        print("PASS picker grant, replay and ticket isolation, same-name projects, preview, legacy, excluded and wrong-target requests.")


if __name__ == "__main__":
    if len(sys.argv) == 3:
        old_server(sys.argv[2])
    exercise(sys.argv[1])
