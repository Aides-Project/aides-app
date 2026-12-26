"""Isolated synthetic API. The only listener is a loopback socket."""
from urllib.parse import quote, unquote
import base64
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
token = 'synthetic-host-only-1234'
browser = 'synthetic-browser-only-5678'
auth = 'Basic ' + base64.b64encode(b'alias@example.test:synthetic-credential').decode()
polls = 0
files = {'notes.txt':'143'}

class Nextcloud(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data=None):
        payload = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def workspace(self):
        root = '/cloud/remote.php/dav/files/id1/Work%20Space'
        history = '/cloud/remote.php/dav/versions/id1/versions/143'
        tag = '"file-v2"'
        target = self.path.rstrip('/')
        if target.startswith(root + '/status-'):
            assert self.command == 'PROPFIND' and self.headers['Depth'] == '1'
            status = int(target.rsplit('-', 1)[1])
            assert status in (401, 403, 404, 405, 429, 501, 503)
            self.send_response(status)
            self.send_header('Retry-After', '37')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        assert target in (root, root+'/notes.txt', root+'/copy.txt', root+'/moved.txt', history)
        item = target.rsplit('/', 1)[-1]
        if self.command == 'GET':
            assert target == root+'/notes.txt' and item in files
            assert self.headers['If-Match'] == tag
            self.send_response(200)
            self.send_header('Content-Length', '9')
            self.send_header('ETag', tag)
            self.end_headers()
            self.wfile.write(b'file-body')
            return
        if self.command == 'HEAD':
            assert target == root+'/notes.txt'
            assert self.headers['If-Match'] and self.headers['If-Match'] != tag
            return self.reply(412, b'')
        if self.command in ('COPY', 'MOVE'):
            assert target == root+'/notes.txt' and item in files
            assert self.headers['If-Match'] == tag and self.headers['Overwrite'] == 'F'
            new = 'copy.txt' if self.command == 'COPY' else 'moved.txt'
            assert self.headers['Destination'] == 'https://origin.test:8443'+root+'/'+new
            assert new not in files
            files[new] = '144' if new == 'copy.txt' else '143'
            if self.command == 'MOVE':
                del files[item]
            return self.reply(201, b'')
        assert self.command == 'PROPFIND'
        if target not in (root, history) and item not in files:
            return self.reply(404)
        depth = self.headers['Depth']
        assert depth in ['0', '1']

        def row(key, id_):
            kind = '<d:collection/>' if id_ is None else ''
            identity = f'<oc:fileid>{id_}</oc:fileid>' if id_ else ''
            return f"""<d:response><d:href>{key}</d:href><d:propstat><d:prop>
                <d:resourcetype>{kind}</d:resourcetype>{identity}
                <d:getcontentlength>9</d:getcontentlength><d:getetag>{tag}</d:getetag>
                <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified>
                <d:current-user-privilege-set><d:privilege><d:all/></d:privilege></d:current-user-privilege-set>
                </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"""

        if target == history:
            assert depth == '1' and 'notes.txt' in files
            content = row(history+'/', None) + row(history+'/1740000000', '143')
        elif target == root:
            content = row(root+'/', None)
            if depth == '1':
                content += ''.join(row(root+'/'+k, v) for k, v in files.items())
        else:
            assert depth == '0'
            content = row(target, files[item])
        return self.reply(207, ('<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">'
                                + content + '</d:multistatus>').encode())

    def execute(self):
        global polls
        assert self.headers['Host'] == 'origin.test:8443'
        data = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.command == 'POST':
            assert not self.headers.get('Authorization')
            if self.path == '/cloud/index.php/login/v2':
                assert not data and self.headers['User-Agent'] == 'Aides'
                polls = 0
                return self.reply(200, dict(login=base+'/login/v2/flow/'+browser,
                                             poll=dict(endpoint=base+'/login/v2/poll', token=token)))
            assert self.path == '/cloud/login/v2/poll'
            assert self.headers['Content-Type'] == 'application/x-www-form-urlencoded'
            assert data == ('token='+token).encode()
            polls += 1
            if polls == 1:
                return self.reply(404)
            assert polls == 2
            return self.reply(200, dict(loginName='alias@example.test', appPassword='synthetic-credential',
                                        server=base+'/'))
        if self.command == 'DELETE' and self.headers.get('Authorization') != auth:
            return self.reply(403)
        assert self.headers['Authorization'] == auth
        if self.path.startswith(('/cloud/remote.php/dav/files/id1/Work%20Space', '/cloud/remote.php/dav/versions/')):
            return self.workspace()
        if self.command == 'PROPFIND':
            assert self.path == '/cloud/remote.php/dav/files/id1/' and self.headers['Depth'] == '1'
            assert b'current-user-privilege-set' in data
            rows = []
            for child in ['', 'Work%20Space/', 'file.txt', 'denied/']:
                kind = '' if child.endswith('.txt') else '<d:collection/>'
                access = '' if child == 'denied/' else '<d:privilege><d:read/></d:privilege>'
                rows.append(f"""<d:response><d:href>{self.path}{child}</d:href><d:propstat><d:prop>
                 <d:resourcetype>{kind}</d:resourcetype>
                 <d:current-user-privilege-set>{access}</d:current-user-privilege-set></d:prop>
                 <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>""")
            return self.reply(207, ('<d:multistatus xmlns:d="DAV:">'+''.join(rows)+'</d:multistatus>').encode())
        assert self.headers['OCS-APIRequest'] == 'true' and self.headers['Accept'] == 'application/json'
        if self.command == 'GET':
            assert self.path == '/cloud/ocs/v1.php/cloud/user'
            return self.reply(200, dict(ocs=dict(meta=dict(status='ok',statuscode=100),data=dict(id='id1'))))
        assert self.command == 'DELETE' and self.path == '/cloud/ocs/v2.php/core/apppassword'
        return self.reply(200, dict(ocs=dict(meta=dict(status='ok',statuscode=200),data=[])))

    do_GET = do_DELETE = do_POST = do_PROPFIND = do_HEAD = do_COPY = do_MOVE = execute

with http.server.HTTPServer(('127.0.0.1', 0), Nextcloud) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
