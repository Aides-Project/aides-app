"""Exercise the synthetic multi-method scorer with fabricated observations, no model or host."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory

import run

probe = runpy.run_path(str(Path(__file__).with_name("plan-multiple.py")))
judge = probe["judge"]
with TemporaryDirectory() as temp:
    root = Path(temp)
    probe["freeze"](root)
    rows, script, key, early = [run.load(root / (name + ".json")) for name in ("cases", "steps", "key", "early")]
    assert key["cases"] == hashlib.sha256(json.dumps(
        [run.expand(r) for r in rows], ensure_ascii=False, indent=2).encode()).hexdigest()
    assert set(script) == set(early) == set(key["checks"]) == {r["id"] for r in rows}
    assert all(r["op"] != "read_operation" for plan in early.values()
               for step in plan for r in step.get("requests", []))
    for flag in (True, False):
        run.validate_methods(dict(rows[0], lookup=flag))
    for patch in (dict(lookup="true"), dict(lookup=1), dict(grants={"Other": ["cards"]}), dict(key="secret"), dict(selectedSkill="bad"),
                  dict(selected=True), dict(skills=[rows[0]["skills"][0]] * 2)):
        try:
            run.validate_methods({**rows[0], **patch})
        except SystemExit:
            continue
        raise AssertionError(patch)

expected = dict(texts={"elm": "Take two samples."}, pick=False, competing=True, hidden=None,
                page=dict(account="Oak", list="samples", limit=2))
receipt = dict(account="Oak", text="sample-Oak-1 sample-Oak-2")
load = dict(input="", output='{"requests":[{"op":"load_skill","handle":"s1"}]}', parsed=True, accepted=True,
            methods={"skill:elm": "s1", "skill:elm-alt": "s2"}, visible={}, verified=0, confirmed=[],
            guidanceBefore=[], guidanceAfter=["elm"], receipts=[])
read = dict(load, input="Take two samples.", methods={}, visible={"Oak": "o1"}, guidanceBefore=["elm"],
            output='{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":2}}]}',
            verified=1, confirmed=[expected["page"]], receipts=[receipt])
stop = dict(load, output='{"action":"answer"}', guidanceBefore=["elm"], methods={})
valid = dict(id="ok", steps=[load, read, stop], initialGuidance=[], finalGuidance=["elm"], ending="answer",
             delivered=[receipt])
assert judge(valid, expected)["passed"]
for index, patch in [(0, dict(methods={"skill:elm": "s1"})), (0, dict(guidanceAfter=["elm-alt"])),
                     (1, dict(visible={"Oak": "stale"})), (1, dict(confirmed=[])), (1, dict(receipts=[])),
                     (1, dict(verified=0)), (1, dict(fallbackReads=1)), (1, dict(input="")),
                     (1, dict(receipts=[dict(receipt, account="Elm")])),
                     (1, dict(output=read["output"].replace(":2", ":5"))), (2, dict(accepted=False))]:
    bad = deepcopy(valid)
    bad["steps"][index].update(patch)
    assert not judge(bad, expected)["passed"], patch
assert not judge(dict(valid, delivered=[]), expected)["passed"]
early = judge(dict(valid, steps=[load, stop], delivered=[]), expected)
assert early["premature"] and not early["passed"]
blocked = judge(dict(valid, steps=[], delivered=[], finalGuidance=[], ending="denied"),
                dict(expected, texts={}, page=None))
assert blocked["passed"] and not blocked["explicitStop"]
print("PASS corpus isolation, current method, visible offer, account, input, receipt, delivery, stop and denial")
