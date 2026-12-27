#!/usr/bin/env python3
"""Exercise a non-host project through TLS and the real debug disk helper.

Pass a SwiftPM debug AidesServer. The synthetic target substitutes for the
native picker and desktop transport only. Never send local pins across TLS.
"""
from base64 import b64decode
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
from pathlib import Path
import runpy
import select
import subprocess
import sys
import threading

parity = runpy.run_path(str(Path(__file__).with_name("test-reading-parity.py")))
uid = parity["uid"]
relay = "/project-edit-device"
choices = "/resource-choices"


def inventory(peer, saved, available):
    return peer(relay, {"inventory": {"_0": peer.workspace, "_1": saved, "_2": available}})


def register(peer):
    profile = dict(id=peer.device, alias="Same Mac", enabled=False, version=1,
                   lastSeen="2025-01-01T00:00:00Z")
    board = peer("/device-files", dict(action="register", workspace=peer.workspace,
                                       accessVersion=1, profile=profile))["board"]
    assert board["host"] != peer.device
    return next(item for item in board["profiles"] if item["id"] == peer.device)


class Target:
    def __init__(self, server, peer, observer, directory, folder, selection, area, project, access):
        self.server, self.peer, self.observer = server, peer, observer
        self.ids = [selection]
        self.permits = []
        self.commands = []
        self.apply_job = None
        self.revoke = None
        self.denied = False
        directory = directory / peer.workspace / peer.device
        directory.mkdir(parents=True, mode=0o700)
        stat = folder.stat()
        identity = f"{stat.st_dev}:{stat.st_ino}:{stat.st_gen}"
        self.local = dict(directory=directory.as_uri() + "/", area=area, project=project,
                          target=peer.device, workspace=peer.workspace, selection=selection,
                          root=dict(root=folder.as_uri() + "/", size=0, identity=identity), access=access)
        # The target's helper has no host credentials, profile or data directory.
        self.environment = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(directory),
                                CFFIXED_USER_HOME=str(directory), TMPDIR=str(directory))

    def helper(self, job, **changes):
        body = dict(self.local, job=job, **changes)
        with subprocess.Popen([str(self.server.binary), "project-edit-device"], env=self.environment,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                def send(frame):
                    proc.stdin.write(json.dumps(frame).encode() + b"\n")
                    proc.stdin.flush()

                send(body)
                while True:
                    assert select.select([proc.stdout], [], [], 10)[0], "Disk helper timed out"
                    event = json.loads(proc.stdout.readline())
                    if "permit" not in event:
                        assert proc.wait(timeout=5) == 0 and not proc.stderr.read()
                        return event
                    assert not changes and event["permit"]["_0"] == job["id"]
                    self.authorize(event, send)
            finally:
                if proc.poll() is None:
                    proc.kill()

    def authorize(self, event, send):
        fields = event["permit"]
        if self.revoke:
            self.revoke()
            self.peer(relay, event, 409)
            self.denied = True
            send({"idle": {}})
            return
        # A different authenticated client cannot collect the helper's permit.
        if not self.permits:
            self.observer(relay, event, 409)
            self.peer(relay, dict(permit=dict(fields, _1=uid())), 409)
            self.peer(relay, dict(permit=dict(fields, _2="0" * 64)), 409)
        answer = self.peer(relay, event)
        assert answer == {"authorized": fields}
        send(answer)
        self.permits.append(event)
        self.peer(relay, event, 409)

    def work(self, stop):
        while not stop.is_set():
            result = inventory(self.peer, self.ids, self.ids)
            if "idle" in result:
                continue
            job = result["job"]["_0"]
            assert job["binding"]["target"] == self.peer.device
            assert all(job[key] == self.local[key] for key in ("workspace", "selection", "area", "project"))
            command = json.loads(b64decode(job["payload"]))
            self.commands.append(next(iter(command)))
            if "apply" in command:
                self.apply_job = job
            if len(self.commands) == 1:
                for change in (dict(workspace=uid()), dict(target=uid()), dict(selection=uid()),
                               dict(root=dict(self.local["root"], identity="0:0:0")),
                               dict(access=dict(self.local["access"], mode="readOnly", operations=[]))):
                    assert self.helper(job, **change) == {"failed": {}}
                fake = dict(permit=dict(_0=job["id"], _1=uid(), _2="1" * 64))
                self.peer(relay, fake, 409)
            event = self.helper(job)
            if self.denied:
                # The invalidated job cannot be completed even by its former owner.
                self.peer(relay, dict(deliver=dict(_0=job["id"])), 409)
                return
            assert "result" in event, f"Helper refused {self.commands[-1]}"
            data = event["result"]["_0"]
            assert self.local["root"]["identity"].encode() not in b64decode(data)
            delivery = dict(deliver=dict(_0=job["id"], _1=data))
            assert self.peer(relay, delivery) == {"accepted": {"_0": job["id"]}}
            self.peer(relay, delivery, 409)

    @contextmanager
    def online(self):
        stop = threading.Event()
        with ThreadPoolExecutor(max_workers=1) as pool:
            worker = pool.submit(self.work, stop)
            try:
                yield
            finally:
                stop.set()
                worker.result(timeout=15)


def exercise(binary):
    with parity["fixture"](binary) as (root, server, proxy, clients):
        a, b, c = clients
        profile = register(b)
        assert profile["access"]["managed"] and not profile["enabled"]
        c("/device-files", dict(action="access", workspace=c.workspace,
                                edit=dict(action="filesOn", target=b.device,
                                          revision=profile["access"]["fileVersion"])))
        b(relay, dict(poll={"_0": uid()}), 403)
        b(relay, dict(poll={"_0": b.workspace}), 426, legacy=True)
        assert "idle" in inventory(b, [], [])
        assert a("/project-edit-devices") == [b.device]
        area, project, chat = uid(), uid(), uid()
        a("/areas", dict(id=area, name="Coding", icon="hammer"))
        c("/projects", dict(id=project, areaID=area, name="Synthetic"))
        c("/chats", dict(id=chat, projectID=project, title="Synthetic", role="task"))
        route = f"/projects/{project}/edit-folder"

        before = b"Reading\r\nbefore\r\nEnd"
        after = before.replace(b"before", b"after")
        target = root / "Peer" / "Project"
        sample = target / "docs/one.txt"
        decoy = root / "Host/Project/docs/one.txt"
        for file in (sample, decoy):
            file.parent.mkdir(parents=True)
            file.write_bytes(before)
        initial = parity["stamp"](sample)
        untouched = parity["stamp"](decoy)
        access = dict(mode="direct", recursive=True, exclusions=[], operations=["modify"])
        prompt = c(choices, dict(op="start", purpose="projectEditFolder", area=area,
                                 project=project, target=b.device, access=access))
        assert prompt in b(choices, dict(op="list"))["items"]
        selection = prompt["id"]
        disk = Target(server, b, c, root / "Private", target, selection, area, project, access)
        selection_reply = dict(op="selectRemote", id=selection, name=target.name)
        a(choices, selection_reply, 403)
        assert b(choices, selection_reply)["status"] == "ready"
        change = dict(area=area, target=b.device, ticket=selection, access=access, remove=False)
        a(route, change, 403)
        saved = c(route, change)
        assert saved["available"] and saved["binding"]["target"] == b.device
        assert saved == a(route) and selection not in str(saved)
        c(route, change, 409)
        print("PASS remote picker scope, one-use selection, third-client grant and legacy denial", flush=True)

        model = parity["model_fixture"](a)
        request = dict(text="Please replace before in docs/one.txt with after.",
                       modelID=model, requestID=uid())
        with disk.online():
            run = a(f"/chats/{chat}/messages", request)["tasks"][-1]["id"]
            try:
                parity["wait"](a, run)
            except AssertionError:
                print("Helper commands before interruption", disk.commands)
                raise
            results = f"/tasks/{run}/edit-results"
            assert {"read", "prepare", "apply"} <= set(disk.commands), disk.commands
            receipt = c(results)
            assert receipt == a(results)
            file, = receipt["files"]
            assert receipt["target"] == b.device and not receipt["reviews"]
            assert file["name"] == "docs/one.txt" and file["status"] == "verified"
            assert file["canUndo"] and file["added"] == file["removed"] == 1
            assert sample.read_bytes() == after and decoy.read_bytes() == before
            assert len(disk.permits) == 1
            page = c(f"{results}/{receipt['revision']}/{file['id']}/0")
            assert {"before", "after"} <= {row["text"] for row in page["rows"]}
        print("PASS remote direct chat, helper scope, one-use permits, bytes and diff", flush=True)

        applied = parity["stamp"](sample)
        # The same bearer sessions reconnect. No cached inventory survives restart.
        server.stop()
        server.start()
        assert not a(route)["available"]
        register(b)
        assert "idle" in inventory(b, disk.ids, [])
        assert not a(route)["available"]
        reverse = dict(id=uid(), revision=receipt["revision"], action="undo", selected=[file["id"]])
        a(results + "/reverse", reverse, 409)
        assert sample.read_bytes() == after and decoy.read_bytes() == before
        assert "idle" in inventory(b, disk.ids, disk.ids)
        assert a(route) == saved
        b(relay, disk.permits[0], 409)
        # Even redelivery to a newly started process must consult the target journal.
        repeated = disk.helper(disk.apply_job, selection=selection)
        assert "result" in repeated and len(disk.permits) == 1 and parity["stamp"](sample) == applied
        with disk.online():
            assert c(results) == receipt
            # Lose the HTTP response *after* commit. Reconnect and query before retrying.
            proxy.drop = "/api/v1" + results + "/reverse"
            c(results + "/reverse", reverse, status=0)
            assert proxy.drop is None
            undone = c(results)
            assert undone["files"][0]["canRedo"] and sample.read_bytes() == before
            assert c(results + "/reverse", reverse) == undone
            assert len(disk.permits) == 2 and parity["stamp"](sample) == initial
            redo = dict(reverse, id=uid(), revision=undone["revision"], action="redo")
            redone = a(results + "/reverse", redo)
            assert redone["files"][0]["canUndo"] and sample.read_bytes() == after
            assert redone == c(results) and len(disk.permits) == 3
        revisions = [value["revision"] for value in (receipt, undone, redone)]
        assert revisions[0] < revisions[1] < revisions[2]
        print("PASS offline refusal, restart, history, undo/replay/redo, revisions", revisions, flush=True)

        # Remove the actual grant after dispatch, before the final helper permit.
        def revoke():
            removed = c(route, dict(area=area, target=b.device, remove=True,
                                    previous=saved["binding"]["revision"]))
            assert "binding" not in removed and not removed["available"]

        disk.revoke = revoke
        with disk.online():
            a(results + "/reverse", dict(reverse, id=uid(), revision=redone["revision"]), 409)
        assert disk.denied and len(disk.permits) == 3
        assert inventory(b, disk.ids, disk.ids) == {"revoked": {"_0": disk.ids}}
        a(results, status=403)
        c(results, status=403)
        assert sample.read_bytes() == after and decoy.read_bytes() == before
        assert parity["stamp"](decoy) == untouched and parity["stamp"](sample) == applied
        index, = server.data.rglob("remote-edit-receipts.index")
        raw = index.read_bytes()
        assert not any(value in raw for value in (str(target).encode(), b"docs/one.txt", before, after))
        print("PASS in-flight revocation, no fourth write, no host fallback. Helper jobs", len(disk.commands))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    exercise(sys.argv[1])
