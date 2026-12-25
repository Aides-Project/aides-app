"""Loopback JMAP-only state. Never opens an outbound connection."""
import json
import pathlib

messages = {}
submissions = {}
uploads = {"received": b"attachment"}


def download(peer):
    assert peer.headers["Authorization"] == "Bearer fixture"
    assert peer.path.startswith("/jmap/download/A/")
    data = uploads[peer.path.split("/")[4]]
    if pathlib.Path("scenario").read_text() == "compose-file":
        data = b"?" * len(data)
    peer.send_response(200)
    peer.send_header("Content-Type", "application/octet-stream")
    peer.send_header("Content-Length", str(len(data)))
    peer.end_headers()
    peer.wfile.write(data)


def handle(peer, raw, mode, basic, submission):
    assert peer.headers["Authorization"] == "Bearer fixture"
    if mode == "compose-pdf":
        assert peer.path == "/jmap/api/"
    if peer.path == "/jmap/upload/A/":
        assert raw == b"safe bytes"
        uploads["blob"] = raw
        return peer.reply(dict(accountId="A", blobId="blob", type="application/octet-stream", size=len(raw)), 201)
    assert peer.path == "/jmap/api/"
    doc = json.loads(raw)
    assert len(doc["methodCalls"]) == 1
    method, args, call = doc["methodCalls"][0]
    assert doc["using"] == (basic + [submission] if method.startswith(("Identity", "EmailSubmission")) else basic)
    assert args["accountId"] == "A"
    with open("calls", "a") as log:
        log.write(method + "\n")
    if mode == "compose-pdf":
        assert method in ("Email/query", "Email/get", "Mailbox/get")
    result = dict(accountId="A")
    rows = [[method, result, call]]
    state = "s" + str(len(submissions))
    if method == "Mailbox/get":
        result.update(state="folders", list=[dict(id=i, role=i.lower(), name=i,
            myRights=dict(mayAddItems=True, mayRemoveItems=True)) for i in ("Inbox", "Drafts", "Sent")])
    elif method == "Identity/get":
        identities = [dict(id="sender", email="me@example.net",
            name="Other" if mode == "compose-identity" else "Me", replyTo=[], bcc=[dict(email="hint@example.net")]),
            dict(id="alias", email="support@example.net", name="Support", replyTo=None, bcc=None),
            dict(id="wildcard", email="*@example.net")]
        if mode == "compose-removed":
            identities = [row for row in identities if row["id"] != "alias"]
        ids = args.get("ids", [row["id"] for row in identities])
        result.update(state="sender", list=[row for row in identities if row["id"] in ids],
                      notFound=[i for i in ids if not any(row["id"] == i for row in identities)])
    elif method == "Email/query":
        result.update(queryState="q", position=0, ids=["original"])
    elif method == "Email/get":
        found = []
        for mid in args["ids"]:
            if mid == "original":
                part = dict(type="text/html", partId="1")
                files = [dict(blobId="received", size=10, name="sample.txt")]
                if mode == "compose-pdf":
                    uploads["invoice"] = pathlib.Path("invoice.pdf").read_bytes()
                    files.append(dict(blobId="invoice", size=len(uploads["invoice"]), name="invoice.pdf"))
                found.append(dict(id=mid, attachments=files, threadId="thread", keywords={}, mailboxIds={"Inbox": True},
                    receivedAt="2026-01-01T01:00:00Z", subject="Agenda", bodyStructure=part, textBody=[], htmlBody=[part],
                    bodyValues={"1":dict(value="<p>Hi</p><script>evil</script>" if mode != "compose-origin" else "changed",
                                         isTruncated=False, isEncodingProblem=False)},
                    to=[dict(email="me@example.net"),dict(email="friend@example.net")],
                    bcc=[dict(email="hidden@example.net")], replyTo=[dict(email="reply@example.net")],
                    messageId=["origin@example.net"], **{"from":[dict(email="a@example.net")]}))
            else:
                row = dict(messages[mid])
                if mode == "compose-body":
                    row["subject"] = "Changed"
                found.append(row)
        result.update(state="emails", list=found)
    elif method == "Email/set":
        assert list(args["create"]) == ["draft"] and args["ifInState"] == "emails"
        row = args["create"]["draft"]
        mid = "draft" + str(len(messages))
        assert row["bcc"] == [dict(email="private@example.net")]
        assert row["inReplyTo"] == ["origin@example.net"]
        row.update(id=mid, threadId="thread", blobId="message" + mid, htmlBody=[])
        row["bodyValues"]["body"].update(isEncodingProblem=False, isTruncated=False)
        for file in row.setdefault("attachments", []):
            file["size"] = len(uploads[file["blobId"]])
        messages[mid] = row
        result.update(oldState="emails", newState="emails2", created=dict(draft=dict(id=mid)))
    elif method == "EmailSubmission/get":
        result.update(state=state, list=[submissions[k] for k in args["ids"]])
    elif method == "EmailSubmission/changes":
        offset = int(args["sinceState"][1:])
        result.update(oldState=args["sinceState"], newState=state, hasMoreChanges=False,
                      created=list(submissions.keys())[offset:], updated=[], destroyed=[])
    elif method == "EmailSubmission/set":
        assert args["ifInState"] == state and list(args["create"]) == ["send"]
        pin = args["create"]["send"]
        assert set(pin) == {"identityId","emailId"}
        mid = pin["emailId"]
        expected = {"sender": "me@example.net", "alias": "support@example.net"}
        assert messages[mid]["from"] == [{"email": expected[pin["identityId"]]}]
        assert messages[mid]["keywords"]["$draft"]
        assert args["onSuccessUpdateEmail"] == {"#send":{"keywords/$draft":None, "mailboxIds/Drafts":None,
                                                        "mailboxIds/Sent":True}}
        if mode == "compose-rejected":
            result.update(notCreated={"send":dict(type="invalidRecipients")})
        else:
            sid = "id" + str(len(submissions))
            if mode == "compose-unknown":
                return
            send_at = "2200-01-01T00:00:00Z" if mode == "compose-future" else "2026-01-01T00:00:00Z"
            submissions[sid] = dict(id=sid, undoStatus="final", sendAt=send_at, **pin)
            result.update(oldState=state, newState="s" + str(len(submissions)), created={"send":dict(id=sid)})
            if mode != "compose-unfiled":
                messages[mid].update(mailboxIds={"Sent": True}, keywords={"$seen":True})
                rows.append(["Email/set",dict(accountId="A", updated={mid:None}),call])
            if mode == "compose-lost":
                return
    else:
        raise AssertionError(method)
    peer.reply(dict(methodResponses=rows, sessionState="state"))
