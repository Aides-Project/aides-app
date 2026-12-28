#!/usr/bin/env python3
"""Try a prior unmodified host against a new synthetic workspace."""
import argparse
import json
import runpy
import sqlite3
import tempfile
import uuid
from pathlib import Path

tools = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (tools[key] for key in ("Client", "IsolatedServer", "require"))


def payload(folder):
    with sqlite3.connect((folder / "aides.sqlite3").as_uri() + "?mode=ro", uri=True) as connection:
        return json.loads(connection.execute("SELECT payload FROM state WHERE id = 1").fetchone()[0])


def exercise(server, legacy):
    current = server.binary
    invitation = server.invite()
    owner = server.start().post("/pair", dict(code=invitation, name="Synthetic owner"))
    client = Client(server.port, owner["token"])
    initial = client.request("GET", "/home")
    workspace = initial["workspaceID"]
    server.stop()
    untouched = payload(server.data)
    require("homeAgent" not in untouched and untouched["schemaVersion"] == 8, "Reading Home upgraded a blank workspace")
    server.binary = legacy
    server.start()
    client.state()
    server.stop()
    print("PASS untouched schema 8 workspace opened by prior host")
    server.binary = current
    server.start()
    result = client.post("/home/action", dict(workspaceID=workspace, action="ask", question="Any tasks?",
                                               language="en", conversationID=str(uuid.uuid4())))
    client.post("/home/action", dict(workspaceID=workspace, action="settings",
                                      settings=dict(result["settings"], enabled=False)))
    server.stop()
    before = payload(server.data)
    server.binary = legacy
    try:
        server.start()
        client.state()
        denied = False
    except tools["SmokeFailure"] as error:
        require("Update Aides" in str(error), "Prior host failed without an upgrade notice")
        denied = True
    finally:
        server.stop()
    after = payload(server.data)
    print(f"Schema {before['schemaVersion']}, legacy host blocked {denied}, "
          f"Home retained {'homeAgent' in after}, unchanged {before == after}")
    server.binary = current
    server.start()
    restored = client.request("GET", "/home")
    require(denied and before == after and not restored["settings"]["enabled"],
            "The old host could discard the Home opt-out")
    shown = client.post("/home/action", dict(workspaceID=workspace, action="settings",
                                             settings=dict(restored["settings"], enabled=True)))
    require(shown["conversations"] == result["conversations"], "Lost Home history")
    print("PASS preserved Home opt-out, private history and pairing across an attempted downgrade")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("legacy", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aides-home-downgrade-") as directory:
        test = Server(args.server.resolve(strict=True), Path(directory))
        test.command_prefix = ["/usr/bin/sandbox-exec", "-p",
                               '(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))']
        try:
            exercise(test, args.legacy.resolve(strict=True))
        finally:
            test.stop()
