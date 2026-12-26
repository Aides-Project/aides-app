#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor DiscordReplay: DiscordStore {
    private let scope = BotScope(workspace: UUID(), area: UUID(), installation: UUID(),
                                 connection: UUID(), generation: UUID(), platform: "discord", bot: "47")
    private var ledger = BotLedger()
    private(set) var ready = 0
    private(set) var crash: Bool
    private(set) var statuses = [String]()
    var count: Int { ledger.messages.count }
    var consent: Bool { ledger.bindings.values.first?.consent == true }

    init(crash: Bool = false) {
        self.crash = crash
        let id = UUID()
        ledger.bindings[id] = BotBinding(id: id, scope: scope,
            peer: BotPeer(sender: "48", chat: "24", guild: "19"),
            since: .now.addingTimeInterval(-90), muted: false, consent: true)
    }
    func checkpoint() -> BotCheckpoint {
        ledger.streams[scope.key]?.checkpoint ?? BotCheckpoint(value: nil, gap: false)
    }
    func commit(_ events: [BotEvent], checkpoint: BotCheckpoint) throws -> [BotReceipt] {
        if crash, !events.isEmpty {
            crash = false
            throw ComponentAdapterError.failed
        }
        let row = ledger.streams[scope.key] ?? BotStream(key: scope.key, connection: scope.connection,
                                                        generation: scope.generation, updated: .now)
        let receipts = try ledger.commit(events, stream: row, checkpoint: checkpoint, now: .now)
        ledger = try JSONDecoder().decode(BotLedger.self, from: JSONEncoder().encode(ledger))
        statuses += receipts.map(\.status)
        return receipts
    }
    func canAcknowledge(_ event: BotEvent, receipt: BotReceipt) -> Bool {
        ledger.canAcknowledge(event, receipt: receipt, key: scope.key, now: .now)
    }
    func status(_ status: String, gap: Bool) {
        if status == "ready" { ready += 1 }
    }
}

