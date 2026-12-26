#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DiscordFixture {
    let directory: URL
    let api: DiscordAPI

    func mode(_ value: String) throws {
        try value.write(to: directory.appending(path: "mode"), atomically: true, encoding: .utf8)
    }

    func trace() throws -> [String] {
        try String(contentsOf: directory.appending(path: "trace"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    static func run(extra: String = "", _ body: (DiscordFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.currentDirectoryURL = root
        process.arguments = ["-I", "-B", "-c", server + "\n" + extra + "\n" + launch]
        process.standardOutput = output
        try process.run()
        defer { stopLoopbackServer(process) }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let api = try DiscordAPI(bot: "47", token: String(repeating: "x", count: 32),
                                 transport: ServiceTransport(loopbackTestAnchor: anchor, port: port)) {}
        try await body(.init(directory: root, api: api))
    }

    private static let server = #"""
import json, subprocess, ssl, http.server
from pathlib import Path
def openssl(*args):
    subprocess.run(["/usr/bin/openssl",*args],check=True,capture_output=True)
Path("cfg").write_text("""[req]
distinguished_name=dn
[dn]
[root]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
[server]
basicConstraints=critical,CA:FALSE
extendedKeyUsage=serverAuth
subjectAltName=DNS:discord.com,DNS:gateway.discord.gg
""")
def request(name,*extra):
    openssl("req","-new","-newkey","rsa:2048","-nodes","-config","cfg","-subj","/CN="+name,
            "-keyout",name+".key",*extra)
request("ca","-x509","-days","1","-extensions","root","-out","ca.pem")
openssl("x509","-in","ca.pem","-outform","DER","-out","ca.der")
request("discord.com","-out","leaf.csr")
openssl("x509","-req","-in","leaf.csr","-days","1","-CA","ca.pem","-CAkey","ca.key",
        "-CAcreateserial","-extfile","cfg","-extensions","server","-out","leaf.pem")
tls=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("leaf.pem","discord.com.key")
def mark(value):
    with Path("trace").open("a") as f: print(value,file=f)
class Server(http.server.ThreadingHTTPServer):
    def handle_error(self,*args): mark("fixture-error")
class Peer(http.server.BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def reply(self,data,status=200):
        body=json.dumps(data).encode() if status!=204 else b""
        self.send_response(status)
        self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def call(self):
        assert self.headers["Host"]=="discord.com" and self.path.startswith("/api/v10/")
        assert self.headers["User-Agent"].startswith("DiscordBot ")
        path=self.path[9:]
        mode=Path("mode").read_text()
        body=None if self.command=="GET" else json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if path.startswith("interactions/"):
            assert "Authorization" not in self.headers and self.command=="POST"
            assert path.endswith("/isolated-interaction/callback") and body==dict(type=5,data=dict(flags=64))
            mark("defer")
            return self.reply({},204)
        if path=="webhooks/47/isolated-interaction/messages/@original":
            assert "Authorization" not in self.headers and self.command=="PATCH"
            assert body["allowed_mentions"]==dict(parse=[]) and body["content"].split()[0] in ("received","pending","unsubscribed")
            mark("ack")
            return self.reply({})
        assert self.headers["Authorization"]=="Bot "+"x"*32
        if self.command=="GET":
            if path=="users/@me": return self.reply(dict(id="48" if mode=="wrong" else "47",bot=True))
            if path=="applications/@me":
                return self.reply(dict(id="47",interactions_endpoint_url="set" if mode=="conflict" else None))
            if path=="gateway/bot":
                return self.reply(dict(url="wss://gateway.discord.gg/",shards=1,
                    session_start_limit=dict(remaining=1 if mode=="exhausted" else 50,reset_after=6401)))
            if path=="guilds/19": return self.reply(dict(id="19",owner_id="41",roles=[dict(id="19",permissions="3072")]))
            if path=="guilds/19/members/47": return self.reply(dict(user=dict(id="47",bot=True),roles=[]))
            if path=="guilds/19/members/48": return self.reply(dict(user=dict(id="48"),roles=[]))
            if path=="channels/24": return self.reply(dict(id="24",guild_id="19",type=0,
                permission_overwrites=[dict(id="47",type=1,allow="0",deny="2048")] if mode=="denied" else []))
            raise AssertionError()
        assert self.command=="POST" and path=="channels/24/messages"
        assert body==dict(content="Task completed.",flags=4,allowed_mentions=dict(parse=[]))
        mark("message")
        if mode=="lost": return
        if mode=="limited": return self.reply(dict(retry_after=8.25),429)
        if mode=="refused": return self.reply({},403)
        return self.reply(dict(id="96",channel_id="25" if mode=="moved" else "24",
            author=dict(id="47",bot=True),content=body["content"]))
    do_GET=do_POST=do_PATCH=call
"""#
    private static let launch = """
with Server(("127.0.0.1",0),Peer) as server:
    server.socket=tls.wrap_socket(server.socket,server_side=True)
    print(server.server_port,flush=True)
    server.serve_forever()
"""
}

struct GroupS07aAPITests {
    @Test func realTLSIdentityPermissionAndSingleApprovedPost() async throws {
        try await DiscordFixture.run { fixture in
            let api = fixture.api, peer = BotPeer(sender: "48", chat: "24", guild: "19")
            func post() async throws -> BotDeliveryResult {
                try await api.send("Task completed.", to: peer) {}
            }
            try fixture.mode("wrong")
            await #expect(throws: BotPumpFailure.self) { try await api.verify() }
            try fixture.mode("conflict")
            await #expect(throws: BotPumpFailure.self) { try await api.verify() }
            try fixture.mode("exhausted")
            do {
                try await api.requireIdentifyBudget()
                Issue.record("Exhausted session budget")
            } catch BotPumpFailure.retry(let seconds) { #expect(seconds == 7) }
            try fixture.mode("denied")
            await #expect(throws: (any Error).self) { try await post() }
            try fixture.mode("ok")
            await #expect(throws: (any Error).self) {
                try await api.send("Task completed.", to: peer) { throw ComponentAdapterError.denied }
            }
            guard case .accepted("96") = try await post() else { Issue.record("No receipt"); return }
            try fixture.mode("limited")
            guard case .rateLimited(9) = try await post() else { Issue.record("No wait"); return }
            try fixture.mode("refused")
            guard case .refused = try await post() else { Issue.record("No refusal"); return }
            try fixture.mode("moved")
            guard case .unknown = try await post() else { Issue.record("Changed channel"); return }
            try fixture.mode("lost")
            await #expect(throws: (any Error).self) { try await post() }
            #expect(try fixture.trace() == Array(repeating: "message", count: 5))
        }
    }

    @Test func cursorPinsResumeHost() throws {
        let cursor = try #require(DiscordCursor(session: "sample", sequence: 142,
            url: "wss://gateway-us-east1-b.discord.gg/"))
        let saved = cursor.checkpoint(gap: false)
        #expect(DiscordCursor(saved)?.sequence == 142)
        for target in ["wss://gateway.discord.gg@invalid.example", "wss://gateway.discord.gg/other",
                       "ws://gateway.discord.gg", "wss://gateway.discord.gg:443", "wss://gateway.discord.gg?url"] {
            #expect(DiscordCursor(session: "sample", sequence: 1, url: target) == nil)
        }
    }
}
#endif
