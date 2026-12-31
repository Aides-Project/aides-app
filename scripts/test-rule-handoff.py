#!/usr/bin/env python3
"""Three desktop transports, real queue scheduling and rule handoff over TLS."""
import base64
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time

fixture = runpy.run_path(str(Path(__file__).with_name("test-workspace-parity.py")))
center, uid, call, edit, api, one, observe = (
    fixture[key] for key in ("center", "uid", "call", "edit", "api", "one", "observe")
)
wait_for = fixture["smoke"]["wait_for"]


def route(peers, owner, source, model, rule_id, allow, inbox):
    sender, reviewer, witness = peers

    def rule(p):
        return one(call(p, "catalog", area=owner)["rules"], rule_id)

    initial = api(witness, "state")
    count = len(initial["tasks"])
    messages = sum(len(t["messages"]) for t in initial["threads"])
    question = dict(text="Pause rule Fixture", modelID=model, approveCloud=False, requestID=uid())
    search = dict(workspace=sender.workspace, draft=dict(id=source), query="Fixture", area=owner, kind="rule")
    before = rule(sender)
    assert before["enabled"] and before["spent"] == 0
    for p in peers:
        hit, = api(p, "context/search", search)["hits"]
        locator = hit["source"]
        assert locator["id"] == rule_id and locator["area"] == owner
        assert locator["version"] == before["version"]
        where = "context/preview/{id}/{version}".format(**locator)
        preview = dict(source=locator, draft=search["draft"])
        assert "Fixture" in api(p, where, preview)["text"]

    path = f"chats/{source}/messages"
    start = time.monotonic()
    api(sender, path, question)
    # Discover the receiver from the sender's visible reply. Do not pass task
    # IDs, the owner conversation or a pending operation from the submitting peer.
    def discover():
        state = api(reviewer, "state")
        chat = one(state["threads"], source)
        last = chat["messages"][-1].get("handoff")
        if not last or last["status"] != "awaitingApproval":
            return None
        assert last["incoming"] is False and not last.get("action")
        destination = last["destination"]
        target = one(state["threads"], destination["chat"])
        request = one(target["messages"], destination["message"])
        assert target["areaID"] == owner and request["handoff"]["action"] == "pauseRule"
        assert request["handoff"]["incoming"] and "Fixture" not in str(request)
        assert request["handoff"]["destination"]["chat"] == source
        waiting, = [t for t in state["tasks"] if t["threadID"] == target["id"] and t["status"] == "waiting"]
        return state, target["id"], waiting["id"]

    pending, target, task = wait_for(discover, "Missing target approval")
    if inbox:
        assert inbox == target
    assert len(pending["tasks"]) == count + 2
    assert len(pending["threads"]) == 2
    assert rule(witness) == before
    observe(peers, start, "EQ10 pending", state=pending["revision"], messages=messages + 3, rules=1)
    operations = f"tasks/{task}/operations"
    for p in peers:
        summary = p.ask("workspace", path=operations, inspection="pending")
        assert summary["originDevice"] == sender.id and "componentReview" not in summary
    review = reviewer.ask("workspace", path=operations, inspection="review")
    item = review["componentReview"]
    assert item["review"]["management"] == "pauseRule" and item["review"]["resources"] == ["Fixture"]
    vote = dict(id=item["operationID"], fingerprint=item["digest"], sequence=review["sequence"], approve=allow)
    decision = operations + "/decision"
    api(witness, decision, dict(vote, sequence=vote["sequence"] - 1), status=409)
    assert rule(witness) == before
    start = time.monotonic()
    api(reviewer, decision, vote)
    api(witness, decision, vote, status=409)
    expected = "completed" if allow else "declined"

    def result():
        state = api(witness, "state")
        notice = one(state["threads"], source)["messages"][-1]["handoff"]
        return state if notice["status"] == expected else None

    finished = wait_for(result, "Missing handoff outcome")
    assert finished["metrics"]["requests"] == initial["metrics"]["requests"]
    assert len(finished["tasks"]) == count + 2
    # Denial updates the existing notice. Only a completed operation also
    # appends a reply from the owner conversation.
    assert sum(len(t["messages"]) for t in finished["threads"]) == messages + 3 + int(allow)
    observe(peers, start, "EQ10 " + expected, state=finished["revision"], **fixture["counts"](finished))
    retried = api(sender, path, question)
    assert retried["threads"] == finished["threads"] and len(retried["tasks"]) == count + 2
    for p in peers:
        state = api(p, "state")
        own = one(state["threads"], target)["messages"]
        receipt = one(state["threads"], source)["messages"][-1]["handoff"]
        incoming = one(own, receipt["destination"]["message"])
        assert incoming["handoff"]["status"] == expected and incoming["handoff"]["incoming"]
        after = rule(p)
        assert after["enabled"] != allow and after["version"] == before["version"] + int(allow)
        assert after["spent"] == 0 and after["modelCalls"] == 0
        if allow:
            assert after["editedBy"] == reviewer.id
            api(p, where, preview, status=409)
        else:
            assert after == before
    print("PASS EQ10", sender.name, "->", reviewer.name, expected, "writes", int(allow),
          "stale and duplicate 409, one owner conversation, two tasks, no model calls", flush=True)
    return target


