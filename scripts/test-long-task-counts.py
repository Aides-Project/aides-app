#!/usr/bin/env python3
"""Offline fixtures for test-long-task.py --queue-check. No server or model."""
import json
from pathlib import Path
import runpy
import sqlite3
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


probe = runpy.run_path(str(Path(__file__).with_name("test-long-task.py")))
sentinel = "private-fixture-not-for-output"


class Counts(unittest.TestCase):
    def snapshot(self, failed="q", measured=True):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            db = sqlite3.connect(folder / "aides.sqlite3")
            db.executescript("CREATE TABLE state(id INT, payload TEXT);"
                             "CREATE TABLE context_v1(key TEXT, payload TEXT);"
                             "CREATE TABLE operation_v1(task TEXT, payload TEXT);")

            def put(key, row):
                db.execute("INSERT INTO context_v1 VALUES(?,?)", (key, json.dumps(row)))

            runs, messages = [], []
            for task in ("p", "q"):
                run = dict(id=task, modelID="m", chatID="chat", inputMessageID="origin-" + task)
                runs.append(run)
                pin = dict(taskID=task, basis=dict(target=dict(identifier="synthetic", window=8192), recall="standard"))
                if task == "p":
                    pin.update(steeredReplyID="main", followUps=[
                        dict(display=dict(mode="queue", queuedTaskID="q", status="started")),
                        dict(independentQuestion=True, sideDispatchID="side", sideReplyID="side",
                             display=dict(mode="steer", status="applied", answer="7", continued=True))])
                else:
                    pin.update(queuedAfter="p", queueHistoryRevision=4)
                put("request:" + task, pin)
                if task == failed:
                    run.update(status="failed", error="The model output exceeds the response size limit."
                               if measured else sentinel)
                    # A pre-dispatch restriction fence is not a fitted trace.
                    put("trace:" + task, dict(restricted=True, sources=[], omissions=[]))
                else:
                    run["status"] = "completed"
                    text = "LM86\n" + sentinel if task == "p" else "请提供摘要。" + sentinel
                    messages.append(dict(id=task, role="assistant", text=text))
                    put("trace:" + task, dict(completedAtRevision=14, restricted=task == "p",
                        sources=[dict(kind="reference", label=sentinel)], calls=1,
                        omissions=["The previous exchange was withheld."] if task == "q" else []))
            for key, task, tokens in [("main", "p", 48), ("side", "p", 3), ("child", "q", 2048)]:
                call = dict(taskID=task, modelID="m", purpose="reply", dispatchedAt="2026-01-01T01:00:01Z")
                if measured:
                    call.update(inputTokens=500, outputTokens=tokens, networkBytes=0,
                                receivedAt="2026-01-01T01:00:05Z")
                put("call:" + key, call)
            db.execute("INSERT INTO state VALUES(1,?)", (json.dumps(dict(runs=runs,
                app=dict(threads=[dict(id="chat", messages=messages)]))),))
            db.execute("INSERT INTO operation_v1 VALUES('p', ?)", (json.dumps(dict(
                entries=[dict(status="verified")] * 4, reservedSeconds=15)),))
            db.commit()
            db.close()
            with probe["counter_log"](folder, True, False) as log:
                log("start", fixture="synthetic", window=8192)
                log("submit", task="p")
                log("deliveryStart")
                log("deliveryEnd", seconds=1.234, waitingForLock=0.1)
                log("snapshot", server=SimpleNamespace(data=folder))
            raw = (folder / "queue-counts.json").read_text()
            self.assertNotIn(sentinel, raw)
            return json.loads(raw)

    def test_queue_limit_keeps_main_side_and_actual_receipts(self):
        out = self.snapshot()
        self.assertFalse(out["finished"] or out["queueObserved"])
        self.assertTrue(out["mainLatest"] and not out["mainStale"] and out["sideExact"])
        self.assertTrue(out["queueTaskOutputLimit"])
        child = out["runs"]["queueTask"]
        self.assertEqual((child["status"], child["reason"], child["window"]), ("failed", "outputLimit", 8192))
        self.assertEqual(child["trace"], "unknown")
        self.assertTrue(child["queueHistoryFrozen"])
        self.assertEqual(out["queueTask"][0]["outputTokens"], 2048)
        self.assertEqual(out["side"]["outputTokens"], 3)
        self.assertEqual(out["deliveryMS"], 1234)
        self.assertEqual(out["verifiedSteps"], 4)
        self.assertTrue(child["modelMatches"])
        self.assertEqual(child["calls"][0]["dispatchReceiptSeconds"], 4)
        self.assertEqual(out["queueReceiptStatus"], "started")

    def test_parent_failure_still_counts_queue_without_claiming_protocol_pass(self):
        out = self.snapshot("p")
        self.assertFalse(out["finished"])
        self.assertEqual(out["mainLatest"], "unknown")
        self.assertTrue(out["queueObserved"] and out["queue"]["requestsSource"])
        self.assertTrue(out["runs"]["queueTask"]["trace"]["gap"])
        self.assertEqual(out["runs"]["queueTask"]["trace"]["historySources"], 0)
        self.assertEqual(out["runs"]["queueTask"]["reason"], "unknown")  # no provider stop in receipts

    def test_unreceived_call_and_unknown_error_are_not_zero_or_a_budget_hit(self):
        out = self.snapshot(measured=False)
        self.assertEqual(out["runs"]["queueTask"]["reason"], "unknown")
        self.assertEqual(out["runs"]["queueTask"]["calls"][0]["outputTokens"], "unknown")
        self.assertFalse(out["runs"]["queueTask"]["calls"][0]["received"])
        self.assertFalse(out["queueTaskOutputLimit"])

    def test_only_linked_citations_count_and_controlled_durations_are_not_inference(self):
        trace = probe["committed_trace"](dict(completedAtRevision=2,
            sources=[dict(kind="history", location=dict(id="p")), dict(kind="history", location=dict(id="other")),
                     dict(kind="instruction", location=dict(id="p"))], attachmentLabels=[sentinel]), {"p"})
        self.assertEqual((trace["sources"], trace["historySources"], trace["parentHistorySources"]), (3, 2, 1))
        self.assertEqual(trace["attachments"], 1)
        self.assertEqual(trace["firstTextMS"], "unknown")
        self.assertNotIn(sentinel, json.dumps(trace))

    def test_no_citation_does_not_mean_no_replay_dependency(self):
        for links, expected in [(["p", sentinel, "q", sentinel], 1), ({"q": sentinel}, 0),
                                (None, "unknown"), ([sentinel], "unknown")]:
            trace = probe["committed_trace"](dict(completedAtRevision=5, sources=[], localHistory=links,
                                                   candidateCount=11, estimatedBytes=470), {"p"})
            self.assertEqual(trace["parentHistorySources"], 0)
            self.assertEqual(trace["parentReplayDependencies"], expected)
            self.assertEqual((trace["candidateCount"], trace["estimatedBytes"]), (11, 470))
            self.assertNotIn(sentinel, json.dumps(trace))

    def test_early_failure_preserves_exit_status_and_redacts_exception(self):
        def broken(server, root, seconds, log, *args):
            log("submit", task="p")
            raise RuntimeError(sentinel)

        def host(binary, root, slot, log):
            return SimpleNamespace(data=root, release=lambda: None)

        entry = probe["main"]
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary) / "out"
            cli = ["long-task", __file__, "--staged", "--queue-check", "--out", str(out)]
            with patch.dict(entry.__globals__, TestHost=host, exercise=broken), patch.object(sys, "argv", cli):
                with self.assertRaises(SystemExit) as stopped:
                    entry()
            raw = (out / "queue-counts.json").read_text()
            self.assertNotIn(sentinel, raw + str(stopped.exception))
            self.assertFalse(json.loads(raw)["finished"])
            self.assertTrue(json.loads(raw)["incompleteSnapshot"])


if __name__ == "__main__":
    unittest.main()
