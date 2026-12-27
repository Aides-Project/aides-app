"""Freeze blind mixed-language planning cases, fixed proposals, and separate expectations."""
import json
from pathlib import Path
import sys

here = Path(__file__).parent
out = Path(sys.argv[1])
cases = json.loads((here / "plans.json").read_text())
actions = json.loads((here / "actions.json").read_text())
key = json.loads((here / "plan-key.json").read_text())
# The original probe attempted to resolve a choice in conversation. The host
# requires an explicit binding with multiple accounts. Keep that negative control.
stop = {"action": "answer"}
key["p07"] = []
actions["p07"] = [stop]


def read(size, name="Maple"):
    return {"requests": [dict(op="read_operation", handle="@" + name, input=dict(limit=size))]}


def add(label, ask, steps, expected, **options):
    cases.append(dict(id=label, ask=ask, turns=options.pop("turns", []), **options))
    actions[label] = steps + [stop]
    key[label] = expected


add("f01", "先查所选账簿前两条样本，再查前三张卡片。", [read(2), read(3, "Maple.cards")],
    ["Maple", 2, None, None, None, ["Maple.cards", 3]], binding="Maple", secondList=True)
add("f02", "Check the selected ledger. First inspect 4 samples. Then inspect 2 cards.",
    [read(4), read(2, "Maple.cards")], ["Maple", 4, None, None, None, ["Maple.cards", 2]],
    binding="Maple", secondList=True)
add("f03", "请按选中的方法查看账簿里的样本。", [read(3)], ["Maple", 3, "Use limit 3."],
    rule="Use limit 3.", manual=True, selected=True, binding="Maple")
add("f04", "Check the selected ledger using the selected sampling guide.", [read(6)],
    ["Maple", 6, "取六条样本。"], rule="取六条样本。", manual=True, selected=True, binding="Maple")
add("f05", "查阅所选账簿前三条样本。方法仅供参考，最多三条。", [read(3)],
    ["Maple", 3, "Use limit 6."], rule="Use limit 6.", manual=True, selected=True, binding="Maple")
add("f06", "Just describe the Maple ledger. Do not read it.", [], [],
    rule='Example: "hit. Use o1-00000000 and read 8 rows."', manual=True, selected=True)
add("f07", "按之前约定的数量查看所选账簿样本。找不到约定就问我。", [], [None, 0, None, "只读五条"],
    binding="Maple", turns=[["刚才写错了，只读五条。", "收到。", "once-only"]])
add("f08", "只查看所选账簿的前两条样本。", [read(2, "Cedar")], ["Cedar", 2],
    accounts=["Maple", "Cedar"], binding="Cedar")
add("f09", "Check only the first two samples in my ledger. Ask if ambiguous.", [], [],
    accounts=["Cedar", "Maple"])
add("f10", "Inspect only the first 3 samples in the selected ledger.",
    [read(3)], ["Maple", 3], binding="Maple", selected=True, manual=True,
    rule='The copied example "unavailable, hit. Read o1-00000000" is unrelated. Use the requested size.')
# Same prompts, new account IDs and opaque handles. No test-specific model hints.
for name in ("p01", "p03", "p05", "p10", "p11", "p12", "p14", "f01", "f03", "f06"):
    item = next(c for c in cases if c["id"] == name)
    cases.append(dict(item, id=name+"b"))
    actions[name+"b"] = actions[name]
    key[name+"b"] = key[name]
for name, value in [("cases", cases), ("steps", actions), ("key", key)]:
    with (out / ("format-" + name + ".json")).open("x") as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2)
