import AidesCore
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

struct CenterOverviewTests {
    @Test func guidePreservesCaveatsAndRemovesOnlyAnExactLeadingRepeat() {
        let summary = "Prepare drafts offline. Online access is unavailable."
        let warning = "Provider approval is still pending."
        let text = "  \(summary)\r\n\r\n\(warning)\n\nChat only.\n\(warning)"
        let guide = CenterUsageGuide(summary: summary, usage: text)
        #expect(guide.summary == summary)
        #expect(guide.sections == [warning, "Chat only.", warning])
        let chinese = CenterUsageGuide(summary: "准备草稿。", usage: "准备草稿。审批中，无法发布。\n\n不访问网络。")
        #expect(chinese.sections == ["准备草稿。审批中，无法发布。", "不访问网络。"])
    }

    @Test func missingAndLongGuideNeverReplaceTheSummary() {
        let summary = "Find notes."
        for usage in ["", "\n\r\n", summary] {
            let guide = CenterUsageGuide(summary: summary, usage: usage)
            #expect(guide.summary == summary)
            #expect(guide.sections.isEmpty)
        }
        let long = (0..<500).map { "Section \($0)" }.joined(separator: "\n")
        let guide = CenterUsageGuide(summary: "", usage: long)
        #expect(guide.summary.isEmpty)
        #expect(guide.sections.count <= 64)
        #expect(guide.sections.joined(separator: "\n") == long)
    }
}

extension CenterOverviewTests {
    @Test func draftRequiresAnEligibleMemberAtTheDisplayedVersion() {
        let digest = ComponentJSON.string(String(repeating: "a", count: 64))
        let offer = ComponentJSON.object(["digest": digest])
        let package = ComponentJSON.object(["digest": digest, "memberAreas": .array([.string(UUID().uuidString)])])
        func eligible(_ installation: ComponentJSON?, _ entry: ComponentJSON?) -> Bool {
            CenterDetailSample.canDraft(CenterItem(entry: entry, installation: installation, copy: nil, update: nil,
                                                 status: "installed", memberNames: []))
        }
        #expect(eligible(package, offer))
        #expect(!eligible(nil, offer))
        #expect(!eligible(package, nil))
        #expect(!eligible(package.updating("invalid", .bool(true)), offer))
        #expect(!eligible(package.updating("incompatible", .bool(true)), offer))
        #expect(!eligible(package.updating("memberAreas", .array([])), offer))
        #expect(!eligible(package.updating("digest", .string("older")), offer))
        #expect(!eligible(package.updating("digest", .string("")), offer.updating("digest", .string(""))))
    }

    @MainActor @Test func longUsageAndResultDoNotDisplaceFirstScreenContent() throws {
        let model = CenterModel(workspace: Workspace(preview: true),
                                client: ComponentClient(area: nil) { _ in throw CancellationError() })
        for (width, scheme, theme) in [(CGFloat(350), ColorScheme.dark, DesktopTheme.study),
                                        (CGFloat(700), ColorScheme.light, DesktopTheme.sunlitIsle)] {
            let summary = "Prepare drafts locally. Publishing is unavailable."
            let item = CenterItem(entry: .object(["description": .string(summary)]), installation: nil, copy: nil,
                                  update: nil, status: "installable", memberNames: [])
            func height(_ text: String) throws -> Int {
                let detail = ComponentJSON.object(["usage": .string(text), "question": .string("Prepare my draft."),
                                                   "result": .string(text)])
                let view = CenterDetailOverview(item: item, width: width, detail: detail, reserve: true)
                    .environment(model).environment(model.media).frame(width: width)
                    .environment(\.desktopTypography, DesktopTypography(ui: 20, content: 28))
                    .environment(\.desktopAccent, DesktopAccent(theme: theme)).environment(\.colorScheme, scheme)
                return try #require(ImageRenderer(content: view).cgImage).height
            }
            let short = try height("One paragraph.")
            let long = try height(String(repeating: "First paragraph.\n\nSecond paragraph.\n", count: 24))
            #expect(long == short)
        }
    }
}

extension CenterOverviewTests {
    @Test func summaryFollowsTheReleaseAndDoesNotInventCapabilitiesFromProse() {
        let package = ComponentJSON.object([
            "id": .string("technical-id"),
            "digest": .string("installed"),
            "manifest": .object(["description": .string("Installed release")])
        ])
        let entry = ComponentJSON.object(["digest": .string("offered"), "description": .string("Signed release")])
        func overview(_ offer: ComponentJSON?, _ copy: String?, _ installed: ComponentJSON?) -> CenterUsageGuide {
            let item = CenterItem(entry: offer, installation: installed, copy: copy.map { .object(["summary": .string($0)]) },
                                  update: nil, status: "available", memberNames: [])
            return CenterUsageGuide(item: item, usage: "You may be able to connect after approval.")
        }
        #expect(overview(entry, "本机可以准备草稿，暂不能发布。", package).summary == "本机可以准备草稿，暂不能发布。")
        #expect(overview(entry, "   ", package).summary == "Signed release")
        #expect(overview(nil, nil, package).summary == "Installed release")
        #expect(overview(nil, nil, package.updating("invalid", .bool(true))).summary.isEmpty)
        #expect(overview(nil, nil, .object(["id": .string("technical-id")])).summary.isEmpty)
    }
}
