#!/usr/bin/env python3
"""Exercise real edit grants, recovery and version negotiation on loopback.

Pass a debug AidesServer with the reading-fixture proposal model, optionally
followed by a pre-edit server binary. All test files and pairings are synthetic.
Only model text and the OS picker handoff are simulated.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from datetime import datetime
from functools import partial
import hashlib
import json
from pathlib import Path
import runpy
import sys
import tempfile
import time
import threading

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
                operations=[] if mode == "readOnly" else ["modify", "create", "delete", "move"])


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


def reverse(result, action="undo", rows=None):
    if rows is None:
        rows = result["files"]
    return dict(action=action, id=uid(), revision=result["revision"], selected=[row["id"] for row in rows])


def decide(pending):
    review, = pending["reviews"]
    assert review["action"] == "apply"
    return dict(revision=pending["revision"], **{k: review[k] for k in ("id", "selected", "fingerprint", "sequence")})


def contest(actors, path, requests):
    start = threading.Barrier(2, timeout=5)

    def submit(client, body):
        start.wait()
        response = client(path, body, (200, 409))
        return client.status, response

    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(submit, actors, requests))
    assert sorted(code for code, _ in results) == [200, 409]
    return next(data for code, data in results if code == 200)


def verify(clients, path, result, *, undone=False):
    assert result["target"] == clients[0].device and result["run"] == path.split("/")[2]
    assert not result["reviews"] and result["files"]
    assert all(row["status"] == "verified" and row["undone"] == undone
               and row["canUndo"] != undone and row["canRedo"] == undone for row in result["files"])
    assert all(client(path) == result for client in clients)


def stamp(file):
    return file.stat().st_ino, file.stat().st_mtime_ns, hashlib.sha256(file.read_bytes()).hexdigest()


def rotation(clients, server, proxy, folder, chat, model, binding):
    for i, sender in enumerate(clients):
        reviewer, restorer = clients[(i + 1) % 3], clients[(i + 2) % 3]
        path = f"docs/week/{i}.md"
        file = folder / path
        file.parent.mkdir(exist_ok=True)
        initial = b"Heading\r\nbefore\r\nUnrelated text\r\n"
        file.write_bytes(initial)
        changed = initial.replace(b"before", b"after")
        prompt = f"请把 {path} 中的 before 改为 after。" if i == 1 else f"Please replace before in {path} with after."
        started = int(time.time())
        report = send(sender, reviewer, chat, model, prompt)
        receipt = restorer(report)
        verify(clients, report, receipt)
        assert binding == receipt["binding"] and file.read_bytes() == changed
        row, = receipt["files"]
        assert row["name"] == path and row["added"] == row["removed"] == 1
        assert datetime.fromisoformat(row["expires"].replace("Z", "+00:00")).timestamp() >= started + 86400
        page = f"{report}/{receipt['revision']}/{row['id']}/0"
        visible = reviewer(page)["rows"]
        assert {"after", "before"} <= {line["text"] for line in visible}
        assert all(line["ending"] == "CRLF" for line in visible)
        route = report + "/reverse"
        undo = reverse(receipt)
        reviewer(route, undo, 426, legacy=True)
        assert file.read_bytes() == changed
        if i == 0:
            # Both requests carry the same revision but independent intent IDs.
            undone = contest((reviewer, sender), route, [undo, reverse(receipt)])
        else:
            if i == 1:
                # Lose the committed response. History, not an automatic retry,
                # establishes whether the operation ran.
                proxy.drop = "/api/v1" + route
                reviewer(route, undo, 0)
                assert proxy.drop is None
                server.stop()
                server.start()
                undone = restorer(report)
            else:
                undone = reviewer(route, undo)
            same = stamp(file)
            assert reviewer(route, undo) == undone
            restorer(route, undo, 409)
            assert stamp(file) == same
        verify(clients, report, undone, undone=True)
        assert file.read_bytes() == initial
        sender(page, status=409)
        redo = reverse(undone, "redo")
        redone = restorer(route, redo)
        verify(clients, report, redone)
        revisions = [r["revision"] for r in (receipt, undone, redone)]
        assert revisions[0] < revisions[1] < revisions[2] and file.read_bytes() == changed
        same = stamp(file)
        assert restorer(route, redo) == redone and stamp(file) == same
        print(f"PASS {'ABC'[i]} request, {'(B vs A)' if i == 0 else 'BCA'[i]} undo, {'CAB'[i]} redo.",
              "A/B/C revisions", revisions, "SHA256", same[2])
    return report, redone


def batch(clients, folder, chat, model):
    a, b, c = clients
    names = [f"docs/week/chapter/file{i}.md" for i in range(7)]
    files = [folder / name for name in names]
    files[0].parent.mkdir()
    prior = b"Heading\nbefore\nStay unchanged\n"
    for file in files[:-1]:
        file.write_bytes(prior)
    prompt = " ".join(f"Please replace before in {name} with after." for name in names[:-1])
    path = send(b, a, chat, model, prompt + f" Create {names[-1]} with after.")
    receipt = c(path)
    verify(clients, path, receipt)
    assert {f["name"] for f in receipt["files"]} == set(names)
    assert len(receipt["files"]) == 7 and sum(f["added"] for f in receipt["files"]) == 7
    assert sum(f["removed"] for f in receipt["files"]) == 6
    assert [f.read_bytes() for f in files] == [prior.replace(b"before", b"after")] * 6 + [b"after\n"]
    route = path + "/reverse"
    undo = a(route, reverse(receipt))
    verify(clients, path, undo, undone=True)
    assert [f.read_bytes() for f in files[:-1]] == [prior] * 6 and not files[-1].exists()
    redo = c(route, reverse(undo, "redo"))
    verify(clients, path, redo)
    assert [f.read_bytes() for f in files] == [prior.replace(b"before", b"after")] * 6 + [b"after\n"]
    files[0].write_bytes(b"Manual edit")
    a(route, reverse(redo), 409)
    conflicted = b(path)
    safe = [f for f in conflicted["files"] if f["canUndo"]]
    blocked, = [f for f in conflicted["files"] if not f["canUndo"]]
    assert len(safe) == 6 and blocked["reason"] == "conflict" and blocked["name"] == names[0]
    partial = a(route, reverse(conflicted, rows=safe))
    assert all(p(path) == partial for p in clients)
    assert sum(f["undone"] for f in partial["files"]) == 6
    assert [f.read_bytes() for f in files[:-1]] == [b"Manual edit"] + [prior] * 5 and not files[-1].exists()
    print("PASS seven-file batch +7/-6, whole undo/redo, stale conflict blocked, six-item recovery. A/B/C revisions",
          [r["revision"] for r in (receipt, undo, redo, partial)])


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
        prompt = "Please replace before in docs/A.md with after."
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

        history, redone = rotation(clients, server, proxy, folder, chat, model, revision)
        batch(clients, folder, chat, model)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    if len(sys.argv) == 3:
        old_server(sys.argv[2])
    exercise(sys.argv[1])
