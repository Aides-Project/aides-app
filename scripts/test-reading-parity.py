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
from itertools import combinations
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


def reading_turn(model, text, **fields):
    return tls["mock_turn"](model, "reading-fixture", text, **fields)


@contextmanager
def fixture(binary, *, legacy_device=False):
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
                host(clients[0], helper, server, legacy_device=legacy_device)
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
    assert c(endpoint, omit=(base["PRESENTATION"], base["TURN"])) == saved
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
    body = reading_turn(model, text, **fields)
    endpoint = f"/chats/{chat}/messages"
    state = caller(endpoint, body, legacy=legacy)
    run = state["tasks"][-1]["id"]
    wait(viewer, run, expected)
    if legacy:
        # New negotiation on a reconnect must never upgrade a legacy submission.
        replay = caller(endpoint, body)
        assert replay["tasks"][-1]["id"] == run and len(replay["tasks"]) == len(state["tasks"])
    return f"/tasks/{run}/edit-results"


def old_server(binary):
    with fixture(binary, legacy_device=True) as (root, server, proxy, clients):
        a, b, c = clients
        model = model_fixture(a)
        _, project_id, chat = project(clients, "Archive")
        b(f"/projects/{project_id}/edit-folder", status=404)
        assert b.version is None
        state = b(f"/chats/{chat}/messages", dict(text="Please edit docs/A.md.", modelID=model, requestID=uid()))
        run = state["tasks"][-1]["id"]
        wait(c, run)
        path = f"/tasks/{run}/edit-results"
        c(path, status=404)
        assert c.version is None
        assert not a(path.replace("edit-results", "edits"))["plans"]
        print("PASS pre-edit server: no negotiation, new endpoints absent. Testing legacy approval fallback.")
        base["exercise"](root, proxy, server, None, actors=clients, legacy_device=True)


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
        assert reviewer(report, omit=(base["PRESENTATION"], base["TURN"])) == receipt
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


def incomplete_negotiation(clients, file, chat, model, text):
    a, b, c = clients
    original = stamp(file)
    headers = [base[name] for name in ("PRESENTATION", "TURN", "EDIT")]
    for count in range(1, 4):
        for missing in combinations(headers, count):
            body = reading_turn(model, text)
            state = b(f"/chats/{chat}/messages", body, omit=missing)
            run = state["tasks"][-1]["id"]
            assert b.version is None
            wait(c, run)
            assert stamp(file) == original, f"Unexpected write with missing headers {missing}"
            a(f"/tasks/{run}/edit-results", status=404)
    print("PASS all seven incomplete chat capability combinations: no execution and no edit receipt.")


def dropped_submission(clients, proxy, folder, chat, model):
    a, b, c = clients
    file = folder / "docs/drop.md"
    file.write_bytes(b"Heading\nbefore\nKeep this line\n")
    messages = f"/chats/{chat}/messages"
    body = reading_turn(model, "Please replace before in docs/drop.md with after.")
    prior = {t["id"] for t in c("/state")["tasks"]}
    proxy.drop = "/api/v1" + messages
    b(messages, body, 0)
    assert proxy.drop is None
    run, = [t["id"] for t in c("/state")["tasks"] if t["id"] not in prior]
    wait(a, run)
    path = f"/tasks/{run}/edit-results"
    receipt = b(path)
    verify(clients, path, receipt)
    assert file.read_bytes() == b"Heading\nafter\nKeep this line\n"
    saved = stamp(file)
    retry = b(messages, body)
    assert [t["id"] for t in retry["tasks"] if t["id"] not in prior] == [run]
    b(messages, dict(explicitInput=dict(body["explicitInput"], text="Edit docs/A.md.")), 409)
    requests = a("/state")["metrics"]["requests"]
    inquiry = send(c, a, chat, model, "刚才改了哪些文件？")
    lookup = inquiry + "/history"
    recalled = a(lookup)
    assert recalled == b(lookup) == c(lookup) and recalled["run"] == run
    assert not recalled["reviews"] and recalled["revision"] == receipt["revision"]
    assert recalled["files"] == [dict(receipt["files"][0], canUndo=False, canRedo=False)]
    assert a("/state")["metrics"]["requests"] == requests
    c(inquiry + "/reverse", reverse(receipt), 404)
    verify(clients, path, receipt)
    assert stamp(file) == saved
    print("PASS dropped chat acknowledgement, durable run, duplicate ID, changed intent refused and read-only recap.")


def policy_race(clients, project_id, folder, model):
    a, b, c = clients
    chat = uid()
    a("/chats", dict(id=chat, projectID=project_id, title="Approval revisions", role="task"))
    policy, messages = f"/chats/{chat}/approval", f"/chats/{chat}/messages"
    file = folder / "docs/daily.md"
    prior = b"Heading\r\nbefore\r\nUnrelated text\r\n"
    file.write_bytes(prior)
    initial = stamp(file)
    prompt = "Please replace before in docs/daily.md with after."

    def version(state):
        return next(row for row in state["threads"] if row["id"] == chat)["approval"]["version"]

    seen = version(a(policy, dict(mode="ask", confirmed=False)))
    current = version(b(policy, dict(mode="ask", previous=seen, confirmed=True, followsProjectAccess=True)))
    assert current != seen
    tasks = len(c("/state")["tasks"])
    for fields in [dict(expectedApproval=seen), {}]:
        a(messages, reading_turn(model, prompt, **fields), 409)
        assert stamp(file) == initial and len(c("/state")["tasks"]) == tasks
    path = send(a, c, chat, model, prompt, expectedApproval=current)
    verify(clients, path, b(path))
    assert file.read_bytes() == prior.replace(b"before", b"after")
    print("PASS stale explicit review and missing policy refused without enqueue. Fresh project default wrote once.")
    protected = folder / "docs/policy.md"
    protected.write_bytes(prior)
    pending = send(a, c, chat, model, prompt.replace("daily.md", "policy.md"),
                   expected="waiting", expectedApproval=current)
    choice = decide(c(pending))
    assert protected.read_bytes() == prior
    b(pending + "/decision", choice)
    wait(c, pending.split("/")[2])
    assert protected.read_bytes() == prior.replace(b"before", b"after")
    print("PASS protected file still requires review under the same project default.")


