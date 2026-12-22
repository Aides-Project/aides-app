"""Synthetic Fastmail protocol peer. No real addresses, credentials or external traffic."""
import base64
import http.server
import json
import pathlib
import ssl
import subprocess

blob = "urn:ietf:params:jmap:blob"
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

    def mode(self):
        assert self.headers["Authorization"] == "Bearer fixture"
        with open("hits", "a") as log:
            log.write(self.command + " " + self.path + "\n")
        return pathlib.Path("scenario").read_text()

    def do_GET(self):
        mode = self.mode()
        assert self.headers["Host"] == "api.fastmail.com"
        if self.path.startswith("/jmap/download/A/blob/attachment.bin?type="):
            self.send_response(200)
            self.send_header("Content-Length", "4")
            self.end_headers()
            self.wfile.write(b"test")
            return
        assert self.path == "/jmap/session"
        doc = dict(capabilities={core: {}, mail: {}, submission: {}},
                   primaryAccounts={mail: "A", submission: "A"},
                   accounts={"A": dict(isPersonal=True, isReadOnly=mode == "readonly",
                                       accountCapabilities={mail: {}, submission: {}})},
                   apiUrl=api+"api/", uploadUrl=api+"upload/{accountId}/",
                   downloadUrl=api+"download/{accountId}/{blobId}/{name}?type={type}")
        if mode == "endpoint":
            doc["apiUrl"] = api+"session"
        if mode == "upload":
            doc["uploadUrl"] = "https://api.fastmail.com.other.test/jmap/upload/{accountId}/"
        if mode == "download":
            doc["downloadUrl"] += "&hidden={accountId}"
        if mode == "shared":
            doc["accounts"]["A"]["isPersonal"] = False
        if mode == "scope":
            del doc["accounts"]["A"]["accountCapabilities"][mail]
        if mode == "submission":
            doc["primaryAccounts"][submission] = "B"
        if mode in ("cross","blob","short","scopeblob"):
            doc["downloadUrl"] = doc["downloadUrl"].replace("api.fastmail.com", "www.fastmailusercontent.com")
            if mode != "cross":
                doc["capabilities"][blob] = {}
                if mode != "scopeblob":
                    doc["accounts"]["A"]["accountCapabilities"][blob] = {"maxSizeBlobSet":None}
        self.reply(doc)


    def do_POST(self):
        mode = self.mode()
        data = self.rfile.read(int(self.headers["Content-Length"]))
        assert self.headers["Host"] == "api.fastmail.com"
        if self.path == "/jmap/upload/A/":
            assert data == b"test"
            self.reply(dict(accountId="B" if mode == "account" else "A", blobId="blob",
                            type="application/octet-stream", size=4), 201)
            return
        assert self.path == "/jmap/api/"
        if mode == "throttle":
            self.send_response(429)
            self.send_header("Retry-After", "35")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        packet = json.loads(data)
        result = []
        for index, (name, args, tag) in enumerate(packet["methodCalls"]):
            assert args["accountId"] == "A"
            assert tag == "c%d" % index
            if name == "Blob/get":
                assert packet["using"] == [core, mail, blob]
                assert args["ids"] == ["blob"] and args["properties"] == ["data:asBase64","size"]
                payload = b"x"*1048576 + b"tail"
                offset, length = args["offset"], args["length"]
                content = payload[offset:offset+length]
                if mode == "short":
                    content = content[:-1]
                item = {"id":"blob", "size":len(payload), "data:asBase64":base64.b64encode(content).decode()}
                result.append([name, dict(accountId="A", list=[item], notFound=[]), tag])
                continue
            assert packet["using"] == ([core, mail, submission] if name.startswith(("Identity/", "EmailSubmission/"))
                                       else [core, mail])
            row = {"accountId": "B" if mode == "account" else "A"}
            if name.endswith("/set"):
                assert len(packet["methodCalls"]) == 1 and args["ifInState"] == "S"
                if mode == "lost":
                    return
                if mode == "conflict":
                    result.append(["error", {"type": "stateMismatch"}, tag])
                    continue
                row.update(oldState="S", newState="T")
                if name == "EmailSubmission/set":
                    assert args["create"] == {"send":{"emailId":"m", "identityId":"i"}}
                    assert args["onSuccessUpdateEmail"] == {"#send": {"keywords/$draft": None,
                                                           "mailboxIds/d":None,"mailboxIds/s":True}}
                    if mode == "refused":
                        row["notCreated"] = {"send": {"type": "forbiddenToSend"}}
                    else:
                        row["created"] = {"send": {"id": "sent"}}
                        result.append([name, row, tag])
                        filing = {"accountId":"A","oldState":"B","newState":"C"}
                        if mode == "filing":
                            filing["notUpdated"] = {"m": {"type": "forbidden"}}
                        else:
                            filing["updated"] = {"m": None}
                        result.append(["Email/set", filing, tag])
                        continue
                elif "create" in args:
                    assert name == "Email/set" and args["create"]["draft"]["keywords"]["$draft"]
                    row["created"] = {"draft":{"id":"m"}}
                elif "destroy" in args:
                    assert name == "Mailbox/set" and args["destroy"] == ["m"]
                    assert args["onDestroyRemoveEmails"] is False
                    assert "create" not in args
                    row["destroyed"] = ["m"]
                elif mode == "refused":
                    row["notUpdated"] = {"m": {"type": "forbidden"}}
                else:
                    row["updated"] = {"m": None}
            elif name.endswith("/get"):
                if mode == "body":
                    assert args["fetchTextBodyValues"] and args["fetchHTMLBodyValues"]
                    assert "fetchAllBodyValues" not in args and args["maxBodyValueBytes"] == 1024
                    assert "subParts" in args["bodyProperties"]
                if index > 0:
                    assert args["#ids"] == dict(resultOf="c0", name="Email/query", path="/ids")
                ids = args.get("ids", ["m"])
                if mode == "id":
                    ids = ["unrequested"]
                row.update(state="S", list=[{"id": x, "subject": "Demo", "bodyValues": {}} for x in ids], notFound=[])
                if name == "Mailbox/get":
                    row["list"] = [dict(id="m", role="sent" if mode == "system" else None,
                                        parentId=None, totalEmails=1 if mode == "nonempty" else 0,
                                        myRights=dict(mayDelete=True))]
                    if mode == "child":
                        row["list"].append(dict(id="sub", parentId="m"))
            elif name == "Email/query":
                row.update(queryState="Q", ids=["m"], position=args["position"])
            elif name.endswith("/changes"):
                old = args["sinceState"]
                if mode == "expired":
                    result.append(["error", dict(type="cannotCalculateChanges"), tag])
                    continue
                row.update(oldState=old, newState="T" if old == "S" else ("S" if mode == "loop" else "U"),
                           hasMoreChanges=old == "S" or mode == "loop", created=[], updated=["m"], destroyed=[])
            else:
                raise AssertionError(name)
            result.append([name, row, "foreign" if mode == "tag" else tag])
        if mode == "extra":
            result.append(["Email/set", {"accountId": "A"}, "c2"])
        self.reply(dict(methodResponses=result))



with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
