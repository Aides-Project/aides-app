"""Synthetic Graph protocol peer. No real addresses, credentials or external traffic."""
import hashlib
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


def token(tenant, scenario):
    def enc(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=")
    payload = dict(iss=issuer.replace("{tenantid}", tenant), aud=client, tid=tenant, ver="2.0",
                   sub="test", nbf=int(time.time()) - 120, exp=int(time.time()) + 3600,
                   iat=int(time.time()) - 30, azp=client)
    payload.update({
        "future": dict(iat=int(time.time()) + 3600),
        "expiredID": dict(exp=int(time.time()) - 1),
        "issuer": dict(iss=issuer.replace("{tenantid}", personal)),
        "client": dict(azp=org),
        "audience": dict(aud=org),
        "tenant": dict(tid="common"),
        "object": dict(oid="other"),
        "objectOK": dict(oid="A"),
        "invalidHash": dict(at_hash="different"),
        "bound": dict(at_hash=enc(hashlib.sha256(b"fixture").digest()[:16]).decode()),
    }.get(scenario, {}))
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
                if scenario == "wrongKeyTenant":
                    return self.reply(dict(keys=[dict(key, issuer=issuer.replace("{tenantid}", personal))]))
                if scenario == "ambiguousKey":
                    return self.reply(dict(keys=[key, key]))
                if scenario == "wrongAlgorithm":
                    return self.reply(dict(keys=[dict(key, alg="RS512")]))
                return self.reply(dict(keys=[key]))
            assert self.path == "/common/oauth2/v2.0/token" and self.command == "POST"
            params = urllib.parse.parse_qs(raw.decode())
            assert params["client_id"] == [client] and "client_secret" not in params
            if scenario == "policy":
                return self.reply(dict(error="invalid_grant", error_codes=[53003], error_description="private"), 400)
            if scenario == "tenantdeny":
                return self.reply(dict(error="invalid_grant"), 400)
            if "code" in params:
                assert "code_verifier" in params and "/oauth/outlook" in params["redirect_uri"][0]
            else:
                assert params["grant_type"] == ["refresh_token"]
                assert params["scope"] == ["Mail.ReadBasic User.Read offline_access openid"]
            jwt = token(personal if scenario == "personal" else org, scenario)
            scopes = {
                "lost": "openid User.Read",
                "duplicate": "openid User.Read Mail.ReadBasic https://graph.microsoft.com/Mail.ReadBasic",
                "qualified": "https://graph.microsoft.com/User.Read https://graph.microsoft.com/Mail.ReadBasic",
                "otherGraph": "User.Read Files.Read",
                "writeOnly": "User.Read Mail.ReadWrite",
                "wrongResource": "openid User.Read https://example.net/Mail.ReadBasic",
                "body": "User.Read Mail.Read",
                "send": "User.Read Mail.ReadWrite Mail.Send",
            }.get(scenario, "openid User.Read Mail.ReadBasic")
            if scenario == "extra":
                scopes += " Mail.Send"
            if scenario == "workspace":
                scopes = "openid User.Read Mail.ReadWrite Mail.Send" if params.get("code") == ["compose"] else "openid User.Read Mail.ReadWrite"
            expiry = 50 if scenario == "shortGrant" else 3600
            return self.reply(dict(token_type="Bearer", expires_in=expiry, access_token="fixture",
                                   id_token=jwt + ("AA" if scenario == "bad" else ""),
                                   scope=scopes, refresh_token="updated" if "refresh_token" in params else "initial"))
        assert self.headers["Host"] == "graph.microsoft.com"
        assert self.headers["Authorization"] == "Bearer fixture"
        assert 'IdType="ImmutableId"' in self.headers["Prefer"]
        url = urllib.parse.urlparse(self.path)
        if url.path == "/v1.0/me":
            return self.reply(dict(id="Other" if scenario == "account" else "A", mail="other@example.net" if scenario == "compose-identity" else "me@example.net"))
        return self.graph(url, raw, scenario)

    drafts = {}
    boxes = ["Inbox", "Archive", "Trash", "Work", "Drafts", "Sent"]
    item = dict(id="unique", changeKey="0", parentFolderId="Inbox", isDraft=False,
                subject="Agenda", conversationId="thread", receivedDateTime="2026-01-01T12:00:00Z",
                isRead=False, flag=dict(flagStatus="notFlagged"),
                body=dict(contentType="html", content='<script>bad()</script><p>Safe message</p><img src="https://tracker.example/p">'),
                replyTo=[dict(emailAddress=dict(address="reply@example.net"))], toRecipients=[], ccRecipients=[],
                **{"from": dict(emailAddress=dict(address="alice@example.net"))})

    def graph(self, url, raw, scenario):
        path = urllib.parse.unquote(url.path).split("/")[3:]
        legacy = path[0].startswith("mailfolders('")
        if legacy:
            path = ["mailFolders", path[0].split("'")[1]] + path[1:]
        query = urllib.parse.parse_qs(url.query)

        def box(name):
            return dict(id=name,displayName=name,childFolderCount=0,isHidden=False,
                        unreadItemCount=7 if scenario == "expired" else 3)

        def selected(row):
            return {k: row[k] for k in query["$select"][0].split(",") if k in row}

        with open("calls", "a") as log:
            log.write(self.command + " " + "/".join(path) + "\n")

        if scenario == "agent":
            self.item["subject"] = "Agenda m0"
        if path == ["mailFolders"]:
            return self.reply(dict(value=[box(name) for name in self.boxes]))
        if len(path) == 2 and path[0] == "mailFolders":
            name = dict(inbox="Inbox",archive="Archive",deleteditems="Trash",drafts="Drafts",sentitems="Sent")[path[1]]
            return self.reply(selected(box(name)))
        if path[-1] == "delta":
            folder = path[1]
            root = "https://graph.microsoft.com" + url.path
            if folder == "Archive":
                root = "https://graph.microsoft.com/v1.0/me/mailfolders('Archive')/messages/delta"
                if "$skiptoken" in query or "$deltatoken" in query:
                    assert legacy
            if scenario == "swapped" and folder == "Work":
                return self.reply({"value":[],"@odata.deltaLink":root.replace("/Work/","/Inbox/") + "?$deltatoken=other"})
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

        if path == ["messages","unique","attachments"]:
            data = base64.b64encode(b"replaced" if scenario == "swapped" else b"attachment").decode()
            name = "../evil" if scenario == "unsafe" else "sample.txt"
            return self.reply(dict(value=[{"@odata.type":"#microsoft.graph.fileAttachment","id":"attachment1",
                                           "name":name,"contentBytes":data,"isInline":False}]))
        if path == ["messages"] and self.command == "POST":
            item = json.loads(raw)
            item.update(id="draft" + str(len(self.drafts)), isDraft=True, changeKey="draft",
                        parentFolderId="Drafts",hasAttachments=bool(item.get("attachments")))
            for index, file in enumerate(item.get("attachments", [])):
                file.update(id="file" + str(index),isInline=False)
            self.drafts[item["id"]] = item
            return self.reply(item,201)
        if len(path) >= 2 and path[0] == "messages" and path[1] in self.drafts:
            row = self.drafts[path[1]]
            if path[-1] == "send":
                assert self.command == "POST" and not raw
                assert row["bccRecipients"][0]["emailAddress"]["address"] == "private@example.net"
                assert row["toRecipients"][0]["emailAddress"]["address"] == "reply@example.net"
                assert row["isDraft"]
                if scenario == "compose-rejected":
                    return self.reply({},403)
                if scenario == "compose-unknown":
                    return
                if scenario != "compose-unfiled":
                    row.update(parentFolderId="Sent",isDraft=False,changeKey="sent",
                               sentDateTime="2026-01-01T12:00:00Z",internetMessageId="<synthetic@example.net>")
                if scenario == "compose-lost":
                    return
                return self.reply(None,202)
            if path[-1] == "attachments":
                parts = row["attachments"]
                if scenario == "compose-file":
                    parts = [dict(parts[0],contentBytes="c3dhcA==")]
                return self.reply(dict(value=parts))
            result = selected(row)
            # Graph defaults to HTML, even for drafts submitted as text.
            if "body" in result and ('outlook.body-content-type="text"' not in self.headers["Prefer"]
                                     or scenario == "compose-html"):
                result.update(body=dict(content="<p>final body</p>",contentType="HTML"))
            if scenario == "compose-body" and "body" in result:
                result.update(body=dict(content="changed",contentType="Text"))
            return self.reply(result)
        if path[-1] == "messages" and self.command == "GET":
            assert "body" not in query["$select"][0]
            if query["$select"] == ["id,parentFolderId,flag,isRead,receivedDateTime"]:
                assert path == ["mailFolders", "Inbox", "messages"]
                assert query["$top"] == ["50"] and query["$orderby"] == ["receivedDateTime desc"]
                return self.reply(dict(value=[selected(dict(self.item,id="stat"+str(n),isRead=bool(n),
                    flag=dict(flagStatus="flagged"),receivedDateTime="2024-01-01T00:00:00Z")) for n in range(2)]))
            result = dict(value=[selected(self.item)])
            if scenario == "filtered" and "$skip" not in query:
                assert "contains(subject,'Agenda')" in query["$filter"][0]
                result["@odata.nextLink"] = "https://graph.microsoft.com" + self.path + "&$skip=50"
            if scenario == "badnext":
                result["@odata.nextLink"] = "https://graph.microsoft.com" + url.path + "?$select=body&$skip=50"
            return self.reply(result)
        if path[:2] == ["messages","unique"] and len(path) <= 3 and path[-1] in ["unique","move"]:
            if self.command == "GET":
                return self.reply(selected(dict(self.item,changeKey="new") if scenario == "compose-origin" else self.item))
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
