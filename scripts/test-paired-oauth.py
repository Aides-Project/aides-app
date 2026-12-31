#!/usr/bin/env python3
"""Run two real desktop transports against an isolated HTTPS App Server.

Build debug tests first, then pass the SwiftPM debug products directory.
Pass a second argument (the mirror created by test-signed-oauth.sh) to
also exercise OAuth, competing pairings, View reads and server restart.
Run test-paired-oauth-races.py with both paths for concurrent authorization,
approval and revocation checks.
No system trust changes. All challenges travel over private pipes or TLS.
"""

from contextlib import contextmanager, ExitStack
import http.client
import http.server
import json
import os
from pathlib import Path
import runpy
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import uuid

ROOT = Path(__file__).resolve().parents[1]
smoke = runpy.run_path(str(ROOT / "scripts/test-server.py"))
Server = smoke["IsolatedServer"]
mock_turn = smoke["mock_turn"]


def make_tls(root):
    def openssl(*args):
        subprocess.run(["/usr/bin/openssl", *args], check=True, cwd=root, stderr=subprocess.PIPE)

    (root / "config").write_text("""
[req]
distinguished_name = dn
[dn]
[root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
[leaf]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1
""")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "1",
            "-config", "config", "-extensions", "root", "-subj", "/CN=Pairing Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
    openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
            "-subj", "/CN=127.0.0.1", "-keyout", "leaf.key", "-out", "leaf.csr")
    openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-days", "1", "-extfile", "config", "-extensions", "leaf", "-out", "leaf.pem")
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(root / "leaf.pem", root / "leaf.key")
    (root / "ca.key").unlink()
    (root / "leaf.key").unlink()
    return tls


