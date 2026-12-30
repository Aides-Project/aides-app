"""Finite, data-only fixture input. The caller explicitly names a synthetic test directory."""
import json
import os
from pathlib import Path
import re
import stat
import tempfile

MAX_BYTES = 32768
TABLES = ("tasks", "notes")
FIELDS = ("id", "title", "status", "priority", "due", "body", "tags", "version")


def require(ok):
    if not ok:
        raise ValueError("Invalid synthetic component fixture")


def unique(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj)
        obj[key] = value
    return obj


def string(value, bound):
    return (type(value) is str and bool(value.strip()) and len(value.encode("utf-8")) <= bound
            and all(c >= " " or c in "\n\t\r" for c in value))


def integer(value, lo, hi):
    return type(value) is int and lo <= value <= hi


def literal(value):
    return string(value, 160) or integer(value, 0, 10000)


def validate_step(step):
    require(type(step) is dict and {"table", "input"} <= step.keys() <= {"table", "input", "column"})
    require(step["table"] in TABLES)
    require("column" not in step or step["column"] in ("title", "status", "priority", "due", "body", "tags"))
    args = step["input"]
    require(type(args) is dict and args.keys() <= {
        "limit", "offset", "filter", "where", "ids", "sort", "descending", "revision"})
    for field in ("offset", "revision"):
        require(field not in args or integer(args[field], 0, 10000))
    require("limit" not in args or integer(args["limit"], 1, 500))
    require("sort" not in args or args["sort"] in FIELDS)
    require("descending" not in args or type(args["descending"]) is bool)
    if "ids" in args:
        ids = args["ids"]
        require(type(ids) is list and 1 <= len(ids) <= 8 and all(string(x, 80) for x in ids))
    if "filter" in args:
        fields = args["filter"]
        require(type(fields) is dict and all(k in FIELDS and literal(v) for k, v in fields.items()))
    if "where" in args:
        conditions = args["where"]
        require(type(conditions) is list and 1 <= len(conditions) <= 8)
        for condition in conditions:
            require(type(condition) is dict and set(condition) == {"field", "op", "value"})
            require(condition["field"] in FIELDS and literal(condition["value"]))
            require(condition["op"] in ("eq", "ne", "lt", "lte", "gt", "gte", "contains"))


def validate(row, cpu):
    require(type(row) is dict and row.keys() <= {
        "id", "question", "skill", "tables", "missing", "correction", "correctionAt", "proposals"})
    require(type(row.get("id")) is str and re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", row["id"]))
    require(string(row.get("question"), 2048))
    require(row.get("skill") in (None, "tasks", "noteguide"))
    require(row.get("missing") in (None, *TABLES))
    if "tables" in row:
        tables = row["tables"]
        require(type(tables) is list and len(tables) <= len(TABLES))
        require(all(table in TABLES for table in tables) and len(set(tables)) == len(tables))
    if row.get("correction") is not None:
        require(string(row["correction"], 1024))
        require(row.get("correctionAt", "receipt") in ("admission", "receipt"))
    else:
        require("correctionAt" not in row)
    if cpu:
        steps = row.get("proposals")
        require(type(steps) is list and len(steps) <= 6)
        for step in steps:
            validate_step(step)
    else:
        require("proposals" not in row)


def load_cases(directory, name, repo, cpu):
    # A sealed input is selected explicitly. No directory walk, include, template,
    # URL, tool specification or user-provided executable is accepted.
    require(re.fullmatch(r"[a-zA-Z0-9_-]{1,80}\.json", name))
    root = directory.resolve(strict=True)
    temporary = Path(tempfile.gettempdir()).resolve()
    roots = [repo / "Tests", Path("/private/tmp")]
    if Path("/private/var/folders") in temporary.parents and temporary.name == "T":
        roots.append(temporary)
    require(not directory.is_symlink() and any(base in root.parents for base in roots))
    parent = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 0 < info.st_size <= MAX_BYTES)
        raw = stream.read(MAX_BYTES + 1)
        require(len(raw) == info.st_size)
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    rows = data if cpu and isinstance(data, list) else [data]
    require(1 <= len(rows) <= 16)
    for row in rows:
        validate(row, cpu)
    require(len({row["id"] for row in rows}) == len(rows))
    return rows