def exercise(products, root):
    package = Path(os.environ["AIDES_PILOT_PACKS"]) / "comp-calendar/dist/calendar-1.3.0.zip"
    archive = package.read_bytes()
    assert hashlib.sha256(archive).hexdigest() == center["archive_hash"]
    bundle = products / "AidesDesktopTests.xctest"
    if not bundle.exists():
        bundle = products / "AidesPackageTests.xctest"
    assert bundle.is_dir()
    (root / "AidesPackageTests.xctest").symlink_to(bundle)
    server = center["fixture"]["Server"](products / "AidesServer", root)
    server.environment["AIDES_TEST_COMPONENT_ROOT"] = str(server.data)
    with ExitStack() as stack:
        stack.callback(server.stop)
        server.start()
        a, b, c = [stack.enter_context(center["desktop"](root, server, n)) for n in "ABC"]
        assert len({a.id, b.id, c.id}) == len({a.pid, b.pid, c.pid}) == 3
        assert a.workspace == b.workspace == c.workspace
        proof = subprocess.check_output([server.binary, "desktop-proof", a.workspace, a.id],
                                        env=server.environment, text=True, timeout=10, stderr=subprocess.PIPE)
        profile = dict(id=a.id, alias="Same Mac", version=1, lastSeen="2026-01-01T00:00:00Z")
        reply = a.ask("device", body=dict(action="register", workspace=a.workspace, profile=profile,
                                           localProof=proof.strip()))
        assert reply["folderProtocol"] == 1 and reply["board"]["host"] == a.id
        owner, home = uid(), uid()
        model = api(b, "models", dict(name="Mock", kind="mock", model="test", endpoint=""))["models"][-1]["id"]
        api(a, "areas", dict(id=owner, name="Work", icon="book"))
        api(c, "chats", dict(id=home, title="Home", role="task"))
        for p in [a, b, c]:
            api(p, f"chats/{home}/approval", dict(mode="full", confirmed=False), status=403)
        setting = api(b, f"chats/{home}/approval", dict(mode="ask", confirmed=False))
        previous = one(setting["threads"], home)["approval"]["version"]
        api(c, f"chats/{home}/approval", dict(mode="ask", confirmed=False), status=409)
        api(a, f"chats/{home}/approval", dict(mode="ask", previous=previous, confirmed=False))
        print("PASS EQ01 full without explicit confirmation 403, stale revision 409, ask edited by B then A")
        receipt = edit(a, "install", zip=base64.b64encode(archive).decode())
        setup = dict(area=owner, workspaceID=a.workspace, installation=receipt["installation"],
                     generation=receipt["generation"], version="1.3.0", activationVersion=1,
                     revision=b.revision(), intent={})
        preview = call(b, "activationPreview", **setup)
        call(b, "activate", requestID=uid(), digest=preview["digest"], **setup)
        binding = center["binding"](call(c, "catalog", area=owner), "connector")
        edit(b, "automate", binding=binding["id"], operation="list", timeZone="UTC", trigger="manual",
             name="Fixture", budget=3, input={}, workspaceID=a.workspace, expectedHost=a.id)
        rule, = call(c, "catalog", area=owner)["rules"]
        for p in [a, b, c]:
            assert p.ask("openWindows", area=owner, local=p == a)
        observe([a, b, c], time.monotonic(), "initial", windows=2, rules=1, messages=0)
        inbox = None
        for index, peers in enumerate([[a, b, c], [b, a, c], [a, c, b]]):
            if index:
                current, = call(c, "catalog", area=owner)["rules"]
                edit(c, "pauseRule", rule=current["id"], ruleVersion=current["version"], enabled=True)
            for allow in [False, True]:
                inbox = route(peers, owner, home, model, rule["id"], allow, inbox)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-rule-handoff.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-rule-handoff-", dir="/private/tmp") as folder:
        exercise(Path(sys.argv[1]).resolve(), Path(folder))
