#!/usr/bin/env python3
"""Run two real desktop transports against an isolated HTTPS App Server.

Build debug tests first, then pass the SwiftPM debug products directory.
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

ROOT = Path(__file__).resolve().parents[1]
Server = runpy.run_path(str(ROOT / "scripts/test-server.py"))["IsolatedServer"]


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
            headers = {k: self.headers[k] for k in ["Content-Type", "Authorization", "Accept"] if k in self.headers}
            conn.request(self.command, self.path, body, headers)
            response = conn.getresponse()
            data = response.read()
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

    def pair(self, invite, name):
        assert self.send("sync") == {"http": 401}
        result = self.ask("pair", body=dict(code=invite, name=name))
        assert result["pid"] == self.pid
        self.id = result["id"]
        self.workspace = self.ask("sync")["cursor"]["workspaceID"]


@contextmanager
def desktop(products, root, proxy):
    # No inherited app environment, credentials, profile or persistent trust.
    xctest = subprocess.check_output(["/usr/bin/xcrun", "--find", "xctest"], text=True).strip()
    parent, child = socket.socketpair()
    with parent, child:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", AIDES_PEER_PIPE=str(child.fileno()),
                   AIDES_PEER_CA=str(root / "ca.der"), AIDES_PEER_PORT=str(proxy.server_port))
        command = [xctest, "-XCTest", "AidesDesktopTests.PairedOAuthPeer/testPeer", products / "AidesPackageTests.xctest"]
        with subprocess.Popen(command, pass_fds=[child.fileno()], env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, cwd=root) as proc:
            child.close()
            parent.settimeout(25)
            try:
                with parent.makefile("rwb", buffering=0) as channel:
                    yield Peer(channel, proc.pid)
            finally:
                parent.close()
                try:
                    status = proc.wait(8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    raise
                assert status == 0, "Desktop test process failed"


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


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: /usr/bin/python3 -I scripts/test-paired-oauth.py DEBUG_PRODUCTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="aides-paired-oauth-") as tmp:
        exercise(Path(sys.argv[1]).resolve(), Path(tmp).resolve())
