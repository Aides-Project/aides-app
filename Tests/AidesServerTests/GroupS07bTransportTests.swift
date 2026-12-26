#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS07bTransportTests {
    @Test func parseOnlyDefinitiveReplies() throws {
        func decode(_ status: Int, _ text: String) throws -> CJ {
            try TelegramAPI.result(.init(status:status,headers:[:],body:Data(text.utf8)),token:"synthetic")
        }
        for text in [#"{"ok":true,"result":"synthetic"}"#,
                     #"{"ok":true,"result":[],"result":2}"#,
                     #"{"ok":true,"result":{"message_id":1.00000000000000000001}}"#,
                     #"{"ok":true,"result":[],"error_code":409}"#] {
            #expect(throws:ComponentAdapterError.invalid) { try decode(200,text) }
        }
        #expect(throws:ComponentAdapterError.invalid) { try decode(429,#"{"ok":true,"result":[]}"#) }
        #expect(throws:ComponentAdapterError.unavailable) { try decode(500,#"{"ok":false,"error_code":500}"#) }
        do {
            _ = try decode(401,#"{"ok":false,"error_code":401}"#)
            Issue.record("Unauthorized token was accepted")
        } catch BotPumpFailure.paused {}
        let reply: CJ = .object(["from":.object(["id":.number(47),"is_bot":.bool(true)]),
                                 "chat":.object(["type":.string("private"),"id":.number(52)]),
                                 "message_id":.number(10),"text":.string("approved")])
        for (target,bot,text) in [(52,47,"changed"), (51,47,"approved"), (52,48,"approved")] {
            guard case .unknown = TelegramAPI.receipt(reply,destination:target,bot:bot,text:text) else {
                Issue.record("An inconsistent delivery cannot be accepted"); return
            }
        }
    }

    @Test func isolatedProviderAndHostLedger() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let worker = Process(), pipe = Pipe()
        worker.currentDirectoryURL = root
        worker.executableURL = URL(filePath:"/usr/bin/python3")
        worker.arguments = ["-I","-c",Self.provider]
        worker.standardOutput = pipe
        try worker.run()
        defer { stopLoopbackServer(worker) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        let token = "47:" + String(repeating:"x",count:32)
        let api = try TelegramAPI(subject:"47",token:token,transport:transport,check:{})
        func mode(_ value: String) throws {
            try value.write(to:root.appending(path:"mode"),atomically:true,encoding:.utf8)
        }
        func trace() throws -> [String] {
            try String(contentsOf:root.appending(path:"trace"),encoding:.utf8).components(separatedBy:.newlines)
        }
        try mode("wrong")
        do { try await api.verify(checkWebhook:true); Issue.record("Wrong bot") } catch BotPumpFailure.paused {}
        try mode("webhook")
        do { try await api.verify(checkWebhook:true); Issue.record("Stole webhook") } catch BotPumpFailure.conflict {}
        try mode("busy")
        try await api.verify(checkWebhook:true)
        let time = Date.now
        let now = Int(time.timeIntervalSince1970)
        let scope = BotScope(workspace:UUID(),area:UUID(),installation:UUID(),connection:UUID(),
                             generation:UUID(),platform:"telegram",bot:"47")
        let stream = BotStream(key:scope.key,connection:scope.connection,generation:scope.generation,updated:time)
        let cursor = TelegramCursor(stream.checkpoint,now:now)
        do { _ = try await api.poll(cursor,draining:true); Issue.record("Stole consumer") } catch BotPumpFailure.conflict {}
        try mode("receive")
        // Interrupted before commit. Restart without an offset, then commit
        // the full batch, including one unsupported update.
        _ = try await api.poll(cursor,draining:true)
        let batch = try await api.poll(cursor,draining:true)
        let event = try #require(batch.events.first)
        #expect(batch.events.count == 1)
        var ledger = BotLedger()
        let binding = BotBinding(id:UUID(),scope:scope,peer:event.peer,since:time.addingTimeInterval(-90),muted:false,consent:true)
        ledger.bindings[binding.id] = binding
        let saved = try #require(cursor.checkpoint(maximum:batch.maximum,now:now))
        let receipts = try ledger.commit(batch.events,stream:stream,checkpoint:saved,now:.now)
        let receipt = try #require(receipts.first)
        #expect(ledger.canAcknowledge(event,receipt:receipt,key:scope.key,now:.now))
        #expect(ledger.messages.count == 1)
        // Lost connection immediately after commit. Use only persisted state.
        ledger = try JSONDecoder().decode(BotLedger.self,from:JSONEncoder().encode(ledger))
        let restored = try #require(ledger.streams[scope.key])
        let replay = try ledger.commit(batch.events,stream:restored,checkpoint:saved,now:.now)
        #expect(replay.first?.status == "duplicate")
        #expect(ledger.messages.count == 1)
        let next = TelegramCursor(restored.checkpoint,now:now)
        #expect(next.offset == 44)
        let idle = try await api.poll(next,draining:false)
        #expect(idle.maximum == nil)
        let rule = try ledger.outbox.subscribe(binding,approval:UUID(),event:.projectCompleted,
            fields:"status",template:"status.en",duration:"1h",now:.now)
        let plan = try ledger.outbox.intent(binding,approval:UUID(),subscription:rule.id,
            event:"project.completed",eventID:"project-1",body:"Project completed.",message:nil,now:.now)
        try ledger.outbox.enqueue(plan,now:.now)
        try ledger.outbox.claim(plan,now:.now)
        let sent = try await api.send(plan.body,to:event.peer,beforeWrite:{})
        let delivery = try ledger.outbox.finish(plan,result:sent,now:.now)
        #expect(delivery.status == .sent)
        #expect(delivery.messageID == "92")
        #expect(throws:ComponentAdapterError.conflict) { try ledger.outbox.enqueue(plan,now:.now) }
        await #expect(throws:ComponentAdapterError.denied) {
            _ = try await api.send("Project completed.",to:event.peer) { throw ComponentAdapterError.denied }
        }
        try mode("limit")
        guard case .rateLimited(17) = try await api.send(plan.body,to:event.peer,beforeWrite:{}) else {
            Issue.record("Missing server backoff"); return
        }
        try mode("lost")
        await #expect(throws:ServiceTransportError.self) {
            _ = try await api.send(plan.body,to:event.peer,beforeWrite:{})
        }
        try mode("unsubscribe")
        let removed = try await api.poll(next,draining:false)
        let command = try #require(removed.events.first)
        let change = try ledger.accept(command,key:scope.key,now:.now)
        #expect(change.status == "unsubscribed")
        #expect(ledger.outbox.subscriptions.isEmpty)
        #expect(ledger.bindings[binding.id]?.consent == false)
        let requests = try trace()
        #expect(requests.filter { $0 == "sendMessage" }.count == 3)
        #expect(requests.filter { $0.hasPrefix("getUpdates") } == [
            "getUpdates none","getUpdates none","getUpdates none","getUpdates 44","getUpdates 44"])
        #expect(requests.allSatisfy { !$0.contains(token) })
    }

    // Isolated certificate, OS-assigned loopback port, synthetic peers, no
    // HTTP body or credential-bearing path in the capture or error stream.
    private static let provider = #"""
