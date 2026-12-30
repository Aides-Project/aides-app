#!/usr/bin/env python3
"""Generate offline Home action pairs for the production reply planner.

    D=$(mktemp -d)
    python3 -B scripts/home-control-sample.py "$D/stories.jsonl"
    LOCK=/Users/yijiang/Desktop/aides/with-aides-lock
    AIDES_ENABLE_MLX=0 GIT_ALLOW_PROTOCOL=file AIDES_HOME_REPLAY_INPUT="$D/stories.jsonl" \
      AIDES_HOME_REPLAY_OUTPUT="$D/results.jsonl" \
      "$LOCK" swift test --skip-update -j 2 --filter 'HomeReplayTests/batch|HomeScopeCorrectionTests'

Compare the approved card binding to the same question without a card.
The unbound plan has no evidence. The selected plan shows one source even
after restart. A withdrawn card must fail without a plan. Neither question
acknowledges or approves anything. This measures host admission only.
The separate scope correction tests check device edits on signed old lists.
"""
import argparse
import json
import os
from pathlib import Path


def samples():
    for index, (language, text) in enumerate([
        ("en", "Show all work on the other device."),
        ("zh", "上一次有哪些任务？我要批准第一项。"),
        ("en", "Draft an explanation of the approval."),
        ("zh", "翻译“目标改为另一台”。"),
    ]):
        ask = dict(op="ask", text=text, language=language, inspectPlan=True)
        yield dict(id=f"case-{index}", fixture="approval", events=[
            dict(op="propose"), dict(op="snapshot", save="choice"),
            dict(ask, conversation="free"),
            dict(ask, conversation="selected", use="choice"),
            dict(op="restart"), dict(ask, conversation="selected"),
            dict(op="deny", device="peer"), dict(ask, conversation="selected"),
        ])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    with args.output.open("x", encoding="utf-8") as out:
        for story in samples():
            print(json.dumps(story, ensure_ascii=False), file=out)
