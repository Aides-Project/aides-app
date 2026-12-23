"""Loopback account checks. Only command classifications are recorded."""
import base64
import http.client
import json
from pathlib import Path
import socket
import ssl
import subprocess
import time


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
subjectAltName = DNS:origin.test,DNS:imap.mail.me.com,DNS:smtp.mail.me.com,DNS:api.notion.com,DNS:api.cloudflare.com,DNS:api.github.com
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
    if mode.startswith("imap") or mode == "icloud":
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
        if mode != "icloudsmtp":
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


def web(peer, lines, mode):
    method, path, version = lines.readline().decode().split()
    fields = http.client.parse_headers(lines)
    if mode == "webdav":
        assert method == "PROPFIND" and path == "/root/" and fields["Host"] == "origin.test"
        assert fields["Depth"] == "0"
        assert fields["Authorization"] == "Basic " + base64.b64encode(b"me:fixture").decode()
        lines.read(int(fields["Content-Length"]))
        data = (b'<multistatus xmlns="DAV:"><response><href>/root/</href><propstat><prop>'
                b'<resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status>'
                b'</propstat></response></multistatus>')
        status = 207
    else:
        assert method == "GET" and fields["Authorization"] == "Bearer fixture"
        status = 200
        if mode.startswith("notion"):
            assert fields["Host"] == "api.notion.com" and path == "/v1/users/me"
            assert fields["Notion-Version"] == "2025-09-03"
            workspace = "wrong" if mode.endswith("-wrong") else "a9c80606-d8fa-4ca4-b1ca-c1e75baf4afe"
            body = {"object": "user", "type": "bot", "bot": {"workspace_id": workspace}}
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
                if mode == "icloudsmtp":
                    conn.sendall(b"220 hello\r\n")
                    with conn.makefile("rb") as clear:
                        assert clear.readline() == b"EHLO [127.0.0.1]\r\n"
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
