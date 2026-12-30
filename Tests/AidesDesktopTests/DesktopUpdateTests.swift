import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor private final class UpdateFixture {
    let host = ComponentUpdateHost(workspace: UUID(), device: UUID(), address: "https://studio.example.test", reset: 2)
    let updates = DesktopUpdates()
    var supportsChecks = true
    var offline = false
    var requests = [ComponentClient.Payload]()
    var appChecks = 0
    var delayed: CheckedContinuation<Void, Never>?
    var hold = false
    var rows: [ComponentJSON] = zip(
        ["Calendar", "Finance", "Library", "Terminal", "GitHub", "Reading", "Charts", "Tasks"],
        ["current", "available", "installed", "review", "incompatible", "unavailable", "withdrawn", "blocked"]
    ).map { name, status in
        .object(["name": .string(name), "installation": .string(UUID().uuidString),
                 "version": .string("1.1.0"), "status": .string(status)])
    }
    var installation: ComponentJSON = .object(["source": .string("github"), "official": .bool(true)])

    func client() -> ComponentClient {
        ComponentClient(area: nil) { request in
            self.requests.append(request)
            if self.offline { throw URLError(.notConnectedToInternet) }
            if self.hold, request["action"] == .string("updates") {
                await withCheckedContinuation { self.delayed = $0 }
            }
            return .object([
                "componentRetirementVersion": .number(1), "backgroundUpdates": .bool(self.supportsChecks), "revision": .number(1),
                "installations": .array([self.installation]), "workspaceID": .string(self.host.workspace!.uuidString),
                "updates": .array(self.rows)
            ])
        }
    }

    func check(_ app: DesktopUpdates.AppStatus) {
        updates.check(currentHost: { self.host }, client: client()) {
            appChecks += 1
            if app != .checking { updates.finishAppCheck(app) }
        }
    }

    func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Update state did not settle")
    }

    func settle() async throws {
        try await wait { updates.componentResult(for: host) != .checking }
    }
}

@MainActor struct DesktopUpdateTests {
    @Test func onlyExactInstalledUpdateNoticesMayRequestArtwork() throws {
        let notice = ComponentJSON.object([
            "status": .string("current"), "installation": .string(UUID().uuidString),
            "generation": .string(UUID().uuidString), "version": .string("1.0.0"),
            "digest": .string(String(repeating: "a", count: 64))
        ])
        let descriptor = try #require(ComponentUpdateArtwork(notice))
        #expect(descriptor.generation == notice.text("generation"))
        #expect(descriptor.entry(in: nil) == nil)
        #expect(ComponentUpdateArtwork(notice.updating("status", .string("installed"))) != nil)
        for status in ["available", "review", "incompatible", "unavailable", "withdrawn", "blocked"] {
            #expect(ComponentUpdateArtwork(notice.updating("status", .string(status))) == nil)
        }
        for key in ["generation", "installation", "version", "digest"] {
            #expect(ComponentUpdateArtwork(notice.updating(key, nil)) == nil)
        }
        #expect(ComponentUpdateArtwork(notice.updating("generation", .string("invalid"))) == nil)
    }

    @Test func updateIconRejectsReinstallAndVersionDriftWithoutAnotherCheck() async throws {
        let workspace = UUID().uuidString
        let package = ComponentJSON.object([
            "id": .string("weather"), "repository": .string("Aides-Project/comp-weather"),
            "ownerID": .number(368857922), "repositoryID": .number(2), "version": .string("1.0.0"),
            "digest": .string(String(repeating: "a", count: 64)), "commit": .string(String(repeating: "b", count: 40)),
            "minAidesVersion": .string("0.8.0")
        ])
        let notice = ComponentJSON.object([
            "status": .string("installed"), "installation": .string(UUID().uuidString),
            "generation": .string(UUID().uuidString), "version": .string("1.0.0"),
            "digest": .string(String(repeating: "a", count: 64))
        ])
        let index = ComponentJSON.object([
            "workspaceID": .string(workspace), "deviceID": .string(UUID().uuidString),
            "catalogRevision": .number(1), "centerVersion": .number(1),
            "entries": .array([package]), "selections": .object(["weather": notice])
        ])
        var actions = [String]()
        let client = ComponentClient(area: nil) { payload in
            actions.append(payload["action"]?.stringValue ?? "")
            #expect(payload["kind"] == .string("index"))
            return .object([
                "workspaceID": .string(workspace), "catalogRevision": .number(1),
                "cached": .bool(false), "checkedAt": .string(Date().ISO8601Format()),
                "content": .object(["schemaVersion": .number(1), "locale": .string("en"), "entries": .array([package])])
            ])
        }
        let media = CenterMedia(useSeed: false)
        await media.bind(client: client, catalog: index, locale: "en", preloadDiscovery: false)
        await media.refresh()
        let matching = try #require(ComponentUpdateArtwork(notice))
        #expect(matching.entry(in: media) == package)
        for key in ["generation", "installation", "version", "digest"] {
            let replacement = key == "digest" ? String(repeating: "c", count: 64) : UUID().uuidString
            let stale = try #require(ComponentUpdateArtwork(notice.updating(key, .string(replacement))))
            #expect(stale.entry(in: media) == nil)
        }
        client.invalidate()
        #expect(matching.entry(in: media) == nil)
        #expect(actions == ["center"])
    }

