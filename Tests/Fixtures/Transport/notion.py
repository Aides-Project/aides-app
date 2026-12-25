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


def block(ident, typ, text, parent=page, children=False):
    key = "page_id" if parent == page else "block_id"
    return dict(object="block", id=ident, type=typ, last_edited_time=version,
                parent={"type": key, key: parent}, has_children=children,
                **{typ: dict(rich_text=rich(text))})


def records(ident):
    record = page_data(ident, dict(type="data_source_id", data_source_id=source, database_id=database), "Same")
    record["properties"]["Done"] = dict(id="done", type="checkbox", checkbox=False)
    record["properties"]["Notes"] = dict(id="abc%23", type="rich_text", rich_text=rich("Alpha"))
    return record


def listing(items, cursor=None):
    return dict(object="list", results=items, has_more=cursor is not None, next_cursor=cursor)


blocks = {
    uid(5): block(uid(5), "toggle", "Root", children=True),
    uid(6): block(uid(6), "paragraph", "Nested", uid(5)),
    uid(7): block(uid(7), "to_do", "Child", uid(5)),
    uid(8): block(uid(8), "paragraph", "Bold"),
}
blocks[uid(7)]["to_do"]["checked"] = True
blocks[uid(8)]["paragraph"]["rich_text"][0]["annotations"] = dict(bold=True)
pages = {uid(9): records(uid(9)), uid(10): records(uid(10))}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, data):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(raw)))
        if status == 429:
            self.send_header("Retry-After", "1")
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
            if case != "no-owner":
                bot["owner"] = dict(type="user", user={}) if case == "personal" else dict(type="workspace", workspace=True)
            return self.respond(200, dict(object="user", type="bot", bot=bot))
        if case in ("403", "404", "429"):
            return self.respond(int(case), {"message": "private"})
        if url.path == "/v1/pages" and self.command == "POST":
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            parent = body["parent"]
            assert set(body) == {"properties", "parent"}
            assert list(body["properties"]) == ["title"]
            name = body["properties"]["title"]["title"][0]["text"]["content"]
            if parent["type"] == "page_id":
                assert parent["page_id"] == page
            else:
                assert parent["data_source_id"] == source
                parent["database_id"] = database
            ident = uid(500 + len(pages))
            pages[ident] = page_data(ident, parent, name)
            return self.respond(200, pages[ident])
        if url.path.startswith("/v1/pages/") and url.path.split("/")[-1] in pages:
            ident = url.path.split("/")[-1]
            item = pages[ident]
            if case == "moved-record":
                return self.respond(200, page_data(ident, dict(type="page_id", page_id=page), "Private"))
            if self.command == "PATCH":
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                assert set(body) == {"properties"} and len(body["properties"]) == 1
                key, data = next(iter(body["properties"].items()))
                name, typ = {"done": ("Done", "checkbox"), "abc%23": ("Notes", "rich_text"),
                             "title": ("Name", "title")}[key]
                assert set(data) == {typ}
                item["properties"][name][typ] = data[typ]
            return self.respond(200, item)
        if url.path == "/v1/blocks/" + page + "/children" and self.command == "PATCH":
            if case == "reject-append":
                return self.respond(403, {})
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert list(body) == ["children"] and len(body["children"]) == 1
            child = body["children"][0]
            typ = child["type"]
            ident = uid(600 + len(blocks))
            appended = block(ident, typ, child[typ]["rich_text"][0]["text"]["content"])
            if typ == "to_do":
                assert child[typ]["checked"] is False
                appended[typ]["checked"] = False
            blocks[ident] = appended
            if case == "lost":
                self.close_connection = True
                return
            return self.respond(200, listing([appended]))
        if url.path.startswith("/v1/blocks/") and url.path.split("/")[-1] in blocks:
            ident = url.path.split("/")[-1]
            item = blocks[ident]
            if case == "concurrent":
                return self.respond(200, dict(item, last_edited_time="2026-01-01T00:01:00.000Z"))
            if self.command == "PATCH":
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                typ = item["type"]
                assert list(body) == [typ] and list(body[typ]) == ["rich_text"]
                item[typ]["rich_text"] = body[typ]["rich_text"]
            return self.respond(200, item)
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
        if url.path.endswith("/children") and self.command == "GET":
            parent = url.path.split("/")[3]
            params = parse_qs(url.query)
            assert params["page_size"] == ["50"]
            cursor = params.get("start_cursor")
            if parent == page:
                return self.respond(200, listing([
                    blocks[uid(5)], block(uid(12), "child_page", "Private", children=True),
                    block(uid(13), "child_database", "Private", children=True),
                    block(uid(14), "synced_block", "Private", children=True), blocks[uid(8)],
                    block(uid(15), "future_block", "Private", children=True)] +
                    [item for key, item in blocks.items() if key >= uid(600)]))
            assert parent == uid(5)
            if cursor:
                assert cursor == ["child-more"]
                if case == "partial":
                    return self.respond(429, {})
                return self.respond(200, listing([blocks[uid(7)]]))
            return self.respond(200, listing([blocks[uid(6)]], "child-more"))
        if url.path == "/v1/data_sources/" + source + "/query":
            assert self.command == "POST"
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert body["page_size"] == 20
            assert body["sorts"] == [dict(timestamp="last_edited_time", direction="descending")]
            if "filter" in body:
                assert body["filter"] in (dict(property="done", checkbox=dict(equals=False)),
                                          dict(property="abc%23", rich_text=dict(contains="Al")))
            if "start_cursor" in body:
                assert body["start_cursor"] == "synthetic-secret-cursor"
                return self.respond(200, listing([pages[uid(9 if case == "repeat" else 10)]]))
            if case == "foreign":
                return self.respond(200, listing([page_data(uid(88), dict(type="page_id", page_id=page), "Private")]))
            return self.respond(200, listing([pages[uid(9)]], "synthetic-secret-cursor"))
        return self.respond(403, {})

    do_POST = do_GET = do_PATCH = request


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
