"""Local TLS origin and download ticket host sharing one ephemeral test listener."""
import http.server
import pathlib
import socketserver
import ssl
import subprocess
import sys
import time


def openssl(*args):
    subprocess.run(['/usr/bin/openssl', *args], check=True, stderr=subprocess.PIPE)


domains = "DNS:origin.test,DNS:download.test,DNS:api.example.com,DNS:auth.example.com"
if sys.argv[1] == "oauth-trakt":
    domains = "DNS:auth.trakt.tv,DNS:api.trakt.tv"
elif sys.argv[1] == "oauth-native-pair":
    domains = "DNS:airtable.com,DNS:api.airtable.com,DNS:zoom.us,DNS:api.zoom.us"

pathlib.Path("config").write_text(f"""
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
subjectAltName = {domains}
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=Fixture CA",
        "-keyout", "ca.key", "-out", "ca.pem")
if sys.argv[1] == "untrusted":
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
            "-config", "config", "-extensions", "root", "-subj", "/CN=Other CA",
            "-keyout", "other.key", "-outform", "DER", "-out", "other.der")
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


class ServiceHandler(Handler):
    """Only the synthetic account and one selected resource may reach us."""
    def do_GET(self):
        with open("calls", "a") as calls:
            calls.write(self.command + "\n")
        if (self.headers.get("Authorization") != "Bearer fixture"
                or self.path not in ("/v1/a", "/v1/a?page=2")):
            return self.send_error(403)
        if self.headers.get("Range"):
            ranges = {"bytes=0-1048575": b"A" * 1048576, "bytes=1048576-1048577": b"BC"}
            span = self.headers["Range"]
            if span not in ranges or self.headers.get("If-Match") not in ('"before"', '"changed"'):
                return self.send_error(412)
            data = ranges[span]
            self.send_response(206)
            self.send_header("ETag", '"before"')
            self.send_header("Content-Range", "bytes " + span[6:] + "/1048578")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            return self.wfile.write(data)
        if self.command == "PUT":
            data = self.rfile.read(int(self.headers["Content-Length"]))
            if self.headers.get("If-Match") != '"before"':
                return self.send_error(412)
            pathlib.Path("stored").write_bytes(data)
            if data == b"lost":  # Committed but no receipt sent.
                return
        data = b"two" if self.path.endswith("?page=2") else b"one"
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_PUT = do_GET


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def finish_request(self, sock, address):
        mode = sys.argv[1]
        sock.settimeout(5)
        if mode in ("starttls", "downgrade", "injection", "refuse"):
            sock.sendall(b"220 ready\r\n")
            with sock.makefile("rb") as source:
                assert source.readline() == b"EHLO [127.0.0.1]\r\n"
                if mode == "downgrade":
                    sock.sendall(b"250 AUTH PLAIN\r\n")
                    return
                sock.sendall(b"250-local\r\n250-STARTTLS\r\n250 SIZE 100\r\n")
                assert source.readline() == b"STARTTLS\r\n"
                if mode == "refuse":
                    sock.sendall(b"454 unavailable\r\n")
                    return
                if mode == "injection":
                    sock.sendall(b"220 secure\r\n250 forged\r\n")
                    return
                sock.sendall(b"220 secure\r\n")
        with tls.wrap_socket(sock, server_side=True) as secured:
            if mode in ("oauth", "oauth-read", "oauth-mcp", "oauth-table", "oauth-native-pair", "oauth-trakt"):
                OAuthHandler(secured, address, self)
            elif mode in ("http", "untrusted"):
                Handler(secured, address, self)
            elif mode == "service":
                ServiceHandler(secured, address, self)
            elif mode == "imaps":
                secured.sendall(b"* OK ready\r\n")
                assert secured.recv(256) == b"A1 NOOP\r\n"
                secured.sendall(b"A1 OK\r\n\x00\x01\x02\x03\r\n")
            else:
                if mode == "smtps":
                    secured.sendall(b"220 secure\r\n")
                assert secured.recv(256) == b"EHLO [127.0.0.1]\r\n"
                secured.sendall(b"250 OK\r\n")


if sys.argv[1] == "oauth-trakt":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("oauth_trakt.py")))["Handler"]
elif sys.argv[1] == "oauth-native-pair":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("oauth_native_pair.py")))["Handler"]
elif sys.argv[1] == "oauth-table":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("oauth_table.py")))["TableHandler"]
elif sys.argv[1] == "oauth-read":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("oauth_read.py")))["ReadHandler"]
elif sys.argv[1] == "oauth-mcp":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("MCPAuthorization.py")))["Handler"]
elif sys.argv[1] == "oauth":
    import runpy
    OAuthHandler = runpy.run_path(str(pathlib.Path(__file__).with_name("oauth.py")))["OAuthHandler"]


with Server(("127.0.0.1", 0), Handler) as server:
    print(server.server_address[1], flush=True)
    server.serve_forever()
