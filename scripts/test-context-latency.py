#!/usr/bin/env python3
"""Serial, synthetic loopback timings. Pass an already-built debug AidesServer.

    python3 -B scripts/test-context-latency.py .build/debug/AidesServer --case long --rows
    python3 -B scripts/test-context-latency.py .build/debug/AidesServer --case short --stages
    python3 -B scripts/test-context-latency.py .build/debug/AidesServer --case stream

Each case emits one JSON object. Non-streaming runs use test-server's
original 120 ms state polling through the final trace. --stages additionally
reads timestamp-only markers from the isolated debug service. The stream
case always enables them and checks that the first chunk reaches the other
client before the full synthetic answer is delivered. No UI paint timing.

acceptedMS ends at the submission response. Preparation starts immediately
before TurnPreparation.prepare. Dispatch is entry to the mock after policy
validation. textToClientMS starts just before the first model callback and
includes the paired preview wakeup (previously polled at 160 ms while empty).
Preparation and the submission response may overlap.
visibleMS and polledCompletionMS both start at submission. The latter ends
when the sender observes completion. P95 uses nearest
rank for at least 20 samples and is omitted on smaller groups.
"""
import argparse
from collections import Counter
from contextlib import closing
import json
import math
import os
from pathlib import Path
import runpy
import sqlite3
from statistics import median
import tempfile
import time

fixture = runpy.run_path(str(Path(__file__).with_name("test-context.py")))
helpers, uid, Server = (fixture[k] for k in ("fixtures", "uid", "Server"))
find, require = helpers["find"], helpers["require"]
CASES = {"long": 108, "title": 108, "short": 8, "stream": 20}
FIRST = "We begin at noon."
FULL = FIRST + " We finish at two."


class Observer(fixture["Client"]):
    def state(self):
        # Reuse the last completion poll to check the actual pair and identity.
        self.last = super().state()
        return self.last


def now():
    # Match the server. On older macOS Python, monotonic_ns is process relative.
    return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)


def milliseconds(start, end):
    return round((end - start) / 1_000_000, 3)


def intervals(log, offset, row, start, visible, completed):
    # One task at a time, from the pre-submit offset (also after log truncation
    # on restart). Ignore all other log lines. Never export absolute timestamps.
    with log.open("rb") as file:
        file.seek(offset)
        events = [line.split() for line in file if line.startswith(b"AIDES_LATENCY ")]
    # The submission's final membership check and the queued worker run
    # concurrently. Validate each ordered stream independently.
    names = [b"committed", b"validating", b"validated"]
    response = [event for event in events if event[1] in names]
    if response:
        require([e[1] for e in response] == names, "Missing submission timing")
        events = [event for event in events if event[1] not in names]
        commit, encode, check = [int(e[2]) for e in response]
        require(start <= commit <= encode <= check <= completed, "Mismatched submission clocks")
        row["throughCommitMS"] = milliseconds(start, commit)
        row["encodeMS"] = milliseconds(commit, encode)
        row["membershipMS"] = milliseconds(encode, check)
    expected = [b"prepare"] + [b"dispatch"] * row["calls"] + ([b"text"] if visible else [])
    require(row["calls"] >= 1 and [event[1] for event in events] == expected,
            "Incomplete or out-of-order timing markers")
    stamps = [int(event[2]) for event in events]
    sequence = [start] + stamps + ([visible] if visible else []) + [completed]
    require(sequence == sorted(sequence), "Mismatched timing clocks")
    row["submitToPrepareMS"] = milliseconds(start, stamps[0])
    row["prepareToDispatchMS"] = milliseconds(stamps[0], stamps[1])
    if visible:
        row["dispatchToTextMS"] = milliseconds(stamps[-2], stamps[-1])
        row["textToClientMS"] = milliseconds(stamps[-1], visible)


def stats(values):
    values = sorted(values)
    n = len(values)
    if not n:
        return None
    return dict(n=n, p50=round(median(values), 3),
                p95=values[math.ceil(.95 * n) - 1] if n >= 20 else None, maximum=values[-1])


