#!/usr/bin/env python3
"""Exercise the legacy fixed-command ABI using a DEBUG import, not a registry installation."""
import argparse
import base64
import hashlib
import io
import http.client
import json
from pathlib import Path
import runpy
import tempfile
import uuid
import zipfile

smoke = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Server, Client, require = (smoke[k] for k in ("IsolatedServer", "Client", "require"))
route = "/components/manage"
# The two fixed commands are CLI operations. A page with a chat entry
# additionally requires the chatSummary wire ABI, including at bind time.
client_abi = {"hostCapabilities": {"chatSummary": 1}}


def uid():
    return str(uuid.uuid4()).upper()


def rejected(client, payload):
    conn = http.client.HTTPConnection("127.0.0.1", client.port, timeout=10)
    try:
        conn.request("POST", "/api/v1" + route, json.dumps(payload), {
            "Content-Type": "application/json", "Authorization": "Bearer " + client.token})
        response = conn.getresponse()
        require(response.status in (400, 403, 404, 409, 422), f"Expected refusal, got {response.status}")
        response.read()
    finally:
        conn.close()


def upgraded(package, version):
    """Change the declared version on a disposable copy using the canonical v1 ZIP profile."""
    class Member(zipfile.ZipInfo):
        def _encodeFilenameFlags(self):
            return self.filename.encode("utf-8"), 0x800

    value = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(package)) as old, zipfile.ZipFile(value, "w") as new:
        for name in sorted(old.namelist()):
            member = Member(name)
            member.external_attr = 0o100644 << 16
            data = old.read(name)
            if name == "component.json":
                manifest = json.loads(data)
                manifest["version"] = version
                data = json.dumps(manifest).encode()
            new.writestr(member, data)
    return base64.b64encode(value.getvalue()).decode()


def exercise(server, root, package):
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data.resolve())
    folder = root / "selected"
    folder.mkdir()
    for filename in ("A.txt", "Notes.md", ".hidden"):
        (folder / filename).write_text("private fixture")
    public = server.start()
    pairs = [public.post("/pair", {"code": server.invite(), "name": name})
             for name in ("Terminal host", "Terminal peer")]
    owner, peer = (Client(server.port, pair["token"]) for pair in pairs)
    workspace = smoke["register_local_desktop"](server, owner, pairs[0]["deviceID"])
    area = uid()
    owner.post("/areas", {"id": area, "name": "Terminal", "icon": "hammer"})

    def catalog():
        return owner.post(route, {"action": "catalog", "area": area, "localeCapability": 3, **client_abi})

    def change(action, **fields):
        if action in ("install", "bind"):
            fields.update(client_abi)
        owner.post(route, {"revision": catalog()["revision"], "action": action, **fields})
        return catalog()

    archive = base64.b64encode(package).decode()
    require(not catalog()["installations"], "A clean workspace must start empty")
    installation = change("install", zip=archive)["installations"][0]
    require(installation["manifest"]["id"] == "terminal", "Expected the terminal component ZIP")
    identity = installation["id"]
    change("join", workspaceID=workspace,
           area=area, installation=identity, generation=installation["generation"])
    ticket = uid()
    handoff = server.data / "Context"
    handoff.mkdir(exist_ok=True)
    (handoff / (ticket + ".directory")).write_text(json.dumps({"path": str(folder.resolve())}))
    fields = {"installation": identity, "area": area}
    grant = {**fields, "kind": "connector", "entry": "folder", "name": "Synthetic folder",
             "directoryToken": ticket, "operations": ["location", "entries"]}
    attempted = {"revision": catalog()["revision"], "action": "bind", "binding": grant}
    if installation.get("hostRequirements", {}).get("chatSummary") == 1:
        peer.post(route, attempted, status=400)
    peer.post(route, {**attempted, **client_abi}, status=403)
    bindings = change("bind", binding=grant)["bindings"]
    first = bindings[0]
    require("directoryID" not in first and str(folder.resolve()) not in str(first), "Leaked filesystem details")
    bindings = change("bind", binding={**fields, "kind": "view", "entry": "inspect",
                      "name": "Inspect", "connector": first["id"]})["bindings"]
    view = next(row for row in bindings if row["kind"] == "view")
    page = {"binding": view["id"], "area": area, "version": view["version"], **client_abi}
    presentation = installation["presentations"].get("view.inspect")
    if presentation is not None:
        rejected(peer, {"action": "page", **page})
        page["presentationVersion"] = presentation
    description = peer.post(route, {"action": "page", **page})["page"]
    require(not description.get("dataSources"), "A page load must not run a process")

    def request(name):
        key = uid()
        result = peer.post(route, {"action": "invoke", **page, "requestID": key,
                                   "operation": name, "readOnly": False, "input": {}})
        require(result.get("status") == "waiting" and result.get("approval") == key, "Missing explicit approval")
        return {"action": "approve", **page, "approval": key, "allow": True}

    refused = request("entries")
    require(peer.post(route, {**refused, "allow": False})["status"] == "denied", "Expected denial")
    pwd = request("location")
    rejected(owner, pwd)
    server.stop()
    server.start()
    actual = peer.post(route, pwd)["data"]
    require(actual["exitCode"] == 0 and Path(actual["output"].strip()).resolve() == folder.resolve(), "Wrong directory")
    rejected(peer, pwd)
    listing = peer.post(route, request("entries"))["data"]
    require(listing["exitCode"] == 0 and listing["output"] == "A.txt\nNotes.md\n", "Unexpected entry list")
    pending = request("location")
    original = root / "original"
    folder.rename(original)
    folder.mkdir()
    rejected(peer, pending)
    stale = request("entries")
    base, patch = installation["manifest"]["version"].rsplit(".", 1)
    next_version = f"{base}.{int(patch) + 1}"
    refreshed = change("install", installation=identity, zip=upgraded(package, next_version))
    require(refreshed["installations"][0]["manifest"]["version"] == next_version, "Upgrade did not commit")
    rejected(peer, stale)
    require(not any(b["enabled"] for b in refreshed["bindings"]), "Changed generation reused a grant")
    rejected(peer, {"action": "page", **page})
    remaining = change("remove", binding=view["id"])["bindings"]
    require([b["id"] for b in remaining] == [first["id"]], "Removing the page changed the folder grant")
    require(not change("remove", binding=first["id"])["bindings"], "Folder grant survived removal")
    require(not change("uninstall", installation=identity)["installations"], "Installation survived removal")
    replacement = change("install", zip=archive)["installations"][0]
    require(replacement["id"] != identity and not catalog()["bindings"], "Reinstalled package inherited bindings")
    change("uninstall", installation=replacement["id"])
    for filename in ("A.txt", "Notes.md", ".hidden"):
        require((original / filename).read_text() == "private fixture", "Uninstall affected an external file")
    print("PASS Terminal ZIP", hashlib.sha256(package).hexdigest())
    if installation.get("hostRequirements", {}).get("chatSummary") == 1:
        print("PASS missing chatSummary rejected with 400")
    print("PASS remote folder binding rejected with 403, paired approvals, restart, pwd and ls, folder replacement, "
          "upgrade, stale approval, unbinding and independent reinstall")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("server", type=Path)
    parser.add_argument("zip", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary).resolve()
        server = Server(args.server.resolve(), root)
        try:
            exercise(server, root, args.zip.read_bytes())
        finally:
            server.stop()
