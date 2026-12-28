#!/usr/bin/env python3
"""Synthetic host regression. Generate inputs separately from checking the final export.

python3 -B test-fitted-history.py cases /private/tmp/UNIQUE/cases.json
python3 -B run.py export --repo CHECKOUT --lock LOCK --cases /private/tmp/UNIQUE/cases.json \
    --initial-window 4096 --capture-input --fitted-history --out /private/tmp/UNIQUE/export.json
python3 -B test-fitted-history.py check /private/tmp/UNIQUE/export.json

Edits run after N expanded pairs, before the next submission. The target
turn is one-based. Offsets in the export count individual messages from zero.
Only an existing candidate can be confirmed. No answer key goes to the host.
"""
import argparse
import json
from pathlib import Path


def cases():
    pause = dict(after=0, action="pause")
    resume = dict(after=1, action="resume")
    confirm = dict(after=2, action="confirm", turn=1)
    exclude = dict(after=2, action="exclude", turn=1)
    restore = dict(after=2, action="restore", turn=1)
    forget = dict(after=2, action="forget", turn=1)
    for name, edits in {
        "open": [], "paused": [pause], "resumed": [pause, resume],
        "excluded": [exclude], "restored": [exclude, restore], "forgotten": [forget],
        "confirmed": [confirm, exclude], "removed": [confirm, exclude, forget],
        "independent": [exclude],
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
        excluded = name in ("excluded", "confirmed", "removed", "independent")
        assert audit["copies"] == [{"reply": 3, "parents": [1]}], (name, audit)
        assert audit["paused"] == (name == "paused"), (name, audit)
        assert audit["excluded"] == ([0] if excluded else []), (name, audit)
        assert audit["candidates"] == ([0] if name == "open" else []), (name, audit)
        assert audit["confirmed"] == ([0] if name == "confirmed" else []), (name, audit)
        assert audit["forgotten"] == ([0] if name in ("forgotten", "removed") else []), (name, audit)
        assert (0 in sent) == (1 in sent) == (not excluded), (name, sent)
        assert (3 in sent) == (not excluded and name != "restored"), (name, sent)
        assert {4, 5} <= sent and "WX93" in row["text"], (name, sent)
        assert ("GT47" in row["text"]) == (name not in ("excluded", "removed")), name
        memory = [r for r in fitted["references"] if r["kind"] == "memory"]
        assert len(memory) == int(name == "confirmed"), (name, memory)
        if memory:
            assert "offset" not in memory[0] and "role" not in memory[0]
            assert any(s["role"] == "memory" and s["offset"] == -1 for s in row["sources"])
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
