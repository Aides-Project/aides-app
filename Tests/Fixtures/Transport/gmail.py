"""Synthetic Gmail protocol peer. No real addresses, credentials or external traffic."""
import base64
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
subjectAltName = DNS:gmail.googleapis.com,DNS:oauth2.googleapis.com,DNS:openidconnect.googleapis.com,DNS:www.googleapis.com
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
import email
import email.policy


def message_id(row):
    data = base64.urlsafe_b64decode(row["raw"] + "===")
    return email.message_from_bytes(data)["Message-ID"]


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

    drafts = {}
    sent = {}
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
            pilot = pathlib.Path("pilot.json")
            if pilot.exists():
                expected = json.loads(pilot.read_text())
                assert params["client_id"] == [expected["client"]] and "client_secret" not in params
                if "code" in params:
                    assert params["redirect_uri"] == [expected["redirect"]]
                    digest = hashlib.sha256(params["code_verifier"][0].encode()).digest()
                    assert base64.urlsafe_b64encode(digest).rstrip(b"=").decode() == expected["challenge"]
            if scenario.startswith("agent-picker"):
                assert self.path == "/token" and set(params) == {
                    "client_id", "code", "code_verifier", "grant_type", "redirect_uri"
                }
                assert params["client_id"] == ["456-agent.apps.googleusercontent.com"]
                assert params["code"] == ["synthetic-code"] and len(params["code_verifier"][0]) >= 43
                assert params["grant_type"] == ["authorization_code"]
                assert params["redirect_uri"] == ["http://127.0.0.1:50123/oauth/googledriveagent-picker"]
                reply = dict(token_type="Bearer", expires_in=3600, access_token="temporary-agent-picker",
                             scope="https://www.googleapis.com/auth/drive.file")
                if scenario == "agent-picker-extra":
                    reply["scope"] += " openid"
                if scenario == "agent-picker-refresh":
                    reply["refresh_token"] = "unexpected"
                if scenario == "agent-picker-rejected":
                    return self.reply(dict(error="invalid_grant"), 400)
                return self.reply(reply)
            if scenario.startswith("drive"):
                clients = {"123-human.apps.googleusercontent.com": "googledrive",
                           "456-agent.apps.googleusercontent.com": "googledriveagent"}
                entry = clients[params["client_id"][0]]
                assert "client_secret" not in params
                if self.path == "/revoke":
                    assert params["token"] == [entry + "-refresh"]
                    pathlib.Path(entry + ".revoked").touch()
                    return self.reply({})
                assert self.path == "/token"
                if scenario == "drive-denied":
                    return self.reply(dict(error="invalid_grant"), 400)
                scope = "openid https://www.googleapis.com/auth/drive.file"
                if scenario == "drive-extra":
                    scope += " https://www.googleapis.com/auth/drive"
                if scenario == "drive-duplicate":
                    scope += " openid"
                reply = dict(token_type="Bearer", expires_in=3600, access_token="fixture", scope=scope)
                if scenario == "drive-missing":
                    del reply["scope"]
                if "code" in params:
                    assert "code_verifier" in params and params["code"] == [entry]
                    assert params["redirect_uri"] == ["http://127.0.0.1:50123/oauth/" + entry]
                    reply.update(refresh_token=entry + "-refresh", expires_in=30)
                else:
                    assert params["refresh_token"] == [entry + "-refresh"]
                    pathlib.Path(entry + ".refreshed").touch()
                return self.reply(reply)
            if not pilot.exists():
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
            if scenario == "short-consent":
                reply["refresh_token_expires_in"] = 120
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
            return self.reply(dict(sub="42" if scenario in ("account", "drive-other") else "1234567890",
                                   email="new@example.net" if scenario == "compose-identity" else "me@example.net",email_verified=True))
        if self.headers["Host"] == "www.googleapis.com":
            return self.drive(raw, scenario)
        assert self.headers["Host"] == "gmail.googleapis.com"
        url = urllib.parse.urlparse(self.path)
        assert url.path.startswith("/gmail/v1/users/me/")
        path = url.path[len("/gmail/v1/users/me/"):]
        query = urllib.parse.parse_qs(url.query)
        with open("calls","a") as log:
            print(self.command, path, file=log)
        if path == "labels":
            if scenario == "rate":
                return self.reply(dict(error=dict(errors=[dict(reason="userRateLimitExceeded")])), 403)
            if scenario == "forbidden":
                return self.reply(dict(error=dict(message="hidden-provider-message")), 403)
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
                return self.reply({})
            return self.reply(row)
        if path == "drafts" and self.command == "POST":
            obj = json.loads(raw)
            assert set(obj) == {"message"} and set(obj["message"]) == {"raw"}
            data = base64.urlsafe_b64decode(obj["message"]["raw"] + "===")
            letter = email.message_from_bytes(data,policy=email.policy.default)
            assert letter["Reply-To"] is None and letter["In-Reply-To"] == "<original@example.net>"
            assert letter["Bcc"] == "private@example.net" and letter["To"] == "reply@example.net"
            assert letter["From"] == "me@example.net" and letter["Subject"] == "Re: Agenda"
            assert letter.get_body().get_content() == "final body"
            files = list(letter.iter_attachments())
            assert len(files) == 1 and files[0].get_filename() == "Agenda.txt" and files[0].get_payload(decode=True) == b"safe bytes"
            tag = str(len(self.drafts)+1)
            row = dict(id="m"+tag,threadId="t"+tag,historyId="12",labelIds=["DRAFT"],raw=obj["message"]["raw"])
            self.drafts["d"+tag] = row
            return self.reply(dict(id="d"+tag,message=dict(id=row["id"])))
        if path == "drafts/send":
            obj = json.loads(raw)
            assert self.command == "POST" and set(obj)=={"id","message"}
            tag = obj["id"]
            row = self.drafts[tag]
            assert row and obj["message"] == {"raw":row["raw"]}
            if scenario == "compose-rejected":
                return self.reply(dict(error="invalid"),400)
            if scenario == "compose-unknown":
                self.close_connection = True
                return
            self.drafts[tag] = None
            sent = dict(row,id="s"+tag,labelIds=["SENT"])
            if scenario != "compose-unfiled":
                self.sent[sent["id"]] = sent
            if scenario == "compose-lost":
                self.close_connection = True
                return
            return self.reply(dict(id=sent["id"],labelIds=sent["labelIds"]))
        if path.startswith("drafts/"):
            tag = path.split("/")[1]
            row = self.drafts.get(tag)
            if not row:
                return self.reply({},404)
            if scenario in ["compose-body","compose-file"]:
                data = base64.urlsafe_b64decode(row["raw"] + "===")
                original = b"final body" if scenario == "compose-body" else b"safe bytes"
                swapped = data.replace(base64.b64encode(original),base64.b64encode(b"changed"))
                assert swapped != data
                row = dict(row,raw=base64.urlsafe_b64encode(swapped).decode())
            return self.reply(dict(id=tag,message=row))
        if path.startswith("messages/s"):
            row = self.sent.get(path.split("/")[1])
            if not row:
                return self.reply({},404)
            if query["format"] == ["raw"]:
                return self.reply(row)
            return self.reply(dict(id=row["id"],labelIds=row["labelIds"],payload=dict(headers=[
                dict(name="Message-ID",value=message_id(row)), dict(name="From",value="me@example.net")])))
        if path == "messages" and query["labelIds"] == ["SENT"]:
            ids = [dict(id=item["id"]) for item in self.sent.values()
                   if query["q"] == ["rfc822msgid:"+message_id(item)[1:-1]]]
            return self.reply(dict(messages=ids))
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
            full = self.message(True)
            payload = full["payload"]
            full["payload"] = dict(mimeType="multipart/mixed",headers=payload["headers"],body=dict(size=0),
                parts=[payload,dict(mimeType="application/octet-stream",headers=[],
                      filename="../evil.txt" if scenario=="unsafe" else "sample.txt",body=dict(size=10,attachmentId="att"))])
            if scenario == "compose-origin":
                full["historyId"] = "900"
            return self.reply(full)
        if path == "messages/abcdef/attachments/att":
            data = b"substitute" if scenario == "swapped" else b"attachment"
            return self.reply(dict(data=base64.urlsafe_b64encode(data).decode(),size=len(data)))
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

    uploads = {}

    def drive(self, raw, scenario):
        assert scenario.startswith("drive")
        url = urllib.parse.urlparse(self.path)
        params = urllib.parse.parse_qs(url.query)

        def item(key, name, mime, parent=None, data=None):
            info = dict(id=key, name=name, mimeType=mime, version="3", isAppAuthorized=True,
                        trashed=False, modifiedTime="2026-05-01T00:00:00.000Z",
                        capabilities=dict(canDownload=True, canAddChildren=True, canListChildren=True))
            if parent:
                info["parents"] = [parent]
            if data is not None:
                info["size"] = str(len(data))
            return info

        def content(data, mime="application/octet-stream"):
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        folder = item("Folder", "Reports", "application/vnd.google-apps.folder")
        doc = item("Doc", "Minutes", "application/vnd.google-apps.document", "Folder")
        doc["exportLinks"] = {"application/pdf":"https://ignored.invalid"}
        blob = item("Blob", "file.txt", "text/plain", "Folder", b"hello")
        if scenario == "drive-changed":
            blob["version"] = "4"
        if scenario == "drive-limited":
            return self.reply({}, 429)
        if scenario == "drive-private":
            return self.reply({}, 403)
        if url.path == "/drive/v3/files/Doc/export":
            assert params == {"mimeType":["application/pdf"]}
            return content(b"%PDF-copy", "application/pdf")
        assert params["supportsAllDrives"] == ["true"]
        if self.command == "POST":
            assert url.path == "/upload/drive/v3/files" and params["uploadType"] == ["multipart"]
            boundary = b"--" + self.headers["Content-Type"].split("boundary=")[1].encode()
            _, metadata, body, end = raw.split(boundary)
            assert end == b"--\r\n"
            fields = json.loads(metadata.split(b"\r\n\r\n")[1])
            data = body.split(b"\r\n\r\n", 1)[1][:-2]
            assert fields["parents"] == ["Folder"]
            assert set(fields) == {"name","parents","mimeType"}
            key = "Upload" + str(len(self.uploads))
            row = item(key, fields["name"], fields["mimeType"], "Folder", data)
            self.uploads[key] = (row,data)
            return self.reply(row)
        assert self.command == "GET"
        if url.path == "/drive/v3/files":
            if params["q"] == ["trashed = false"]:
                return self.reply(dict(files=[folder,blob]))
            assert params["q"] == ["'Folder' in parents and trashed = false"]
            return self.reply(dict(files=[blob,doc] + [pair[0] for pair in self.uploads.values()]))
        key = url.path.split("/")[-1]
        assert url.path == "/drive/v3/files/" + key
        if params.get("alt") == ["media"]:
            if key == "Blob":
                return content(b"hello")
            return content(self.uploads[key][1])
        if key in self.uploads:
            return self.reply(self.uploads[key][0])
        by_id = {row["id"]:row for row in (folder,blob,doc)}
        return self.reply(by_id[key]) if key in by_id else self.reply({},404)

    do_POST = do_GET = do_PATCH = do_DELETE = handle_call


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
