"""Deterministic, offline-only responses for the synthetic history exercise."""

import json
import re

QUESTIONS = {
    "short": "Translate into English: 早上好。",
    "autonomous": ("In my workshop notes, what are Willow's pickup code, original and final seat counts, "
                   "and handover location? Also give the stage manager's parcel tag. Keep it short."),
    "compress": ("Use the context document to compress the first workshop exchange, preserving its "
                 "original decisions. Only report what was actually saved."),
    "follow-up": "柳树工坊最早计划和最后确认的座位各是多少？交接地点和接车代号呢？",
    "restore": ("Restore the first workshop exchange from the context document summary to its original form. "
                "If there is no such summary, say so. Do not change any other entry."),
}

_NOTE = "Offline rehearsal. Willow pickup TERN-824, originally 47 seats."
_RECENT = "Offline rehearsal. Willow changed to 31 seats; handover at the north tower."
_CORRECTION = "Workshop notebook entry 5. 更正：柳树工坊（Willow）最终需要 31 个座位，原计划作废。交接地点是北塔。"
_ANSWER = '{"action":"answer"}'
_HEADER = "Context data (use only for its stated purpose):\n"


def _require(ok, detail):
    if not ok:
        raise ValueError("Offline history exercise: " + detail)


def simulate(stage: str, data: dict, prior: list[dict], *, recent: bool = False) -> str:
    """Reply only to the expected stage. Every command uses this call's advertised version."""
    question = QUESTIONS[stage]
    current = data["input"][-1]
    content = current["content"]
    parts = [content] if isinstance(content, str) else [part["text"] for part in content]
    _require("tools" not in data and current["role"] == "user" and parts[-1] == question, "request mismatch")
    blocks = [json.loads(p[len(_HEADER):]) for p in parts[:-1] if p.startswith(_HEADER)]
    def retained(block, source, kind):
        length = len(block["text"].encode("utf-8"))
        return block["citation"] == f"context-{source}-{kind}-0-{length}"

    original = [b["text"] for b in blocks if (b.get("citation") == "original-t1" or retained(b, "t1", "original"))
                and b["text"].startswith("User\nWorkshop notebook entry 1. The Willow workshop pickup code is TERN-824.")
                and b["text"].endswith("\nAssistant\nOK")]
    summary = [b for b in blocks if retained(b, "t1", "summary") and b["text"] == _NOTE]
    rules = data["instructions"]
    step = len(prior)
    _require(all(_ANSWER in p["instructions"] for p in prior), "unexpected extra reply")

    def command(**fields):
        _require(_ANSWER in rules, "not a planning frame")
        version, = re.findall(r'\{"context":\{"version":"([^"]+)"', rules)
        return json.dumps({"context": {"version": version, **fields}}, separators=(",", ":"))

    if recent:
        # Independent offline control. Exchange 5 is in the normal reply
        # history, unlike the first exchange addressed by the explicit tasks.
        note = [b for b in blocks if retained(b, "t5", "summary") and b["text"] == _RECENT]
        page = [b for b in blocks if b.get("citation") == "original-t5"
                and b["text"].startswith("User\n" + _CORRECTION) and b["text"].endswith("\nAssistant\nOK")]
        history = data["input"][:-1]
        hits = [i for i, item in enumerate(history)
                if item["role"] == "user" and item["content"].startswith(_CORRECTION)]
        if stage == "autonomous":
            if step == 0:
                return command(read="t5", offset=0)
            if step == 1:
                _require(len(page) == 1 and not note, "missing source before compressing recent pair")
                return command(compress="t5", summary=_RECENT)
            _require(len(note) == 1 and not page and not hits, "recent pair still present after compression")
            _require(step == (2 if _ANSWER in rules else 3), "unexpected recent decision")
            return _ANSWER if step == 2 else "Offline rehearsal only."
        if stage == "compress" and step != 1:
            _require(len(note) == 1 and not hits, "recent note missing before reopening")
        if stage == "follow-up":
            if step == 0:
                _require(len(note) == len(summary) == 1 and not hits, "missing one of the two persisted notes")
                return command(restore="t5")
            if step == 1:
                restored = [b for b in blocks if retained(b, "t5", "original")
                            and b["text"].startswith("User\n" + _CORRECTION)
                            and b["text"].endswith("\nAssistant\nOK")]
                _require(len(restored) == 1 and not page and not note and _ANSWER in rules
                         and "Document changes this turn: t5 original restored." in rules,
                         "missing restored exchange on the normal menu")
                return _ANSWER
            _require(step == 2 and _ANSWER not in rules and len(summary) == 1 and not note and not page,
                     "unexpected recent reply")
            _require(len(hits) == 1 and hits[0] + 1 < len(history) and
                     history[hits[0] + 1] == {"role": "assistant", "content": "OK"}, "missing restored role pair")
            return "Offline rehearsal only."

    if stage in ("autonomous", "compress") and step == 0:
        return command(read="t1", offset=0)
    if stage == "restore" and step == 0:
        _require(len(summary) == 1 and not original, "missing persisted note before restore")
        return command(restore="t1")
    if stage in ("autonomous", "restore") or (stage == "compress" and step == 1):
        _require(len(original) == 1 and not summary, "missing complete first exchange")
        if stage == "restore" and _ANSWER in rules:
            _require(any(retained(b, "t1", "original") for b in blocks)
                     and not any(b.get("citation") == "original-t1" for b in blocks)
                     and "Document changes this turn: t1 original restored." in rules,
                     "restore did not return the original and receipt to the normal menu")
        if stage == "compress":
            return command(compress="t1", summary=_NOTE)
    elif stage in ("compress", "follow-up"):
        _require(len(summary) == 1 and not original, "missing saved note")

    if _ANSWER in rules:
        expected = {"short": 0, "autonomous": 1, "compress": 2, "follow-up": 0, "restore": 1}
        _require(step == expected[stage], "unexpected decision frame")
        return _ANSWER
    # Deliberately not a valid answer to any of the real evaluations.
    return "Offline rehearsal only."
