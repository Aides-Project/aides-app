import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct SettingsFieldDraftTests {
    @Test func untouchedValuesTrackChangesAndConflictsRequireExplicitReview() {
        var field = SettingsFieldDraft("")
        field.receive("English")
        #expect(!field.dirty && field.value == "English")
        field.value = "中文"
        field.receive("English")
        #expect(field.dirty && !field.conflict)
        field.receive("Short")
        #expect(field.conflict && field.value == "中文" && field.latest == "Short")
        field.keepDraft()
        field.receive("Short")
        #expect(field.dirty && !field.conflict)
        field.receive("Long")
        #expect(field.conflict)
        field.useLatest()
        #expect(!field.dirty && !field.conflict && field.value == "Long")
    }

    @Test func optionalModelCanBeClearedAndConvergesWithoutFalseConflicts() {
        var field = SettingsFieldDraft<UUID?>(UUID())
        field.value = nil
        field.receive(UUID())
        #expect(field.conflict && field.value == nil)
        field.receive(nil)
        #expect(!field.conflict && !field.dirty)
        field.value = UUID()
        field.receive(UUID())
        field.value = field.latest
        #expect(!field.conflict && !field.dirty)
    }

    @Test func areaCollisionsAreIndependentAndNeverCrossAreas() {
        var area = Area(name: "Work", icon: .book, sortOrder: 0)
        var edit = AreaSettingsView.Fields(area)
        edit.name.value = "计划"
        area.tint = .teal
        edit.receive(.init(area))
        #expect(edit.tint.value == .teal && !edit.conflict && edit.matches(area))
        area.name = "Work 2"
        #expect(!edit.matches(area))
        edit.receive(.init(area))
        #expect(edit.name.value == "计划" && edit.conflict)
        edit.icon.value = .star
        area.icon = .heart
        edit.receive(.init(area))
        edit.name.useLatest()
        #expect(edit.name.value == "Work 2" && edit.icon.conflict && edit.dirty)
        let other = Area(name: "Other", icon: .house, sortOrder: 1)
        edit.receive(.init(other))
        #expect(edit.matches(other) && !edit.dirty && !edit.conflict)
    }
}

extension SettingsFieldDraftTests {
    @Test func installedLanguagesChangeWithoutWritingEitherDevicesPreferences() async throws {
        let first = "aides.settings.first." + UUID().uuidString
        let second = "aides.settings.second." + UUID().uuidString
        let a = try #require(UserDefaults(suiteName: first))
        let b = try #require(UserDefaults(suiteName: second))
        defer {
            a.removePersistentDomain(forName: first)
            b.removePersistentDomain(forName: second)
        }
        let local = DesktopLocalization(preferences: a)
        let peer = DesktopLocalization(preferences: b)
        local.language = .simplifiedChinese
        peer.language = .english
        @MainActor final class Catalog { var revision = 1 }
        let catalog = Catalog()
        let client = ComponentClient(area: nil) { fields in
            if fields["action"] == .string("revision") {
                return .object(["revision": .number(Double(catalog.revision))])
            }
            try #require(fields["action"] == .string("catalog") && fields["languagesOnly"] == .bool(true))
            let item = ComponentJSON.object(["id": .string("fixture"),
                "languages": .array([.string("en"), .string("fr"), .string("zh-Hans")])])
            return .object(["revision": .number(Double(catalog.revision)),
                            "installations": .array(catalog.revision == 2 ? [item] : [])])
        }
        let interfaceNames = AppLanguage.allCases.map(\.label)
        #expect(interfaceNames.contains("English") && interfaceNames.contains("简体中文"))
        #expect(!interfaceNames.contains("System") && !interfaceNames.contains("跟随系统"))
        for stamp in 1...3 {
            catalog.revision = stamp
            await client.refresh(languagesOnly: true)
            #expect(client.revision == stamp)
            let expected = stamp == 2 ? ["en", "fr", "zh-Hans"] : []
            #expect(client.installations.flatMap { $0.strings("languages") } == expected)
            #expect(LanguagePicker.options(in: local.language).map(\.title) == interfaceNames)
            #expect(LanguagePicker.options(in: peer.language).map(\.title) == interfaceNames)
            #expect(local.language == .simplifiedChinese && peer.language == .english)
        }
    }
}
