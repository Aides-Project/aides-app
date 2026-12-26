#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct GroupMetImageRPCTests {
    private static let peer = #"""
from pathlib import Path
import sys
sys.path.insert(0, ".")
import met_tls as fixture
class Peer(fixture.Handler):
    def do_GET(self):
        assert "Authorization" not in self.headers and "Cookie" not in self.headers
        assert self.headers.get("User-Agent","").startswith("Aides/")
        mode = Path("mode").read_text()
        if self.headers["Host"] == "collectionapi.metmuseum.org":
            assert self.path == "/public/collection/v1/objects/17"
            assert self.headers["Accept"] == "application/json"
            fixture.trace("detail")
            image = "https://images.metmuseum.org/CRDImages/dp/web-large/test.jpg"
            if mode == "bad-origin": image = "https://example.invalid/image.jpg"
            return self.reply(200, dict(objectID=17, title="Study", creditLine="Example gift",
                metadataDate="2026-01-01T00:00:00Z", isPublicDomain=mode!="closed",
                objectURL="https://www.metmuseum.org/art/collection/search/17",
                rightsAndReproduction="", primaryImageSmall=image))
        host = self.headers["Host"]
        assert host in ["images.metmuseum.org", "images2.metmuseum.org"]
        assert self.path == "/CRDImages/dp/web-large/test.jpg" and self.headers["Accept"] == "image/jpeg"
        fixture.trace("image" if host == "images.metmuseum.org" else "mirror")
        if mode in ("redirect", "another", "again") or (mode == "mirror" and host == "images.metmuseum.org"):
            self.send_response(302)
            target = "https://images2.metmuseum.org" + self.path
            if mode == "redirect": target = "https://example.invalid/image.jpg"
            if mode == "another": target = target.replace("test.jpg", "different.jpg")
            self.send_header("Location",target)
            self.send_header("Content-Length","0")
            self.end_headers()
            return
        if mode == "change":
            Path("mode").write_text("closed")
        if mode == "hold":
            import time
            Path("hold").touch()
            for _ in range(600):
                if not Path("hold").exists(): break
                time.sleep(0.01)
        data = Path("fixture.jpg").read_bytes()
        self.send_response(200)
        self.send_header("Content-Type","image/jpeg")
        self.send_header("Content-Length",str(len(data)))
        self.end_headers()
        self.wfile.write(data)
