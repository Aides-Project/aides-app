"""Isolated synthetic API. The only listener is a loopback socket."""
import base64
import http.server
import pathlib
import ssl
import subprocess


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
import json

base = 'https://origin.test:8443/cloud'
token = 'synthetic-poll-value-123456'
auth = 'Basic ' + base64.b64encode(b'alias@example.test:fixture-credential').decode()
dav = '/cloud/remote.php/dav/'
principal = dav + 'principals/users/id1/'
home = dav + 'addressbooks/users/id1/'
book = home + 'contacts/'
target = book + 'one.vcf'
card = (b'BEGIN:VCARD\r\nVERSION:3.0\r\nUID:fixture\r\nFN:Alex\r\nN:;;;;\r\nORG:Lab\r\n'
        b'EMAIL;TYPE=home:first@example.test\r\nEMAIL;TYPE=work:second@example.test\r\n'
        b'TEL;TYPE=home:+12025550100\r\nTEL;TYPE=work:+12025550101\r\n'
        b'PHOTO;ENCODING=b;TYPE=JPEG:AAAA\r\n BBBB\r\nX-LOCAL:untouched\r\nEND:VCARD\r\n')
tag = '"v1"'
polls = 0
revoked = False


class Contacts(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data, etag=None):
        payload = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        if etag:
            self.send_header("ETag", etag)
        self.end_headers()
        self.wfile.write(payload)

    def respond(self, entries):
        parts = ['<d:multistatus xmlns:d="DAV:" xmlns:a="urn:ietf:params:xml:ns:carddav">']
        for href, props in entries:
            parts.append(f'<d:response><d:href>{href}</d:href><d:propstat><d:prop>{props}</d:prop>'
                         '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>')
        self.reply(207, (''.join(parts) + '</d:multistatus>').encode())

    def execute(self):
        global polls, tag, card, revoked
        assert self.headers['Host'] == 'origin.test:8443'
        assert not revoked
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.command == 'POST':
            assert not self.headers.get('Authorization')
            if self.path == '/cloud/index.php/login/v2':
                return self.reply(200, dict(login=base+'/login/v2/flow/synthetic-browser-only-5678',
                                          poll=dict(endpoint=base+'/login/v2/poll', token=token)))
            assert self.path == '/cloud/login/v2/poll' and body == ('token='+token).encode()
            polls += 1
            if polls == 1:
                return self.reply(404, b'')
            assert polls == 2
            return self.reply(200, dict(loginName='alias@example.test', appPassword='fixture-credential', server=base+'/'))
        assert self.headers['Authorization'] == auth
        if self.command == 'GET':
            if self.path == '/cloud/ocs/v1.php/cloud/user':
                return self.reply(200, dict(ocs=dict(meta=dict(status='ok', statuscode=100), data=dict(id='id1'))))
            assert self.path == target
            with pathlib.Path("contact-reads").open("a") as reads:
                reads.write("GET\n")
            if pathlib.Path("contact-changed").exists():
                return self.reply(200, card, '"changed"')
            return self.reply(200, card, tag)
        if self.command == 'DELETE':
            assert self.path == '/cloud/ocs/v2.php/core/apppassword'
            revoked = True
            return self.reply(200, dict(ocs=dict(meta=dict(status='ok', statuscode=200), data=[])))
        if self.command == 'PUT':
            assert self.path == target and self.headers['If-Match'] == tag == '"v1"'
            assert self.headers['Content-Type'].startswith('text/vcard')
            assert body == card.replace(b'+12025550101', b'+12025550109')
            tag, card = '"v2"', body
            return self.reply(204, b'', tag)
        if self.command == 'REPORT':
            assert self.path == book and self.headers['Depth'] == '1'
            assert b'addressbook-query' in body and b'FN' in body and b'ORG' in body
            assert b'Alex' in body and b'TEL' not in body and b'EMAIL' not in body
            summary = 'BEGIN:VCARD\nVERSION:3.0\nFN:Alex\nORG:Lab\nEND:VCARD\n'
            return self.respond([(target, f'<d:getetag>{tag}</d:getetag><a:address-data>{summary}</a:address-data>')])
        assert self.command == 'PROPFIND'
        assert self.headers['Depth'] == ('1' if self.path == home else '0')
        acl = '<d:current-user-privilege-set><d:privilege><d:all/></d:privilege></d:current-user-privilege-set>'
        props = '<d:resourcetype><d:collection/><a:addressbook/></d:resourcetype><d:displayname>Work</d:displayname>' + acl
        if self.path == dav:
            return self.respond([(dav, f'<d:current-user-principal><d:href>{principal}</d:href></d:current-user-principal>')])
        if self.path == principal:
            return self.respond([(principal, f'<a:addressbook-home-set><d:href>{home}</d:href></a:addressbook-home-set>')])
        if self.path == home:
            return self.respond([(home, ''), (book, props)])
        if self.path == book:
            return self.respond([(book, props)])
        assert self.path == target
        return self.respond([(target, f'<d:getetag>{tag}</d:getetag><d:resourcetype/>' + acl)])

    do_GET = do_DELETE = do_POST = do_PROPFIND = do_REPORT = do_PUT = execute


with http.server.HTTPServer(('127.0.0.1', 0), Contacts) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
