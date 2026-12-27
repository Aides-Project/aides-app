#!/usr/bin/env python3
"""Prepare local, SHA-checked component previews. Never invoke a service or execute package code."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import zipfile


def check(ok, context):
    if not ok:
        raise ValueError(context)


def save(file, value):
    file.parent.mkdir(parents=True, exist_ok=True)
    with file.open("x", encoding="utf8") as out:
        json.dump(value, out, ensure_ascii=False, indent=2)


def sample(dependency, entry, source, fixtures, connector):
    key = source["id"]
    op = source["operation"]
    # These pages share source IDs but their accounts and payloads are distinct.
    alias = {"googleweek": "googlecalendar", "outlookweek": "outlookcalendar",
             "googletasks": "preview-google", "mstodo": "preview-mstodo",
             "roomstatus": "room"}.get(entry, entry)
    for fallback in (False, True):
        for path, data in fixtures:
            if (path.stem == "preview") != fallback:
                continue
            if path.stem in {alias, alias + "-preview", "preview"} and isinstance(data, dict) and key in data:
                return data[key], str(path)
    for path, data in fixtures:
        if not isinstance(data, list):
            continue
        for row in data:
            if (isinstance(row, dict) and row.get("expect") == "accept" and row.get("connector") == dependency
                    and row.get("operation") == op and isinstance(row.get("output"), dict) and row["output"]
                    and row["output"].get("status") != "contactRequired"):
                return row["output"], str(path) + ":" + op
    operation = next(item for item in connector["operations"] if item["id"] == op)
    data = synthesize(operation["output"])
    # Storage and script output schemas may omit row properties. Recover them
    # from the same connector's collection, never from another service.
    collection_id = operation["execution"].get("collection") or source.get("input", {}).get("section")
    if collection_id and (not data or data.get("items") == [{}]):
        schema = next(c["schema"] for d in connector["datasets"] for c in d["collections"] if c["id"] == collection_id)
        data.update(items=[synthesize(schema)], total=1, revision=1)
    if op == "destination":
        data.update(items=[], offset=0)
    check(data and data.get("items") != [{}], (dependency, op))
    return data, "synthetic:" + op


def synthesize(schema, key=""):
    kind = schema.get("type")
    if schema.get("enum"):
        return schema["enum"][0]
    if kind == "object":
        return {name: synthesize(spec, name) for name, spec in schema.get("properties", {}).items()}
    if kind == "array":
        return [synthesize(schema["items"])]
    if kind == "boolean":
        return False
    if kind in ("integer", "number"):
        return max(schema.get("minimum", 0), 1)
    if schema.get("format") == "uuid":
        return "00000000-0000-4000-8000-000000000001"
    value = {"date": "2026-12-25", "time": "10:15", "id": "1",
            "filed": "2026-12-25", "through": "2026-12-25", "previousFrom": "2026-12-12",
            "timeZone": "UTC", "zone": "UTC", "kcal": "245", "protein": "12", "carbs": "29",
            "fat": "9", "name": "Sample", "meal": "Breakfast", "code": "1", "form": "10-Q",
            "retrieved": "2026-12-25T09:30:00Z", "modified": "2026-12-25T09:30:00Z",
            "updated": "2026-12-25T09:30:00Z", "period": "2026-09-30", "next": "",
            "directory": "a" * 64, "link": "https://example.invalid/",
            "url": "https://example.invalid/", "title": "Field notes · 现场记录"}.get(key, "Example")
    return value.ljust(schema.get("minLength", 0), "0")[:schema.get("maxLength")]


def supports_connector_root(minimum):
    match = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
                         r"(?:-([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*))?(?:\+[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?", minimum)
    if not match:
        return False
    release = tuple(map(int, match.groups()[:3]))
    prerelease = match[4]
    if prerelease and any(re.fullmatch("0[0-9]+", part) for part in prerelease.split(".")):
        return False
    return release > (0, 8, 6) or (release == (0, 8, 6) and not prerelease)


def connector_definitions(archive, manifest):
    """Check the entire connector tree before extracting anything to disk."""
    names = set()
    for info in archive.infolist():
        name = info.filename
        parts = name.split("/")
        check(not stat.S_ISLNK(info.external_attr >> 16) and not info.is_dir()
              and len(name) <= 240 and len(parts) <= 7 and name.lower() not in names
              and all(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", part)
                      and not part.endswith(".") for part in parts), name)
        names.add(name.lower())
    connectors = {}
    declared = set()
    root = None
    for entry in manifest.get("connectors", []):
        name = entry["entry"]
        if root is None:
            root = name.split("/")[0]
            check(root in {"connector", "connectors"}, name)
            if root == "connectors":
                check(supports_connector_root(manifest["minAidesVersion"]), name)
        check(name.startswith(root + "/") and name.endswith(".json") and ".." not in name
              and name not in declared and entry["id"] not in connectors, name)
        declared.add(name)
        body = json.loads(archive.read(name))
        connectors[entry["id"]] = body
        for operation in body.get("operations", []):
            execution = operation["execution"]
            if execution["adapter"] != "javascript":
                check("script" not in execution, name)
                continue
            script = execution["script"]
            check(script.startswith(root + "/scripts/") and script.endswith(".js"), script)
            if script not in declared:
                check(archive.read(script).decode("utf-8").strip(), script)
                declared.add(script)
    for name in archive.namelist():
        if name.split("/")[0].lower() in {"connector", "connectors"}:
            check(name in declared, name)
    return connectors


def prepare(archive, repos, output):
    data = archive.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    check(archive.with_suffix(".zip.sha256").read_text().split() == [digest, archive.name], archive)
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        check(sum(i.file_size for i in z.infolist()) <= 32 * 1024 * 1024, archive)
        manifest = json.loads(z.read("component.json"))
        package = manifest["id"]
        check(re.fullmatch("[a-z0-9-]+", package) and archive.name == package + "-" + manifest["version"] + ".zip", package)
        connectors = connector_definitions(z, manifest)
        root = output / package
        root.mkdir()
        for info in z.infolist():
            name = info.filename
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as out:
                out.write(z.read(info))
    test = repos / ("comp-" + package) / "test"
    check(test.is_dir() and test.resolve().is_relative_to(repos.resolve()), test)
    fixtures = [(p.relative_to(test), json.loads(p.read_text())) for p in sorted(test.rglob("*.json"))
                if p.resolve().is_relative_to(test.resolve())]
    entries = []
    for kind in ("views", "widgets", "skills"):
        for item in manifest.get(kind, []):
            name = item["entry"]
            check(name.startswith(kind + "/") and ".." not in Path(name).parts, name)
            check(re.fullmatch("[A-Za-z0-9._-]+", item["id"]), name)
            text = (root / name).read_text()
            provenance = {}
            row = dict(id=item["id"], group=kind, entry=name, samples=provenance,
                       requires=item.get("requires", []))
            entries.append(row)
            if kind == "skills":
                check(text.startswith("---") and "description:" in text, name)
                continue
            page = json.loads(text)
            data = {}
            for source in page.get("dataSources", []):
                key = source["id"]
                dependency = next(r.split(":")[1] for r in item["requires"] if r.startswith("connector:"))
                data[key], provenance[key] = sample(dependency, item["id"], source, fixtures, connectors[dependency])
            sample_path = output / "samples" / package / name
            save(sample_path, data)
            row["sampleSHA256"] = hashlib.sha256(sample_path.read_bytes()).hexdigest()
            row["actions"] = [a["id"] for a in page.get("actions", [])]
            if kind == "widgets":
                row["target"] = page.get("target")
                check(not row["target"] or row["target"] in {v["id"] for v in manifest["views"]}, name)
    check(entries, package)
    return dict(id=package, sha256=digest, entries=entries)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["prepare"])
    for flag in ("packs", "repos", "output"):
        parser.add_argument("--" + flag, required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    args.output.mkdir()
    packages = [prepare(p, args.repos, args.output) for p in sorted(args.packs.glob("*.zip"))]
    check(packages, "No packages")
    save(args.output / "index.json", dict(packages=packages))
    print(len(packages), "packages", sum(len(p["entries"]) for p in packages), "entries")
