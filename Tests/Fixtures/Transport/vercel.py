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
subjectAltName = DNS:api.vercel.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
            "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=api.vercel.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, data, status=200):
        raw = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(raw)))
        if status == 429:
            self.send_header("Retry-After", "17")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        url = urlsplit(self.path)
        with open("calls", "a") as f:
            print(self.command, url.path, file=f)
        assert self.command == "GET"
        assert self.headers["Host"] == "api.vercel.com"
        query = parse_qs(url.query)
        account = {"Bearer fixture": "team_alpha", "Bearer beta": "team_beta",
                   "Bearer personal": "userABC"}[self.headers["Authorization"]]
        if account.startswith("team_"):
            assert query.pop("teamId") == [account]
        else:
            assert "teamId" not in query
        project = "prj_Example"
        mode = pathlib.Path("mode").read_text() if pathlib.Path("mode").exists() else ""
        if url.path == "/v9/projects/" + project:
            assert not query
            if mode in ("403", "429"):
                return self.respond({"message": "never-raw"}, int(mode))
            if mode == "redirect":
                self.send_response(302)
                self.send_header("Location", "https://example.invalid/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            return self.respond(dict(id="prj_Wrong" if mode == "otherProject" else project,
                                     accountId="team_other" if mode == "otherTeam" else account,
                                     name="sample", env=[{"key":"PRIVATE", "value":"never-raw"}]))
        if url.path == "/v9/projects/" + project + "/domains":
            assert query["limit"] == ["20"] and query["order"] == ["DESC"]
            page = int(query["until"][0])
            data = dict(name=account.split("_")[-1].lower()+".test", verified=True,
                        projectId="prj_Other" if mode == "badDomain" else project)
            return self.respond(dict(domains=[data] if page > 100 else [],
                                     pagination=dict(next=100 if page > 100 else None)))
        return self.respond({}, 403)

    do_POST = do_PUT = do_DELETE = do_PATCH = do_GET


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
