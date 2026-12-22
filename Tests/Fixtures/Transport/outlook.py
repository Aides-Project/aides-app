"""Synthetic Graph protocol peer. No real addresses, credentials or external traffic."""
import http.server
import urllib.parse
import json
import pathlib
import ssl
import subprocess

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
subjectAltName = DNS:graph.microsoft.com,DNS:login.microsoftonline.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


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


import time
import base64

login = "https://login.microsoftonline.com"
client = "11111111-1111-4111-8111-111111111111"
org = "22222222-2222-4222-8222-222222222222"
personal = "9188040d-6c67-4c5b-b112-36a304b66dad"
issuer = login + "/{tenantid}/v2.0"
key = dict(kty="RSA", use="sig", kid="one", issuer=issuer,
           x5c=[base64.b64encode(pathlib.Path("ca.der").read_bytes()).decode()])


def token(tenant):
    def enc(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=")
    payload = dict(iss=issuer.replace("{tenantid}", tenant), aud=client, tid=tenant, ver="2.0",
                   sub="test", nbf=int(time.time()) - 120, exp=int(time.time()) + 3600)
    msg = b".".join(enc(json.dumps(v).encode()) for v in [dict(kid="one", alg="RS256"), payload])
    sig = subprocess.check_output(["/usr/bin/openssl", "dgst", "-sha256", "-sign", "ca.key"], input=msg)
    return (msg + b"." + enc(sig)).decode()


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, status=200):
        data = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_call(self):
        scenario = pathlib.Path("scenario").read_text()
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers["Host"] == "login.microsoftonline.com":
            assert self.headers.get("Authorization") is None
            if self.path == "/common/discovery/v2.0/keys":
                return self.reply(dict(keys=[key]))
            assert self.path == "/common/oauth2/v2.0/token" and self.command == "POST"
            params = urllib.parse.parse_qs(raw.decode())
            assert params["client_id"] == [client] and "client_secret" not in params
            if scenario == "tenantdeny":
                return self.reply(dict(error="invalid_grant"), 400)
            if "code" in params:
                assert "code_verifier" in params and "/oauth/outlook" in params["redirect_uri"][0]
            jwt = token(personal if scenario == "personal" else org)
            scopes = "openid User.Read Mail.ReadBasic"
            if scenario == "extra":
                scopes += " Mail.Send"
            if scenario == "workspace":
                scopes = "openid User.Read Mail.ReadWrite Mail.Send" if params.get("code") == ["compose"] else "openid User.Read Mail.ReadWrite"
            return self.reply(dict(token_type="Bearer", expires_in=3600, access_token="fixture",
                                   id_token=jwt + ("AA" if scenario == "bad" else ""),
                                   scope=scopes, refresh_token="updated" if "refresh_token" in params else "initial"))
        assert self.headers["Host"] == "graph.microsoft.com"
        assert self.headers["Authorization"] == "Bearer fixture"
        assert 'IdType="ImmutableId"' in self.headers["Prefer"]
        url = urllib.parse.urlparse(self.path)
        if url.path == "/v1.0/me":
            return self.reply(dict(id="Other" if scenario == "account" else "A", mail="me@example.net"))
        return self.graph(url, raw, scenario)

    boxes = ["Inbox", "Archive", "Trash", "Work", "Drafts", "Sent"]
    item = dict(id="unique", changeKey="0", parentFolderId="Inbox", isDraft=False,
                subject="Agenda", conversationId="thread", receivedDateTime="2026-01-01T12:00:00Z",
                isRead=False, flag=dict(flagStatus="notFlagged"),
                body=dict(contentType="html", content='<script>bad()</script><p>Safe message</p><img src="https://tracker.example/p">'),
                replyTo=[dict(emailAddress=dict(address="reply@example.net"))], toRecipients=[], ccRecipients=[],
                **{"from": dict(emailAddress=dict(address="alice@example.net"))})

    def graph(self, url, raw, scenario):
        path = urllib.parse.unquote(url.path).split("/")[3:]
        query = urllib.parse.parse_qs(url.query)

        def box(name):
            return dict(id=name,displayName=name,childFolderCount=0,isHidden=False,
                        unreadItemCount=7 if scenario == "expired" else 3)

        def selected(row):
            return {k: row[k] for k in query["$select"][0].split(",") if k in row}

        with open("calls", "a") as log:
            log.write(self.command + " " + "/".join(path) + "\n")

        if path == ["mailFolders"]:
            return self.reply(dict(value=[box(name) for name in self.boxes]))
        if len(path) == 2 and path[0] == "mailFolders":
            name = dict(inbox="Inbox",archive="Archive",deleteditems="Trash",drafts="Drafts",sentitems="Sent")[path[1]]
            return self.reply(selected(box(name)))
        if path[-1] == "delta":
            folder = path[1]
            root = "https://graph.microsoft.com" + url.path
            row = dict(id="unique",parentFolderId=folder,isRead=False)
            if "$deltatoken" in query:
                assert url.query == "$deltatoken=" + folder + "%2Bt"
                if scenario == "expired" and folder == "Work":
                    return self.reply({}, 410)
                if scenario == "broken" and folder == "Work":
                    return self.reply({"value":[],"@odata.nextLink":"https://bad.example/?$skiptoken=bad"})
                return self.reply({"value":[{"id":"unique","@removed":{"reason":"deleted"}},row,row],
                                   "@odata.deltaLink":root + "?$deltatoken=" + folder + "%2Bt"})
            if "$skiptoken" in query:
                assert url.query == "$skiptoken=" + folder + "%2Bz%3D"
                return self.reply({"value":[row],"@odata.deltaLink":root + "?$deltatoken=" + folder + "%2Bt"})
            return self.reply({"value":[],"@odata.nextLink":root + "?$skiptoken=" + folder + "%2Bz%3D"})

        if path[-1] == "messages" and self.command == "GET":
            assert "body" not in query["$select"][0]
            result = dict(value=[selected(self.item)])
            if scenario == "filtered" and "$skip" not in query:
                assert "contains(subject,'Agenda')" in query["$filter"][0]
                result["@odata.nextLink"] = "https://graph.microsoft.com" + self.path + "&$skip=50"
            if scenario == "badnext":
                result["@odata.nextLink"] = "https://graph.microsoft.com" + url.path + "?$select=body&$skip=50"
            return self.reply(result)
        if path[:2] == ["messages","unique"] and len(path) <= 3 and path[-1] in ["unique","move"]:
            if self.command == "GET":
                return self.reply(selected(self.item))
            args = json.loads(raw)
            if self.command == "PATCH":
                assert set(args) == {"flag"} or set(args) == {"isRead"}
                self.item.update(args)
            else:
                assert path[-1] == "move" and set(args) == {"destinationId"}
                self.item["parentFolderId"] = args["destinationId"]
            self.item["changeKey"] = str(int(self.item["changeKey"])+1)
            return self.reply(self.item,201 if self.command == "POST" else 200)
        return self.reply({},404)

    do_POST = do_GET = do_PATCH = handle_call


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
