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
            else:
                result = api.post("/device-files", dict(action=action, workspace=workspace, **body), status=status)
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


def exercise(server, helper):
    with ExitStack() as stack:
        target, workspace, a = stack.enter_context(paired(server, "Studio"))
        editor, second, b = stack.enter_context(paired(server, "Laptop"))
        admin, third, c = stack.enter_context(paired(server, "Laptop"))
        require(workspace == second == third and len({target, editor, admin}) == 3, "Pairing mismatch")
        def proof(device):
            return subprocess.check_output([str(helper), "desktop-proof", workspace, device],
                                           env=server.environment, text=True, timeout=10).strip()

        profile = dict(id=target, alias="", enabled=False, version=1, lastSeen="2025-01-01T00:00:00Z")
        fallback = a("register", accessVersion=1, profile=dict(profile, verifiedHost=True))
        require(not fallback.get("host") and not fallback["profiles"][0]["verifiedHost"],
                "An ordinary registration asserted a host role")
        pending = b("poll")
        require(not pending.get("host") and not pending["profiles"][0]["enabled"], "Missing ordinary presence")
        contender = proof(editor)
        local = proof(target)
        b("register", accessVersion=1, profile=dict(profile, id=editor), localProof=local, status=403)
        board = a("register", accessVersion=1, profile=profile, localProof=local, conditionalHostProof=True)
        require(board["host"] == target and board["profiles"][0]["verifiedHost"], "Host identity was not verified")
        a("register", accessVersion=1, profile=profile, localProof=local, status=403)
        b("register", accessVersion=1, profile=dict(profile, id=editor), localProof=contender,
          conditionalHostProof=True, status=409)
        require(c("poll")["host"] == target and b("poll")["accessSequence"] == board["accessSequence"],
                "Host role diverged across devices")
        old = board["profiles"][0]["access"]
        edit = dict(action="monitorOn", target=target, revision=old["monitorVersion"])
        enabled = b("access", edit=edit)["profiles"][0]
        require(enabled["access"]["monitorEditor"] == editor and enabled["systemGrant"], "Wrong grant")
        c("access", edit=edit, status=409)
        files = c("access", edit=dict(action="filesOn", target=target, revision=old["fileVersion"]))
        require(files["profiles"][0]["enabled"] and files["profiles"][0].get("grant") is None,
                "File switch must not create a folder grant")
        c("revoke", id=editor)
        b("poll", status=401)
        require(a("poll")["profiles"][0]["systemGrant"] == enabled["systemGrant"], "Grant changed with editor")
        off = c("access", edit=dict(action="monitorOff", target=target, revision=enabled["access"]["monitorVersion"]))
        require(off["profiles"][0].get("systemGrant") is None, "Monitor revocation failed")
        stale = a("register", accessVersion=1, profile=dict(profile, systemGrant=enabled["systemGrant"]))
        require(stale["profiles"][0].get("systemGrant") is None and stale["profiles"][0]["enabled"],
                "Stale heartbeat overwrote a decision")
        c("revoke", id=target)
        c("access", edit=edit, status=409)
        require(not c("poll")["profiles"], "Stale target invalidated the administrator")
        a("poll", status=401)
        print("PASS three paired processes: host proof, enable, stale conflict, revoke, independent file authority")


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
