"""Isolated anonymous feed site. Empty current directory, no external sockets."""
import http.server
import pathlib
import ssl
import subprocess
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
subjectAltName = DNS:origin.test
""")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509", "-days", "2",
        "-config", "config", "-extensions", "root", "-subj", "/CN=RSS test CA",
        "-keyout", "ca.key", "-out", "ca.pem")
openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "config",
        "-subj", "/CN=origin.test", "-keyout", "server.key", "-out", "server.csr")
openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "2", "-extfile", "config", "-extensions", "server", "-out", "server.pem")
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("server.pem", "server.key")


class Feed(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        tag = self.headers.get("If-None-Match", "")
        with open("calls", "a") as calls:
            print(self.path, tag, file=calls)
        if self.headers.get("Authorization") or self.headers.get("Cookie") or self.headers.get("Referer"):
            return self.send_error(403)
        if self.headers.get("Host") != "origin.test":
            return self.send_error(400)
        flag = pathlib.Path("mode")
        mode = flag.read_text() if flag.exists() else "normal"
        if mode == "slow":
            for _ in range(150):
                if not flag.exists():
                    break
                time.sleep(.02)
        headers = {"Content-Type": "application/rss+xml"}
        body = b""
        if self.path == "/private":
            status = 302
            headers["Location"] = "https://169.254.169.254/latest"
        elif mode == "limited":
            status = 429
            headers["Retry-After"] = "900"
        elif mode == "error":
            status = 200
            body = b"<html>Login</html>"
        elif mode == "oversize":
            status = 200
            body = b"X" * 1048577
        elif mode == "invalid" or (tag == '"first"' and mode == "normal"):
            status = 304
        elif self.path == "/feed":
            status = 200
            headers["ETag"] = '"first"' if mode == "normal" else '"other"'
            article = {"new":"Changed", "secret":"token: sensitive"}.get(mode, "Selected paragraph")
            body = (f'<rss version="2.0"><channel><item><title>First</title><guid>source-1</guid>'
                    f'<link>https://origin.test/post</link><description><![CDATA[<p>{article}</p>'
                    '<script>bad()</script><img src="https://origin.test/pixel"/>]]></description></item>'
                    '<item><title>Second</title><guid>source-2</guid><description>Other paragraph</description>'
                    '</item></channel></rss>').encode()
        else:
            return self.send_error(404)
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Feed) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_address[1], flush=True)
    server.serve_forever()
