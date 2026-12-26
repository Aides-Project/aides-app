"""Isolated public client, protected resource and issuer. Never contact an upstream."""
import base64
import hashlib
import http.server
import json
from pathlib import Path
from urllib.parse import parse_qs

RESOURCE = "https://api.example.com/mcp"
ISSUER = "https://auth.example.com/tenant"
CALLBACK = "http://127.0.0.1:48123/oauth/libraryagent"
CLIENT = "https://origin.test/mcp.json"


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, data, status=200):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def scenario(self):
        assert self.headers.get("Authorization") is None
        assert self.headers.get("Cookie") is None
        with open("calls", "a") as log:
            log.write(self.command + " " + self.headers["Host"] + self.path + "\n")
        return Path("scenario").read_text()

    def do_GET(self):
        mode = self.scenario()
        if self.path == "/.well-known/oauth-protected-resource/mcp":
            assert self.headers["Host"] == "api.example.com"
            if mode == "fallback":
                return self.send({}, 404)
            if mode == "redirect":
                self.send_response(302)
                self.send_header("Location", "https://download.test/elsewhere")
                self.end_headers()
                return
        if self.path in ("/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"):
            assert self.headers["Host"] == "api.example.com"
            return self.send({"resource": RESOURCE + ("/other" if mode == "resource" else ""),
                              "authorization_servers": ["https://download.test" if mode == "as" else ISSUER],
                              "scopes_supported": ["highlights:read"]})
        if self.path == "/mcp.json":
            assert self.headers["Host"] == "origin.test"
            return self.send({"client_id": CLIENT, "client_name": "Aides", "token_endpoint_auth_method": "none",
                              "redirect_uris": ["http://127.0.0.1/oauth/" + ("other" if mode == "callback" else "libraryagent")]})
        assert self.headers["Host"] == "auth.example.com"
        if mode == "fallback" and self.path != "/tenant/.well-known/openid-configuration":
            return self.send({}, 404)
        assert self.path in ("/.well-known/oauth-authorization-server/tenant", "/tenant/.well-known/openid-configuration")
        return self.send({
            "issuer": ISSUER + ("2" if mode == "issuer" else ""),
            "authorization_endpoint": ISSUER + "/authorize",
            "token_endpoint": "https://download.test/token" if mode == "token" else ISSUER + "/token",
            "registration_endpoint": ISSUER + ("/untrusted" if mode == "register" else "/register"),
            "response_types_supported": ["code"],
            "code_challenge_methods_supported": ["plain" if mode == "plain" else "S256"],
            "client_id_metadata_document_supported": mode != "unsupported",
            "authorization_response_iss_parameter_supported": True,
            "token_endpoint_auth_methods_supported": ["none"],
        })

    def do_POST(self):
        mode = self.scenario()
        assert self.headers["Host"] == "auth.example.com"
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == "/tenant/register":
            payload = json.loads(raw)
            assert payload["redirect_uris"] == [CALLBACK] and payload["token_endpoint_auth_method"] == "none"
            assert payload["scope"] == "highlights:read" and payload["response_types"] == ["code"]
            payload["client_id"] = "dynamic"
            if mode == "secret":
                payload["client_secret"] = "refuse"
            if mode == "broader":
                payload["redirect_uris"].append("https://download.test")
            return self.send(payload, 201)
        assert self.path == "/tenant/token"
        fields = parse_qs(raw.decode(), strict_parsing=True)
        assert fields["resource"] == [RESOURCE] and "client_secret" not in fields
        assert fields["client_id"] in (["fixed"], ["dynamic"], [CLIENT])
        refresh = fields["grant_type"] == ["refresh_token"]
        if refresh:
            assert fields["refresh_token"] == ["first"]
        else:
            assert fields["grant_type"] == ["authorization_code"]
            assert fields["redirect_uri"] == [CALLBACK] and fields["code"] == ["sample+="]
            challenge = hashlib.sha256(fields["code_verifier"][0].encode()).digest()
            assert base64.urlsafe_b64encode(challenge).decode().rstrip("=") == Path("pkce").read_text()
        self.send({"access_token": "synthetic", "refresh_token": "next" if refresh else "first",
                   "token_type": "Bearer", "expires_in": 3600,
                   "sub": "other" if mode == "identity" else "reader-42",
                   "aud": "https://download.test" if mode == "aud" else RESOURCE,
                   "scope": "highlights:write" if mode == "scope" else "highlights:read"})
