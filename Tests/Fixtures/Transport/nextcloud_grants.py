"""Isolated synthetic API. The only listener is a loopback socket."""
import base64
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


import json

base = "https://origin.test:8443/cloud"
dav = "/cloud/remote.php/dav/"
principal = dav + "principals/users/id1/"
books = dav + "addressbooks/users/id1/"
calendars = dav + "calendars/id1/"
login = "alias@example.test"

# Host owns a fresh app password per product. The fourth prompt deliberately
# returns the files password. The fifth proves a different OCS subject.
issued = ["files", "calendar", "contacts", "files", "other", "renewed"]
attempt = 0
polled = set()
deleted = set()


def password(key):
    return "fixture-grant-" + key


def authorization(key):
    return "Basic " + base64.b64encode((login + ":" + password(key)).encode()).decode()


def row(path, fields):
    return (f"<d:response><d:href>{path}</d:href><d:propstat><d:prop>{fields}</d:prop>"
            "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")


class Grants(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data):
        body = data.encode() if isinstance(data, str) else json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def execute(self):
        global attempt
        assert self.headers["Host"] == "origin.test:8443"
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        auth = self.headers.get("Authorization")
        if self.command == "POST":
            assert auth is None
            if self.path == "/cloud/index.php/login/v2":
                attempt += 1
                assert not data and attempt <= len(issued)
                return self.reply(200, dict(login=base + f"/login/v2/flow/synthetic-browser-{attempt}",
                                            poll=dict(endpoint=base + "/login/v2/poll", token=f"synthetic-private-{attempt}")))
            assert self.path == "/cloud/login/v2/poll" and data == f"token=synthetic-private-{attempt}".encode()
            assert attempt not in polled
            polled.add(attempt)
            return self.reply(200, dict(loginName=login, appPassword=password(issued[attempt - 1]), server=base))
        key = next(k for k in issued if authorization(k) == auth)
        if self.command == "GET":
            assert self.path == "/cloud/ocs/v1.php/cloud/user" and key == issued[attempt - 1]
            uid = "id2" if key == "other" else "id1"
            return self.reply(200, dict(ocs=dict(meta=dict(status="ok", statuscode=100), data=dict(id=uid))))
        if self.command == "DELETE":
            assert self.path == "/cloud/ocs/v2.php/core/apppassword" and key not in deleted
            assert self.headers["OCS-APIRequest"] == "true"
            deleted.add(key)
            pathlib.Path("withdrawals").write_text(",".join(sorted(deleted)))
            if key == "calendar":
                return self.reply(403, {})
            return self.reply(200, dict(ocs=dict(meta=dict(status="ok", statuscode=200), data=[])))
        assert self.command == "PROPFIND" and key not in deleted
        assert key in ("contacts", "calendar", "renewed", "files")
        privilege = ("<d:current-user-privilege-set><d:privilege><d:all/></d:privilege>"
                     "</d:current-user-privilege-set>")
        cards = key == "contacts"
        kind = "a:addressbook" if cards else "c:calendar"
        home = books if cards else calendars
        if key == "files":
            assert self.path == dav + "files/id1/"
            folder = "<d:resourcetype><d:collection/></d:resourcetype>" + privilege
            rows = row(self.path, folder) + row(self.path + "Projects/", folder)
        elif self.path == dav:
            rows = row(dav, f"<d:current-user-principal><d:href>{principal}</d:href></d:current-user-principal>")
        elif self.path == principal:
            rows = row(principal, f"<{kind}-home-set><d:href>{home}</d:href></{kind}-home-set>")
        else:
            assert self.path == home and self.headers["Depth"] == "1"
            rows = row(home, "<d:resourcetype><d:collection/></d:resourcetype>")
            names = ["private", "SYSTEM", "system-addressbook", "z-server-generated--system"] if cards else ["personal"]
            for name in names:
                rows += row(home + name + "/", f"<d:resourcetype><d:collection/><{kind}/></d:resourcetype>"
                            + f"<d:displayname>{name}</d:displayname>" + privilege)
        return self.reply(207, '<d:multistatus xmlns:d="DAV:" xmlns:a="urn:ietf:params:xml:ns:carddav" '
                          'xmlns:c="urn:ietf:params:xml:ns:caldav">' + rows + '</d:multistatus>')

    do_GET = do_POST = do_PROPFIND = do_DELETE = execute


with http.server.HTTPServer(("127.0.0.1", 0), Grants) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
