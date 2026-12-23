"""Synthetic OAuth issuer behind the ephemeral TLS fixture. No request logging."""
import base64
import hashlib
import http.server
import json
import pathlib
import time
import urllib.parse


class OAuthHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        assert self.headers["Host"] == "api.example.com"
        assert self.path == "/v1/me"
        assert self.headers["Authorization"] in ("Bearer access-one", "Bearer access-two")
        assert self.headers["Accept"] == "application/json"
        mode = pathlib.Path("scenario").read_text()
        with open("identity", "a") as f:
            f.write("1")
        body = {
            "foreign": b'{"id":"other-user"}',
            "duplicate": b'{"id":"one","id":"two"}',
            "nested": b'{"id":{"id":"user"}}',
            "key": b'{"Key":"trusted-user"}',
            "alias": json.dumps({"\u212aey": "untrusted-user"}).encode(),
            "echo": b'{"id":"access-one"}',
        }.get(mode.removeprefix("standard-"), b'{"id":"trusted-user","name":"ignored"}')
        self.send_response(503 if mode == "standard-offline" else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        data = self.rfile.read(int(self.headers["Content-Length"])).decode()
        params = urllib.parse.parse_qs(data, strict_parsing=True)
        assert all(len(v) == 1 for v in params.values())
        mode = pathlib.Path("scenario").read_text()
        standard = mode.startswith("standard-")
        assert params["client_id"] == ["public-demo" if standard else "sample"]
        assert self.headers["Host"] == ("auth.example.com" if standard else "origin.test")
        status = 200
        response = dict(token_type="Bearer", principal="tenant-one", scope="details list")
        if self.path == "/revoke":
            assert params["token_type_hint"] == ["access_token" if mode in ("standard-no-refresh", "standard-blank-refresh") else "refresh_token"]
            pathlib.Path("revoke").write_text("latest" if params["token"] == ["next"] else "old")
            if mode == "offline":
                return
            response = {}
        elif self.path == "/token" and params["grant_type"] == ["authorization_code"]:
            challenge, callback = pathlib.Path("challenge").read_text().splitlines()
            assert params["code"] == ["code+=&"]
            assert params["redirect_uri"] == [callback]
            verifier = params["code_verifier"][0].encode()
            assert base64.urlsafe_b64encode(hashlib.sha256(verifier).digest()).decode().rstrip("=") == challenge
            response.update(access_token="access-one", refresh_token="initial+&", expires_in=45)
            if mode == "wrong-user":
                response["principal"] = "tenant-two"
        elif self.path == "/token" and params["grant_type"] == ["refresh_token"]:
            assert params["refresh_token"] == ["initial+&"]
            with open("count", "a") as f:
                f.write("1")
            time.sleep(0.6 if mode in ("slow", "standard-slow") else 0.08)
            response.update(access_token="access-two", refresh_token="next", expires_in=3600)
            if mode == "tenant":
                response["principal"] = "tenant-two"
            elif mode == "scope":
                response["scope"] = "list"
            elif mode == "expired":
                status = 400
                response = dict(error="invalid_grant")
            elif mode == "unchanged":
                response["refresh_token"] = "initial+&"
            elif mode in ("lost", "standard-lost"):
                return
        else:
            status = 400
        if standard and self.path == "/token":
            pathlib.Path("issued").touch()
            response["scope"] = "items.read"
            if mode == "standard-extra":
                response["scope"] += " extra"
            if mode == "standard-omitted":
                del response["scope"]
            if mode == "standard-no-refresh":
                del response["refresh_token"]
            if mode == "standard-no-access":
                del response["access_token"]
            if mode == "standard-blank-refresh":
                response["refresh_token"] = ""
        body = json.dumps(response).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
