"""Isolated synthetic API. The only listener is a loopback socket."""
import base64
import http.server
import json
import pathlib
import re
import xml.etree.ElementTree as ET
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
subjectAltName = DNS:origin.test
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


base = 'https://origin.test:8443/cloud'
token = 'synthetic-poll-value-123456'
auth = 'Basic ' + base64.b64encode(b'alias@example.test:fixture-credential').decode()
dav = '/cloud/remote.php/dav/'
principal = dav + 'principals/users/id1/'
home = dav + 'calendars/id1/'
calendar = home + 'personal/'
series = calendar + 'weekly.ics'
invitation = calendar + 'invitation.ics'
acl = '<d:current-user-privilege-set><d:privilege><d:all/></d:privilege></d:current-user-privilege-set>'
collection = '<d:resourcetype><d:collection/><c:calendar/></d:resourcetype><d:displayname>Personal</d:displayname>'
user = f'<d:current-user-principal><d:href>{principal}</d:href></d:current-user-principal>'
ns = {'d': 'DAV:', 'c': 'urn:ietf:params:xml:ns:caldav'}


def event(fields):
    return ('BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//test//EN\nBEGIN:VEVENT\nDTSTAMP:20270102T000000Z\n'
            + fields + '\nEND:VEVENT\nEND:VCALENDAR\n').replace('\n', '\r\n')


items = {
    series: ('"w1"', event("""UID:week
SUMMARY:Review
DTSTART;TZID=America/Los_Angeles:20270307T090000
DTEND;TZID=America/Los_Angeles:20270307T100000
RRULE:FREQ=WEEKLY;COUNT=3;BYDAY=SU
X-TEAM:keep
BEGIN:VALARM
ACTION:DISPLAY
TRIGGER:-PT15M
DESCRIPTION:Reminder
END:VALARM""")),
    invitation: ('"i1"', event("""UID:invitation
SUMMARY:Planning
DTSTART:20270322T130000Z
DTEND:20270322T140000Z
SEQUENCE:5
ORGANIZER:mailto:host@example.test
ATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:guest@example.test
ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.test"""))
}
polls = 0
revoked = False


