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
        authorized = False
        while True:
            raw = self.rfile.readline()
            if not raw:
                return
            tag, command = raw.decode().rstrip("\r\n").split(" ", 1)
            verb = command.split(" ")[0]
            with open("calls", "a") as log:
                log.write(verb + "\n")
            if command == "CAPABILITY":
                auth = "LOGINDISABLED" if mode == "disabled" else "AUTH=PLAIN"
                self.reply("* CAPABILITY IMAP4rev1 " + auth + " MOVE UIDPLUS")
            elif command == "AUTHENTICATE PLAIN":
                self.reply("+ ")
                authorized = base64.b64decode(self.rfile.readline()) == b"\x00user\x00fixture"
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
