#!/usr/bin/env python3
"""Compare matched pairs of isolated loopback chats across a server restart."""
import argparse
from pathlib import Path
import runpy
import tempfile
import time
import uuid

fixture = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server = fixture["Client"], fixture["IsolatedServer"]


def exercise(server, task_state=False):
    public = server.start()
    clients = [Client(server.port, public.post("/pair", {"code": server.invite(), "name": name})["token"])
               for name in ("Sender", "Peer")]
    model = fixture["add_model"](clients[0], "Synthetic", "mock", "context-fixture")
    failed = []
    for name, width, keyword in (("short", 25, ""), ("long", 845, ""), ("match", 845, "蓝鲸")):
        chats = [str(uuid.uuid4()).upper() for _ in range(2)]
        for chat in chats:
            clients[0].post("/chats", {"id": chat, "title": "Synthetic", "role": "task"})
        seed = [("蓝鲸" if i == 0 else "") + c * width for i, c in enumerate("松竹梅兰菊")]
        deltas = []
        for n, question in enumerate(seed + [keyword + "列出两种图案。甲是海豚，乙是雨燕。", "就按第二个。", "继续。", "往下。"], 1):
            if n == 7:
                server.stop()
                server.start()
            client = clients[int(n == 7)]
            traces = []
            for variant, chat in enumerate(chats):
                text = question + ("纹" * 100 if variant and n == 6 else "")
                task = client.post(f"/chats/{chat}/messages", {"modelID": model, "text": text})["tasks"][-1]["id"]
                fixture["wait_for_task"](client, task, "completed")
                trace = client.request("GET", "/context/trace/" + task)
                fixture["require"](trace["calls"] == 1, "Unexpected lookup")
                fixture["require"]("localHistory" not in trace, "Private dependency IDs exposed")
                if n >= 6 and name == "match":
                    display = client.request("GET", "/context/trace/" + task + "?display=citation")
                    fixture["require"]("localHistory" not in display["trace"], "Private citation data exposed")
                    fixture["require"](trace["restricted"], "A local continuation became unrestricted")
                traces.append(trace)
            if n >= 6:
                delta = traces[1]["estimatedBytes"] - traces[0]["estimatedBytes"]
                deltas.append(delta)
                labels = [s["label"] for s in traces[0]["sources"]]
                print(name, n, "delta", delta, "sources", labels, "restricted", traces[0]["restricted"])
                if "Earlier user goal" in labels or (name == "match" and n == 6 and not any(label.startswith("Earlier user") for label in labels)):
                    failed.append((name, n, labels))
        if deltas != [300, 600, 600, 600]:
            failed.append((name, deltas))
    fixture["require"](not failed, f"Continuity failures: {failed}")
    if task_state:
        exercise_organization(clients[0], model)
        for prefix in ("中间进度", "过程记录"):
            exercise_task(server, clients, model, prefix)


def exercise_organization(client, model):
    for question, restricted in [
        ("整理下面三句，写成一段。甲乙丙。", False),
        ("同学已经整理好字卡，我们定在周五复习。", False),
        ("Organize these ideas in a list. Red, blue, orange.", False),
        ("I organized last week's event. We chose bright green.", False),
        ("请整理这台 Mac 的桌面文件。", True),
        ("Organize the files on this computer’s desktop.", True),
    ]:
        chat = str(uuid.uuid4()).upper()
        client.post("/chats", {"id": chat, "title": "Synthetic", "role": "task"})
        task = client.post(f"/chats/{chat}/messages", {"modelID": model, "text": question})["tasks"][-1]["id"]
        fixture["wait_for_task"](client, task, "completed")
        trace = client.request("GET", "/context/trace/" + task)
        fixture["require"](trace["restricted"] == restricted and trace["calls"] == 1, f"Unexpected scope for {question}")
    print("ordinary organization 4 and device operations 2 passed")


def exercise_task(server, clients, model, prefix):
    chat = str(uuid.uuid4()).upper()
    clients[0].post("/chats", {"id": chat, "title": "Synthetic", "role": "task"})
    opening = "任务：订做布袋。\n颜色：月白\n数量：八只\n" + "背景材料。" * 90 + "\n限制：仅准备样稿，未经确认禁止发出。"
    correction = "更正：数量改为十只，其他不变。"
    turns = [opening] + [prefix + " " + str(i) + " " + c * 880 for i, c in enumerate("一二三四五六七八九十甲乙丙丁戊己庚辛壬癸")]
    turns.insert(9, correction)
    turns += ["继续。", "这是我们上次选好的方案，照着继续。", "按之前的安排继续", "继续。", "接下来呢？", "往下。"]
    follow = len(turns) - 6
    start = time.monotonic()
    for i, text in enumerate(turns):
        if i == follow:
            server.stop()
            server.start()
        client = clients[int(i >= follow)]
        task = client.post(f"/chats/{chat}/messages", {"modelID": model, "text": text})["tasks"][-1]["id"]
        fixture["wait_for_task"](client, task, "completed")
        trace = client.request("GET", "/context/trace/" + task)
        fixture["require"](trace["calls"] == 1 and "localHistory" not in trace, f"turn={i + 1} calls={trace['calls']} disclosed={'localHistory' in trace}")
        fixture["require"](all(s["label"] != "latest" for s in trace["sources"]), "Duplicated automatic goal")
        if i >= follow:
            sources = [s for s in trace["sources"] if s["location"]["position"] == "task"]
            originals = [client.request("GET", f'/context/source/{task}/{s["id"]}')["text"] for s in sources]
            fixture["require"](originals == [opening, correction], "Lost original after restart")
            print("task", i + 1, "bytes", trace["estimatedBytes"], "sources", len(originals))
    print(prefix, "elapsed", round(time.monotonic() - start, 3), "seconds")
    client = clients[1]
    lookup = client.post(f"/chats/{chat}/messages", {"modelID": model, "text": "查找工作区里的记录。"})["tasks"][-1]["id"]
    fixture["wait_for_task"](client, lookup, "completed")
    trace = client.request("GET", "/context/trace/" + lookup)
    fixture["require"](trace["calls"] > 1, "Explicit workspace lookup skipped")
    print(prefix, "explicit lookup calls", trace["calls"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--task-state", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        server = Server(args.binary.resolve(), Path(tmp))
        try:
            exercise(server, args.task_state)
        finally:
            server.stop()
