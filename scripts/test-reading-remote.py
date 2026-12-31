#!/usr/bin/env python3
"""Exercise a non-host project through TLS with a SwiftPM debug AidesServer.

The default path explicitly saves an authorized weekly report as a new file.
It requires the matching prebuilt server tests for the synthetic report source.
The fixture invokes the workspace lock itself. Run this script directly.
Use --ask for separate approvals of creation, undo and redo by a paired peer.
Use --ordinary-only to verify that ordinary chat cannot authorize an edit.
Use --historical only with a compatible fixture host that independently admits
a sealed project edit.
The synthetic target substitutes for the native picker and desktop transport.
Never send local pins across TLS.
"""
import argparse
from base64 import b64decode
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import runpy
import select
import subprocess
import threading

parity = runpy.run_path(str(Path(__file__).with_name("test-reading-parity.py")))
uid = parity["uid"]
relay = "/project-edit-device"
choices = "/resource-choices"


def inventory(peer, saved, available):
    return peer(relay, {"inventory": {"_0": peer.workspace, "_1": saved, "_2": available}})


def register(peer):
    profile = dict(id=peer.device, alias="Same Mac", version=1,
                   lastSeen="2025-01-01T00:00:00Z")
    reply = peer("/device-files", dict(action="register", workspace=peer.workspace, profile=profile))
    assert reply["folderProtocol"] == 1
    board = reply["board"]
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
                    if not self.permits:
                        self.apply_job = job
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

    def work(self, stop, expect_idle):
        while not stop.is_set():
            result = inventory(self.peer, self.ids, self.ids)
            if "idle" in result:
                continue
            assert not expect_idle, "Ordinary chat unexpectedly dispatched a remote job"
            job = result["job"]["_0"]
            assert job["binding"]["target"] == self.peer.device
            assert all(job[key] == self.local[key] for key in ("workspace", "selection", "area", "project"))
            command = json.loads(b64decode(job["payload"]))
            self.commands.append(next(iter(command)))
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
    def online(self, *, expect_idle=False):
        stop = threading.Event()
        with ThreadPoolExecutor(max_workers=1) as pool:
            worker = pool.submit(self.work, stop, expect_idle)
            try:
                yield
            finally:
                stop.set()
                worker.result(timeout=15)


