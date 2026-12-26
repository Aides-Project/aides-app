#!/usr/bin/env python3
"""Three paired desktop processes. Rotate installation, activation and observation across all pilot archives."""
import base64
from contextlib import ExitStack
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import sys
import tempfile
import time
import zipfile

pairs = runpy.run_path(str(Path(__file__).with_name("test-center-pairs.py")))
fixture = pairs["fixture"]
uid, edit, call, denied, observe = (pairs[k] for k in ("uid", "edit", "call", "denied", "observe"))


def packages():
    # Use the same version pairs as the gateway regression, never the latest file in dist.
    matrix = Path(__file__).resolve().parents[1] / "Tests/AidesServerTests/ComponentActivationMatrixTests.swift"
    ids = re.findall(r'\("([a-z0-9-]+)", "[0-9.]+", "([0-9.]+)"\)', matrix.read_text())
    assert len({name for name, _ in ids}) == len(ids) == 38
    for name, version in ids:
        archive = Path(os.environ["AIDES_PILOT_PACKS"]) / f"comp-{name}/dist/{name}-{version}.zip"
        data = archive.read_bytes()
        assert hashlib.sha256(data).hexdigest() == archive.with_suffix(".zip.sha256").read_text().split()[0]
        with zipfile.ZipFile(io.BytesIO(data)) as pack:
            manifest = json.loads(pack.read("component.json"))
            assert manifest["id"] == name and manifest["version"] == version
            operations = {ref["id"]: sorted(op["id"] for op in json.loads(pack.read(ref["entry"]))["operations"])
                          for ref in manifest["connectors"]}
        yield name, version, base64.b64encode(data).decode(), operations


def exercise(products, root, local):
    bundle = products / "AidesDesktopTests.xctest"
    (root / "AidesPackageTests.xctest").symlink_to(bundle if bundle.exists() else products / "AidesPackageTests.xctest")
    server = fixture["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    results = {}
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        a, b, observer = (stack.enter_context(pairs["desktop"](root, server, name)) for name in "ABC")
        writer, installer = (a, b) if local else (b, a)
        peers = [writer, installer, observer]
        assert len({p.id for p in peers}) == len({p.pid for p in peers}) == 3
        area = uid()
        installer.ask("area", body=dict(id=area, name="Work", icon="book"))
        for peer in peers:
            assert peer.ask("openWindows", area=area, local=peer == a)
        observe(peers, time.monotonic(), "initial", area, members=0)
        for name, version, archive, declared in packages():
            receipt = edit(installer, "install", zip=archive)
            scope = dict(area=area, workspaceID=writer.workspace, installation=receipt["installation"],
                         generation=receipt["generation"])
            prior = call(writer, "catalog", area=area)
            assert not prior["bindings"] and area not in prior["installations"][0].get("memberAreas", [])
            review = dict(scope, activationVersion=1, version=version, revision=prior["revision"], intent={})
            preview = call(writer, "activationPreview", **review)
            rows = preview["entries"]
            assert {r["entry"]: sorted(r["selected"]) for r in rows if r["kind"] == "connector"} == declared
            effective = {(r["kind"], r["entry"]): sorted(r.get("operations", []))
                         for r in rows if r["status"] == "ready"}
            submission = dict(review, digest=preview["digest"], requestID=uid())
            assert denied(observer, "activate", **submission) == 409
            start = time.monotonic()
            saved = call(writer, "activate", **submission)
            assert call(writer, "activationReceipt", **submission) == saved
            catalog = observe(peers, start, writer.name + " " + name, area, members=1, widgets=0)
            assert catalog["revision"] == prior["revision"] + 1
            assert len(catalog["bindings"]) == len(effective) and not catalog["rules"]
            for peer in peers:
                after = call(peer, "catalog", area=area)
                assert after["revision"] == catalog["revision"]
                assert {(r["kind"], r["entry"]): sorted(r.get("operations", [])) for r in after["bindings"]} == effective
                assert {r["id"] for r in after["bindings"]} == {r["id"] for r in saved["bindings"]}
            results[name] = (effective, len(saved["datasets"]), len(saved["pending"]))
            start = time.monotonic()
            edit(observer, "leave", **scope)
            edit(writer, "uninstall", installation=scope["installation"])
            cleared = observe(peers, start, writer.name + " remove-" + name, area, members=0, widgets=0)
            assert not cleared["bindings"] and not cleared["installations"]
            assert cleared["revision"] == catalog["revision"] + 2
    return results


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-activation-pairs.py DEBUG_PRODUCTS")
    os.umask(0o077)
    runs = []
    for local in (False, True):
        with tempfile.TemporaryDirectory(prefix="aides-activation-pairs-", dir="/private/tmp") as folder:
            runs.append(exercise(Path(sys.argv[1]).resolve(), Path(folder), local))
    assert runs[0] == runs[1]
    print("PASS: identical effective operations, new dataset and pending counts in both directions")