class Proxy(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def forward(self):
        assert self.path.startswith("/api/v1/")
        conn = http.client.HTTPConnection("127.0.0.1", self.server.upstream, timeout=10)
        try:
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            headers = {k: self.headers[k] for k in
                       ["Content-Type", "Authorization", "Accept", "X-Aides-Message-Presentation"] if k in self.headers}
            conn.request(self.command, self.path, body, headers)
            response = conn.getresponse()
            data = response.read()
            self.server.responses.append(data)
            if response.status == 200 and self.path == "/api/v1/components/manage":
                if self.server.drop and json.loads(body)["action"] == "oauthPoll" and "response" in json.loads(body):
                    assert "connection" in json.loads(data)
                    self.server.drop = False
                    self.close_connection = True
                    return
            self.send_response(response.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        finally:
            conn.close()

    do_POST = do_GET = do_DELETE = forward


@contextmanager
def https_proxy(root, upstream):
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as proxy:
        proxy.upstream = upstream
        proxy.drop = False
        proxy.responses = []
        proxy.issued = set()
        proxy.socket = make_tls(root).wrap_socket(proxy.socket, server_side=True)
        thread = threading.Thread(target=proxy.serve_forever, daemon=True)
        thread.start()
        try:
            yield proxy
        finally:
            proxy.shutdown()
            thread.join()


class Peer:
    def __init__(self, channel, pid):
        self.channel = channel
        self.pid = pid

    def send(self, action, **args):
        self.channel.write(json.dumps(dict(action=action, **args)).encode() + b"\n")
        line = self.channel.readline()
        assert line, "Peer exited"
        return json.loads(line)

    def ask(self, action, **args):
        reply = self.send(action, **args)
        assert "ok" in reply, (action, args.get("operation"), reply.get("http"), reply.get("network"), reply.get("failure"))
        return reply["ok"]

    def manage(self, op, **fields):
        fields.setdefault("workspaceID", self.workspace)
        return self.ask("manage", operation=op, body=fields)

    def reject(self, op, **fields):
        fields.setdefault("workspaceID", self.workspace)
        result = self.send("manage", operation=op, body=fields)
        assert result.get("http") in (400, 403, 404, 409), (op, result.get("http"))

    def revision(self):
        return self.manage("revision")["revision"]

    def pair(self, invite, name):
        assert self.send("sync") == {"http": 401}
        result = self.ask("pair", body=dict(code=invite, name=name))
        assert result["pid"] == self.pid
        self.id = result["id"]
        self.workspace = self.ask("sync")["cursor"]["workspaceID"]


@contextmanager
def worker(products, root, test, descriptor, settings):
    # No inherited app environment, credentials, profile or persistent trust.
    xctest = subprocess.check_output(["/usr/bin/xcrun", "--find", "xctest"], text=True).strip()
    parent, child = socket.socketpair()
    with parent, child:
        home = tempfile.mkdtemp(dir=root, prefix="worker-")
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home, **settings)
        env[descriptor] = str(child.fileno())
        # Swift Build emits one bundle per test target. Older SwiftPM builds
        # and prepared fixture directories use a single package test bundle.
        target = products / (test.split(".", 1)[0] + ".xctest")
        bundle = target if target.is_dir() else products / "AidesPackageTests.xctest"
        command = [xctest, "-XCTest", test, bundle]
        with subprocess.Popen(command, pass_fds=[child.fileno()], env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, cwd=root) as proc:
            child.close()
            parent.settimeout(25)
            try:
                with parent.makefile("rwb", buffering=0) as channel:
                    yield channel, proc.pid
            finally:
                parent.close()
                try:
                    status = proc.wait(8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    raise
                assert status == 0, "Worker process failed"


@contextmanager
def desktop(products, root, proxy):
    env = dict(AIDES_PEER_CA=str(root / "ca.der"), AIDES_PEER_PORT=str(proxy.server_port))
    with worker(products, root, "AidesDesktopTests.PairedOAuthPeer/testPeer", "AIDES_PEER_PIPE", env) as (channel, pid):
        yield Peer(channel, pid)


def exercise(products, root):
    host = Server(products / "AidesServer", root)
    try:
        host.start()
        with https_proxy(root, host.port) as proxy, ExitStack() as stack:
            b, c = [stack.enter_context(desktop(products, root, proxy)) for _ in range(2)]
            b.pair(host.invite(), "B")
            c.pair(host.invite(), "C")
            assert b.pid != c.pid and b.id != c.id and b.workspace == c.workspace
            for peer in [b, c]:
                assert peer.ask("manage", operation="oauthProfiles", body={"workspaceID": b.workspace})["clientCallback"]
                assert peer.ask("refresh")["workspaceID"] == b.workspace
            foreign_root = root / "another-workspace"
            foreign_root.mkdir()
            foreign = Server(products / "AidesServer", foreign_root)
            try:
                foreign.start()
                proxy.upstream = foreign.port
                assert b.send("sync") == {"http": 401}
                assert c.send("manage", operation="oauthProfiles", body={"workspaceID": b.workspace}) == {"http": 401}
            finally:
                proxy.upstream = host.port
                foreign.stop()
            host.stop()
            host.start()
            assert b.ask("sync")["cursor"]["workspaceID"] == b.workspace
            c.ask("revoke", id=b.id)
            assert b.send("sync") == {"http": 401}
            assert c.ask("sync")["cursor"]["workspaceID"] == b.workspace
        print("PASS paired HTTPS, independent desktop clients, discovery, second workspace rejection, restart, revocation")
    finally:
        host.stop()


ISSUER = ROOT / "Tests/Fixtures/Transport/standard_oauth.py"


@contextmanager
def issuer(root):
    location = root / "issuer"
    location.mkdir()
    with subprocess.Popen(["/usr/bin/python3", "-I", ISSUER], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          cwd=location) as proc:
        try:
            yield int(proc.stdout.readline())
        finally:
            proc.terminate()


@contextmanager
def signed_host(products, root, provider_port, mirror):
    env = dict(AIDES_PEER_TEST_ROOT=str(root), AIDES_ISSUER_PORT=str(provider_port),
               AIDES_SIGNED_OAUTH_MIRROR=str(mirror))
    with worker(products, root, "AidesServerTests.PairedOAuthHost/testServe", "AIDES_HOST_PIPE", env) as (channel, pid):
        ready = json.loads(channel.readline())
        ready["pid"] = pid
        yield ready, channel


def invite(channel):
    channel.write(b"\x01")
    return channel.readline().decode().strip()


def start(peer, package, name, legacy=False):
    profile = peer.manage("oauthProfiles", installation=package, entry="demo")
    record = next(x for x in profile["profiles"] if x["id"] == "demo" and x["standard"])
    fields = {k: record[k] for k in ["origin", "declaration", "scopes", "profileEpoch", "semanticDigest"]}
    fields.update(installation=package, entry="demo", name=name, method="oauth", subject="oauth")
    if legacy:
        old = peer.manage("oauthProfiles")
        assert not any(x["id"] == "demo" for x in old["profiles"])
        peer.reject("oauthBegin", revision=peer.revision(), **fields)
        peer.reject("oauthBegin", revision=peer.revision(), redirect_uri="https://invalid.example", **fields)
    port = peer.ask("listen")
    challenge = peer.manage("oauthBegin", revision=peer.revision(), port=port, **fields)
    assert challenge["authorization"].split("?")[0] == record["authorizationURL"]
    assert challenge["callbackPath"] == record["callbackPath"] and challenge["issuer"] == record["issuer"]
    assert "code_verifier" not in json.dumps(challenge) and "client_secret" not in json.dumps(challenge)
    assert peer.ask("arm", **challenge)
    # On a shared kernel, socket ownership proves which process actually received the redirect.
    output = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-p", str(peer.pid),
                                      "-iTCP:" + str(port), "-sTCP:LISTEN", "-Fpn"], text=True)
    assert f"n127.0.0.1:{port}" in output.splitlines()
    return challenge


