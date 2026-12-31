#!/usr/bin/env python3
"""Pair three independent client processes against one disposable loopback server."""

import argparse
from contextlib import ExitStack, contextmanager
import multiprocessing
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import uuid

smoke = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (smoke[name] for name in ("Client", "IsolatedServer", "require"))


def client(port, name, pipe):
    with pipe:
        pair = Client(port).post("/pair", {"code": pipe.recv(), "name": name})
        api = Client(port, pair["token"])
        workspace = api.request("GET", "/sync/bootstrap")["cursor"]["workspaceID"]
        pipe.send((pair["deviceID"], workspace))
        while True:
            message = pipe.recv()
            if message is None:
                return
            action, body, status = message
            if action == "revoke":
                api.request("DELETE", "/devices/" + body["id"], status=status)
                pipe.send(None)
            elif action == "chat":
                chat = api.post("/chats", dict(title="Folder selection", role="task"))
                pipe.send(chat["threads"][-1]["id"])
            else:
                result = api.post("/device-files", dict(action=action, workspace=workspace, **body), status=status)
                if status == 200:
                    require(result.get("folderProtocol") == 1, "Expected the folder-only protocol")
                    require(not result.get("systemProbe"), "Registration or folder selection started monitoring")
                pipe.send(result.get("board"))


@contextmanager
def paired(server, label):
    # Pair inside the child. No device bearer token leaves its process.
    context = multiprocessing.get_context("spawn")
    parent, child = context.Pipe()
    process = context.Process(target=client, args=(server.port, label, child))
    process.start()
    child.close()

    def receive():
        require(parent.poll(15), "Client response timed out")
        return parent.recv()

    def call(action, status=200, **body):
        parent.send((action, body, status))
        return receive()

    try:
        parent.send(server.invite())
        device, workspace = receive()
        yield device, workspace, call
    finally:
        if process.is_alive():
            try:
                parent.send(None)
            except BrokenPipeError:
                pass
        parent.close()
        process.join(5)
        if process.is_alive():
            process.terminate()
            process.join()


def stage_helper(server, root):
    """Use the app bundle layout without installing or starting a launch agent."""
    contents = root / "Aides.app/Contents"
    (contents / "Helpers").mkdir(parents=True)
    (contents / "Helpers/AidesServer").symlink_to(server.binary)
    helper = contents / "Resources/aides-service"
    helper.parent.mkdir()
    shutil.copyfile(Path(__file__).parent / "macos/aides-service", helper)
    helper.chmod(0o700)
    server.data = root / "Application Support/Aides"
    server.environment.update(AIDES_DATA_DIR=str(server.data), AIDES_SERVICE_TEST_ROOT=str(root),
                              AIDES_SERVICE_LABEL="org.typogalaxy.aides.server.tests." + uuid.uuid4().hex)
    actual = subprocess.check_output([str(helper), "workspace-location"], env=server.environment,
                                     text=True, timeout=10).strip()
    require(actual == str(server.data), "Helper did not select the isolated workspace")
    return helper


def profile(board, device):
    row, = [p for p in board["profiles"] if p["id"] == device]
    require(not {"enabled", "systemGrant", "access"}.intersection(row), "Legacy permission state returned")
    require(row["samplingID"] != row["folderRevision"], "Resource generations must be independent")
    return row


def folder(target, workspace, revision):
    return dict(id=str(uuid.uuid4()).upper(), version=revision, workspace=workspace, device=target,
                label="Fixture", listing=[], offset=0, more=False)


def publish(requester, provider, target, workspace, chat):
    initial = profile(requester("poll"), target)
    request = dict(action="requestFolder", target=target, revision=initial["folderRevision"], chat=chat)
    pending = profile(requester("access", edit=request), target)
    require(pending["folderRequest"]["chat"] == chat and not pending.get("grant"), "Request granted access")
    requester("access", edit=request, status=409)
    cancel = dict(action="cancelFolder", target=target, revision=pending["folderRevision"])
    cleared = profile(provider("access", edit=cancel), target)
    require(not cleared.get("folderRequest") and not cleared.get("grant"), "Folder request still live")
    pending = profile(requester("access", edit=dict(request, revision=cleared["folderRevision"])), target)
    revision = pending["folderRevision"]
    grant = folder(target, workspace, revision)
    edit = dict(action="publishFolder", target=target, revision=revision, chat=chat, folder=grant)
    requester("access", edit=edit, status=403)
    real = profile(provider("access", edit=edit), target)
    require(real["grant"] == grant and not real.get("folderRequest"), "Incorrect folder after approval")
    require(real["samplingID"] == initial["samplingID"], "Folder changed monitoring identity")
    provider("access", edit=edit, status=409)
    return real


