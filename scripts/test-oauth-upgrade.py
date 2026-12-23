#!/usr/bin/env python3
"""Keep an authenticated old desktop alive through a schema-3 to schema-4 host upgrade.

Run only with isolated debug products built from both generations of the
paired OAuth fixtures. The signed mirror is produced by test-signed-oauth.sh.
No existing application profile, login, certificate or database is used.
"""
from contextlib import closing, ExitStack
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import uuid

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))


def snapshot(workspace):
    uri = (workspace / "aides.sqlite3").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as db:
        state = db.execute("SELECT payload FROM state WHERE id=1").fetchone()[0]
        backup = None
        if db.execute("SELECT 1 FROM sqlite_master WHERE name='migration_backup'").fetchone():
            backup = db.execute("SELECT payload FROM migration_backup WHERE id=1").fetchone()[0]
        return state, backup


def inspect(products, workspace):
    env = dict(AIDES_DATA_DIR=str(workspace), HOME=str(workspace), TMPDIR=str(workspace))
    return subprocess.run([products / "AidesServer", "workspace-identity", "inspect"], env=env,
                          capture_output=True, timeout=20).returncode


def exercise(root, old, new, mirror):
    workspace = root / "workspace"
    with helpers["issuer"](root) as port, ExitStack() as stack:
        host_stack = stack.enter_context(ExitStack())

        def start(products):
            return host_stack.enter_context(helpers["signed_host"](products, root, port, mirror))

        first, pipe = start(old)
        proxy = stack.enter_context(helpers["https_proxy"](root, first["port"]))
        b = stack.enter_context(helpers["desktop"](old, root, proxy))
        b.pair(helpers["invite"](pipe), "Previous desktop")
        package = first["installation"]
        account = b.ask("signIn", port=port)
        request = helpers["bind_and_read"](b, account, package)
        helpers["audit"](root, proxy, first, {account: b.id})
        vault = workspace / "credentials/host-accounts"
        envelopes = {entry.name: entry.read_bytes() for entry in vault.iterdir()}
        assert len(envelopes) == 1
        host_stack.close()
        before, _ = snapshot(workspace)
        assert json.loads(before)["schemaVersion"] == 3 and inspect(old, workspace) == 0
        host, pipe = start(new)
        assert all(first[key] == host[key] for key in ["owner", "workspace", "installation"])
        proxy.upstream = host["port"]
        c = stack.enter_context(helpers["desktop"](new, root, proxy))
        c.pair(helpers["invite"](pipe), "Current desktop")
        assert len({b.pid, c.pid, host["pid"]}) == 3
        helpers["converge"]([b, c], account)
        current, backup = snapshot(workspace)
        assert json.loads(current)["schemaVersion"] == 4 and backup == before
        assert envelopes == {entry.name: entry.read_bytes() for entry in vault.iterdir()}
        helpers["cross_device_review"](b, c, request)
        identity, = c.manage("accounts")["accounts"]
        link, = identity["connections"]
        assert link["id"] == account and link["status"] == "active" and link["canReauthorize"]
        assert len(link["bindings"]) == 1
        print("PASS schema 3 grant, workspace, installation, vault and binding survive host upgrade")

        ticket = b.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        page = {key: request[key] for key in ["area", "binding", "version", "presentationVersion"]}
        c.manage("pauseAccount", account=identity["id"], paused=True, revision=c.revision())
        host_stack.close()
        paused = snapshot(workspace)
        assert paused[1] == before and inspect(old, workspace) == 1 and inspect(new, workspace) == 0
        assert snapshot(workspace) == paused
        host, _ = start(new)
        proxy.upstream = host["port"]
        helpers["converge"]([b, c], account)
        assert b.manage("accountStatus", connection=account, revision=b.revision())["status"] == "paused"
        b.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        c.manage("pauseAccount", account=identity["id"], paused=False, revision=c.revision())
        b.reject("approve", allow=True, approval=ticket["approval"], **page)
        catalog = b.manage("catalog", area=request["area"])
        binding = next(row for row in catalog["bindings"] if row["id"] == request["binding"])
        assert binding["version"] > request["version"]
        request["version"] = binding["version"]
        helpers["cross_device_review"](b, c, request)
        print("PASS paused workspace denies older host and stale desktop requests, fresh request after resume")

        # A new review opened on the old desktop must fail after revocation.
        ticket = b.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        page["version"] = request["version"]
        assert c.manage("disconnect", connection=account, revision=c.revision())["provider"] == "accepted"
        b.reject("approve", allow=True, approval=ticket["approval"], **page)
        b.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        helpers["converge"]([b, c])
        helpers["audit"](root, proxy, host, {})
        assert snapshot(workspace)[1] is None
        host_stack.close()
        host, _ = start(new)
        proxy.upstream = host["port"]
        helpers["converge"]([b, c])
        helpers["audit"](root, proxy, host, {})
        calls = (root / "issuer/calls").read_text().splitlines()
        assert calls == ["authorize", "exchange", "identity", "read", "read", "read", "revoke"]
        print("PASS disconnect cancels pending approval, retires migration backup and leaves no usable grant")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 4:
        raise SystemExit("usage: test-oauth-upgrade.py PREVIOUS_DEBUG_PRODUCTS DEBUG_PRODUCTS SIGNED_MIRROR")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-upgrade-oauth-") as tmp:
        exercise(Path(tmp).resolve(), *(Path(arg).resolve() for arg in sys.argv[1:]))
