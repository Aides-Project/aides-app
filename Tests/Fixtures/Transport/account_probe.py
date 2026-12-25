"""Loopback account checks. Only command classifications are recorded."""
import base64
import http.client
import json
from pathlib import Path
import socket
import ssl
import subprocess
import time
from urllib.parse import parse_qs


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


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
subjectAltName = DNS:origin.test,DNS:imap.mail.me.com,DNS:smtp.mail.me.com,DNS:api.notion.com,DNS:api.cloudflare.com,DNS:api.github.com,DNS:github.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=origin.test", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


def event(value):
    with open("events", "a") as out:
        out.write(value + "\n")


def gate():
    Path("waiting").touch()
    for _ in range(500):
        if Path("resume").exists():
            return
        time.sleep(0.01)
    raise AssertionError()


def mail(peer, lines, mode):
    login = b"sender@icloud.com" if mode.startswith("icloud") else b"me@example.test"
    plain = base64.b64encode(b"\0" + login + b"\0fixture")
    if mode.startswith("imap") or mode in ("icloud", "icloud-deny"):
        peer.sendall(b"* OK hello\r\n")
        assert lines.readline() == b"A1 CAPABILITY\r\n"
        peer.sendall(b"* CAPABILITY IMAP4rev1 AUTH=PLAIN\r\nA1 OK ok\r\n")
        assert lines.readline() == b"A2 AUTHENTICATE PLAIN\r\n"
        peer.sendall(b"+ continue\r\n")
        assert lines.readline() == plain + b"\r\n"
        if mode.endswith("-deny"):
            peer.sendall(b"A2 NO [AUTHENTICATIONFAILED] invalid\r\n")
        else:
            peer.sendall(b"A2 OK login\r\n")
            assert lines.readline() == b"A3 CAPABILITY\r\n"
            peer.sendall(b"* CAPABILITY IMAP4rev1\r\nA3 OK ok\r\n")
    else:
        if not mode.startswith("icloudsmtp"):
            peer.sendall(b"220 welcome\r\n")
        assert lines.readline() == b"EHLO [127.0.0.1]\r\n"
        if mode.endswith("-gate"):
            gate()
        peer.sendall(b"250-test\r\n250 AUTH PLAIN\r\n")
        auth = lines.readline()
        if mode.endswith("-gate"):
            assert not auth
            event("withheld")
            return
        assert auth == b"AUTH PLAIN " + plain + b"\r\n"
        peer.sendall(b"535 denied\r\n" if mode.endswith("-deny") else b"235 granted\r\n")
    # Even after successful authentication, no mailbox or envelope commands.
    assert not lines.readline()
    event("login-only")


def github_app(peer, mode, method, path, fields, lines):
    assert fields["User-Agent"] == "Aides"
    if path == "/user":
        assert method == "GET" and fields["Host"] == "api.github.com"
        assert fields["Accept"] == "application/vnd.github+json" and fields["X-GitHub-Api-Version"]
        assert fields["Authorization"] in ("Bearer ghu_test_first", "Bearer ghu_test_second")
        event("actor")
        if mode == "app-user-gate":
            gate()
        body = {"id": 101 if mode == "app-wrong" else 100, "login": "fixture"}
    else:
        assert method == "POST" and fields["Host"] == "github.com"
        args = parse_qs(lines.read(int(fields["Content-Length"])).decode(), strict_parsing=True)
        assert args.pop("client_id") == ["Iv1.exampleclient0001"]
        if path == "/login/device/code":
            assert args == {"scope": ["offline_access"]}
            event("start")
            body = {"user_code": "TEST-ONLY", "device_code": "a" * 40,
                    "expires_in": 30, "interval": 1, "verification_uri": "https://github.com/login/device"}
        else:
            assert path == "/login/oauth/access_token"
            if "refresh_token" in args:
                assert args == {"grant_type": ["refresh_token"], "refresh_token": ["ghr_test_first"]}
                generation = "second"
                event("rotate")
                if mode == "app-refresh-gate":
                    gate()
            else:
                assert args == {"grant_type": ["urn:ietf:params:oauth:grant-type:device_code"], "device_code": ["a" * 40]}
                generation = "first"
                event("redeem")
            body = {"token_type": "bearer", "scope": "", "access_token": "ghu_test_" + generation,
                    "refresh_token": "ghr_test_" + generation, "refresh_token_expires_in": 36000,
                    "expires_in": 45 if generation == "first" else 28800}
            if mode == "app-redeny":
                body = {"error": "bad_refresh_token"}
            if mode == "app-repeat":
                body["access_token"] = "ghu_test_first"
    data = json.dumps(body).encode()
    peer.sendall((f"HTTP/1.1 200 OK\r\nContent-Length: {len(data)}\r\n"
                  "Content-Type: application/json\r\nConnection: close\r\n\r\n").encode() + data)


