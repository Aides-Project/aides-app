"""Disposable IMAPS fixture. Never forwards a command or logs credentials."""
import base64
import pathlib
import socketserver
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
subjectAltName = DNS:origin.test,DNS:imap.mail.me.com
""")


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=origin.test", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Peer(socketserver.StreamRequestHandler):
    def reply(self, line):
        self.wfile.write(line.encode() + b"\r\n")

    def handle(self):
        mode = pathlib.Path("scenario").read_text()
        self.reply("* PREAUTH unexpected" if mode == "preauth" else "* OK fixture")
        authorized = second = False
        while True:
            raw = self.rfile.readline()
            if not raw:
                return
            tag, command = raw.decode().rstrip("\r\n").split(" ", 1)
            verb = command.split(" ")[1 if command.startswith("UID ") else 0]
            with open("calls", "a") as log:
                log.write(verb + "\n")
            if command == "CAPABILITY":
                auth = "LOGINDISABLED" if mode == "disabled" else "AUTH=PLAIN"
                if mode == "google":
                    auth = "X-GM-EXT-1"
                elif mode == "login":
                    auth = "IDLE"
                self.reply("* CAPABILITY IMAP4rev1 " + auth + (" UIDPLUS" if mode == "nomove" else " MOVE UIDPLUS"))
            elif mode == "login" and command == 'LOGIN "user" "fixture"':
                authorized = True
            elif command == "AUTHENTICATE PLAIN":
                self.reply("+ ")
                identity = base64.b64decode(self.rfile.readline())
                second = identity == b"\x00second\x00fixture2"
                authorized = second or identity in (b"\x00user\x00fixture", b"\0me@example.test\0fixture",
                                                     b"\0sender@icloud.com\0fixture", b"\0other@example.test\0fixture")
                if mode == "stat-refuse":
                    self.reply(tag + " NO [AUTHENTICATIONFAILED] invalid credentials")
                    return
                if not authorized:
                    self.reply(tag + " NO bad auth")
                    return
            elif not authorized:
                raise AssertionError()
            elif command == 'LIST "" "*"':
                self.reply('* LIST () "/" "INBOX"')
                self.reply('* LIST (\\Trash) "/" Trash')
                self.reply('* LIST (\\Archive) "/" Archive')
                self.reply('* LIST (\\Drafts) "/" Drafts')
                self.reply('* LIST (\\Noselect) "/" Hidden')
                self.reply('* LIST () "/" {8}')
                self.reply('&Ti1lhw-')
            elif command.startswith(("EXAMINE ", "SELECT ")):
                folder = command.split('"')[1]
                writable = command.startswith("SELECT ")
                validity = 17 if folder == "INBOX" else 21
                if mode == "reset":
                    validity += 1
                self.reply("* OK [UIDVALIDITY %d] ready" % validity)
                self.reply("* 3 EXISTS")
                self.reply(tag + (" OK [READ-WRITE]" if writable else " OK [READ-ONLY]") + " done")
                continue
            elif command.startswith("UID SEARCH "):
                while command.endswith("}"):
                    self.reply("+ literal")
                    data = self.rfile.read(int(command.split("{")[-1][:-1]))
                    assert data.decode() == "测试"
                    command = self.rfile.readline().decode().rstrip()
                if command == "UID SEARCH UID 42":
                    self.reply("* SEARCH 42" if mode == "retained" else "* SEARCH")
                elif mode == "badid":
                    self.reply("* SEARCH 42 42")
                elif mode == "extended":
                    self.reply('* ESEARCH (TAG "%s") UID ALL 41:43' % tag)
                elif "UID 1:41" in command:
                    self.reply("* SEARCH 40")
                elif folder == "Drafts" and "HEADER MESSAGE-ID" in command:
                    ids = " 80 81" if mode == "ambiguous" else " 80"
                    self.reply("* SEARCH" + (ids if pathlib.Path("draft").exists() else ""))
                elif "HEADER MESSAGE-ID" in command:
                    self.reply("* SEARCH 42")
                elif "UNSEEN" in command:
                    self.reply("* SEARCH 40 42")
                else:
                    self.reply("* SEARCH 40 42 44")
            elif command.startswith("APPEND "):
                assert command.startswith('APPEND "Drafts" (\\Draft \\Seen) {')
                if mode == "reject":
                    self.reply(tag + " NO rejected")
                    continue
                self.reply("+ bytes")
                draft = self.rfile.read(int(command.split("{")[-1][:-1]))
                assert self.rfile.read(2) == b"\r\n"
                if mode == "lost":
                    return
                pathlib.Path("draft").write_bytes(draft)
                if mode in ("drop", "ambiguous"):
                    return
                self.reply(tag + " OK [APPENDUID 21 80] appended")
                continue
            elif command.startswith("UID STORE "):
                assert command in [f"UID STORE 42 {op}FLAGS.SILENT ({flag})"
                                   for op in "+-" for flag in ("\\Seen", "\\Flagged")]
                if mode == "reject":
                    self.reply(tag + " NO rejected")
                    continue
                if mode == "lost":
                    return
                pathlib.Path("flag").write_text(command.split("(")[1][:-1] if "+" in command else "")
                if mode == "drop":
                    return
            elif command.startswith("UID MOVE "):
                assert command in ('UID MOVE 42 "Archive"', 'UID MOVE 42 "Trash"')
                pathlib.Path("moved").touch()
                self.reply("* OK [COPYUID 21 %s 99] moved" % ("10" if mode == "wrongmap" else "42"))
                self.reply("* 1 EXPUNGE")
            elif command.startswith("UID FETCH ") and command.endswith("(UID FLAGS INTERNALDATE)"):
                assert command == "UID FETCH 44,42,40 (UID FLAGS INTERNALDATE)" and not writable
                if mode == "stat-drop":
                    return
                for uid, flags in ((44, "\\Flagged \\Seen"), (42, "\\Flagged"), (40, "")):
                    if second and uid == 42:
                        flags = "\\Seen"
                    if mode == "stat-partial" and uid == 40:
                        continue
                    self.reply('* 1 FETCH (FLAGS (%s) INTERNALDATE "22-Dec-2024 00:15:12 +0200" UID %d)' %
                               (flags, uid))
            elif command.startswith("UID FETCH "):
                if mode == "midreset":
                    self.reply("* OK [UIDVALIDITY 18] changed")
                assert "BODY.PEEK[" in command
                section = command.split("BODY.PEEK")[1][:-1]
                for uid in command.split()[2].split(","):
                    if mode == "vanished" or (folder == "INBOX" and pathlib.Path("moved").exists()):
                        continue
                    flags = "\\Seen" if uid == "44" else ""
                    if pathlib.Path("flag").exists():
                        flags = pathlib.Path("flag").read_text()
                    if mode == "deleted":
                        flags = "\\Deleted"
                    if mode == "wrong":
                        uid = "1"
                    fields = b"From: Mail <mail@test.invalid>\r\nMessage-ID: <m@test.invalid>\r\n\r\n"
                    mime = fields + b"\r\nA6 OK fake\r\n* BYE\r\n"
                    if mode in ("reply", "tampered"):
                        fields = (b'From: Alice <mail@test.invalid>\r\nReply-To: first@example.test\r\n'
                                  b'Cc: second@example.test\r\nBcc: private@test.invalid\r\n'
                                  b'Message-ID: <m@test.invalid>\r\nSubject: Original\r\n\r\n')
                        mime = fields + (b'Original' if mode == "reply" else b'Tampered') + b'\r\n'
                    if mode in ("attachment", "changed"):
                        fields = b'From: Alice <mail@test.invalid>\r\nContent-Type: multipart/mixed; boundary=x\r\n\r\n'
                        body = b'--x\r\nContent-Type: text/plain\r\n\r\nHello\r\n'
                        part = b'--x\r\nContent-Disposition: attachment; filename=agenda.txt\r\n\r\n'
                        mime = fields + body + part + (b'SECRET' if mode == "attachment" else b'EDITED') + b'\r\n--x--\r\n'
                    if mode == "agent":
                        fields = b"From: Alice <mail@test.invalid>\r\nSubject: Agenda m0\r\nContent-Type: text/html\r\n\r\n"
                        mime = fields + b'<p>Safe message</p><script>bad()</script><img src="https://tracker.example/">'
                    if folder == "Drafts":
                        flags = "\\Draft \\Seen"
                        mime = pathlib.Path("draft").read_bytes()
                        fields = mime.split(b"\r\n\r\n")[0] + b"\r\n\r\n"
                    value = mime if section == "[]" else fields
                    size = 999999999 if mode == "oversize" else len(value)
                    self.reply('* 1 FETCH (FLAGS (%s) INTERNALDATE "22-Dec-2026 00:15:12 +0200" RFC822.SIZE %d BODY%s {%d}' %
                               (flags, len(mime), section, size))
                    self.wfile.write(value)
                    self.reply(" UID " + uid + ")")
            else:
                self.reply(tag + " BAD unsupported")
                return
            self.reply(tag + " OK complete")


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True


with Server(("127.0.0.1", 0), Peer) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_address[1], flush=True)
    server.serve_forever()
