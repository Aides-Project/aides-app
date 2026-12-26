#!/usr/bin/env python3
"""Local owner bootstrap and recovery, with a throwaway server and no LaunchAgent."""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

tools = runpy.run_path(str(Path(__file__).with_name("test-device-access.py")))
Client, Server, stage, require = (tools[key] for key in ("Client", "Server", "stage_helper", "require"))


def exercise(server, helper):
    def command(action, *args, rejected=False):
        result = subprocess.run([helper, action, server.data, *args], env=server.environment,
                                text=True, capture_output=True, timeout=15)
        require((result.returncode != 0) == rejected, f"Unexpected status for {action}: {result.stderr[-300:]}")
        return result.stdout.strip()

    def pair(code, name):
        result = Client(server.port).post("/pair", dict(code=code, name=name))
        return result["deviceID"], Client(server.port, result["token"])

    created = json.loads(command("initialize-local"))
    fields = ["id", "volume", "directory", "database", "volumeUUID"]
    proof = ":".join(str(created[key]) for key in fields if key in created)
    require(not command("initialize-local"), "Repeated creation unexpectedly returned identity")
    server.start()
    require(json.loads(command("workspace-identity", "inspect")) == created, "Workspace changed at startup")
    command("invite-local", "stale", rejected=True)
    first_code = command("invite-local", proof)
    first, a = pair(first_code, "Studio")
    Client(server.port).post("/pair", dict(code=first_code, name="Replay"), status=403)
    second, b = pair(a.post("/pair/invites", {})["code"], "Laptop")
    third, c = pair(b.post("/pair/invites", {})["code"], "Laptop")
    pending = a.post("/pair/invites", {})["code"]
    require(len({first, second, third}) == 3, "Same-name devices were aliased")
    print("PASS first setup, single use, proof validation and three independent identities")
    b.request("DELETE", "/devices/" + first)
    for _ in range(3):
        a.request("GET", "/sync/bootstrap", status=401)
        require(not command("initialize-local"), "Revocation was mistaken for first use")
        require(len(c.state()["devices"]) == 2, "Retry changed the device count")
    c.request("DELETE", "/devices/" + second)
    c.request("DELETE", "/devices/" + third)
    server.stop()
    server.start()
    for client in (a, b, c):
        client.request("GET", "/state", status=401)
        client.post("/pair/invites", {}, status=401)
    Client(server.port).post("/pair", dict(code=pending, name="Pending"), status=403)
    require(not command("initialize-local"), "Zero devices was mistaken for first use")
    print("PASS revoke local and remote, repeat bootstrap, remove last device, restart and reject stale credentials")
    replacement, recovered = pair(command("invite-local", proof), "Studio")
    require(replacement not in {first, second, third}, "Recovery reused an old identity")
    require(recovered.request("GET", "/sync/bootstrap")["cursor"]["workspaceID"] == created["id"],
            "Recovery changed the workspace")
    require([device["id"] for device in recovered.state()["devices"]] == [replacement], "Unexpected pairing")
    print("PASS explicit owner recovery on the same database with one new identity")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-owner-test-", dir="/private/tmp") as root:
        instance = Server(args.binary.resolve(), Path(root))
        try:
            exercise(instance, stage(instance, Path(root)))
        finally:
            instance.stop()
