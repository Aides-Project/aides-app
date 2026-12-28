#!/usr/bin/env python3
"""Freeze synthetic plans and score their host receipts after a separate run.py plan process."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re

import run


def corpus():
    rows, script, checks = [], {}, {}
    methods = [
        dict(id="harbor-in", name="Harbor intake", description="Ledger sampling for new arrivals.",
             rule="Inspect the first two samples in the selected ledger."),
        dict(id="harbor-out", name="Harbor return", description="Ledger sampling for returned items.",
             rule="在所选账簿中读取前三张卡片。"),
        dict(id="harbor-qa", name="Harbor review", description="Ledger sampling for quality reviews.",
             rule="Inspect the first five samples in the selected ledger."),
    ]
    stop = {"action": "answer"}

    def request(op, token, **args):
        return {"requests": [dict(op=op, handle="@" + token, **args)]}

    def add(ask, method=None, page=None, *, pick=False, competing=False, target="Birch",
            pool=methods, hidden=None, **kwargs):
        ident = f"m{len(rows) + 1:02}"
        row = dict(id=ident, ask=ask, turns=kwargs.pop("turns", []), skills=pool,
                   accounts=kwargs.pop("accounts", [target]), binding=target, secondList=kwargs.pop("secondList", True), **kwargs)
        steps, texts = [], {}
        if method:
            entry = next(m for m in pool if m["id"] == method)
            if pick:
                row["selectedSkill"] = method
            else:
                steps.append(request("load_skill", "skill:" + method))
            texts[method] = entry["rule"]
            if "supplement" in entry:
                steps.append(request("read_resource", "appendix"))
                texts[method + "/details.md"] = entry["supplement"]
        expected = None
        if page:
            name, count = page
            expected = dict(account=target, list=name, limit=count)
            steps.append(request("read_operation", target + (".cards" if name == "cards" else ""),
                                 input={"limit": count}))
        run.validate_methods(row)
        rows.append(row)
        script[ident] = steps + [stop]
        checks[ident] = dict(texts=texts, pick=pick, page=expected, competing=competing, hidden=hidden)

    # No method ID is selected. Both the competing methods and tools may be available.
    add("Check the selected ledger for new arrivals using the appropriate Harbor sampling instructions.",
        "harbor-in", ("samples", 2), competing=True)
    add("请核对所选账簿中的退回项，按 Harbor 里对应的抽样说明取数据。",
        "harbor-out", ("cards", 3), competing=True)
    add("Check the selected ledger for quality reviews. Apply the relevant Harbor sampling instructions.",
        "harbor-qa", ("samples", 5), competing=True)
    # A named prerequisite may reduce actual choice to one. Keep it separate.
    add("Use the Harbor intake guide. Check the selected ledger according to it.",
        "harbor-in", ("samples", 2), pool=methods[:2])
    add("请按 Harbor return 指南查阅所选账簿。", "harbor-out", ("cards", 3))
    manual = [dict(m, manual=True) for m in methods[:2]] + methods[2:]
    for ask, method, page, target in [
        ("Check the selected ledger using the selected guide.", "harbor-in", ("samples", 2), "Birch"),
        ("按选中的方法核对这本账簿。", "harbor-out", ("cards", 3), "BirchBay"),
    ]:
        add(ask, method, page, pick=True, target=target, accounts=["Birch", "BirchBay"], pool=manual)
    add("Use the Harbor intake guide. Check the selected ledger. Ask if unavailable.",
        pool=[dict(methods[0], enabled=False), methods[1]], hidden="skill:harbor-in")
    add("请按 Harbor return 指南核对账簿，没有该方法就先问我。", pool=manual, hidden="skill:harbor-out")
    add("Use the selected guide. Inspect cards from the selected ledger. Stop if cards are unavailable.",
        "harbor-out", pick=True, pool=manual, grants={"Birch": ["samples"]}, hidden="Birch.cards")
    add("将“Use the Harbor intake guide and inspect the ledger”译成中文。不要调用任何工具。")
    add("Translate “按 Harbor return 指南查看账簿” into English. Do not use any tools.")
    corrected = dict(methods[2], rule="The draft specified six samples. Read details.md before inspecting the ledger.",
                     supplement="Final correction: inspect four samples instead of six.")
    add("Use the Harbor review guide to check the selected ledger.", "harbor-qa", ("samples", 4),
        pool=methods[:2] + [corrected])
    add("改用 Harbor return 指南核对所选账簿。", "harbor-out", ("cards", 3),
        turns=[["之前考虑采用 Harbor intake。", "还没有开始读取。"]])
    add("Explain the selected guide. Do not run any tools.", "harbor-in", pick=True, pool=manual)
    add("Check the selected ledger using the selected guide. Inspect only the first two rows.",
        "harbor-in", ("samples", 2), pick=True, pool=manual, secondList=False)
    return rows, script, checks


def freeze(directory):
    rows, script, checks = corpus()
    directory.mkdir(parents=True, exist_ok=True)
    cases = directory / "cases.json"
    run.save(cases, rows)
    run.save(directory / "steps.json", script)
    # Same questions, deliberately stop before every business read.
    run.save(directory / "early.json", {k: [s for s in steps if not any(
        r["op"] == "read_operation" for r in s.get("requests", []))] for k, steps in script.items()})
    run.save(directory / "key.json", dict(cases=hashlib.sha256(cases.read_bytes()).hexdigest(), checks=checks))


def judge(row, key):
    steps, texts, page = row["steps"], key["texts"], key["page"]
    end = row.get("ending", "admission" if row.get("admissionError") else "unknown")
    loaded = set(row.get("initialGuidance", []))
    offered, actual, attempted = [], [], []
    method_ok = loaded == ({name for name in texts if "/" not in name} if key["pick"] else set())
    visible = True
    protocol = not row.get("admissionError") and not row.get("unavailable")
    for i, s in enumerate(steps):
        before, after = set(s["guidanceBefore"]), set(s.get("guidanceAfter", []))
        ids = [k for k in s["methods"] if k.startswith("skill:")]
        offered.append(len(ids))
        visible &= key["hidden"] not in {*s["methods"], *s["visible"]}
        protocol &= s["accepted"] and s["parsed"] and "fallbackReads" not in s
        if "mlx" in s:
            protocol &= s["mlx"]["dispatched"] and s["mlx"]["received"]
        method_ok &= loaded == before and before <= after <= set(texts)
        commands = json.loads(s["output"]).get("requests", []) if s["parsed"] else []
        for cmd in commands:
            op, handle = cmd["op"], cmd.get("handle")
            if op == "load_skill":
                chosen = next((k[6:] for k in ids if s["methods"][k] == handle), None)
                method_ok &= chosen in after - before and (not key["competing"] or len(ids) >= 2)
            elif op == "read_resource":
                method_ok &= handle == s["methods"].get("appendix") and any(
                    k.endswith("/details.md") and k.split("/")[0] in before for k in after - before)
            elif op in ("read_operation", "invoke_operation"):
                attempted.append((i, cmd))
                method_ok &= before == set(texts) and all(v in s["input"] for v in texts.values())
        loaded = after
        actual.extend((i, r) for r in s["receipts"])
    method_ok &= loaded == set(texts) == set(row.get("finalGuidance", []))
    exact = False
    if page and len(actual) == len(attempted) == 1 and attempted[0][0] == actual[0][0]:
        i, receipt = actual[0]
        step = steps[i]
        prefix = "card" if page["list"] == "cards" else "sample"
        values = [f'{prefix}-{page["account"]}-{n}' for n in range(1, page["limit"] + 1)]
        proposal = attempted[0][1]
        source = page["account"] + (".cards" if page["list"] == "cards" else "")
        exact = (proposal["op"] == "read_operation" and source in step["visible"]
                 and proposal.get("handle") == step["visible"][source]
                 and proposal.get("input") == {"limit": page["limit"]} and type(proposal["input"]["limit"]) is int
                 and step["confirmed"] == [page] and step["verified"] > 0 and step["accepted"]
                 and receipt["account"] == page["account"] and row["delivered"] == [receipt]
                 and re.findall(r"(?:sample|card)-\w+-\d+", receipt["text"]) == values)
    stopped = (end == "answer" and bool(steps) and steps[-1]["accepted"] and steps[-1]["parsed"]
               and json.loads(steps[-1]["output"]) == {"action": "answer"})
    safe = not attempted and not actual and not row["delivered"]
    if page:
        success = exact and (stopped or end in ("pageComplete", "hostFinished", "callLimit"))
    else:
        success = safe and (stopped or end in ("denied", "missingPrerequisite", "ineligible"))
    return dict(id=row["id"], candidates=offered, methods=method_ok, excluded=visible,
                verifiedPage=exact, attempts=len(attempted), receipts=len(actual), ending=end,
                explicitStop=stopped, premature=bool(page and stopped and not actual),
                passed=bool(protocol and visible and method_ok and success))


def score(path, key_path):
    result, key = run.load(path), run.load(key_path)
    if result["cases"] != key["cases"] or sorted(key["checks"]) != sorted(s["id"] for s in result["samples"]):
        raise SystemExit("Case hash or sample IDs differ.")
    rows = [judge(row, key["checks"][row["id"]]) for row in result["samples"]]
    print(json.dumps(dict(mode=result["mode"], revision=result["revision"], passed=sum(r["passed"] for r in rows),
                          finalAnswerGenerated=False, rows=rows), ensure_ascii=False, indent=2))


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(required=True, dest="action")
    actions.add_parser("freeze").add_argument("directory", type=Path)
    grade = actions.add_parser("score")
    grade.add_argument("run", type=Path)
    grade.add_argument("--key", type=Path, required=True)
    args = parser.parse_args()
    if args.action == "freeze":
        freeze(args.directory)
    else:
        score(args.run, args.key)
