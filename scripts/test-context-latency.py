#!/usr/bin/env python3
"""Serial, synthetic loopback timings. Pass an already-built debug AidesServer.

    python3 -B scripts/test-context-latency.py .build/debug/AidesServer --case long --rows

Each case emits one JSON object. Times are monotonic milliseconds at the
HTTP client, never UI paint or a provider token clock. Non-streaming runs
use test-server's original 120 ms state polling through the final trace.
The live preview fixture sends one non-empty chunk and waits for cancellation.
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
from time import monotonic_ns

fixture = runpy.run_path(str(Path(__file__).with_name("test-context.py")))
helpers, uid, Server = (fixture[k] for k in ("fixtures", "uid", "Server"))
find, require = helpers["find"], helpers["require"]
CASES = {"long": 108, "title": 108, "short": 8, "stream": 20}


class Observer(fixture["Client"]):
    def state(self):
        # Reuse the last completion poll to check the actual pair and identity.
        self.last = super().state()
        return self.last


def elapsed(start):
    return round((monotonic_ns() - start) / 1_000_000, 3)


def stats(values):
    values = sorted(values)
    n = len(values)
    if not n:
        return None
    return dict(n=n, p50=round(median(values), 3),
                p95=values[math.ceil(.95 * n) - 1] if n >= 20 else None, maximum=values[-1])


def audit(server, tasks, streaming):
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
            if not streaming:
                require(record.get("receivedAt") is not None, "Missing receipt")
            calls[task, record["purpose"]] += 1
        for key, size in db.execute("SELECT key, length(payload) FROM context_v1 WHERE key LIKE 'trace:%'"):
            require(key.split(":")[1] in tasks, "Unrelated trace")
            sizes.append(size)
    for task, count in tasks.items():
        require(calls[task, "reply"] == 1 and calls[task, "lookup"] == count - 1, "Dispatch mismatch")
    require(sum(calls.values()) == sum(tasks.values()), "Unexpected dispatch")
    if not streaming:
        require(len(sizes) == len(tasks), "Missing trace")
    return dict(dispatched=sum(calls.values()), extraCalls=sum(calls.values()) - len(tasks),
                traceCount=len(sizes), traceBytes=sum(sizes), maxTraceBytes=max(sizes, default=0))


def exercise(server, case, turns, rows):
    streaming = case == "stream"
    start = monotonic_ns()
    public = server.start()
    starts = [elapsed(start)]
    clients = [Observer(server.port, public.post("/pair", {"code": server.invite(), "name": name})["token"])
               for name in ("Sender", "Peer")]
    model = helpers["add_model"](clients[0], "Synthetic", "mock",
                                 "context-pause-fixture" if streaming else "context-fixture")
    tasks, overhead, history = {}, {}, []
    restarts = (43, 89) if case in ("long", "title") else (turns // 2,)
    for i in range(turns):
        if i == 0 or streaming:
            # A cancelled stream must not turn the next sample into a gap recovery.
            chat = uid()
            clients[0].post("/chats", dict(id=chat, title="Synthetic", role="task"))
        phase = "first" if i == 0 else "warm"
        if i and i in restarts:
            server.stop()
            start = monotonic_ns()
            server.start()
            starts.append(elapsed(start))
            phase = "restart"
        sender, peer = clients[i % 2], clients[1 - i % 2]
        width = 25 if case in ("short", "stream") else 850 + (37 * i) % 61
        text = ("过程记录\n" if case == "title" else "") + chr(0x5210 + i) * width + "。"
        start = monotonic_ns()
        accepted = sender.post(f"/chats/{chat}/messages", dict(modelID=model, text=text))
        accepted_ms = elapsed(start)
        task = accepted["tasks"][-1]["id"]
        row = dict(turn=i + 1, phase=phase, acceptedMS=accepted_ms)
        if streaming:
            preview = peer.request("GET", "/reply-preview", timeout=15).get("preview")
            row["visibleMS"] = elapsed(start)
            require(preview and preview["id"] == task and preview["threadID"] == chat
                    and preview["text"].strip() == "Pending fixture draft", "No matching visible preview")
            origin = find(accepted["threads"], id=chat)["messages"][-1]
            require(origin["role"] == "user" and preview["originMessageID"] == origin["id"], "Wrong preview")
            tasks[task] = 1
            sender.post(f"/tasks/{task}/cancel", {})
            helpers["wait_for_task"](peer, task, "cancelled")
        else:
            helpers["wait_for_task"](sender, task, "completed")
            completed_ms = elapsed(start)
            trace = sender.request("GET", "/context/trace/" + task)
            row.update(polledCompletionMS=completed_ms, throughTraceMS=elapsed(start))
            user, answer = find(sender.last["threads"], id=chat)["messages"][-2:]
            origin = find(accepted["threads"], id=chat)["messages"][-1]
            require(user["id"] == origin["id"] and user["role"] == "user" and user["text"] == text
                    and answer["role"] == "assistant" and answer["id"] == task and task not in tasks,
                    "Unexpected turn identity or ordering")
            require("localHistory" not in trace and "localMemory" not in trace, "Private trace exposed")
            tasks[task] = trace["calls"]
            size = len(text.encode())
            expected = size + sum(history[-4:] if case != "short" else history)
            residual = trace["estimatedBytes"] - expected
            delta = residual - overhead.setdefault(i % 2, residual)
            history.append(size + len(answer["text"].encode()))
            row.update(inputBytes=trace["estimatedBytes"], byteDelta=delta, calls=trace["calls"],
                       restricted=trace["restricted"], sources=len(trace["sources"]),
                       omissions=len(trace["omissions"]), echo=answer["text"] == "模拟回复 · " + text,
                       goal=any(s["label"] in ("Earlier user goal", "latest") for s in trace["sources"]))
        rows.append(row)
    result = dict(case=case, turns=turns, processToHealthMS=starts, **audit(server, tasks, streaming))
    key = "visibleMS" if streaming else "throughTraceMS"
    result["phases"] = {p: stats(r[key] for r in rows if r["phase"] == p) for p in ("first", "warm", "restart")}
    result["metrics"] = {k: stats(r[k] for r in rows if k in r)
                         for k in ("acceptedMS", "visibleMS", "polledCompletionMS", "throughTraceMS", "inputBytes")}
    result["measurement"] = ("Paired reply-preview, including long-poll wakeup. Cancelled after first text."
                             if streaming else "Non-streaming echo. State poll interval 120 ms, then trace.")
    result["unobserved"] = ["prepareToDispatchMS", "dispatchToTextMS", "textToClientMS", "uiPaintMS"]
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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--case", choices=(*CASES, "all"), default="all")
    parser.add_argument("--turns", type=int, help="Override the selected case's turn count")
    parser.add_argument("--rows", action="store_true", help="Include each turn's numeric checks and timings")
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
                    result = exercise(server, case, turns, rows)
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
