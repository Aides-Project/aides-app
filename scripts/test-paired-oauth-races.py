#!/usr/bin/env python3
"""Optional paired OAuth races using the same Debug products and signed test mirror
as test-paired-oauth.py. Run with /usr/bin/python3 -I and both paths. The local
issuer only holds responses when explicitly armed in its temporary directory.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlsplit
import uuid

helpers = runpy.run_path(str(Path(__file__).with_name("test-paired-oauth.py")))


def together(first, second):
    # Each operation owns a different desktop pipe.
    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(job) for job in (first, second)]
        return [future.result(timeout=25) for future in futures]


def login(b, c, package, root, port, proxy, host):
    start, callback = helpers["start"], helpers["callback"]
    first, second = together(lambda: start(b, package, "First"), lambda: start(c, package, "Second"))
    assert first["flow"] != second["flow"]
    params = [parse_qs(urlsplit(step["authorization"]).query) for step in (first, second)]
    for field in ("redirect_uri", "state", "code_challenge"):
        assert params[0][field] != params[1][field]
    assert all(p["code_challenge_method"] == ["S256"] for p in params)
    receivers = {urlsplit(p["redirect_uri"][0]).port for p in params}
    assert len({port, host["port"], proxy.server_port, *receivers}) == 5

    left, right = together(lambda: callback(b, root, port, first), lambda: callback(c, root, port, second))
    together(lambda: b.reject("oauthPoll", **right), lambda: c.reject("oauthPoll", **left))
    results = together(lambda: b.manage("oauthPoll", **left), lambda: c.manage("oauthPoll", **right))
    accounts = [result["connection"] for result in results]
    assert accounts[0] != accounts[1]
    helpers["converge"]([b, c], *accounts)
    helpers["audit"](root, proxy, host, dict(zip(accounts, (b.id, c.id))))
    together(lambda: b.reject("oauthPoll", **left), lambda: c.reject("oauthPoll", **right))
    print("PASS concurrent PKCE flows, independent ports, crossed responses and replay denied")
    return accounts, second["flow"]


def review_once(b, c, request):
    ticket = b.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    lookup = {key: request[key] for key in ("area", "binding", "version", "presentationVersion")}
    lookup["approval"] = ticket["approval"]
    reviews = {peer: peer.manage("approve", inspect=True, **lookup) for peer in (b, c)}
    assert all(review["originDevice"] == b.id for review in reviews.values())
    assert reviews[b]["reviewDigest"] != reviews[c]["reviewDigest"]
    b.reject("approve", allow=True, reviewDigest=reviews[c]["reviewDigest"], **lookup)

    def vote(peer):
        body = dict(workspaceID=peer.workspace, allow=True, reviewDigest=reviews[peer]["reviewDigest"], **lookup)
        return peer.send("manage", operation="approve", body=body)

    votes = together(lambda: vote(b), lambda: vote(c))
    assert sum("ok" in vote for vote in votes) == 1
    assert sum(vote.get("http") in (403, 409) for vote in votes) == 1
    if "ok" in votes[1]:
        assert votes[1]["ok"] == {"status": "ok"}
        result = b.manage("approve", pickup=True, **lookup)
    else:
        result = votes[0]["ok"]
    assert result["data"] == {"title": "Full item"}
    c.reject("approve", pickup=True, **lookup)
    assert "data" not in b.manage("approve", pickup=True, **lookup)
    b.reject("approve", allow=True, **lookup)


def revoke_during_exchange(b, c, response, issuer):
    gate = issuer / "hold-exchange"
    with ThreadPoolExecutor(max_workers=1) as pool:
        gate.touch()
        try:
            job = pool.submit(b.send, "manage", operation="oauthPoll", body=dict(workspaceID=b.workspace, **response))
            deadline = time.monotonic() + 6
            while not (issuer / "exchange-ready").is_file():
                assert time.monotonic() < deadline and not job.done(), "issuer did not reach exchange checkpoint"
                time.sleep(0.02)
            c.ask("revoke", id=b.id)
        finally:
            gate.unlink()
        rejected = job.result(timeout=15)
    # WorkspaceSessionMiddleware rechecks the requester before returning even
    # an interrupted provider response. A revoked session must get no result.
    assert rejected == {"http": 401}
    assert b.send("sync") == {"http": 401}


def exercise(products, root, mirror):
    with ExitStack() as stack:
        port = stack.enter_context(helpers["issuer"](root))
        host, pipe = stack.enter_context(helpers["signed_host"](products, root, port, mirror))
        proxy = stack.enter_context(helpers["https_proxy"](root, host["port"]))
        b, c = [stack.enter_context(helpers["desktop"](products, root, proxy)) for _ in range(2)]
        for peer, name in zip((b, c), ("B", "C")):
            peer.pair(helpers["invite"](pipe), name)
        assert len({host["pid"], b.pid, c.pid}) == 3
        assert b.workspace == c.workspace == host["workspace"]
        package = host["installation"]
        accounts, receipt = login(b, c, package, root, port, proxy, host)
        request = helpers["bind_and_read"](b, accounts[0], package)
        calls = root / "issuer/calls"
        assert calls.read_text().splitlines().count("read") == 1
        review_once(b, c, request)
        assert calls.read_text().splitlines().count("read") == 2
        print("PASS two valid competing approvals, one additional read and one result for the initiator")

        def response(name):
            return helpers["callback"](b, root, port, helpers["start"](b, package, name))

        aborted = response("Cancelled")
        b.manage("oauthCancel", flow=aborted["flow"])
        b.reject("oauthPoll", **aborted)
        assert calls.read_text().splitlines().count("exchange") == 2
        print("PASS cancelled login cannot exchange a late callback")

        revoke_during_exchange(b, c, response("Delayed"), root / "issuer")
        helpers["converge"]([c], *accounts)
        helpers["audit"](root, proxy, host, dict(zip(accounts, (b.id, c.id))))
        assert calls.read_text().splitlines()[-2:] == ["exchange", "revoke"]
        print("PASS revoke during exchange withdraws the late grant and preserves published workspace accounts")

        for account in accounts:
            assert c.manage("disconnect", connection=account, revision=c.revision())["provider"] == "accepted"
        c.reject("oauthPoll", flow=receipt)
        helpers["converge"]([c])
        helpers["audit"](root, proxy, host, {})
        events = calls.read_text().splitlines()
        expected = ["authorize"] * 4 + ["exchange"] * 3 + ["identity"] * 2 + ["read"] * 2 + ["revoke"] * 3
        assert sorted(events) == sorted(expected)
        print("PASS all three grants withdrawn, disconnected receipt denied, vault empty")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-paired-oauth-races.py DEBUG_PRODUCTS SIGNED_MIRROR")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-oauth-races-") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp).resolve(), Path(sys.argv[2]).resolve())
