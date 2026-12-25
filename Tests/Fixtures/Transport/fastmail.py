"""Synthetic Fastmail protocol peer. No real addresses, credentials or external traffic."""
import http.server
import urllib.parse
import json
import runpy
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


compose = runpy.run_path(str(pathlib.Path(__file__).with_name("fastmail_compose.py")))


class Peer(http.server.BaseHTTPRequestHandler):
    keywords = {}
    membership = {"Inbox": True}
    folder = "Work"
    generation = 0

    def log_message(self, *args):
        pass

    def reply(self, obj, status=200, content_type="application/json; charset=utf-8"):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if pathlib.Path("scenario").read_text().startswith("compose"):
            with open("calls", "a") as log:
                log.write("GET\n")
        if self.path.startswith("/jmap/download/"):
            return compose["download"](self)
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
            assert data["client_name"] == "Aides" and data["client_uri"] == "https://aides.dev/"
            assert data["logo_uri"] == "https://aides.dev/brand/mark.png"
            assert data["policy_uri"] == "https://aides.dev/privacy"
            assert data["tos_uri"] == "https://aides.dev/terms"
            assert data["software_id"] == "dev.aides.desktop" and data["software_version"]
            assert data["grant_types"] == ["authorization_code", "refresh_token"]
            assert data["response_types"] == ["code"] and "client_secret" not in data
            if scenario in ("reader", "sender", "paired"):
                expected = [core, mail, "offline_access"]
                if scenario == "sender":
                    expected.append(submission)
                assert sorted(data["scope"].split(" ")) == sorted(expected)
            if scenario == "foreign":
                data["redirect_uris"] = ["https://bad.example"]
            elif scenario == "policy":
                data["tos_uri"] = "https://bad.example"
            elif scenario == "wider":
                data["scope"] += " " + submission
            elif scenario == "no-offline":
                data["scope"] = core + " " + mail
            elif scenario == "duplicate":
                data["scope"] += " " + mail
            elif scenario == "invalid-dpop":
                data["dpop_bound_access_tokens"] = "false"
            data["client_id"] = "test"
            self.reply(data, 201)
            return
        if self.path.startswith("/oauth/"):
            form = urllib.parse.parse_qs(raw.decode(), strict_parsing=True)
            assert form["client_id"] == ["test"]
            if self.path == "/oauth/revoke":
                if scenario == "no-refresh":
                    assert form["token_type_hint"] == ["access_token"] and form["token"] == ["fixture"]
                else:
                    assert form["token_type_hint"] == ["refresh_token"]
                    assert form["token"] == ["first" if scenario in (
                        "extra", "no-scope", "same-refresh", "repeated", "coarse", "reduced", "token-html"
                    ) else "updated"]
                if scenario in ("locked", "token-html"):
                    with open("withdrawals", "a") as log:
                        log.write("1")
                self.reply({})
                return
            assert self.path == "/oauth/refresh"
            refresh = form["grant_type"] == ["refresh_token"]
            if refresh:
                assert set(form) == {"grant_type", "client_id", "refresh_token"}
                assert form["refresh_token"] == ["updated" if scenario in ("locked", "retired") else "first"]
                with open("renewals", "a") as log:
                    log.write("1")
                if scenario == "locked":
                    return self.reply(dict(error="invalid_grant", temporary=True), 400)
                if scenario == "retired":
                    return self.reply(dict(error="invalid_grant"), 400)
            else:
                assert set(form) == {"grant_type", "client_id", "code", "redirect_uri", "code_verifier"}
                assert form["code"] == ["approved"]
                redirect = urllib.parse.urlsplit(form["redirect_uri"][0])
                assert redirect.hostname == "127.0.0.1" and redirect.port and redirect.path == "/oauth/fastmail"
                assert redirect.scheme == "http" and not redirect.query and not redirect.fragment
                if scenario == "paired":
                    assert redirect.port == 50000
                assert 43 <= len(form["code_verifier"][0]) <= 128
            scope = core + " " + mail
            if scenario in ("extra","compose"):
                scope += " " + submission
            if scenario in ("paired", "repeated", "no-refresh"):
                scope += " offline_access"
            body = dict(token_type="bearer", access_token="fixture", scope=scope,
                        expires_in=3600 if refresh else 45, refresh_token="updated" if refresh else "first")
            if scenario == "no-refresh":
                del body["refresh_token"]
            elif scenario == "no-scope":
                del body["scope"]
            elif scenario == "same-refresh":
                body["refresh_token"] = "first"
            elif scenario == "repeated":
                body["scope"] += " offline_access"
            elif scenario == "coarse":
                body["scope"] = "urn:ietf:params:oauth:scope:mail offline_access"
            elif scenario == "token-html":
                return self.reply(body, content_type="text/html")
            self.reply(body)
            return
        if scenario.startswith("compose"):
            return compose["handle"](self, raw, scenario, [core, mail], submission)
        self.api(json.loads(raw), scenario)


    def api(self, doc, mode):
        assert self.headers["Authorization"] == "Bearer fixture"
        assert self.path == "/jmap/api/"
        assert doc["using"] == [core, mail]
        replies = []
        for method, args, call in doc["methodCalls"]:
            assert args["accountId"] == "A"
            with open("calls", "a") as log:
                log.write(method + "\n")
            answer = dict(accountId="A")
            boxes = [dict(id=name, role=role, name=Peer.folder if name == "Work" else name, unreadEmails=3 if role else 0,
                          parentId=None, totalEmails=1 if mode == "notempty" else 0,
                          myRights=dict(mayAddItems=True, mayRemoveItems=True, mayDelete=True, mayRename=True, maySetSeen=True, maySetKeywords=True))
                     for name, role in [("Inbox", "inbox"), ("Archive", "archive"), ("Trash", "trash"), ("Work", None)] if role or Peer.folder]
            if method.endswith("/changes"):
                if mode == "expired" and method == "Thread/changes":
                    replies.append(["error", dict(type="cannotCalculateChanges"), call])
                    continue
                if mode == "broken" and method == "Thread/changes":
                    replies.append(["error", dict(type="serverFail"), call])
                    continue
                old = args["sinceState"]
                new = old
                if method == "Email/changes" and mode in ("expired", "broken"):
                    new = "new"
                answer.update(oldState=old, newState=new, created=[], updated=[], destroyed=[], hasMoreChanges=False)
            elif method == "Mailbox/get":
                if mode == "expired":
                    boxes[0]["unreadEmails"] = 7
                ids = args.get("ids", [b["id"] for b in boxes])
                answer.update(list=[b for b in boxes if b["id"] in ids], state="folders" + str(Peer.generation),
                              notFound=[i for i in ids if i not in [b["id"] for b in boxes]])
            elif method == "Email/query":
                filt = args["filter"]
                assert filt["inMailbox"] in ("Inbox", "Archive", "Trash", "Work")
                if mode == "filtered":
                    assert filt == dict(inMailbox="Inbox", text="Agenda", after="2026-01-01T00:00:00Z",
                                        before="2026-01-02T00:00:00Z", notKeyword="$seen", **{"from": "Alice"})
                ids = ["m" + str(i) for i in range(51)]
                p = args["position"]
                answer.update(ids=ids[p:p + args["limit"]], queryState="q2" if mode == "conflict" else "q1", position=p)
            elif method == "Thread/get":
                answer.update(list=[dict(id=t, emailIds=["m0", "m1"]) for t in args["ids"]], state="threads")
            elif method == "Email/get":
                rows = []
                for mid in reversed(args["ids"]):
                    row = dict(id=mid, threadId="t", mailboxIds=Peer.membership, keywords=Peer.keywords,
                               subject="Agenda " + mid, receivedAt="2026-01-01T01:00:00.125Z",
                               **{"from": [dict(email="a@example.org")]})
                    if set(args["properties"]) == {"id", "keywords", "receivedAt", "mailboxIds"}:
                        assert len(args["ids"]) <= 50
                        row["keywords"] = {"$flagged": True, "$seen": True} if mid == "m1" else (
                            {"$flagged": True} if mid == "m0" else {})
                        row["mailboxIds"] = {"Inbox": True}
                        row["receivedAt"] = "2024-01-01T01:00:00.125Z"
                    if "bodyValues" in args["properties"]:
                        with open("calls", "a") as log:
                            log.write("Body\n")
                        assert args["fetchHTMLBodyValues"] and args["fetchTextBodyValues"]
                        assert not args.get("fetchAllBodyValues")
                        part = dict(type="text/html", partId="1")
                        html = '<p>Safe message</p><script>bad()</script><img src="https://tracker.example/test">'
                        row.update(bodyStructure=part, textBody=[], htmlBody=[part],
                                   bodyValues={"1": dict(value=html, isTruncated=False, isEncodingProblem=False)})
                    rows.append(row)
                answer.update(list=rows, state="emails" + str(Peer.generation))
            elif method in ("Email/set", "Mailbox/set"):
                prefix = "emails" if method == "Email/set" else "folders"
                old = prefix + str(Peer.generation)
                assert args["ifInState"] == old
                if mode == "mismatch":
                    replies.append(["error", dict(type="stateMismatch"), call])
                    continue
                if mode == "denied":
                    answer.update(notUpdated={"m0":dict(type="forbidden")}, oldState=old, newState=old)
                    replies.append([method, answer, call])
                    continue
                Peer.generation += 1
                answer.update(oldState=old, newState=prefix + str(Peer.generation))
                if method == "Email/set":
                    assert list(args["update"]) == ["m0"]
                    for key, value in args["update"]["m0"].items():
                        if key == "mailboxIds":
                            Peer.membership = value
                        else:
                            name = key.split("/")[1]
                            if value:
                                Peer.keywords[name] = True
                            else:
                                Peer.keywords.pop(name, None)
                    answer.update(updated={"m0":None})
                elif "destroy" in args:
                    assert not args["onDestroyRemoveEmails"] and args["destroy"] == ["Work"]
                    Peer.folder = None
                    answer.update(destroyed=["Work"])
                else:
                    Peer.folder = args["update"]["Work"]["name"]
                    answer.update(updated={"Work":None})
                if mode == "lost":
                    return
            else:
                raise AssertionError(method)
            replies.append([method, answer, call])
        self.reply(dict(methodResponses=replies, sessionState="s"))


with http.server.HTTPServer(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