def callback(peer, root, port, challenge):
    subprocess.run(["/usr/bin/python3", "-I", ISSUER, "browse", str(port)], cwd=root / "issuer",
                   input=challenge["authorization"].encode(), timeout=10, check=True, stderr=subprocess.DEVNULL)
    return dict(flow=challenge["flow"], response=peer.ask("receive"))


def audit(root, proxy, host, parties):
    folder = root / "workspace/credentials/host-accounts"
    found = {}
    secrets = set()
    for file in folder.iterdir():
        assert file.is_file() and not file.is_symlink()
        assert file.stat().st_mode & 0o077 == 0
        record = json.loads(file.read_bytes())
        account = record["account"]
        assert account["owner"] == host["owner"] and account["workspace"] == host["workspace"]
        assert account["subject"] == "synthetic-reader" and account["installation"] == host["installation"]
        assert account["id"] not in found
        found[account["id"]] = account["authorizedBy"]
        for key in ["access", "refresh"]:
            secret = record["secret"][key].encode()
            assert secret and secret not in secrets
            secrets.add(secret)
    assert found == parties
    # Include all earlier grants in later checks, even after their files were
    # retired. Only the in-memory proxy ever retains these synthetic markers.
    proxy.issued.update(secrets)
    assert all(key not in body for body in proxy.responses for key in proxy.issued)
    for file in root.rglob("*"):
        if file.parent != folder and not file.is_symlink() and file.is_file():
            body = file.read_bytes()
            assert all(key not in body for key in proxy.issued)


