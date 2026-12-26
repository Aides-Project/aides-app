"""Picker and account stubs on one ephemeral loopback-only TLS origin."""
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
subjectAltName = DNS:www.googleapis.com,DNS:oauth2.googleapis.com,DNS:openidconnect.googleapis.com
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

scope = "https://www.googleapis.com/auth/drive.file"
scenario = pathlib.Path("scenario")
office_projects = {str(72000 + i) + "-fixture.apps.googleusercontent.com": "google" + product
                   for i, product in enumerate(["docs", "sheets", "slides", "docsagent", "sheetsagent", "slidesagent"])}


def record(event):
    with pathlib.Path("calls").open("a") as calls:
        print(event, file=calls)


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
        assert self.headers["Host"] == "oauth2.googleapis.com"
        assert self.headers["Authorization"] is None
        if self.path == "/revoke":
            record("revoke")
            return self.reply({})
        assert self.path == "/token"
        data = self.rfile.read(int(self.headers["Content-Length"]))
        values = urllib.parse.parse_qs(data.decode(), keep_blank_values=True, strict_parsing=True)
        assert set(values) == {"grant_type", "code", "code_verifier", "redirect_uri", "client_id"}
        assert all(len(v) == 1 for v in values.values()) and values["grant_type"] == ["authorization_code"]
        entry = {"123-human.apps.googleusercontent.com": "googledrive",
                 "456-agent.apps.googleusercontent.com": "googledriveagent", **office_projects}[values["client_id"][0]]
        redirect = values["redirect_uri"][0]
        if redirect == "http://127.0.0.1:50123/oauth/" + entry:
            assert values["code"] == [entry]
            return self.reply(dict(token_type="Bearer", expires_in=3600, scope="openid " + scope,
                                   access_token=entry, refresh_token=entry + "-refresh"))
        assert redirect == "http://127.0.0.1:49152/oauth/" + entry + "-picker"
        assert entry == "googledrive" or entry in office_projects.values()
        digest = hashlib.sha256(values["code_verifier"][0].encode()).digest()
        challenge = base64.urlsafe_b64encode(digest).rstrip(b"=").decode()
        assert values["code"] == ["synthetic+/=" + challenge]
        record("exchange")
        mode = scenario.read_text()
        if mode == "denied":
            return self.reply(dict(error="invalid_grant"), 400)
        token = dict(token_type="Bearer", expires_in=3600, scope=scope, access_token="ephemeral")
        if mode == "wide":
            token["scope"] += " openid"
        if mode == "offline":
            token["refresh_token"] = "unwanted"
        return self.reply(token)

    def do_GET(self):
        token = self.headers["Authorization"]
        if self.headers["Host"] == "openidconnect.googleapis.com":
            assert self.path == "/v1/userinfo" and token in ("Bearer googledrive", "Bearer googledriveagent")
            return self.reply(dict(sub="1234567890"))
        assert self.headers["Host"] == "www.googleapis.com"
        assert token in ("Bearer googledrive", "Bearer ephemeral", "Bearer office")
        mode = scenario.read_text()
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query, strict_parsing=True)
        if url.path == "/drive/v3/about":
            assert query == {"fields": ["user(permissionId)"]}
            new = token == "Bearer ephemeral"
            record("about-new" if new else "about-original")
            return self.reply(dict(user=dict(permissionId="other" if new and mode == "wrong" else "owner")))
        assert url.path == "/drive/v3/files/Pick_Me-1"
        assert query["supportsAllDrives"] == ["true"]
        if query["fields"] == ["id,mimeType,trashed,isAppAuthorized,capabilities(canEdit,canModifyContent)"]:
            assert token != "Bearer googledrive"
            assert set(query) == {"fields", "supportsAllDrives"}
            record("picked" if token == "Bearer ephemeral" else "durable")
            if mode in ("401", "403", "429", "500"):
                return self.reply(dict(error="rejected"), int(mode))
            mime = {"sheets": "spreadsheet", "slides": "presentation", "shortcut": "shortcut",
                    "folder": "folder"}.get(mode, "document")
            return self.reply(dict(id="pick_Me-1" if mode == "different" else "Pick_Me-1",
                                   mimeType="application/vnd.google-apps." + mime,
                                   trashed=mode == "trashed", isAppAuthorized=mode != "unauthorized",
                                   capabilities={} if mode == "missing" else dict(
                                       canModifyContent=mode != "locked",
                                       canEdit=mode != "readonly" and not (mode == "drift" and token == "Bearer office"))))
        if token == "Bearer ephemeral":
            assert query["fields"] == ["id,mimeType,trashed,isAppAuthorized"]
            record("picked")
            if mode == "wait":
                pathlib.Path("waiting").touch()
                for _ in range(500):
                    if pathlib.Path("release").exists():
                        break
                    time.sleep(0.01)
            if mode == "forbidden":
                return self.reply(dict(error="forbidden"), 403)
            return self.reply(dict(id="pick_Me-1" if mode == "different" else "Pick_Me-1",
                                   mimeType="application/vnd.google-apps.shortcut" if mode == "shortcut" else "text/plain",
                                   trashed=mode == "trashed", isAppAuthorized=mode != "unauthorized"))
        record("rechecked")
        return self.reply(dict(id="Pick_Me-1", name="Selected.txt", mimeType="text/plain", trashed=False,
                               isAppAuthorized=True, version="42", modifiedTime="2026-10-01T10:00:00Z"))


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Peer)
server.socket = tls.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
