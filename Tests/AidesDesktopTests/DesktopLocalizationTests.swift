import Foundation
import Testing
@testable import AidesDesktop

struct DesktopLocalizationTests {
    @Test func chineseResourcesHaveUniqueKeysAndKeepAllPlaceholders() throws {
        var seen = Set<String>()
        for name in ["zh-Hans", "Models.zh-Hans", "Errors.zh-Hans"] {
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
