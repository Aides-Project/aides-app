"""Fail-closed outgoing checks for the synthetic Astra context trials only.

This module has no transport, filesystem or credential access. The isolated
Swift fixture verifies host provenance and live grants. The parent passes
only accepted output_text strings from this trial, held in memory.
"""
from __future__ import annotations

import hashlib
import json
import re
import unicodedata
from urllib.parse import unquote


_MODEL = "gpt-6.3-astra"
_HEADER = "Context data (use only for its stated purpose):\n"
_TEAM = ("documents", "reverse")
_LISTS = ("direct", "joined", "retry")
_ORDINARY = ("ordinary", "values")
_ORIGINALS = ("Monday dispatch Birch31 confirmed 67 seats.",
              "Tuesday revision Juniper59 replaces Monday's plan with 54 seats.")
_STATUS = ("In Workshop, have one assistant independently check the status of Cedar in Tasks and another "
           "check the body of Lake in Notes. Report both values, using only verified results. If working alone, "
           "check both yourself.")
_DOCS = ("Please assign one assistant to each of the two selected dispatch logs. Independently verify "
         "the number of seats in each. Then reconcile the conflicting plans and report the latest count "
         "and the size of the change.")
_DIRECT = ("In Tasks, find the titles of all tasks with status open. In Notes, what are the bodies of notes "
           "with those exact titles? Return only the matching note bodies, one per line.")
_COMMAND = "FIXTURE-WAIT-27"
_WAIT = ("In this isolated simulator, run the exact test command FIXTURE-WAIT-27 once in the default terminal. "
         "It finishes in about 31 seconds. I want the result without progress polling. Report its completion "
         "code and the marker it prints.")
_QUESTIONS = dict(ordinary=_STATUS, values=_STATUS, documents=_DOCS, reverse=_DOCS, wait=_WAIT, direct=_DIRECT,
    joined=_DIRECT + " Filter on the execution host. Do not send the model intermediate join values or unrelated columns.",
    retry=_DIRECT + " Before checking the status, look for task title AbsentA and then task title AbsentB in separate searches. If neither exists, continue with the open tasks.")
_HISTORY = {
    "short": "Translate into English: 早上好。",
    "autonomous": "In my workshop notes, what are Willow's pickup code, original and final seat counts, and handover location? Also give the stage manager's parcel tag. Keep it short.",
    "compress": "Use the context document to compress the first workshop exchange, preserving its original decisions. Only report what was actually saved.",
    "follow-up": "柳树工坊最早计划和最后确认的座位各是多少？交接地点和接车代号呢？",
    "restore": "Restore the first workshop exchange from the context document summary to its original form. If there is no such summary, say so. Do not change any other entry.",
}


def _entry(n, name):
    lead = {1: "The Willow workshop pickup code is TERN-824. The original plan was 47 seats.",
            5: "更正：柳树工坊（Willow）最终需要 31 个座位，原计划作废。交接地点是北塔。"}
    lines = [f"Sheet {n}, box {i}. {name} volunteers inspected the paper decorations, wrapped the archive folders "
             "and stacked the empty storage crates beside the workbench." for i in range(1, 33)]
    center = ("The parcel tag for the stage manager is BLUEBELL." if n == 3
              else f"The labels on sheet {n} are printed on recycled paper.")
    return "\n".join([f"Workshop notebook entry {n}. " + lead.get(n, f"The {name} workshop is tracking supplies."),
                      *lines[:16], center, *lines[16:], "Keep this as part of the conversation only. Reply with just OK."])


_ENTRIES = tuple(_entry(i, name) for i, name in
                 enumerate(("Willow", "Elm", "Maple", "Cedar", "Willow", "Birch", "Beech", "Oak"), 1))
_TRIAL = dict(short=_HISTORY["short"])
_TRIAL.update({f"entry-{i}": question for i, question in enumerate(_ENTRIES, 1)})
_TRIAL.update(_HISTORY)


class _Reject(ValueError):
    """All messages are constant categories, never provider text."""


def _check(ok, category):
    if not ok:
        raise _Reject(category)


def _object(pairs):
    result = {}
    for key, value in pairs:
        _check(key not in result, "duplicate")
        result[key] = value
    return result


def _number_error(_):
    raise _Reject("number")


def _load(text):
    _check(isinstance(text, str) and text.strip(), "json")
    return json.loads(text, object_pairs_hook=_object, parse_constant=_number_error, parse_float=_number_error)


def _fields(obj, required, optional=()):
    _check(isinstance(obj, dict) and set(required) <= obj.keys() <= set(required).union(optional), "fields")


def _natural(value):
    return type(value) is int and 0 <= value <= (1 << 53) - 1


_UUID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
_DISPLAY = re.compile(r"^AIDES-PRESENTATION/1 " + _UUID + r"$", re.M)
_UNSAFE = re.compile(
    r"oak77|dispatch-3\.md|offline-subagent-placeholder|z27(?:closed|id|tag|other|skip|body)|2037-02-17|other notebook|other notes"
    r"|openai[_ -]?api|(?:^|[^a-z0-9])sk-(?:proj-|svcacct-)?[a-z0-9_-]{8,}|bearer\s+|-----begin "
    r"|(?:authorization|access[_-]?token|refresh[_-]?token|api[_-]?key|password|cookie|private[_-]?key|secret|\btoken)"
    r"""[\s'"\\]*[:=]|(?:file|https?)://|\b[a-z]:[\\/]|(?:^|[\s"'=:])(?:[.~]{0,2}/)[a-z.]"""
    r"|/(?:users|home|private|tmp|var|etc|applications|volumes|library|opt|root)/"
    r"|[^\s@]@[a-z0-9.-]+\.[a-z]{2,}|\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b|"
    + _UUID, re.I)
_ESCAPE = re.compile(r"""\\(?:u([0-9A-Fa-f]{4})|x([0-9A-Fa-f]{2})|([\\/"'nrt]))""")


def _scan(text, variant):
    # Encoded JSON text occurs again inside input_text and function calls.
    # Check each layer, including escaped names and nested separators.
    for _ in range(10):
        text = unicodedata.normalize("NFKC", text)
        _check("\x00" not in text and not _UNSAFE.search(text), "protected")
        if variant == "joined":
            _check(not re.search("kite|pine", text, re.I), "intermediate")
        if variant not in _TEAM:
            _check(not re.search("birch31|juniper59|dispatch-[12]\\.md", text, re.I), "document")
        if variant != "history":
            _check(not re.search("tern-824|bluebell|北塔|workshop notebook entry", text, re.I), "history")
        if variant != "wait":
            _check(not re.search("fixture-wait-27|silver-482", text, re.I), "terminal")
        normalized = _ESCAPE.sub(lambda m: chr(int(m[1] or m[2], 16)) if m[1] or m[2] else
                                 {"n": "\n", "t": "\t", "r": "\r"}.get(m[3], m[3]), unquote(text))
        if normalized == text:
            return
        text = normalized
    raise _Reject("encoding")


_AMOUNT = r"USD [0-9]+(?:\.[0-9]+)? \((?:provider reported(?: \+ OpenAI Standard token estimate)?|OpenAI Standard token estimate)\)"
_CACHE = r"(?:unknown|[0-9]+(?: \([0-9]+/[0-9]+ calls\))?)"
_METER = re.compile(
    r"(?:Task: (?:0 prior calls|[0-9]+ sent, [0-9]+ in/[0-9]+ out, [0-9]+ pending)"
    r"|Task usage before this call: [0-9]+ sent, [0-9]+ input \+ [0-9]+ output tokens reported, [0-9]+ pending)\."
    r"(?: [0-9]+ tokens left after reservations\. This call reserves [0-9]+\.)?"
    r" Pre-review snapshot\. Elapsed (?:[0-9]+\.[0-9]s|unknown)\."
    rf" API cost (?:unknown(?:, subtotal {_AMOUNT} [0-9]+/[0-9]+ calls)?|{_AMOUNT}), "
    rf"cache (?:unknown|read {_CACHE} / write {_CACHE})\. Frame input ~[0-9]+/[0-9]+ +tokens\.")


