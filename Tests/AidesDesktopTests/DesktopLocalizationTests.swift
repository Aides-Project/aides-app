import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct DesktopLocalizationTests {
    @Test func systemResolvesTheHostLanguageBeforeMatchingComponentTables() {
        #expect(AppLanguage.systemLanguage(from: []) == .english)
        #expect(AppLanguage.systemLanguage(from: ["fr-CA", "zh-Hans"]) == .english)
        #expect(AppLanguage.systemLanguage(from: ["en", "zh-Hans"]) == .english)
        #expect(AppLanguage.systemLanguage(from: ["zh-CN", "en"]) == .simplifiedChinese)
        #expect(AppLanguage.systemLanguage(from: ["zh-Hans-SG"]) == .simplifiedChinese)
        #expect(AppLanguage.systemLanguage(from: ["zh-Hant-HK", "zh-Hans"]) == .english)
        #expect(AppLanguage.systemLanguage(from: ["zh-TW"]) == .english)
    }

    @MainActor @Test func languageAndColorModeUseTheSameSystemOption() {
        #expect(AppLanguage.system.label == DesktopAppearance.system.label)
        #expect(AppLanguage.system.label == L10n.text("System"))
        for (language, system, light, dark) in [
            (AppLanguage.english, "System", "Light", "Dark"),
            (AppLanguage.simplifiedChinese, "跟随系统", "浅色", "深色")
        ] {
            let languageChoices = LanguagePicker.options(in: language).map(\.title)
            let modeChoices = DesktopAppearance.allCases.map { $0.label(in: language) }
            #expect(languageChoices == [system, "English", "简体中文"])
            #expect(modeChoices == [system, light, dark])
            #expect(AppLanguage.system.label(in: language) == DesktopAppearance.system.label(in: language))
            #expect(!(languageChoices + modeChoices).contains("System language"))
        }
    }

    @Test func everyBundledInterfaceTableIsRegisteredExactlyOnce() throws {
        let base = try #require(Bundle.module.url(forResource: "zh-Hans", withExtension: "json"))
        let resources = try FileManager.default.contentsOfDirectory(atPath: base.deletingLastPathComponent().path)
        let tables = resources.filter { $0.hasSuffix(".zh-Hans.json") && $0 != "Errors.zh-Hans.json" }
        #expect(L10n.interfaceFiles.map { $0 + ".json" } == ["zh-Hans.json"] + tables.sorted())
    }

    @Test func olderHostErrorsOfferAvailableActionsWithoutMatchingPartialText() {
        let range = "Nothing was sent to the cloud. Specify which turns to exclude, or remove previous sources and use only this message."
        let source = "Remove the prior source or clarify which material to use."
        #expect(L10n.error(range, language: .english) ==
            "Nothing was sent to the cloud. The host couldn’t verify the chat range. Update the workspace host and try again.")
        #expect(L10n.error(range, language: .simplifiedChinese) == "未发送到云端。主机未能核实聊天范围。请更新工作区主机后再试。")
        #expect(L10n.error(source, language: .english) == "Clear the previous source from the draft, then review what you want to send.")
        #expect(L10n.error(source, language: .simplifiedChinese) == "请清除草稿中的旧来源，再核对要发送的内容。")
        for raw in ["“" + source + "”", range + " (sample)"] {
            #expect(L10n.error(raw, language: .english) == raw)
            #expect(L10n.error(raw, language: .simplifiedChinese) == raw)
        }
    }

    @Test func richChatActionLabelsAndRecoveryMessagesUseTheInterfaceLanguage() {
        for (key, value) in [
            "Aides handoff from": "Aides 转交的请求来自",
            "Continue": "继续",
            "Allow cloud use once": "允许本次使用云模型",
            "Press Return to apply this value.": "按回车键应用此值。",
            "Select rows with the arrow keys. Press Command-C to copy the selection.": "用方向键选择行，按 Command-C 复制所选内容。",
            "The canvas changed. Use the latest version or save a copy.": "画布已更改。请使用最新版本或保存副本。",
            "Rotate camera left": "向左旋转镜头",
            "Show all results": "显示全部结果",
            "Expand canvas": "展开画布",
            "Copy full diff": "复制完整差异",
            "Export or import a canvas": "导出或导入画布",
            "Analyze with two agents": "使用两位助手分别分析",
            "Review the selected CSV summary and canvas request.": "请核对所选 CSV 汇总表和画布设置。"
        ] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) == value)
        }
    }

    #if DEBUG
    @Test func connectionTitlesIdentifyTheAccessBeingRequestedInBothLanguages() throws {
        let name = "consent-localization-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            localization.language = .english
            #expect(GoogleDrivePurpose.view.title == "Google Drive files")
            #expect(GoogleDrivePurpose.agent.title == "Google Drive for local agents")
            #expect(MailConsent.gmail.title == "Manual Gmail access")
            #expect(MailConsent.gmailagent.title == "Gmail for local agents")
            #expect(MailConsent.gmailagent.label("mail.cloud") == "Previous cloud permission unavailable")
            localization.language = .simplifiedChinese
            #expect(GoogleDrivePurpose.view.title == "Google 云端硬盘文件")
            #expect(GoogleDrivePurpose.agent.title == "供本地智能体使用的 Google 云端硬盘")
            #expect(MailConsent.gmail.title == "手动访问 Gmail")
            #expect(MailConsent.gmailagent.title == "供本地智能体使用的 Gmail")
            #expect(MailConsent.gmailagent.label("mail.cloud") == "原云端权限已不可用")
        }
    }

    @MainActor @Test func richChatLanguageChangesPreserveLiteralFilenamesAndAgentCounts() throws {
        let name = "rich-chat-localization-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            let filename = "分析 · [[2]].swift"
            localization.language = .simplifiedChinese
            #expect(L10n.text("View diff for \(filename)") == "查看 分析 · [[2]].swift 的差异")
            #expect(ChatAgentProgress.summary(1) == "已完成 1 / 2 项文档分析")
            localization.language = .english
            #expect(L10n.text("View diff for \(filename)") == "View diff for 分析 · [[2]].swift")
            #expect(ChatAgentProgress.summary(1) == "1 of 2 document analyses completed")
        }
    }
    #endif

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
        #expect(!seen.contains("System language"), "Language and Color mode both use the System option")
        #expect(!seen.contains("Component language"))
        #expect(!seen.contains("Follow Aides"))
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
