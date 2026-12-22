"""Synthetic Fastmail protocol peer. No real addresses, credentials or external traffic."""
import http.server
import urllib.parse
import json
import pathlib
import ssl
import subprocess

core = "urn:ietf:params:jmap:core"
mail = "urn:ietf:params:jmap:mail"
submission = "urn:ietf:params:jmap:submission"
api = "https://api.fastmail.com/jmap/"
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
subjectAltName = DNS:api.fastmail.com,DNS:www.fastmailusercontent.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=api.fastmail.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, status=200):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        assert self.path == "/jmap/session"
        assert self.headers["Authorization"] == "Bearer fixture"
        self.reply(dict(capabilities={core: {}, mail: {}, submission: {}},
                        primaryAccounts={mail: "A", submission: "A"},
                        accounts={"A": dict(isPersonal=True, isReadOnly=False,
                                            accountCapabilities={mail: {}, submission: {}})},
                        apiUrl=api+"api/", uploadUrl=api+"upload/{accountId}/",
                        downloadUrl=api+"download/{accountId}/{blobId}/{name}?type={type}"))

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        scenario = pathlib.Path("scenario").read_text()
        if self.path == "/oauth/register":
            assert not self.headers.get("Authorization")
            data = json.loads(raw)
            assert data["redirect_uris"] == ["http://127.0.0.1/oauth/fastmail"]
            assert data["token_endpoint_auth_method"] == "none"
            if scenario == "foreign":
                data["redirect_uris"] = ["https://bad.example"]
            data["client_id"] = "test"
            self.reply(data, 201)
            return
        if self.path.startswith("/oauth/"):
            form = urllib.parse.parse_qs(raw.decode(), strict_parsing=True)
            assert form["client_id"] == ["test"]
            if self.path == "/oauth/revoke":
                assert form["token"] == ["updated"]
                self.reply({})
                return
            assert self.path == "/oauth/refresh"
            refresh = form["grant_type"] == ["refresh_token"]
            if refresh:
                assert form["refresh_token"] == ["first"]
                with open("renewals", "a") as log:
                    log.write("1")
            else:
                assert form["code"] == ["approved"]
                assert form["redirect_uri"][0].endswith("/oauth/fastmail")
                assert len(form["code_verifier"][0]) >= 43
            scope = core + " " + mail
            if scenario == "extra":
                scope += " " + submission
            self.reply(dict(token_type="bearer", access_token="fixture", scope=scope,
                            expires_in=3600 if refresh else 45, refresh_token="updated" if refresh else "first"))
            return
        self.api(json.loads(raw), scenario)


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
