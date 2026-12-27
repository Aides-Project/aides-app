#!/usr/bin/env python3
"""Upgrade the same isolated workspace from a real pre-retirement debug binary.

AIDES_PILOT_PACKS=/fixtures python3 -I scripts/test-component-pause-upgrade.py OLD_SERVER NEW_SERVER
Takes up to two minutes. Uses only the pinned Calendar archive and synthetic records.
"""
import base64
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import time

fixture = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
center = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
binding, uid, page = (center[name] for name in ("binding", "uid", "page"))


def call(peer, action, status=200, **args):
    return peer.request("POST", "/components/manage", dict(action=action, **args), status=status, timeout=30)


def edit(peer, action, **args):
    return call(peer, action, revision=call(peer, "revision")["revision"], **args)


def activate(peer, scope, **intent):
    review = dict(scope, revision=call(peer, "revision")["revision"], version="1.3.0",
                  activationVersion=1, intent=intent, hostCapabilities={}, presentationVersions=[4])
    plan = call(peer, "activationPreview", **review)
    call(peer, "activate", **review, requestID=uid(), digest=plan["digest"])


def seed(host, peer, area, name):
    catalog = call(host, "catalog", area=area)
    widget = binding(catalog, "widget")
    edit(peer, "widgetLayout", area=area, widgetRevision=catalog["widgetRevision"],
         items=[dict(id=widget["id"], version=widget["version"], size="medium", hidden=False, name=name)])
    view = page(binding(catalog, "view"))
    initial = call(host, "invoke", **view, requestID=uid(), readOnly=True, operation="list", input={})["data"]
    row = dict(id="sample", date="2030-04-01", title=name, time="09:15", timeZone="UTC")
    request = call(peer, "invoke", **view, requestID=uid(), readOnly=False, operation="commit",
                   input=dict(records=[row], revision=initial["revision"]))
    review = call(host, "approve", **view, approval=request["approval"], inspect=True)
    call(host, "approve", **view, approval=request["approval"], allow=True, reviewDigest=review["reviewDigest"])
    return binding(catalog, "connector")["id"]


def check_record(peer, name, catalog):
    dataset, = catalog["datasets"]
    record, = call(peer, "export", dataset=dataset["id"])["data"]["records"]["events"]
    assert record["title"] == name and record["id"] == "sample"


def check_downgrade(server, old_binary, workspace):
    def state():
        path = (server.data / "aides.sqlite3").as_uri() + "?mode=ro"
        with closing(sqlite3.connect(path, uri=True)) as database:
            return database.execute("SELECT payload FROM state WHERE id=1").fetchone()[0]

    server.stop()
    before = state()
    schema = json.loads(before)["schemaVersion"]
    assert schema in (8, 9)
    for binary, status in ((old_binary, 1), (server.binary, 0)):
        result = subprocess.run([str(binary), "workspace-identity", "inspect"], env=server.environment,
                                capture_output=True, timeout=10)
        assert result.returncode == status and state() == before
        if not status:
            assert json.loads(result.stdout)["id"] == workspace
    print("PASS schema", schema, "old inspect=1, updated inspect=0, stored payload unchanged", flush=True)


