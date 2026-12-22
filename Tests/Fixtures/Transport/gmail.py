"""Synthetic Gmail protocol peer. No real addresses, credentials or external traffic."""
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
subjectAltName = DNS:gmail.googleapis.com,DNS:oauth2.googleapis.com,DNS:openidconnect.googleapis.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=gmail.googleapis.com", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


import base64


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

    labels = [dict(id=i,name=i,type="system") for i in ("INBOX","SENT","TRASH")] + [
        dict(id="Label_1",name="Personal",type="user",messagesTotal=1,threadsTotal=1),
        dict(id="Label_2",name="Temp",type="user",messagesTotal=0,threadsTotal=0)]
    row = dict(id="abcdef",threadId="abc",historyId="1",internalDate="1767225660000",labelIds=["UNREAD","INBOX"])

    def message(self,full):
        html = b'<p>Safe message</p><script>bad()</script><img src="https://tracker.example/evil">'
        headers = dict(From="Alice <alice@example.net>",Subject="Agenda")
        if full:
            headers.update({"Reply-To":"reply@example.net","To":"me@example.net","Bcc":"hidden@example.net",
                            "Message-ID":"<original@example.net>"})
        payload = dict(headers=[dict(name=k,value=v) for k,v in headers.items()])
        if full:
            payload.update(mimeType="text/html",filename="",body=dict(size=len(html),data=base64.urlsafe_b64encode(html).decode()))
        return dict(self.row,payload=payload)

    def handle_call(self):
        scenario = pathlib.Path("scenario").read_text()
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers["Host"] == "oauth2.googleapis.com":
            assert self.headers.get("Authorization") is None and self.command == "POST"
            params = urllib.parse.parse_qs(raw.decode())
            assert params["client_id"] == ["123-fixture.apps.googleusercontent.com"]
            if self.path == "/revoke":
                assert params["token"] == ["initial"]
                return self.reply({})
            assert self.path == "/token"
            if scenario == "denied":
                return self.reply(dict(error="invalid_grant"), 400)
            reply = dict(token_type="Bearer", expires_in=3600, access_token="fixture")
            if "code" in params:
                assert "code_verifier" in params and "/oauth/gmail" in params["redirect_uri"][0]
                reply["refresh_token"] = "initial"
            reply["scope"] = "openid https://www.googleapis.com/auth/gmail.readonly"
            if scenario == "workspace":
                reply["scope"] = "openid https://www.googleapis.com/auth/gmail.modify"
                if params.get("code") == ["compose"]:
                    reply["scope"] += " email"
            if scenario == "extra":
                reply["scope"] += " https://www.googleapis.com/auth/gmail.send"
            return self.reply(reply)
        assert self.headers["Authorization"] == "Bearer fixture"
        if self.headers["Host"] == "openidconnect.googleapis.com":
            assert self.path == "/v1/userinfo" and self.command == "GET"
            return self.reply(dict(sub="42" if scenario == "account" else "1234567890",
                                   email="me@example.net",email_verified=True))
        assert self.headers["Host"] == "gmail.googleapis.com"
        url = urllib.parse.urlparse(self.path)
        assert url.path.startswith("/gmail/v1/users/me/")
        path = url.path[len("/gmail/v1/users/me/"):]
        query = urllib.parse.parse_qs(url.query)
        with open("calls","a") as log:
            print(self.command, path, file=log)
        if path == "labels":
            return self.reply(dict(labels=self.labels))
        if path == "labels/INBOX":
            return self.reply(dict(id="INBOX",messagesUnread=1))
        if path.startswith("labels/"):
            row = next(x for x in self.labels if x["id"] == path.split("/")[1])
            if self.command == "PATCH":
                row["name"] = json.loads(raw)["name"]
            if self.command == "DELETE":
                assert row["id"] == "Label_2"
                self.labels.remove(row)
                return self.reply(None,204)
            return self.reply(row)
        if path == "messages":
            assert query["labelIds"] == ["INBOX"]
            row = dict(id="abcdef",threadId="wrong" if scenario=="mismatch" else "abc")
            if scenario == "filtered":
                assert query["q"] == ['"Agenda" after:1767225600 before:1767312000 from:"Alice" is:unread']
                if "pageToken" not in query:
                    return self.reply(dict(messages=[row],nextPageToken="opaque"))
                assert query["pageToken"] == ["opaque"]
            return self.reply(dict(messages=[row]))
        if path == "messages/abcdef":
            if query["format"] == ["metadata"]:
                assert query["metadataHeaders"] == ["From","Subject"]
                return self.reply(self.message(False))
            assert query["format"] == ["full"]
            return self.reply(self.message(True))
        if path == "threads/abc":
            return self.reply(dict(id="abc",messages=[self.message(False)]))
        if path.startswith("messages/abcdef/"):
            assert self.command == "POST"
            labels = set(self.row["labelIds"])
            action = path.split("/")[-1]
            if action == "modify":
                obj = json.loads(raw)
                assert set(obj) == {"addLabelIds","removeLabelIds"}
                labels.update(obj["addLabelIds"])
                labels.difference_update(obj["removeLabelIds"])
            else:
                assert not raw and action in ["trash","untrash"]
                labels.discard("INBOX" if action == "trash" else "TRASH")
                labels.add("TRASH" if action == "trash" else "INBOX")
            self.row.update(historyId=str(int(self.row["historyId"])+1),labelIds=sorted(labels))
            return self.reply(self.row)
        if path == "profile":
            return self.reply(dict(historyId="23"))
        if path == "history":
            if scenario == "expired":
                assert query["startHistoryId"] == ["45"]
                return self.reply({},404)
            assert query["startHistoryId"] == ["23"]
            if "pageToken" not in query or scenario == "repeat":
                return self.reply(dict(nextPageToken="next",history=[dict(messages=[dict(id="a")])]))
            return self.reply(dict(historyId="45",history=[dict(messages=[dict(id="a"),dict(id="b")])]))
        return self.reply({},404)

    do_POST = do_GET = do_PATCH = do_DELETE = handle_call


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