import http.server, json, pathlib, ssl, subprocess, time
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
subjectAltName=DNS:api.telegram.org
''')
def req(name,extra):
    openssl('req','-new','-newkey','rsa:2048','-nodes','-config','config','-subj','/CN='+name,
            '-keyout',name+'.key',*extra)
req('ca',['-x509','-days','2','-extensions','root','-out','ca.pem'])
openssl('x509','-in','ca.pem','-outform','DER','-out','ca.der')
req('api.telegram.org',['-out','leaf.csr'])
openssl('x509','-req','-in','leaf.csr','-days','2','-CA','ca.pem','-CAkey','ca.key','-CAcreateserial',
        '-extfile','config','-extensions','leaf','-out','leaf.pem')
context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain('leaf.pem','api.telegram.org.key')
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
        method=self.path.rsplit('/',1)[-1]
        assert self.path=='/bot47:'+'x'*32+'/'+method and self.headers['Host']=='api.telegram.org'
        assert method in ['getMe','getWebhookInfo','getUpdates','sendMessage']
        assert 'Authorization' not in self.headers
        data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        mode=P('mode').read_text()
        with P('trace').open('a') as f:
            print(method+(' '+str(data.get('offset','none')) if method=='getUpdates' else ''),file=f)
        if method=='getMe':
            assert data=={}
            result=dict(id=48 if mode=='wrong' else 47,is_bot=True)
        elif method=='getWebhookInfo':
            assert data=={}
            result=dict(url='https://example.invalid' if mode=='webhook' else '')
        elif method=='getUpdates':
            assert data['allowed_updates']==['message'] and data['limit']==20
            assert data['timeout']==(1 if 'offset' not in data else 25)
            if mode=='busy': return self.reply(dict(ok=False,error_code=409),409)
            message={'message_id':7,'chat':dict(id=52,type='private'),'from':dict(id=52,is_bot=False),
                     'date':int(time.time())-1,'text':'/deliver test'}
            result=[dict(update_id=42,message=message),dict(update_id=43,edited_message=message)]
            if 'offset' in data:
                result=[]
                if mode=='unsubscribe':
                    message['text']='/unsubscribe'
                    result=[dict(update_id=44,message=message)]
        else:
            assert data==dict(chat_id=52,text='Project completed.',protect_content=True,
                              link_preview_options=dict(is_disabled=True))
            if mode=='lost': return
            if mode=='limit': return self.reply(dict(ok=False,error_code=429,parameters=dict(retry_after=17)),429)
            result={'message_id':92,'chat':dict(id=52,type='private'),'from':dict(id=47,is_bot=True),'text':data['text']}
        self.reply(dict(ok=True,result=result))
httpd=http.server.HTTPServer(('127.0.0.1',0),Peer)
httpd.socket=context.wrap_socket(httpd.socket,server_side=True)
print(httpd.server_port,flush=True)
httpd.serve_forever()
"""#
}
#endif
