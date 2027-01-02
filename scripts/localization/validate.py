#!/usr/bin/env python3
"""Validate all desktop catalogs; optionally extract Swift references or start a translation.

The English resource is authoritative, including deliberately indirect strings
(e.g. status tables and host errors). A partial translation omits missing keys.
A template copies English in full and is for editing outside Resources.
"""
import argparse
import collections
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unicodedata

DOMAINS = ("messages", "errors")
FORMS = {"zero", "one", "two", "few", "many", "other"}
PARAM = re.compile(r"\[\[([1-9][0-9]*)\]\]")


def unique(pairs):
    result = {}
    seen = set()
    for k, v in pairs:
        # Swift String compares canonically equivalent scalars as equal.
        spelling = unicodedata.normalize("NFC", k)
        if spelling in seen:
            raise ValueError(f"duplicate key {k!r}")
        seen.add(spelling)
        result[k] = v
    return result


def nonempty(value, where):
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"{where}: expected nonempty string")
    value.encode("utf-8", errors="strict")
    if any(ord(c) < 32 and c not in "\r\n\t" for c in value):
        raise ValueError(f"{where}: control character")
    return value


def tags(names):
    # The app uses JavaScriptCore's Intl. Pass tags as data, never expressions.
    script = """
    const names = JSON.parse(require('node:fs').readFileSync(0, 'utf8'));
    console.log(JSON.stringify(names.map(name => {
      try {
        const [tag] = Intl.getCanonicalLocales(name);
        return [tag, new Intl.PluralRules(tag).resolvedOptions().pluralCategories];
      } catch { return [null, []]; }
    })));
    """
    output = subprocess.run(["node", "-e", script], input=json.dumps(names), text=True,
                            capture_output=True, check=True)
    canonical = {}
    for raw, (tag, categories) in zip(names, json.loads(output.stdout)):
        if (not tag or not re.fullmatch(r"[a-zA-Z0-9-]{1,220}", raw)
                or tag in {"und", "mul", "zxx", "system", "root"}):
            raise ValueError(f"invalid language tag {raw!r}")
        if raw != tag:
            raise ValueError(f"noncanonical language tag {raw!r}, use {tag!r}")
        if tag in canonical:
            raise ValueError(f"duplicate locale {raw!r}")
        canonical[tag] = categories
    return canonical


def slots(text, where):
    nonempty(text, where)
    count = len(PARAM.findall(text))
    if text.count("[[") != count or text.count("]]") != count:
        raise ValueError(f"{where}: malformed [[n]]")
    indices = collections.Counter(int(s) for s in PARAM.findall(text))
    if set(indices) != set(range(1, len(indices) + 1)):
        raise ValueError(f"{where}: non-contiguous parameters")
    return indices


def shape(value, where, domain):
    if isinstance(value, str):
        return "text", slots(value, where)
    if (domain != "messages" or not isinstance(value, dict) or "other" not in value
            or not value.keys() <= FORMS):
        raise ValueError(f"{where}: expected string or cardinal forms including other")
    expected = slots(value["other"], where + ".other")
    if 1 not in expected:
        raise ValueError(f"{where}: missing cardinal [[1]]")
    for branch, text in value.items():
        if slots(text, f"{where}.{branch}") != expected:
            raise ValueError(f"{where}.{branch}: differing parameters")
    return "plural", expected


def language_name(text, where):
    nonempty(text, where)
    if (text != text.strip() or len(text.splitlines()) != 1
            or any(unicodedata.category(c) in {"Cc", "Cf"} for c in text)):
        raise ValueError(f"{where}: invalid language name")
    return text


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"{path}: expected regular catalog")
    try:
        obj = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError) as exc:
        raise ValueError(f"{path}: {exc}") from exc
    if not isinstance(obj, dict) or set(obj) != {"name", *DOMAINS}:
        raise ValueError(f"{path}: expected name, messages, errors")
    language_name(obj["name"], f"{path}.name")
    for domain in DOMAINS:
        if not isinstance(obj[domain], dict):
            raise ValueError(f"{path}: expected {domain} object")
    if obj["messages"].keys() & obj["errors"].keys():
        raise ValueError(f"{path}: ambiguous message and error key")
    return obj


def validate(root, complete=False):
    if not root.is_dir() or root.is_symlink():
        raise ValueError(f"{root}: expected a resource directory")
    files = {}
    for path in sorted(root.rglob("*")):
        if not path.name.casefold().startswith("language."):
            continue
        match = re.fullmatch(r"Language\.([a-zA-Z0-9-]+)\.json", path.name)
        if not match or path.parent != root:
            raise ValueError(f"{path}: expected top-level Language.<tag>.json")
        files[match[1]] = path
    if "en" not in files:
        raise ValueError(f"{root}: missing Language.en.json")
    tags(list(files))
    reference = read(files["en"])
    by_key = {}
    for domain in DOMAINS:
        for key, value in reference[domain].items():
            where = f"{files['en'].name}.{domain}.{key!r}"
            nonempty(key, where)
            kind, parameters = shape(value, where, domain)
            if domain == "errors":
                if slots(key, where) != parameters:
                    raise ValueError(f"{where}: source error parameters do not match")
                if list(map(int, PARAM.findall(key))) != list(range(1, len(parameters) + 1)):
                    raise ValueError(f"{where}: error pattern requires consecutive captures in order")
            by_key[key] = (kind, parameters)
    if not reference["messages"]:
        raise ValueError("empty English catalog")
    for tag, path in files.items():
        if tag == "en":
            continue
        local = read(path)
        for domain in DOMAINS:
            for key, value in local[domain].items():
                where = f"{path.name}.{domain}.{key!r}"
                if key not in reference[domain]:
                    raise ValueError(f"{where}: unknown key")
                if shape(value, where, domain) != by_key[key]:
                    raise ValueError(f"{where}: wrong type or parameters")
            missing = reference[domain].keys() - local[domain].keys()
            if missing:
                info = f"{path.name}: {len(missing)} {domain} missing, first: {min(missing)!r}"
                if complete:
                    raise ValueError(info)
                print(info, file=sys.stderr)
    print(f"{len(files)} languages, {len(by_key)} keys, "
          f"{sum(v[0] == 'plural' for v in by_key.values())} cardinal messages", file=sys.stderr)
    return reference