fixture.Handler = Peer
fixture.serve()
"""#

    private static func archive() -> LocalImport {
        let manifest = #"""
        {"id":"art","name":"Art","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"met","name":"Met","entry":"connector/met.json"}],
         "views":[{"id":"met","name":"Art","entry":"views/met.json","requires":["connector:met"]}]}
        """#
        let connector = #"""
        {"operations":[{"id":"object","name":"Detail","availability":["view"],"effects":["read","outbound"],
         "input":{"type":"object","properties":{"objectID":{"type":"string"}},"required":["objectID"]},
         "output":{"type":"object"},
         "execution":{"adapter":"host","capability":"service","version":1,"action":"read","profile":{"id":"met"}}}]}
        """#
        let page = #"""
        {"title":"Art","actions":[{"id":"object","operation":"object","input":{"objectID":"17"}}],
         "layout":[{"type":"button","action":"object"}]}
        """#
        return LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/met.json": Data(connector.utf8), "views/met.json": Data(page.utf8)])
    }

    @Test func pinnedTLSAndPairedReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        // Reuse the isolated issuer and listener. Only the temporary fixture
        // names these two hosts. No system trust settings or external DNS.
        let issuer = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/standard_oauth.py")
        try String(contentsOf: issuer, encoding: .utf8)
            .replacingOccurrences(of: "DNS:auth.example.com,DNS:api.example.com",
                                  with: "DNS:collectionapi.metmuseum.org,DNS:images.metmuseum.org,DNS:images2.metmuseum.org")
            .write(to: root.appending(path: "met_tls.py"), atomically: true, encoding: .utf8)
        try GroupMetImageFetchTests.jpeg().write(to: root.appending(path: "fixture.jpg"))
        func mode(_ value: String) throws {
            try value.write(to: root.appending(path: "mode"), atomically: true, encoding: .utf8)
        }
        func log() throws -> [String] {
            try String(contentsOf: root.appending(path: "calls"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
        try mode("ok")
        let server = Process(), output = Pipe()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.currentDirectoryURL = root
        server.arguments = ["-I", "-B", "-c", Self.peer]
        server.standardOutput = output
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let transport = ServiceTransport(loopbackTestAnchor: try Data(contentsOf: root.appending(path: "ca.der")), port: port)
        let delivery = ComponentDelivery(testHostHandler: { request in
            try await ServiceHost.execute(request, transport: transport)
        })
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        let area = Area(name: "Gallery", icon: .book, sortOrder: 0)
        let first = PairedDevice(name: "First"), second = PairedDevice(name: "Second")
        try await service.store.update { state in
            state.app.devices += [first, second]
            state.app.areas.append(area)
            state.contextRevision = state.contextRevision ?? 0
            state.revise()
        }
        let token = UUID()
        try Self.archive().stage(in: host.directory, id: token)
        let before = await service.store.snapshot()
        let workspace = try #require(before.workspaceID)
        let installation = try await gateway.manage(.object([
            "action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement]), device: first.id, service: service)
        let installationID = try installation.field("installation")
        let (binding, page) = try await service.store.update { state -> (ComponentBinding, ComponentBinding) in
            state.components.areaMembers = [area.id: [installationID]]
            try state.saveBinding(.object(["installation": .string(installationID), "area": .id(area.id),
                "kind": .string("connector"), "entry": .string("met"), "dataPurposes": .array([.string("display")]),
                "operations": .array([.string("object")])]), registry: registry, device: first.id)
            let binding = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .string(installationID), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("met"), "connector": .id(binding.id)]), registry: registry, device: first.id)
            state.revise()
            return (binding, try #require(state.bindings?.last))
        }
        func open(_ device: UUID, reviewer: UUID) async throws -> [String:CJ] {
            let id = UUID()
            let base: [String:CJ] = ["binding": .id(page.id), "area": .id(area.id), "version": .int(page.version),
                                     "workspaceID": .id(workspace), "approval": .id(id)]
            var invoke = base
            invoke["approval"] = nil
            invoke["action"] = .string("invoke")
            invoke["operation"] = .string("object")
            invoke["requestID"] = .id(id)
            invoke["input"] = .object(["objectID": .string("17")])
            invoke["source"] = .string("object")
            invoke["readOnly"] = .bool(false)
            invoke["hostCapabilities"] = HostCapability.advertisement
            let waiting = try await service.invokePage(.object(invoke), device: device, delivery: delivery)
            try #require(waiting["status"] == .string("waiting"))
            var approval = base
            approval["action"] = .string("approve")
            approval["hostCapabilities"] = HostCapability.advertisement
            if reviewer != device {
                var inspect = approval
                inspect["inspect"] = .bool(true)
                let review = try await service.invokePage(.object(inspect), device: reviewer)
                approval["reviewDigest"] = review["reviewDigest"]
            }
            approval["allow"] = .bool(true)
            var result = try await service.invokePage(.object(approval), device: reviewer, delivery: delivery)
            if reviewer != device {
                #expect(result["data"] == nil)
                #expect(await service.store.snapshot().context.metImages[id] == nil)
                approval["allow"] = nil
                approval["reviewDigest"] = nil
                approval["pickup"] = .bool(true)
                result = try await service.invokePage(.object(approval), device: device)
            }
            try #require(result["data"]?["items"]?.list.first?["openImage"] == .bool(true))
            var claim = base
            claim["action"] = .string("metImage")
            claim["objectID"] = .string("17")
            return claim
        }
        func load(_ fields: [String:CJ], _ device: UUID) async throws -> CJ {
            try await gateway.metImage(.object(fields), device: device, service: service, transport: transport)
        }

        for (device, reviewer) in [(first.id, first.id), (second.id, first.id)] {
            try mode(device == first.id ? "ok" : "mirror")
            let p = try await open(device, reviewer: reviewer)
            let count = try log().count
            var forged = p
            forged["url"] = .string("https://example.invalid/")
            await #expect(throws: ComponentAdapterError.invalid) { try await load(forged, device) }
            forged = p
            forged["objectID"] = .string("18")
            await #expect(throws: ComponentAdapterError.denied) { try await load(forged, device) }
            let other = device == first.id ? second.id : first.id
            await #expect(throws: ComponentAdapterError.denied) { try await load(p, other) }
            #expect(try log().count == count)
            let image = try await load(p, device)
            let data = try #require(Data(base64Encoded: image.field("png")))
            #expect(ArtifactFormat.png.accepts(data) && image["digest"] == .string(ArtifactFormat.digest(data)))
            #expect(image["width"] == .int(640) && image["height"] == .int(320))
            #expect(image["mediaType"] == .string("image/png") && image["objectID"] == .string("17"))
            #expect(image["citation"]?.stringValue?.contains("CC0") == true)
            #expect((1...60_000).contains(image["milliseconds"]?.intValue ?? 0))
            await #expect(throws: ComponentAdapterError.denied) { try await load(p, device) }
            let calls = device == first.id ? ["detail", "image", "detail"] : ["detail", "image", "mirror", "detail"]
            #expect(try Array(log().dropFirst(count)) == calls)
            let snapshot = await service.store.snapshot()
            #expect(snapshot.context.metImages.isEmpty)
            #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains(ArtifactFormat.digest(data)))
        }
        for (change, calls) in [("closed", ["detail"]), ("bad-origin", ["detail"]),
                                ("redirect", ["detail", "image"]), ("another", ["detail", "image"]),
                                ("again", ["detail", "image", "mirror"]), ("change", ["detail", "image", "detail"])] {
            try mode("ok")
            let p = try await open(first.id, reviewer: first.id)
            let count = try log().count
            try mode(change)
            await #expect(throws: ComponentAdapterError.unavailable) { try await load(p, first.id) }
            #expect(try Array(log().dropFirst(count)) == calls)
            #expect(await service.store.snapshot().context.metImages.isEmpty)
        }
        try mode("ok")
        let p = try await open(second.id, reviewer: second.id)
        let concurrent = try await open(first.id, reviewer: first.id)
        let hold = root.appending(path: "hold")
        let beforeFlight = try log().count
        try mode("hold")
        let ongoing = Task {
            try await gateway.metImage(.object(concurrent), device: first.id, service: service, transport: transport)
        }
        defer { ongoing.cancel() }
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: hold.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: hold.path))
        await #expect(throws: ComponentAdapterError.denied) { try await load(concurrent, first.id) }
        #expect(try Array(log().dropFirst(beforeFlight)) == ["detail", "image"])
        let count = try log().count
        try await service.store.update { state in
            var fields = try #require(state.components.settings[binding.id]?.objectValue)
            fields["expires"] = .int(1)
            state.components.settings[binding.id] = .object(fields)
            state.revise()
        }
        #expect(await service.store.snapshot().context.metImages.isEmpty)
        try FileManager.default.removeItem(at: hold)
        await #expect(throws: ComponentAdapterError.unavailable) { try await ongoing.value }
        await #expect(throws: ComponentAdapterError.denied) {
            try await gateway.manage(.object(p), device: second.id, service: service)
        }
        #expect(try log().count == count)
    }
}
#endif