def exercise(binary, *, ordinary_only=False, historical=False, ask=False, bundle=None, package=None):
    with parity["fixture"](binary) as (root, server, proxy, clients):
        a, b, c = clients
        profile = register(b)
        assert not profile.get("grant") and not profile.get("folderRequest")
        b(relay, dict(poll={"_0": uid()}), 403)
        b(relay, dict(poll={"_0": b.workspace}), 426, legacy=True)
        assert "idle" in inventory(b, [], [])
        assert a("/project-edit-devices") == [b.device]
        area, project, chat = uid(), uid(), uid()
        a("/areas", dict(id=area, name="Coding", icon="hammer"))
        c("/projects", dict(id=project, areaID=area, name="Synthetic"))
        c("/chats", dict(id=chat, projectID=project, title="Synthetic", role="task"))
        route = f"/projects/{project}/edit-folder"

        create_report = not (ordinary_only or historical)
        name = "Report.md" if create_report else "docs/one.txt"
        before = b"Reading\r\nbefore\r\nEnd"
        target = root / "Peer" / "Project"
        sample = target / name
        decoy = root / "Host" / "Project" / name
        sample.parent.mkdir(parents=True)
        decoy.parent.mkdir(parents=True)
        decoy.write_bytes(before)
        if not create_report:
            sample.write_bytes(before)
        initial = None if create_report else parity["stamp"](sample)
        untouched = parity["stamp"](decoy)
        # The weekly report authorization is for one vacant Markdown leaf.
        # Undo needs the inverse permission on the selected project folder.
        access = dict(mode="ask" if ask else "direct", recursive=not create_report, exclusions=[],
                      operations=["create", "delete"] if create_report else ["modify"])
        prompt = c(choices, dict(op="start", purpose="projectEditFolder", area=area,
                                 project=project, target=b.device, access=access))
        assert prompt in b(choices, dict(op="list"))["items"]
        selection = prompt["id"]
        # The first permit's negative control uses a separate session from
        # the peer currently waiting for the write response.
        disk = Target(server, b, a if ask else c, root / "Private", target, selection, area, project, access)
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

        if create_report:
            report = runpy.run_path(str(Path(__file__).with_name("remote_report.py")))
            request, after = report["report"](a, server, root, area, project, chat, b.device,
                                              saved["binding"]["revision"], bundle=bundle, package=package)
            assert request["name"] == name and request["target"] == b.device
            assert request["digest"] == hashlib.sha256(after).hexdigest()
            restored = register(b)
            assert all(restored[key] == profile[key] for key in ("samplingID", "folderRevision"))
            assert "idle" in inventory(b, disk.ids, disk.ids)
            assert a(route) == saved
            baseline = a("/state")
            # A valid report reference cannot authorize caller-supplied bytes or another destination.
            save_route = "/chat/reports/project"
            a(save_route, request, 403, legacy=True)
            a(save_route, dict(request, text="Synthetic replacement"), 400)
            a(save_route, dict(request, binding=uid()), 409)
            a(save_route, dict(request, target=c.device), 409)
            a(save_route, dict(request, digest="0" * 64), 404)
            assert not sample.exists() and parity["stamp"](decoy) == untouched
            assert a("/state")["tasks"] == baseline["tasks"]
        else:
            model = parity["model_fixture"](a)
            request = parity["reading_turn"](model, "Please replace before in docs/one.txt with after.")
            after = before.replace(b"before", b"after")

        def unchanged():
            assert not disk.commands and not disk.permits and disk.apply_job is None
            assert sample.read_bytes() == decoy.read_bytes() == before
            assert parity["stamp"](sample) == initial and parity["stamp"](decoy) == untouched

        def reconnect():
            # The same bearer sessions reconnect. No cached inventory survives restart.
            server.stop()
            server.start()
            assert not a(route)["available"]
            restored = register(b)
            assert all(restored[key] == profile[key] for key in ("samplingID", "folderRevision"))
            assert not restored.get("grant") and not restored.get("folderRequest")
            assert "idle" in inventory(b, disk.ids, [])
            assert not a(route)["available"]

        def revoke():
            removed = c(route, dict(area=area, target=b.device, remove=True,
                                    previous=saved["binding"]["revision"]))
            assert "binding" not in removed and not removed["available"]

        if ordinary_only:
            # Keep a genuinely reachable project selection throughout submission.
            # Refuse any unsolicited helper job before it reaches a disk process.
            with disk.online(expect_idle=True):
                assert a(route) == saved
                run = a(f"/chats/{chat}/messages", request)["tasks"][-1]["id"]
                parity["wait"](a, run)
                results = f"/tasks/{run}/edit-results"
                a(results, status=404)
                c(results, status=404)
            unchanged()
            reconnect()
            assert "idle" in inventory(b, disk.ids, disk.ids)
            assert a(route) == saved
            a(results, status=404)
            c(results, status=404)
            unchanged()
            revoke()
            assert inventory(b, disk.ids, disk.ids) == {"revoked": {"_0": disk.ids}}
            c(route, change, 403)  # The original picker ticket was consumed with the binding.
            restored = register(b)
            assert not restored.get("grant") and not restored.get("folderRequest")
            assert "binding" not in a(route) and not c(route)["available"]
            unchanged()
            print("PASS ordinary v4 chat, zero helper jobs or permits, no edit receipt, unchanged files,"
                  " restart, inventory recheck and binding revocation")
            return

        def review(reviewer, pending, action, permits):
            check, = pending["reviews"]
            assert check["action"] == action and check["selected"]
            assert reviewer(results) == pending and len(disk.permits) == permits
            stamp = parity["stamp"](sample) if sample.exists() else None
            decision = dict(revision=pending["revision"],
                            **{k: check[k] for k in ("id", "fingerprint", "sequence", "selected")})
            stale = decision["revision"] - 1 if decision["revision"] > 1 else 2
            reviewer(results + "/decision", dict(decision, revision=stale), 409)
            reviewer(results + "/decision", dict(decision, fingerprint="0" * 64), 409)
            assert reviewer(results) == pending and len(disk.permits) == permits
            assert (parity["stamp"](sample) if sample.exists() else None) == stamp
            print("PASS paired review pending", action, "rejected stale revision and wrong fingerprint", flush=True)
            return decision

        with disk.online():
            if create_report:
                assert not sample.exists()
                issued = report["submit"](a, request)
                run = issued["run"]
                assert run != request["report"]["messageID"]
                assert issued["binding"] == saved["binding"]["revision"]
            else:
                run = a(f"/chats/{chat}/messages", request)["tasks"][-1]["id"]
                parity["wait"](a, run)
            results = f"/tasks/{run}/edit-results"
            if ask:
                assert not sample.exists() and not disk.permits and "apply" not in disk.commands
                decision = review(c, issued, "apply", 0)
                issued = c(results + "/decision", decision)
                assert c(results + "/decision", decision) == issued
                assert {"read", "prepare", "history"} <= set(disk.commands), disk.commands
            else:
                assert {"read", "prepare", "apply"} <= set(disk.commands), disk.commands
            receipt = c(results)
            assert receipt == a(results)
            file, = receipt["files"]
            assert receipt["target"] == b.device and not receipt["reviews"]
            assert file["name"] == name and file["status"] == "verified" and file["canUndo"]
            assert sample.read_bytes() == after and decoy.read_bytes() == before
            page = c(f"{results}/{receipt['revision']}/{file['id']}/0")
            if create_report:
                assert receipt == issued and file["kind"] == "create"
                assert (receipt["chat"], receipt["area"], receipt["project"]) == (chat, area, project)
                assert file["removed"] == 0 and file["added"] == len(after.splitlines()) > 0
                assert [row["text"] for row in page["rows"]] == after.decode().splitlines()
                assert report["submit"](a, request) == receipt
                a(save_route, dict(request, name="Other.md"), 409)
                assert not (target / "Other.md").exists()
            else:
                assert file["added"] == file["removed"] == 1
                assert {"before", "after"} <= {row["text"] for row in page["rows"]}
            assert len(disk.permits) == 1
        print("PASS", access["mode"], "explicit remote report save" if create_report else "historical sealed remote edit",
              "helper scope, one-use permit, bytes and diff", flush=True)

        applied = parity["stamp"](sample)
        reconnect()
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
            if ask:
                pending = c(results + "/reverse", reverse)
                decision = review(a, pending, "undo", 1)
                assert parity["stamp"](sample) == applied
                proxy.drop = "/api/v1" + results + "/decision"
                a(results + "/decision", decision, status=0)
            else:
                proxy.drop = "/api/v1" + results + "/reverse"
                c(results + "/reverse", reverse, status=0)
            assert proxy.drop is None
            undone = c(results)
            assert undone["files"][0]["canRedo"] and undone["files"][0]["undone"]
            if ask:
                assert a(results + "/decision", decision) == undone
            assert c(results + "/reverse", reverse) == undone
            if create_report:
                assert not sample.exists()
                assert report["submit"](a, request) == undone
                assert not sample.exists(), "A duplicate save recreated an undone report"
            else:
                assert sample.read_bytes() == before and parity["stamp"](sample) == initial
            assert len(disk.permits) == 2
            redo = dict(reverse, id=uid(), revision=undone["revision"], action="redo")
            redone = a(results + "/reverse", redo)
            if ask:
                decision = review(c, redone, "redo", 2)
                assert not sample.exists()
                redone = c(results + "/decision", decision)
                assert c(results + "/decision", decision) == redone
            assert redone["files"][0]["canUndo"] and sample.read_bytes() == after
            assert redone == c(results) and len(disk.permits) == 3
            # Redo may recreate a new leaf. A repeated redo and the revoked undo
            # below must both preserve that exact incarnation.
            if create_report:
                applied = parity["stamp"](sample)
                assert a(results + "/reverse", redo) == redone
                assert parity["stamp"](sample) == applied and len(disk.permits) == 3
        revisions = [value["revision"] for value in (receipt, undone, redone)]
        assert revisions[0] < revisions[1] < revisions[2]
        print("PASS offline refusal, restart, history, undo/replay/redo, revisions", revisions, flush=True)

        # Remove the actual grant after dispatch, before the final helper permit.
        disk.revoke = revoke
        with disk.online():
            last = dict(reverse, id=uid(), revision=redone["revision"])
            if ask:
                pending = c(results + "/reverse", last)
                decision = review(a, pending, "undo", 3)
                a(results + "/decision", decision, 409)
            else:
                a(results + "/reverse", last, 409)
        assert disk.denied and len(disk.permits) == 3
        assert inventory(b, disk.ids, disk.ids) == {"revoked": {"_0": disk.ids}}
        a(results, status=403)
        c(results, status=403)
        assert sample.read_bytes() == after and decoy.read_bytes() == before
        assert parity["stamp"](decoy) == untouched and parity["stamp"](sample) == applied
        if create_report:
            a(save_route, request, 409)
            final = a("/state")
            assert final["metrics"]["requests"] == baseline["metrics"]["requests"]
            prior = {t["id"] for t in baseline["tasks"]}
            assert [t["id"] for t in final["tasks"] if t["id"] not in prior] == [run]
            assert parity["stamp"](sample) == applied
        index, = server.data.rglob("remote-edit-receipts.index")
        raw = index.read_bytes()
        assert not any(value in raw for value in (str(target).encode(), name.encode(), before, after))
        print("PASS in-flight revocation, no fourth write, no host fallback. Helper jobs", len(disk.commands))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Assertions must be enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--bundle", type=Path, help="Prebuilt AidesServerTests.xctest beside the server by default")
    parser.add_argument("--package", type=Path, help="Swift package root containing the test sources")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--ask", action="store_true", help="Review each weekly report operation on another device")
    mode.add_argument("--ordinary-only", action="store_true", help="Check current v4 chat without edit authority")
    mode.add_argument("--historical", action="store_true", help="Require the historical sealed edit fixture")
    args = parser.parse_args()
    if (args.ordinary_only or args.historical) and (args.bundle or args.package):
        parser.error("--bundle and --package apply only to the weekly report fixture")
    exercise(**vars(args))
