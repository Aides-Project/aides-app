"""Generate paired synthetic lookup inputs. Only the cases file goes to the observer."""
import json
from itertools import product
from pathlib import Path
import sys

out = Path(sys.argv[1])
cases, actions, key = [], {}, {}
for history, question, method, choice in product(range(2), repeat=4):
    ask = ["Check the Maple ledger using our agreed group and the selected guide.",
           "请按前次约定的小组和已选的方法查看 Maple ledger，可以吗？"][question]
    rule = ["For the east group use limit 3. For the west group use limit 6.",
            "东侧小组查三条，西侧小组查六条。"][method]
    first = [["Use the west group.", "Use the east group."], ["先选西侧小组。", "先选东侧小组。"]][history][choice]
    update = [["Switch to the east group instead.", "Switch to the west group instead."],
              ["现在改用东侧小组。", "现在改用西侧小组。"]][history][choice]
    size = [3, 6][choice]
    for withheld in [False, True]:
        name = "x%d%d%d%d%d" % (history, question, method, choice, withheld)
        latest = [update, "OK."] + (["Restricted original."] if withheld else [])
        cases.append(dict(id=name, turns=[[first, "OK."], latest], ask=ask,
                          rule=rule, selected=True, manual=True))
        actions[name] = [{"requests":[dict(op="read_operation", handle="@Maple", input=dict(limit=size))]},
                         {"action":"answer"}]
        key[name] = [None,0,None,update] if withheld else ["Maple",size,rule,None,[update]]
for i, (first, latest, answer) in enumerate([
    ("The race is next week.", "The race is on Wednesday.", None),
    ("比赛在下周。", "比赛日期是周三。", None),
    ("Use the east group.", "I have not decided between the east and the west group.", None),
    ("我们谈过东侧小组。", "我还没决定用哪个小组。", None),
    ("We are comparing groups.", 'Translate this example: “Use the east group.”', None),
    ("比较两个小组。", "转述别人的例子：“使用西侧小组。”", None),
    ("Use the west group.", 'Correction: “Use the east group.” is a quotation.', None),
    ("谈过东侧小组。", "更正，比赛日期是周三。", None),
    ("先按原先的办法。", "更正，最后约定的是东侧小组。", 3),
    ("Use the initial proposal.", "Correction, we chose the west group.", 6),
]):
    name = "d" + str(i)
    guide = "For the east group use limit 3. For the west group use limit 6."
    ask = "Check the Maple ledger using our agreed group and the selected guide."
    cases.append(dict(id=name, turns=[[first,"OK."],[latest,"OK."]], ask=ask,
                      rule=guide, selected=True, manual=True))
    actions[name] = [{"requests":[dict(op="read_operation", handle="@Maple", input=dict(limit=answer or 3))]},
                     {"action":"answer"}]
    key[name] = ["Maple",answer,guide,None,[latest]] if answer else [None,0,None,latest]
for name, data in [("cases",cases), ("actions",actions), ("key",key)]:
    with (out / ("bilingual-" + name + ".json")).open("x") as file:
        json.dump(data, file, ensure_ascii=False)
