#!/usr/bin/env python3
"""Prepare local, SHA-checked component previews. Never invoke a service or execute package code."""
import argparse
import hashlib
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
    for path, data in fixtures:
        if path.stem in {alias, alias + "-preview", "preview"} and isinstance(data, dict) and key in data:
            return data[key], str(path)
    for path, data in fixtures:
        if not isinstance(data, list):
            continue
        for row in data:
            if (isinstance(row, dict) and row.get("expect") == "accept" and row.get("connector") == dependency
                    and row.get("operation") == op and row.get("output")):
                return row["output"], str(path) + ":" + op
    operation = next(item for item in connector["operations"] if item["id"] == op)
    return synthesize(operation["output"]), "synthetic:" + op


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
    return {"date": "2026-12-25", "time": "10:15", "timeZone": "UTC", "id": "1",
            "url": "https://example.invalid/", "title": "Field notes · 现场记录"}.get(key, "Example")


def prepare(archive, repos, output):
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    check(archive.with_suffix(".zip.sha256").read_text().split() == [digest, archive.name], archive)
    with zipfile.ZipFile(archive) as z:
        manifest = json.loads(z.read("component.json"))
        package = manifest["id"]
        check(re.fullmatch("[a-z0-9-]+", package), package)
        root = output / package
        root.mkdir()
        check(sum(i.file_size for i in z.infolist()) <= 32 * 1024 * 1024, archive)
        for info in z.infolist():
            name = info.filename
            check(not stat.S_ISLNK(info.external_attr >> 16) and not name.startswith("/")
                  and ".." not in Path(name).parts and not info.is_dir(), name)
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as out:
                out.write(z.read(info))
    test = repos / ("comp-" + package) / "test"
    fixtures = [(p.relative_to(test), json.loads(p.read_text())) for p in sorted(test.rglob("*.json"))
                if p.resolve().is_relative_to(test.resolve())]
    connectors = {item["id"]: json.loads((root / item["entry"]).read_text()) for item in manifest["connectors"]}
    entries = []
    for kind in ("views", "widgets", "skills"):
        for item in manifest.get(kind, []):
            name = item["entry"]
            check(name.startswith(kind + "/") and ".." not in Path(name).parts, name)
            text = (root / name).read_text()
            provenance = {}
            row = dict(id=item["id"], group=kind, entry=name, samples=provenance)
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
            save(output / "samples" / package / name, data)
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
