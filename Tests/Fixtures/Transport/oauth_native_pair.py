"""Synthetic public-client PKCE peers. Never log an authorization or request."""
import base64
import hashlib
import http.server
import json
from pathlib import Path
from urllib.parse import parse_qs


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    @property
    def mode(self):
        return Path("mode").read_text()

    def reply(self, data, status=200):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        fields = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode(), strict_parsing=True)
        host = self.headers["Host"]
        airtable = host == "airtable.com"
        assert host in ("airtable.com", "zoom.us")
        assert "Authorization" not in self.headers
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        assert fields["client_id"] == ["public-demo"]
        if self.path == "/oauth/revoke":
            assert not airtable
            assert fields == {"client_id": ["public-demo"], "token": ["access-fresh"]}
            Path("withdrawn").write_text("access")
            return self.reply({"status": "success"})
        assert self.path == ("/oauth2/v1/token" if airtable else "/oauth/token")
        refresh = fields["grant_type"] == ["refresh_token"]
        if refresh:
            assert set(fields) == {"client_id", "grant_type", "refresh_token"}
            assert fields["refresh_token"] == ["refresh-initial"]
        else:
            assert set(fields) == {"client_id", "grant_type", "redirect_uri", "code_verifier", "code"}
            assert fields["grant_type"] == ["authorization_code"] and fields["code"] == ["synthetic"]
            expected = "43827/oauth/airtable" if airtable else "48752/oauth/zoom"
            assert fields["redirect_uri"] == ["http://127.0.0.1:" + expected]
            digest = hashlib.sha256(fields["code_verifier"][0].encode()).digest()
            assert base64.urlsafe_b64encode(digest).decode().rstrip("=") == Path("challenge").read_text()
        suffix = "fresh" if refresh else "initial"
        token = dict(access_token="access-" + suffix, refresh_token="refresh-" + suffix, expires_in=3600,
                     token_type="Bearer " if airtable or self.mode == "space" else "bearer",
                     scope="schema.bases:read" if airtable else "user:read:user meeting:read:list_meetings")
        if airtable:
            token["refresh_expires_in"] = 10 if self.mode == "short" else 5184000
        else:
            token["api_url"] = "https://foreign.invalid" if self.mode == "region" else "https://api.zoom.us"
        self.reply(token)

    def do_GET(self):
        assert self.headers["Authorization"] in ("Bearer access-initial", "Bearer access-fresh")
        if self.headers["Host"] == "api.airtable.com":
            assert self.path == "/v0/meta/whoami"
            return self.reply(dict(id="usr0123456789abcd" if self.mode != "malformed" else "foreign",
                                   scopes=[] if self.mode == "downgrade" else ["schema.bases:read"]))
        assert self.headers["Host"] == "api.zoom.us" and self.path == "/v2/users/me"
        return self.reply(dict(account_id="other" if self.mode == "tenant" else "workspace",
                               id="zoom-user", status="inactive" if self.mode == "inactive" else "active"))
