#!/usr/bin/env python3
"""Live read-only registry check. All writes go to an isolated local App Server."""
import argparse
import base64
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


def exercise(server, release):
    if release:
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
    token = uid()
    for request in [dict(zip=base64.b64encode(b"test").decode()), dict(repository="Community/fork"),
                    dict(token=token), dict(url="https://example.org/file.zip")]:
        change("install", status=403, **request)
    owner.post("/context/components", {"revision": call("revision")["revision"],
                                      "change": {"install": {"_0": token}}}, status=403)
    require(not call("catalog")["installations"], "Unexpected package")
    print("PASS rejected repository, ZIP, URL, staged and legacy installation requests")

    index = call("index")
    entry = next(row for row in index["entries"] if row["id"] == "calendar")
    require(not index.get("cached") and index["selections"]["calendar"]["status"] == "installable",
            "Expected a verified current Calendar release")
    receipt = change("install", delivery="registry", catalogEntry=entry, workspaceID=workspace,
                     catalogRevision=index["catalogRevision"], deviceID=index["deviceID"])
    installation = receipt["installation"]
    item = call("catalog")["installations"][0]
    require(item["official"] and not item["memberAreas"] and not item["bindingCount"], "Install granted access")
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

    def toggle(active):
        change("areaEnabled", area=a, workspaceID=workspace, enabled=active)

    def configure(area, kind, entry, status=200, **fields):
        change("bind", status=status, binding=dict(installation=installation, area=area, kind=kind, entry=entry, **fields))
        if status == 200:
            return call("catalog", area=area)["bindings"][-1]

    def page(row):
        return dict(area=row["area"], version=row["version"], binding=row["id"])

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
        definition = call("page", **page(pages[area]))["page"]
        require(definition["layout"][0]["type"] == "calendar" and read(pages[area])["total"] == 0,
                "Calendar page did not supply fresh view data")
    require(set(call("catalog")["installations"][0]["memberAreas"]) == {a, b}, "Missing membership")
    print("PASS two paired clients, two Areas, explicit membership, scoped dataset, live page and data source")

    def propose(key):
        proposal = dict(id=key, date="2030-04-01", title="Outline")
        return call("invoke", **page(pages[a]), requestID=uid(), readOnly=False, operation="commit",
                    input=dict(records=[proposal], revision=read(pages[a])["revision"]))["approval"]

    first = propose("saved")
    call("approve", **page(pages[a]), approval=first, allow=True)
    pending = propose("pending")
    toggle(False)
    server.stop()
    server.start()
    paused = call("catalog", client=peer, area=a)
    require(not paused["areaEnabled"] and len(paused["bindings"]) == 3 and
            all(not row["enabled"] for row in paused["bindings"]), "Pause lost after restart")
    call("page", status=403, **page(pages[a]))
    call("approve", status=403, **page(pages[a]), approval=pending, allow=True)
    require(read(pages[b])["total"] == 0, "Other Area changed")
    configure(a, "connector", "calendar", status=403)
    toggle(True)
    old = pages[a]
    call("page", status=403, **page(old))
    rows = call("catalog", area=a)["bindings"]
    pages[a] = next(row for row in rows if row["kind"] == "view")
    call("approve", status=409, **page(pages[a]), approval=pending, allow=True)
    require(read(pages[a])["total"] == 1 and not next(row for row in rows if row["kind"] == "skill")["enabled"],
            "Resume changed data or resurrected a grant")
    membership(a, "leave")
    membership(a)
    result = call("catalog", area=a)
    require(not result["bindings"] and result["datasets"] and read(pages[b])["total"] == 0,
            "Removal damaged another Area or restored permissions")
    require(call("export", dataset=result["datasets"][0]["id"])["data"]["records"]["events"][0]["id"] == "saved",
            "Event lost after removal")
    print("PASS approval revocation, stale page, restart, resume, independent Area, removal and retained event")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--release", action="store_true", help="Verify release build ignores debug import opt-in")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        server = Server(args.binary.resolve(), Path(folder))
        try:
            exercise(server, args.release)
        finally:
            server.stop()
