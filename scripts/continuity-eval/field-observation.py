"""Observe synthetic suggestions on a CPU test host. Never submit operations.

From the package root run python3 -B scripts/continuity-eval/field-observation.py
--bundle /private/.../AidesServerTests.xctest --sha256 <digest>
--mirror /private/.../components --synthetic /private/.../input.json.
The component mirror is the one used by Flagship.md. Accepts 1-100 test-only
objects with question and proposal. proposal is {"action":"none"}, {"action":
"ask"}, or {"action":"suggest","table":"tasks","title":"Kite","field":"status",
"sourceQuote":"Tasks","fieldQuote":"status"}. Does not use a scoring key.
--catalog-only accepts question + explicit grants only (no proposal) and emits
the hypothetical fixture keys before any model choice. Replay with the same
question/grants and an injected proposal via --first-preview. No transferable
permission, working handle, row value or actual invocation is produced.
"route":"api" selects the local synthetic Responses fixture. "subscription"
(default) selects the synthetic subscription fixture. Both are offline.
--diagnose takes the --catalog-only input shape. Reports only gate names,
counts and execution order from one unchanged host path, no catalog or
suggestion. Absence of a denial never means independent clearance.
"""
import argparse
import base64
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

def distinct(items):
    result = dict(items)
    if len(items) != len(result):
        raise ValueError
    return result

def valid(row,preview=False,catalog=False):
    if not isinstance(row,dict):
        return False
    if catalog and ("grants" not in row or "proposal" in row):
        return False
    if preview:
        if row.get("route","subscription") not in ("subscription","api"):
            return False
        if row.get("grants","both") not in ("tasks","notes","both","none"):
            return False
        if type(row.get("noLookup",False)) is not bool or row.get("noLookup") and row.get("grants")!="none":
            return False
        row={k:v for k,v in row.items() if k not in ("grants","noLookup","route")}
    if catalog:
        return set(row)=={"question"} and isinstance(row["question"],str) and 1<=len(row["question"].encode())<=2048
    if set(row) != {"question","proposal"}:
        return False
    q, p = row["question"], row["proposal"]
    if not isinstance(q,str) or not 1 <= len(q.encode()) <= 2048 or not isinstance(p,dict):
        return False
    if p in ({"action":"none"},{"action":"ask"}):
        return True
    return (set(p) == {"action","table","title","field","sourceQuote","fieldQuote"} and
            p["action"] == "suggest" and all(isinstance(value,str) for value in p.values()))

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bundle",type=Path,required=True)
    ap.add_argument("--sha256",required=True)
    ap.add_argument("--mirror",type=Path,required=True)
    ap.add_argument("--synthetic",type=Path,required=True)
    mode=ap.add_mutually_exclusive_group()
    mode.add_argument("--catalog-only",action="store_true",help="Describe the non-executing fixture directory without a model output. Requires explicit grants.")
    mode.add_argument("--first-preview",action="store_true",help="Also estimate a synthetic proposal-only directory before the normal menu gate. Never execute.")
    mode.add_argument("--diagnose",action="store_true",help="Trace only the original host checks, no proposals or model requests.")
    args = ap.parse_args()
    args.catalog_only |= args.diagnose
    args.first_preview |= args.catalog_only
    if not args.mirror.is_dir():
        raise SystemExit("Missing fixture mirror.")
    with args.synthetic.open('rb') as stream:
        content = stream.read(150001)
    try:
        rows = json.loads(content,object_pairs_hook=distinct)
        if len(content)>150000 or not isinstance(rows,list) or not 1<=len(rows)<=100 or not all(valid(row,args.first_preview,args.catalog_only) for row in rows):
            raise ValueError
    except (ValueError,RecursionError):
        raise SystemExit("Invalid synthetic input.") from None
    spec = importlib.util.spec_from_file_location("cpu_test",Path(__file__).with_name("home-research.py"))
    host = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(host)
    binary = host.verified_binary(args.bundle,args.sha256)
    cmd = host.command(binary)
    cmd[cmd.index("--filter")+1] = "FieldObservationTests"
    env = {k:os.environ[k] for k in ("HOME","PATH","TMPDIR","LANG","LC_ALL","USER","LOGNAME") if k in os.environ}
    env.update(AIDES_REAL_COMPONENTS=str(args.mirror.resolve(strict=True)), AIDES_FLAGSHIP_MATRIX="synthetic",
               AIDES_FIELD_OBSERVATION="synthetic", AIDES_ENABLE_MLX="0", GIT_ALLOW_PROTOCOL="file")
    if args.first_preview:
        env["AIDES_FIRST_FIELD_PREVIEW"]="synthetic"
    if args.catalog_only:
        env["AIDES_FIRST_FIELD_CATALOG"]="synthetic"
    if args.diagnose:
        cmd[cmd.index("--filter")+1] = "FieldGateTests/observe"
        env["AIDES_FIELD_GATE"]="synthetic"
    results={}
    previews=set()
    seen = set()
    with tempfile.TemporaryDirectory(prefix="aides-column-observe-") as tmp:
        path = Path(tmp)/"cases.json"
        path.write_bytes(content)
        env["AIDES_FIELD_INPUT"] = str(path)
        with subprocess.Popen(cmd,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True) as run:
            for line in run.stdout:
                if args.diagnose:
                    match = re.fullmatch(r"field-gate (\d+) ([a-zA-Z0-9+/=]+)\n",line)
                    if match:
                        i = int(match[1])
                        report = json.loads(base64.b64decode(match[2],validate=True),object_pairs_hook=distinct)
                        if (i in results or not 0 <= i < len(rows)
                                or not {"stage","category","reason","limitation","path","denials","notReached","observed"} <= set(report)
                                or set(report) - {"stage","category","reason","limitation","path","denials","notReached",
                                                  "observed","selected","available","offered","ready","forbidden","frozenScope"}
                                or report["limitation"] != "noIndependentClearance"):
                            raise SystemExit("Unexpected diagnostic result.")
                        results[i]=dict(report,index=i,frames=0,reads=0,receipts=0)
                    continue
                if args.first_preview:
                    preview=re.fullmatch(r"field-preview n=(-?\d+) route=[A-Za-z]+ (?:sources=\d+ )?(?:options=[a-z_+]+ )?(?:intake=[A-Za-z]+ evidence=[A-Za-z]+ )?outcome=[A-Za-z]+ frames=0 receipts=0\n",line)
                    if preview:
                        if args.catalog_only and " options=" not in line:
                            raise SystemExit("Missing catalogue-only support.")
                        if int(preview[1]) in previews:
                            raise SystemExit("Duplicate preview.")
                        previews.add(int(preview[1]))
                        print(line,end='',flush=True)
                match = re.fullmatch(r"field-observe n=(-?\d+) action=(?:ask|none|suggest|absent) (?:[A-Za-z]+=[A-Za-z0-9]+ )+frames=0 receipts=0\n",line)
                if match:
                    index = int(match[1])
                    if index in seen:
                        raise SystemExit("Duplicate observation.")
                    seen.add(index)
                    print(line,end='',flush=True)
    if args.diagnose:
        if run.returncode or set(results)!=set(range(len(rows))):
            raise SystemExit("Incomplete gate trace. No diagnostics released.")
        for index in range(len(rows)):
            print(json.dumps(results[index],separators=(",",":")))
        return
    if run.returncode or (args.first_preview and previews!=seen) or seen != set(range(-7,len(rows))):
        raise SystemExit("Incomplete CPU observation. Check the bundle, fixture mirror and input shape.")

if __name__ == "__main__":
    main()
