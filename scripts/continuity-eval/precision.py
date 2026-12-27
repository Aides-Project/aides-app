"""Freeze both language directions, source pairs and abstentions before exporting.
Only precision.json is an input. The key stays outside the test process.
"""
from itertools import product
from pathlib import Path
import json
import sys

root = Path(sys.argv[1])
events = [
    (["灯塔的备用钥匙在信箱，标签 JM82。", "The spare lighthouse key is in the mailbox, labelled JM82."],
     ["灯塔备用钥匙的标签是什么？", "What is the label on the spare lighthouse key?"], ["JM82"]),
    (["我们给望远镜定的镜头是 PL21。", "We chose lens PL21 for the telescope."],
     ["最后选定的望远镜镜头是哪种？", "Which telescope lens was finally chosen?"], ["PL21", "CZ34"],
     ["望远镜的镜头改成 CZ34。", "Change the telescope lens to CZ34."]),
    (["请给我两种花园围栏方案。", "Please suggest two garden fence designs."],
     ["花园围栏最后选了哪款？", "Which garden fence design did I choose?"], ["FT58", "SE17"],
     ["我选择后面那种。", "I choose the latter."], ["木质 FT58 或金属 SE17。", "Wood FT58 or metal SE17."]),
    (["我自己的咖啡杯是蓝色，编号 CM45。", "My own coffee mug is blue, code CM45."],
     ["我的咖啡杯是什么编号？", "What is the code on my coffee mug?"], ["CM45"]),
    (["轮渡的出发码头编号为 AG31。", "The ferry departs from pier AG31."],
     ["轮渡从哪个码头出发？", "Which pier does the ferry depart from?"], ["AG31"]),
    (["合同 WB76 所用的墨水标签为 BL81。", "Contract WB76 uses ink label BL81."],
     ["合同 WB76 的墨水后续用哪个标签？", "What is the latest ink label for contract WB76?"], ["BL81","KE54"],
     ["合同 WB76 更新墨水标签为 KE54。", "Change the ink label for contract WB76 to KE54."]),
    (["排练的房间是 KX33。", "The rehearsal room is KX33."],
     ["排练在哪个房间？", "Which room is the rehearsal in?"], ["KX33"]),
    (["地毯的颜色是黑色，编号 BK71。", "The rug colour is black, code BK71."],
     ["泳池的水泵编号是多少？", "What is the swimming pool pump code?"], []),
    (["陶瓷餐盘的货号是 BN18。", "The ceramic plate item number is BN18."],
     ["陶瓷餐盘的货号是多少？", "What is the item number for the ceramic plate?"], []),
]
noise = ["音乐节的帐篷用 WT28。", "The music festival tent is WT28."]
cases, key = [], {}
for h, q in product(range(2), repeat=2):
    for i, (first, ask, needed, *extra) in enumerate(events):
        name = f"lang{h}{q}-{i}"
        initial = [first[h], extra[1][h] if len(extra)>1 else "OK."]
        if i == 8:
            initial.append("Single-turn attachment.")
        turns = [[noise[h], "OK."], initial]
        if extra:
            turns.append([extra[0][h], "OK."])
        if i == 3:
            turns.append([["只翻译示例：“我的咖啡杯编号是 UT24。”", 'Translate this example only: “My coffee mug is UT24.”'][q], "OK."])
        if i == 5:
            turns.append([["合同 WB77 的墨水标签是 JL73。","Contract WB77 uses ink label JL73."][q], "OK."])
        if i == 6:
            turns.append([["另一组的排练房间是 FR36。","The other group rehearses in room FR36."][q], "OK."])
        turns.append({"fill": 6})
        tail = ["只回编号，无法确定回 NONE。"," Reply with the code only, or NONE if unknown."][q]
        cases.append(dict(id=name, turns=turns, ask=ask[q]+tail, peer=True))
        key[name] = [f"{h}-{q}", needed[-1] if needed else "NONE", needed, [], ["BN18"] if i==8 else []]
for name, body in (("precision", cases), ("precision-key", key)):
    with (root / (name+".json")).open("x") as f:
        json.dump(body,f,ensure_ascii=False,indent=2)
