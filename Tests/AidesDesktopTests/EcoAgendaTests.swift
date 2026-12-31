import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct EcoAgendaTests {
    typealias JSON = ComponentJSON

    private func source(_ provider: AgendaSource.Provider) -> AgendaSource {
        AgendaSource(epoch: UUID(), binding: .object(["id": .string(provider.rawValue)]),
                     connector: .object(["resources": .array([.string("root")])]),
                     provider: provider, readable: true, label: "Same")
    }

    @Test func exclusiveCivilBoundariesSameInviteRetainsBothOrigins() throws {
        let start = try #require(CivilDate.parse("2026-03-08"))
        let week = AgendaWeek(start: start, filter: .week)
        let event = JSON.object(["id": .string("same"), "title": .string("Meeting"), "allDay": .bool(true),
                                 "start": .string("2026-03-07"), "end": .string("2026-03-10")])
        let first = try week.entries(event, from: source(.googlecalendar))
        let second = try week.entries(event, from: source(.outlookcalendar))
        #expect(first.compactMap { $0.id.day.map(CivilDate.key) } == ["2026-03-08","2026-03-09"])
        #expect(Set((first + second).map(\.id)).count == 4)
        let apple = event.updating("timeZone", .string("America/Los_Angeles"))
            .updating("start", .string("2026-03-08T08:00:00Z")).updating("end", .string("2026-03-10T07:00:00Z"))
        let third = try week.entries(apple, from: source(.applecalendar))
        #expect(third.map(\.id.day) == first.map(\.id.day))
        let out = try week.entries(event.updating("end", .string("2026-03-08")), from: source(.outlookcalendar))
        #expect(out.isEmpty)
    }

    @Test func timedEventsAndLocalDays() throws {
        let day = try #require(CivilDate.parse("2026-03-06"))
        let week = AgendaWeek(start: day, filter: .week)
        let local = JSON.object(["id": .string("id"), "title": .string("Local"), "date": .string("2026-03-08"),
                                 "time": .string("10:30"), "timeZone": .string("America/Los_Angeles")])
        let event = local.updating("start", .string("2026-03-08T10:30:00.000-07:00"))
            .updating("end", .string("2026-03-08T11:00:00-07:00"))
        let a = try #require(try week.entries(local, from: source(.calendar)).first)
        let b = try #require(try week.entries(event, from: source(.googlecalendar)).first)
        #expect(a.sort == b.sort)
        #expect(a.id.day == b.id.day)
        let allDay = try #require(try week.entries(local.updating("time", .string("")), from: source(.calendar)).first)
        #expect(allDay.sort == nil)
        #expect(allDay.id.day.map(CivilDate.key) == "2026-03-08")
        #expect(throws: (any Error).self) {
            _ = try week.entries(local.updating("time", .string("02:30")), from: source(.calendar))
        }
    }

    @Test func planDateNeverBecomesDeadline() throws {
        let start = try #require(CivilDate.parse("2026-12-08"))
        let plan = JSON.object(["id": .string("a"), "title": .string("Plan"), "scheduled": .string("2026-12-08"),
                                "deadline": .string(""), "completed": .bool(false)])
        let graph = plan.updating("scheduled", .string("2026-11-30T10:00:00 (Pacific Standard Time)"))
            .updating("deadline", .string("2026-12-10T13:30:00 (Pacific Standard Time)"))
        let local = plan.updating("scheduled", nil).updating("due", .string("2026-12-07"))
        func read(_ row: JSON, _ provider: AgendaSource.Provider, _ filter: AgendaFilter) throws -> [AgendaWeek.Entry] {
            try AgendaWeek(start: start, filter: filter).entries(row, from: source(provider), now: start)
        }
        #expect(try read(plan, .googletasks, .scheduled).count == 1)
        #expect(try read(plan, .googletasks, .undated).count == 1)
        #expect(try read(plan, .googletasks, .overdue).isEmpty)
        #expect(try read(local, .tasks, .overdue).count == 1)
        #expect(try read(local.updating("status", .string("done")), .tasks, .overdue).isEmpty)
        let item = try #require(try read(graph, .mstodo, .week).first)
        #expect(item.id.day.map(CivilDate.key) == "2026-12-10")
        #expect(item.detail.contains("Pacific Standard Time"))
        #expect(try read(graph, .mstodo, .undated).isEmpty)
    }

    @MainActor
    private final class Fixture {
        let area = UUID()
        var calls = [ComponentClient.Payload]()
        var pages = 0
        var revision = 1
        var deny = false
        var corrupt = false
        var delayed: CheckedContinuation<Void, Never>?
        var suspend = false

        func binding(_ name: String, area: UUID? = nil, version: Int = 3) -> JSON {
            .object(["id": .string(name), "installation": .string("install"), "entry": .string("googletasks"),
                     "kind": .string("view"), "area": .string((area ?? self.area).uuidString), "enabled": .bool(true),
                     "version": .number(8), "connector": .string("link-" + name),
                     "connectorVersion": .number(Double(version))])
        }
        func catalog() -> JSON {
            let op = JSON.object(["id": .string("tasks"), "effects": .array([.string("read"), .string("outbound")]),
                                  "availability": .array([.string("view")]),
                                  "execution": .object(["adapter": .string("host"), "version": .number(1),
                                     "capability": .string("service"), "action": .string("read"),
                                     "profile": .object(["id": .string("googletasks")])])])
            let definition = JSON.object(["operations": .array([op]),
                                          "purposeUses": .object(["tasks": .array([.string("display")])])])
            let package = JSON.object(["id": .string("install"), "manifest": .object(["id": .string("tasks")]),
                                       "connectors": .object(["googletasks": definition])])
            var bindings = [JSON]()
            var accounts = [JSON]()
            for name in ["first", "second", "other", "stale", "project", "revoked", "alias", "wrong"] {
                var view = binding(name, area: name == "other" ? UUID() : area, version: name == "stale" ? 2 : 3)
                if name == "project" { view = view.updating("projects", .array([.string(UUID().uuidString)])) }
                if name == "alias" { view = view.updating("connector", .string("link-first")) }
                if name == "wrong" { view = view.updating("installation", .string("other")) }
                var connector = view.updating("id", .string("link-" + name)).updating("kind", .string("connector"))
                    .updating("version", .number(3)).updating("connection", .string(name))
                    .updating("resources", .array([.string("root")])).updating("operations", .array([.string("tasks")]))
                if name == "revoked" { connector = connector.updating("resourcePurposes", .object([:])) }
                bindings += [connector, view]
                accounts.append(.object(["id": .string(name), "name": .string("Same"),
                                         "installation": .string("install"), "entry": .string("googletasks")]))
            }
            return .object(["revision": .number(Double(revision)), "installations": .array([package]),
                            "bindings": .array(bindings), "connections": .array(accounts)])
        }

        func client() async -> ComponentClient {
            let client = ComponentClient(area: area) { payload in
                switch payload["action"] {
                case .string("catalog"): return self.catalog()
                case .string("page"):
                    self.pages += 1
                    let source = JSON.object(["id": .string("feed"), "operation": .string("tasks")])
                    let layout = JSON.object(["type": .string("list"), "source": .string("feed"),
                                              "fields": .array([.string("title")])])
                    return .object(["page": .object(["title": .string("Tasks"), "layout": .array([layout]),
                                                     "dataSources": .array([source])])])
                case .string("invoke"):
                    self.calls.append(payload)
                    if self.suspend { await withCheckedContinuation { self.delayed = $0 } }
                    if self.deny { return .object(["status": .string("denied")]) }
                    let offset = payload["input"]?.text("offset") ?? ""
                    let row = JSON.object(["id": .string(offset), "title": .string("Same"),
                                           "resource": .string(self.corrupt ? "other" : "root"),
                                           "source": .string("Google Tasks")])
                    return .object(["status": .string("ok"), "data": .object([
                        "items": .array([row]), "next": .string(offset == "0" ? "1" : "")])])
                default: throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            return client
        }
    }

    @Test func activePagesOnlyAndNoWriteOrApprovalFallback() async throws {
        let fixture = Fixture()
        let client = await fixture.client()
        let sources = AgendaSource.candidates(client, from: fixture.binding("first"))
        #expect(Set(sources.map(\.id)) == ["first", "second", "revoked"])
        let first = try #require(sources.first)
        let other = try #require(sources.first { $0.id == "second" })
        let revoked = try #require(sources.first { $0.id == "revoked" })
        #expect(!revoked.readable)
        await #expect(throws: ExternalServiceState.insufficientPermissions) {
            try await revoked.load(client, start: .now)
        }
        #expect(fixture.calls.isEmpty)
        let result = try await first.load(client, start: .now)
        #expect(result.items.map(\.fieldID) == ["0", "1"])
        #expect(!result.partial)
        #expect(fixture.calls.allSatisfy {
            $0["source"] == .string("feed") && $0["operation"] == .string("tasks") && $0["readOnly"] == .bool(true)
                && $0["binding"] == .string("first") && $0["version"] == .number(8)
                && $0["area"] == .string(fixture.area.uuidString) && $0["input"]?["resource"] == .string("root")
        })
        fixture.deny = true
        await #expect(throws: ExternalServiceState.insufficientPermissions) { try await other.load(client, start: .now) }
        #expect(fixture.calls.count == 3)
        #expect(fixture.calls.last?["binding"] == .string("second"))
        fixture.deny = false
        fixture.corrupt = true
        await #expect(throws: (any Error).self) { try await first.load(client, start: .now) }
        #expect(fixture.calls.count == 4)
    }

    @Test func lateResultCannotReviveExpiredPage() async throws {
        let fixture = Fixture()
        let client = await fixture.client()
        let original = fixture.binding("first")
        let first = try #require(AgendaSource.candidates(client, from: original).first)
        fixture.suspend = true
        let pending = Task { try await first.load(client, start: .now) }
        for _ in 0..<200 where fixture.delayed == nil { await Task.yield() }
        let continuation = try #require(fixture.delayed)
        fixture.revision += 1
        await client.refresh(force: true)
        continuation.resume()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(!first.current(in: client))
        #expect(fixture.calls.count == 1)
    }

    @Test func onlyTheTranslatedLabelIsExcludedFromAccessIdentity() async throws {
        let fixture = Fixture()
        let client = await fixture.client()
        let source = try #require(AgendaSource.candidates(client, from: fixture.binding("first")).first)
        func changed(epoch: UUID? = nil, binding: JSON? = nil, connector: JSON? = nil,
                     provider: AgendaSource.Provider? = nil, readable: Bool? = nil) -> AgendaSource {
            AgendaSource(epoch: epoch ?? source.epoch, binding: binding ?? source.binding,
                         connector: connector ?? source.connector, provider: provider ?? source.provider,
                         readable: readable ?? source.readable, label: "Another display label")
        }
        let translated = changed()
        #expect(translated != source)
        #expect(translated.access == source.access)
        #expect(translated.current(in: client))
        for invalid in [changed(epoch: UUID()), changed(binding: source.binding.updating("version", .number(9))),
                        changed(connector: source.connector.updating("resources", .array([.string("other")]))),
                        changed(connector: source.connector.updating("version", .number(4))),
                        changed(provider: .mstodo), changed(readable: false)] {
            #expect(invalid.access != source.access)
            #expect(!invalid.current(in: client))
            await #expect(throws: ExternalServiceState.insufficientPermissions) {
                try await invalid.load(client, start: .now)
            }
        }
        #expect(fixture.calls.isEmpty && fixture.pages == 0)
    }

    #if DEBUG
    @Test func switchingLanguageDuringPaginationKeepsTheSameRead() async throws {
        let fixture = Fixture()
        let client = await fixture.client()
        let binding = fixture.binding("first")
        let first = try #require(AgendaSource.candidates(client, from: binding).first)
        fixture.suspend = true
        let pending = Task { try await first.load(client, start: .now) }
        for _ in 0..<200 where fixture.delayed == nil { await Task.yield() }
        let continuation = try #require(fixture.delayed)
        fixture.suspend = false
        client.componentPreferences = ["zh-Hans"]
        continuation.resume()
        let result = try await pending.value
        let week = AgendaWeek(start: .now, filter: .all)
        let entries = try result.items.flatMap { try week.entries($0, from: first) }
        #expect(entries.count == 2 && !result.partial)
        let suite = "aides-agenda-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        DesktopLocalization.$shared.withValue(settings) {
            settings.language = .english
            #expect(entries.map(\.detail) == ["No deadline", "No deadline"])
            settings.language = .simplifiedChinese
            #expect(entries.map(\.detail) == ["无截止日", "无截止日"])
            #expect(entries.map(\.title) == ["Same", "Same"])
        }
        #expect(first.current(in: client))
        #expect(fixture.pages == 1)
        #expect(fixture.calls.compactMap { $0["input"]?.text("offset") } == ["0", "1"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WINDOW_STYLE"] == "1"))
    func localeAndDirectionChangesKeepTheSheetUntilExplicitReload() async throws {
        _ = NSApplication.shared
        // A standalone Swift test process may not have started AppKit's AX
        // bridge yet. Query only this process, then walk the synthetic host.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let fixture = Fixture()
        let client = await fixture.client()
        let sources = AgendaSource.candidates(client, from: fixture.binding("first"))
        let first = try #require(sources.first)
        let suite = "aides-agenda-window-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        settings.language = .english
        try await DesktopLocalization.$shared.withValue(settings) {
            var dismissed = false
            let sheet = AgendaSheet(client: client, current: first, sources: sources) { _ in dismissed = true }
            @MainActor func root(_ direction: LayoutDirection) -> some View {
                sheet.environment(\.locale, L10n.locale)
                    .environment(\.layoutDirection, direction)
                    .frame(width: 680, height: 570)
                    .defaultAppStorage(defaults)
            }
            let host = NSHostingView(rootView: root(.leftToRight))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 680, height: 570),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.contentView = host
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = true
            window.alphaValue = 0
            defer { window.close() }
            window.orderBack(nil)
            @MainActor func settle() async throws {
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(35))
                }
            }
            try await settle()
            try #require(fixture.pages == 2 && fixture.calls.count == 4)
            settings.language = .simplifiedChinese
            client.componentPreferences = [settings.language.rawValue]
            host.rootView = root(.rightToLeft)
            try await settle()
            #expect(!dismissed && fixture.pages == 2 && fixture.calls.count == 4)

            @MainActor func reloadButton() -> AnyObject? {
                host.layoutSubtreeIfNeeded()
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                var pending: [AnyObject] = [host]
                var seen = Set<ObjectIdentifier>()
                while let item = pending.popLast(), seen.count < 500 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    if item.accessibilityIdentifier?() == "agenda-reload-all",
                       item.accessibilityRole?() == .button, item.isAccessibilityEnabled?() == true {
                        return item
                    }
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                return nil
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while reloadButton() == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let button = try #require(reloadButton(), "Missing enabled agenda-reload-all in the sheet's AX tree")
            try #require(!dismissed && fixture.pages == 2 && fixture.calls.count == 4)
            try #require(button.accessibilityPerformPress?() == true)
            try await settle()
            #expect(fixture.pages == 4 && fixture.calls.count == 8)
            #expect(fixture.calls.allSatisfy { $0["readOnly"] == .bool(true) && $0["binding"] != .string("revoked") })
            fixture.revision += 1
            await client.refresh(force: true)
            try await settle()
            #expect(!first.current(in: client))
            #expect(fixture.pages == 4 && fixture.calls.count == 8)
        }
    }

    @Test func sameEntriesRelocalizeWithoutReinterpretingProviderData() throws {
        let suite = "aides-agenda-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        try DesktopLocalization.$shared.withValue(settings) {
            settings.language = .english
            let day = try #require(CivilDate.parse("2026-03-06"))
            let week = AgendaWeek(start: day, filter: .week)
            let raw = "2026-03-06T13:30:00 (Pacific Standard Time)"
            let task = JSON.object(["id": .string("t"), "title": .string("Untitled"),
                                    "scheduled": .string("2026-03-06"), "deadline": .string(raw),
                                    "completed": .bool(true)])
            let event = JSON.object(["id": .string("a"), "title": .string(""), "date": .string("2026-03-06")])
            let item = try #require(try week.entries(task, from: source(.mstodo)).first)
            let allDay = try #require(try week.entries(event, from: source(.calendar)).first)
            let timed = try #require(try week.entries(event.updating("time", .string("12:30")), from: source(.calendar)).first)
            let instant = try #require(timed.sort)
            #expect(allDay.title == "Untitled" && allDay.detail == "All day")
            #expect(item.detail.hasPrefix("Completed\nPlanned for ") && item.detail.hasSuffix("Deadline " + raw))
            settings.language = .simplifiedChinese
            #expect(allDay.title == "无标题" && allDay.detail == "全天")
            #expect(item.title == "Untitled")
            let date = day.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale))
            #expect(item.detail == "已完成\n计划于 \(date)\n截止于 \(raw)")
            #expect(timed.detail == instant.formatted(.dateTime.hour().minute().timeZone(.specificName(.short)).locale(L10n.locale)))
            #expect(timed.id.day.map(CivilDate.key) == "2026-03-06")
        }
    }
    #endif
}
