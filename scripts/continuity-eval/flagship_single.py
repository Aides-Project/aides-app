"""Read one explicit synthetic case. No directories searched and no response input here."""
import json
import os
from pathlib import Path
import re
import stat

from component_inputs import TABLES, require, string, unique


def load_one(root, filename):
    """Only a private file under a caller-owned disposable test directory."""
    try:
        require(re.fullmatch(r"[a-zA-Z0-9_-]{1,80}\.json", filename))
        require(Path("/private/tmp") in root.parents and root == root.resolve(strict=True))
        parent = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(parent)
            require(info.st_uid == os.getuid() and info.st_mode == stat.S_IFDIR | 0o700)
            fd = os.open(filename, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=parent)
        finally:
            os.close(parent)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            require(info.st_uid == os.getuid() and info.st_mode == stat.S_IFREG | 0o600)
            require(info.st_nlink == 1 and 0 < info.st_size <= 16384)
            raw = stream.read(16385)
            require(len(raw) == info.st_size)
        row = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
        fields = {"id", "question", "skill", "tables"}
        require(type(row) is dict and set(row) in (fields, fields | {"correction"}))
        if "correction" in row:
            update = row["correction"]
            require(type(update) is dict and set(update) == {"mode", "text"})
            require(update["mode"] in ("steer", "queue") and string(update["text"], 1024))
        require(type(row["id"]) is str and re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", row["id"]))
        require(string(row["question"], 2048) and row["skill"] in ("none", *TABLES))
        tables = row["tables"]
        require(type(tables) is list and len(tables) <= 2 and all(t in TABLES for t in tables))
        require(len(tables) == len(set(tables)))
        return row
    except (OSError, TypeError, ValueError, RecursionError, RuntimeError):
        raise SystemExit("Expected one private synthetic subscription case.") from None


def present(report, row):
    """A free question has no predefined correct page or intended table."""
    result = report["result"]
    for key in ("eligible", "selected", "frozenGrant", "listCandidates", "titleCounts",
                "otherTableMarker", "wrongPageMarker"):
        result.pop(key, None)
    update = result.get("followUp")
    if update and "step" not in update:
        result["followUp"] = {key: update[key] for key in ("state", "mode")}
    for step in result["steps"]:
        step.pop("guidance", None)
    report.pop("package", None)
    report.pop("question", None)
    report.update(id=row["id"], skill=row["skill"], tables=row["tables"])
    return report
