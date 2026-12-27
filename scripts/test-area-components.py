#!/usr/bin/env python3
"""Isolated App Server. Defaults to the live read-only registry; --offline uses only a pinned debug fixture."""
import argparse
import base64
import hashlib
import os
from pathlib import Path
import runpy
import tempfile
import uuid

fixtures = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server, require = (fixtures[key] for key in ("Client", "IsolatedServer", "require"))
route = "/components/manage"


def uid():
    return str(uuid.uuid4()).upper()


def exercise(server, release, offline=False):
    if release or offline:
        # Even this DEBUG-only fixture opt-in must have no effect in a release binary.
        server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data.resolve())
    anonymous = server.start()
    owner, peer = [Client(server.port, anonymous.post("/pair", {"code": server.invite(), "name": label})["token"])
                   for label in ("Desktop", "Laptop")]

    def call(action, client=owner, status=200, **fields):
        return client.request("POST", route, dict(action=action, **fields), status=status, timeout=60)

    def change(action, status=200, **fields):
        return call(action, revision=call("revision")["revision"], status=status, **fields)

    workspace = call("catalog")["workspaceID"]
    capabilities = {"apple": 1}
    if offline:
        archive = (Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip").read_bytes()
        center = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
        require(hashlib.sha256(archive).hexdigest() == center["archive_hash"], "Calendar fixture digest changed")
        receipt = change("install", zip=base64.b64encode(archive).decode())
        print("OFFLINE pinned Calendar 1.3; skips registry, production installation and update checks")
    else:
        token = uid()
        for request in [dict(zip=base64.b64encode(b"test").decode()), dict(repository="Community/fork"),
                        dict(token=token), dict(url="https://example.org/file.zip")]:
            change("install", status=403, **request)
        owner.post("/context/components", {"revision": call("revision")["revision"],
                                          "change": {"install": {"_0": token}}}, status=403)
        require(not call("catalog")["installations"], "Unexpected package")
        print("PASS rejected repository, ZIP, URL, staged and legacy installation requests")

        index = call("index", hostCapabilities=capabilities)
        entry = next(row for row in index["entries"] if row["id"] == "calendar")
        require(not index.get("cached") and index["selections"]["calendar"]["status"] == "installable",
                "Expected a verified current Calendar release")
        receipt = change("install", delivery="registry", catalogEntry=entry, workspaceID=workspace,
                         registryVersion=index["registryVersion"], hostCapabilities=capabilities,
                         catalogRevision=index["catalogRevision"], deviceID=index["deviceID"])
    installation = receipt["installation"]
    item = call("catalog", localeCapability=3, hostCapabilities=capabilities)["installations"][0]
    presentation = item["presentations"].get("view.calendar")
    dataset_schema = next(row for row in item["connectors"]["calendar"]["datasets"] if row["id"] == "calendar")
    events = next(row for row in dataset_schema["collections"] if row["id"] == "events")
    proposal = dict(date="2030-04-01", title="Outline")
    if "timeZone" in events["schema"]["properties"]:
        proposal.update(time="10:00", timeZone="Europe/London")
    require(not item["memberAreas"] and not item["bindingCount"], "Install granted access")
    if not offline:
        require(item["official"], "Unexpected installation source")
        print("PASS signed Calendar install without an Area", entry["version"], "catalog", index["catalogRevision"])

        require(item["updatePolicy"] == "auto" and call("revision", client=peer)["backgroundUpdates"],
                "Missing default automatic policy or background checks")
        call("updates", workspaceID=uid(), fresh=True, status=409)
        call("updates", workspaceID=workspace, fresh=True, cachedOnly=True, status=409)
        checked = call("updates", client=peer, workspaceID=workspace, fresh=True)
        require(checked["backgroundUpdates"] and checked["workspaceID"] == workspace and len(checked["updates"]) == 1,
                "Check response does not match workspace")
        row = checked["updates"][0]
        require(row["installation"] == installation and row["status"] == "current" and row["name"]
                and row["version"] == entry["version"] and row["digest"] == entry["digest"],
                "Current component result did not match signed metadata")
        require(not call("updates", workspaceID=workspace, cachedOnly=True)["updates"], "Unexpected notification")
        print("PASS workspace-scoped fresh and passive component checks on two clients")

    a, b = uid(), uid()
    for area, name in [(a, "Study"), (b, "Planning")]:
        owner.post("/areas", dict(id=area, name=name, icon="book"))

    def membership(area, action="join", status=200):
        change(action, area=area, workspaceID=workspace, installation=installation,
               generation=receipt["generation"], status=status)

    def toggle_view(row, enabled, client):
        payload = {key: row[key] for key in ("area", "entry", "kind", "installation", "id", "version", "connector")}
        change("bind", client=client, hostCapabilities=capabilities, binding=dict(payload, enabled=enabled))
        after = call("catalog", area=a)
        result = next(item for item in after["bindings"] if item["id"] == row["id"])
        require(result["version"] == row["version"] + 1 and
                result["configuredEnabled"] == result["enabled"] == enabled, "Feature transition was not saved")
        return result

    def configure(area, kind, entry, status=200, **fields):
        change("bind", status=status, hostCapabilities=capabilities,
               binding=dict(installation=installation, area=area, kind=kind, entry=entry, **fields))
        if status == 200:
            return call("catalog", area=area)["bindings"][-1]

    def page(row):
        fields = dict(area=row["area"], version=row["version"], binding=row["id"], hostCapabilities=capabilities)
        if presentation is not None:
            fields["presentationVersion"] = presentation
        return fields

    def read(row):
        return call("invoke", client=peer, **page(row), requestID=uid(), readOnly=True, operation="list", input={})["data"]

    configure(a, "skill", "agenda", status=403)
    pages = {}
    for area in [a, b]:
        membership(area)
        membership(area)
        require(not call("catalog", area=area)["bindings"], "Joining silently created bindings")
        change("createDataset", area=area, installation=installation, entry="calendar", name="Example")
        dataset = call("catalog", area=area)["datasets"][0]["id"]
        source = configure(area, "connector", "calendar", operations=["list", "commit"], dataset=dataset)
        pages[area] = configure(area, "view", "calendar", connector=source["id"])
        configure(area, "skill", "agenda", enabled=False)
        request = page(pages[area])
        if item.get("hostRequirements", {}).get("apple"):
            call("page", status=400, **dict(request, hostCapabilities={}))
        definition = call("page", **request)["page"]
        require(any(node["type"] == "calendar" for node in definition["layout"]) and read(pages[area])["total"] == 0,
                "Calendar page did not supply fresh view data")
    require(set(call("catalog")["installations"][0]["memberAreas"]) == {a, b}, "Missing membership")
    print("PASS two paired clients, two Areas, explicit membership, scoped dataset, live page and data source")

    def propose(key):
        return call("invoke", **page(pages[a]), requestID=uid(), readOnly=False, operation="commit",
                    input=dict(records=[dict(proposal, id=key)], revision=read(pages[a])["revision"]))["approval"]

    first = propose("saved")
    call("approve", **page(pages[a]), approval=first, allow=True)
    pending = propose("pending")
    before = call("catalog", area=a)
    require(before["componentsAlwaysOn"] == 1 and before["areaEnabled"] and "componentPause" not in before,
            "Host still advertises old switches")
    for action in ("componentEnabled", "areaEnabled"):
        fields = dict(area=a, workspaceID=workspace)
        if action == "componentEnabled":
            fields.update(installation=installation, generation=receipt["generation"])
        for client in (owner, peer):
            for enabled in (False, True):
                result = call(action, client=client, revision=before["revision"], status=409, **fields, enabled=enabled)
                require("update" in result["reason"].lower(), "Missing retirement guidance")
    after = call("catalog", client=peer, area=a)
    require(all(before[key] == after[key] for key in ("revision", "bindings", "widgetRevision", "datasets")),
            "Rejected writes changed the Area")
    print("PASS 8 retired requests returned 409 without invalidating revision", before["revision"])
    old = pages[a]
    disabled = toggle_view(old, False, peer)
    server.stop()
    server.start()
    current = call("catalog", client=peer, area=a)
    require(current["areaEnabled"] and len(current["bindings"]) == 3 and
            [row["kind"] for row in current["bindings"] if row["enabled"]] == ["connector"],
            "Restart lost a feature choice or changed an independent grant")
    call("page", status=403, **page(disabled))
    call("approve", status=403, **page(old), approval=pending, allow=True)
    require(read(pages[b])["total"] == 0, "Other Area changed")
    pages[a] = toggle_view(disabled, True, owner)
    call("page", status=403, **page(old))
    call("approve", status=409, **page(pages[a]), approval=pending, allow=True)
    rows = call("catalog", area=a)["bindings"]
    require(read(pages[a])["total"] == 1 and not next(row for row in rows if row["kind"] == "skill")["enabled"],
            "Reopening one view changed data or resurrected a grant")
    membership(a, "leave")
    membership(a)
    result = call("catalog", area=a)
    require(not result["bindings"] and result["datasets"] and read(pages[b])["total"] == 0,
            "Removal damaged another Area or restored permissions")
    retained = call("export", dataset=result["datasets"][0]["id"])["data"]["records"]["events"]
    require(len(retained) == 1 and retained[0]["id"] == "saved" and
            all(retained[0][key] == value for key, value in proposal.items()), "Event changed after removal")
    print("PASS approval revocation, stale page, restart, view off/on, independent Area, removal and retained event")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--offline", action="store_true", help="Debug only, requires AIDES_PILOT_PACKS")
    modes.add_argument("--release", action="store_true", help="Verify release build ignores debug import opt-in")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        server = Server(args.binary.resolve(), Path(folder))
        try:
            exercise(server, args.release, args.offline)
        finally:
            server.stop()
