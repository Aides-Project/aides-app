#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Run this suite on its own with AIDES_SCOPE_SCREENS set to a fresh absolute
/// directory. The only inputs are the synthetic originals and conditions below.
/// No workspace, model, account, network client or visible window is involved.
@MainActor
struct ComparisonScopeScreensTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SCOPE_SCREENS"]?.isEmpty == false))
    func narrowScopeAndDelivery() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_SCOPE_SCREENS"])
        try #require(path.hasPrefix("/"))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        // SwiftUI can populate picker labels outside the local task. The
        // argument-domain override lives only in this test process.
        let arguments = UserDefaults.standard
        let prior = arguments.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { arguments.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        for english in [false, true] {
            let language: AppLanguage = english ? .english : .simplifiedChinese
            var domain = prior
            domain["aides.language"] = language.rawValue
            arguments.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            let suite = "scope-screens-\(UUID().uuidString)"
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            preferences.set("light", forKey: "aides.appearance")
            preferences.set(DesktopTypography.uiRange.upperBound, forKey: DesktopTypography.uiKey)
            preferences.set(DesktopTypography.contentRange.upperBound, forKey: DesktopTypography.contentKey)
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                let question = english
                    ? "Compare the quotes.\nCheck the quantity.\nVerify delivery dates.\nGive a short answer.\nThe venue is Elm Hall."
                    : "比较两份报价。\n核对供货数量。\n核实到货日期。\n简短总结。\n会场是桂花厅。"
                let originals = ["Quote A: 15 units.", "Quote B: 16 units."]
                let home: ComparisonDraft? = ComparisonDraft(question: question, originals: originals, mode: .home)
                let inline = ComparisonDraft.inline(([question] + originals).joined(separator: "\n"))
                let drafts = try [#require(home), #require(inline)]
                for draft in drafts {
                    let name = (english ? "en-" : "zh-") + (draft.mode == .home ? "home-" : "inline-")
                    try await snapshots(draft, prefix: name, defaults: preferences, in: directory)
                    let restricted = english
                        ? "Check arrival times.\nDo not show the following supplement to either reviewer.\nOakMemo733."
                        : "检查到货时间。\n我没有授权两位核对员阅读以下补充说明。\n备注 OakMemo733。"
                    var isolated = ComparisonDraft(question: restricted, originals: draft.originals, mode: draft.mode)
                    try #require(isolated.requiresWithholding && isolated.delivery == nil)
                    isolated.separateChecks = draft.mode == .inline
                    for decided in [false, true] {
                        let label = name + (decided ? "kept" : "restricted")
                        if decided {
                            isolated.withholdAll()
                            try #require(isolated.delivery?.conditions.isEmpty == true)
                        }
                        let editor = ComparisonScopeEditor(draft: .constant(isolated), supportsSeparateChecks: true)
                        try await capture(editor, defaults: preferences, choices: 1,
                                          file: directory.appending(path: label + ".png"))
                    }
                }
            }
        }
    }

    private func snapshots(_ initial: ComparisonDraft, prefix: String, defaults: UserDefaults,
                           in directory: URL) async throws {
        try #require(initial.slots.count == 5 && initial.choices.count == 5)
        try #require(initial.choices.allSatisfy { $0 == nil })
        try #require(initial.delivery == nil)
        func editor(_ name: String, _ draft: ComparisonDraft) async throws {
            try await capture(ComparisonScopeEditor(draft: .constant(draft)), defaults: defaults,
                              choices: draft.choices.count, file: directory.appending(path: prefix + name + ".png"))
        }
        try await editor("unassigned", initial)
        var mixed = initial
        mixed.choices[1] = .firstAndMain
        try #require(mixed.delivery == nil)
        try await editor("partial", mixed)
        mixed.choices = [.checksAndMain, .firstAndMain, .secondAndMain, .main, .withheld]
        let delivery = try #require(mixed.delivery)
        try #require(mixed.block == nil)
        try await editor("mixed", mixed)
        var separate = mixed
        separate.separateChecks = true
        separate.choices = [.main, .withheld, .secondAndMain, .main, .withheld]
        try #require(separate.delivery != nil && separate.partNumbers(for: .first).isEmpty)
        try await capture(ComparisonScopeEditor(draft: .constant(separate), supportsSeparateChecks: true),
                          defaults: defaults, choices: separate.choices.count + 1,
                          file: directory.appending(path: prefix + "mixed-separate.png"))
        let privateText = mixed.slots[4].trimmingCharacters(in: .whitespacesAndNewlines)
        for text in [delivery.question(for: .planning), delivery.question(for: .first),
                     delivery.question(for: .second), delivery.question(for: .answer)] {
            #expect(!text.contains(privateText))
        }
        try await capture(ComparisonScopePreview(delivery: delivery, originals: mixed.originals), defaults: defaults,
                          choices: 0, file: directory.appending(path: prefix + "preview.png"))

        var originals = initial
        originals.withholdAll()
        try #require(originals.choices.allSatisfy { $0 == .withheld })
        try #require(originals.delivery != nil)
        try await editor("originals", originals)

        var changed = initial
        changed.shareAll()
        try #require(changed.allPartsShared)
        try await editor("shared", changed)
        changed.choices[4] = .secondAndMain
        try #require(!changed.allPartsShared && !changed.hasWithheld)
        try await editor("no-local", changed)
        let note = prefix.hasPrefix("zh-") ? "含税交付。" : "Taxes included."
        let lead = prefix.hasPrefix("zh-") ? "比较总价。" : "Compare prices."
        var duplicate = ComparisonDraft(question: [lead, note, note].joined(separator: "\n"),
                                        originals: initial.originals, mode: initial.mode)
        duplicate.choices = [.checksAndMain, .withheld, .firstAndMain]
        try #require(duplicate.delivery == nil && duplicate.otherCopies.first?.sent == [3])
        try await editor("copy-pending", duplicate)
        duplicate.setCopiesApproved(true)
        try #require(duplicate.delivery != nil)
        try await editor("duplicate", duplicate)
        let privateLead = prefix.hasPrefix("zh-") ? "此条保密。" : "Keep this private."
        var conflict = ComparisonDraft(question: [privateLead, note, note].joined(separator: "\n"),
                                       originals: initial.originals, mode: initial.mode)
        conflict.choices = [.withheld, .withheld, .firstAndMain]
        try #require(conflict.disclosureConflict && conflict.delivery == nil)
        try await editor("copy-conflict", conflict)
        changed.choices[4] = .withheld
        try #require(changed.choices.dropLast().allSatisfy { $0 == .checksAndMain })
        try #require(changed.delivery != nil)
        try await editor("shared-then-edited", changed)
    }

    private func capture(_ view: some View, defaults: UserDefaults, choices: Int, file: URL) async throws {
        let host = NSHostingView(rootView: view.padding(20).frame(width: 390, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .desktopWindowStyle().defaultAppStorage(defaults))
        let panel = NSPanel(contentRect: .init(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        defer { panel.contentView = nil; panel.close() }
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(50))
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        try #require(!panel.isVisible && host.bounds.width == 390 && host.bounds.height > 200)
        func pickers(_ view: NSView) -> [DesktopPickerTrigger] {
            if let picker = view as? DesktopPickerTrigger { return [picker] }
            return view.subviews.flatMap { pickers($0) }
        }
        let controls = pickers(host)
        #expect(controls.count == choices)
        for picker in controls {
            let frame = picker.convert(picker.bounds, to: host)
            #expect(!frame.isEmpty && host.bounds.contains(frame))
            #expect(picker.intrinsicContentSize.width <= frame.width + 1)
        }
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: file, options: .withoutOverwriting)
    }
}
#endif
