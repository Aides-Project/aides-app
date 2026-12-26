"""Local TLS captures. Reject extra parameters and unrecognized request bodies."""
import http.server
import json
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


class TableHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, **body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        parts = urlsplit(self.path)
        query = parse_qs(parts.query, strict_parsing=True) if parts.query else {}
        if self.headers["Authorization"] != "Bearer access-sample" or self.headers["Accept"] != "application/json":
            return self.reply(401)
        if parts.path == "/api/v1/tasks":
            if query == dict(limit=["2"], project_id=["p01"]):
                return self.reply(200, results=[dict(id="t1", content="Alpha", assignee="private")],
                                  next_cursor="a+b/z==")
            if query == dict(limit=["2"], project_id=["p01"], cursor=["a+b/z=="]):
                return self.reply(200, results=[dict(id="t2", content="Beta")], next_cursor=None)
        if parts.path == "/v0/appABC/tblABC/recABC" and not query:
            return self.reply(200, id="recABC", fields={"restricted": "private"}, createdTime="2026-02-01T00:00:00Z")
        return self.reply(400)

    def do_POST(self):
        if self.headers["Authorization"] != "Bearer access-sample" or self.headers["Content-Type"] != "application/json":
            return self.reply(401)
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path != "/api/v1/tasks" or set(data) != {"project_id", "content"} or data["project_id"] != "p01":
            return self.reply(400)
        with Path("writes").open("a") as receipt:
            receipt.write("1")
        if data["content"] == "lost":
            return
        if data["content"] == "pending":
            return self.reply(202, id="queued")
        if data["content"] != "Gamma":
            return self.reply(403)
        return self.reply(200, id="t3", content="Gamma", owner="private")