def bind_and_read(peer, account, package):
    area = str(uuid.uuid4()).upper()
    peer.ask("area", body=dict(id=area, name="Synthetic", icon="book"))
    generation = peer.ask("refresh")["installations"][0]["generation"]
    peer.manage("join", area=area, installation=package, generation=generation, revision=peer.revision())

    def bind(kind, entry, **fields):
        binding = dict(area=area, installation=package, kind=kind, entry=entry, **fields)
        peer.manage("bind", binding=binding, revision=peer.revision())
        catalog = peer.manage("catalog", area=area)
        return next(item for item in catalog["bindings"] if item["entry"] == entry)

    connector = bind("connector", "demo", connection=account, resources=["demo"], operations=["items"])
    panel = bind("view", "panel", connector=connector["id"])
    page = dict(area=area, binding=panel["id"], version=panel["version"], presentationVersion=4)
    request = dict(**page, source="items", operation="items", input={}, readOnly=False)
    ticket = peer.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    result = peer.manage("approve", allow=True, approval=ticket["approval"], **page)
    assert result["status"] == "ok" and result["data"] == {"title": "Full item"}
    peer.reject("approve", allow=True, approval=ticket["approval"], **page)
    return request


def cross_device_review(origin, reviewer, request):
    ticket = origin.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    lookup = {k: request[k] for k in ["area", "binding", "version", "presentationVersion"]}
    lookup["approval"] = ticket["approval"]
    review = reviewer.manage("approve", inspect=True, **lookup)
    assert review["originDevice"] == origin.id
    reviewer.reject("approve", allow=True, **lookup)
    result = reviewer.manage("approve", reviewDigest=review["reviewDigest"], allow=True, **lookup)
    assert result == {"status": "ok"}
    reviewer.reject("approve", pickup=True, **lookup)
    assert origin.manage("approve", pickup=True, **lookup)["data"] == {"title": "Full item"}
    assert "data" not in origin.manage("approve", pickup=True, **lookup)
    origin.reject("approve", allow=True, **lookup)


def converge(peers, *accounts):
    for peer in peers:
        assert peer.ask("sync")["cursor"]["workspaceID"] == peer.workspace
        rows = peer.ask("refresh")["connections"]
        assert {row["id"] for row in rows} == set(accounts)
        assert not any({"secret", "access", "refresh", "oauth", "subject", "authorizedBy"} & row.keys() for row in rows)