def exercise(server, new_binary):
    old_binary = server.binary
    archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
    assert hashlib.sha256(archive).hexdigest() == center["archive_hash"]
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    anonymous = server.start()
    credentials = [anonymous.post("/pair", dict(code=server.invite(), name=n)) for n in ("Host", "Peer")]
    host, peer = [fixture["Client"](server.port, entry["token"]) for entry in credentials]
    workspace = fixture["register_local_desktop"](server, host, credentials[0]["deviceID"])
    installation = edit(peer, "install", zip=base64.b64encode(archive).decode())
    areas = {name: uid() for name in ("area", "member", "overlap", "live")}
    sources = {}

    def scope(name):
        return dict(workspaceID=workspace, area=areas[name], installation=installation["installation"],
                    generation=installation["generation"])

    for name, area in areas.items():
        host.post("/areas", dict(id=area, name=name, icon="book"))
        activate(peer, scope(name))
        sources[name] = seed(host, peer, area, name)

    # Use a real minute boundary. A completed event in the untouched Area
    # establishes that the independent host scheduler actually ran.
    due = (int(time.time() + 15) // 60 + 1) * 60
    schedule = time.strftime("%H:%M", time.gmtime(due))
    for name, area in areas.items():
        edit(peer, "automate", workspaceID=workspace, expectedHost=credentials[0]["deviceID"],
             binding=sources[name], operation="list", trigger="schedule", schedule=schedule, timeZone="UTC",
             name=name, budget=3, input={})
        rule, = call(host, "catalog", area=area)["rules"]
        assert rule["enabled"] and rule["nextTrigger"] == due
        if name in ("member", "overlap"):
            edit(peer, "componentEnabled", **scope(name), enabled=False)
        if name in ("area", "overlap"):
            edit(host, "areaEnabled", workspaceID=workspace, area=area, enabled=False)

    old = {name: call(peer, "catalog", area=area) for name, area in areas.items()}
    for name, catalog in old.items():
        assert catalog["componentPause"] == 1 and catalog["areaEnabled"] == (name in ("member", "live"))
        assert (areas[name] in catalog["installations"][0]["pausedComponentAreas"]) == (name in ("member", "overlap"))
        rule, = catalog["rules"]
        assert rule["configuredEnabled"] and rule["spent"] == 0
        assert len(catalog["bindings"]) == 4 and all(row["configuredEnabled"] for row in catalog["bindings"])
        assert all(row["enabled"] == (name == "live") for row in catalog["bindings"])
        check_record(host, name, catalog)
    server.stop()
    print("legacy revision", old["live"]["revision"], "4 configured features and 1 scheduled rule per Area",
          "due in", round(due - time.time()), "seconds", flush=True)
    assert time.time() < due
    server.binary = new_binary
    server.start()
    new = {name: call(host, "catalog", area=area) for name, area in areas.items()}
    assert new["live"]["revision"] == old["live"]["revision"] + 1
    assert time.time() < due
    for name, catalog in new.items():
        assert catalog["areaEnabled"] and catalog["componentsAlwaysOn"] == 1 and "componentPause" not in catalog
        package, = catalog["installations"]
        assert package["pausedMemberAreas"] == package["pausedComponentAreas"] == []
        assert bool(package.get("pauseMigrationNotice")) == (name != "live")
        assert catalog["widgetRevision"] == old[name]["widgetRevision"]
        for kind in ("connector", "view", "widget", "skill"):
            row, prior = (binding(c, kind) for c in (catalog, old[name]))
            assert row["id"] == prior["id"] and row["version"] == prior["version"] + int(name != "live")
            assert row["enabled"] == row["configuredEnabled"] == (name == "live")
        assert binding(catalog, "widget")["widgetLayout"] == binding(old[name], "widget")["widgetLayout"]
        assert catalog["datasets"] == old[name]["datasets"]
        rule, = catalog["rules"]
        assert rule["enabled"] == rule["configuredEnabled"] == (name == "live")
        assert rule["id"] == old[name]["rules"][0]["id"] and rule["spent"] == 0
    print("upgraded revision", new["live"]["revision"], "3 × 4 off; 3 rules off; layouts retained", flush=True)
    # No writes or user actions after upgrading. Read the actual persisted
    # budgets and model calls, not the presence/absence of a UI button.
    time.sleep(max(0, due - time.time()))
    fixture["wait_for"](lambda: call(peer, "catalog", area=areas["live"])["rules"][0]["status"] == "completed",
                        "Control scheduler never ran", timeout=20)
    time.sleep(2)
    for attempt in range(2):
        if attempt:
            server.stop()
            server.start()
        for name, area in areas.items():
            current = call(peer, "catalog", area=area)
            assert current["revision"] == new[name]["revision"] + 1
            assert current["bindings"] == new[name]["bindings"]
            assert current["installations"][0].get("pauseMigrationNotice") == new[name]["installations"][0].get("pauseMigrationNotice")
            rule, = current["rules"]
            assert rule["spent"] == int(name == "live") and rule["modelCalls"] == 0
            if name == "live":
                assert rule["result"]["items"][0]["title"] == "live"
            else:
                assert "result" not in rule and rule == new[name]["rules"][0]
            check_record(host, name, current)
        print("restart", attempt, "revision", current["revision"],
              "affected runs=0 modelCalls=0; storage-only control runs=1; 4 records intact", flush=True)

    # A new review is required even for one operation. Leave the three
    # dependent features and the rule off; do not implicitly resume them.
    activate(peer, scope("overlap"), repair=True, enabled={"connector:calendar": True},
             operations={"calendar": ["list"]})
    current = call(host, "catalog", area=areas["overlap"])
    assert [b["kind"] for b in current["bindings"] if b["enabled"]] == ["connector"]
    assert binding(current, "connector")["operations"] == ["list"]
    rule, = current["rules"]
    assert not rule["configuredEnabled"] and rule["spent"] == 0
    edit(host, "pauseRule", rule=rule["id"], ruleVersion=rule["version"], enabled=True)
    rule, = call(peer, "catalog", area=areas["overlap"])["rules"]
    assert rule["enabled"] and rule["nextTrigger"] > time.time() and rule["spent"] == 0
    print("PASS explicit single-operation review, separate rule enable, future trigger only", flush=True)
    check_downgrade(server, old_binary, workspace)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("usage: python3 -I scripts/test-component-pause-upgrade.py OLD_SERVER NEW_SERVER")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-upgrade-") as folder:
        server = fixture["IsolatedServer"](Path(sys.argv[1]).resolve(), Path(folder))
        try:
            exercise(server, Path(sys.argv[2]).resolve())
        finally:
            server.stop()