class Calendar(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, data=b'', **headers):
        payload = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        self.send_header('Content-Length', str(len(payload)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(payload)

    def rows(self, *entries):
        parts = ['<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">']
        for href, props in entries:
            parts.append(f'<d:response><d:href>{href}</d:href><d:propstat><d:prop>{props}</d:prop>'
                         '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>')
        self.reply(207, (''.join(parts) + '</d:multistatus>').encode())

    def find(self, body):
        assert self.headers['Depth'] == ('1' if self.path == home else '0')
        if self.path == dav:
            return self.rows((dav, user))
        if self.path == principal:
            props = f'<c:calendar-home-set><d:href>{home}</d:href></c:calendar-home-set>'
            if b'calendar-user-address-set' in body:
                props += ('<c:calendar-user-address-set><d:href>mailto:guest@example.test</d:href>'
                          '</c:calendar-user-address-set>')
            return self.rows((principal, props))
        if self.path == home:
            return self.rows((home, ''), (calendar, collection + acl), (home + 'hidden/', collection))
        if self.path == calendar:
            owner = user + f'<d:owner><d:href>{principal}</d:href></d:owner>' if b'owner' in body else ''
            return self.rows((calendar, collection + acl + owner))
        tag, _ = items[self.path]
        return self.rows((self.path, f'<d:getetag>{tag}</d:getetag><d:resourcetype/>' + acl))

    def report(self, body):
        assert self.path == calendar
        query = ET.fromstring(body)
        assert query.find('d:prop/d:getetag', ns) is not None
        if query.tag == '{' + ns['c'] + '}calendar-query':
            assert self.headers['Depth'] == '1'
            window = query.find('c:filter/c:comp-filter[@name="VCALENDAR"]/c:comp-filter[@name="VEVENT"]/c:time-range', ns)
            dates = (window.attrib['start'], window.attrib['end'])
            # Only the exact view windows and single-occurrence preflight probes.
            if dates in [('20270306T000000Z', '20270321T000000Z'), ('20270314T160000Z', '20270314T160001Z')]:
                names = [series]
            elif dates in [('20270322T000000Z', '20270323T000000Z'), ('20270322T130000Z', '20270322T130001Z')]:
                names = [invitation]
            else:
                assert dates in [('20270324T000000Z', '20270327T000000Z'), ('20270324T000000Z', '20270324T000001Z')]
                names = [name for name in items if name not in (series, invitation)]
            return self.rows(*[(name, f'<d:getetag>{items[name][0]}</d:getetag>') for name in names])
        assert query.tag == '{' + ns['c'] + '}calendar-multiget' and self.headers['Depth'] == '0'
        assert query.find('d:prop/c:calendar-data', ns) is not None
        assert query.find('d:prop/c:schedule-tag', ns) is not None
        name, = [node.text for node in query.findall('d:href', ns)]
        tag, data = items[name]
        schedule = '<c:schedule-tag>"schedule"</c:schedule-tag>' if name == invitation else ''
        return self.rows((name, f'<d:getetag>{tag}</d:getetag>{schedule}<c:calendar-data><![CDATA[{data}]]></c:calendar-data>'))

    def put(self, body):
        assert self.headers['Content-Type'].startswith('text/calendar')
        lines = body.splitlines()
        if self.path not in items:
            assert self.headers['If-None-Match'] == '*' and 'If-Match' not in self.headers
            assert re.fullmatch(re.escape(calendar) + r'[a-f0-9-]{36}\.ics', self.path)
            assert 'UID:' + self.path[len(calendar):-4] in lines and 'SUMMARY:Offsite' in lines
            assert 'DTSTART;VALUE=DATE:20270324' in lines and 'DTEND;VALUE=DATE:20270326' in lines
            assert 'ATTENDEE' not in body and 'ORGANIZER' not in body
            items[self.path] = ('"d1"', body)
            return self.reply(201, ETag='"d1"')
        before, _ = items[self.path]
        assert self.headers['If-Match'] == before and 'If-None-Match' not in self.headers
        if self.path == series:
            assert before == '"w1"' and lines.count('UID:week') == 2
            assert 'DTSTART;TZID=America/Los_Angeles:20270307T090000' in lines
            assert 'RRULE:FREQ=WEEKLY;COUNT=3;BYDAY=SU' in lines
            assert 'RECURRENCE-ID;TZID=America/Los_Angeles:20270314T090000' in lines
            assert 'DTSTART;TZID=America/Los_Angeles:20270314T111500' in lines
            assert lines.count('X-TEAM:keep') == lines.count('TRIGGER:-PT15M') == 2
            tag = '"w2"'
        elif self.path == invitation:
            assert before == '"i1"' and 'UID:invitation' in lines and 'SEQUENCE:5' in lines
            assert 'ORGANIZER:mailto:host@example.test' in lines and 'RSVP' not in body
            assert [line for line in lines if line.startswith('ATTENDEE')] == [
                'ATTENDEE;PARTSTAT=ACCEPTED:mailto:guest@example.test',
                'ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.test']
            tag = '"i2"'
        else:
            assert before == '"d1"' and 'STATUS:CANCELLED' in lines
            assert 'UID:' + self.path[len(calendar):-4] in lines
            tag = '"d2"'
        items[self.path] = (tag, body)
        self.reply(204, ETag=tag)

    def execute(self):
        global revoked, polls
        with open('methods', 'a') as audit:
            print(self.command, file=audit)
        assert self.headers['Host'] == 'origin.test:8443' and not revoked
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.command == 'POST':
            assert 'Authorization' not in self.headers
            if self.path == '/cloud/index.php/login/v2':
                return self.reply(200, dict(login=base+'/login/v2/flow/synthetic-browser-only-5678',
                                            poll=dict(endpoint=base+'/login/v2/poll', token=token)))
            assert self.path == '/cloud/login/v2/poll' and body == ('token='+token).encode()
            polls += 1
            if polls == 1:
                return self.reply(404)
            assert polls == 2
            return self.reply(200, dict(loginName='alias@example.test', appPassword='fixture-credential', server=base+'/'))
        assert polls == 2 and self.headers['Authorization'] == auth
        if self.command == 'GET':
            assert self.path == '/cloud/ocs/v1.php/cloud/user'
            return self.reply(200, dict(ocs=dict(meta=dict(status='ok', statuscode=100), data=dict(id='id1'))))
        if self.command == 'DELETE':
            assert self.path == '/cloud/ocs/v2.php/core/apppassword'
            revoked = True
            return self.reply(200, dict(ocs=dict(meta=dict(status='ok', statuscode=200), data=[])))
        if self.command == 'OPTIONS':
            assert self.path == calendar
            return self.reply(200, DAV='1, 3, calendar-access, calendar-auto-schedule')
        if self.command == 'PROPFIND':
            return self.find(body)
        if self.command == 'REPORT':
            return self.report(body)
        assert self.command == 'PUT'
        self.put(body.decode())

    do_GET = do_DELETE = do_POST = do_PROPFIND = do_REPORT = do_PUT = do_OPTIONS = execute


with http.server.HTTPServer(('127.0.0.1', 0), Calendar) as server:
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    print(server.server_port, flush=True)
    server.serve_forever()
