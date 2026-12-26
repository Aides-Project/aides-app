#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS16TransportTests {
    @Test func readOnlyTLSReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        server.currentDirectoryURL = root
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", "-B", "-c", Self.peer]
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let output = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        let ca = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: ca, port: port)
        let endpoint = try ServiceEndpoint(official: SentryScope.origin)
        let account = try HostAccount.decode(.object([
            "id": .id(UUID()), "generation": .id(UUID()), "workspace": .id(UUID()), "owner": .id(UUID()),
            "installation": .id(UUID()), "entry": .string("sentry"), "declaration": .string("sentry"),
            "origin": .string(SentryScope.origin), "name": .string("Fixture"), "subject": .string("12"),
            "method": .string("token"), "privateNetwork": .bool(false), "permissions": .array([.string("event.read")])
        ]))
        let scope = try SentrySample.scope("detail", ["id": "77", "version": "1.2.3"], resource: SentrySample.mapped)
        let api = SentryRead(scope: scope, now: SentrySample.now) { path, query in
            let plan = try ServiceCommand.get.prepare(on: endpoint, path: path, action: "read", headers: [:], profile: "sentry")
            var url = try endpoint.url(segments: path, query: query, trailingSlash: true)
            var headers = plan.headers
            try ServiceCredentials.apply("synthetic-only", account: account, endpoint: endpoint, url: &url,
                                         headers: &headers, method: plan.method)
            return try await transport.send(endpoint, url: url, method: plan.method, headers: headers, limit: 1 << 20)
        }
        let reply = try await GroupS16.run(api, generation: account.generation)
        let row = try #require(reply["items"]?.list.first)
        #expect(row["id"] == .string("77") && row["association"] == .string("deployment"))
        #expect(row["firstRelease"] == .string("1.2.3"))
        #expect(!String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains("synthetic-only"))
        for command in [ServiceCommand.delete, .put(Data()), .post(.object([:])), .patch(.object([:]))] {
            #expect(throws: ComponentAdapterError.denied) {
                try command.prepare(on: endpoint, path: api.base, action: "read", headers: [:], profile: "sentry")
            }
        }
        try await pairedRead(root, transport: transport)
        try Data().write(to: root.appending(path: "redirect"))
        await #expect(throws: ServiceTransportError.redirect) { try await api.detail() }
        let calls = try String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n") == ["list", "next", "detail", "latest", "list", "next", "list", "next", "redirect"])
    }

    /// One ephemeral TLS peer. Only symbolic request names are retained.
    private static let peer = #"""
import http.server, json, pathlib, ssl, subprocess
from urllib.parse import parse_qs, urlsplit
P = pathlib.Path
def openssl(*args):
    subprocess.run(['/usr/bin/openssl',*args],check=True,capture_output=True)
P('config').write_text('''[req]
distinguished_name=dn
[dn]
[root]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
[leaf]
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=DNS:sentry.io
''')
def req(name,extra):
    openssl('req','-new','-newkey','rsa:2048','-nodes','-config','config','-subj','/CN='+name,
            '-keyout',name+'.key',*extra)
req('ca',['-x509','-days','2','-extensions','root','-out','ca.pem'])
openssl('x509','-in','ca.pem','-outform','DER','-out','ca.der')
req('sentry.io',['-out','leaf.csr'])
openssl('x509','-req','-in','leaf.csr','-days','2','-CA','ca.pem','-CAkey','ca.key','-CAcreateserial',
        '-extfile','config','-extensions','leaf','-out','leaf.pem')
context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain('leaf.pem','sentry.io.key')
P('ca.key').unlink()
P('sentry.io.key').unlink()
class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_GET(self):
        assert self.headers['Host']=='sentry.io' and self.headers['Authorization']=='Bearer synthetic-only'
        assert 'Cookie' not in self.headers and 'Content-Length' not in self.headers
        url=urlsplit(self.path)
        args=parse_qs(url.query,strict_parsing=True)
        assert args['environment']==['production']
        root='/api/0/organizations/12/issues/'
        row=dict(id='77',status='unresolved',substatus='ongoing',issueCategory='error',
                 firstSeen='2026-10-11T00:00:00Z',lastSeen='2027-01-14T07:00:00Z',
                 count='100',project=dict(id='34'),title="private")
        headers={}
        if P('redirect').exists():
            name='redirect'
            data={}
            headers['Location']='https://example.invalid/unapproved'
        elif url.path==root:
            assert args['project']==['34'] and args['shortIdLookup']==['0']
            assert args['query']==['is:unresolved issue.category:error first-release:"1.2.3"']
            if 'cursor' in args:
                assert args['cursor']==['0:1:0']
                name='next'
                data=[row]
            else:
                name='list'
                data=[dict(row,id='76')]
                headers['Link']='<https://sentry.io'+root+'?cursor=0:1:0>; rel="next"; results="true"; cursor="0:1:0"'
        elif url.path==root+'77/':
            name='detail'
            data=dict(row,firstRelease=dict(version='1.2.3',projects=[dict(id=34)]))
        else:
            assert url.path==root+'77/events/latest/' and 'start' in args and 'end' in args
            name='latest'
            data=dict(groupID='77',eventID='7'*32,entries=[],dateCreated='2027-01-14T07:00:00Z',
                      tags=[dict(key='environment',value='production'),dict(key='release',value='a'*40)])
        body=json.dumps(data).encode()
        with P('calls').open('a') as file: print(name,file=file)
        self.send_response(302 if name=='redirect' else 200)
        for key,value in headers.items(): self.send_header(key,value)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)
httpd=http.server.HTTPServer(('127.0.0.1',0),Peer)
httpd.socket=context.wrap_socket(httpd.socket,server_side=True)
print(httpd.server_port,flush=True)
httpd.serve_forever()
"""#
}
#endif
