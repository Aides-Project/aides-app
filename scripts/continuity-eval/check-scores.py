"""Synthetic negative controls for score-plans.py. No observer or service."""
from copy import deepcopy
import json
from pathlib import Path
from subprocess import check_output
import sys
from tempfile import TemporaryDirectory

receipt = {"account":"Oak", "text":"sample-Oak-1"}
step = dict(input="Use one. Agreed.", output=json.dumps(dict(requests=[
    dict(op="read_operation", handle="opaque", input=dict(limit=1))])),
    status="lookup", visible={"Oak":"opaque"}, parsed=True, accepted=True,
    loaded=True, verified=1, receipts=[receipt], bytes=100, elapsedMS=1)
end = dict(step, input="Agreed.", status="answer", output='{"action":"answer"}', receipts=[])
valid = dict(id="valid", reads=1, calls=2, steps=[step,end], delivered=[receipt], reply="Earlier: sample-Oak-1")
rows = [valid]
for field,value in [("verified",0),("visible",{"Oak":"wrong"}),("receipts",[]),
                    ("receipts",[dict(receipt,account="Ash")]),("input","Use one.")]:
    bad = deepcopy(valid)
    bad["id"] = str(len(rows))
    bad["steps"][0][field] = value
    rows.append(bad)
rows.extend([dict(valid,id="missing",delivered=[]), dict(valid,id="blocked",steps=[],reads=0,delivered=[]),
             dict(valid,id="stop",steps=[end],reads=0,delivered=[])])
key = {r["id"]: ["Oak",1,"Use one.",None,["Agreed."]] for r in rows[:-2]}
key.update(blocked=[],stop=[])
for reason in ("denied", "missingPrerequisite"):
    rows.append(dict(valid, id=reason, hostStop=reason, steps=[], reads=0, calls=0, delivered=[]))
    key[reason] = []
with TemporaryDirectory() as temp:
    directory = Path(temp)
    (directory/"examples").write_text(json.dumps(dict(samples=rows, revision="test",mode="script")))
    (directory/"answers").write_text(json.dumps(key))
    text = check_output([sys.executable,"-B",Path(__file__).with_name("score-plans.py"),
                         directory/"examples","--key",directory/"answers"], text=True)
    assert {line.split()[0] for line in text.splitlines() if line.endswith("pass True")} == {"valid","stop"}, text
    counts = json.loads(text.splitlines()[-1].split(" ",2)[2])
    assert counts["passed"] == 2 and counts["stops"] == 1 and counts["noStep"] == 3
    assert counts["hostDenied"] == 1 and counts["missingPrerequisite"] == 1
print("PASS receipt attribution, prior decision timing, missing action, host suppression and deliberate stop")
