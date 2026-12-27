"""Synthetic Graph protocol peer. No real addresses, credentials or external traffic."""
import hashlib
import http.server
import urllib.parse
import json
import pathlib
import ssl
import io
import zipfile

# Minimal uncompressed OOXML spans multiple 320 KiB frames.
with zipfile.ZipFile("report.docx", "w", compression=zipfile.ZIP_STORED) as doc:
    doc.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
    doc.writestr("_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
    doc.writestr("word/document.xml", '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' +
                 '<w:p><w:r><w:t>Report</w:t></w:r></w:p>' * 9000 + '</w:body></w:document>')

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
subjectAltName = DNS:graph.microsoft.com,DNS:login.microsoftonline.com,DNS:storage.files.1drv.com,DNS:storage.up.1drv.com,DNS:school-my.sharepoint.com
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
mail_client = "33333333-3333-4333-8333-333333333333"
org = "22222222-2222-4222-8222-222222222222"
personal = "9188040d-6c67-4c5b-b112-36a304b66dad"
issuer = login + "/{tenantid}/v2.0"
key = dict(kty="RSA", use="sig", kid="one", issuer=issuer,
           x5c=[base64.b64encode(pathlib.Path("ca.der").read_bytes()).decode()])


def token(tenant, audience, scenario):
    def enc(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=")
    payload = dict(iss=issuer.replace("{tenantid}", tenant), aud=audience, tid=tenant, ver="2.0",
                   sub="test-" + audience, nbf=int(time.time()) - 120, exp=int(time.time()) + 3600)
    if scenario == "objectMismatch":
        payload["oid"] = "different"
    if scenario == "issuerMismatch":
        payload["iss"] = issuer.replace("{tenantid}", personal)
    if scenario == "audienceMismatch":
        payload["aud"] = mail_client
    msg = b".".join(enc(json.dumps(v).encode()) for v in [dict(kid="one", alg="RS256"), payload])
    sig = subprocess.check_output(["/usr/bin/openssl", "dgst", "-sha256", "-sign", "ca.key"], input=msg)
    return (msg + b"." + enc(sig)).decode()


class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, obj, status=200):
        data = json.dumps(obj).encode() if obj is not None else b""
        if self.path.startswith("/v1.0/drives/") and pathlib.Path("scenario").read_text() == "duplicateParent":
            data = b'{"parentReference":{"driveId":"D","id":"P"},' + data[1:]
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
            pilot = pathlib.Path("pilot.json")
            if pilot.exists():
                expected = json.loads(pilot.read_text())
                assert params["client_id"] == [expected["client"]] and "client_secret" not in params
                if "code" in params:
                    assert params["redirect_uri"] == [expected["redirect"]]
                    digest = hashlib.sha256(params["code_verifier"][0].encode()).digest()
                    assert base64.urlsafe_b64encode(digest).rstrip(b"=").decode() == expected["challenge"]
                mail = expected["service"] == "outlook"
                if "refresh_token" in params:
                    assert params["scope"] == [expected["scopes"]]
            else:
                mail = params["client_id"] == [mail_client]
                assert params["client_id"] in ([client], [mail_client]) and "client_secret" not in params
            if not mail and "refresh_token" in params:
                assert params["grant_type"] == ["refresh_token"]
                modes = {"Files.Read User.Read offline_access openid": "read",
                         "Files.ReadWrite User.Read offline_access openid": "write"}
                assert len(params["scope"]) == 1
                pathlib.Path("renewed-permission").write_text(modes[params["scope"][0]])
            if scenario == "tenantdeny":
                return self.reply(dict(error="invalid_grant"), 400)
            if "code" in params:
                route = "/oauth/outlook" if mail else "/oauth/onedrive"
                assert "code_verifier" in params and route in params["redirect_uri"][0]
            jwt = token(personal if scenario in ("personal","workspacePersonal") else org, params["client_id"][0], scenario)
            scopes = "openid User.Read Mail.ReadBasic" if mail else "openid User.Read Files.Read"
            if scenario == "extra":
                scopes += " Mail.Send"
            if scenario in ["workspace","workspacePersonal","secondUser"]:
                scopes = "openid User.Read Files.ReadWrite"
            refresh = "updated" if "refresh_token" in params else "initial"
            if mail:
                refresh = "mail-rotated" if pilot.exists() and "refresh_token" in params else "mail-refresh"
            return self.reply(dict(token_type="Bearer", expires_in=3600, access_token="mail" if mail else "second" if scenario == "secondUser" else "fixture",
                                   id_token=jwt + ("AA" if scenario == "bad" else ""),
                                   scope=scopes, refresh_token=refresh))
        if self.headers["Host"].endswith((".1drv.com",".sharepoint.com")):
            assert self.headers.get("Authorization") is None
            return self.transfer(raw, scenario)
        assert self.headers["Host"] == "graph.microsoft.com"
        assert self.headers["Authorization"] in ("Bearer fixture","Bearer second","Bearer mail")
        user = "B" if self.headers["Authorization"] == "Bearer second" else "A"
        url = urllib.parse.urlparse(self.path)
        if url.path == "/v1.0/me":
            return self.reply(dict(id="Other" if scenario == "account" else user))
        return self.graph(url, raw, scenario)

    def entry(self, key, parent, name, folder=False, size=4):
        extra = {} if not self.business() else {"webUrl": "https://school-my.sharepoint.com/selected"}
        return dict(id=key, name=name, eTag='"v1"', size=size, **extra,
                    lastModifiedDateTime="2026-01-01T01:00:00.123Z",
                    parentReference=dict(driveId="D", id=parent),
                    **({"folder": {}} if folder else {"file": {}}))

    files = {}
    data = {"T": b"test"}

    uploads = {}
    expires = "2099-01-01T01:00:00Z"

    def business(self):
        return self.headers["Host"] == "school-my.sharepoint.com" or (
            pathlib.Path("scenario").read_text().startswith("copy") and self.headers.get("Authorization") == "Bearer second")

    def transfer(self, raw, scenario):
        if self.business() and self.path == "/up/selected?sig=temporary":
            assert self.command == "PUT" and raw == b"test"
            assert self.headers["Content-Range"] == "bytes 0-3/4"
            with open("copies", "a") as log:
                log.write(self.command + "\n")
            if scenario == "copyConflict":
                return self.reply({}, 409)
            key, name = self.uploads["key"], self.uploads["name"]
            self.data[key] = b"oops" if scenario == "copyMismatch" else raw
            self.files[key] = self.entry(key, self.uploads["folder"], name)
            if scenario == "copyDropped":
                self.close_connection = True
                return
            return self.reply(self.files[key], 201)
        if self.headers["Host"] == "storage.up.1drv.com":
            assert self.path == "/up/selected?sig=temporary"
            with open("frames", "a") as log:
                log.write(self.command + "\n")
            if self.command == "GET":
                if "bytes" not in self.uploads:
                    return self.reply({},404)
                return self.reply(dict(expirationDateTime=self.expires,
                    nextExpectedRanges=[str(len(self.uploads["bytes"])) + "-"]))
            assert self.command == "PUT"
            start = len(self.uploads["bytes"])
            total = len(pathlib.Path("report.docx").read_bytes())
            end = start + len(raw)
            assert self.headers["Content-Range"] == f"bytes {start}-{end - 1}/{total}"
            self.uploads["bytes"] += raw
            if end < total:
                assert len(raw) == 327680
                if scenario == "resume" and start == 0:
                    self.close_connection = True
                    return
                return self.reply(dict(expirationDateTime=self.expires,nextExpectedRanges=[str(end) + "-"]),202)
            value = self.uploads.pop("bytes")
            assert value == pathlib.Path("report.docx").read_bytes()
            with zipfile.ZipFile(io.BytesIO(value)) as office:
                xml = office.read("word/document.xml")
                if scenario == "weekly":
                    assert all(term in xml for term in (b"Cloudflare GraphQL", b"Vercel", b"github.com/demo/sample/pull/81"))
                    assert b"pull/82" not in xml
                else:
                    assert xml.count(b"Report") == 9000
            if scenario == "late":
                return self.reply({},409)
            name = self.uploads.pop("name")
            self.data[name] = value
            key = "R" if name == "report.docx" else "U"
            self.data[key] = value
            self.files[key] = self.entry(key,"F",name,size=len(value))
            if scenario == "uncertain":
                self.close_connection = True
                return
            return self.reply(self.files[key],201)

        assert self.command == "GET"
        key = self.path.split("?")[0].split("/")[-1]
        if scenario == "expired" and not pathlib.Path("used").exists():
            pathlib.Path("used").touch()
            return self.reply({},403)
        data = self.data[key]
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def graph(self, url, raw, scenario):
        if not self.files:
            for row in [self.entry("F","P","Scope",True), self.entry("T","F","note.txt"),
                        self.entry("S","F","Sub",True), self.entry("N","S","note.txt")]:
                self.files[row["id"]] = row
        path = urllib.parse.unquote(url.path).split("/")
        if path[2:4] == ["drives('D')", "items('F')"]:
            path[2:4] = ["drives","D","items","F"]
        assert path[:5] == ["", "v1.0", "drives", "D", "items"]
        with open("calls", "a") as log:
            log.write(self.command + " " + "/".join(path[5:]) + "\n")
        key = path[5]
        if path[-1] == "createUploadSession":
            args = json.loads(raw)
            name = args["item"]["name"]
            assert args["item"]["@microsoft.graph.conflictBehavior"] == "fail"
            if scenario.startswith("copy"):
                assert self.business() and path[5:7] == ["S:", name + ":"] and self.command == "POST"
                self.uploads.update(name=name, folder="S", key="COPY" + str(len(self.files)))
                return self.reply(dict(uploadUrl="https://school-my.sharepoint.com/up/selected?sig=temporary",
                                       expirationDateTime=self.expires))
            assert path[5:7] == ["F:", name + ":"]
            assert self.command == "POST"
            self.uploads.update(name=name,bytes=b"")
            return self.reply(dict(uploadUrl="https://storage.up.1drv.com/up/selected?sig=temporary",
                                   expirationDateTime=self.expires))
        if scenario in ("nested", "movedAncestor") and key == "G":
            return self.nested(path, scenario)
        if scenario == "movedAncestor" and key == "S" and pathlib.Path("moved").exists():
            return self.reply(self.entry("S", "Outside", "Sub", True))
        assert key in self.files
        current = dict(self.files[key]) if scenario.startswith("copy") else self.files[key]
        def preview_fixture(row):
            if row["id"] == "T" and scenario == "previewOversize":
                return dict(row, size=131073)
            if row["id"] == "T" and scenario == "previewUnsupported":
                return dict(row, name="opaque.bin")
            return row
        current = preview_fixture(current)
        if self.business():
            current["webUrl"] = "https://school-my.sharepoint.com/selected"
            if scenario == "copyFolderChanged" and key == "S":
                current["eTag"] = '"stale"'
        if scenario == "limited":
            return self.reply({}, 429)
        if scenario == "restricted":
            return self.reply({}, 403)
        if len(path) == 6 and self.command == "GET":
            if scenario == "root":
                return self.reply(dict(current, root={}))
            if "downloadUrl" in urllib.parse.unquote(url.query):
                if scenario.startswith("preview"):
                    pathlib.Path("unexpected-ticket").touch()
                host = "spoof.invalid" if scenario == "spoof" else "storage.files.1drv.com"
                if self.business():
                    host = "school-my.sharepoint.com"
                ticket = "https://" + host + "/download/" + key + "?secret=synthetic"
                return self.reply({**current, "@microsoft.graph.downloadUrl": ticket})
            if key == "F":
                return self.reply(dict(current,cTag='"c2"' if scenario in ["removed","badnext"] else '"c1"'))
            return self.reply(current)
        if path[-1] == "children" and self.command == "POST":
            args = json.loads(raw)
            assert args["@microsoft.graph.conflictBehavior"] == "fail" and args["folder"] == {}
            self.files["C"] = self.entry("C",key,args["name"],True)
            return self.reply(self.files["C"],201)
        if len(path) == 6 and self.command == "PATCH":
            assert self.headers["If-Match"] == current["eTag"]
            if scenario == "race":
                return self.reply({},412)
            args = json.loads(raw)
            if "name" in args:
                current["name"] = args["name"]
            else:
                current["parentReference"]["id"] = args["parentReference"]["id"]
            current["eTag"] = '"v2"' if current["eTag"] == '"v1"' else '"v3"'
            if key == "F":
                return self.reply(dict(current,cTag='"c2"' if scenario in ["removed","badnext"] else '"c1"'))
            return self.reply(current)
        if path[-1] == "children" and self.command == "GET":
            values = [preview_fixture(dict(row)) for row in self.files.values() if row["parentReference"]["id"] == key]
            if self.headers.get("If-None-Match") == '"c1"':
                return self.reply(None,304)
            if scenario in ("nested", "movedAncestor") and key == "S":
                values.append(self.entry("G", "S", "Nested", True))
            if scenario == "removed":
                values = [row for row in values if row["id"] != "S"]
            if scenario == "outside":
                values += [dict(self.entry("X","F","private.txt"), remoteItem={"id":"private"}),
                           dict(self.entry("Y","F","secret.txt"), parentReference={"id":"F","driveId":"E"})]
            if self.business():
                for row in values:
                    row["webUrl"] = "https://school-my.sharepoint.com/selected"
                    if scenario == "copyFolderChanged" and row["id"] == "S":
                        row["eTag"] = '"stale"'
            if scenario == "changed" or (scenario == "copySourceChanged" and not self.business()):
                values[0]["eTag"] = '"v2"'
            if scenario == "paged":
                if "$skipToken" in self.path:
                    return self.reply(dict(value=[self.entry("Last","F","résumé.txt")]))
                values.extend(self.entry(f"K{n}","F",f"{n}.txt") for n in range(98))
                return self.reply({"value":values, "@odata.nextLink":"https://graph.microsoft.com" + self.path + "&$skipToken=last"})
            result = dict(value=values)
            if scenario == "alternate" and "$skipToken" not in self.path:
                result["@odata.nextLink"] = "https://graph.microsoft.com" + self.path.replace("/drives/D/items/F/", "/drives('D')/items('F')/") + "&$skipToken=next"
            if scenario == "badnext":
                result["@odata.nextLink"] = "https://graph.microsoft.com/v1.0/drives/E/items/F/children?$skip=1"
            if scenario == "repeat" and "$skip=" not in self.path:
                result["@odata.nextLink"] = "https://graph.microsoft.com" + self.path + "&$skip=1"
            return self.reply(result)
        if path[-1] == "versions":
            return self.reply(dict(value=[dict(id="1.0",size=4,lastModifiedDateTime="2025-12-10T09:00:00Z")]))
        raise AssertionError(path)

    def nested(self, path, scenario):
        assert self.command == "GET"
        if path[-1] != "children":
            return self.reply(self.entry("G", "S", "Nested", True))
        if scenario == "movedAncestor":
            # The directory itself is unchanged, only its ancestor moved.
            pathlib.Path("moved").touch()
        return self.reply(dict(value=[self.entry("L", "G", "leaf.txt"),
                                      self.entry("S", "G", "Cycle", True)]))

    do_POST = do_GET = do_PATCH = do_PUT = handle_call


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
