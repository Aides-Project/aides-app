#!/usr/bin/env python3
"""Synthetic host regression. Generate inputs separately from checking the final export.

python3 -B test-fitted-history.py cases /private/tmp/UNIQUE/cases.json
python3 -B run.py export --repo CHECKOUT --lock LOCK --cases /private/tmp/UNIQUE/cases.json \
    --initial-window 4096 --capture-input --fitted-history --out /private/tmp/UNIQUE/export.json
python3 -B test-fitted-history.py check /private/tmp/UNIQUE/export.json

Edits run after N expanded pairs, before the next submission. Standalone memory edits never reference a turn. Offsets in the export count individual messages from zero.
Only the settings fixture creates a standalone note. No answer key goes to the host.
"""
import argparse
import json
from pathlib import Path


def cases():
    pause = dict(after=0, action="pause")
    resume = dict(after=1, action="resume")
    save = dict(after=2, action="saveNote")
    forget = dict(after=2, action="forgetNote")
    for name, edits in {
        "open": [], "paused": [pause], "resumed": [pause, resume],
        "confirmed": [save], "forgotten": [save, forget],
        "independent": [],
    }.items():
        last = ["The reading lamps are in case WX93.", "Use case WX93."]
        if name == "independent":
            last = ["另一个柜子的标签是 GT47，另记 WX93。", "柜子标签 GT47。"]
        yield dict(id=name, peer=True, edits=edits, ask="What was the original archive sleeve code?",
                   turns=[["Remember the archive sleeve code is GT47.", "Noted."],
                          ["请复述。", "The sleeve code is GT47."], last])


def check(export):
    assert export["fittedHistory"] is True
    samples = export["samples"]
    assert len(samples) == 2 * len(list(cases()))
    assert {(x["id"], x["window"]) for x in samples} == {
        (case["id"], window) for case in cases() for window in ("normal", "small")}
    for row in samples:
        name = row["id"]
        audit = row["historyAudit"]
        fitted = row["fittedInput"]
        sent = set(fitted["history"]["entered"])
        assert audit["paused"] == (name == "paused"), (name, audit)
        assert audit["candidates"] == [], (name, audit)
        assert audit["standaloneNotes"] == int(name == "confirmed"), (name, audit)
        assert audit["confirmed"] == audit["forgotten"] == [], (name, audit)
        assert "uncoated paper" not in row["text"], name
        assert sent == set(range(6)), (name, sent)
        assert "WX93" in row["text"] and "GT47" in row["text"], name
        # This is a direct reply with no memory selection or tool calls.
        # No standalone note should be sent alongside the original messages.
        assert all(r["kind"] != "memory" for r in fitted["references"]), name
        assert all(s["role"] != "memory" for s in row["sources"]), name
        assert row["extraCalls"] == 0
    print(f"{len(samples)} fitted history samples passed across both windows")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("cases", "check"))
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    if args.mode == "cases":
        with args.path.open("x") as stream:
            json.dump(list(cases()), stream, ensure_ascii=False, indent=2)
    else:
        check(json.loads(args.path.read_text()))