def exercise(server, helper):
    with ExitStack() as stack:
        target, workspace, a = stack.enter_context(paired(server, "Studio"))
        editor, second, b = stack.enter_context(paired(server, "Laptop"))
        admin, third, c = stack.enter_context(paired(server, "Laptop"))
        require(workspace == second == third and len({target, editor, admin}) == 3, "Pairing mismatch")
        def proof(device):
            return subprocess.check_output([str(helper), "desktop-proof", workspace, device],
                                           env=server.environment, text=True, timeout=10).strip()

        chat = a("chat")
        presence = dict(id=target, alias="", version=1, lastSeen="2025-01-01T00:00:00Z")
        forged = dict(presence, verifiedHost=True, samplingID=target, folderRevision=workspace,
                      folderRequest=dict(requester=editor, chat=chat, expires="2099-01-01T00:00:00Z"),
                      grant=folder(target, workspace, workspace))
        fallback = a("register", profile=forged)
        first = profile(fallback, target)
        require(not fallback.get("host") and not first["verifiedHost"],
                "An ordinary registration asserted a host role")
        require(first["samplingID"] != target and first["folderRevision"] != workspace and
                not first.get("grant") and not first.get("folderRequest"), "Registration forged device resources")
        require(profile(b("poll"), target) == first, "Paired devices disagree on presence")
        contender = proof(editor)
        local = proof(target)
        peer = dict(presence, id=editor)
        b("register", profile=peer, localProof=local, status=403)
        board = a("register", profile=presence, localProof=local, conditionalHostProof=True)
        require(board["host"] == target and profile(board, target)["verifiedHost"], "Host identity was not verified")
        a("register", profile=presence, localProof=local, status=403)
        b("register", profile=peer, localProof=contender, conditionalHostProof=True, status=409)
        require(c("poll")["host"] == target and b("poll")["accessSequence"] == board["accessSequence"],
                "Host role diverged across devices")
        other = profile(b("register", profile=peer), editor)
        require(other["samplingID"] != first["samplingID"] and not other.get("grant"), "Shared device identity")
        for action in ("monitorOn", "monitorOff", "filesOn", "filesOff"):
            b("access", edit=dict(action=action, target=target, revision=first["folderRevision"]), status=400)
        require(profile(c("poll"), target) == profile(board, target), "Retired action changed a profile")

        host_folder = publish(b, a, target, workspace, chat)
        peer_folder = publish(a, b, editor, workspace, chat)
        for enabled in (False, True):
            legacy = dict(presence, enabled=enabled, systemGrant=editor, grant=forged["grant"])
            stale = profile(a("register", accessVersion=1, profile=legacy), target)
            require(stale["grant"] == host_folder["grant"] and stale["samplingID"] == first["samplingID"] and
                    stale["folderRevision"] == host_folder["folderRevision"], "Legacy heartbeat changed resources")
        clear = dict(action="clearFolder", target=target, revision=host_folder["folderRevision"])
        cleared = c("access", edit=clear)
        require(not profile(cleared, target).get("grant") and profile(cleared, editor) == peer_folder,
                "Clearing one folder affected another device")
        c("access", edit=clear, status=409)
        stale = profile(a("register", profile=host_folder), target)
        require(not stale.get("grant") and stale["samplingID"] == first["samplingID"], "Revived cleared grant")
        request = dict(action="requestFolder", target=target, revision=stale["folderRevision"], chat=chat)
        pending = profile(b("access", edit=request), target)
        c("revoke", id=editor)
        b("poll", status=401)
        current = profile(a("poll"), target)
        require(not current.get("folderRequest") and current["folderRevision"] != pending["folderRevision"] and
                current["samplingID"] == first["samplingID"], "Unpair left a stale request or changed sampling")
        a("access", edit=dict(action="publishFolder", target=target, chat=chat, revision=pending["folderRevision"],
                             folder=folder(target, workspace, pending["folderRevision"])), status=409)
        c("revoke", id=target)
        c("access", edit=dict(request, revision=current["folderRevision"]), status=409)
        require(not c("poll")["profiles"], "Stale target invalidated the administrator")
        a("poll", status=401)
        fresh, same, replacement = stack.enter_context(paired(server, "Laptop"))
        require(same == workspace and fresh != editor, "Unexpected replacement identity")
        new = profile(replacement("register", profile=dict(peer_folder, id=fresh)), fresh)
        require(new["samplingID"] != other["samplingID"] and not new.get("grant"), "Re-pair inherited resources")
        print("PASS paired device proof, removed switch rejection, bilateral folder selection, clear, revoke and re-pair")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-device-access-", dir="/private/tmp") as root:
        instance = Server(args.binary.resolve(), Path(root))
        helper = stage_helper(instance, Path(root))
        try:
            instance.start()
            exercise(instance, helper)
        finally:
            instance.stop()