def approval(clients, proxy, folder, chat, model):
    a, b, c = clients
    file = folder / "docs/A.md"
    before = file.read_bytes()
    baseline = b("/sync/bootstrap")
    cursor = "/sync/changes?after={workspaceID}.{generation}.{position}".format(**baseline["cursor"])
    path = send(c, b, chat, model, "Ask first. Please replace before in docs/A.md with after.", expected="waiting")
    run = path.split("/")[2]
    pending = a(path)
    assert pending == b(path) == c(path) and file.read_bytes() == before
    assert len(pending["files"]) == 1 and pending["files"][0]["status"] == "pending"
    choice = decide(pending)
    b(path + "/decision", choice, 426, legacy=True)
    assert file.read_bytes() == before
    proxy.drop = "/api/v1" + cursor
    b(cursor, status=0)
    assert proxy.drop is None
    accepted = contest((a, b), path + "/decision", [choice, choice])
    wait(c, run)
    verify(clients, path, accepted)
    assert file.read_bytes() == before.replace(b"before", b"after")
    commits = b(cursor)["commits"]
    patches = [patch["message"] for commit in commits for patch in commit["patches"] if "message" in patch]
    assert len([m for m in patches if m.get("id") == run and m["role"] == "assistant"]) == 1
    assert "Unrelated text" not in str(commits)
    assert next(t for t in a("/state")["tasks"] if t["id"] == run)["status"] == "completed"
    print("PASS simultaneous approval, dropped sync page, one durable answer and one write. A/B/C revisions",
          [pending["revision"], accepted["revision"]])


def revoke(root, server, proxy, clients, endpoint, area, binding, history, redone, chat, model, folder):
    a, b, c = clients
    foreign_path = root / "Other"
    foreign_path.mkdir()
    foreign = tls["Server"](server.binary, foreign_path)
    try:
        foreign.start()
        proxy.upstream = foreign.port
        a("/sync/bootstrap", status=401)
        b(history, status=401)
        c(history + "/reverse", reverse(redone), 401)
    finally:
        proxy.upstream = server.port
        foreign.stop()
    verify(clients, history, redone)
    untouched = folder / "docs/week/2.md"
    same = stamp(untouched)
    cancelled = folder / "docs/cancelled.md"
    cancelled.write_bytes(b"Original\nbefore\nTail\n")
    original = stamp(cancelled)
    path = send(c, a, chat, model, "Ask first. Replace before in docs/cancelled.md with after.", expected="waiting")
    choice = decide(b(path))
    b("/devices/" + c.device, method="DELETE")
    wait(a, path.split("/")[2], expected="cancelled")
    a(path + "/decision", choice, 409)
    c(path + "/decision", choice, 401)
    assert stamp(cancelled) == original
    c(history, status=401)
    c(history + "/reverse", reverse(redone), 401)
    with peer(root, proxy, server) as d:
        assert d.workspace == a.workspace and d.device != c.device
        assert d(history) == a(history) == redone
        ask = dict(area=area, target=a.device, previous=binding, access=access("ask"), remove=False)
        updated = d(endpoint, ask)["binding"]["revision"]
        a(endpoint, ask, 409)
        a(history + "/reverse", reverse(redone), 404)
        assert updated != binding and stamp(untouched) == same
        file = folder / "docs/review.md"
        file.write_bytes(b"Project\nbefore\nKeep\n")
        original = stamp(file)
        prompt = "Please replace before in docs/review.md with after."
        waiting = send(b, d, chat, model, prompt, expected="waiting")
        choice = decide(a(waiting))
        assert stamp(file) == original
        removed = d(endpoint, dict(area=area, target=a.device, previous=updated, remove=True))
        assert not removed["available"] and "binding" not in removed
        a(waiting + "/decision", choice, 403)
        b(waiting, status=403)
        assert stamp(file) == original
        # A deliberately fresh selection cannot revive the retired permission.
        _, fresh = bind(server, (a, b, d), area, endpoint.split("/")[2], folder)
        assert fresh not in (binding, updated)
        d(waiting + "/decision", choice, 404)
        b(history + "/reverse", reverse(redone), 404)
        changed = b(endpoint, dict(ask, previous=fresh, access=access("readOnly")))
        assert changed["binding"]["access"]["mode"] == "readOnly"
        send(a, d, chat, model, prompt)
        assert stamp(file) == original and stamp(untouched) == same
    print("PASS workspace isolation, device revocation, re-pair, ask mode, unbind during approval, fresh binding and read-only.")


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

        incomplete_negotiation(clients, file, chat, model, prompt)
        history, redone = rotation(clients, server, proxy, folder, chat, model, revision)
        batch(clients, folder, chat, model)
        dropped_submission(clients, proxy, folder, chat, model)
        approval(clients, proxy, folder, chat, model)
        policy_race(clients, project_id, folder, model)
        revoke(root, server, proxy, clients, endpoint, area, revision, history, redone, chat, model, folder)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    if len(sys.argv) == 3:
        old_server(sys.argv[2])
    exercise(sys.argv[1])
