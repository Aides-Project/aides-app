"""Synthetic isolated SMTP peer. No relay, DNS, real account, message or credential log."""
import base64
import email.policy
from email.parser import BytesParser
import pathlib
import socket
import ssl
import subprocess


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


pathlib.Path("config").write_text("""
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
subjectAltName = DNS:origin.test,DNS:smtp.mail.me.com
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


def record(event):
    with open("events", "a") as log:
        log.write(event + "\n")


def serve(conn, scenario):
    login = b"me@example.test"
    greet = b"220-test greeting\r\n220 hi\r\n"
    ehlo = b"EHLO [127.0.0.1]\r\n"
    if scenario.startswith("upgrade"):
        login = b"sender@icloud.com"
        conn.sendall(greet)
        with conn.makefile("rb") as plain:
            assert plain.readline() == ehlo
            if scenario == "upgrade-no":
                conn.sendall(b"250-test\r\n250 AUTH PLAIN\r\n")
                assert not plain.readline()
                record("blocked")
                return
            conn.sendall(b"250-test\r\n250-AUTH PLAIN\r\n250 STARTTLS\r\n")
            assert plain.readline() == b"STARTTLS\r\n"
            conn.sendall(b"220 begin\r\n")
    with tls.wrap_socket(conn, server_side=True) as peer, peer.makefile("rb") as lines:
        if not scenario.startswith("upgrade"):
            peer.sendall(greet)
        assert lines.readline() == ehlo
        if scenario == "upgrade-stale":
            peer.sendall(b"250-test\r\n250 SIZE 4096\r\n")
            assert not lines.readline()
            record("blocked")
            return
        peer.sendall(b"250-peer\r\n250-AUTH LOGIN PLAIN\r\n250 SIZE 65536\r\n")
        token = base64.b64encode(b"\0" + login + b"\0smtp-only")
        assert lines.readline() == b"AUTH PLAIN " + token + b"\r\n"
        record("auth")
        if scenario == "deny":
            peer.sendall(b"535 denied\r\n")
            assert not lines.readline()
            return
        peer.sendall(b"235 granted\r\n")
        assert lines.readline() == b"MAIL FROM:<" + login + b">\r\n"
        record("mail")
        peer.sendall(b"250 ok\r\n")
        for name, code in zip([b"first", b"second", b"blind"], [250, 550, 251]):
            assert lines.readline() == b"RCPT TO:<" + name + b"@example.test>\r\n"
            if scenario == "all":
                code = 450
            peer.sendall(str(code).encode() + b" rcpt\r\n")
        if scenario == "all":
            assert lines.readline() in (b"", b"QUIT\r\n")
            return
        assert lines.readline() == b"DATA\r\n"
        if scenario in ("revoked", "replaced"):
            pathlib.Path(scenario + ".stop").touch()
            peer.sendall(b"354 proceed\r\n")
            assert not lines.readline()
            return
        peer.sendall(b"354 proceed\r\n")
        raw = bytearray()
        while True:
            line = lines.readline()
            if line == b".\r\n":
                break
            assert line.endswith(b"\r\n") and len(line) <= 1000 and not line.startswith(b".")
            raw.extend(line)
        message = BytesParser(policy=email.policy.default).parsebytes(bytes(raw))
        assert not message.defects
        assert message["Bcc"] is None and b"blind" not in raw
        assert message["Subject"] == "邮件✉️" * 31
        assert message["Reply-To"] == "reply@example.test"
        assert message.get_body().get_content() == "Hello\r\n.\r\nQUIT\r\n正文"
        if "reply" in scenario:
            assert message["In-Reply-To"] == message["References"] == "<m@test.invalid>"
            assert b"imap1." not in raw and b"private@test.invalid" not in raw
        if scenario.endswith("-service"):
            assert not list(message.iter_attachments())
        else:
            part, = message.iter_attachments()
            assert part.get_filename() == "好.txt" and part.get_payload(decode=True) == bytes(range(120))
        record("data")
        if scenario in ("drop", "upgrade-drop", "drop-service", "drop-reply-service"):
            return
        peer.sendall({"negative": b"554 refused\r\n", "wrong": b"251 other\r\n",
                      "malformed": b"250-one\r\n451 two\r\n"}.get(scenario, b"250 accepted\r\n"))


with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    print(listener.getsockname()[1], flush=True)
    while True:
        conn, _ = listener.accept()
        with conn:
            conn.settimeout(6)
            record("connection")
            try:
                serve(conn, pathlib.Path("scenario").read_text())
            except OSError:
                pass
            except Exception:
                record("invalid")
