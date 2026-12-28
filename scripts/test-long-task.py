#!/usr/bin/env python3
"""Real-time, local-only recovery exercise for a Debug AidesServer.

Default runs use controlled inference, --staged also supports an installed MLX
model. --staged --interrupt needs an explicit Debug crash hook for the model.
Stock binaries enable that hook for mock inference only. --read-restart tests
concurrent manual recovery during a read-only call.
For the original summary request, --staged --queue-check writes only counts,
flags and fixed metadata. A failed task may have usage but no committed
trace. Missing evidence is unknown, including the provider stop on a normal
completion. Use --interrupt 0 for a crash on a compatible test host.
Both paired clients, the SQLite journal,
the sandboxed check, the exclusive create, crash, restart and reconciliation
use the running app. Each approval is a synthetic user's explicit decision.
An independent sequence of checks keeps working while the first Run awaits
review. Distinguish its waiting time from CPU time and from chain throughput.
"""
import argparse
from contextlib import closing, contextmanager
from datetime import datetime
import fcntl
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import re
import runpy
import sqlite3
import subprocess
import tempfile
import time

suite = runpy.run_path(str(Path(__file__).with_name("test-follow-ups.py")))
Server, Client, uid, require, find, wait, receipt, fixtures = (
    suite[k] for k in ("Server", "Client", "uid", "require", "find", "terminal", "receipt", "fixtures"))
mlx = runpy.run_path(str(Path(__file__).with_name("test-mlx.py")))
model_name = "context-fixture"
actions = ["inspect", "validate", "createReport", "verifyReport"]
script = 'test 4 -eq $((2 + 2))\nprintf "PROJECT-SENTINEL\\n"\n'


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def binary_sha(file):
    value = hashlib.sha256()
    with file.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def identity(file):
    st = file.stat()
    return dict(inode=st.st_ino, bytes=st.st_size, modified=st.st_mtime_ns, digest=sha(file.read_bytes()))


class TestHost(Server):
    """Never wait for another GPU client while an approval clock is ticking."""

    def __init__(self, binary, root, slot, log):
        super().__init__(binary, root)
        self.slot, self.log = slot, log
        self.lock = None
        self.lock_wait = 0

    def start(self):
        if self.slot and self.lock is None:
            self.lock = open(self.slot, "ab", opener=lambda path, flags: os.open(path, flags | os.O_NOFOLLOW, 0o600))
            self.log("waitingForLock")
            start = time.monotonic()
            fcntl.flock(self.lock, fcntl.LOCK_EX)
            self.lock_wait += time.monotonic() - start
            self.pass_fds = (self.lock.fileno(),)
            self.log("locked")
        client = super().start()
        if self.lock:
            # Keep the parent lock even if sandbox-exec closes the inherited
            # descriptor. Report only the matching inode check for our child.
            fd = self.lock.fileno()
            probe = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(self.process.pid), "-d",
                                    str(fd), "-Fi"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            inherited = "i" + str(os.fstat(fd).st_ino) in probe.stdout.splitlines()
            self.log("lockedHost", pid=self.process.pid, inherited=inherited)
        return client

    def release(self):
        self.stop()
        if self.lock:
            self.lock.close()
            self.lock = None
            self.pass_fds = ()
            self.log("released")


def call_metrics(c):
    return {k: c.get(k) for k in ("purpose", "attemptID", "reservedAt", "dispatchedAt", "receivedAt",
                                  "inputTokens", "outputTokens", "networkBytes")}


def queue_signals(text):
    # This fixed request supplies no summary. A request for the missing
    # source is useful, but is not verification. Do not grade a free-form
    # reply from its length, from a keyword, or from task completion.
    def mentions(pattern):
        return re.search(pattern, text, re.I) is not None

    return dict(visible=bool(text.strip()), characters=len(text), lines=len(text.strip().splitlines()),
                controlMarker=mentions(r"</?think>|<\|(?:im_start|im_end)\|>"),
                mentionsSummary=mentions(r"摘要|总结|summary"),
                missingEvidence=mentions(r"无法|缺少|缺失|看不到|未提供|没有(?:收到|看到|提供)|"
                                         r"\b(?:missing|unavailable|cannot|can't|not provided)\b"),
                requestsSource=mentions(r"(?:请|需要|麻烦).{0,15}(?:发|提供|贴|附|选)|"
                                        r"\b(?:provide|paste|attach|resend|share)\b"),
                verificationLanguage=mentions(r"已(?:经)?(?:完成|核对|确认|检查|验证)|核对无误|检查通过|"
                                              r"\b(?:verified|confirmed|passed|checked)\b"),
                parentMarker=mentions(r"PK27|BD42|LM86|primary\.md|check\.sh|PROJECT-SENTINEL"))


def delivery_reason(run):
    known = {
        "projectReplyOutputLimit": "outputLimit",
        "The model output exceeds the response size limit.": "outputLimit",
        "The model input exceeds the request size limit.": "inputLimit",
        "The model provider returned an unexpected response.": "unexpectedResponse",
        "The model provider rejected the request.": "rejected",
        "The model configuration is invalid.": "invalidConfiguration",
        "Saved progress is invalid. Review and resend.": "invalidCheckpoint",
    }
    return known.get(run.get("error"), "other" if run.get("error") else None)


def number(value):
    return value if type(value) is int and value >= 0 else "unknown"


def receipt_counts(call):
    # The local journal uses ISO8601 with second precision. This includes
    # host overhead; it is not an estimate of active GPU time.
    def stamp(key):
        return datetime.fromisoformat(call[key].replace("Z", "+00:00"))

    seconds = "unknown"
    if call.get("receivedAt") and call.get("dispatchedAt"):
        try:
            seconds = number(int((stamp("receivedAt") - stamp("dispatchedAt")).total_seconds()))
        except ValueError:
            pass
    return dict(dispatched=bool(call.get("dispatchedAt")), received=bool(call.get("receivedAt")),
                dispatchReceiptSeconds=seconds, **{k: number(call.get(k)) for k in
                ("inputTokens", "outputTokens", "networkBytes")})


