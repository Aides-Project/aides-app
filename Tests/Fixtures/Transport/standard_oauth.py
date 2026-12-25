"""Ephemeral TLS issuer, API and browser stand-in. No remote DNS or request logging."""
import base64
import hashlib
import http.client
import http.server
import json
from pathlib import Path
import re
import secrets
import socket
import ssl
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlencode, urlsplit


def callback(url):
    parts = urlsplit(url)
    assert parts.scheme == "http" and 1024 <= parts.port <= 65535
    assert parts.netloc == f"127.0.0.1:{parts.port}" and parts.path == "/oauth/demo"
    assert not parts.fragment
    return parts


def browse(port):
    start = urlsplit(sys.stdin.read())
    assert start.scheme == "https" and start.netloc == "auth.example.com"
    assert start.path == "/authorize" and not start.fragment
    tls = ssl.create_default_context(cafile="ca.pem")
    issuer = http.client.HTTPSConnection(start.hostname, timeout=5, context=tls)
    # Route exclusively to the ephemeral fixture. Preserve SNI and hostname verification.
    issuer.sock = tls.wrap_socket(socket.create_connection(("127.0.0.1", port), 5), server_hostname=start.hostname)
    issuer.request("GET", start.path + "?" + start.query)
    response = issuer.getresponse()
    assert response.status == 302
    target = callback(response.getheader("Location"))
    issuer.close()
    client = http.client.HTTPConnection("127.0.0.1", target.port, timeout=5)
    client.request("GET", target.path + "?" + target.query)
    assert client.getresponse().status == 200
    client.close()


def trace(event):
    with Path("calls").open("a") as log:
        print(event, file=log)


def parameters(query):
    values = parse_qs(query, strict_parsing=True, keep_blank_values=True)
    assert all(len(value) == 1 and value[0] for value in values.values())
    return {key: value[0] for key, value in values.items()}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.headers["Host"] == "auth.example.com":
            parts = urlsplit(self.path)
            assert parts.path == "/authorize"
            params = parameters(parts.query)
            assert set(params) == {"state", "scope", "client_id", "response_type", "redirect_uri",
                                   "code_challenge", "code_challenge_method"}
            assert params["client_id"] == "public-demo" and params["response_type"] == "code"
            assert params["scope"] in ("items.read", "items.summary")
            assert params["code_challenge_method"] == "S256"
            assert re.fullmatch("[A-Za-z0-9_-]{43}", params["code_challenge"])
            assert not callback(params["redirect_uri"]).query
            code = secrets.token_urlsafe(24)
            self.server.codes[code] = params
            trace("authorize")
            self.send_response(302)
            query = urlencode(dict(state=params["state"], code=code, iss="https://auth.example.com"))
            self.send_header("Location", params["redirect_uri"] + "?" + query)
            self.end_headers()
            return
        assert self.headers["Host"] == "api.example.com"
        assert self.headers["Accept"] == "application/json"
        auth = self.headers["Authorization"]
        assert auth in self.server.access
        if self.path == "/v1/me":
            trace("identity")
            return self.reply(200, {"id": "synthetic-reader"})
        assert self.path == "/v1/items"
        trace("read")
        title = "Summary" if self.server.access[auth] == "items.summary" else "Full item"
        self.reply(200, {"title": title, "private": "not part of the projection"})

    def do_POST(self):
        assert self.headers["Host"] == "auth.example.com"
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        fields = parameters(self.rfile.read(int(self.headers["Content-Length"])).decode())
        assert fields.pop("client_id") == "public-demo"
        if self.path == "/revoke":
            assert set(fields) == {"token_type_hint", "token"}
            assert fields["token_type_hint"] == "refresh_token"
            del self.server.access[self.server.refresh.pop(fields["token"])]
            trace("revoke")
            return self.reply(200, {})
        assert self.path == "/token"
        lifetime = 3600
        grant = fields.pop("grant_type")
        if grant == "authorization_code":
            assert set(fields) == {"code", "redirect_uri", "code_verifier"}
            original = self.server.codes.pop(fields["code"])
            assert fields["redirect_uri"] == original["redirect_uri"]
            digest = hashlib.sha256(fields["code_verifier"].encode()).digest()
            assert base64.urlsafe_b64encode(digest).decode().rstrip("=") == original["code_challenge"]
            scope = original["scope"]
            trace("exchange")
            if Path("short").exists():
                lifetime = 68
            if Path("expire").exists():
                lifetime = 5
        else:
            assert grant == "refresh_token" and set(fields) == {"refresh_token"}
            scope = self.server.access.pop(self.server.refresh.pop(fields["refresh_token"]))
            trace("refresh")
        access, refresh = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        self.server.access["Bearer " + access] = scope
        self.server.refresh[refresh] = "Bearer " + access
        # Allow a paired client to revoke the initiator after minting and
        # before delivery. Checkpoint files carry no credentials or payload.
        gate = Path("hold-exchange")
        if grant == "authorization_code" and gate.exists():
            Path("exchange-ready").touch()
            deadline = time.monotonic() + 8
            while gate.exists():
                assert time.monotonic() < deadline, "exchange checkpoint timed out"
                time.sleep(0.02)
        self.reply(200, dict(access_token=access, refresh_token=refresh, expires_in=lifetime,
                             scope=scope, token_type="Bearer"))


class Server(http.server.HTTPServer):
    def handle_error(self, *args):
        trace("rejected")


def serve():
    def openssl(*args):
        subprocess.run(["/usr/bin/openssl", *args], check=True, stderr=subprocess.PIPE)

    Path("config").write_text("""
[req]
distinguished_name = dn
[dn]
[root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
[server]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:auth.example.com,DNS:api.example.com
""")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
            "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
    openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
            "-subj", "/CN=auth.example.com", "-keyout", "server.key", "-out", "server.csr")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("server.pem", "server.key")
    Path("ca.key").unlink()
    Path("server.key").unlink()
    with Server(("127.0.0.1", 0), Handler) as server:
        server.codes, server.access, server.refresh = {}, {}, {}
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        print(server.server_port, flush=True)
        server.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "browse":
        browse(int(sys.argv[2]))
    elif len(sys.argv) == 1:
        serve()
    else:
        sys.exit(2)
