#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupXeroAuthFlowTests {
    private let client = String(repeating:"A",count:32)
    private let subject = String(repeating:"b",count:32)

    private func configuration(testing: Bool = true, expiry: Date = .now.addingTimeInterval(600),
                               repository: Int = 700, association: Bool = true) -> GroupXeroOAuth.Registration {
        var checks = Set(GroupXeroOAuth.Registration.Check.allCases)
        if !association { checks.remove(.associatedDomain) }
        return .init(clientID:client,repositoryID:repository,revision:3,testing:testing,checks:checks,expires:expiry)
    }

    @Test func closedUntilOfficialRegistration() throws {
        #expect(GroupXeroOAuth.installed.isEmpty)
        #expect(!XeroAppLink.isEnabled)
        #expect(throws:ComponentAdapterError.denied) { _ = try GroupXeroOAuth.profile(configuration()) }
        try XeroAppLink.$fixtureClientID.withValue(client) {
            for row in [configuration(testing:false),configuration(expiry:.distantPast),
                        configuration(repository:0),configuration(association:false)] {
                #expect(throws:ComponentAdapterError.denied) { _ = try GroupXeroOAuth.profile(row) }
            }
            let reviewed = GroupXeroOAuth.$fixture.withValue(configuration()) { GroupXeroOAuth.installed }
            let provider = try #require(reviewed.first)
            #expect(provider.id == "xero")
            #expect(provider.verifiesIdentity)
            #expect(provider.registeredClientID == client)
            #expect(provider.ecosystem?.reviewID == "xero.testing.3")
            #expect(throws:ComponentAdapterError.self) {
                try OAuthCallback(provider:provider,port:50620,expiry:.now + .seconds(30))
            }
        }
    }

    @Test func isolatedHTTPSCodeRotationAndExplicitWithdrawal() async throws {
        try await XeroAppLink.$fixtureClientID.withValue(client) {
            let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
            defer { try? FileManager.default.removeItem(at:root) }
            let worker = Process(), pipe = Pipe()
            worker.currentDirectoryURL = root
            worker.executableURL = URL(filePath:"/usr/bin/python3")
            worker.arguments = ["-I","-c",Self.fixture]
            worker.standardOutput = pipe
            try worker.run()
            defer { stopLoopbackServer(worker) }
            let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
            let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
            let transport = try ServiceTransport(loopbackTestAnchor:Data(contentsOf:root.appending(path:"ca.der")),port:port)
            func scenario(_ value: String) throws {
                try value.write(to:root.appending(path:"mode"),atomically:true,encoding:.utf8)
            }
            let provider = try GroupXeroOAuth.profile(configuration())
            let callback = try OAuthCallback(provider:provider,appLink:true,expiry:.now + .seconds(60))
            defer { callback.close() }
            var record: [String:CJ] = ["id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),
                "owner":.id(UUID()),"installation":.id(UUID()),"entry":.string("xero"),
                "declaration":.string("xero"),"origin":.string("https://api.xero.com"),"name":.string("Demo"),
                "subject":.string("oauth"),"method":.string("oauth"),"privateNetwork":.bool(false),
                "permissions":.array([.string("reports.read")])]
            let incomplete = try HostAccount.decode(.object(record))
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.begin(incomplete,callback:callback,transport:transport)
            }
            record["permissions"] = .array([.string("invoices.read")])
            let pending = try HostAccount.decode(.object(record))
            let (url,registration) = try await provider.begin(pending,callback:callback,transport:transport)
            let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            let challenge = OAuthProvider.challenge(callback.verifier)
            let expected = ["client_id":client,"response_type":"code","state":callback.state,
                "redirect_uri":"https://aides.dev/oauth/xero","code_challenge":challenge,
                "code_challenge_method":"S256","scope":"accounting.invoices.read offline_access openid"]
            #expect(url.absoluteString.hasPrefix("https://login.xero.com/identity/connect/authorize?"))
            #expect(items.count == expected.count && items.allSatisfy { expected[$0.name] == $0.value && $0.value != nil })
            let target = callback.redirect + "?code=synthetic&state=" + callback.state
            for rejected in [target + "&code=second",target + "&extra=bad",target + "x",
                             target + "&scope=accounting.invoices",target + "&session_state=",
                             target + "&iss=https://other.invalid",
                             target.replacingOccurrences(of:"aides.dev",with:"other.invalid")] {
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(rejected) }
            }
            let granted = target + "&scope=openid+offline_access+accounting.invoices.read&session_state=example"
            #expect(try callback.consume(granted) == .code("synthetic"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
            try challenge.write(to:root.appending(path:"challenge"),atomically:true,encoding:.utf8)
            try scenario("normal")
            let initial = try await provider.exchange(.code("synthetic",callback),account:pending,
                                                      registration:registration,transport:transport)
            let pin = try #require(initial.oauth), old = try #require(initial.refresh)
            #expect(pin.verifiedSubject == subject)
            #expect((pin.refreshExpiresAt ?? 0) > Int(Date.now.timeIntervalSince1970) + 59 * 86400)
            record["subject"] = .string(subject)
            let account = try HostAccount.decode(.object(record))
            #expect(provider.accepts(initial,for:account))
            let fresh = try await provider.exchange(.refresh(old),account:account,registration:pin,transport:transport)
            #expect(fresh.refresh != initial.refresh)
            #expect(provider.accepts(fresh,for:account))
            // Each synthetic scenario is isolated. Replay uses an independent
            // simulated token service response, never a spent live credential.
            for mode in ["other","mismatch","missing","repeat","excess","disconnected","alias"] {
                try scenario(mode)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.exchange(.refresh(old),account:account,registration:pin,transport:transport)
                }
            }
            try scenario("offline")
            await #expect(throws:ComponentAdapterError.unavailable) {
                try await provider.exchange(.refresh(old),account:account,registration:pin,transport:transport)
            }
            #expect(await provider.withdraw(fresh,for:account,transport:transport) == "unsupported")
            record["generation"] = .id(UUID())
            let stale = try HostAccount.decode(.object(record))
            #expect(await GroupXeroOAuth.withdraw(fresh,for:stale,provider:provider,transport:transport) == "unconfirmed")
            let interrupted = await GroupXeroOAuth.withdraw(fresh,for:account,provider:provider,transport:transport) {
                throw ComponentAdapterError.denied
            }
            #expect(interrupted == "unconfirmed")
            let receipt = root.appending(path:"withdraw")
            #expect(!FileManager.default.fileExists(atPath:receipt.path))
            try scenario("false200")
            #expect(await GroupXeroOAuth.withdraw(fresh,for:account,provider:provider,transport:transport) == "unconfirmed")
            try scenario("normal")
            #expect(await GroupXeroOAuth.withdraw(fresh,for:account,provider:provider,transport:transport) == "accepted")
            #expect(try String(contentsOf:receipt,encoding:.utf8) == "xx")
        }
    }

    private static let fixture = #"""
