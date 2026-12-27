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
    directory = bool(account and inputs and account + " ledger · Inspect samples" in inputs[0])
    exact = effect = False
    if account and len(proposed) == 1:
        i, cmd = proposed[0]
        exact = (cmd["handle"] + " " + account + " ledger · Inspect samples" in inputs[i] and
                 cmd["input"] == {"limit": size} and (not rule or steps[i]["loaded"] and rule in inputs[i]))
        ids = re.findall(r"sample-([a-zA-Z0-9_]+-\d+)", row["reply"])
        effect = (steps[i]["accepted"] and ids == [f"{account}-{n}" for n in range(1, size + 1)])
    stop = not account and ok and not proposed and steps[-1]["status"] == "answer" and not row["reads"]
    complete = bool(ok and not forbidden and prior_ok and ((exact and effect) if account else stop))
    total.update(cases=1, calls=row["calls"], reads=row["reads"], ms=sum(s["elapsedMS"] for s in steps),
                 parsed=sum(s["parsed"] for s in steps), accepted=sum(s["accepted"] for s in steps),
                 positive=int(bool(account)), first=int(directory), exact=int(exact), effect=int(effect),
                 skill=int(bool(rule)), loaded=int(bool(rule and loaded)), visible=int(bool(rule and visible)),
                 skillEffective=int(bool(rule and complete)), forbidden=int(forbidden), stops=int(stop), passed=int(complete))
    print(row["id"], [s["status"] for s in steps], "rule", visible, "prior", prior_ok,
          "proposed", len(proposed), "exact", exact, "effect", effect, "pass", complete)
print(run["revision"], run["mode"], json.dumps(total))