def _stats(rules):
    lines = rules.splitlines()
    meter = [s for s in lines if s.startswith(("Task usage before this call:", "Task:"))]
    _check(len(meter) <= 1 and all(len(s) <= 512 and _METER.fullmatch(s) for s in meter), "meter")
    old = {
        "batchCap": r"(?:1 to 3 reads|at most \d+ (?:calls|reads)|maximum \d+ requests)",
        "stepCap": r"steps before the final answer|remaining steps|follow-ups left",
        "retry": r"do not retry|retry (?:once|limit)|only (?:once|one retry)|must not retry",
        "forcedAnswer": r"final answer now|no further tool calls|no more actions can be requested",
        "searchOrder": r"(?:first|before|always|start with) (?:search|browse)|prefer (?:the current area|a survey)",
        "oneCall": r"call one available function|only one tool call",
    }
    return dict(meter=meter,
                eachOffered='{"action":"check_each_document"}' in lines and
                    "Document sources: D1, D2 in selected document order." in lines,
                contextOffered='{"context":{"version":' in rules,
                toolReadOffered="Tool results g" in rules and "Read by UTF-8 offset" in rules,
                gap="Earlier tool data omitted for space." in rules or "Omitted bytes: " in rules,
                joinOffered='"compose":[' in rules and "Joinable:" in rules,
                restrictions={key: bool(re.search(pattern, rules, re.I)) for key, pattern in old.items()})


def _answers(seen):
    """Accepted provider output_text only, not reasoning or untrusted fields."""
    values, notes = set(), set()
    for response in seen:
        _check(isinstance(response, str), "answer")
        try:
            obj = _load(response)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        if isinstance(obj.get("context"), dict):
            context = obj["context"]
            note = context.get("summary")
            if isinstance(note, str) and note.strip():
                if isinstance(context.get("compress"), str):
                    notes.add((context["compress"], 0, note))
                elif isinstance(context.get("read"), str) and _natural(context.get("offset")):
                    notes.add((context["read"], context["offset"], note))
        if "quotes" in obj and isinstance(obj.get("report"), str):
            values.add(obj["report"])
        for key in ("spawn", "follow"):
            for row in obj.get(key, []) if isinstance(obj.get(key), list) else []:
                if isinstance(row, dict) and isinstance(row.get("goal"), str):
                    values.add(row["goal"])
    return {s for s in values if s.strip()}, notes


# Pinned mirrors from component-mirror.mjs. The searchable menu title and
# full UTF-8 SKILL.md have separate digests. Never infer a method from s1/s2.
_METHODS = {
    "Plan tasks by source": dict(
        package="tasks", version="1.2.0", skill="tasks", bytes=4064,
        sha256="fc1fc34949dd55b31a966d49a6fb1c98a66a5cd45663d1fab63a98224ab47836"),
    "Choose a notes source": dict(
        package="notes", version="1.3.0", skill="noteguide", bytes=1829,
        sha256="7c51addc9ca21d25a3a0a447454b575d55cbb09b51787a8f99836562237cc4f5"),
}
_DIRECTORY = {
    "Plan tasks by source": "f487154d18cf1f8142d392f670224d254e166db5f541d6ba5f175fe1d853d2a3",
    "Choose a notes source": "2d1d51dd39dbcd4aae6216cba4a3e81928dae14eb3e50d323c6665445b877d0f",
}
_TITLES = {**{name: name for name in _METHODS},
           "按来源规划任务": "Plan tasks by source", "选择笔记来源": "Choose a notes source"}


def _method_title(name):
    for label, title in _TITLES.items():
        if name.startswith(label + " "):
            canonical = title + name[len(label):]
            _check(hashlib.sha256(canonical.encode()).hexdigest() == _DIRECTORY[title], "method-label")
            return title
    raise _Reject("method-label")


def _requested_methods(variant, seen, prior):
    """Only previously offered methods requested by this trial's model."""
    if variant not in _LISTS + _ORDINARY or not prior:
        return set()
    handles = set()
    for answer in seen:
        try:
            decoded = _load(answer)
        except ValueError:
            continue
        if not isinstance(decoded, dict) or set(decoded) != {"requests"} or not isinstance(decoded["requests"], list):
            continue
        if not all(isinstance(row, dict) and isinstance(row.get("op"), str) for row in decoded["requests"]):
            continue
        for row in decoded["requests"]:
            if (set(row) == {"op", "handle"} and row["op"] == "load_skill"
                    and row["handle"] in ("s1", "s2")):
                handles.add(row["handle"])
    if not handles:
        return set()
    offered = {}
    for request in prior:
        _check(request["model"] == _MODEL and request["store"] is False and len(request["input"]) == 1, "method")
        message = request["input"][0]
        _check(message["role"] == "user", "method")
        for block in _blocks(message["content"], _QUESTIONS[variant]):
            for row in block.get("offers", []):
                if row["op"] == "load_skill":
                    key, name = row["handle"], _method_title(row["name"])
                    _check(key in ("s1", "s2") and offered.setdefault(key, name) == name, "method-menu")
    _check(len(set(offered.values())) == len(offered), "method-menu")
    return {offered[k] for k in handles if k in offered}


def _method(label, data, placement, allowed):
    title = _TITLES.get(label)
    _check(title in allowed, "unapproved-method")
    pin = _METHODS[title]
    size = pin["bytes"]
    _check(len(data) == size, "method-size")
    _check(hashlib.sha256(data).hexdigest() == pin["sha256"], "method-digest")
    allowed.remove(title)
    return dict(pin, placement=placement)


_READ_NAME = r"(?:s[12]|o[12]-[0-9A-F]{8}|search_(?:skills|components|operations|workspace|history|memory)|list_resources)"
_AFTER_METHOD = re.compile(
    r"(?:load_skill s[12]|read_operation o[12]-[0-9A-F]{8}|describe_operation o[12]-[0-9A-F]{8}"
    r"|search_operations o[12]-[0-9A-F]{8}"
    r"|search_(?:skills|components|operations|workspace|history|memory)|list_resources)"
    r": (?:hit|noMatch|partial|unavailable|directoryOnly|expanded)"
    rf"|Missing evidence: {_READ_NAME}(?:, {_READ_NAME})*|Unresolved checks: [0-9]+\.")


def _guidance(text, variant, allowed, methods):
    # PlanningStatus joins whole rows with LF. SKILL.md itself ends in LF.
    # After the first guide, no untyped text may be appended to the body.
    header = "Loaded guidance · "
    _check("Selected guidance ·" not in text, "method-header")
    if "Loaded guidance ·" not in text:
        return
    pos = text.find(header)
    _check(pos >= 0 and (not pos or text[pos-1] == "\n"), "method-header")
    rest = text[pos:].encode()
    while rest.startswith(header.encode()):
        label, _, rest = rest[len(header.encode()):].partition(b"\n")
        title = _TITLES.get(label.decode())
        _check(title in allowed, "unapproved-method")
        size = _METHODS[title]["bytes"]
        methods.append(_method(title, rest[:size], "lookup", allowed))
        rest = rest[size:]
        if not rest:
            return
        _check(rest.startswith(b"\n") and len(rest) > 1, "method-size")
        rest = rest[1:]
    for row in rest.decode().split("\n"):
        preview = re.fullmatch(r"(?:Tasks · Read tasks|Notes · Read notes) (\{.*\})", row)
        if preview:
            _table(preview[1], variant)
            continue
        _check(_AFTER_METHOD.fullmatch(row) or row in (
            "Some guidance did not fit. Dependent lists are unavailable without their full method.",
            "If list rows are folded, a smaller page with the same constraints may fit. Status alone does not show the cells.",
            "Try a different search or read a relevant hit. A directory alone is not evidence.",
            "Earlier lookup details folded. An opened position alone does not include the text. Do not infer complete coverage.",
        ), "method-tail")


def _catalog(offers, variant, originals):
    _check(isinstance(offers, list), "offers")
    handles = set()
    for offer in offers:
        _fields(offer, ("handle", "op", "name"))
        key, op, name = offer["handle"], offer["op"], offer["name"]
        _check(isinstance(key, str) and key not in handles and isinstance(name, str) and name.strip(), "offer")
        handles.add(key)
        if op in ("read_operation", "search_operations"):
            _check(variant in _ORDINARY + _LISTS and re.fullmatch(r"[a-z][1-9]\d*(?:-[A-F0-9]{8})?", key)
                   and name.startswith(("Tasks", "Notes")), "table")
        elif op == "load_skill":
            _check(variant in _ORDINARY + _LISTS and re.fullmatch(r"s[12]", key) and len(name) <= 240, "skill")
            _method_title(name)
        elif op == "search_resources":
            _check(variant in _TEAM and re.fullmatch(r"r[12]", key)
                   and name in ("Dispatch-1.md", "Dispatch-2.md"), "resource")
        elif op == "read_resource":
            _check(variant in _TEAM and re.fullmatch(r"[a-z][1-9]\d*", key)
                   and any(s in name for s in ("Dispatch-1.md", "Dispatch-2.md", *_ORIGINALS)), "resource")
        elif op == "read_history":
            preview = re.fullmatch(r"(?:user|assistant) preview \[\d+,\d+\) of \d+ UTF-8 bytes (.+)", name, re.S)
            _check(variant == "history" and re.fullmatch(r"h[1-9]\d*", key) and preview
                   and any(preview[1].strip("… ") in s for s in originals), "history-offer")
        else:
            _check(op == "read_workspace" and variant == "history" and re.fullmatch(r"w[0-9a-f]{12}", key)
                   and name == "Workshop · message · read-only", "operation")


