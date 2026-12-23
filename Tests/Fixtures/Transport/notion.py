"""Isolated synthetic API. The only listener is a loopback socket."""
import json
from urllib.parse import urlsplit, parse_qs
import http.server
import pathlib
import ssl
import subprocess


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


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
subjectAltName = DNS:api.notion.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=api.notion.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


def uid(n):
    return f"11111111-1111-4111-8111-{n:012d}"


workspace, page, database, source, other = map(uid, range(5))
version = "2026-01-01T00:00:00.000Z"
flag = pathlib.Path("case")


def rich(text):
    return [dict(type="text", text=dict(content=text, link=None), plain_text=text)]


def page_data(ident, parent, title):
    return dict(object="page", id=ident, parent=parent, last_edited_time=version,
                properties={"Name": dict(id="title", type="title", title=rich(title))})


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, data):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(raw)))
        if status == 429:
            self.send_header("Retry-After", "21")
        self.end_headers()
        self.wfile.write(raw)

    def request(self):
        case = flag.read_text() if flag.exists() else ""
        url = urlsplit(self.path)
        auth = self.headers["Authorization"]
        assert self.headers["Notion-Version"] == "2025-09-03"
        assert auth in ("Bearer synthetic", "Bearer second", "Bearer rotated")
        assert self.headers["Host"] == "api.notion.com"
        with open("calls", "a") as calls:
            print(self.command, url.path, file=calls)
        if url.path == "/v1/users/me":
            bot = dict(workspace_id=other if case == "tenant" or auth == "Bearer second" else workspace)
            return self.respond(200, dict(object="user", type="bot", bot=bot))
        if case in ("403", "404", "429"):
            return self.respond(int(case), {"message": "private"})
        if url.path == "/v1/pages/" + page:
            return self.respond(200, page_data(page, dict(type="page_id", page_id=uid(999)), "Same"))
        if url.path == "/v1/data_sources/" + source:
            name = "Renamed" if case == "rename" else "Done"
            props = {"Name": dict(id="title", type="title", name="Name"),
                     name: dict(id="done", type="checkbox", name=name),
                     "Notes": dict(id="abc%23", type="rich_text", name="Notes"),
                     "Hidden": dict(id="hidden", type="relation", name="Hidden")}
            return self.respond(200, dict(object="data_source", id=source, title=rich("Records"),
                last_edited_time=version, properties=props,
                parent=dict(type="database_id", database_id=other if case == "moved" else database)))
        return self.respond(403, {})

    do_POST = do_GET = do_PATCH = request


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
