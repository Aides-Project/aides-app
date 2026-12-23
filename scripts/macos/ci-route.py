"""Classify release notes without allowing other changed paths to skip CI."""

import json
import os
import re
import subprocess
from datetime import datetime
from pathlib import Path


def notes_only(before, after):
    if not re.fullmatch("[0-9a-f]{40}", before) or before == "0" * 40:
        return False
    result = subprocess.run(
        ["git", "diff", "--no-renames", "--name-only", "-z", before, after, "--"], capture_output=True
    )
    return result.returncode == 0 and result.stdout == b"distribution/notes.json\x00"


def check_notes(path):
    assert not path.is_symlink()
    notes = json.loads(path.read_text(encoding="utf8"))
    assert isinstance(notes, list) and notes
    versions = set()
    for row in notes:
        version = row["version"]
        assert re.fullmatch(r"\d+\.\d+\.\d+", version) and version not in versions
        versions.add(version)
        assert row["tag"] in (version, "v" + version)
        assert re.fullmatch("[0-9a-f]{40}", row["commit"])
        datetime.strptime(row["publishedAt"], "%Y-%m-%dT%H:%M:%SZ")
        for lang in ["en", "zh"]:
            for section in ["added", "improved", "fixed", "upgrade"]:
                lines = row[lang][section]
                assert isinstance(lines, list) and all(
                    isinstance(line, str) and 0 < len(line) < 2000 and "<" not in line and ">" not in line
                    for line in lines
                )


if __name__ == "__main__":
    check_notes(Path("distribution/notes.json"))
    print("notes" if notes_only(os.environ.get("BASE", ""), "HEAD") else "code")