def template(reference, tag, name):
    categories = tags([tag])[tag]
    result = {"name": language_name(name, "name")}
    for domain in DOMAINS:
        result[domain] = {
            key: value if isinstance(value, str) else {
                k: value.get(k, value["other"]) for k in categories
            } for key, value in reference[domain].items()
        }
    print(json.dumps(result, ensure_ascii=False, indent=2))


def scan(source):
    files = sorted(source.rglob("*.swift"))
    if not files:
        raise ValueError(f"{source}: no Swift sources")
    # Invoking swiftc by its toolchain path bypasses xcrun's SDK selection.
    xcrun = ["xcrun", "--sdk", "macosx"]
    swift = Path(subprocess.check_output([*xcrun, "--find", "swiftc"], text=True).strip())
    sdk = subprocess.check_output([*xcrun, "--show-sdk-path"], text=True).strip()
    host = str(swift.parent.parent / "lib/swift/host")
    with tempfile.TemporaryDirectory(prefix="aides-i18n-") as directory:
        program = Path(directory) / "scan"
        subprocess.run([swift, "-sdk", sdk, "-I", host, "-L", host, "-Xlinker", "-rpath", "-Xlinker", host,
                        "-module-cache-path", str(Path(directory) / "modules"),
                        Path(__file__).with_name("Scan.swift"), "-o", program], check=True)
        for start in range(0, len(files), 128):
            data = subprocess.check_output([program, *files[start:start+128]], text=True)
            for line in data.split("\n"):
                if line:
                    yield from json.loads(line)


def coverage(reference, calls, report):
    records = []
    failures = []
    for call in calls:
        name, args = call["name"], call["args"]
        if not args:
            continue
        where = f"{call['file']}:{call['line']}"
        if name in {"ccText", "commandText", "canvasLabel", "fileLabel", "layoutLabel"}:
            failures.append(f"{where}: embedded language switch")
        if name not in {"L10n.text", "L10n.lookup", "L10n.plural"}:
            if report:
                records.append(dict(kind="review", site=where, api=name, key=args[0].get("key")))
            continue
        key = next((a.get("key") for a in args if a.get("label") == "id"), args[0].get("key"))
        if key is None:
            records.append(dict(kind="dynamic", site=where, api=name))
            continue
        records.append(dict(kind="static", site=where, api=name, key=key))
        table = reference["messages"] if key in reference["messages"] else reference["errors"]
        if key not in table:
            failures.append(f"{where}: missing {key!r}")
        elif isinstance(table[key], dict) != (name == "L10n.plural"):
            failures.append(f"{where}: incompatible message type {key!r}")
        elif name == "L10n.text" and args[0].get("key") != table[key]:
            failures.append(f"{where}: English fallback differs from {key!r}")
        elif name == "L10n.text" and len(args[0]["values"]) != len(slots(table[key], where)):
            failures.append(f"{where}: interpolation count differs from {key!r}")
        elif name == "L10n.plural":
            count = next((a.get("arrayCount") for a in args if a.get("label") == "values"), 0)
            if count is None:
                records.append(dict(kind="dynamicValues", site=where, api=name, key=key))
            elif count + 1 != len(slots(table[key]["other"], where)):
                failures.append(f"{where}: plural value count differs from {key!r}")
    if report:
        for record in records:
            print(json.dumps(record, ensure_ascii=False))
    print("Swift references:", dict(collections.Counter(r["kind"] for r in records)), file=sys.stderr)
    if failures:
        raise ValueError("\n".join(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("resources", type=Path)
    parser.add_argument("--complete", action="store_true", help="require every key in every translation")
    parser.add_argument("--template", metavar="TAG")
    parser.add_argument("--name", help="native name for a template")
    parser.add_argument("--source", type=Path, help="verify literal references using Xcode SwiftSyntax")
    parser.add_argument("--inventory", action="store_true", help="print source locations in JSON Lines")
    args = parser.parse_args()
    if bool(args.template) != bool(args.name) or (args.inventory and (not args.source or args.template)):
        parser.error("use --template TAG --name NAME or --source DIRECTORY [--inventory]")
    reference = validate(args.resources, args.complete)
    if args.template:
        template(reference, args.template, args.name)
    if args.source:
        coverage(reference, scan(args.source), args.inventory)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"localization: {error}")
