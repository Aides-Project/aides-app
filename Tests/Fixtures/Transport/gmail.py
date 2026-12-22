"""Synthetic Gmail protocol peer. No real addresses, credentials or external traffic."""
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
subjectAltName = DNS:gmail.googleapis.com,DNS:oauth2.googleapis.com,DNS:openidconnect.googleapis.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=gmail.googleapis.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, status=200):
        data = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_call(self):
        scenario = pathlib.Path("scenario").read_text()
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers["Host"] == "oauth2.googleapis.com":
            assert self.headers.get("Authorization") is None and self.command == "POST"
            params = urllib.parse.parse_qs(raw.decode())
            assert params["client_id"] == ["123-fixture.apps.googleusercontent.com"]
            if self.path == "/revoke":
                assert params["token"] == ["initial"]
                return self.reply({})
            assert self.path == "/token"
            if scenario == "denied":
                return self.reply(dict(error="invalid_grant"), 400)
            reply = dict(token_type="Bearer", expires_in=3600, access_token="fixture")
            if "code" in params:
                assert "code_verifier" in params and "/oauth/gmail" in params["redirect_uri"][0]
                reply["refresh_token"] = "initial"
            reply["scope"] = "openid https://www.googleapis.com/auth/gmail.readonly"
            if scenario == "extra":
                reply["scope"] += " https://www.googleapis.com/auth/gmail.send"
            return self.reply(reply)
        assert self.headers["Authorization"] == "Bearer fixture"
        if self.headers["Host"] == "openidconnect.googleapis.com":
            assert self.path == "/v1/userinfo" and self.command == "GET"
            return self.reply(dict(sub="42" if scenario == "account" else "1234567890",
                                   email="me@example.net",email_verified=True))
        assert self.headers["Host"] == "gmail.googleapis.com"
        return self.reply({},404)

    do_POST = do_GET = do_PATCH = do_DELETE = handle_call


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
