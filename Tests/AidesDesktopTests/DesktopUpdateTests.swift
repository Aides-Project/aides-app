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
                "backgroundUpdates": .bool(self.supportsChecks), "revision": .number(1),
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
