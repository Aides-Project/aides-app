#!/usr/bin/env python3
"""Keep an authenticated desktop alive through a workspace upgrade to schema 8.

Use PREVIOUS_PRODUCTS CURRENT_PRODUCTS SIGNED_MIRROR for a real two-build
test. With --synthetic VERSION CURRENT_PRODUCTS SIGNED_MIRROR both clients
are current and only the on-disk input is projected to the older schema.
The signed mirror is produced by test-signed-oauth.sh.
No existing application profile, login, certificate or database is used.
"""
import argparse
from contextlib import closing, ExitStack
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tempfile
import uuid

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))
CURRENT = 8
LEGACY = (3, 4, 5, 6)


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


def synthetic_input(workspace, version):
    """Project only this test's stopped, newly created, single-grant workspace."""
    before, backup = snapshot(workspace)
    state = json.loads(before)
    assert state["schemaVersion"] == CURRENT and backup is None
    assert not state.get("handoffs") and not state["runs"] and not state["app"]["threads"]
    if version < 6:
        state.pop("workspaceSourceKey", None)
        state.pop("handoffs", None)
    assert state["components"].pop("pauseMigrationVersion") == 1
    for field in ("memberEpochs", "pauseMigrationNotices"):
        assert not state["components"].pop(field, None)
    if version == 3:
        del state["accounts"]
        assert not state.pop("accountRetirements", None)
    state["schemaVersion"] = version
    payload = json.dumps(state, separators=(",", ":")).encode()
    with closing(sqlite3.connect(workspace / "aides.sqlite3")) as db, db:
        update = db.execute("UPDATE state SET payload=? WHERE id=1", (payload,))
        assert update.rowcount == 1
    assert snapshot(workspace) == (payload, None)
    return payload


def reject_future_schema(products, workspace):
    """Check the current binary's version guard on a disposable database copy."""
    copy = workspace.with_name("future")
    copy.mkdir()
    uri = (workspace / "aides.sqlite3").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as source, \
            closing(sqlite3.connect(copy / "aides.sqlite3")) as db, db:
        source.backup(db)
        state = json.loads(db.execute("SELECT payload FROM state WHERE id=1").fetchone()[0])
        assert state["schemaVersion"] == CURRENT and inspect(products, copy) == 0
        state["schemaVersion"] = 10  # 9 includes project edit tombstones.
        db.execute("UPDATE state SET payload=? WHERE id=1", (json.dumps(state).encode(),))
    future = snapshot(copy)
    assert inspect(products, copy) == 1 and snapshot(copy) == future
    print("PASS current binary rejects synthetic future schema without changing state or backup")


def exercise(root, old, new, mirror, synthetic=None):
    workspace = root / "workspace"
    with helpers["issuer"](root) as port, ExitStack() as stack:
        host_stack = stack.enter_context(ExitStack())

        def start(products):
            return host_stack.enter_context(helpers["signed_host"](products, root, port, mirror))

        first, pipe = start(old)
        proxy = stack.enter_context(helpers["https_proxy"](root, first["port"]))
        b = stack.enter_context(helpers["desktop"](old, root, proxy))
        b.pair(helpers["invite"](pipe), "Synthetic input desktop" if synthetic else "Previous desktop")
        package = first["installation"]
        account = b.ask("signIn", port=port)
        request = helpers["bind_and_read"](b, account, package)
        helpers["audit"](root, proxy, first, {account: b.id})
        vault = workspace / "credentials/host-accounts"
        envelopes = {entry.name: entry.read_bytes() for entry in vault.iterdir()}
        assert len(envelopes) == 1
        host_stack.close()
        assert inspect(old, workspace) == 0
        before = synthetic_input(workspace, synthetic) if synthetic else snapshot(workspace)[0]
        version = json.loads(before)["schemaVersion"]
        assert version in LEGACY
        print(f"Testing schema {version} -> {CURRENT} with",
              "synthetic legacy state and current binaries" if synthetic else "two generations of binaries")
        host, pipe = start(new)
        assert all(first[key] == host[key] for key in ["owner", "workspace", "installation"])
        proxy.upstream = host["port"]
        c = stack.enter_context(helpers["desktop"](new, root, proxy))
        c.pair(helpers["invite"](pipe), "Current desktop")
        assert len({b.pid, c.pid, host["pid"]}) == 3
        helpers["converge"]([b, c], account)
        current, backup = snapshot(workspace)
        # The pre-v6 row upgrader rotates a backup. Permission changes alone
        # leave that backup untouched, just like project access revocation.
        assert json.loads(current)["schemaVersion"] == CURRENT
        assert json.loads(current)["components"]["pauseMigrationVersion"] == 1
        assert backup == (before if version < 6 else None)
        assert envelopes == {entry.name: entry.read_bytes() for entry in vault.iterdir()}
        helpers["cross_device_review"](b, c, request)
        identity, = c.manage("accounts")["accounts"]
        link, = identity["connections"]
        assert link["id"] == account and link["status"] == "active" and link["canReauthorize"]
        assert len(link["bindings"]) == 1
        print(f"PASS schema {version} grant, workspace, installation, vault and binding survive host upgrade")

        ticket = b.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        page = {key: request[key] for key in ["area", "binding", "version", "presentationVersion"]}
        c.manage("pauseAccount", account=identity["id"], paused=True, revision=c.revision())
        host_stack.close()
        paused = snapshot(workspace)
        assert paused[1] == backup and inspect(new, workspace) == 0
        if synthetic:
            reject_future_schema(new, workspace)
        else:
            assert inspect(old, workspace) == 1
            print("PASS older binary rejects upgraded workspace")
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
        print("PASS pause survives restart, stale requests denied, fresh request after resume")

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
    if not __debug__:
        raise SystemExit("Assertions must be enabled.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--synthetic", type=int, choices=LEGACY)
    parser.add_argument("previous", nargs="?", type=Path)
    parser.add_argument("current", type=Path)
    parser.add_argument("mirror", type=Path)
    args = parser.parse_args()
    if bool(args.synthetic) == bool(args.previous):
        parser.error("Supply either previous products or --synthetic VERSION.")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-upgrade-oauth-") as tmp:
        exercise(Path(tmp).resolve(), (args.previous or args.current).resolve(),
                 args.current.resolve(), args.mirror.resolve(), args.synthetic)
