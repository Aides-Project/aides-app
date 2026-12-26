"""Isolated TLS Entra + Graph peer. Synthetic identities and ephemeral keys."""
import base64
import http.server
import json
from pathlib import Path
import ssl
import subprocess
import time
from urllib.parse import parse_qs, urlsplit


def openssl(*args, data=None):
    return subprocess.run(["/usr/bin/openssl", *args], check=True, input=data,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout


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
subjectAltName = DNS:graph.microsoft.com,DNS:login.microsoftonline.com
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=graph.microsoft.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")
issuer = "https://login.microsoftonline.com/{tenantid}/v2.0"
key = dict(kty="RSA", use="sig", kid="fixture", issuer=issuer,
           x5c=[base64.b64encode(Path("ca.der").read_bytes()).decode()])
clients = {
    "outlookcalendar": ("44444444-4444-4444-8444-444444444444", "Calendars.Read"),
    "mstodo": ("55555555-5555-4555-8555-555555555555", "Tasks.Read"),
    "onenote": ("66666666-6666-4666-8666-666666666666", "Notes.Read"),
}
tenants = {"personal": "9188040d-6c67-4c5b-b112-36a304b66dad",
           "school": "77777777-7777-4777-8777-777777777777",
           "work": "88888888-8888-4888-8888-888888888888"}


def token(client, tenant, failure):
    def encode(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=")

    now = int(time.time())
    claims = dict(iss=issuer.replace("{tenantid}", tenant), aud=client,
                  tid=tenant, ver="2.0", sub="pairwise", oid="object-A",
                  nbf=now-30, exp=now+3600, iat=now-30)
    if failure == "wrongAudience":
        claims["aud"] = tenants["school"]
    if failure == "wrongIssuer":
        claims["iss"] = "https://example.invalid/" + tenant + "/v2.0"
    if failure == "changedObject":
        claims["oid"] = "object-B"
    msg = b".".join(encode(json.dumps(v).encode()) for v in [dict(kid="fixture", alg="RS256"), claims])
    signature = openssl("dgst", "-sha256", "-sign", "ca.key", data=msg)
    return (msg + b"." + encode(signature)).decode()


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, status=200):
        raw = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.headers["Host"] == "login.microsoftonline.com":
            assert "Authorization" not in self.headers
            assert self.path == "/common/discovery/v2.0/keys"
            return self.reply(dict(keys=[key]))
        assert self.headers["Host"] == "graph.microsoft.com"
        assert self.headers["Authorization"] in ("Bearer synthetic", "Bearer renewed")
        url = urlsplit(self.path)
        assert url.path == "/v1.0/me" and parse_qs(url.query) == {"$select": ["id"]}
        return self.reply(dict(id="object-B" if Path("scenario").read_text().endswith("changedObject") else "object-A"))

    def do_POST(self):
        assert self.headers["Host"] == "login.microsoftonline.com"
        assert "Authorization" not in self.headers and self.path == "/common/oauth2/v2.0/token"
        product, kind, mode, failure = Path("scenario").read_text().split()
        params = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        client, read = clients[product]
        assert params["client_id"] == [client] and "client_secret" not in params
        scopes = ["User.Read", read]
        if mode == "write":
            scopes.append(read + "Write")
        refresh = "refresh_token" in params
        if refresh:
            assert params["grant_type"] == ["refresh_token"] and params["refresh_token"] == ["first"]
            assert params["scope"] == [" ".join(sorted(scopes + ["openid", "offline_access"]))]
        else:
            assert params["grant_type"] == ["authorization_code"] and params["code"] == ["approved"]
            assert len(params["code_verifier"][0]) == 64
            assert params["redirect_uri"] == ["http://127.0.0.1:53080/oauth/" + product]
        if failure == "revoked":
            return self.reply(dict(error="invalid_grant"), 400)
        if failure == "policy":
            return self.reply(dict(error="invalid_grant", error_codes=[53003], error_description="private"), 403)
        scopes = {"lost": ["User.Read"], "excess": scopes + ["Mail.Read"],
                  "wrongResource": ["User.Read", "https://example.invalid/" + read],
                  "duplicate": scopes + ["https://graph.microsoft.com/" + read],
                  "qualified": ["https://graph.microsoft.com/" + s for s in scopes]}.get(failure, scopes)
        jwt = token(client, tenants[kind], failure)
        reply = dict(token_type="Bearer", expires_in=3600, access_token="renewed" if refresh else "synthetic",
                     id_token=jwt + ("AA" if failure == "invalidSignature" else ""),
                     scope=" ".join(scopes), refresh_token="next" if refresh else "first")
        if failure == "missingRefresh":
            del reply["refresh_token"]
        if failure == "repeatedRefresh":
            reply["refresh_token"] = "first"
        return self.reply(reply)


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
