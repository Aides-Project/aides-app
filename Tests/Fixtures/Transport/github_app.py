"""Isolated GitHub user-token API with synthetic, bounded responses."""
import http.server
import json
from pathlib import Path
import ssl
import subprocess
from urllib.parse import parse_qs, urlsplit


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


Path("config").write_text("""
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
subjectAltName = DNS:api.github.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=api.github.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


def event(value):
    with open("events", "a") as out:
        out.write(value + "\n")


def installation(mode):
    result = {
        "id": 81, "app_id": 518, "account": {"id": 24, "login": "org"},
        "target_id": 24, "target_type": "Organization", "suspended_at": None, "suspended_by": None,
        "permissions": {"metadata": "read", "pull_requests": "write", "checks": "read"},
        "repository_selection": "selected", "repositories_url": "https://untrusted.invalid/"
    }
    if mode == "suspended":
        result["suspended_at"] = "2026-01-01T00:00:00Z"
    if mode == "other-app":
        result["app_id"] += 1
    if mode == "other-installation":
        result["id"] += 1
    if mode == "read-only":
        result["permissions"]["pull_requests"] = "read"
    if mode == "no-checks":
        del result["permissions"]["checks"]
    if mode == "bad-target":
        result["target_id"] += 1
    if mode == "missing-suspension":
        del result["suspended_at"]
    return result


def repository(mode):
    name = "new" if mode == "rename" else "demo"
    if mode == "unsafe":
        name = "../name"
    return {
        "id": 25 if mode == "reused" else 45,
        "owner": {"id": 28 if mode == "transfer" else 24, "login": "org"},
        "name": name, "full_name": "org/" + name, "private": mode != "public",
        "disabled": mode == "disabled", "archived": mode == "archived",
        "permissions": {"pull": mode != "lost-read", "push": mode != "lost-write"}
    }


def response(path, mode):
    if path == "/user":
        if mode == "duplicate-id":
            return 200, b'{"id":17,"id":22,"login":"fixture"}'
        ids = {"other-user": 18, "id-text": "17", "id-large": 2**53 + 1, "id-zero": 0}
        statuses = {"revoked": 401, "redirect": 302, "limited": 403, "busy": 503}
        return statuses.get(mode, 200), {"id": ids.get(mode, 17), "login": "fixture", "type": "User"}
    url = urlsplit(path)
    args = parse_qs(url.query)
    page = int(args["page"][0])
    assert args == {"page": [str(page)], "per_page": ["100"]} and page in (1, 2)
    if url.path == "/user/installations":
        rows = [] if mode == "uninstalled" else [installation(mode)]
        if mode == "pages" and page == 1:
            rows = [dict(installation("other-app"), id=100+i) for i in range(100)]
        return 200, {"installations": rows, "total_count": 101 if mode == "pages" else len(rows)}
    assert url.path == "/user/installations/81/repositories"
    if mode == "denied":
        return 404, {"message": "fixture"}
    rows = [] if mode == "unselected" else [repository(mode)]
    if mode in ("pages", "duplicate", "drift") and page == 1:
        rows = [dict(repository(""), id=100+i, name="item"+str(i), full_name="org/item"+str(i)) for i in range(100)]
    if mode == "duplicate" and page == 2:
        rows[0]["id"] = 100
    counts = {"pages": 101, "drift": 101 if page == 1 else 100, "duplicate": 101, "partial": 2, "too-many": 2001}
    return 200, {"repositories": rows, "total_count": counts.get(mode, len(rows))}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        try:
            assert self.headers["Host"] == "api.github.com"
            assert self.headers.get_all("User-Agent") == ["Aides"]
            assert self.headers.get_all("X-GitHub-Api-Version") == ["2026-03-10"]
            assert self.headers.get_all("Accept") == ["application/vnd.github+json"]
            assert self.headers["Authorization"] in ("Bearer fixture", "Bearer fixture-secret", "Bearer ghu_fixture-secret")
            mode = Path("scenario").read_text()
            data = Path("responses.json")
            key = self.command + " " + self.path
            if data.exists() and key in (rules := json.loads(data.read_text())):
                event(key)
                rule = rules[key]
                if self.command == "POST":
                    sent = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                    if "expected" in rule:
                        assert sent == rule["expected"]
                status, body = rule.get("status", 200), rule["body"]
            else:
                assert self.command == "GET"
                event(self.path)
                status, body = response(self.path, mode)
            raw = body if isinstance(body, bytes) else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Content-Type", "application/json; charset=utf-8")
            if status == 403:
                self.send_header("X-RateLimit-Remaining", "0")
            if status == 302:
                self.send_header("Location", "https://untrusted.invalid/")
            self.end_headers()
            self.wfile.write(raw)
        except Exception:
            event("invalid")
            self.send_error(400)

    do_POST = do_GET


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