def pause_and_resume(b, c, request, connection, other):
    """A management action on C fences B's old page, pending review and stale revision."""
    def account(peer, expected):
        directory = peer.manage("accounts")
        assert directory["workspaceID"] == peer.workspace
        encoded = json.dumps(directory)
        assert not any(key in encoded for key in ['"proof"', '"subject"', '"authorizedBy"', 'synthetic-reader'])
        links = {link["id"]: (identity, link) for identity in directory["accounts"]
                 for link in identity["connections"]}
        assert set(links) == {connection, other}
        identity, link = links[connection]
        # An older sign-in without an identity selection must not silently merge grants.
        assert identity["id"] != links[other][0]["id"]
        assert link["status"] == expected and links[other][1]["status"] == "active"
        assert len(link["bindings"]) == 1
        return identity["id"]

    identity = account(c, "active")
    ticket = b.manage("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    lookup = {k: request[k] for k in ["area", "binding", "version", "presentationVersion"]}
    lookup["approval"] = ticket["approval"]
    revision = c.revision()
    c.manage("pauseAccount", account=identity, paused=True, revision=revision)
    b.reject("pauseAccount", account=identity, paused=False, revision=revision)
    assert account(b, "paused") == identity
    assert b.manage("accountStatus", connection=connection, revision=b.revision()) == {
        "status": "paused", "canRotate": False}
    b.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    b.reject("approve", allow=True, **lookup)
    b.manage("pauseAccount", account=identity, paused=False, revision=b.revision())
    assert account(c, "active") == identity
    b.reject("approve", allow=True, **lookup)
    b.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
    catalog = b.manage("catalog", area=request["area"])
    panel = next(row for row in catalog["bindings"] if row["id"] == request["binding"])
    assert panel["version"] > request["version"]
    current = dict(request, version=panel["version"])
    cross_device_review(b, c, current)
    print("PASS account pause blocks stale approvals and revisions, independent grant retained,"
          " fresh review after resume reads once")
    return current


def signed_exercise(products, root, mirror):
    with issuer(root) as port, ExitStack() as stack:
        host_stack = stack.enter_context(ExitStack())
        host, pipe = host_stack.enter_context(signed_host(products, root, port, mirror))
        proxy = stack.enter_context(https_proxy(root, host["port"]))
        b, c = [stack.enter_context(desktop(products, root, proxy)) for _ in range(2)]
        b.pair(invite(pipe), "B")
        c.pair(invite(pipe), "C")
        assert len({b.id, c.id, host["owner"]}) == 3 and len({b.pid, c.pid, host["pid"]}) == 3
        assert b.workspace == c.workspace == host["workspace"]
        converge([b, c])
        package = host["installation"]
        first = start(b, package, "B account", legacy=True)
        second = start(c, package, "C account")
        assert first["flow"] != second["flow"]
        response = callback(b, root, port, first)
        other = callback(c, root, port, second)
        c.reject("oauthPoll", **response)
        c.reject("oauthCancel", flow=first["flow"])
        b.reject("oauthPoll", workspaceID=str(uuid.uuid4()), **response)
        b.reject("oauthPoll", flow=first["flow"], response=other["response"])
        b.reject("oauthPoll", flow=first["flow"], response=response["response"] + "&iss=invalid")
        assert b.manage("oauthPoll", flow=first["flow"]) == {"pending": True}
        # Simulate a network break after publication but before B can read the receipt.
        proxy.drop = True
        assert "network" in b.send("manage", operation="oauthPoll", body=dict(workspaceID=b.workspace, **response))
        assert not proxy.drop
        result = b.manage("oauthPoll", flow=first["flow"])
        assert set(result) == {"connection"}
        account = result["connection"]
        converge([b, c], account)
        b.reject("oauthPoll", **response)
        c.reject("oauthPoll", flow=first["flow"])
        assert c.manage("accountStatus", connection=account, revision=c.revision())["status"] == "connected"
        request = bind_and_read(c, account, package)
        cross_device_review(b, c, request)
        second_account = c.manage("oauthPoll", **other)["connection"]
        converge([b, c], account, second_account)
        audit(root, proxy, host, {account: b.id, second_account: c.id})
        print("PASS independent native loopback callbacks, crossed responses denied, response loss, receipt recovery,"
              " two publications, restricted read, cross-device review and one-shot pickup, no leaked token")

        request = pause_and_resume(b, c, request, account, second_account)
        audit(root, proxy, host, {account: b.id, second_account: c.id})

        # Restart with a pending callback and the same durable workspace.
        stale = callback(b, root, port, start(b, package, "Interrupted"))
        host_stack.close()
        old = host
        host, pipe = host_stack.enter_context(signed_host(products, root, port, mirror))
        assert old["pid"] != host["pid"] and old["workspace"] == host["workspace"]
        proxy.upstream = host["port"]
        b.reject("oauthPoll", **stale)
        converge([b, c], account, second_account)
        assert b.manage("disconnect", connection=second_account, revision=b.revision())["provider"] == "accepted"
        converge([b, c], account)
        pending = callback(b, root, port, start(b, package, "Revoked"))
        c.ask("revoke", id=b.id)
        assert b.send("manage", operation="oauthPoll", body=dict(workspaceID=b.workspace, **pending)) == {"http": 401}
        assert b.send("sync") == {"http": 401}
        audit(root, proxy, host, {account: b.id})
        assert c.manage("accountStatus", connection=account, revision=c.revision())["status"] == "connected"
        assert c.manage("disconnect", connection=account, revision=c.revision())["provider"] == "accepted"
        c.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        converge([c])
        audit(root, proxy, host, {})
        proxy.drop = True
        account = c.ask("signIn", port=port)
        assert not proxy.drop
        converge([c], account)
        audit(root, proxy, host, {account: c.id})
        assert c.manage("disconnect", connection=account, revision=c.revision())["provider"] == "accepted"
        audit(root, proxy, host, {})
        calls = (root / "issuer/calls").read_text().splitlines()
        assert calls == ["authorize", "authorize", "exchange", "identity", "read", "read", "exchange", "identity",
                         "read", "authorize", "revoke", "authorize", "revoke", "authorize", "exchange", "identity",
                         "revoke"], calls
        print("PASS restart and pairing revocation invalidate pending flows, C retains and revokes B's grant,"
              " former binding blocked, vault empty")
        print("PASS native profile discovery, signIn, lost receipt recovery and one exchange in C")


def signed_parity(products, root, mirror):
    """A real local desktop joins the service fixture alongside two other clients."""
    with issuer(root) as port, ExitStack() as stack:
        host, pipe = stack.enter_context(signed_host(products, root, port, mirror))
        proxy = stack.enter_context(https_proxy(root, host["port"]))
        clients = [stack.enter_context(desktop(products, root, proxy)) for _ in range(3)]
        a, b, c = clients
        for p in clients:
            p.pair(invite(pipe), "Same Mac")
            assert p.workspace == host["workspace"]
        assert len({p.id for p in clients}) == len({p.pid for p in clients}) == 3
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(root), CFFIXED_USER_HOME=str(root),
                   TMPDIR=str(root), AIDES_DATA_DIR=str(root / "workspace"))
        proof = subprocess.check_output([products / "AidesServer", "desktop-proof", a.workspace, a.id],
                                        env=env, text=True, timeout=10, stderr=subprocess.PIPE)
        profile = dict(id=a.id, alias="Same Mac", version=1, lastSeen="2026-01-01T00:00:00Z")
        reply = a.ask("device", body=dict(action="register", workspace=a.workspace, profile=profile,
                                           localProof=proof.strip()))
        assert reply["folderProtocol"] == 1 and reply["board"]["host"] == a.id
        # First publication pins the current verified namespace, not the
        # fixture identity that installed the package before A registered.
        custody = dict(host, owner=a.id)
        for origin, manager, reviewer in [(a, b, c), (b, a, c), (c, b, a)]:
            response = callback(origin, root, port, start(origin, host["installation"], "Synthetic"))
            manager.reject("oauthPoll", **response)
            reviewer.reject("oauthCancel", flow=response["flow"])
            account = origin.manage("oauthPoll", **response)["connection"]
            converge(clients, account)
            request = bind_and_read(manager, account, host["installation"])
            cross_device_review(origin, reviewer, request)
            audit(root, proxy, custody, {account: origin.id})
            if origin is c:
                b.ask("revoke", id=a.id)
                assert a.send("sync") == {"http": 401}
                clients = [b, c]
                converge(clients, account)
                assert b.manage("accountStatus", connection=account, revision=b.revision())["status"] == "connected"
                audit(root, proxy, custody, {account: origin.id})
            assert manager.manage("disconnect", connection=account, revision=manager.revision())["provider"] == "accepted"
            converge(clients)
            audit(root, proxy, custody, {})
            origin.reject("invoke", requestID=str(uuid.uuid4()).upper(), **request)
        assert (root / "issuer/calls").read_text().splitlines() == [
            "authorize", "exchange", "identity", "read", "read", "revoke"
        ] * 3
        print("PASS verified desktop A and paired B/C rotate login, binding, review and disconnect,"
              " exactly three exchanges, six reads and three revocations")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) not in (2, 3):
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-paired-oauth.py DEBUG_PRODUCTS [SIGNED_MIRROR]")
    os.umask(0o077)
    products = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="aides-paired-oauth-") as tmp:
        exercise(products, Path(tmp).resolve())
    if len(sys.argv) == 3:
        with tempfile.TemporaryDirectory(prefix="aides-paired-signed-") as tmp:
            signed_exercise(products, Path(tmp).resolve(), Path(sys.argv[2]).resolve())
        with tempfile.TemporaryDirectory(prefix="aides-paired-parity-") as tmp:
            signed_parity(products, Path(tmp).resolve(), Path(sys.argv[2]).resolve())
