"""Isolated Trakt public client. No external connections, account or logs."""
import base64
import hashlib
import http.server
import json
from pathlib import Path
import time


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, payload=None):
        data = json.dumps(payload).encode() if payload is not None else b""
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def verify_headers(self, domain):
        assert self.headers["Host"] == domain
        assert self.headers["Content-Type"] == "application/json"
        assert self.headers["trakt-api-key"] == "public-demo"
        assert self.headers["trakt-api-version"] == "2"

    def do_POST(self):
        self.verify_headers("auth.trakt.tv")
        assert "Authorization" not in self.headers
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert body["client_id"] == "public-demo"
        if self.path == "/oauth/revoke":
            assert body == {"client_id": "public-demo", "token": "access-fresh"}
            Path("withdrawn").write_text("access")
            return self.reply()
        assert self.path == "/oauth/token"
        assert body["redirect_uri"] == "https://aides.dev/oauth/trakt"
        refresh = body["grant_type"] == "refresh_token"
        if refresh:
            assert set(body) == {"grant_type", "redirect_uri", "client_id", "refresh_token"}
            assert body["refresh_token"] == "refresh-initial"
        else:
            assert set(body) == {"grant_type", "redirect_uri", "client_id", "code_verifier", "code"}
            assert body["grant_type"] == "authorization_code" and body["code"] == "synthetic"
            digest = hashlib.sha256(body["code_verifier"].encode()).digest()
            assert base64.urlsafe_b64encode(digest).decode().rstrip("=") == Path("challenge").read_text()
        suffix = "fresh" if refresh else "initial"
        mode = Path("mode").read_text()
        self.reply(dict(access_token="access-" + suffix, token_type="bearer", expires_in=604800,
                        refresh_token="refresh-initial" if mode == "reuse" else "refresh-" + suffix,
                        scope="public private" if mode == "excess" else "public", created_at=int(time.time())))

    def do_GET(self):
        self.verify_headers("api.trakt.tv")
        assert self.path == "/users/settings"
        assert self.headers["Authorization"] in ("Bearer access-fresh", "Bearer access-initial")
        user = "12345678-aaaa-4bbb-bccc-123456789abc"
        if Path("mode").read_text() == "other":
            user = "22345678-aaaa-4bbb-bccc-123456789abc"
        self.reply({"user": {"ids": {"uuid": user}}})