def committed_trace(row, previous):
    # A pre-dispatch fence or an empty public default proves nothing about
    # the fitted request. Recent role messages need not have citations.
    if not row.get("completedAtRevision"):
        return "unknown"
    sources = row.get("sources")
    history = [s for s in sources if s.get("kind") == "history"] if isinstance(sources, list) else None
    linked = (sum((s.get("location") or {}).get("id") in previous for s in history)
              if history is not None and previous else "unknown")
    # Local replay dependencies are not an inventory of recent messages.
    # Count matches only, never save IDs or fingerprints. Swift may encode
    # a UUID-keyed dictionary as alternating key/value elements.
    links = row.get("localHistory")
    if isinstance(links, list) and len(links) % 2 == 0:
        links = links[::2]
    elif isinstance(links, dict):
        links = list(links)
    else:
        links = None
    match = (sum(link in previous for link in links) if links is not None and previous
             and all(isinstance(link, str) for link in links) else "unknown")
    omissions = row.get("omissions")
    return dict(parentReplayDependencies=match,
                candidateCount=number(row.get("candidateCount")),
                estimatedBytes=number(row.get("estimatedBytes")),
                sources=len(sources) if isinstance(sources, list) else "unknown",
                historySources=len(history) if history is not None else "unknown", parentHistorySources=linked,
                attachments=len(row.get("attachmentLabels") or []),
                gap=any("previous exchange was withheld" in s for s in omissions) if omissions is not None else "unknown",
                firstTextMS=number(row.get("firstTextMilliseconds")), calls=number(row.get("calls")),
                restricted=row["restricted"] if type(row.get("restricted")) is bool else "unknown")


