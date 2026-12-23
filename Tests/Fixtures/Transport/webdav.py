"""Isolated synthetic API. The only listener is a loopback socket."""
from urllib.parse import quote, unquote
import base64
import http.server
import pathlib
import ssl
import subprocess
import time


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
subjectAltName = DNS:origin.test,DNS:download.test
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=origin.test", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


root = "/remote.php/dav/files/test/Work%20Space/"
host = "origin.test:8443"
files = {"": None, "子目录": None, "子目录/图 100%.txt": b"example", "no-tag": b"old"}
tag = '"version-1"'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, body=b"", **headers):
        self.send_response(status)
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    @staticmethod
    def item(path):
        data = files[path]
        kind = "<d:collection/>" if data is None else ""
        size = len(data or b"")
        href = root + quote(path) + ("/" if path and data is None else "")
        etag = "" if path == "no-tag" else f"<d:getetag>{tag}</d:getetag>"
        if path == "子目录/图 100%.txt" and pathlib.Path("change-after-get").exists() and pathlib.Path("returned").exists():
            etag = '<d:getetag>"changed"</d:getetag>'
        if path == "fresh.txt" and pathlib.Path("changed").exists():
            etag = '<d:getetag>"changed"</d:getetag>'
        return f"""<d:response><d:href>{href}</d:href><d:propstat><d:prop>
        <d:resourcetype>{kind}</d:resourcetype>{etag}
        <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified>
        <d:getcontentlength>{size}</d:getcontentlength></d:prop>
        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"""

    def request(self):
        secondary = "/remote.php/dav/files/second/only/"
        if self.path == secondary and self.headers.get("Host") == host:
            secret = "rotated" if pathlib.Path("rotated").exists() else "other"
            expected = "Basic " + base64.b64encode(("second:" + secret).encode()).decode()
            if self.headers.get("Authorization") != expected or self.command != "PROPFIND":
                pathlib.Path("leak").touch()
                return self.respond(403)
            self.rfile.read(int(self.headers["Content-Length"]))
            body = self.item("").replace(root, secondary)
            return self.respond(207, ('<d:multistatus xmlns:d="DAV:">' + body + '</d:multistatus>').encode())
        if (self.headers.get("Host") != host or not self.path.startswith(root) or
                self.headers.get("Authorization") != "Basic dGVzdDpmaXh0dXJl"):
            pathlib.Path("leak").touch()
            return self.respond(403)
        path = unquote(self.path[len(root):])
        data = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with open("calls", "a") as f:
            f.write(self.command + " " + path + "\n")
        if self.command == "OPTIONS":
            return self.respond(200, Allow="GET, PUT, PROPFIND, MKCOL, MOVE, COPY, DELETE")
        if self.command == "PROPFIND":
            depth = self.headers.get("Depth")
            assert depth in ("0", "1") and b"getetag" in data
            if path == "redirect":
                return self.respond(302, Location="https://download.test/other")
            if path == "offline":
                return
            if path == "busy":
                return self.respond(429, **{"Retry-After": "17"})
            if path == "forbidden":
                return self.respond(403)
            if path == "malice":
                body = "<d:response><d:href>/forbidden</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>"
            elif path == "alias":
                body = self.item("").replace(root, root + "alias/").replace(
                    "<d:collection/>", "<d:collection/><d:redirectref/>")
            elif path == "paged":
                assert depth == "1"
                body = self.item("").replace(root, root + "paged/")
                body += "".join(self.item("no-tag").replace("no-tag", f"paged/report-{i:02d}") for i in range(55))
            elif path in files:
                body = self.item(path)
                if depth == "1":
                    body += "".join(self.item(key) for key in files if key and key.rpartition("/")[0] == path)
                    if path == "子目录" or pathlib.Path("partial").exists():
                        body += (f"<d:response><d:href>{root}{quote(path + '/' if path else '')}private</d:href>"
                                 "<d:status>HTTP/1.1 403 Forbidden</d:status></d:response>")
            else:
                return self.respond(404)
            return self.respond(207, ('<d:multistatus xmlns:d="DAV:">' + body + '</d:multistatus>').encode())
        if self.command == "HEAD":
            assert self.headers["If-Match"].startswith('"aides-')
            return self.respond(200 if pathlib.Path("ignores-condition").exists() else 412)
        if self.command == "GET":
            assert (path == "no-tag" and "If-Match" not in self.headers) or self.headers.get("If-Match") == tag
            if pathlib.Path("hold-get").exists():
                pathlib.Path("reading").touch()
                for _ in range(500):
                    if not pathlib.Path("hold-get").exists():
                        break
                    time.sleep(0.01)
            if pathlib.Path("redirect-get").exists():
                return self.respond(307, Location="https://download.test/other")
            if pathlib.Path("change-after-get").exists():
                pathlib.Path("returned").touch()
            return self.respond(200, files[path], **({} if path == "no-tag" else {"ETag": tag}))
        if self.command == "PUT":
            if path in files:
                assert self.headers.get("If-Match") == tag
            else:
                assert self.headers.get("If-None-Match") == "*"
            if path in ("race.bin", "race.txt"):
                return self.respond(412)
            status = 204 if path in files else 201
            files[path] = data
            if path in ("lost.bin", "lost.txt"):
                return
            if path in ("different.bin", "different.txt"):
                files[path] = b"corrupted"
            return self.respond(status)
        if self.command in ("MOVE", "COPY"):
            destination = self.headers.get("Destination", "")
            prefix = "https://" + host + root
            if not destination.startswith(prefix):
                pathlib.Path("leak").touch()
                return self.respond(403)
            target = unquote(destination[len(prefix):])
            assert self.headers["Overwrite"] == "F" and self.headers["If-Match"] == tag
            if target in files or target == "conflict.bin":
                return self.respond(412)
            if target == "unknown.bin":
                body = (f'<d:multistatus xmlns:d="DAV:"><d:response><d:href>{root}unknown.bin</d:href>'
                        '<d:status>HTTP/1.1 403 Forbidden</d:status></d:response></d:multistatus>')
                return self.respond(207, body.encode())
            files[target] = files[path]
            if self.command == "MOVE":
                del files[path]
            return self.respond(201)
        if self.command == "MKCOL":
            assert self.headers["If-None-Match"] == "*"
            if path in files:
                return self.respond(412)
            files[path] = None
            return self.respond(201)
        return self.respond(405)

    do_HEAD = do_GET = do_PUT = do_OPTIONS = do_PROPFIND = do_MKCOL = do_COPY = do_MOVE = request


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_address[1], flush=True)
    server.serve_forever()