    @Test func checkBothOnceWhileEitherSideIsPendingThenFetchAgain() async throws {
        let f = UpdateFixture()
        f.hold = true
        f.check(.current)
        f.check(.current)
        try await f.wait { f.delayed != nil }
        #expect(f.updates.appStatus == .current)
        #expect(f.updates.componentResult(for: f.host) == .checking)
        #expect(f.requests.count == 2)
        #expect(f.requests.last == ["action": .string("updates"), "workspaceID": .string(f.host.workspace!.uuidString),
                                    "fresh": .bool(true)])
        f.hold = false
        f.delayed?.resume()
        try await f.settle()
        #expect(f.updates.componentResult(for: f.host) == .checked(f.rows))
        f.rows = []
        f.check(.checking)
        try await f.settle()
        f.check(.checking)
        #expect(f.updates.componentResult(for: f.host) == .checked([]))
        #expect(f.appChecks == 2)
        #expect(f.requests.count == 4)
        f.updates.finishAppCheck(.failed)
        f.check(.unavailable)
        try await f.settle()
        #expect(f.appChecks == 3)
        #expect(f.requests.count == 6)
    }

    @Test func independentFailuresAndOlderHost() async throws {
        let f = UpdateFixture()
        for status in [DesktopUpdates.AppStatus.failed, .unavailable, .current] {
            f.check(status)
            try await f.settle()
            #expect(f.updates.appStatus == status)
            #expect(f.updates.componentResult(for: f.host) == .checked(f.rows))
        }
        f.offline = true
        f.check(.available("1.2.3"))
        try await f.settle()
        #expect(f.updates.appStatus == .available("1.2.3"))
        #expect(f.updates.componentResult(for: f.host) == .failed)
        f.offline = false
        f.supportsChecks = false
        f.check(.current)
        try await f.settle()
        #expect(f.requests.last?["action"] == .string("revision"))
        #expect(f.updates.componentResult(for: f.host) == .unsupported)
        f.supportsChecks = true
        f.rows.append(f.rows[0])
        f.check(.current)
        try await f.settle()
        #expect(f.updates.componentResult(for: f.host) == .failed)
    }

    @Test func replacingConnectionAtSameAddressRetiresCompletedAndLateChecks() async throws {
        let f = UpdateFixture()
        let next = ComponentUpdateHost(workspace: f.host.workspace, device: f.host.device,
                                       address: f.host.address, reset: f.host.reset, connection: f.host.connection + 1)
        f.check(.current)
        try await f.settle()
        #expect(f.updates.componentResult(for: f.host) == .checked(f.rows))
        #expect(f.updates.componentResult(for: next) == .changed)

        var active = f.host
        f.hold = true
        f.updates.check(currentHost: { active }, client: f.client()) { f.updates.finishAppCheck(.current) }
        try await f.wait { f.delayed != nil }
        let stamp = f.updates.noticeStamp
        active = next
        f.delayed?.resume()
        try await f.wait { f.updates.componentResult(for: f.host) == .changed }
        #expect(f.updates.componentResult(for: next) == .changed)
        #expect(f.updates.noticeStamp == stamp)

        f.hold = false
        f.rows = []
        f.updates.check(currentHost: { next }, client: f.client()) { f.updates.finishAppCheck(.current) }
        try await f.wait { f.updates.componentResult(for: next) == .checked([]) }
        #expect(f.updates.noticeStamp != stamp)
    }

    @Test func switchAndDisconnectHideEvenLateResults() async throws {
        let old = UpdateFixture(), next = UpdateFixture()
        old.hold = true
        old.check(.checking)
        try await old.wait { old.delayed != nil }
        #expect(old.updates.componentResult(for: next.host) == .changed)
        old.updates.hostChanged(to: next.host)
        old.updates.check(currentHost: { next.host }, client: next.client()) { Issue.record("Duplicate app check") }
        old.delayed?.resume()
        try await old.wait { old.updates.componentResult(for: next.host) != .checking }
        #expect(old.updates.componentResult(for: next.host) == .checked(next.rows))
        #expect(old.updates.componentResult(for: old.host) == .changed)
        old.updates.finishAppCheck(.available("1.2.3"))
        old.updates.hostChanged(to: nil)
        old.updates.check(currentHost: { nil }, client: next.client()) { old.updates.finishAppCheck(.current) }
        #expect(old.updates.componentResult(for: nil) == .disconnected)
        #expect(old.updates.componentResult(for: next.host) == .changed)
        #expect(old.updates.appStatus == .current)
        #expect(next.requests.count == 2)
    }

    @Test func installedPageReadsOnlyCachedNoticesAndRespectsEachPolicy() async throws {
        let f = UpdateFixture(), client = f.client()
        #expect(f.installation.componentUpdatePolicy == "auto")
        for mode in ["manual", "notify", "auto"] {
            f.installation = f.installation.updating("updatePolicy", .string(mode))
            #expect(f.installation.componentUpdatePolicy == mode)
            await client.refresh(force: true)
            f.requests = []
            let rows = try await ComponentUpdateResult.cached(client)
            if mode == "manual" {
                #expect(rows.isEmpty && f.requests.isEmpty)
                f.check(.current)
                try await f.settle()
                #expect(f.requests.last?["fresh"] == .bool(true))
            } else {
                #expect(rows == f.rows)
                #expect(f.requests == [["action": .string("updates"), "cachedOnly": .bool(true),
                                         "workspaceID": .string(f.host.workspace!.uuidString)]])
            }
        }
        f.supportsChecks = false
        await client.refresh(force: true)
        f.requests = []
        let old = try await ComponentUpdateResult.cached(client)
        #expect(old.isEmpty && f.requests.isEmpty)
    }

    @Test func centerCanReadManualChecksWithoutTriggeringAnotherScan() async throws {
        let f = UpdateFixture(), client = f.client()
        f.installation = f.installation.updating("updatePolicy", .string("manual"))
        f.rows = []
        await client.refresh(force:true)
        f.requests = []
        #expect(try await ComponentUpdateResult.cached(client, includeManual:true).isEmpty)
        #expect(ComponentUpdateResult.checkedAt([]) == nil)
        let first = Date(timeIntervalSince1970:1_700_000_000)
        f.rows = [first.addingTimeInterval(60), first].map { date in
            .object(["installation":.string(UUID().uuidString), "checkedAt":.string(date.ISO8601Format()),
                     "status":.string("current")])
        }
        let cached = try await ComponentUpdateResult.cached(client, includeManual:true)
        #expect(cached == f.rows)
        #expect(ComponentUpdateResult.checkedAt(cached) == first)
        #expect(ComponentUpdateResult.checkedAt(cached + [.object([:])]) == nil)
        f.rows = [cached[0], cached[0]]
        await #expect(throws:ServerError.self) { try await ComponentUpdateResult.cached(client, includeManual:true) }
        #expect(f.requests.count == 3)
        #expect(f.requests.allSatisfy { $0["fresh"] == nil && $0["cachedOnly"] == .bool(true) })
    }