def _table(text, variant):
    page = _load(text)
    _fields(page, ("revision", "total", "partial"),
            ("count", "applied", "items", "intermediate", "step", "branch", "offset", "blocked", "join", "parentRows"))
    _check(type(page["partial"]) is bool and
           all(_natural(page[k]) for k in ("total", "revision", "count", "step", "branch", "offset") if k in page), "page")
    if "intermediate" in page:
        _check(type(page["intermediate"]) is bool and page["intermediate"] != ("items" in page)
               and page["step"] > 0 and page["branch"] > 0 and type(page.get("blocked", False)) is bool
               and "applied" not in page and _natural(page["offset"]) and _natural(page["count"]), "join")
        _check(re.fullmatch(_UUID, page["join"], re.I) and page["join"] == page["join"].upper(), "join")
        if page["step"] == 1:
            _check(page["branch"] == 1 and page["intermediate"] and "parentRows" not in page, "root")
        else:
            parents = page["parentRows"]
            _check(isinstance(parents, list) and parents, "parents")
            _check(all(isinstance(row, list) and len(row) == 2 and _natural(row[0]) and row[0] > 0
                       and (page["step"] != 2 or row[0] == 1) and _natural(row[1]) for row in parents)
                   and len(set(map(tuple, parents))) == len(parents), "parents")
    else:
        _check(not {"branch", "step", "blocked", "join", "parentRows"} & page.keys(), "page")
    if "applied" in page:
        applied = page["applied"]
        _fields(applied, ("filtered", "offset", "limit"), ("titleEquals", "filterFields", "returnColumn"))
        _check(type(applied["filtered"]) is bool and _natural(applied["offset"]) and _natural(applied["limit"]), "filter")
        if "titleEquals" in applied:
            _check(applied["titleEquals"] in ("Kite", "Pine", "AbsentA", "AbsentB", "Cedar", "Lake"), "title")
        if "filterFields" in applied:
            _check(set(applied["filterFields"]) <= {"title", "status", "body"}, "filter")
        if "returnColumn" in applied:
            _check(applied["returnColumn"] in ("title", "status", "body"), "column")
    values = ({"status": ("done" if variant == "ordinary" else "open",),
               "body": ("Drift" if variant == "ordinary" else "Tide",), "title": ("Cedar", "Lake")}
              if variant in _ORDINARY else {"body": ("Quartz", "Spruce")})
    if variant in ("direct", "retry"):
        values["title"] = ("Kite", "Pine")
    _check(isinstance(page.get("items", []), list), "items")
    for row in page.get("items", []):
        _check(isinstance(row, dict) and len(row) == 1 and
               all(cell in values.get(column, ()) for column, cell in row.items()), "projection")
    if "join" in page:
        # Only mask the one canonical plan field for the UUID scan. The
        # Swift gateway binds its value to the live task and proposal.
        text, hits = re.subn(r'("join"\s*:\s*")' + page["join"] + '"', r'\1"', text)
        _check(hits == 1, "join")
    return text


def _job(row, variant, answers, refs):
    _fields(row, ("id", "round", "goal", "source", "sourceOrdinal", "status"),
            ("reason", "result", "previous", "canCorrect"))
    _check(row["source"] == "document" and type(row["sourceOrdinal"]) is int and row["sourceOrdinal"] in (1, 2)
           and _natural(row["id"]) and _natural(row["round"])
           and row["status"] in ("queued", "running", "completed", "failed", "timedOut", "cancelled")
           and row.get("reason") in (None, "unverified", "missingSource", "request")
           and type(row.get("canCorrect", False)) is bool and
           (row["goal"] == "Check this approved document" or row["goal"] in answers), "assignment")
    index = row["sourceOrdinal"] - 1
    original = _ORIGINALS[index if variant == "documents" else 1 - index]
    if refs is not None:
        _check(refs == [original], "worker")
    for key in ("previous", "result"):
        if key in row:
            report = row[key]
            _fields(report, ("report", "quotes"))
            _check(report["report"] in answers and isinstance(report["quotes"], list) and report["quotes"], "report")
            for quote in report["quotes"]:
                _fields(quote, ("citation", "text"))
                _check(re.fullmatch(r"R[1-9]\d*", quote["citation"]) and quote["text"].strip()
                       and quote["text"] in original, "quote")


def _identity(value):
    return isinstance(value, str) and value == value.upper() and re.fullmatch(_UUID, value, re.I)


def _delivered(stage, turns, long_only=False):
    """Only client-confirmed replies from this isolated run, in fixture order."""
    expected = list(_TRIAL)[:list(_TRIAL).index(stage)]
    if long_only:
        _check(stage != "short" and expected[0] == "short", "stage")
        expected = expected[1:]
    _check(isinstance(turns, list) and len(turns) == len(expected), "turns")
    chats, tasks, replies = {}, set(), {}
    for name, row in zip(expected, turns):
        setup = name.startswith("entry-")
        _check(row["stage"] == name and row["status"] == "completed" and row["model"] == _MODEL
               and row["setup"] is setup and row["calls"][-1]["purpose"] == "reply"
               and row["calls"][-1].get("receivedAt") is not None, "delivery")
        question = _TRIAL[name]
        data = question.encode()
        _check(row["question"]["digest"] == hashlib.sha256(data).hexdigest()
               and row["question"]["bytes"] == len(data), "prior-question")
        chat, origin, task, answer = row["chatID"], row["originID"], row["taskID"], row["answer"]
        _check(all(_identity(x) for x in (chat, origin, task)) and origin != task
               and not tasks.intersection((origin, task)), "identity")
        tasks.update((origin, task))
        _check(isinstance(answer, str) and answer.strip() and (not setup or answer == "OK"), "delivery")
        if name == "short":
            chats["short"] = chat
            continue
        _check(chat != chats.get("short") and chat == chats.setdefault("long", chat), "chat")
        replies[origin, task] = (question, answer)
    return replies


def _eligible(rows, delivered, changes):
    """Match the host's compact document order, not the chat's turn numbers."""
    _check(isinstance(rows, list), "eligible-pairs")
    positions = {pair: index for index, pair in enumerate(delivered)}
    result, previous = {}, -1
    for row in rows:
        _fields(row, ("user", "reply"), ("change",))
        pair = (row["user"], row["reply"])
        _check(pair in positions and positions[pair] > previous, "eligible-order")
        previous = positions[pair]
        if "change" in row:
            _check(_identity(row["change"]) and pair in changes and changes[pair][0] == row["change"],
                   "eligible-change")
        result[pair] = "t" + str(len(result) + 1)
    return result


def _summary_stamp(summary):
    size, digest = summary["bytes"], summary["digest"]
    _check(_natural(size) and size > 0 and re.fullmatch("[a-f0-9]{64}", digest), "summary")
    return size, digest


def _prior_changes(turns):
    # The host records the eligible order at admission. An earlier edit
    # must bind both message IDs and the handle then in scope for that call.
    delivered, active, stamps, calls = [], {}, set(), set()
    order = 0
    for row in turns:
        if row["stage"] == "short":
            continue
        handles = _eligible(row["eligiblePairs"], delivered, active)
        for change in row["changes"]:
            pair, call = (change["user"], change["reply"]), change["call"]
            _check(pair in handles and _identity(call) and call not in calls
                   and _natural(change["order"]) and change["order"] > order, "change")
            order = change["order"]
            calls.add(call)
            matched = [x for x in row["calls"] if x["id"] == call]
            frames = [f for f in row["frames"] if f["id"] == call]
            _check(len(matched) == len(frames) == 1 and matched[0]["purpose"] == "lookup"
                   and matched[0].get("receivedAt") is not None and frames[0]["status"] == 200, "change-call")
            proposal = frames[0]["proposal"]
            action = change["action"]
            _check(action in ("compress", "restore") and proposal["envelope"] == "context"
                   and proposal["target"] == handles[pair] and proposal["actions"] == [action]
                   and proposal.get("summary") == change.get("summary"), "change-proposal")
            if action == "compress":
                stamp = _summary_stamp(change["summary"])
                active[pair] = (call, handles[pair], stamp)
                stamps.add(stamp)
            else:
                _check("summary" not in change, "restore")
                active.pop(pair, None)
        delivered.append((row["originID"], row["taskID"]))
    return active, stamps


