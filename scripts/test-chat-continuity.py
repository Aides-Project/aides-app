#!/usr/bin/env python3
"""Compare matched pairs of isolated loopback chats across a server restart."""
import argparse
from pathlib import Path
import runpy
import tempfile
import uuid

fixture = runpy.run_path(str(Path(__file__).with_name("test-server.py")))
Client, Server = fixture["Client"], fixture["IsolatedServer"]


def exercise(server):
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
                if "Earlier user goal" in labels or (name == "match" and n == 6 and "Earlier user" not in labels):
                    failed.append((name, n, labels))
        if deltas != [300, 600, 600, 600]:
            failed.append((name, deltas))
    fixture["require"](not failed, f"Continuity failures: {failed}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        server = Server(args.binary.resolve(), Path(tmp))
        try:
            exercise(server)
        finally:
            server.stop()