#if DEBUG
    @Test func localizedResultsAndNativeWindow() async throws {
        let f = UpdateFixture()
        f.check(.current)
        try await f.settle()
        let suite = "aides.update." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let local = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(local) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                local.language = language
                let chinese = language == .simplifiedChinese
                let labels = f.rows.map(\.updateDescription)
                #expect(Set(labels).count == 8)
                #expect(labels.allSatisfy { $0.hasSuffix("1.1.0") })
                for label in labels {
                    let hasHan = label.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) }
                    #expect(hasHan == chinese, "Unexpected language in \(label)")
                }
                #expect(labels[2].hasPrefix(chinese ? "已自动更新" : "Updated automatically"))
                guard let path = ProcessInfo.processInfo.environment["AIDES_UPDATE_EVIDENCE"] else { continue }
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let size = NSRect(x: 0, y: 0, width: chinese ? 430 : 520, height: 810)
                let type = DesktopTypography(ui: chinese ? 17 : 13)
                let root = DesktopUpdateView(host: f.host, updates: f.updates) {}
                    .frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, chinese ? .dark : .light)
                    .environment(\.locale, L10n.locale)
                    .font(type.uiFont(.body))
                    .buttonStyle(.desktopFlat)
                let window = NSWindow(contentRect: size, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: chinese ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                let view = NSHostingView(rootView: root)
                window.contentView = view
                defer { window.close() }
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: folder.appending(path: "updates-\(language.rawValue).png"))
            }
        }
    }
#endif
}
