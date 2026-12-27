import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct CenterDetailTests {
    private let entry = ComponentJSON.object([
        "id": .string("example"), "repository": .string("Aides-Project/comp-example"),
        "ownerID": .number(368857922), "repositoryID": .number(7),
        "minAidesVersion": .string("0.8.0"), "version": .string("1.0.10"),
        "digest": .string(String(repeating: "a", count: 64))
    ])

    @MainActor @Test func aMissingBannerStillOccupiesItsReservedSlot() throws {
        let model = CenterModel(workspace: Workspace(preview: true),
                                client: ComponentClient(area: nil) { _ in throw CancellationError() })
        let item = CenterItem(entry: entry, installation: nil, copy: nil, update: nil,
                              status: "installable", memberNames: [])
        for width: CGFloat in [350, 700] {
            func height(reserve: Bool) throws -> Int {
                let view = CenterDetailOverview(item: item, width: width, detail: nil, reserve: reserve)
                    .environment(model).environment(model.media).frame(width: width)
                return try #require(ImageRenderer(content: view).cgImage).height
            }
            let delta = try height(reserve: true) - height(reserve: false)
            #expect(delta == Int(width * 2 / 7) + 20)
        }
    }

    private let release = "https://github.com/Aides-Project/comp-example/releases/tag/v1.0.10"

    private func record(_ version: String, url: String = "") -> ComponentJSON {
        .object(["version": .string(version), "changes": .string("English release notes"),
                 "language": .string("en"), "minAidesVersion": .string("0.7.3"), "releaseURL": .string(url)])
    }

    private let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC

    private var catalog: ComponentJSON {
        .object(["schemaVersion": .number(1), "registryVersion": .number(2), "catalogRevision": .number(12),
                 "cached": .bool(false), "entries": .array([entry]),
                 "issuedAt": .string("2024-12-31T00:00:00Z"), "expiresAt": .string("2025-01-02T00:00:00Z")])
    }

    @Test func numericPatchOrderWithInstalledAndLatest() throws {
        let rows = [record("1.0.2"), record("1.0.10", url: release), record("1.0.9")]
        let installation: ComponentJSON = .object(["manifest": .object(["version": .string("1.0.2")])])
        let result = CenterDetailRelease.timeline(entry: entry, installation: installation,
                                                  detail: .object(["locale": .string("zh"), "history": .array(rows)]),
                                                  liveCatalog: catalog, now: now)
        #expect(result.map(\.id) == ["1.0.10", "1.0.9", "1.0.2"])
        let first = try #require(result.first)
        #expect(first.latest && !first.installed)
        #expect(first.minimum == "0.8.0") // Signed minimum takes precedence.
        #expect(first.url?.absoluteString == release)
        #expect(first.language == "en" && first.changes == "English release notes")
        let last = try #require(result.last)
        #expect(!last.latest && last.installed)
        #expect(last.minimum == "0.7.3")
        #expect(last.url == nil)
    }

    @Test func latestMatchesSignedVersionEvenWhenInstalledAndHistoryIsAhead() throws {
        let installation = ComponentJSON.object(["manifest": .object(["version": .string("1.0.10")])])
        let detail = ComponentJSON.object(["history": .array([record("1.0.11"), record("1.0.10"), record("1.0.9")])])
        let rows = CenterDetailRelease.timeline(entry: entry, installation: installation, detail: detail,
                                                liveCatalog: catalog, now: now)
        #expect(rows.first?.id == "1.0.11")
        #expect(rows.filter(\.latest).map(\.id) == ["1.0.10"])
        #expect(rows.filter(\.installed).map(\.id) == ["1.0.10"])

        let missing = CenterDetailRelease.timeline(entry: entry, installation: nil, detail: nil,
                                                   liveCatalog: catalog, now: now)
        let only = try #require(missing.first)
        #expect(only.latest && !only.installed && only.changes.isEmpty && only.url == nil)
    }

    @Test func cacheWithdrawalExpiryAndLegacyCannotClaimLatest() {
        let installation = ComponentJSON.object(["manifest": .object(["version": .string("1.0.10")])])
        let detail = ComponentJSON.object(["history": .array([record("1.0.10")])])
        let other = entry.updating("digest", .string(String(repeating: "b", count: 64)))
        let stale: [ComponentJSON?] = [
            nil, catalog.updating("registryVersion", nil), catalog.updating("registryVersion", .number(1)),
            catalog.updating("cached", .bool(true)), catalog.updating("cached", nil),
            catalog.updating("catalogRevision", .number(0)), catalog.updating("entries", .array([])),
            catalog.updating("entries", .array([other])), catalog.updating("entries", .array([entry, other])),
            catalog.updating("expiresAt", nil), catalog.updating("expiresAt", .string("2025-01-01T00:00:00Z")),
            catalog.updating("issuedAt", .string("2025-01-01T00:05:01Z"))
        ]
        for index in stale {
            let rows = CenterDetailRelease.timeline(entry: entry, installation: installation, detail: detail,
                                                    liveCatalog: index, now: now)
            #expect(rows.filter(\.latest).isEmpty)
            #expect(rows.filter(\.installed).map(\.id) == ["1.0.10"])
        }
    }

    @Test func prereleaseOrMissingDigestCannotPromoteHistory() {
        let detail = ComponentJSON.object(["history": .array([record("1.0.10")])])
        for row in [entry.updating("version", .string("1.0.11-beta")), entry.updating("digest", nil)] {
            let index = catalog.updating("entries", .array([row]))
            let rows = CenterDetailRelease.timeline(entry: row, installation: nil, detail: detail,
                                                    liveCatalog: index, now: now)
            #expect(rows.map(\.id) == ["1.0.10"])
            #expect(rows.filter(\.latest).isEmpty)
        }
    }

    @MainActor @Test func latestAndInstalledWrapAtLargeInterfaceSize() throws {
        let release = CenterDetailRelease(id: "10.20.30", changes: "", language: "", minimum: "",
                                          url: nil, installed: true, latest: true)
        func height(_ width: CGFloat) throws -> Int {
            let heading = CenterReleaseHeading(release: release)
                .environment(\.desktopTypography, DesktopTypography(ui: 20))
                .frame(width: width)
            return try #require(ImageRenderer(content: heading).cgImage).height
        }
        let narrow = try height(170)
        let wide = try height(500)
        #expect(narrow > wide)
    }

    @Test func exactReleaseLinkOnly() {
        let rejected = [release + "?next=bad", release + "#other", release + "/", release + "1",
                        release.replacing("github.com", with: "github.com.invalid"),
                        release.replacing("comp-example", with: "comp-fork"),
                        release.replacing("https:", with: "http:"), "aides://install/example"]
        for url in rejected {
            let detail: ComponentJSON = .object(["history": .array([record("1.0.10", url: url)])])
            let result = CenterDetailRelease.timeline(entry: entry, installation: nil, detail: detail)
            #expect(result.count == 1)
            #expect(result.first?.url == nil)
        }
    }

    @Test func missingInvalidAndDuplicateNotesDoNotInventReleaseTextOrLinks() {
        let rows = [record("1.0.10", url: release), record("1.0.10"), record("1.0.10/../other"),
                    record("01.0.3"), record("1.0.11-beta"), record("1.0.13+build")]
        let detail = ComponentJSON.object(["history": .array(rows)])
        for body in [nil, detail] {
            let result = CenterDetailRelease.timeline(entry: entry, installation: nil, detail: body)
            #expect(result.map(\.id) == ["1.0.10"])
            #expect(result.first?.changes == "")
            #expect(result.first?.url == nil)
        }
        let fork = entry.updating("repository", .string("Another/comp-example"))
        #expect(CenterDetailRelease.timeline(entry: fork, installation: nil, detail: detail).isEmpty)
        #expect(CenterDetailRelease.timeline(entry: nil, installation: nil, detail: detail).isEmpty)
    }

    @MainActor @Test func latestSurvivesMissingNotesButNotAClientChange() async throws {
        let workspace = Workspace(preview: true)
        let device = UUID(), workspaceID = UUID()
        workspace.deviceID = device
        let client = ComponentClient(area: nil) { request in
            var reply: ComponentClient.Payload = [
                "workspaceID": .string(workspaceID.uuidString), "revision": .number(7)
            ]
            switch request["action"]?.stringValue {
            case "catalog":
                reply["memberships"] = .bool(true)
                reply["installations"] = .array([])
            case "index":
                reply.merge(catalog.objectValue ?? [:]) { _, value in value }
                reply["deviceID"] = .string(device.uuidString)
                reply["centerVersion"] = .number(1)
                reply["issuedAt"] = .string(Date().addingTimeInterval(-60).ISO8601Format())
                reply["expiresAt"] = .string(Date().addingTimeInterval(3600).ISO8601Format())
                reply["selections"] = .object(["example": .object(["status": .string("incompatible")])])
            default: throw URLError(.resourceUnavailable)
            }
            return .object(reply)
        }
        let model = CenterModel(workspace: workspace, client: client, media: CenterMedia(useSeed: false))
        await model.load()
        let item = try #require(model.entries.first)
        #expect(!item.actionable)
        #expect(CenterDetailHistory.releases(for: item, detail: nil, in: model).first?.latest == true)
        let conflict = CenterItem(entry: item.entry, installation: nil, copy: nil, update: nil,
                                  status: "blocked", memberNames: [])
        #expect(CenterDetailHistory.releases(for: conflict, detail: nil, in: model).first?.latest == false)
        client.invalidate()
        #expect(CenterDetailHistory.releases(for: item, detail: nil, in: model).first?.latest == false)
    }

    @Test func threeStaticDaysOrTextFallback() {
        func day(_ symbol: String) -> ComponentJSON {
            .object(["label": .string("Fri"), "value": .string("8° – 11°"), "symbol": .string(symbol)])
        }
        let days = [day("cloud.sun"), day("sun.max"), day("cloud.rain")]
        let valid = ComponentJSON.object(["samples": .array(days)])
        #expect(CenterDetailSample.days(in: valid).map(\.symbol) == ["cloud.sun", "sun.max", "cloud.rain"])
        for invalid in [[day("sun.max")], days + [day("cloud.sun")], [day("cloud.sun"), day("other"), day("sun.max")]] {
            #expect(CenterDetailSample.days(in: .object(["samples": .array(invalid)])).isEmpty)
        }
        #expect(CenterDetailSample.days(in: .object([:])).isEmpty)
    }

    @Test func secondaryTextContrastOnBothSurfacesAndLightPaper() {
        for dark in [false, true] {
            for increased in [false, true] {
                let injected = DesktopPalette(accent: .init(1, 0.8, 0), dark: dark, increased: increased)
                let themes = DesktopTheme.allCases.map { $0.palette(dark: dark, increased: increased) }
                for palette in themes + [injected] {
                    let minimum = increased ? 7.0 : 4.5
                    let ink = palette.secondary
                    for surface in [palette.surface, palette.sidebar, palette.hover.fill] {
                        #expect(ink.contrast(with: surface) >= minimum)
                    }
                    if !dark {
                        #expect(ink.contrast(with: .init(0.960, 0.948, 0.913)) >= minimum)
                    }
                }
            }
        }
    }
}