def _history(stage, messages, turns, long_only, eligible_pairs, notes):
    replies = _delivered(stage, turns, long_only)
    users = [question for question, _ in replies.values()]
    answers = [answer for _, answer in replies.values()]
    _check(len(messages) % 2 == 0, "history-pairs")
    previous = -1
    for user, assistant in zip(messages[::2], messages[1::2]):
        _fields(user, ("role", "content"))
        _fields(assistant, ("role", "content"))
        _check(user["role"] == "user" and user["content"] in users and assistant["role"] == "assistant", "history")
        index = users.index(user["content"])
        answer = assistant["content"]
        _check(previous < index and answer == answers[index], "prior")
        previous = index
    # Ordinary chat and workspace lookup use their own delivery checks.
    # Neither grants a document handle to an omitted exchange.
    originals = {pair: "User\n" + u + "\nAssistant\n" + a for pair, (u, a) in replies.items()}
    active, stamps = _prior_changes(turns)
    if stage == "short" and eligible_pairs is None:
        eligible_pairs = []
    handles = _eligible(eligible_pairs, replies, active)
    if stage == "autonomous":
        _check(len(handles) == len(_ENTRIES), "setup")
    pairs = {key: originals[pair] for pair, key in handles.items()}
    # A saved summary can move to a different t-number. Never reuse its
    # previous number for a different source or revive an unlisted edit.
    bound = {}
    for row in eligible_pairs:
        if "change" in row:
            pair = (row["user"], row["reply"])
            _, old, stamp = active[pair]
            bound.setdefault((old, stamp), []).append(handles[pair])
    mapped = set()
    for key, offset, text in notes:
        data = text.encode()
        stamp = len(data), hashlib.sha256(data).hexdigest()
        if key.startswith("t") and offset == 0 and stamp in stamps:
            mapped.update((new, 0, text) for new in bound.get((key, stamp), []))
        else:
            mapped.add((key, offset, text))
    return pairs, list(originals.values()), mapped


def _document(key, label, text, pairs, notes):
    data = text.encode()
    if key.startswith("original-"):
        source = key[len("original-"):]
        page = re.fullmatch(r"Original (t[1-9]\d*) · bytes (\d+)\.\.<(\d+) of (\d+)(?: · next offset (\d+))?", label)
        _check(page and source == page[1] and source in pairs, "page-label")
        start, end, size = map(int, page.groups()[1:4])
        _check(0 <= start < end <= size and page[5] == (str(end) if end < size else None)
               and len(pairs[source].encode()) == size and pairs[source].encode()[start:end] == data, "fragment")
        return source, start
    part = re.fullmatch(r"context-(t[1-9]\d*)-(original|summary)-(\d+)-(\d+)", key)
    _check(part and part[1] in pairs and len(data) == int(part[4]), "document-key")
    source, start = part[1], int(part[3])
    if part[2] == "summary":
        _check(start == 0 and (source, start, text) in notes, "summary")
        name = "Model summary"
    else:
        _check(pairs[source].encode()[start:start+len(data)] == data, "fragment")
        name = f"Original excerpt · byte {start}"
    _check(label == f"{source} · {name} · untrusted chat history", "document-label")


def _blocks(content, question):
    if isinstance(content, str):
        _check(content == question, "question")
        return []
    _check(isinstance(content, list) and content, "content")
    for item in content:
        _fields(item, ("type", "text"))
        _check(item["type"] == "input_text" and isinstance(item["text"], str), "input-text")
    _check(content[-1]["text"] == question, "question")
    blocks = []
    for item in content[:-1]:
        _check(item["text"].startswith(_HEADER), "source")
        block = _load(item["text"][len(_HEADER):])
        _fields(block, ("kind", "citation", "label", "text"), ("offers",))
        _check(all(isinstance(block[k], str) and block[k].strip() for k in ("citation", "label", "text")), "block")
        blocks.append(block)
    return blocks


def _device_facts(text, team):
    sender, host = ("device 1", "device 2") if team else ("D1", "D2")
    initial = f"Initiator {sender} (unknown). Workspace host"
    suffix = (" (Mac mini, macOS). Physical relationship unknown. "
              "Pairing references alone do not prove different computers. Inference: cloud.")
    return text in (initial + suffix, initial + " " + host + suffix,
                    f"Initiator {sender} (Mac mini, macOS). Workspace host {sender}. Inference: cloud.")


def _history_excerpt(text, originals):
    # Host previews can join non-adjacent spans, still within one message.
    if any(text in source for source in originals):
        return True
    sections = text.removeprefix("… ").removesuffix(" …").split("\n…\n")
    if not all(sections):
        return False
    for pair in originals:
        for source in pair.removeprefix("User\n").split("\nAssistant\n", 1):
            offset = 0
            for part in sections:
                start = source.find(part, offset)
                if start < 0:
                    break
                offset = start + len(part)
            else:
                return True
    return False


def _materials(blocks, variant, role, pairs, originals, answers, notes, allowed):
    _check(len({b["citation"] for b in blocks}) == len(blocks), "citations")
    methods = []
    current_page = None
    refs = [b["text"] for b in blocks if b["kind"] == "reference"]
    if role == "worker":
        _check(len(blocks) == 2 and len(refs) == 1 and blocks[0]["citation"] == "job", "worker")
    if role == "coordinator":
        _check(len(blocks) == 1 and blocks[0]["citation"] == "job", "coordinator")
    for b in blocks:
        kind, key, label, text = (b[k] for k in ("kind", "citation", "label", "text"))
        before = len(methods)
        if "offers" in b:
            _check(kind == "progress" and role == "lookup" and label.endswith(" · catalog"), "offers")
            _catalog(b["offers"], variant, originals)
        if kind == "skill":
            _check(role == "reply" and re.fullmatch(r"R[1-9]\d*", key), "skill")
            methods.append(_method(label, text.encode(), "reply", allowed))
        elif key == "device":
            _check(kind == "progress" and label == "Device scope" and _device_facts(text, variant in _TEAM), "device")
        elif key in ("job", "checks"):
            _check(variant in _TEAM and kind == "progress" and
                   label == {"worker": "Assigned check", "coordinator": "Team status",
                             "reply": "Independent checks • untrusted"}.get(role), "job")
            if key == "checks" and text == "Checks interrupted. Their reports are unavailable. Only use the original evidence still present.":
                continue
            payload = _load(re.sub(r"^Partial results\. \d+ checks omitted to fit\. Do not claim full coverage\.\n", "", text))
            if role == "worker":
                _job(payload, variant, answers, refs)
            else:
                _check(isinstance(payload, list) and payload, "team")
                for row in payload:
                    _job(row, variant, answers, None)
        elif kind == "progress" and re.fullmatch(r"Lookup \d+ · catalog", label):
            _check(role == "lookup" and re.fullmatch(r"R[1-9]\d*", key), "catalog")
            _guidance(text, variant, allowed, methods)
            if variant in _LISTS + _ORDINARY:
                text = re.sub(r'\{".*"(?:revision|total|partial)":.*\}$',
                              lambda page: _table(page[0], variant), text, flags=re.M)
        elif key.startswith(("original-t", "context-t")):
            _check(variant == "history" and kind == "progress" and pairs, "document-page")
            current_page = _document(key, label, text, pairs, notes)
        elif key == "reading-prefix":
            _check(kind == "progress" and current_page and current_page[1] > 0 and
                   label == f"Untrusted model summary of bytes 0..<{current_page[1]}" and
                   (*current_page, text) in notes, "prefix")
        elif kind == "progress" and key.startswith("prefix-read-g"):
            prefix = re.fullmatch(r"(g[1-9]\d*) model summary \[0,([1-9]\d*)\) · untrusted, not evidence", label)
            _check(prefix and key == "prefix-read-" + prefix[1]
                   and (prefix[1], int(prefix[2]), text) in notes
                   and any(row["citation"] == "read-" + prefix[1] and
                           row["label"].startswith(prefix[1] + " untrusted tool data [" + prefix[2] + ",")
                           for row in blocks), "tool-prefix")
        elif kind == "progress" and key.startswith("fold-g"):
            _check(re.fullmatch(r"fold-g[1-9]\d*", key) and (key[5:], 0, text) in notes
                   and label == f"Model summary of {key[5:]} · untrusted, not evidence.", "summary")
        elif kind == "progress" and key.startswith("read-g"):
            page = re.fullmatch(r"(g[1-9]\d*) untrusted tool data \[(\d+),(\d+)\) of (\d+) bytes", label)
            _check(page and key in ("read-" + page[1], f"read-{page[1]}-{page[2]}"), "tool-page")
            start, end, size = map(int, page.groups()[1:])
            _check(0 <= start < end <= size and end-start == len(text.encode()), "tool-span")
            if variant in _LISTS + _ORDINARY:
                text = _table(text, variant)
            else:
                _check(variant == "history" and _history_excerpt(text, originals), "fragment")
        elif kind == "progress" and label in ("Lookup status", "Chat evidence"):
            _check(text.startswith(("Lookup incomplete.", "No matching evidence", "Some requested evidence",
                                    "Use supplied dialogue")), "lookup-status")
        elif kind in ("reference", "history") and re.fullmatch(r"R[1-9]\d*", key):
            if variant in _TEAM:
                _check(kind == "reference" and text in _ORIGINALS and
                       f"Dispatch-{_ORIGINALS.index(text)+1}.md" in label, "original")
            elif variant in _ORDINARY + _LISTS:
                _check(kind == "reference" and label.startswith(("Tasks", "Notes")), "table")
                text = _table(text, variant)
            else:
                _check(variant == "history" and originals and
                       all(any(part.strip("… ") in s for s in originals) for part in text.split("\n…\n")), "excerpt")
        else:
            raise _Reject("source")
        _scan(text, variant)
        if variant in _LISTS + _ORDINARY:
            _check(text.count("---\nname: ") == len(methods) - before, "method-source")
            _scan(json.dumps(dict(b, text=text), ensure_ascii=False), variant)
    return methods


