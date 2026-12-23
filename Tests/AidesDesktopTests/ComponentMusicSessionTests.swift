import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentMusicSessionTests {
    typealias JSON = ComponentJSON
    typealias Action = ComponentMusicAction
    typealias Session = ComponentMusicSession

    @MainActor
    final class Fixture {
        let area = UUID(), workspace = UUID(), installation = UUID()
        var target = JSON.string(UUID().uuidString)
        var generation = UUID()
        var enabled = Action.allCases.map(\.rawValue)
        var connected = true
        var requests: [ComponentClient.Payload] = []
        var pageReads = 0
        var response: JSON = .null
        var spoof: String?
        var page: ComponentPage
        var connector: JSON
        var binding: JSON {
            .object(["id": .string("sample"), "kind": .string("view"), "area": .string(area.uuidString),
                "installation": .string(installation.uuidString), "entry": .string("library"), "enabled": .bool(true),
                "version": .number(2), "connector": .string("source"), "connectorVersion": .number(1)])
        }

        init() throws {
            let actions = Action.allCases.map { action in
                JSON.object(["id": .string(action.rawValue), "operation": .string(action.rawValue), "input": action.template])
            }
            page = try ComponentPage(.object(["title": .string("Library"), "actions": .array(actions),
                "layout": .array([.object(["type": .string("text")])])]))
            connector = .object(["operations": .array(Action.allCases.map { action in
                let route = AppleRoute.resolve(profile: "apple.music", operation: action.rawValue)!
                let schema = JSON.object(action.template.objectValue!.mapValues { _ in .object(["type": .string("string")]) })
                return JSON.object([
                    "id": .string(action.rawValue), "resources": .array([.string("apple")]),
                    "effects": .array(route.effects.map(JSON.string)), "availability": .array([.string("view")]),
                    "input": .object(["type": .string("object"), "properties": schema, "additionalProperties": .bool(false)]),
                    "output": .object(["type": .string("object")]),
                    "execution": .object(["version": .number(1), "profile": .object(["id": .string(route.profile)]),
                        "action": .string(route.action), "capability": .string("apple"), "adapter": .string("host")])
                ])
            })])
        }

        lazy var client = ComponentClient(area: area) { [unowned self] body in
            if body["action"] == .string("catalog") {
                let grant = JSON.object(["id": .string("source"), "entry": .string("sample"),
                    "kind": .string("connector"), "enabled": .bool(true), "installation": .string(installation.uuidString),
                    "area": .string(area.uuidString), "version": .number(1),
                    "resources": .array([.string("apple")]), "operations": .array(enabled.map(JSON.string)),
                    "apple": .object(["profile": .string("apple.music"), "label": .string("Apple Music"),
                        "actions": .array(enabled.map(JSON.string)), "device": target, "revision": .number(1)])])
                let package = JSON.object(["id": .string(installation.uuidString), "connectors": .object(["sample": connector]),
                    "manifest": .object(["id": .string("other")]), "hostRequirements": .object(["apple": .number(1)]),
                    "official": .bool(true), "ownerID": .number(368857922), "repositoryID": .number(1),
                    "source": .string("github"), "generation": .string(generation.uuidString),
                    "memberAreas": .array([.string(area.uuidString)]),
                    "locales": .object(page.copy.tables), "presentations": .object(["view.library": .number(4)])])
                return .object(["revision": .number(1), "memberships": .bool(true),
                    "workspaceID": .string(workspace.uuidString), "hostCapabilities": HostCapability.advertisement,
                    "areaEnabled": .bool(true), "installations": .array([package]), "bindings": .array([binding, grant])])
            }
            if body["action"] == .string("page") { pageReads += 1; return .object(["page": page.content]) }
            requests.append(body)
            if let op = body["operation"]?.stringValue, Action(rawValue: op) != nil {
                #expect(body["readOnly"] == .bool(false))
                if spoof == "noApproval" { return response }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let fields = spoof == "arguments" ? JSON.object([:]) : body["input"]!
                let bytes = try encoder.encode(fields)
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                let arguments = String(decoding: bytes, as: UTF8.self) + "\nSHA-256 " + hash
                let route = try #require(AppleRoute.resolve(profile: "apple.music", operation: op))
                let effects = spoof == "effects" ? ["read"] : route.effects.sorted()
                let summary = [op, effects.joined(separator: ", "), "Mac", "", "Apple Music", arguments].joined(separator: "\n")
                let detail = JSON.object(["operation": .string(op), "effects": .array(effects.map(JSON.string)),
                    "resources": .array([.string("Apple Music")]), "arguments": .string(arguments), "target": .string("Mac")])
                return .object(["status": .string("waiting"), "summary": .string(summary), "review": detail,
                    "executionDevice": spoof == "device" ? .string(UUID().uuidString) : target,
                    "approval": spoof == "id" ? .string(UUID().uuidString) : body["requestID"]!, "pickup": .bool(true)])
            }
            if body["allow"] == .bool(false) { return .object(["status": .string("denied")]) }
            return response
        }

        let song = JSON.object(["kind": .string("song"), "id": .string("s2"), "name": .string("Test title"),
            "artist": .string("Artist B"), "album": .string("Collection A"), "editable": .bool(false), "isPublic": .bool(false)])
        let playlist = JSON.object(["kind": .string("playlist"), "id": .string("p2"), "name": .string("Weekend 周末"),
            "artist": .string(""), "album": .string(""), "editable": .bool(true), "isPublic": .bool(true)])

        func open() async throws -> Session {
            await client.refresh(force: true)
            return try Session(client: client, binding: binding, page: page) { self.connected }
        }
        func idle(_ session: Session) async throws {
            for _ in 0..<200 where session.busy { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!session.busy)
        }
        func approveRead(_ s: Session) async throws {
            try await idle(s)
            let pending = try #require(s.waiting)
            try #require(["list", "search", "get"].contains(pending["review"]?.text("operation")))
            s.decide(pending, allow: true)
            try await idle(s)
        }
        func reply(_ value: JSON) { response = .object(["status": .string("ok"), "data": value]) }
        func rows(_ entries: [JSON], detail: JSON? = nil, revision: String = "", start: Int = 0, more: Bool = false) {
            var value = JSON.object(["items": .array(entries), "next": .number(Double(start + entries.count)), "hasMore": .bool(more)])
            if let detail { value = value.updating("item", detail).updating("revision", .string(revision)) }
            reply(value)
        }
        func selectSong(_ s: Session) async throws {
            rows([song.updating("id", .string("s1")).updating("artist", .string("Artist A")), song])
            s.category(.song)
            s.browse(.list)
            try await approveRead(s)
            s.choose(try #require(s.result?.rows.last))
        }
        func selectPlaylist(_ s: Session, revision: String = "revision", editable: Bool = true) async throws {
            let row = playlist.updating("editable", .bool(editable))
            rows([row.updating("id", .string("p1")), row])
            s.category(.playlist)
            s.changeQuery("周末")
            s.browse(.search)
            try await approveRead(s)
            let selected = try #require(s.result?.rows.last)
            s.choose(selected)
            #expect(s.playlist == nil)
            rows([], detail: row, revision: revision)
            s.details(selected)
            try await approveRead(s)
            s.choose(try #require(s.result?.item))
        }
    }

    @Test func explicitSelectionReviewAndFreshReadAfterAppend() async throws {
        let f = try Fixture(), s = try await f.open()
        #expect(f.requests.isEmpty)
        try await f.selectSong(s)
        try await f.selectPlaylist(s)
        #expect(s.song?.id == "s2" && s.playlist?.id == "p2")
        s.append()
        s.append()
        try await f.idle(s)
        let approval = try #require(s.waiting)
        #expect(f.requests.count == 7)
        #expect(f.requests.last?["input"] == .object(["id": .string("p2"), "selectedName": .string("Weekend 周末"),
            "revision": .string("revision"), "isPublic": .bool(true), "songID": .string("s2"),
            "songName": .string("Test title"), "artist": .string("Artist B")]))
        s.clearSelection()
        #expect(s.song != nil)
        f.reply(.object(["verified": .bool(true), "item": f.playlist]))
        s.decide(approval, allow: true)
        s.decide(approval, allow: true)
        try await f.idle(s)
        #expect(s.saved?.id == "p2" && s.song == nil && s.playlist == nil && s.result == nil)
        let saved = try #require(s.saved)
        s.choose(saved)
        s.append()
        #expect(s.playlist == nil && f.requests.count == 8)
        f.rows([f.song], detail: f.playlist, revision: "new")
        s.details(saved)
        try await f.approveRead(s)
        #expect(s.result?.revision == "new" && s.result?.rows.first?.id == "s2")
        #expect(f.requests.dropLast().last?["operation"] == .string("get"))
    }

    @Test func noAppendForReadOnlyLargePlaylistsOrLimitedGrants() async throws {
        let f = try Fixture(), s = try await f.open()
        try await f.selectSong(s)
        for editable in [true, false] {
            try await f.selectPlaylist(s, revision: "", editable: editable)
            s.append()
            #expect(s.playlist == nil && s.result?.writable == false && !s.busy)
        }
        f.enabled = ["list", "get", "search"]
        let limited = try await f.open()
        #expect(!s.current)
        try await f.selectSong(limited)
        try await f.selectPlaylist(limited)
        limited.changeName("Test")
        limited.create()
        limited.append()
        limited.locate(try #require(limited.result?.item))
        #expect(limited.playlist == nil && limited.song == nil && !limited.busy)
        #expect(f.requests.compactMap { $0["operation"]?.stringValue }.allSatisfy { ["list", "get", "search"].contains($0) })
    }

    @Test func rejectSpoofedApprovalsAndMismatchedReadBack() async throws {
        for mismatch in ["id", "device", "effects", "arguments", "noApproval", "wrongPlaylist"] {
            let f = try Fixture(), s = try await f.open()
            f.spoof = mismatch
            f.reply(.object(["verified": .bool(true), "item": f.playlist]))
            s.changeName("Private")
            s.create()
            try await f.idle(s)
            if mismatch == "wrongPlaylist" {
                s.decide(try #require(s.waiting), allow: true)
                try await f.idle(s)
            }
            #expect(s.waiting == nil && s.uncertain && s.saved == nil)
            s.changeName("Private")
            s.create()
            #expect(!s.busy)
        }
    }

    @Test func outboundReadsRequireMatchingApprovalAndPermitRemotePickup() async throws {
        let f = try Fixture(), s = try await f.open()
        f.rows([f.song])
        s.browse(.list)
        try await f.idle(s)
        #expect(s.result == nil && s.locked)
        s.decide(try #require(s.waiting), allow: false)
        try await f.idle(s)
        #expect(!s.locked && s.result == nil && !s.uncertain)
        s.changeQuery("雪")
        s.browse(.search)
        try await f.idle(s)
        let pending = try #require(s.waiting)
        #expect(pending["review"]?.text("arguments").contains("雪") == true)
        await s.pickup(pending, interval: .milliseconds(1))
        try await f.idle(s)
        #expect(s.result?.rows.first?.name == "Test title")
        #expect(f.requests.last?["pickup"] == .bool(true))
        for bad in ["id", "effects", "arguments", "device", "noApproval"] {
            f.spoof = bad
            s.browse(.list)
            try await f.idle(s)
            #expect(s.waiting == nil && s.result == nil && !s.uncertain)
        }
        f.spoof = nil
        s.browse(.list)
        try await f.idle(s)
        let stale = try #require(s.waiting)
        s.expire(now: .now.advanced(by: .seconds(601)))
        s.decide(stale, allow: true)
        #expect(!s.busy && !s.uncertain && s.result == nil)
    }

    @Test func privateCreationCancellationAndOtherDevicePickup() async throws {
        let f = try Fixture(), s = try await f.open()
        for bad in ["", " spaced ", String(repeating: "中", count: 43), "one\ntwo"] {
            s.changeName(bad)
            s.create()
            #expect(!s.busy)
        }
        s.changeName("Weekend 周末")
        s.create()
        try await f.idle(s)
        s.decide(try #require(s.waiting), allow: false)
        try await f.idle(s)
        #expect(s.saved == nil && !s.uncertain)
        s.changeName("Weekend 周末")
        s.create()
        try await f.idle(s)
        f.reply(.object(["verified": .bool(true), "item": f.playlist.updating("isPublic", .bool(false))]))
        await s.pickup(try #require(s.waiting), interval: .milliseconds(1))
        try await f.idle(s)
        #expect(s.saved?.isPublic == false && s.name.isEmpty && s.playlist == nil)
        #expect(f.requests.last?["pickup"] == .bool(true) && f.requests.last?["allow"] == nil)
    }

    @Test func clearMetadataOnConflictRevocationExpiryAndUnknownOutcome() async throws {
        for reason in ["conflict", "revoked", "unauthorized", "unknown", "offline", "expired"] {
            let f = try Fixture(), s = try await f.open()
            try await f.selectPlaylist(s)
            try await f.selectSong(s)
            if reason == "expired" { s.expire(now: .now.advanced(by: .seconds(601))) }
            else {
                s.append()
                try await f.idle(s)
                f.response = .object(["status": .string(reason == "unknown" ? "unknown" : "failed"),
                                      "appleFailure": .string(reason)])
                s.decide(try #require(s.waiting), allow: true)
                try await f.idle(s)
            }
            #expect(s.uncertain == (reason == "unknown"))
            if ["revoked", "unauthorized"].contains(reason) {
                #expect(s.locked && Action.allCases.allSatisfy { !s.permits($0) })
                s.changeName("Private")
                s.create()
                s.browse(.list)
            }
            #expect(s.playlist == nil && s.song == nil && s.result == nil && s.query.isEmpty && s.message != nil)
            s.append()
            #expect(!s.busy)
        }
    }

    @Test func guardedPaginationChildrenAndLocateOnlyOnCurrentRows() async throws {
        let f = try Fixture(), s = try await f.open()
        f.rows([f.playlist], more: true)
        s.category(.playlist)
        s.browse(.list)
        try await f.approveRead(s)
        let stale = try #require(s.result?.rows.first)
        f.rows([f.playlist.updating("id", .string("second"))], start: 1)
        s.move(forward: true)
        try await f.approveRead(s)
        #expect(s.result?.offset == 1)
        s.locate(stale)
        s.details(stale)
        #expect(!s.busy)
        f.rows([f.playlist], more: true)
        s.move(forward: false)
        try await f.approveRead(s)
        let video = f.song.updating("kind", .string("video")).updating("id", .string("video"))
        f.rows([video, f.song], detail: f.playlist)
        s.details(stale)
        try await f.approveRead(s)
        let entry = try #require(s.result?.rows.first)
        s.locate(entry)
        s.choose(entry)
        #expect(!s.busy && s.song == nil)
        s.locate(try #require(s.result?.rows.last))
        try await f.idle(s)
        #expect(f.requests.last?["input"] == .object(["id": .string("s2"), "selectedName": .string("Test title")]))
        f.reply(.object(["opened": .bool(true)]))
        s.decide(try #require(s.waiting), allow: true)
        try await f.idle(s)
        #expect(s.opened)
        s.back()
        #expect(s.result?.rows.first == stale && !s.canGoBack)
        f.rows([f.playlist], detail: f.playlist)
        s.details(stale)
        try await f.approveRead(s)
        #expect(s.result == nil && s.message != nil)
    }

    @Test func generationReplacementAndClosedSessionsDiscardLateReads() async throws {
        let f = try Fixture(), s = try await f.open()
        try await f.selectSong(s)
        f.generation = UUID()
        await f.client.refresh(force: true)
        s.locate(try #require(s.song))
        #expect(!s.current && f.requests.count == 2)
        let other = try await f.open()
        other.browse(.list)
        other.close()
        try await f.idle(other)
        #expect(other.result == nil && !other.current && f.requests.count == 2)
    }
}
