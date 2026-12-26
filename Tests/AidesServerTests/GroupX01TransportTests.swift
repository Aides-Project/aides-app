#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX01TransportTests {
    @Test func fixedQueriesUseOnlyAnonymousLoopbackAndCannotOutliveEligibility() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        server.currentDirectoryURL = root
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", "-c", Self.peer]
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR":root.appending(path: "state").path])
        let store = try await AidesService(host: host).store
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "anilist")
        let device = UUID()
        let grant = DataPurposeGrant(source:"synthetic",expiresAt:.now.addingTimeInterval(120),
            platform:[.display],user:[.display],resource:[.display],selection:[.display],sensitivity:[.display])
        func invoke(_ operation: String, _ input: CJ, caller: String = "view",
                    permitted: Bool = true) async throws -> CJ {
            let execution = CJ.object(["adapter":.string("host"),"version":.int(1),"capability":.string("service"),
                                         "action":.string("read"),"profile":.object(["id":.string("anilist")])])
            let descriptor = CJ.object(["id":.string(operation),"effects":.array([.string("read"),.string("outbound")]),
                                        "execution":execution,"availability":.array([.string("view")])])
            let request = HostRequest(input: input, operation: descriptor, execution: execution, settings: .object([:]),
                action:"read",capability:"service",caller:caller,profile:"anilist",binding:binding,device:device,
                id:UUID(),target:nil,directory:nil,host:host,store:store,selector:nil,localModel:nil,conditional:nil,
                check:{},credential:{ Issue.record("Anonymous reads cannot request credentials"); return nil },
                purposeGrant: permitted ? grant : nil)
            return try await ServiceHost.execute(request, adapters:[GroupX01.self], transport: transport)
        }

        let initial = CJ.object(["query":.string("River")])
        let first = try await invoke("searchanime", initial)
        let cursor = try #require(first["next"])
        let next = CJ.object(["query":.string("River"),"cursor":cursor])
        let second = try await invoke("searchanime", next)
        #expect(second["next"] == nil && second["titles"]?.list.first?["animeId"] == .string("102"))
        let selection = CJ.object(["animeId":.string("102")])
        let chosen = try await invoke("animedetails", selection)
        #expect(chosen["titles"]?.list.first?["url"] == .string("https://anilist.co/anime/102"))
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("animedetails",selection,permitted:false) }
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("searchanime",initial,caller:"widget") }
        await #expect(throws: ComponentAdapterError.denied) {
            try await invoke("searchanime",.object(["query":.string("River"),"mutation":.string("write")]))
        }
        let trace = try String(contentsOf:root.appending(path:"trace"),encoding:.utf8)
        #expect(trace == "page 1\npage 2\nselected\n")
    }

    // OS-assigned port, isolated short-lived CA, synthetic titles and request shape checks only.
    private static let peer = #"""
import http.server, json, pathlib, ssl, subprocess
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
subjectAltName=DNS:graphql.anilist.co
''')
def req(name,extra):
    openssl('req','-new','-newkey','rsa:2048','-nodes','-config','config','-subj','/CN='+name,
            '-keyout',name+'.key',*extra)
req('ca',['-x509','-days','2','-extensions','root','-out','ca.pem'])
openssl('x509','-in','ca.pem','-outform','DER','-out','ca.der')
req('graphql.anilist.co',['-out','leaf.csr'])
openssl('x509','-req','-in','leaf.csr','-days','2','-CA','ca.pem','-CAkey','ca.key','-CAcreateserial',
        '-extfile','config','-extensions','leaf','-out','leaf.pem')
context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain('leaf.pem','graphql.anilist.co.key')
class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def reply(self,obj,status=200):
        data=json.dumps(obj).encode()
        self.send_response(status)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_POST(self):
        assert self.path=='/' and self.headers['Host']=='graphql.anilist.co'
        assert self.headers['Content-Type']=='application/json'
        assert 'Authorization' not in self.headers and 'Cookie' not in self.headers
        doc=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert set(doc)=={'query','variables'}
        query,values=doc['query'],doc['variables']
        assert query.startswith('query Anime') and 'mutation' not in query
        assert 'type: ANIME, isAdult: false' in query and 'genres' in query and 'River' not in query
        row=dict(id=102,type='ANIME',isAdult=False,genres=['Drama'],title=dict(native='灯河'),
                 format='MOVIE',seasonYear=2032,siteUrl='https://untrusted.invalid')
        if 'AnimeByID' in query:
            assert values==dict(id=102)
            label='selected'
            result=dict(Media=row)
        else:
            page=values['page']
            assert page in [1,2] and values==dict(keyword='River',page=page,perPage=10)
            if page==1:
                row.update(id=101,format='TV',seasonYear=2030)
            label='page '+str(page)
            result=dict(Page=dict(media=[row],pageInfo=dict(currentPage=page,perPage=10,hasNextPage=page==1)))
        with P('trace').open('a') as f: print(label,file=f)
        self.reply(dict(data=result))
httpd=http.server.HTTPServer(('127.0.0.1',0),Peer)
httpd.socket=context.wrap_socket(httpd.socket,server_side=True)
print(httpd.server_port,flush=True)
httpd.serve_forever()
"""#
}
#endif
