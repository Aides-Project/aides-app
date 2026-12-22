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

    def do_POST(self):
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        data = self.rfile.read(int(self.headers["Content-Length"])).decode()
        params = urllib.parse.parse_qs(data, strict_parsing=True)
        assert all(len(v) == 1 for v in params.values())
        assert params["client_id"] == ["sample"]
        mode = pathlib.Path("scenario").read_text()
        status = 200
        response = dict(token_type="Bearer", principal="tenant-one", scope="details list")
        if self.path == "/revoke":
            assert params["token_type_hint"] == ["refresh_token"]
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
            time.sleep(0.6 if mode == "slow" else 0.08)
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
            elif mode == "lost":
                return
        else:
            status = 400
        body = json.dumps(response).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
