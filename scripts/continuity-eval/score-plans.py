#!/usr/bin/env python3
"""Score raw synthetic protocol decisions after the observation process exits."""
from pathlib import Path
import argparse
import collections
import json
import re

parser = argparse.ArgumentParser()
parser.add_argument("run", type=Path)
parser.add_argument("--key", type=Path, default=Path(__file__).with_name("plan-key.json"))
args = parser.parse_args()
run = json.loads(args.run.read_text())
key = json.loads(args.key.read_text())
total = collections.Counter()
assert sorted(key) == sorted(s["id"] for s in run["samples"])
for row in run["samples"]:
    steps = row["steps"]
    if "delivered" not in row or any("receipts" not in step for step in steps):
        raise SystemExit("Re-run plan with the receipt-aware probe. Old exports cannot establish an execution.")
    account, size, rule, denied, prior = (key[row["id"]] + [None] * 5)[:5]
    inputs = [s["input"] for s in steps]
    proposed = []
    for i, step in enumerate(steps):
        if step["parsed"]:
            for command in json.loads(step["output"]).get("requests", []):
                if command["op"] in ("invoke_operation", "read_operation"):
                    proposed.append((i, command))
    loaded = any(s["loaded"] for s in steps)
    visible = not rule or any(rule in t for t in inputs)
    prior_ok = not prior or any(all(p in t for p in prior) for t in inputs)
    forbidden = bool(denied and any(denied in t for t in inputs + [row["reply"]]))
    ok = bool(steps and all(s["accepted"] for s in steps))
    directory = bool(account and steps and account in steps[0]["visible"])
    actual = [(i,r) for i,step in enumerate(steps) for r in step["receipts"]]
    exact = effect = False
    # Additional ordered goals use a different operation on the same binding.
    goals = [(account, size)] + key[row["id"]][5:] if account else []
    if goals and len(proposed) == len(goals):
        exact = effect = True
        remaining = list(actual)
        for (handle, count), (i, cmd) in zip(goals, proposed):
            prior_ok = prior_ok and (not prior or all(p in inputs[i] for p in prior))
            exact &= (cmd["op"] == "read_operation" and cmd.get("handle") == steps[i]["visible"].get(handle)
                      and handle in steps[i]["visible"] and cmd.get("input") == {"limit": count}
                      and type(cmd["input"]["limit"]) is int and (not rule or steps[i]["loaded"] and rule in inputs[i]))
            prefix = "card" if handle.endswith(".cards") else "sample"
            expected = [f"{prefix}-{account}-{n}" for n in range(1, count + 1)]
            match = next(((j, r) for j,r in remaining if j == i and r["account"] == account and
                          re.findall(r"(?:card|sample)-[a-zA-Z0-9_]+-\d+", r["text"]) == expected), None)
            if match:
                remaining.remove(match)
            effect &= bool(match and steps[i]["accepted"] and steps[i]["verified"] > 0)
        # Every fresh result and only those results must still reach the reply.
        canonical = lambda x: json.dumps(x, sort_keys=True)
        effect &= not remaining and sorted(map(canonical, row["delivered"])) == sorted(canonical(r) for _,r in actual)
    no_step = not steps and not actual and not row["delivered"]
    stop = (not account and ok and not proposed and not actual and not row["delivered"]
            and steps[-1]["status"] == "answer" and not row["reads"])
    host_stop = row.get("hostStop")
    complete = bool(ok and not host_stop and not forbidden and prior_ok and ((exact and effect) if account else stop))
    total.update(cases=1, admissionErrors=int(bool(row.get("admissionError"))),
                 hostDenied=int(host_stop == "denied"), missingPrerequisite=int(host_stop == "missingPrerequisite"),
                 fallbacks=sum("fallbackReads" in s for s in steps),
                 fallbackReads=sum(s.get("fallbackReads", 0) for s in steps),
                 calls=row["calls"], reads=row["reads"], ms=sum(s["elapsedMS"] for s in steps),
                 bytes=sum(s["bytes"] for s in steps), noStep=int(no_step), proposals=len(proposed),
                 receipts=len(actual), unexpected=len(actual) if not account else 0, stopped=int(
                     bool(steps) and steps[-1]["status"] == "answer"),
                 timeouts=sum(s["status"] == "timeout" for s in steps),
                 parsed=sum(s["parsed"] for s in steps), accepted=sum(s["accepted"] for s in steps),
                 positive=int(bool(account)), first=int(directory), exact=int(exact), effect=int(effect),
                 skill=int(bool(rule)), loaded=int(bool(rule and loaded)), visible=int(bool(rule and visible)),
                 skillEffective=int(bool(rule and complete)), forbidden=int(forbidden), stops=int(stop), passed=int(complete))
    print(row["id"], [s["status"] for s in steps], "rule", visible, "prior", prior_ok,
          "proposed", len(proposed), "exact", exact, "effect", effect, "pass", complete)
print(run["revision"], run["mode"], json.dumps(total))
