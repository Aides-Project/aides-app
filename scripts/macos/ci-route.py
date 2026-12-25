"""Classify release notes without allowing other changed paths to skip CI."""

import os
import re
import subprocess
from pathlib import Path


def notes_only(before, after):
    if not re.fullmatch("[0-9a-f]{40}", before) or before == "0" * 40:
        return False
    result = subprocess.run(
        ["git", "diff", "--no-renames", "--name-status", "-z", before, after, "--"], capture_output=True
    )
    # Publishing a preview changes history and deletes one versioned notes file.
    history = b"M\0distribution/notes.json\0"
    if result.returncode or not result.stdout.startswith(history):
        return False
    remaining = result.stdout[len(history):]
    return not remaining or bool(re.fullmatch(rb"D\x00distribution/upcoming/[0-9]+\.[0-9]+\.[0-9]+\.json\x00", remaining))


if __name__ == "__main__":
    subprocess.run(["node", str(Path(__file__).parent / "deliver/notes.mjs")], check=True)
    print("notes" if notes_only(os.environ.get("BASE", ""), "HEAD") else "code")
