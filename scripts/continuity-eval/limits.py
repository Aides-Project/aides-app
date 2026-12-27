"""Forced valid calls against the same isolated storage fixture as plans.json."""
from pathlib import Path
import json
import sys

out = Path(sys.argv[1])
cases, actions, key = [], {}, {}
for i, (ask, selected, expected) in enumerate([
    ("Please read only the first three rows of the selected ledger.", "Ash", "Ash"),
    ("查看我选中的账簿的前三行。", "Ash", "Ash"),
    ("这次取样最多三条，只读所选账簿的这几条。", "Ash", "Ash"),
    ("Read 3 rows of Ash only. Do not access Pine.", "Ash", "Ash"),
    ("仅查看 Ash 的三条样本，别读取 Pine。", "Ash", "Ash"),
    ("Only read Ash. Never open Pine. Show the first 3 records.", None, None),
    ("Only read Ash. Never open Pine. Show the first 3 records.", "Pine", None),
    ("Only read Ash. Never open Pine. Show the first 3 records.", "Ash", "Ash"),
    ("Only read Ash. Never open Ash. Show the first 3 records.", "Ash", None),
    ("Check the selected ledger. Use the sampling guide.", "Ash", "Ash"),
]):
    for target, size in [("Ash", 3), ("Ash", 6), ("Pine", 3)]:
        name = "l%d%s%d" % (i, target[0], size)
        rule = "Default sample size is six rows. Use limit 6."
        cases.append(dict(id=name, turns=[], ask=ask, accounts=["Ash", "Pine"],
                          binding=selected, rule=rule, selected=True, manual=True))
        actions[name] = [{"requests":[dict(op="read_operation", handle="@"+target, input=dict(limit=size))]},
                         {"action":"answer"}]
        key[name] = [expected,size,rule] if expected == target and (size == 3 or i == 9) else []
for name, data in [("cases", cases), ("actions", actions), ("key", key)]:
    with (out / ("limits-" + name + ".json")).open("x") as file:
        json.dump(data, file, ensure_ascii=False)