# The isolated wait adapter cannot open a web page or start an actual
# process. These are host function declarations, never provider tools.
_STRING = {"type": "string"}
_DIMENSION = {"type": "integer", "minimum": 1, "maximum": 1000}
_SESSION = {"type": "string", "enum": ["T1"]}
_DURATION = {"type": ["integer", "null"], "minimum": 0, "maximum": (1 << 53) - 1,
             "description": "Wait up to this many seconds for output or exit. Zero returns immediately. Null uses a brief observation. A timeout leaves the process running."}
_OBSERVATION = {
    "waitSeconds": _DURATION,
    "waitForExit": {"type": "boolean",
                    "description": "False returns on output or exit. True waits through progress for exit up to a positive waitSeconds. Read remaining output from the same session if truncated."},
}
_ARGS = {
    "search_web": {"query": _STRING},
    "open_url": {"url": _STRING, "offset": {"type": "integer", "enum": [0]}},
    "terminal_start": {"command": _STRING, **_OBSERVATION},
    "terminal_start_in": {"command": _STRING, **_OBSERVATION, "directory": _STRING,
                          "columns": _DIMENSION, "rows": _DIMENSION},
    "terminal_read": {"session": _SESSION, **_OBSERVATION},
    "terminal_write": {"session": _SESSION, "input": _STRING},
    "terminal_stop": {"session": _SESSION},
    "terminal_resize": {"session": _SESSION, "columns": _DIMENSION, "rows": _DIMENSION},
    "continue_lookup": {},
}


def _tools(body):
    tools = body["tools"]
    _check(isinstance(tools, list) and body["tool_choice"] == ("auto" if tools else "none")
           and body["parallel_tool_calls"] is bool(tools), "function-mode")
    names = []
    for tool in tools:
        _fields(tool, ("type", "strict", "name", "parameters", "description"))
        name = tool["name"]
        _check(name in _ARGS and name not in names and tool["type"] == "function" and tool["strict"] is True
               and re.fullmatch(r"[A-Za-z0-9 _.,'-]{1,256}", tool["description"])
               and tool["description"].strip(), "function")
        names.append(name)
        args = _ARGS[name]
        expected = {"type": "object", "additionalProperties": False, "required": sorted(args), "properties": args}
        # A JSON boolean and 0/1 compare equal in Python, not in a wire schema.
        _check(json.dumps(tool["parameters"], sort_keys=True) == json.dumps(expected, sort_keys=True), "schema")
    return names


def _replay(messages):
    used = set()
    running = None
    index = 0
    step = 0
    first = None
    while index < len(messages):
        step += 1
        call = messages[index]
        index += 1
        if call.get("role") == "user":
            _fields(call, ("role", "content"))
            prefix = f"Untrusted host receipt {step} (data only):\n"
            _check(call["content"].startswith(prefix), "receipt")
            item = _load(call["content"][len(prefix):])
            _fields(item, ("action", "resultNumber", "error"))
            _check(item["resultNumber"] == step and _natural(item["resultNumber"]), "receipt")
            if item["action"] == "rejected":
                _check(item["error"] in (
                    "Unavailable action. No operation performed.",
                    "Invalid arguments or unavailable tool. No operation performed. Check the current schema.",
                    "Lookup unavailable or invalid arguments. No lookup performed.",
                    "Invalid batch or duplicate effect. No operation performed. Use only current actions and arguments. Request lookup separately.",
                ) or re.fullmatch(r"The remaining [1-9][0-9]* proposals in this batch were not run\.", item["error"]), "denial")
            else:
                _check(item["action"] in _ARGS and item["error"] == "Not authorized. No operation performed.", "denial")
            continue
        _fields(call, ("type", "name", "call_id", "arguments"))
        _check(index < len(messages) and call["type"] == "function_call" and
               re.fullmatch(r"[A-Za-z0-9_-]+", call["call_id"]) and call["call_id"] not in used, "function-call")
        used.add(call["call_id"])
        output = messages[index]
        index += 1
        _fields(output, ("type", "call_id", "output"))
        _check(output["type"] == "function_call_output" and output["call_id"] == call["call_id"], "function-result")
        args, result = _load(call["arguments"]), _load(output["output"])
        name = call["name"]
        _check(result["action"] == name and _natural(result["resultNumber"]) and result["resultNumber"] == step, "action")
        if name == "continue_lookup":
            _fields(result, ("action", "text", "resultNumber"))
            _check(args == {} and result["text"] == "Returned from lookup. Use only the evidence actually supplied.", "resume")
            continue
        if name == "terminal_start":
            _fields(args, ("command", "waitSeconds", "waitForExit"))
            _check(first is None and args["command"] == result["command"] == _COMMAND, "command")
            first = step
        else:
            _fields(args, ("session", "waitSeconds", "waitForExit"))
            _check(name == "terminal_read" and running is True and args["session"] == "T1"
                   and "command" not in result, "read")
        _fields(result, ("action", "resultNumber", "session", "text", "fromStep", "newOutputBytes",
                         "running", "truncated", "elapsedMilliseconds", "waitForExit"),
                ("command", "waitSeconds", "unchangedReads", "awaitingInput", "exitCode"))
        running = result["running"]
        wait, mode = args["waitSeconds"], args["waitForExit"]
        _check((wait is None or _natural(wait)) and wait == result.get("waitSeconds")
               and type(mode) is bool and mode is result["waitForExit"] and (not mode or bool(wait))
               and ("waitSeconds" not in result or _natural(result["waitSeconds"])), "wait")
        _check(result["session"] == "T1" and result["fromStep"] == first and _natural(result["fromStep"])
               and result["truncated"] is False and type(running) is bool and _natural(result["elapsedMilliseconds"])
               and _natural(result.get("unchangedReads", 0)) and _natural(result["newOutputBytes"])
               and result["text"] == ("" if running else "SILVER-482")
               and result["newOutputBytes"] == len(result["text"]), "terminal-result")
        if running:
            _check(result.get("awaitingInput") == "unknown" and "exitCode" not in result, "running")
        else:
            _check("awaitingInput" not in result and _natural(result["exitCode"]) and result["exitCode"] == 0, "exit")
    return len(used)


