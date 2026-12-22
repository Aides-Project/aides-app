"""Local TLS origin and download ticket host sharing one ephemeral test listener."""
import http.server
import pathlib
import socketserver
import ssl
import subprocess
import sys
import threading
import time


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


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
subjectAltName = DNS:origin.test,DNS:download.test
""")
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


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = b"ok"
        status = 200
        headers = {}
        if self.path == "/slow":
            time.sleep(3)
        if self.path in ("/start", "/loop", "/cross", "/bad-hop"):
            status = 302
            headers["Location"] = {
                "/start": "https://download.test/final",
                "/loop": "https://download.test/loop",
                "/cross": "https://download.test/bad-hop",
                "/bad-hop": "https://unlisted.test/final",
            }[self.path]
        if self.path == "/final":
            body = b"leak" if self.headers.get("Authorization") or self.headers.get("Prefer") else b"clean"
        if self.path == "/start" and self.headers.get("Authorization") != "Bearer fixture":
            status = 401
        if self.path == "/limit":
            status = 429
            headers["Retry-After"] = "100"
        if self.path == "/encoded":
            headers["Content-Encoding"] = "gzip"
        if self.path == "/binary":
            body = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_PUT = do_GET


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def finish_request(self, sock, address):
        with tls.wrap_socket(sock, server_side=True) as secured:
            Handler(secured, address, self)


with Server(("127.0.0.1", 0), Handler) as server:
    print(server.server_address[1], flush=True)
    server.serve_forever()