def web(peer, lines, mode):
    method, path, version = lines.readline().decode().split()
    fields = http.client.parse_headers(lines)
    if mode.startswith("app-"):
        return github_app(peer, mode, method, path, fields, lines)
    if mode.startswith("webdav"):
        assert method == "PROPFIND" and path == "/root/" and fields["Host"] == "origin.test"
        assert fields["Depth"] == "0"
        assert fields["Authorization"] == "Basic " + base64.b64encode(b"me:fixture").decode()
        lines.read(int(fields["Content-Length"]))
        data = (b'<multistatus xmlns="DAV:"><response><href>/root/</href><propstat><prop>'
                b'<resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status>'
                b'</propstat></response></multistatus>')
        if mode == "webdav-file":
            data = data.replace(b"<collection/>", b"")
        if mode == "webdav-child":
            data = data.replace(b"/root/", b"/root/child/")
        if mode == "webdav-unrelated":
            data = data.replace(b"/root/", b"/other/")
        if mode == "webdav-forbidden":
            data = data.replace(b"200 OK", b"403 Forbidden")
        status = 401 if mode == "webdav-deny" else 207
    else:
        assert method == "GET" and fields["Authorization"] == "Bearer fixture"
        status = 200
        if mode.startswith("notion"):
            assert fields["Host"] == "api.notion.com" and path == "/v1/users/me"
            assert fields["Notion-Version"] == "2025-09-03"
            workspace = "wrong" if mode.endswith("-wrong") else "a9c80606-d8fa-4ca4-b1ca-c1e75baf4afe"
            if mode == "notion-deny":
                status = 401
            owner = {"type": "workspace", "workspace": True}
            if mode == "notion-personal":
                owner = {"type": "user", "user": {}}
            body = {"object": "user", "type": "bot", "bot": {"workspace_id": workspace, "owner": owner}}
        elif mode.startswith("cloudflare-account"):
            assert fields["Host"] == "api.cloudflare.com" and path == "/client/v4/accounts/" + "a" * 32
            body = {"success": True, "result": {"id": ("b" if mode.endswith("-mismatch") else "a") * 32}}
        elif mode.startswith("cloudflare"):
            assert fields["Host"] == "api.cloudflare.com" and path == "/client/v4/user/tokens/verify"
            body = {"success": True, "result": {"id": "b" * 32, "status": "active" if mode == "cloudflare" else "expired"}}
        else:
            assert fields["Host"] == "api.github.com" and path == "/user" and fields["User-Agent"] == "Aides"
            body = {"id": 1234, "login": "fixture"}
            status = {"github-deny": 401, "github-redirect": 302, "github-limit": 429}.get(mode, 200)
            if mode.endswith("-gate"):
                gate()
            if mode.endswith("-invalid"):
                body = {"error": "fixture"}
        data = json.dumps(body).encode()
    event("request")
    redirect = "Location: https://origin.test/other\r\n" if status == 302 else ""
    peer.sendall((f"HTTP/1.1 {status} result\r\n{redirect}Content-Length: {len(data)}\r\n"
                  "Connection: close\r\n\r\n").encode() + data)


with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    print(listener.getsockname()[1], flush=True)
    while True:
        conn, _ = listener.accept()
        with conn:
            conn.settimeout(7)
            mode = Path("scenario").read_text()
            event("connect")
            try:
                if mode.startswith("icloudsmtp") or mode == "smtp-no-tls":
                    conn.sendall(b"220 hello\r\n")
                    with conn.makefile("rb") as clear:
                        assert clear.readline() == b"EHLO [127.0.0.1]\r\n"
                        if mode.endswith("-no-tls"):
                            conn.sendall(b"250-test\r\n250 AUTH PLAIN\r\n")
                            assert not clear.readline()
                            event("withheld")
                            continue
                        conn.sendall(b"250-test\r\n250 STARTTLS\r\n")
                        assert clear.readline() == b"STARTTLS\r\n"
                        conn.sendall(b"220 ready\r\n")
                with tls.wrap_socket(conn, server_side=True) as peer, peer.makefile("rb") as lines:
                    if mode.startswith(("imap", "icloud", "smtp")):
                        mail(peer, lines, mode)
                    else:
                        web(peer, lines, mode)
            except Exception:
                event("invalid")
