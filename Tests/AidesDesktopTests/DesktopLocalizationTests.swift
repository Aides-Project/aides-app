import Foundation
import Testing
@testable import AidesDesktop

struct DesktopLocalizationTests {
    @Test func languageAndThemeUseTheSameSystemOption() {
        #expect(AppLanguage.system.label == DesktopAppearance.system.label)
        #expect(AppLanguage.system.label == L10n.text("System"))
        for (language, system, light, dark) in [
            (AppLanguage.english, "System", "Light", "Dark"),
            (AppLanguage.simplifiedChinese, "跟随系统", "浅色", "深色")
        ] {
            let languageChoices = AppLanguage.allCases.map { $0.label(in: language) }
            let themeChoices = DesktopAppearance.allCases.map { $0.label(in: language) }
            #expect(languageChoices == [system, "English", "简体中文"])
            #expect(themeChoices == [system, light, dark])
            #expect(AppLanguage.system.label(in: language) == DesktopAppearance.system.label(in: language))
            #expect(!(languageChoices + themeChoices).contains("System language"))
        }
    }

    @Test func chineseResourcesHaveUniqueKeysAndKeepAllPlaceholders() throws {
        var seen = Set<String>()
        for name in L10n.interfaceFiles + ["Errors.zh-Hans"] {
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
            let data = try Data(contentsOf: url)
            let entries = try JSONDecoder().decode([String: String].self, from: data)
            #expect(!entries.isEmpty)
            // JSONDecoder silently collapses duplicate keys in one file. A flat
            // string dictionary must contain exactly two JSON strings per key.
            let json = String(decoding: data, as: UTF8.self)
            let strings = json.matches(of: #/"(?:\\.|[^"\\])*"/#)
            #expect(strings.count == entries.count * 2, "Repeated key in \(name)")
            for (key, translation) in entries {
                #expect(seen.insert(key).inserted, "Repeated key in \(name): \(key)")
                let source = placeholders(key)
                #expect(source == placeholders(translation), "Placeholder mismatch for \(key)")
                #expect(L10n.lookup(key, language: .simplifiedChinese) == translation)
                #expect(L10n.error(key, language: .simplifiedChinese) == translation)
            }
        }
        #expect(!seen.contains("System language"), "Language and Theme both use the System option")
        #expect(!seen.contains("General & Appearance"))
    }

    @Test func settingsGroupsAndUsageHaveLocalizedTitles() {
        for (key, value) in [
            "App": "应用", "AI": "智能助手", "Workspace": "工作区",
            "General": "通用", "Appearance": "外观", "Usage & Billing": "用量与计费",
            "Recorded workspace usage": "工作区已记录用量", "Not recorded": "未记录",
            "Current connections and billing methods": "当前连接与计费方式"
        ] {
            #expect(L10n.lookup(key, language: .simplifiedChinese) == value)
            #expect(L10n.lookup(key, language: .english) == key)
        }
    }

    private func placeholders(_ text: String) -> [String] {
        text.matches(of: #/\[\[[1-9][0-9]*\]\]/#).map { String($0.output) }.sorted()
    }

    @Test func oldAndCurrentServerErrorsUseTheSameTranslationsAsTheInterface() {
        let translations = [
            "Use the packaged aides app to start a local server, or start AidesServer manually.":
                "请使用打包版 Aides 启动本地服务器，或手动启动 AidesServer。",
            "Add cloud connections in Cloud Providers.": "请在「云端模型」中添加云连接。",
            "The model and its context exceed the available MLX memory budget.": "模型及其上下文超出 MLX 可用内存预算。",
            "Choose a local model with image input to send pictures.": "请选择支持图像输入的本地模型发送图片。"
        ]
        for (key, translation) in translations {
            #expect(L10n.error(key, language: .simplifiedChinese) == translation)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == translation)
            #expect(L10n.error(key, language: .english) == key)
        }
        #expect(L10n.error("The server returned status 409.", language: .simplifiedChinese) == "服务器返回状态码 409。")
        let old = "Configure an official, signed-in CLI on the host using Test."
        #expect(L10n.error(old, language: .simplifiedChinese) == "请在服务器主机上通过 Test 配置已登录的官方命令行工具。")
        let unknown = "Missing remote data [[1]]"
        #expect(L10n.error(unknown, language: .simplifiedChinese) == unknown)
    }
}
