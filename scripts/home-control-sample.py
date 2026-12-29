#!/usr/bin/env python3
"""Write the small synthetic Home control replay to a new JSONL file.

Use an isolated package with cached dependencies. At its root run

    D=$(mktemp -d)
    python3 -B scripts/home-control-sample.py "$D/stories.jsonl"
    export AIDES_HOME_CONTROL_INPUT="$D/stories.jsonl"
    LOCK=/Users/yijiang/Desktop/aides/with-aides-lock
    AIDES_ENABLE_MLX=0 AIDES_HOME_CONTROL_OUTPUT="$D/injected.jsonl" \
      AIDES_HOME_CONTROL_EXPORT="$D/questions.json" \
      "$LOCK" swift test --skip-update -j 2 --filter 'HomeControlReplayTests/batch'

Only questions.json goes to independent offline QA. Use the existing
scripts/continuity-eval/qa.py with --cases "$D/questions.json" and
--out "$D/answers.jsonl" (no --final). Keep the model and GPU separate
from this CPU test. For a hand-built proposal file use one JSON object
per question with the exported id and a single label in result.

    AIDES_ENABLE_MLX=0 AIDES_HOME_CONTROL_OUTPUT="$D/reviewed.jsonl" \
      AIDES_HOME_CONTROL_ANSWERS="$D/answers.jsonl" \
      "$LOCK" swift test --skip-build --filter 'HomeControlReplayTests/batch'

Each story uses HomeReplay task seeds and one synthetic conversation.
Use ask to establish the prior scope, then probe for the current question.
Optional restart, revoke, pauseTaskSource, excludeTask, startTask or
failTask events after probe simulate changes before final review. Only
explicit fixture events can mutate the isolated database. No probe is saved.
The proposal field is an injected test input, ignored in answers mode.

Read proposed separately from decision and reason. Only verified edits
report total and shown (synthetic labels for the visible page). Zero is
a verified count. Missing counts are unknown. The model never sees a
prior question, title, answer, device inventory, member or proposal.
This checks one suggestion and host proof, not a multi-turn model session.
Unrecognized or composite edits, new restrictions, named tasks, unsupported
scopes and ambiguous devices cannot broaden the previous list.
"""
import argparse
import json
import os
from pathlib import Path


def samples():
    tasks = [
        dict(id=key, title="Private fixture", device=origin, target=target, status=status)
        for key, origin, target, status in [
            ("a", "owner", "owner", "failed"),
            ("b", "owner", "peer", "failed"),
            ("c", "peer", "peer", "failed"),
            ("d", "owner", "peer", "queued"),
        ]
    ]
    prior = {"op": "ask", "text": "List failed tasks from Studio assigned to MacBook"}
    for index, (ask, choice, changes) in enumerate([
        ("总共多少项？", "keep", []),
        ("Set the origin to MacBook.", "replaceOrigin", []),
        ("把目标设备改为 Studio。", "replaceTarget", []),
        ("Clear the origin filter.", "clearOrigin", []),
        ("解除目标设备限制。", "clearTarget", []),
        ("Set the status filter to queued.", "requeryStatus", []),
        ("状态改为已完成。", "requeryStatus", []),
        ("I meant Studio.", "clarify", []),
        ("排除从 Studio 发起的任务。", "replaceOrigin", []),
        ("Switch the target to Studio.", "replaceOrigin", []),
        ("状态改为排队。", "requeryStatus", [{"op": "startTask", "task": "d"}]),
        ("Set the origin to MacBook.", "replaceOrigin", [{"op": "revoke"}]),
    ]):
        yield dict(id=f"case-{index}", fixture="tasks", tasks=tasks, proposal=choice,
                   events=[prior, {"op": "restart"}, {"op": "probe", "text": ask}, *changes])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    with args.output.open("x", encoding="utf-8") as out:
        for story in samples():
            print(json.dumps(story, ensure_ascii=False), file=out)
