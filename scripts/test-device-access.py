#!/usr/bin/env python3
"""Pair three independent client processes against one disposable loopback server."""

import argparse
from contextlib import ExitStack, contextmanager
import multiprocessing
from pathlib import Path
import runpy
import subprocess
import tempfile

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


def exercise(server):
    with ExitStack() as stack:
        target, workspace, a = stack.enter_context(paired(server, "Studio"))
        editor, second, b = stack.enter_context(paired(server, "Laptop"))
        admin, third, c = stack.enter_context(paired(server, "Laptop"))
        require(workspace == second == third and len({target, editor, admin}) == 3, "Pairing mismatch")
        proof = subprocess.check_output([str(server.binary), "desktop-proof", workspace, target],
                                        env=server.environment, text=True, timeout=10).strip()
        profile = dict(id=target, alias="", enabled=False, version=1, lastSeen="2025-01-01T00:00:00Z")
        board = a("register", accessVersion=1, profile=profile, localProof=proof)
        require(board["host"] == target, "Host identity was not verified")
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
    with tempfile.TemporaryDirectory(prefix="aides-device-access-") as root:
        instance = Server(args.binary.resolve(), Path(root))
        try:
            instance.start()
            exercise(instance)
        finally:
            instance.stop()
