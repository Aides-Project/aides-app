#!/usr/bin/env python3
"""Review one known project request and race decisions on three isolated native clients."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import os
from pathlib import Path
import runpy
import sys
import tempfile

parity = runpy.run_path(str(Path(__file__).with_name("test-workspace-parity.py")))
center, uid, call, edit, api = (parity[key] for key in ("center", "uid", "call", "edit", "api"))


def decisions(peers, area, project, sibling, view):
    sender, voter, witness = peers
    scope = dict(area=area, project=project, workspaceID=sender.workspace)
    page = dict(center["page"](view), project=project)
    denied = center["denied"]

    def rows(peer):
        return call(peer, "invoke", **page, requestID=uid(), readOnly=True, operation="list", input={})["data"]

    for allow in (False, True):
        initial = rows(witness)
        entry = dict(date="2030-01-01", time="11:00", timeZone="UTC", title="Private sample", id=uid())
        created = call(sender, "invoke", **page, operation="commit", readOnly=False, requestID=uid(),
                       input=dict(records=[entry], revision=initial["revision"]))
        assert created["status"] == "waiting"
        confirmation = dict(scope, binding=view["id"], version=view["version"], approval=created["approval"])
        denied(sender, "pageStatus", **confirmation)
        votes = []
        for p in [voter, witness]:
            assert not call(p, "componentPending", area=area, workspaceID=p.workspace)["items"]
            assert not call(p, "componentPending", **dict(scope, project=sibling))["items"]
            pending, = call(p, "componentPending", **scope)["items"]
            assert set(pending) == {"area", "project", "binding", "version", "status", "expires"}
            assert pending["project"] == project and pending["status"] == "waiting"
            assert pending["binding"] == view["id"] and pending["version"] == view["version"]
            lookup = dict(page, approval=created["approval"])
            denied(p, "approve", **dict(lookup, project=sibling), inspect=True)
            review = call(p, "approve", **lookup, inspect=True)
            assert "Private sample" in str(review)
            votes.append(dict(lookup, allow=allow, reviewDigest=review["reviewDigest"]))
        assert rows(sender) == initial
        denied(sender, "approve", **votes[0])
        if not allow:
            with ThreadPoolExecutor(2) as pool:
                def decide(pair):
                    p, body = pair
                    return p.send("manage", operation="approve", body=body)
                results = list(pool.map(decide, zip([voter, witness], votes)))
            assert results.count({"ok": {"status": "denied"}}) == results.count({"http": 409}) == 1
        else:
            assert call(voter, "approve", **votes[0]) == {"status": "ok"}
            assert denied(witness, "approve", **votes[1]) == 409
            assert call(voter, "pageStatus", **confirmation) == {"status": "ok"}
            denied(witness, "pageStatus", **confirmation)
        assert call(sender, "pageStatus", **confirmation) == {"status": "ok" if allow else "denied"}
        denied(sender, "pageStatus", **dict(confirmation, project=sibling))
        for p in peers:
            assert call(p, "componentPending", **scope) == {"items": []}
            latest = rows(p)
            assert latest["revision"] == initial["revision"] + int(allow)
            assert latest["total"] == initial["total"] + int(allow)
            assert sum(row["id"] == entry["id"] for row in latest["items"]) == int(allow)
        print("PASS EQ06", sender.name, "to", voter.name, "allow once" if allow else "two denials, zero writes",
              "project-only review and single-request confirmation", flush=True)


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
        area, p, q = uid(), uid(), uid()
        api(a, "areas", dict(id=area, name="Work", icon="book"))
        api(b, "projects", dict(id=p, areaID=area, name="Synthetic"))
        api(c, "projects", dict(id=q, areaID=area, name="Synthetic"))
        receipt = edit(a, "install", zip=base64.b64encode(archive).decode())
        setup = dict(area=area, workspaceID=a.workspace, installation=receipt["installation"],
                     generation=receipt["generation"], version="1.3.0", activationVersion=1,
                     revision=b.revision(), intent={})
        preview = call(b, "activationPreview", **setup)
        call(b, "activate", requestID=uid(), digest=preview["digest"], **setup)
        view = center["binding"](call(c, "catalog", area=area), "view")
        decisions([a, b, c], area, p, q, view)
        decisions([b, a, c], area, q, p, view)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-project-decisions.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-project-decisions-", dir="/private/tmp") as folder:
        exercise(Path(sys.argv[1]).resolve(), Path(folder))