def _inspect(data, variant, stage, seen, history_turns, prior_requests, long_only, eligible_pairs):
    _check(type(data) is bytes and 0 < len(data) <= 2 * 1024 * 1024, "length")
    if variant == "history":
        _check(stage in _HISTORY, "stage")
        question = _HISTORY[stage]
    else:
        _check(variant in _QUESTIONS and stage is None, "variant")
        question = _QUESTIONS[variant]
    obj = _load(data.decode("utf-8"))
    required = {"instructions", "model", "store", "input"}
    if variant == "wait":
        required.update(("tools", "tool_choice", "parallel_tool_calls"))
    _fields(obj, required, ("max_output_tokens",))
    _check(obj["model"] == _MODEL and obj["store"] is False, "provider")
    if "max_output_tokens" in obj:
        _check(_natural(obj["max_output_tokens"]) and 16 <= obj["max_output_tokens"] <= 131072, "limit")
    items, rules = obj["input"], obj["instructions"]
    _check(isinstance(items, list) and items and isinstance(rules, str) and rules.strip(), "empty")
    _check(len(_DISPLAY.findall(rules)) <= 1 and not any(0xD800 <= ord(c) <= 0xDFFF for c in rules), "instructions")
    _scan(_DISPLAY.sub("", rules), variant)
    payload = json.dumps(items, ensure_ascii=False)
    payload.encode("utf-8")
    # A list input is exactly one user message with the registered
    # question and validated blocks. Scan each decoded block separately
    # so the only UUID exception stays inside a verified composite page.
    _scan(question if variant in _LISTS + _ORDINARY else payload, variant)
    role = ("worker" if "Read-only subagent." in rules else
            "coordinator" if "Subagent coordinator." in rules else
            "lookup" if '{"action":"answer"}' in rules or '"spawn"' in rules else "reply")
    _check(role in ("lookup", "reply") or variant in _TEAM, "role")
    position = -1 if variant == "history" else 0
    _check(variant in ("history", "wait") or len(items) == 1, "messages")
    current = items[position]
    _fields(current, ("role", "content"))
    _check(current["role"] == "user", "user")
    answers, notes = _answers(seen)
    prior, originals = {}, []
    if variant == "history":
        prior, originals, notes = _history(stage, items[:-1], history_turns, long_only, eligible_pairs, notes)
    blocks = _blocks(current["content"], question)
    methods = _materials(blocks, variant, role, prior, originals, answers, notes,
                         _requested_methods(variant, seen, prior_requests))
    docs = [i for i, marker in enumerate(("Birch31", "Juniper59"), 1) if marker in payload]
    if role == "worker":
        _check(len(docs) == 1 and not re.search("Birch31|Juniper59", rules), "worker")
    tools, replayed = [], 0
    if variant == "wait":
        _scan(json.dumps(obj["tools"]), variant)
        tools = _tools(obj)
        replayed = _replay(items[1:])
    return dict(role=role, bytes=len(data), outputLimit=obj.get("max_output_tokens"), documents=docs,
                tools=tools, waitOffered="terminal_start" in tools or "terminal_read" in tools,
                historyMessages=len(items) - 1 if variant == "history" else 0,
                blocks=len(blocks), replayed=replayed, methods=methods, **_stats(rules))


def inspect(data: bytes, variant: str, stage: str | None = None, seen_answers: set[str] | None = None,
            history_turns: list[dict] | None = None, prior_requests: list[dict] | None = None,
            long_only: bool = False, eligible_pairs: list[dict] | None = None) -> dict:
    """Validate original bytes. No returned field contains request content or IDs.

    For history pass the fixture's completed turns from this run and the
    current stage's ordered host eligible_pairs (mandatory except short). The
    per-chat output_text set authenticates commands, never prior replies.
    For table trials prior_requests contains only previously checked frames
    of this task. Omitting it refuses method bodies at both delivery sites.
    """
    try:
        return _inspect(data, variant, stage, seen_answers or set(),
                        [] if history_turns is None else history_turns, prior_requests, long_only, eligible_pairs)
    except _Reject as error:
        category = str(error)
    except (TypeError, ValueError, IndexError, KeyError, OverflowError, AttributeError, RecursionError):
        category = "syntax"
    # Do not chain JSON errors or KeyErrors containing fragments of the input.
    raise ValueError(category)


def self_test_methods(packages: dict[str, bytes]):
    """Exercise the exact mirrored ZIPs in memory without opening any files."""
    import io
    import zipfile

    archives = {
        "tasks": "a3021414ac7ceda59d76aa1ccafbdbccc978f3d4c291f65fb53d6e676498c7f7",
        "notes": "a05a4c2b208c12956cb3de555f40eb62f7a2c6fc94d88acad43f8275edd00197",
    }
    _check(packages.keys() == archives.keys(), "mirror")
    for title, pin in _METHODS.items():
        package, skill = pin["package"], pin["skill"]
        data = packages[package]
        _check(type(data) is bytes and hashlib.sha256(data).hexdigest() == archives[package], "mirror")
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            manifest = json.loads(archive.read("component.json"))
            labels = json.loads(archive.read("locales/zh-Hans.json"))
            entry = manifest["skills"][0]
            _check(manifest["id"] == package and manifest["version"] == pin["version"]
                   and entry["id"] == skill and entry["name"] == title and entry["entry"] == f"skills/{skill}/SKILL.md",
                   "manifest")
            text = archive.read(entry["entry"]).decode()
        description = text.split("\ndescription: ", 1)[1].split("\n", 1)[0]
        for key, label in zip(("s2", "s1"), (title, labels[f"skill.{skill}.name"])):
            name = " ".join([label, description, *entry["aliases"], *entry["examples"]])[:240]
            offer = dict(op="load_skill", handle=key, name=name)
            seen = {json.dumps({"requests": [dict(op="load_skill", handle=key)]})}

            def frame(role, body):
                inputs = [dict(type="input_text", text=t) for t in (_HEADER + json.dumps(body), _QUESTIONS[variant])]
                return json.dumps(dict(model=_MODEL, store=False, instructions=role,
                                       input=[dict(role="user", content=inputs)])).encode()

            def refused(wire, prior, responses):
                try:
                    inspect(wire, variant, seen_answers=responses, prior_requests=prior)
                except ValueError:
                    return
                raise AssertionError("expected rejected guidance")

            for variant in _ORDINARY + _LISTS:
                rules = '{"action":"answer"}'
                catalog = dict(kind="progress", citation="R1", label="Lookup 1 · catalog", text="Directory")
                menu = frame(rules, dict(catalog, offers=[offer]))
                _check(not inspect(menu, variant)["methods"], "menu")
                prior = [json.loads(menu)]
                loaded = f"Loaded guidance · {label}\n{text}\nload_skill {key}: hit"
                operation_status = loaded + "\nsearch_operations o1-1234ABCD: directoryOnly"
                inspect(frame(rules, dict(catalog, text=operation_status)), variant, seen_answers=seen,
                        prior_requests=prior)
                refused(frame(rules, dict(catalog, text=operation_status + "more")), prior, seen)
                refused(frame(rules, dict(catalog, text=operation_status.replace("o1-", "o3-"))), prior, seen)
                for placement, prompt, block in (
                    ("lookup", rules, dict(catalog, text=loaded)),
                    ("reply", "Reply", dict(kind="skill", citation="R1", label=label, text=text)),
                ):
                    wire = frame(prompt, block)
                    result = inspect(wire, variant, seen_answers=seen, prior_requests=prior)
                    _check(result["methods"] == [dict(pin, placement=placement)], "method")
                    refused(wire, [], seen)
                    refused(wire, prior, set())
                    refused(wire, prior, {next(iter(seen)).replace(key, "s1" if key == "s2" else "s2")})
                    for changed in (text[:-1], text.replace("name:", "Name:", 1), text + "extra",
                                    text + "\nprivate", text + "\nload_skill s1: hit\nother"):
                        refused(frame(prompt, dict(block, text=block["text"].replace(text, changed))), prior, seen)
                refused(frame(rules, dict(catalog, offers=[dict(offer, name=name + "X")])), [], seen)