struct GroupS07aGatewayTests {
    private let websocket = #"""
import hashlib, base64, time
class Peer(Peer):
    protocol_version="HTTP/1.1"
    def do_GET(self):
        if self.path!="/?v=10&encoding=json":
            self.close_connection=True
            return self.call()
        self.close_connection=True
        assert self.headers["Host"]=="gateway.discord.gg" and not self.headers.get("Authorization")
        mode=Path("mode").read_text()
        if mode=="redirect":
            self.send_response(302)
            self.send_header("Location","https://example.invalid")
            self.end_headers()
            mark("redirect")
            return
        key=self.headers["Sec-WebSocket-Key"]+"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        accept=base64.b64encode(hashlib.sha1(key.encode()).digest()).decode()
        self.send_response(101)
        self.send_header("Connection","Upgrade")
        self.send_header("Upgrade","websocket")
        self.send_header("Sec-WebSocket-Accept",accept)
        self.end_headers()
        def write(data,opcode=129):
            size=len(data)
            length=bytes([size]) if size<126 else b"\x7e"+size.to_bytes(2,"big")
            self.wfile.write(bytes([opcode])+length+data)
        def send(op,data=None,**kw):
            raw=json.dumps(dict(op=op,d=data,**kw)).encode()
            if kw.get("t")=="INTERACTION_CREATE":
                write(raw[:12],1)
                write(raw[12:],128)
            else: write(raw)
        def read():
            self.connection.settimeout(6)
            head=self.rfile.read(2)
            assert head[0]==129 and head[1]&128
            count=head[1]&127
            if count==126:count=int.from_bytes(self.rfile.read(2),"big")
            mask=self.rfile.read(4)
            return json.loads(bytes(b^mask[i%4] for i,b in enumerate(self.rfile.read(count))))
        send(10,dict(heartbeat_interval=1000 if mode=="timeout" else 41000))
        login=read()
        assert login['d']['token']=="x"*32
        if login["op"]==2:
            assert login["d"]["intents"]==0
            mark("identify")
            send(0,dict(user=dict(id="47",bot=True),application=dict(id="47"),
                session_id="sample",resume_gateway_url="wss://gateway.discord.gg"),s=1,t="READY")
        else:
            assert login["op"]==6 and login["d"]["session_id"]=="sample"
            mark("resume-"+str(login["d"]["seq"]))
        if mode=="hold":
            time.sleep(5)
            return
        if mode=="timeout":
            assert read()["op"]==1
            mark("silent")
            time.sleep(4)
            return
        if mode=="invalid":
            send(9,False)
            time.sleep(.2)
            return
        send(1)
        assert read()["op"]==1
        mark("heartbeat")
        send(11)
        def event(seq,command):
            stamp=(int(time.time()*1000)-1420070400000-25)<<22
            if command=="deliver":
                if not Path("stamp").exists():Path("stamp").write_text(str(stamp))
                stamp=Path("stamp").read_text()
            send(0,dict(type=2,id=str(stamp),application_id="47",version=1,context=0,token="isolated-interaction",
                authorizing_integration_owners={"0":"19"},guild_id="19",member=dict(user=dict(id="48")),
                channel_id="24",channel=dict(id="24",type=0),data=dict(name=command,type=1,id="76",
                    options=[dict(name="text",type=3,value="external data")] if command=="deliver" else [])),
                s=seq,t="INTERACTION_CREATE")
        if mode=="withdraw":
            event(4,"deliver")
            event(5,"unsubscribe")
            send(0,{},s=6,t="RESUMED")
        else:
            event(2,"deliver")
            if login["op"]==6:send(0,{},s=3,t="RESUMED")
        send(7)
        time.sleep(.4)
"""#

    @Test func atomicResumeAndPrivateAcknowledgement() async throws {
        try await DiscordFixture.run(extra: websocket) { fixture in
            let receiver = DiscordReplay(crash: true)
            func connect(_ mode: String) async throws {
                try fixture.mode(mode)
                try await DiscordGateway.run(fixture.api, receiver: receiver)
            }
            await #expect(throws: (any Error).self) { try await connect("crash") }
            #expect(await receiver.count == 0)
            #expect(DiscordCursor(await receiver.checkpoint())?.sequence == 1)
            #expect(try fixture.trace() == ["identify", "heartbeat", "defer"])
            await #expect(throws: ServiceTransportError.connection) { try await connect("retry") }
            #expect(await receiver.count == 1)
            #expect(DiscordCursor(await receiver.checkpoint())?.sequence == 3)
            await #expect(throws: ServiceTransportError.connection) { try await connect("withdraw") }
            #expect(await receiver.ready == 3)
            #expect(await receiver.statuses == ["received", "duplicate", "unsubscribed"])
            #expect(await receiver.count == 1)
            #expect(await receiver.consent == false)
            #expect(DiscordCursor(await receiver.checkpoint())?.sequence == 6)
            await #expect(throws: BotPumpFailure.self) { try await connect("invalid") }
            #expect(await receiver.checkpoint().gap)
            #expect(await receiver.checkpoint().value == nil)
            let trace = try fixture.trace()
            #expect(trace.filter { $0 == "ack" }.count == 2)
            #expect(trace.filter { $0.hasPrefix("resume") } == ["resume-1", "resume-3", "resume-6"])
            #expect(!trace.contains("fixture-error"))
        }
    }

    @Test func cancellationInterruptsAnIdleRead() async throws {
        try await DiscordFixture.run(extra: websocket) { fixture in
            try fixture.mode("hold")
            let receiver = DiscordReplay()
            let task = Task { try await DiscordGateway.run(fixture.api, receiver: receiver) }
            defer { task.cancel() }
            for _ in 0..<100 {
                if await receiver.ready > 0 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await receiver.ready == 1)
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(start.duration(to: .now) < .seconds(2))
        }
    }

    @Test func failedUpgradeAndLostHeartbeat() async throws {
        try await DiscordFixture.run(extra: websocket) { fixture in
            let receiver = DiscordReplay()
            try fixture.mode("redirect")
            await #expect(throws: (any Error).self) {
                try await DiscordGateway.run(fixture.api, receiver: receiver)
            }
            #expect(await receiver.ready == 0)
            try fixture.mode("timeout")
            await #expect(throws: ServiceTransportError.timeout) {
                try await DiscordGateway.run(fixture.api, receiver: receiver)
            }
            #expect(try fixture.trace() == ["redirect", "identify", "silent"])
        }
    }
}
#endif