def audit(server, tasks):
    # Only this disposable workspace. Keep the scan entirely outside timed trials.
    url = (server.data / "aides.sqlite3").as_uri() + "?mode=ro"
    calls = Counter()
    sizes = []
    with closing(sqlite3.connect(url, uri=True)) as db:
        db.execute("BEGIN")
        for (raw,) in db.execute("SELECT payload FROM context_v1 WHERE key LIKE 'call:%'"):
            record = json.loads(raw)
            if record.get("dispatchedAt") is None:
                continue
            task = record["taskID"]
            require(task in tasks, "Unrelated call")
            require(record.get("receivedAt") is not None, "Missing receipt")
            calls[task, record["purpose"]] += 1
        for key, size in db.execute("SELECT key, length(payload) FROM context_v1 WHERE key LIKE 'trace:%'"):
            require(key.split(":")[1] in tasks, "Unrelated trace")
            sizes.append(size)
    for task, count in tasks.items():
        require(calls[task, "reply"] == 1 and calls[task, "lookup"] == count - 1, "Dispatch mismatch")
    require(sum(calls.values()) == sum(tasks.values()), "Unexpected dispatch")
    require(len(sizes) == len(tasks), "Missing trace")
    return dict(dispatched=sum(calls.values()), extraCalls=sum(calls.values()) - len(tasks),
                traceCount=len(sizes), traceBytes=sum(sizes), maxTraceBytes=max(sizes, default=0))


