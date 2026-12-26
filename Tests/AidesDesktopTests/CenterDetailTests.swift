import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct CenterDetailTests {
    private let entry = ComponentJSON.object([
        "id": .string("example"), "repository": .string("Aides-Project/comp-example"),
        "ownerID": .number(368857922), "repositoryID": .number(7),
        "minAidesVersion": .string("0.8.0"), "version": .string("1.0.10")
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

    @Test func numericPatchOrderWithInstalledAndSignedRecommendation() throws {
        let rows = [record("1.0.2"), record("1.0.10", url: release), record("1.0.9")]
        let installation: ComponentJSON = .object(["manifest": .object(["version": .string("1.0.2")])])
        let result = CenterDetailRelease.timeline(entry: entry, installation: installation,
                                                  detail: .object(["locale": .string("zh"), "history": .array(rows)]))
        #expect(result.map(\.id) == ["1.0.10", "1.0.9", "1.0.2"])
        let first = try #require(result.first)
        #expect(first.recommended && !first.installed)
        #expect(first.minimum == "0.8.0") // Signed minimum takes precedence.
        #expect(first.url?.absoluteString == release)
        #expect(first.language == "en" && first.changes == "English release notes")
        let last = try #require(result.last)
        #expect(!last.recommended && last.installed)
        #expect(last.minimum == "0.7.3")
        #expect(last.url == nil)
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