def count_snapshot(server, parent, counts):
    """Read only our stopped disposable host. Do not reconstruct prompts or gate recovery on telemetry."""
    if parent is None:
        return
    with closing(sqlite3.connect((server.data / "aides.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
        def row(key):
            hit = db.execute("SELECT payload FROM context_v1 WHERE key=?", (key,)).fetchone()
            return json.loads(hit[0]) if hit else {}

        state = json.loads(db.execute("SELECT payload FROM state WHERE id=1").fetchone()[0])
        calls = [(key, json.loads(value)) for key, value in db.execute(
            "SELECT key,payload FROM context_v1 WHERE key LIKE 'call:%' ORDER BY key")]
        additions = row("request:" + parent).get("followUps") or []
        queued = [a["display"] for a in additions if a["display"]["mode"] == "queue"]
        child = queued[0].get("queuedTaskID") if len(queued) == 1 else None
        if child and queued[0].get("status") in ("queued", "started", "withdrawn"):
            counts["queueReceiptStatus"] = queued[0]["status"]
        predecessor = find(state["runs"], id=parent) or {}
        previous = {parent, predecessor.get("inputMessageID")} - {None}
        sides = [a for a in additions if a.get("independentQuestion")]
        side = sides[0] if len(sides) == 1 else {}
        display = side.get("display", {})
        answer = display.get("answer")
        counts["side"] = dict(status=display.get("status") if display.get("status") in
                              ("received", "applied", "unapplied", "withdrawn") else "unknown",
                              continued=display["continued"] if type(display.get("continued")) is bool else "unknown",
                              observed=bool(answer), reason="unknown")
        if answer:
            counts["sideExact"] = answer.strip() == "7"
        for role, task in (("parent", parent), ("queueTask", child)):
            run = find(state["runs"], id=task) if task else None
            if not run:
                continue
            pin = row("request:" + task)
            basis = pin.get("basis") or {}
            target = basis.get("target") or {}
            trace = committed_trace(row("trace:" + task), previous if task == child else None)
            status = run.get("status")
            reason = delivery_reason(run)
            records = sorted(((k, c) for k, c in calls if c["taskID"] == task),
                             key=lambda pair: pair[1].get("reservedAt", ""))
            metrics = []
            for key, call in records:
                counted = receipt_counts(call)
                if role == "parent" and key == "call:" + (side.get("sideDispatchID") or ""):
                    counts["side"].update(counted)
                    kind = "side"
                elif call.get("purpose") == "reply":
                    if task == child:
                        kind = "queue"
                    else:
                        main = key == "call:" + (pin.get("steeredReplyID") or "")
                        kind = "main" if side.get("sideDispatchID") or main else "unknown"
                else:
                    kind = "other"
                metrics.append(dict(kind=kind, **counted))
            counts.setdefault(role, [{k: c[k] for k in ("inputTokens", "outputTokens", "networkBytes")
                                      if type(c.get(k)) is int} for _, c in records])
            counts[role + "OutputLimit"] = reason == "outputLimit"
            statuses = ("queued", "scheduled", "running", "waitingApproval", "waiting", "completed", "failed", "cancelled")
            matches = "unknown"
            if records and target.get("identifier") and run.get("modelID"):
                matches = (target["identifier"] == counts.get("model")
                           and all(c.get("modelID") == run["modelID"] for _, c in records))
            recall = basis.get("recall")
            counts["runs"][role] = dict(
                status=status if status in statuses else "unknown",
                reason=reason if reason and reason != "other" else "unknown", calls=metrics, trace=trace,
                window=number(pin.get("contextLength") or target.get("window")), modelMatches=matches,
                attachmentSubmitted=bool(basis.get("attachmentDigest")) if basis else "unknown",
                queueHistoryFrozen=type(pin.get("queueHistoryRevision")) is int
                    if role == "queueTask" and pin.get("queuedAfter") == parent else "unknown",
                recall=recall if recall in ("standard", "compare", "selectedOnly", "excluded") else "unknown")
            if status != "completed":
                continue
            chat = find(state["app"]["threads"], id=run["chatID"]) or {}
            message = find(chat.get("messages", []), id=task, role="assistant")
            if not message or not message.get("text"):
                continue
            text = message["text"]
            if role == "parent":
                counts.update(mainLatest="LM86" in text, mainStale="BD42" in text or "PK27" in text,
                              mainOriginal="PK27" in text, mainSuperseded="BD42" in text,
                              mainLines=len(text.strip().splitlines()))
            elif not counts["queueObserved"]:
                counts.update(queueObserved=True, queue=queue_signals(text))
        hit = db.execute("SELECT payload FROM operation_v1 WHERE task=?", (parent,)).fetchone()
        if hit:
            book = json.loads(hit[0])
            counts["verifiedSteps"] = sum(r["status"] == "verified" for r in book["entries"])
            counts["reservedSeconds"] = number(book.get("reservedSeconds"))


@contextmanager
def counter_log(directory, native, interrupted):
    # Records are allow-listed. In particular, no provider output,
    # user-authored text, row identifiers, paths or digests leave the host.
    counts = dict(native=native, interruptRequested=interrupted, finished=False,
                  runs={"parent": "unknown", "queueTask": "unknown"}, queueReceiptStatus="unknown",
                  approvals=0, checks=0, resumed=False, queueObserved=False, deliveryMS=0,
                  mainLatest="unknown", mainStale="unknown", mainOriginal="unknown", mainSuperseded="unknown",
                  mainLines="unknown", sideExact="unknown")
    started = time.monotonic()
    parent = None

    def record(event, **fields):
        nonlocal parent
        if event in ("waitingForLock", "locked", "submit", "review", "approve", "deliveryStart", "resume",
                     "complete", "deliveryFailure", "queueWait", "queue", "deliveryEnd", "pass", "failure"):
            counts.setdefault("timelineMS", {}).setdefault(event, []).append(round((time.monotonic() - started) * 1000))
        if event == "start":
            counts.update(model=fields.get("fixture", "unknown") if native else model_name,
                          requestedWindow=number(fields.get("window")))
        elif event == "snapshot":
            try:
                count_snapshot(fields["server"], parent, counts)
            except (sqlite3.Error, OSError, KeyError, IndexError, ValueError, TypeError, AttributeError):
                counts["incompleteSnapshot"] = True
        elif event == "deliveryEnd":
            counts["deliveryMS"] += round(fields["seconds"] * 1000)
            counts["lockWaitMS"] = round(fields["waitingForLock"] * 1000)
        elif event == "queueWaitEnd":
            counts["queueWaitMS"] = round(fields["seconds"] * 1000)
        elif event == "submit":
            parent = fields["task"]
        elif event == "approve":
            counts["approvals"] += 1
        elif event == "evidenceCheck":
            counts["checks"] += 1
        elif event == "resume":
            counts["resumed"] = True
        elif event == "complete":
            counts["verifiedSteps"] = len(fields["ids"])
            counts["reservedSeconds"] = fields["booked"]
        elif event == "queue":
            counts.update(queueObserved=True, queue={k: v for k, v in fields.items() if type(v) in (bool, int)})
        elif event == "delivered":
            counts.update(mainLatest=fields["newest"], mainStale=fields["stale"],
                          mainLines=fields["lines"], sideExact=fields["sideExact"])
            for label, key in (("parent", "task"), ("queueTask", "queuedTask")):
                calls = fields["calls"][fields[key]]
                counts[label] = [{k: v for k, v in c.items() if k in ("inputTokens", "outputTokens", "networkBytes")
                                  and type(v) is int} for c in calls]
        elif event == "pass":
            counts["finished"] = True  # protocol and actual effects, never model correctness
        elif event == "diagnosis":
            role = "parent" if fields["task"] == parent else "queueTask"
            counts[role + "OutputLimit"] = fields["reason"] == "outputLimit"

    try:
        yield record
    finally:
        counts["elapsedMS"] = round((time.monotonic() - started) * 1000)
        with (directory / "queue-counts.json").open("x") as stream:
            json.dump(counts, stream, indent=2)


def failed_delivery(server, log):
    # RunSummary.error deliberately masks the private failure. Inspect only
    # this stopped, synthetic host. Never print arbitrary provider text.
    with closing(sqlite3.connect((server.data / "aides.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
        runs = json.loads(db.execute("SELECT payload FROM state WHERE id=1").fetchone()[0])["runs"]
        for run in runs:
            task = run["id"]
            calls, checkpoint = suite["base"]["task_records"](server, task)
            raw = db.execute("SELECT payload FROM operation_v1 WHERE task=?", (task,)).fetchone()
            book = json.loads(raw[0]) if raw else {}
            log("diagnosis", task=task, status=run["status"], checkpoint=bool(checkpoint),
                reason=delivery_reason(run),
                booked=book.get("reservedSeconds"),
                steps=[(r["operation"]["action"], r["status"], r.get("goalSequence")) for r in book.get("entries", [])],
                calls=[call_metrics(c) for c in calls.values()],
                sameModel=all(c["modelID"] == run["modelID"] for c in calls.values()))


def setup(server, root, staged, expire):
    if staged:
        server.command_prefix = mlx["OFFLINE"]
        if staged.variant:
            mlx["clone_verified_model"](staged.model_cache.resolve(), root / "weights", staged.variant)
    elif not expire:
        server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
    public = server.start()
    local, remote = [public.post("/pair", dict(name=n, code=server.invite()))
                     for n in ("Fixture host", "Fixture peer")]
    a, b = (Client(server.port, device["token"]) for device in (local, remote))
    if staged and staged.variant:
        profile = find(a.state()["models"], kind="mlx", model=staged.variant, downloadAvailable=True)
        require(profile, "The isolated host did not find a verified profile")
        model = profile["id"]
        a.post("/local-models/profile", dict(id=model, contextLength=staged.window))
    else:
        model = fixtures["add_model"](a, "Controlled reply", "mock", model_name)
    workspace = fixtures["register_local_desktop"](server, a, local["deviceID"])
    area, project, ticket = uid(), uid(), uid()
    a.post("/areas", dict(id=area, name="Checks", icon="hammer"))
    a.post("/projects", dict(id=project, areaID=area, name="Synthetic"))
    folder = root / "Project"
    folder.mkdir()
    (folder / "check.sh").write_text(script)
    choices = server.data / "ProjectChoices"
    choices.mkdir(exist_ok=True)
    (choices / ticket).write_text(json.dumps(dict(
        project=project, area=area, path=str(folder.resolve()), device=local["deviceID"],
        platform="trustedMac", canReport=True, createdAt=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))))
    result = a.post(f"/projects/{project}/check-folder", dict(ticket=ticket))
    binding = find(result["projects"], id=project)["checkBinding"]["id"]
    return a, b, workspace, project, binding, model, folder


def dropped_request(client, path, body):
    # Close without reading the response. The other peer checks for the commit.
    conn = http.client.HTTPConnection("127.0.0.1", client.port, timeout=5)
    try:
        conn.request("POST", "/api/v1" + path, json.dumps(body),
                     {"Authorization": "Bearer " + client.token, "Content-Type": "application/json"})
    finally:
        conn.close()


def read_restart(server, root, log):
    server.command_prefix = mlx["OFFLINE"]
    a, b, _, project, *_ = suite["setup"](server, root)
    prompts = "对照规范和验收记录，检查断网恢复是否达标，列出还缺的证据"
    task, chat, summary, records = suite["base"]["interrupt_lookup"](server, a, b, project, prompts)
    log("interrupted", task=task, verified=summary["verified"], missing=summary["missing"],
        reason=summary["reason"], checkpointDigest=sha(records[1]))
    server.stop()
    server.start()
    suite["base"]["race_resume"](server, a, b, task, chat, summary, records)
    calls = suite["base"]["task_records"](server, task)[0]
    require(all(c.get("networkBytes") == 0 for c in calls.values() if c.get("receivedAt")),
            "Expected only local calls")
    log("pass", task=task, before=len(records[0]), after=len(calls), resumeStatuses=[200, 409],
        remainingCalls=sorted(c["purpose"] for k, c in calls.items() if k not in records[0]))


def exercise(server, root, seconds, log, staged=None, expire=False):
    begun = time.monotonic()
    a, b, workspace, project, binding, model, folder = setup(server, root, staged, expire)
    native = staged and staged.variant

    def new_chat(title):
        chat = uid()
        a.post("/chats", dict(id=chat, projectID=project, title=title, role="task"))
        return chat

    def begin(chat, name):
        request = dict(modelID=model, text="Run check.sh and create " + name,
                       operation=dict(binding=binding, runCheck=True, report=name))
        if staged:
            request["text"] += (". Reply in two lines. First give the release label PK27, then state "
                                "whether the check passed and the report was created and verified.")
        run = a.post(f"/chats/{chat}/messages", request)["tasks"][-1]["id"]
        log("submit", task=run, report=name)
        return run

    def details(task, actor):
        info = actor.request("GET", f"/tasks/{task}/operations?review=1")
        # The host display name can change casing under Seatbelt. Compare
        # the actual execution UUID, approvals and receipts, not that label.
        for row in info["entries"]:
            row.pop("deviceName", None)
        return info

    def cursor(checkpoint, info):
        saved = json.loads(checkpoint)
        point = saved.get("continuation")
        if point is None:
            return None  # A pre-change binary.
        steps = info["plan"]["steps"]
        verified = [s["id"] for s in steps if s.get("status") == "verified"]
        remaining = [s["id"] for s in steps if s.get("status") != "verified"]
        require(point["executionDevice"] == info["executionDevice"] and point["verified"] == verified
                and point["remaining"] == remaining, "Saved cursor disagrees with the live operation plan")
        return dict(goal=point["goalSequence"], verified=verified, remaining=remaining,
                    reconcile=bool(point.get("reconcile")))

    def review(task, action):
        wait(b, task, "waiting")
        info = details(task, b)
        step = info["entries"][-1]
        require(step["action"] == action and step["status"] == "pending", "Incorrect pending operation")
        require(info["executionDevice"] and info["plan"]["taskID"] == task, "Missing execution owner")
        log("review", task=task, action=action, id=step["id"], sequence=info["sequence"],
            verified=sum(s["status"] == "verified" for s in info["entries"]), expires=step["expires"])
        return dict(id=step["id"], fingerprint=step["fingerprint"], sequence=info["sequence"], approve=True)

    def decide(task, actor, change):
        actor.post(f"/tasks/{task}/operations/decision", change)
        log("approve", task=task, id=change["id"], peer=actor is b)

    def post_write(task, target):
        require(server.process.wait(timeout=360 if native else 20) == 86, "Missing post-write crash")
        saved = identity(target)
        log("crash", task=task, file=saved)
        server.stop()
        del server.environment["AIDES_TEST_CRASH_AFTER_REPORT"]
        return saved

    def recover(task):
        server.start()
        wait(a, task, "waiting")
        current = details(task, b)
        require(current["entries"][-1]["status"] in ("dispatched", "unknown"),
                "Unconfirmed operation shown as verified")
        log("recover", task=task, status=current["entries"][-1]["status"], sequence=current["sequence"])
        return current

    def crash(task, target):
        return post_write(task, target), recover(task)

    def book_for(task):
        with closing(sqlite3.connect((server.data / "aides.sqlite3").as_uri() + "?mode=ro", uri=True)) as db:
            return json.loads(db.execute("SELECT payload FROM operation_v1 WHERE task=?", (task,)).fetchone()[0])

    def completed(task, name, expected):
        reply = mlx["task_with_status"](a, task, "completed", timeout=360) if native else wait(a, task, "completed")
        info = details(task, b)
        rows = info["entries"]
        require([s["action"] for s in rows] == actions and all(s["status"] == "verified" for s in rows)
                and rows[1]["exitCode"] == 0 and rows[2]["id"] == expected, "Lost or duplicated operation")
        report = folder / name
        output = b"PROJECT-SENTINEL\n"
        digest = sha(f"Aides-stdio-v1:{len(output)}:".encode() + output)
        require(expected in report.read_text() and digest in report.read_text(),
                "Written report does not match approved operation or script output")
        require((native or "verified its identity" in reply["result"]) and "PROJECT-SENTINEL" not in reply["result"],
                "Model missed verified facts or saw raw output")
        calls, checkpoint = suite["base"]["task_records"](server, task)
        require(not checkpoint and all(c.get("receivedAt") and c.get("networkBytes") == 0
                for c in calls.values()), "Active checkpoint, missing reply or nonlocal delivery")
        book = book_for(task)
        # One inspect, one script, one create, one reopen. A second dispatch
        # reserves more even if the OS prevents a second exclusive create.
        require(book["reservedSeconds"] == 15, "Operation was dispatched more than once")
        result = identity(report)
        log("complete", task=task, calls=len(calls), booked=book["reservedSeconds"],
            attemptCount=book["attempts"], goals=[r.get("goalSequence") for r in book["entries"]],
            ids=[s["id"] for s in rows], file=result)
        return result

    if expire:
        # Exercise real expiry while the host is down. Never edit its clock,
        # ledger or limits. The two tasks use independent chats and files.
        reviews = []
        for action, reserved in (("validate", 1), ("createReport", 13)):
            name = "expire-" + action + ".md"
            run = begin(new_chat(action), name)
            pending = review(run, "validate")
            if action == "createReport":
                decide(run, a, pending)
                pending = review(run, action)
            expires = details(run, a)["entries"][-1]["expires"]
            end = datetime.fromisoformat(expires.replace("Z", "+00:00")).timestamp()
            prior = suite["base"]["task_records"](server, run)
            require(not prior[0] and prior[1] and book_for(run)["reservedSeconds"] == reserved,
                    "Unexpected call or reservation before expiry")
            reviews.append((run, name, pending, end, prior, reserved))

        # Reject a saved proposal after a policy change even if the original
        # setting is restored and the approval has not yet timed out.
        other = new_chat("Revoke")
        denied = begin(other, "revoked.md")
        saved = review(denied, "validate")
        route = f"/chats/{other}/approval"
        raised = a.post(route, dict(mode="full", confirmed=True))
        version = find(raised["threads"], id=other)["approval"]["version"]
        a.post(route, dict(mode="ask", previous=version, confirmed=False))
        server.stop()
        server.start()
        b.post(f"/tasks/{denied}/operations/decision", saved, 409)
        b.post(f"/tasks/{denied}/cancel", {})
        wait(a, denied, "cancelled")
        require(not (folder / "revoked.md").exists() and book_for(denied)["reservedSeconds"] == 1,
                "Restoring policy revived stale consent")
        log("revoked", task=denied, rejected=409)
        server.stop()
        delay = max(r[3] for r in reviews) + 2 - time.time()
        require(delay > 0, "Approval already expired before shutdown")
        log("offline", seconds=round(delay, 3))
        time.sleep(delay)
        server.start()
        for run, name, pending, end, prior, reserved in reviews:
            require(time.time() > end and suite["base"]["task_records"](server, run) == prior,
                    "Unexpected restart, delivery or recovery before manual decision")
            route = f"/tasks/{run}/operations/decision"
            b.post(route, pending, 409)
            a.post(f'/tasks/{run}/resume?after={pending["sequence"]}', {}, 409)
            b.post(route, dict(pending, approve=False))
            wait(a, run, "cancelled")
            a.post(route, pending, 409)
            require(not (folder / name).exists() and book_for(run)["reservedSeconds"] == reserved
                    and details(run, a)["entries"][-1]["status"] == "denied"
                    and not suite["base"]["task_records"](server, run)[0],
                    "Expired or denied approval caused execution")
            log("expired", task=run, reserved=reserved, approve=409, resume=409, replay=409)
        log("pass", expired=len(reviews), revoked=1, newFiles=0)
        return

    chat = new_chat("Recover")
    path = f"/chats/{chat}/follow-ups"
    target = folder / "primary.md"
    task = begin(chat, target.name)
    first = review(task, "validate")

    def follow(actor, mode, text, drop=False):
        progress = actor.request("GET", f"/tasks/{task}/progress?after=0")["summary"]
        message = suite["request"](workspace, chat, model, dict(progress, id=task), mode, text)
        message["expectedRoute"].update(kind="mlx" if native else "mock", model=native or model_name)
        if drop:
            dropped_request(actor, path, message)
            other = a if actor is b else b
            fixtures["wait_for"](lambda: find(other.state().get("chatFollowUps", []), taskID=task, text=text),
                                 "Follow-up not committed before disconnect")
        row = receipt(actor.post(path, message), task, text)
        require(receipt(actor.post(path, message), task, text)["id"] == row["id"], "Duplicate input")
        log("receipt", task=task, id=row["id"], mode=mode, status=row["status"],
            order=row["sequence"], peer=actor is b, lostAck=drop)
        return row, message

    child_row, queued = follow(b, "queue", "请在原任务交付后再核对摘要。", drop=True)
    child = child_row["queuedTaskID"]
    status, _ = follow(a, "steer", "目前到哪一步了？")
    require("批准" in status["answer"], "Missing host progress")
    if staged:
        times = dict(paused=0, interrupted=0, deliveryWall=0)

        @contextmanager
        def delivery():
            if native:
                require(server.lock and not mlx["installation"](a, native)["loaded"], "Unexpected early model load")
            start = time.monotonic()
            log("deliveryStart", task=task, exclusive=bool(server.lock))
            try:
                yield
            finally:
                server.stop()
                times["deliveryWall"] += time.monotonic() - start
                log("deliveryEnd", task=task, exclusive=bool(server.lock),
                    seconds=round(time.monotonic() - start, 3), waitingForLock=round(server.lock_wait, 3))

        def sleep_offline(seconds, check=None):
            if check:
                server.release()
            else:
                server.stop()
            start = time.monotonic()
            while time.monotonic() - start < seconds:
                time.sleep(max(0, min(45, seconds - (time.monotonic() - start))))
                if check:
                    check()
            times["interrupted" if check else "paused"] += time.monotonic() - start

        def reopen(delay, offline):
            expected = details(task, b)
            before = suite["base"]["task_records"](server, task)
            require(not before[0] and before[1], "Expected a checkpoint before the first inference")
            log("offline", task=task, sequence=expected["sequence"], seconds=delay)
            sleep_offline(delay)
            # Seatbelt cannot be nested inside the network profile. The
            # middle process does only the explicitly approved, sandboxed
            # script. Every actual inference uses the offline profile.
            server.command_prefix = mlx["OFFLINE"] if offline else []
            server.start()
            observed = details(task, a)
            require(observed == expected and suite["base"]["task_records"](server, task) == before,
                    "Restart changed an unapproved action or started inference")
            require(receipt(b.post(path, queued), task, queued["text"])["id"] == child_row["id"],
                    "Disconnected peer could not recover its queue")
            require(find(a.state()["tasks"], id=child)["status"] == "queued", "Queue overtook the original")
            log("reopened", task=task, steps=[s["id"] for s in expected["plan"]["steps"]],
                executionDevice=expected["executionDevice"], sequence=expected["sequence"],
                cursor=cursor(before[1], expected))

        amendment = follow(b, "steer", "把发布标签改成 BD42，其他要求不变。")[0]
        reopen(staged.pause, False)
        decide(task, b, first)
        create = review(task, "createReport")
        proposal = details(task, b)["entries"][-1]["changes"]
        require("Exit status 0" in proposal and not target.exists(), "Wrong handoff to the report review")
        interrupted = staged.interrupt is not None
        if interrupted:
            server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
        reopen(staged.pause, True)
        b.post(f"/tasks/{task}/operations/decision", first, 409)
        correction = "Correction: use the release label LM86. Keep the two-line format."
        question = "插问：请只回答数字，一周有多少天？"

        def queue_result():
            if staged.queue_check:
                started = time.monotonic()
                log("queueWait")
            try:
                item = mlx["task_with_status"](b, child, "completed", timeout=240)
            finally:
                if staged.queue_check:
                    log("queueWaitEnd", seconds=time.monotonic() - started)
            if staged.queue_check:
                trace = b.request("GET", "/context/trace/" + child)
                log("queue", calls=trace["calls"], sources=len(trace["sources"]),
                    attachments=len(trace.get("attachmentLabels") or []),
                    gap=any("previous exchange was withheld" in s for s in trace["omissions"]),
                    **queue_signals(item.get("result") or ""))

        if interrupted:
            with delivery():
                side = follow(b, "steer", question)[0]
                decide(task, a, create)
                original = post_write(task, target)
            uncertain = recover(task)
            before = suite["base"]["task_records"](server, task)
            records, checkpoint = before
            require(target.read_text() == proposal and len(records) == 1 and checkpoint
                    and all(c.get("receivedAt") and c.get("networkBytes") == 0 and c["modelID"] == model
                            for c in records.values()), "Missing side delivery or unexpected calls")
            approved = book_for(task)
            require(approved["reservedSeconds"] == 14 and uncertain["entries"][-1]["id"] == create["id"],
                    "Operation mismatch at interruption")
            point = cursor(checkpoint, uncertain)
            require(not point or point["reconcile"], "Unknown effect lacks a reconciliation marker")
            log("suspended", task=task, seconds=staged.interrupt, cursor=point, checkpointDigest=sha(checkpoint))

            def unchanged():
                require(identity(target) == original and book_for(task) == approved
                        and suite["base"]["task_records"](server, task) == before,
                        "Changed file, dispatch or checkpoint during interruption")
                log("evidenceCheck", task=task, digest=original["digest"])

            for index in range(2):
                sleep_offline(staged.interrupt / 2, unchanged)
                server.start()
                unchanged()
                require(details(task, b) == uncertain and find(a.state()["tasks"], id=child)["status"] == "queued",
                        "An unconfirmed operation or dependent queue moved on restart")
                if not index:
                    progress = follow(b, "steer", "What is the status?")[0]
                    require("waiting" in progress["answer"], "Wrong recovery status")
                    revised = follow(a, "steer", correction, drop=True)[0]
            b.post(f"/tasks/{task}/operations/decision", create, 409)
            b.post(f'/tasks/{task}/resume?after={create["sequence"]}', {}, 409)

        with delivery():
            if interrupted:
                b.post(f'/tasks/{task}/resume?after={uncertain["sequence"]}', {})
                log("resume", task=task, interruptedSeconds=round(times["interrupted"], 3))
            else:
                revised = follow(a, "steer", correction)[0]
                side = follow(b, "steer", question)[0]
                decide(task, a, create)
            try:
                actual = completed(task, target.name, create["id"])
            except Exception:
                # A terminal generation failure can happen after every
                # operation is verified. Preserve the actual effect and
                # let an already accepted queue item finish independently.
                snapshot = b.state()
                written = identity(target) if target.exists() else None
                log("deliveryFailure", task=task, file=written,
                    matchesReview=written is not None and target.read_text() == proposal,
                    unchanged=written == original if interrupted else None,
                    sideStatus=receipt(snapshot, task, question)["status"])
                if find(snapshot["tasks"], id=task)["status"] == "failed":
                    try:
                        queue_result()
                    except Exception as error:
                        log("queueFailure", task=child, kind=type(error).__name__)
                raise
            require(target.read_text() == proposal and (not interrupted or actual == original),
                    "Report changed after approval or creation")
            queue_result()
            state = b.state()
        server.release()
        times["waitingForLock"] = server.lock_wait
        require(receipt(state, task, queued["text"])["status"] == "started", "Queue did not start")
        for item in (amendment, revised, side):
            require(receipt(state, task, item["text"])["status"] == "applied", "Supplement not applied")
        answer = receipt(state, task, side["text"])
        require(answer.get("continued") and answer.get("answer"), "Missing side answer or continuation")
        main = find(state["tasks"], id=task)["result"]
        if interrupted:
            # The late write receipt still belongs to the first amendment.
            # Only reopening the report occurs after the second amendment.
            goals = [row.get("goalSequence") for row in book_for(task)["entries"]]
            require(not point or goals == [0, amendment["sequence"], amendment["sequence"], revised["sequence"]],
                    "Later amendment changed the version of an earlier operation")
        observations = {}
        for ident in (task, child):
            calls = list(suite["base"]["task_records"](server, ident)[0].values())
            require(all(c["modelID"] == model and c.get("networkBytes") == 0 and c.get("receivedAt")
                        for c in calls), "Nonlocal, stale model or unreceived call")
            require(sum(c["purpose"] == "reply" for c in calls) == (2 if ident == task else 1),
                    "Wrong number of reply deliveries")
            observations[ident] = [call_metrics(c) for c in calls]
        log("delivered", task=task, queuedTask=child, lines=len(main.strip().splitlines()),
            newest="LM86" in main, stale=any(code in main for code in ("PK27", "BD42")),
            sideExact=answer["answer"].strip() == "7", calls=observations)
        wall = time.monotonic() - begun
        # Delivery wall includes host overhead. Provider dispatch/receipt
        # timestamps are recorded above separately for each actual call.
        log("pass", task=task, verifiedOperations=4, releaseLabelScored=bool(native),
            wallSeconds=round(wall, 3), otherWallSeconds=round(wall - sum(times.values()), 3),
            seconds={key: round(value, 3) for key, value in times.items()})
        return
    batches = max(2, math.ceil(seconds / 360))
    interval = seconds / (2 * batches)

    def delay(check):
        until = time.monotonic() + interval
        while True:
            time.sleep(max(0, min(45, until - time.monotonic())))
            check()
            if time.monotonic() >= until:
                return

    def blocked():
        state = a.state()
        require(find(state["tasks"], id=child)["status"] == "queued", "Queue passed its predecessor")
        require(find(state["tasks"], id=task)["status"] == "waiting", "Recovery ran without consent")
        info = details(task, a)
        private = suite["base"]["task_records"](server, task)[1]
        require(private, "Missing durable checkpoint")
        steps = info["plan"]["steps"]
        snapshot = json.loads(private)
        log("heartbeat", task=task, sequence=info["sequence"], checkpointDigest=sha(private),
            checkpointStep=snapshot["step"], executionDevice=info["executionDevice"], cursor=cursor(private, info),
            verified=sum(s.get("status") == "verified" for s in steps),
            remaining=[s["action"] for s in steps if s.get("status") != "verified"])

    delay(blocked)
    decide(task, b, first)
    create = review(task, "createReport")
    b.post(f"/tasks/{task}/operations/decision", first, 409)
    proposal = details(task, a)["entries"][-1]["changes"]
    require(not target.exists(), "Created before approval")
    delay(blocked)
    decide(task, a, create)
    original, uncertain = crash(task, target)
    require(target.read_text() == proposal, "Created content differs from review")
    require(receipt(b.post(path, queued), task, queued["text"])["id"] == child_row["id"], "Lost queue")
    uncertain_since = time.monotonic()

    def check():
        blocked()
        require(identity(target) == original and details(task, a) == uncertain, "Unreviewed action changed")

    # A second, related thread produces independently approved, real files.
    # The next run is submitted only after the preceding digest is checked.
    chain = new_chat("Audit chain")
    previous = original
    count = batches - 1
    amendments = []
    for index in range(1, count + 1):
        if index == 1:
            amendments.append(follow(b, "steer", "Keep the original checks. In the reply, use heading Delta.")[0])
        if index == 1 + count // 3:
            question, _ = follow(a, "steer", "插问：蓝色英文怎么说？")
        if index == 1 + count * 2 // 3:
            amendments.append(follow(a, "steer", "更正，最终回复的标题改成 Aurora，继续原任务。")[0])
        name = "audit-%03d-%s.md" % (index, previous["digest"][:12])
        run = begin(chain, name)
        check_approval = review(run, "validate")
        delay(check)
        decide(run, b if index % 2 else a, check_approval)
        report_approval = review(run, "createReport")
        delay(check)
        decide(run, a if index % 2 else b, report_approval)
        previous = completed(run, name, report_approval["id"])
        if index == (count + 1) // 2:
            server.stop()
            server.start()
            check()
            require(receipt(b.state(), task, queued["text"])["id"] == child_row["id"], "Lost queue after restart")
            log("restart", task=task, finishedChainSteps=index)
            response, _ = follow(b, "steer", "What is the status?")
            require("waiting" in response["answer"], "Waiting task not reported")

    check()
    b.post(f"/tasks/{task}/operations/decision", create, 409)
    b.post(f'/tasks/{task}/resume?after={create["sequence"]}', {}, 409)
    b.post(f'/tasks/{task}/resume?after={uncertain["sequence"]}', {})
    log("resume", task=task, interruptedSeconds=round(time.monotonic() - uncertain_since, 3))
    require(completed(task, target.name, create["id"]) == original, "Primary report rewritten")
    wait(b, child, "completed")
    for actor in (a, b):
        state = actor.state()
        replay = receipt(state, task, question["text"])
        require(replay["continued"] and replay["answer"] == "模拟回复 · 蓝色英文怎么说？",
                "Side answer or actual continuation missing")
        require(all(receipt(state, task, s["text"])["status"] == "applied" for s in amendments),
                "Pending amendment lost")
        require(receipt(state, task, queued["text"])["status"] == "started", "Queue never started")
    log("continued", task=task, sideAnswer=True, amendments=len(amendments), child=child)

    # If the bytes are gone, an unknown write must stay unknown.
    server.stop()
    server.environment["AIDES_TEST_CRASH_AFTER_REPORT"] = "1"
    server.start()
    lost = folder / "missing.md"
    run = begin(chain, lost.name)
    for action in ("validate", "createReport"):
        decide(run, b, review(run, action))
    saved, info = crash(run, lost)
    moved = lost.with_suffix(".moved")
    lost.rename(moved)
    a.post(f'/tasks/{run}/resume?after={info["sequence"]}', {})
    wait(b, run, "waiting")
    require(not lost.exists() and identity(moved) == saved
            and details(run, b)["entries"][-1]["status"] == "unknown", "Missing write was replayed")
    a.post(f"/tasks/{run}/cancel", {})
    wait(b, run, "cancelled")
    log("pass", task=task, chain=count, missingResult="unknown", noReplay=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--seconds", type=int, default=7200, help="Minimum wall time excluding host work")
    parser.add_argument("--out", type=Path, required=True, help="New output directory for events.jsonl")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--expiry", action="store_true", help="Stop through actual approval expiry, reject stale consent")
    mode.add_argument("--read-restart", action="store_true", help="Interrupt a lookup and race two resume requests")
    mode.add_argument("--staged", action="store_true", help="One approved Run across two cold restarts")
    parser.add_argument("--pause", type=int, default=0, help="Seconds with server stopped before each approval")
    parser.add_argument("--interrupt", type=int, help="In --staged, crash after writing then wait before resuming")
    parser.add_argument("--queue-check", action="store_true", help="In --staged, inspect the summary request and save only flags and counts")
    parser.add_argument("--mlx-lock", type=Path, help="Shared local MLX slot, required with --variant")
    parser.add_argument("--model-cache", type=Path, help="Existing Aides cache, cloned into the disposable host")
    parser.add_argument("--variant", help="Installed MLX catalog ID. Omit for controlled CPU exercise")
    parser.add_argument("--window", type=int, default=8192)
    args = parser.parse_args()
    if not 0 <= args.pause <= 180 or (not args.staged and (args.pause or args.variant or args.model_cache)):
        parser.error("Use --staged with --pause 0..180 and optional MLX settings")
    if args.interrupt is not None and (not args.staged or args.interrupt < 0):
        parser.error("--interrupt requires --staged and a nonnegative wall time")
    if args.queue_check and not args.staged:
        parser.error("--queue-check requires --staged")
    if args.mlx_lock and (not args.staged or args.pause):
        parser.error("--mlx-lock requires --staged with --pause 0. Use --interrupt for real downtime.")
    if args.model_cache or args.variant:
        if not (args.mlx_lock and args.model_cache and args.variant and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]+", args.variant)):
            parser.error("Use --variant ID, --model-cache PATH and --mlx-lock PATH together")
        source = args.model_cache.resolve(strict=True) / args.variant
        if source.is_symlink() or not (source / ".aides-ready").is_file() or any(
                file.is_symlink() for file in source.rglob("*")):
            parser.error("Expected a verified model without links")
    if args.seconds < 1:
        parser.error("Use positive wall time")
    os.umask(0o077)
    args.out.mkdir(parents=True)
    start = time.monotonic()
    sink = (counter_log(args.out, bool(args.variant), args.interrupt is not None) if args.queue_check
            else (args.out / "events.jsonl").open("x", buffering=1))
    with sink as events:
        def log(event, **fields):
            if args.queue_check:
                events(event, **fields)
                return
            events.write(json.dumps(dict(event=event, utc=time.strftime("%FT%TZ", time.gmtime()),
                elapsed=round(time.monotonic() - start, 3), **fields)) + "\n")
            if event != "heartbeat":
                print(event, round(time.monotonic() - start, 2), flush=True)
        binary = args.binary.resolve(strict=True)
        waiting = 2 * args.pause + (args.interrupt or 0) if args.staged else args.seconds
        if args.expiry or args.read_restart:
            waiting = None
        log("start", seconds=waiting, interrupt=args.interrupt, expiry=args.expiry, readRestart=args.read_restart,
            binarySHA256=binary_sha(binary),
            fixture=args.variant or "mock", staged=args.staged, window=args.window if args.variant else None,
            transport="loopback", scriptSHA256=sha(Path(__file__).read_bytes()))
        with tempfile.TemporaryDirectory(prefix="aides-long-", dir="/private/tmp") as temp:
            root = Path(temp)
            server = TestHost(binary, root, args.mlx_lock, log)
            try:
                if args.read_restart:
                    read_restart(server, root, log)
                else:
                    exercise(server, root, args.seconds, log, args if args.staged else None, args.expiry)
            except BaseException as error:
                log("failure", kind=type(error).__name__)
                server.release()
                try:
                    failed_delivery(server, log)
                except Exception as diagnostic:
                    log("diagnosisFailed", kind=type(diagnostic).__name__)
                if args.queue_check and isinstance(error, Exception):
                    raise SystemExit("Queue check did not finish. See queue-counts.json.") from None
                raise
            finally:
                server.release()
                if args.queue_check:
                    log("snapshot", server=server)


if __name__ == "__main__":
    main()
