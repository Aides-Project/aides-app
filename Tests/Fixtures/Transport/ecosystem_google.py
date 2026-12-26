"""Ephemeral loopback peer for the dedicated ecosystem Google OAuth tests."""
import http.server
import urllib.parse
import json
import pathlib
import ssl
import subprocess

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
subjectAltName = DNS:www.googleapis.com,DNS:oauth2.googleapis.com,DNS:openidconnect.googleapis.com,DNS:health.googleapis.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=www.googleapis.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


import base64
import hashlib
import time


def encode(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def signed_token(client, mode):
    now = int(time.time())
    header = dict(kid="test", alg="RS256")
    body = dict(iss="https://accounts.google.com", aud=client, azp=client, iat=now, exp=now + 3600,
                sub="1099887766", at_hash=encode(hashlib.sha256(b"access-only").digest()[:16]))
    variants = {"issuer": ("iss", "https://example.invalid"), "audience": ("aud", "other"),
                "presenter": ("azp", "other"), "expired": ("exp", now - 1), "future": ("iat", now + 600),
                "access": ("at_hash", "wrong"), "email": ("sub", "other@example.invalid")}
    if mode in variants:
        key, value = variants[mode]
        body[key] = value
    if mode == "algorithm":
        header["alg"] = "none"
    data = ".".join(encode(json.dumps(value).encode()) for value in [header, body])
    sig = subprocess.check_output(["/usr/bin/openssl", "dgst", "-sha256", "-sign", "test.key"], input=data.encode())
    return data + "." + encode(sig if mode != "signature" else b"wrong-signature")


openssl("genrsa", "-out", "test.key", "2048")
modulus = subprocess.check_output(["/usr/bin/openssl", "rsa", "-in", "test.key", "-noout", "-modulus"])
public = dict(kid="test", alg="RS256", kty="RSA", use="sig", e="AQAB",
              n=encode(bytes.fromhex(modulus.decode().strip().split("=")[1])))
scenario = pathlib.Path("scenario")


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        mode = scenario.read_text()
        assert self.headers["Host"] == "oauth2.googleapis.com"
        assert not self.headers["Authorization"]
        data = self.rfile.read(int(self.headers["Content-Length"]))
        values = urllib.parse.parse_qs(data.decode(), keep_blank_values=True, strict_parsing=True)
        assert all(len(v) == 1 for v in values.values())
        client = "88001-fixture.apps.googleusercontent.com"
        assert values["client_id"] == [client]
        if self.path == "/revoke":
            assert values["token"][0] in {"access-only", "refresh-only", "new-refresh"}
            with pathlib.Path("revocations").open("a") as log:
                print(mode, file=log)
            return self.reply({})
        assert self.path == "/token"
        result = dict(token_type="Bearer", expires_in=3600, access_token="access-only",
                      scope="openid https://www.googleapis.com/auth/tasks.readonly")
        if mode.startswith("health"):
            result["scope"] = "openid https://www.googleapis.com/auth/googlehealth.sleep.readonly"
        if values["grant_type"] == ["refresh_token"]:
            assert set(values) == {"grant_type", "client_id", "refresh_token"}
            assert values["refresh_token"] == ["refresh-only"]
            if mode == "rotated":
                result["refresh_token"] = "new-refresh"
        else:
            assert values["grant_type"] == ["authorization_code"]
            assert set(values) == {"grant_type", "client_id", "code", "code_verifier", "redirect_uri"}
            profile = "googlehealth" if mode.startswith("health") else "googletasks"
            assert values["redirect_uri"] == ["http://127.0.0.1:55555/oauth/" + profile]
            assert values["code"] == [encode(hashlib.sha256(values["code_verifier"][0].encode()).digest())]
            if mode != "missing-refresh":
                result["refresh_token"] = "refresh-only"
        if mode not in {"missing-id", "renewed", "switch", "health-renew", "health-switch"}:
            result["id_token"] = signed_token(client, mode)
        if mode == "extra":
            result["scope"] += " https://www.googleapis.com/auth/drive.file"
        if mode == "duplicates":
            result["scope"] += " openid"
        if mode == "partial":
            result["scope"] = "openid"
        return self.reply(result)

    def do_GET(self):
        mode = scenario.read_text()
        if self.headers["Host"] == "www.googleapis.com":
            assert self.path == "/oauth2/v3/certs" and not self.headers["Authorization"]
            return self.reply(dict(keys=[public, public] if mode == "duplicate-key" else [public]))
        if self.headers["Host"] == "health.googleapis.com":
            assert mode.startswith("health")
            assert self.path == "/v4/users/me/identity" and self.headers["Authorization"] == "Bearer access-only"
            if mode == "health-unlinked":
                return self.reply({"error": {"status": "FAILED_PRECONDITION", "details": [
                    {"reason": "ACCOUNT_NOT_LINKED", "domain": "health.googleapis.com"}]}}, status=400)
            return self.reply(dict(name="users/me/identity",
                                   healthUserId="229900" if mode == "health-switch" else "119900"))
        assert self.headers["Host"] == "openidconnect.googleapis.com"
        assert self.path == "/v1/userinfo" and self.headers["Authorization"] == "Bearer access-only"
        return self.reply(dict(sub="887766" if mode in {"other-user", "switch"} else "1099887766"))


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Peer)
server.socket = tls.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