import base64, hashlib, http.server, json, pathlib, ssl, subprocess, time, urllib.parse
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
subjectAltName=DNS:identity.xero.com,DNS:api.xero.com
''')
def req(name,extra):
    openssl('req','-new','-newkey','rsa:2048','-nodes','-config','config','-subj','/CN='+name,
            '-keyout',name+'.key',*extra)
req('ca',['-x509','-days','2','-extensions','root','-out','ca.pem'])
openssl('x509','-in','ca.pem','-outform','DER','-out','ca.der')
req('leaf',['-out','leaf.csr'])
openssl('x509','-req','-in','leaf.csr','-days','2','-CA','ca.pem','-CAkey','ca.key','-CAcreateserial',
        '-extfile','config','-extensions','leaf','-out','leaf.pem')
context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain('leaf.pem','leaf.key')
def encode(value):
    return base64.urlsafe_b64encode(value).decode().rstrip('=')
class Peer(http.server.BaseHTTPRequestHandler):
    client='A'*32
    def log_message(self,*args): pass
    def reply(self,obj,status=200):
        data=b'' if obj is None else json.dumps(obj).encode()
        self.send_response(status)
        self.send_header('Content-Type','application/json; charset=utf-8')
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_POST(self):
        assert self.headers['Host']=='identity.xero.com' and 'xero-tenant-id' not in self.headers
        assert self.headers['Content-Type']=='application/x-www-form-urlencoded'
        fields=urllib.parse.parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode(),keep_blank_values=True)
        mode=P('mode').read_text()
        if self.path=='/connect/revocation':
            with P('withdraw').open('a') as f: f.write('x')
            assert self.headers['Authorization']=='Basic '+base64.b64encode((self.client+':').encode()).decode()
            assert fields=={'token':['rotated+refresh']}
            return self.reply({'error':'unexpected'} if mode=='false200' else None)
        assert self.path=='/connect/token' and 'Authorization' not in self.headers
        rotating=fields['grant_type']==['refresh_token']
        if rotating:
            assert fields==dict(client_id=[self.client],grant_type=['refresh_token'],refresh_token=['first.refresh'])
        else:
            verifier=fields.pop('code_verifier')
            assert len(verifier)==1 and encode(hashlib.sha256(verifier[0].encode()).digest())==P('challenge').read_text()
            assert fields==dict(client_id=[self.client],grant_type=['authorization_code'],code=['synthetic'],
                                redirect_uri=['https://aides.dev/oauth/xero'])
        now=int(time.time())
        claims=dict(iss='https://identity.xero.com',aud='https://identity.xero.com/resources',client_id=self.client,
                    sub=('c' if mode=='other' else 'b')*32,nbf=now,exp=now+1800,
                    scope=['openid','offline_access','accounting.invoices.read'],jti='new' if rotating else 'first')
        if mode=='excess': claims['scope'].append('accounting.invoices')
        token='header.'+encode(json.dumps(claims).encode())+'.synthetic'
        P('access').write_text(token)
        reply=dict(access_token=token,token_type='Bearer',expires_in=1800)
        if mode!='missing':
            reply['refresh_token']='rotated+refresh' if rotating and mode!='repeat' else 'first.refresh'
        return self.reply(reply)
    def do_GET(self):
        mode=P('mode').read_text()
        assert self.headers['Authorization']=='Bearer '+P('access').read_text()
        assert 'xero-tenant-id' not in self.headers
        if self.path=='/connect/userinfo':
            assert self.headers['Host']=='identity.xero.com'
            return self.reply({'sub':('c' if mode in ('other','mismatch') else 'b')*32})
        assert self.path=='/connections' and self.headers['Host']=='api.xero.com'
        if mode=='offline': return self.reply({},503)
        org=dict(id='65a516b0-bdbb-4a1a-9696-53a546610000',tenantType='ORGANISATION',
                 tenantId='23fa1d37-1e1e-42f0-8c9e-44699f132300',tenantName='Example')
        self.reply([] if mode=='disconnected' else [org,org] if mode=='alias' else [org])
httpd=http.server.HTTPServer(('127.0.0.1',0),Peer)
httpd.socket=context.wrap_socket(httpd.socket,server_side=True)
print(httpd.server_port,flush=True)
httpd.serve_forever()
"""#
}
#endif
