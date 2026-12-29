"""Observe synthetic suggestions on a CPU test host. Never submit operations.

From the package root run python3 -B scripts/continuity-eval/field-observation.py
--bundle /private/.../AidesServerTests.xctest --sha256 <digest>
--mirror /private/.../components --synthetic /private/.../input.json.
The component mirror is the one used by Flagship.md. Accepts 1-100 test-only
objects with question and proposal. proposal is {"action":"none"}, {"action":
"ask"}, or {"action":"suggest","table":"tasks","title":"Kite","field":"status",
"sourceQuote":"Tasks","fieldQuote":"status"}. Does not use a scoring key.
"""
import argparse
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

def valid(row):
    if not isinstance(row,dict) or set(row) != {"question","proposal"}:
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
    args = ap.parse_args()
    if not args.mirror.is_dir():
        raise SystemExit("Missing fixture mirror.")
    with args.synthetic.open('rb') as stream:
        content = stream.read(150001)
    try:
        rows = json.loads(content,object_pairs_hook=distinct)
        if len(content)>150000 or not isinstance(rows,list) or not 1<=len(rows)<=100 or not all(map(valid,rows)):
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
    seen = set()
    with tempfile.TemporaryDirectory(prefix="aides-column-observe-") as tmp:
        path = Path(tmp)/"cases.json"
        path.write_bytes(content)
        env["AIDES_FIELD_INPUT"] = str(path)
        with subprocess.Popen(cmd,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True) as run:
            for line in run.stdout:
                match = re.fullmatch(r"field-observe n=(-?\d+) action=(?:ask|none|suggest) (?:[A-Za-z]+=[A-Za-z0-9]+ )+frames=0 receipts=0\n",line)
                if match:
                    index = int(match[1])
                    if index in seen:
                        raise SystemExit("Duplicate observation.")
                    seen.add(index)
                    print(line,end='',flush=True)
    if run.returncode or seen != set(range(-7,len(rows))):
        raise SystemExit("Incomplete CPU observation. Check the bundle, fixture mirror and input shape.")

if __name__ == "__main__":
    main()