def exercise(server, case, turns, rows, stages):
    streaming = case == "stream"
    if streaming or stages:
        server.environment["AIDES_TEST_CONTEXT_LATENCY"] = "1"
    start = now()
    public = server.start()
    starts = [milliseconds(start, now())]
    clients = [Observer(server.port, public.post("/pair", {"code": server.invite(), "name": name})["token"])
               for name in ("Sender", "Peer")]
    model = helpers["add_model"](clients[0], "Synthetic", "mock",
                                 "context-stream-fixture" if streaming else "context-fixture")
    tasks, overhead, history = {}, {}, []
    restarts = (43, 89) if case in ("long", "title") else (turns // 2,)
    for i in range(turns):
        if i == 0 or streaming:
            # Keep the input to the paced stream constant across trials.
            chat = uid()
            clients[0].post("/chats", dict(id=chat, title="Synthetic", role="task"))
        phase = "first" if i == 0 else "warm"
        if i and i in restarts:
            server.stop()
            start = now()
            server.start()
            starts.append(milliseconds(start, now()))
            phase = "restart"
        sender, peer = clients[i % 2], clients[1 - i % 2]
        width = 25 if case in ("short", "stream") else 850 + (37 * i) % 61
        text = ("过程记录\n" if case == "title" else "") + chr(0x5210 + i) * width + "。"
        if streaming:
            text = "Repeat exactly: " + FULL
        offset = server.log_path.stat().st_size if streaming or stages else None
        start = now()
        accepted = sender.post(f"/chats/{chat}/messages", dict(modelID=model, text=text))
        accepted_ms = milliseconds(start, now())
        task = accepted["tasks"][-1]["id"]
        row = dict(turn=i + 1, phase=phase, acceptedMS=accepted_ms)
        visible = None
        if streaming:
            preview = peer.request("GET", "/reply-preview", timeout=15).get("preview")
            visible = now()
            row["visibleMS"] = milliseconds(start, visible)
            require(preview and preview["id"] == task and preview["threadID"] == chat
                    and preview["text"] == FIRST, "No matching first visible chunk")
        helpers["wait_for_task"](sender, task, "completed")
        completed = now()
        trace = sender.request("GET", "/context/trace/" + task)
        row.update(polledCompletionMS=milliseconds(start, completed), throughTraceMS=milliseconds(start, now()))
        user, answer = find(sender.last["threads"], id=chat)["messages"][-2:]
        origin = find(accepted["threads"], id=chat)["messages"][-1]
        require(user["id"] == origin["id"] and user["role"] == "user" and user["text"] == text
                and answer["role"] == "assistant" and answer["id"] == task and task not in tasks,
                "Unexpected turn identity or ordering")
        require("localHistory" not in trace and "localMemory" not in trace, "Private trace exposed")
        tasks[task] = trace["calls"]
        row.update(inputBytes=trace["estimatedBytes"], calls=trace["calls"])
        if offset is not None:
            intervals(server.log_path, offset, row, start, visible, completed)
        if streaming:
            require(preview["originMessageID"] == origin["id"] and trace["calls"] == 1
                    and answer["text"] == FULL, "Mismatched final delivery")
        else:
            size = len(text.encode())
            expected = size + sum(history[-4:] if case != "short" else history)
            residual = trace["estimatedBytes"] - expected
            delta = residual - overhead.setdefault(i % 2, residual)
            history.append(size + len(answer["text"].encode()))
            row.update(byteDelta=delta,
                       restricted=trace["restricted"], sources=len(trace["sources"]),
                       omissions=len(trace["omissions"]), echo=answer["text"] == "模拟回复 · " + text,
                       goal=any(s["label"] in ("Earlier user goal", "latest") for s in trace["sources"]))
        rows.append(row)
    result = dict(case=case, turns=turns, processToHealthMS=starts, **audit(server, tasks))
    key = "visibleMS" if streaming else "throughTraceMS"
    result["phases"] = {p: stats(r[key] for r in rows if r["phase"] == p) for p in ("first", "warm", "restart")}
    result["metrics"] = {k: stats(r[k] for r in rows if k in r)
                         for k in ("acceptedMS", "throughCommitMS", "encodeMS", "membershipMS",
                                   "submitToPrepareMS", "prepareToDispatchMS", "dispatchToTextMS",
                                   "textToClientMS", "visibleMS", "polledCompletionMS", "throughTraceMS", "inputBytes")}
    result["measurement"] = ("Paired preview including long-poll wakeup. Synthetic waits 30 ms + 450 ms. "
                             "Final state polled every 120 ms."
                             if streaming else "Non-streaming echo. State poll interval 120 ms, then trace.")
    result["unobserved"] = ["uiPaintMS"] + [k for k, value in result["metrics"].items() if value is None]
    if not streaming:
        def anomalous(r):
            return r["byteDelta"] != 0 or r["sources"] or r["restricted"] or not r["echo"]

        result["checks"] = dict(postWindow=len(rows[5:]), deviations=sum(bool(anomalous(r)) for r in rows[5:]),
                                earlyDeviations=sum(bool(anomalous(r)) for r in rows[:5]),
                                restricted=sum(r["restricted"] for r in rows),
                                goal=sum(r["goal"] for r in rows), unexpectedEcho=sum(not r["echo"] for r in rows))
        if turns >= 20:
            result["throughTraceWindowsMS"] = {
                "first20": stats(r[key] for r in rows[:20]), "last20": stats(r[key] for r in rows[-20:])}
            if turns >= 64:
                result["throughTraceWindowsMS"]["45to64"] = stats(r[key] for r in rows[44:64])
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--case", choices=(*CASES, "all"), default="all")
    parser.add_argument("--turns", type=int, help="Override the selected case's turn count")
    parser.add_argument("--rows", action="store_true", help="Include each turn's numeric checks and timings")
    parser.add_argument("--stages", action="store_true", help="Measure preparation and dispatch on instrumented builds")
    parser.add_argument("--smoke", action="store_true", help="Six turns across the four cases")
    args = parser.parse_args()
    cases = CASES if args.case == "all" else {args.case: CASES[args.case]}
    if args.smoke:
        if args.case != "all" or args.turns:
            parser.error("--smoke runs separately")
        cases = dict(long=3, title=1, short=1, stream=1)
    if args.turns is not None:
        if args.case == "all" or not 1 <= args.turns <= (108 if args.case == "short" else 512):
            parser.error("Choose one case and 1–512 turns (short up to 108)")
        cases[args.case] = args.turns
    for case, turns in cases.items():
        rows = []
        try:
            with tempfile.TemporaryDirectory(prefix="aides-latency-") as directory:
                server = Server(args.binary.resolve(), Path(directory))
                try:
                    result = exercise(server, case, turns, rows, args.stages)
                finally:
                    server.stop()
        except Exception as error:
            # Existing helpers' exception strings can include URLs or server logs.
            print(json.dumps(dict(case=case, completedSamples=len(rows), error=type(error).__name__)), flush=True)
            return 1
        if args.rows:
            result["rows"] = rows
        print(json.dumps(result), flush=True)
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    raise SystemExit(main())
