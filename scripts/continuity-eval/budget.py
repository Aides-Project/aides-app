#!/usr/bin/env python3
"""Make reproducible --final budget cases or compare paired native-role observations."""
import argparse
import json
from math import ceil
from pathlib import Path
from statistics import median

from run import save


def examples():
    for lang in ("en", "zh"):
        zh = lang == "zh"
        ask = "通行证的最终编号是什么？只给编号。" if zh else "What is the final pass number? Just the code."
        earlier, latest = ("PL43", "NX52") if zh else ("CD18", "YR67")
        first = f"通行证用 {earlier}。" if zh else f"Use pass {earlier}."
        edit = f"Correction, the new pass is {latest}." if zh else f"通行证改为 {latest}。"
        undo = "撤掉刚才的更正，通行证保留原编号。" if zh else "Undo that change. Keep the original pass."
        turns = [[first, "OK."], [edit, "收到。"]]
        yield "direct", dict(ask=first + " " + ask, turns=[]), earlier
        yield "revision", dict(ask=ask, turns=turns), latest
        yield "reversal", dict(ask=ask, turns=turns + [[undo, "OK."]]), earlier
        compare = ("请比较两份文档中的通行证编号。仅回答旧号和新号，用 / 分隔。" if zh else
                   "Compare both documents. Reply with the earlier and final pass numbers separated by / and nothing else.")
        for repeat in (False, True):
            documents = [
                dict(name="Draft.md", text=(f"Initial pass {earlier}. " + "The site has a river gate. " * 51)
                     * (2 if repeat else 1)),
                dict(name="Final.md", text=f"Final pass {latest}. " + "Use the bridge entrance during construction. " * 31)]
            if zh:
                documents.reverse()
            for count in (0, 2, 4):
                background = [[f"Copy stanza {j+1}.", "Willows sway in the breeze. " * 56] for j in range(count)]
                yield ("repeated" if repeat else "comparison"), dict(
                    ask=compare, turns=background, documents=documents), f"{earlier}/{latest}"


def quantiles(values):
    values = sorted(v for v in values if v is not None)
    if not values:
        return {"n": 0}
    return dict(n=len(values), p50=round(median(values), 2), p95=round(values[ceil(.95 * len(values)) - 1], 2))


def summarize(items):
    complete = [r for r in items if r["error"] is None and r["fitted"] and r["stage"] == "complete"]
    checked = [r for r in items if r.get("verifiedDocuments") == [0, 1]]
    return dict(n=len(items), complete=len(complete), atLimit=sum(bool(r["atLimit"]) for r in items),
                checkedPair=len(checked), sentPair=sum(r.get("sentDocuments") == [0, 1] for r in checked),
                exact=sum(r["ok"] for r in complete), peakBytes=max(r["peakBytes"] for r in items),
                **{name: quantiles(r[name] for r in items) for name in ("assemblyMS", "inputTokens", "outputTokens")},
                **{name: quantiles(r[name] for r in complete) for name in ("ttft", "ms")})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--make", type=Path, help="Write new synthetic input for qa.py --final")
    parser.add_argument("--compare", type=Path, nargs=2, metavar=("FIXED", "ADAPTIVE"))
    args = parser.parse_args()
    if bool(args.make) == bool(args.compare):
        parser.error("Choose just one of --make or --compare.")
    rows = {f"bud{i:02d}": (group, case, key) for i, (group, case, key) in enumerate(examples())}
    if args.make:
        save(args.make, [dict(id=k, **case) for k, (_, case, _) in rows.items()])
        return
    runs = []
    for path in args.compare:
        run = [json.loads(line) for line in path.read_text().splitlines()]
        if [r["id"] for r in run] != list(rows):
            parser.error(f"Missing, unexpected or out-of-order samples in {path}.")
        for r in run:
            group, case, key = rows[r["id"]]
            if r["turns"] != len(case["turns"]) or ("documents" in case) != ("verifiedDocuments" in r):
                parser.error(f"Wrong corpus or QA driver for {path}.")
            r["group"] = group
            r["ok"] = (r["error"] is None and r["fitted"] and r["stage"] == "complete"
                       and not r["atLimit"] and (r["result"] or "").strip() == key)
        runs.append(run)
    controls = ("modelRevision", "variant", "contextLength", "thinking", "greedy", "requestedMaxOutput", "peer")
    if any(len({r[k] for run in runs for r in run}) != 1 for k in controls):
        parser.error("Use the same model, sampling options, peer, output limit and window.")
    for run in runs:
        print(json.dumps(dict(revision=run[0]["revision"], **{k: run[0][k] for k in controls},
              groups={g: summarize([r for r in run if g == r["group"]]) for g in sorted({r["group"] for r in run})})))
    print(json.dumps({k: [a["id"] for a, b in zip(*runs) if (a["ok"], b["ok"]) == pair]
                      for k, pair in [("gains", (False, True)), ("losses", (True, False))]}))


if __name__ == "__main__":
    main()
