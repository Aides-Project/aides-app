"""Ephemeral TLS GitHub device-flow peer. Only counters are written for requests."""
import http.server
import json
import pathlib
import ssl
import subprocess
import time
import urllib.parse


def openssl(*args):
    subprocess.run(["/usr/bin/openssl", *args], check=True, stderr=subprocess.PIPE)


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
subjectAltName = DNS:github.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=github.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body, status=200, media="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        if status == 403:
            self.send_header("Retry-After", "60")
        self.send_header("Content-Type", media)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        assert self.headers["Host"] == "github.com"
        assert self.headers["User-Agent"] == "Aides"
        assert self.headers.get("X-GitHub-Api-Version") is None
        assert self.headers["Accept"] == "application/json"
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        assert self.headers.get("Authorization") is None
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        form = urllib.parse.parse_qs(raw.decode(), keep_blank_values=True, strict_parsing=True)
        client, = form.pop("client_id")
        assert client.startswith("Iv1.")
        scenario = client[4:]
        if self.path == "/login/device/code":
            assert form == {"scope": ["offline_access"]}
            offer = dict(verification_uri="https://github.com/login/device", device_code="a" * 40,
                         user_code="TEST-ONLY", expires_in=900, interval=1)
            if scenario == "link":
                offer["verification_uri"] += "?untrusted"
            if scenario == "device":
                offer["device_code"] = "short"
            if scenario == "user":
                offer["user_code"] = "unsafe\ntext"
            if scenario == "negative":
                offer["interval"] = -1
            if scenario == "short":
                offer["expires_in"] = 1
            if scenario == "long":
                offer["expires_in"] = 901
            if scenario == "disabled":
                return self.reply(dict(error="device_flow_disabled"), 400)
            if scenario == "duplicate":
                return self.reply(b'{"interval": 5, ' + json.dumps(offer).encode()[1:])
            if scenario == "fraction":
                offer["interval"] = 1.0
            if scenario == "default":
                del offer["interval"]
            if scenario == "secondary":
                return self.reply({}, 403)
            if scenario == "limit":
                return self.reply({}, 429)
            if scenario == "redirect":
                return self.reply({}, 302)
            if scenario == "media":
                return self.reply(offer, media="text/html")
            return self.reply(offer)

        assert self.path == "/login/oauth/access_token"
        count = pathlib.Path("calls")
        with count.open("a") as log:
            log.write("1")
        if form["grant_type"] == ["refresh_token"]:
            assert form == {"grant_type": ["refresh_token"], "refresh_token": ["ghr_first"]}
            if scenario == "old":
                return self.reply(dict(error="bad_refresh_token", error_description="redacted"), 400)
            result = dict(token_type="bearer", access_token="ghu_second", scope="",
                          expires_in=700, refresh_token="ghr_second", refresh_token_expires_in=99000)
            if scenario == "replay":
                result["refresh_token"] = "ghr_first"
            if scenario == "long":
                result["refresh_token_expires_in"] = 15897601
            if scenario == "empty":
                del result["refresh_token"]
            if scenario == "scope":
                result["scope"] = "repo"
            if scenario == "pat":
                result["access_token"] = "wrong-kind"
            if scenario == "hybrid":
                result["error"] = "access_denied"
            return self.reply(result)

        assert form == {"device_code": ["a" * 40], "grant_type": ["urn:ietf:params:oauth:grant-type:device_code"]}
        if scenario == "throttle":
            calls = count.stat().st_size
            if calls == 1:
                return self.reply(dict(error="authorization_pending"))
            if calls == 2:
                return self.reply(dict(error="slow_down", interval=2))
            assert calls == 3
        if scenario == "deny":
            return self.reply(dict(error="access_denied", error_description="untrusted"))
        if scenario == "expired":
            return self.reply(dict(error="expired_token"))
        if scenario == "late":
            time.sleep(0.25)
        self.reply(dict(token_type="bearer", access_token="ghu_first", scope="",
                        expires_in=28800, refresh_token="ghr_first", refresh_token_expires_in=15897600))


server = http.server.HTTPServer(("127.0.0.1", 0), Peer)
server.socket = tls.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