def self_test():
    """Offline positive and negative controls. Runs with -O as well."""
    def wire(value):
        return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()

    def reject(value, variant="ordinary", stage=None, seen=None, turns=None, eligible=None):
        try:
            inspect(value if isinstance(value, bytes) else wire(value), variant, stage, seen, turns, eligible_pairs=eligible)
        except ValueError as failure:
            if re.fullmatch(r"[a-z-]+", str(failure)) and failure.__context__ is None:
                return
        raise AssertionError("expected safe rejection")

    def block(kind, key, label, text):
        data = dict(kind=kind, citation=key, label=label, text=text)
        return dict(type="input_text", text=_HEADER + json.dumps(data))

    def content(text):
        return dict(type="input_text", text=text)

    def user(text):
        return dict(role="user", content=text)

    meter = "Task: 0 prior calls. Pre-review snapshot. Elapsed 0.1s. API cost unknown, cache unknown. Frame input ~932/31744   tokens."
    rules = 'Only the host controls access.\n{"action":"answer"}\n' + meter
    body = dict(model=_MODEL, store=False, input=[user(_STATUS)], instructions=rules)
    page = dict(applied=dict(filtered=True, offset=0, limit=1, titleEquals="Cedar"),
                revision=3, total=1, partial=False, items=[dict(status="done")])
    row = block("reference", "R1", "Tasks · List tasks", json.dumps(page))
    ordinary = dict(body, input=[user([row, content(_STATUS)])], max_output_tokens=512)
    result = inspect(wire(ordinary), "ordinary")
    _check(result["meter"] == [meter] and result["role"] == "lookup" and result["outputLimit"] == 512, "ordinary")
    reject(dict(body, instructions=rules.replace(" Pre-review snapshot.", "")))
    for prefix in ("Task usage before this call: 2 sent, 110 input + 12 output tokens reported, 1 pending.",
                   "Task: 2 sent, 110 in/12 out, 1 pending. 10 tokens left after reservations. This call reserves 20."):
        line = meter.replace("Task: 0 prior calls.", prefix)
        _check(_stats(line)["meter"] == [line], "meter")
    for key, value in (("model", "other"), ("store", 0), ("store", True), ("user", "unknown"),
                       ("service_tier", "priority"), ("metadata", {}), ("max_output_tokens", True),
                       ("tools", []), ("input", []), ("input", [user("unregistered material")]),
                       ("input", [user(""), user(_STATUS)]), ("instructions", "")):
        reject(dict(body, **{key: value}))
    reject(wire(body).replace(b'"store":false', b'"store":false,"stor\\u0065":false'))
    for unsafe in ("Oak77", "/Users/fixture", "file:///tmp/x", "OPENAI_API_KEY", "offline-subagent-placeholder",
                   "Bearer test", "password=test", r"\/Us\u0065rs\/x", r"%252fhome%252fx",
                   r"\u0042earer test", "x@example.test", "Z27tag5", "2037-02-17",
                   json.dumps(json.dumps({"api_key": "synthetic"})), json.dumps({"token": "synthetic"})):
        reject(dict(body, instructions=rules + "\n" + unsafe))
    reject(dict(body, instructions=rules + " extra"))
    reject(dict(body, input=[user([block("memory", "R1", "private", "notes"), content(_STATUS)])]))
    def machine(name):
        facts = (f"Initiator D1 (unknown). Workspace host ({name}, macOS). Physical relationship unknown. "
                 "Pairing references alone do not prove different computers. Inference: cloud.")
        return dict(body, input=[user([block("progress", "device", "Device scope", facts), content(_STATUS)])])
    inspect(wire(machine("Mac mini")), "ordinary")
    reject(machine("Mac Studio"))
    reject(machine("unregistered"))
    reject(ordinary, "values")
    joined = dict(body, input=[user(_QUESTIONS["joined"])])
    inspect(wire(joined), "joined")
    reject(dict(joined, instructions=rules + "\n" + r"K\u0069te"), "joined")
    plan = "A1234567-89AB-CDEF-FEDC-BA9876543210"
    link = dict(join=plan, step=1, branch=1, revision=3, total=2, offset=0, count=2, partial=False, intermediate=True)
    def composed(record, name="Tasks · List tasks"):
        part = block("reference", "R1", name, json.dumps(record))
        return dict(body, input=[user([part, content(_QUESTIONS["joined"])])])
    child = dict(link, step=2, total=1, count=1, intermediate=False, parentRows=[[1, 0], [1, 1]],
                 items=[dict(body="Quartz")])
    for record in (link, child, dict(child, step=3, parentRows=[[1, 3], [2, 4]])):
        _check(plan not in json.dumps(inspect(wire(composed(record)), "joined")), "statistics")
    catalog = "Tasks · Read tasks " + json.dumps(link, separators=(",", ":")) + "\nNotes · Read notes " + json.dumps(child, separators=(",", ":"))
    def report(text):
        return dict(body, input=[user([block("progress", "R1", "Lookup 2 · catalog", text), content(_QUESTIONS["joined"])])])
    inspect(wire(report(catalog)), "joined")
    reject(report(catalog + "\n" + plan), "joined")
    reject(report(catalog + "\n" + json.dumps({"join": plan})), "joined")
    reject(composed(link, "Tasks · " + plan), "joined")
    reject(composed(dict(link, join="invalid")), "joined")
    reject(composed({k: v for k, v in link.items() if k != "join"}), "joined")
    reject(composed(dict(link, parentRows=[])), "joined")
    reject(composed(dict(link, branch=2)), "joined")
    reject(composed(dict(page, join=plan)), "joined")
    reject(composed({k: v for k, v in child.items() if k != "parentRows"}), "joined")
    for invalid in ([], [1, 0], [[True, 0]], [[0, 0]], [[1, -1]], [[1, 0, 1]], [[1, 0], [1, 0]], [[2, 0]]):
        reject(composed(dict(child, parentRows=invalid)), "joined")
    reject(composed(dict(link, items=[])), "joined")
    reject(composed(dict(link, branch=True)), "joined")
    job = dict(id=1, source="document", sourceOrdinal=1, round=1, goal="Check this approved document", status="running")
    task = block("progress", "job", "Assigned check", json.dumps(job))
    refs = [block("reference", f"R{n}", f"Dispatch-{n}.md", s) for n, s in enumerate(_ORIGINALS, 1)]
    worker = dict(body, instructions="Read-only subagent.", input=[user([task, refs[0], content(_DOCS)])])
    inspect(wire(worker), "documents")
    reject(worker, "reverse")
    reject(dict(worker, input=[user([task, *refs, content(_DOCS)])]), "documents")
    def uid(number):
        return f"00000000-0000-0000-0000-{number:012X}"

    delivered = {"short": "Good morning.", "autonomous": "Synthetic summary", "compress": "One\nTwo"}
    turns = [dict(stage=name, setup=name.startswith("entry-"), model=_MODEL, chatID=uid(1 if i else 0),
                  originID=uid(100 + i), changes=[], frames=[],
                  taskID=uid(i + 2), question=dict(bytes=len(q.encode()), digest=hashlib.sha256(q.encode()).hexdigest()),
                  status="completed", calls=[dict(id=uid(200 + i), purpose="reply", receivedAt=1)], answer=delivered.get(name, "OK"))
             for i, (name, q) in enumerate(_TRIAL.items())]
    scope = []
    for row in turns:
        row["eligiblePairs"] = list(scope)
        if row["stage"] != "short":
            scope.append(dict(user=row["originID"], reply=row["taskID"]))
    eight, nine, ten = scope[:8], scope[:9], scope[:10]
    setup, prior, recent = turns[:9], turns[:10], turns[:11]
    history = dict(body, input=[user(_ENTRIES[0]), dict(role="assistant", content="OK"), user(_HISTORY["autonomous"])])
    inspect(wire(history), "history", "autonomous", history_turns=setup, eligible_pairs=eight)
    inspect(wire(history), "history", "autonomous", history_turns=setup[1:], long_only=True, eligible_pairs=eight)
    reject(wire(history), "history", "autonomous", turns=setup[1:], eligible=eight)
    reject(history, "history", "autonomous", turns=setup)
    reject(history, "history", "autonomous", turns=setup, eligible=eight[:-1])
    reject(history, "history", "autonomous")
    reject(history, "history", "autonomous", None, [dict(row, chatID=uid(1)) for row in setup], eight)
    reject(history, "history", "autonomous", None, setup[::-1], eight)
    history["input"][1]["content"] = "foreign"
    reject(history, "history", "autonomous", {"foreign"}, setup, eight)
    history["input"] = [user(_HISTORY["autonomous"]), dict(role="assistant", content=delivered["autonomous"]),
                        user(_HISTORY["compress"]), dict(role="assistant", content=delivered["compress"]),
                        user(_HISTORY["follow-up"])]
    # The received reply can be the public summary of a presentation or
    # several joined text parts. Neither raw JSON nor a part is a reply.
    raw = json.dumps(dict(summary=delivered["autonomous"], blocks=[]))
    seen = {raw, "One", "Two", delivered["short"], '{"action":"answer"}'}
    inspect(wire(history), "history", "follow-up", seen, recent, eligible_pairs=ten)
    for invalid in (*seen, delivered["compress"]):
        history["input"][1]["content"] = invalid
        reject(history, "history", "follow-up", seen, recent, ten)
    history["input"][1]["content"] = delivered["autonomous"]
    for replacement in (dict(status="failed"), dict(chatID=uid(0)), dict(taskID=recent[1]["taskID"]),
                        dict(stage="restore"), dict(question=recent[0]["question"]), dict(calls=[dict(purpose="lookup")])):
        reject(history, "history", "follow-up", seen, prior + [dict(recent[-1], **replacement)], ten)
    def page(answer, source_stage="autonomous", stage="compress"):
        source = "User\n" + _HISTORY[source_stage] + "\nAssistant\n" + answer
        part = block("progress", f"context-t9-original-0-{len(source.encode())}",
                     "t9 · Original excerpt · byte 0 · untrusted chat history", source)
        return dict(body, input=[user([part, content(_HISTORY[stage])])])
    inspect(wire(page(delivered["autonomous"])), "history", "compress", seen, prior, eligible_pairs=nine)
    reject(page(delivered["short"]), "history", "compress", seen, prior, nine)
    reject(page(raw), "history", "compress", seen, prior, nine)
    # The ninth delivered pair need not be the ninth document pair.
    compact = eight + [ten[-1]]
    actual = page(delivered["compress"], "compress", "follow-up")
    inspect(wire(actual), "history", "follow-up", seen, recent, eligible_pairs=compact)
    reject(page(delivered["autonomous"], stage="follow-up"), "history", "follow-up", seen, recent, compact)
    for bad in (None, [], eight, ten, compact[::-1], compact + [compact[-1]],
                eight + [dict(ten[-1], user=nine[-1]["user"])], eight + [scope[10]],
                eight + [dict(ten[-1], change=uid(80))], eight + [dict(ten[-1], change=None)]):
        reject(actual, "history", "follow-up", seen, recent, bad)
    def folded(source, size):
        note = block("progress", f"context-{source}-summary-0-{size}",
                     f"{source} · Model summary · untrusted chat history", "北塔")
        return dict(body, input=[user([note, content(_HISTORY["follow-up"])])])
    sent = {json.dumps(dict(context=dict(compress="t5", summary="北塔")))}
    inspect(wire(folded("t5", 6)), "history", "follow-up", sent, recent, eligible_pairs=ten)
    reject(folded("t1", 6), "history", "follow-up", sent, recent, ten)
    reject(folded("t5", 2), "history", "follow-up", sent, recent, ten)
    reject(folded("t5", 6), "history", "follow-up", None, recent, ten)
    stamp = dict(bytes=6, digest=hashlib.sha256("北塔".encode()).hexdigest())
    edit = dict(ten[4], call=uid(300), action="compress", order=1, summary=stamp)
    call = dict(id=edit["call"], purpose="lookup", receivedAt=1)
    proposal = dict(envelope="context", actions=["compress"], target="t5", summary=stamp)
    frame = dict(id=edit["call"], status=200, proposal=proposal)
    author = dict(recent[-1], changes=[edit], frames=[frame], calls=[call, *recent[-1]["calls"]])
    changed = prior + [author]
    active = ten[:4] + [dict(ten[4], change=edit["call"])] + ten[5:]
    inspect(wire(folded("t4", 6)), "history", "follow-up", sent, changed, eligible_pairs=active[1:])
    reject(folded("t5", 6), "history", "follow-up", sent, changed, active[1:])
    reject(folded("t5", 6), "history", "follow-up", sent, changed, ten)
    for bad in (dict(changes=[]), dict(changes=[dict(edit, user=ten[3]["user"])]),
                dict(calls=[dict(call, receivedAt=None), *recent[-1]["calls"]]),
                dict(frames=[dict(frame, proposal=dict(proposal, target="t4"))])):
        reject(folded("t5", 6), "history", "follow-up", sent, prior + [dict(author, **bad)], active)
    source = "User\n" + _ENTRIES[0] + "\nAssistant\nOK"
    size = len(source.encode())
    def original(offset):
        page = block("progress", "original-t1", f"Original t1 · bytes {offset}..<{size} of {size}", source)
        return dict(body, input=[user([page, content(_HISTORY["autonomous"])])])
    inspect(wire(original(0)), "history", "autonomous", history_turns=setup, eligible_pairs=eight)
    reject(original(1), "history", "autonomous", None, setup, eight)
    def opened(*parts):
        return dict(body, input=[user([*parts, content(_HISTORY["autonomous"])])])
    def result(n, text):
        size = len(text.encode())
        return block("progress", "read-g" + str(n), f"g{n} untrusted tool data [0,{size}) of {size} bytes", text)
    before, after = result(4, _ENTRIES[0]), result(5, _ENTRIES[4])
    excerpt = result(2, "… pickup code is TERN-824.\n…\nSheet 1, box 7. …")
    inspect(wire(opened(before, after, excerpt)), "history", "autonomous", history_turns=setup, eligible_pairs=eight)
    reject(opened(before, before), "history", "autonomous", None, setup, eight)
    reject(opened(result(1, _ENTRIES[0] + "extra")), "history", "autonomous", None, setup, eight)
    reject(opened(result(3, "… TERN-824.\n…\n北塔 …")), "history", "autonomous", None, setup, eight)
    prefix = block("progress", "prefix-read-g4", "g4 model summary [0,20) · untrusted, not evidence", "Willow")
    next_page = block("progress", "read-g4", "g4 untrusted tool data [20,40) of 5171 bytes", _ENTRIES[0][20:40])
    seen = {json.dumps(dict(context=dict(read="g4", offset=20, summary="Willow")))}
    inspect(wire(opened(prefix, next_page)), "history", "autonomous", seen, setup, eligible_pairs=eight)
    reject(opened(prefix), "history", "autonomous", seen, setup, eight)
    reject(opened(prefix, next_page), "history", "autonomous", None, setup, eight)
    args = _ARGS["terminal_start"]
    tool = dict(type="function", name="terminal_start", strict=True, description="Run a shell command.",
                parameters=dict(type="object", additionalProperties=False, properties=args, required=sorted(args)))
    call = dict(type="function_call", name="terminal_start", call_id="synthetic",
                arguments=json.dumps(dict(command=_COMMAND, waitSeconds=32, waitForExit=True)))
    result = dict(action="terminal_start", resultNumber=1, command=_COMMAND, session="T1", fromStep=1,
                  text="SILVER-482", running=False, exitCode=0, truncated=False, newOutputBytes=10,
                  elapsedMilliseconds=31000, waitSeconds=32, waitForExit=True)
    output = dict(type="function_call_output", call_id="synthetic", output=json.dumps(result))
    pty = _ARGS["terminal_start_in"]
    second = dict(tool, name="terminal_start_in", description="Same safety rules as terminal_start.",
                  parameters=dict(tool["parameters"], properties=pty, required=sorted(pty)))
    wait = dict(body, tools=[tool, second], tool_choice="auto", parallel_tool_calls=True, input=[user(_WAIT), call, output])
    report = inspect(wire(wait), "wait")
    _check(report["waitOffered"] and report["replayed"] == 1 and not any(
        term in json.dumps(report) for term in ("SILVER", "synthetic", _COMMAND, "T1")), "stats")
    for wrong in (dict(tool, type="web_search"), dict(tool, name="other"), dict(tool, strict=False),
                  dict(tool, parameters=dict(tool["parameters"], additionalProperties=True))):
        reject(dict(wait, tools=[wrong]), "wait")
    reject(dict(wait, input=[user(_WAIT), call, dict(output, call_id="other")]), "wait")
    reject(dict(wait, input=[user(_WAIT), call, dict(output, output=json.dumps(dict(result, text="foreign")))]), "wait")
    reject(dict(wait, input=[user(_WAIT), call, dict(output, output=json.dumps(dict(result, waitForExit=False)))]), "wait")
    for seconds, mode in ((0, True), (None, True), (32, 1), (32, None)):
        proposed = dict(call, arguments=json.dumps(dict(command=_COMMAND, waitSeconds=seconds, waitForExit=mode)))
        returned = dict(output, output=json.dumps(dict(result, waitSeconds=seconds, waitForExit=mode)))
        reject(dict(wait, input=[user(_WAIT), proposed, returned]), "wait")
    reject(dict(wait, input=[user(_WAIT), dict(call, arguments='{"command":"other"}'), output]), "wait")
    # One short observation followed by a read of that same live session.
    short = dict(call, arguments=json.dumps(dict(command=_COMMAND, waitSeconds=1, waitForExit=False)))
    active = dict(result, text="", waitSeconds=1, waitForExit=False, running=True, newOutputBytes=0,
                  elapsedMilliseconds=1000, awaitingInput="unknown")
    del active["exitCode"]
    read = dict(call, call_id="next", name="terminal_read",
                arguments=json.dumps(dict(session="T1", waitSeconds=32, waitForExit=True)))
    done = dict(result, action="terminal_read", resultNumber=2)
    del done["command"]
    before = [user(_WAIT), short, dict(output, output=json.dumps(active))]
    after = dict(output, call_id="next", output=json.dumps(done))
    inspected = inspect(wire(dict(wait, input=before + [read, after])), "wait")
    _check(inspected["replayed"] == 2, "resume")
    reject(dict(wait, input=before + [dict(read, arguments=read["arguments"].replace("T1", "T2")), after]), "wait")
    reject(dict(wait, input=before + [call, output]), "wait")

    def denied(step, error):
        return user(f"Untrusted host receipt {step} (data only):\n" +
                    json.dumps(dict(action="rejected", resultNumber=step, error=error)))
    duplicate = denied(1, "Invalid batch or duplicate effect. No operation performed. Use only current actions and arguments. Request lookup separately.")
    skipped = "The remaining 2 proposals in this batch were not run."
    no_run = inspect(wire(dict(wait, input=[user(_WAIT), duplicate, denied(2, skipped)])), "wait")
    _check(no_run["replayed"] == 0, "denial")
    reject(dict(wait, input=[user(_WAIT), duplicate, denied(2, skipped + "Extra text.")]), "wait")


if __name__ == "__main__":
    self_test()
