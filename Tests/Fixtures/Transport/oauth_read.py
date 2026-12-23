"""An isolated issuer and exact business endpoint. No request logging."""
import http.server
import json
import pathlib
import time
import urllib.parse


class ReadHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body):
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"])).decode()
        fields = urllib.parse.parse_qs(data, strict_parsing=True)
        if (self.path != "/token" or fields["grant_type"] != ["authorization_code"]
                or fields["client_id"] != ["public-demo"] or not fields["code_verifier"]):
            return self.send_error(403)
        self.reply(dict(access_token="read-fixture", refresh_token="rotation-fixture",
                        expires_in=3600, token_type="Bearer", scope="items.read"))

    def do_GET(self):
        if self.path == "/v1/me" and self.headers["Authorization"] == "Bearer read-fixture":
            return self.reply(dict(id="sample-principal"))
        with open("calls", "a") as record:
            record.write("1")
        if (self.path != "/v1/items" or self.headers["Host"] != "api.example.com"
                or self.headers["Accept"] != "application/json"
                or self.headers["Authorization"] != "Bearer read-fixture"
                or set(map(str.lower, self.headers)) != {
                    "host", "accept", "authorization", "accept-encoding", "connection"
                }):
            return self.send_error(403)
        if pathlib.Path("pause").exists():
            for _ in range(500):
                if not pathlib.Path("pause").exists():
                    break
                time.sleep(0.01)
        self.reply(dict(title="Visible", email="private", token="hidden"))
