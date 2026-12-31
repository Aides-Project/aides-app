import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct BrowserCallbackCopyTests {
    @Test func onlyBundledMessagesCanReachTheBrowser() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let contents = root.appending(path: "Aides.app/Contents")
        let server = contents.appending(path: "Helpers/AidesServer")
        let folder = contents.appending(path: "Resources/Aides_AidesDesktop.bundle/Contents/Resources")
        try fm.createDirectory(at: server.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(BrowserCallbackCopy.resources(for: root.appending(path: "AidesServer")) == nil)
        let installed = try #require(BrowserCallbackCopy.resources(for: server))
        #expect(installed.path == folder.path)
        func put(_ tag: String, _ entries: [String: String]) throws {
            let data = try JSONSerialization.data(withJSONObject: ["name": tag, "messages": entries, "errors": [:]])
            try data.write(to: folder.appending(path: "Language." + tag + ".json"))
        }
        try put("en", Dictionary(uniqueKeysWithValues: BrowserCallbackCopy.Result.allCases.map { ($0.rawValue, $0.fallback) }))
        try put("pt", ["oauth.chatgpt.connected": "Ligado.", "oauth.loopback.invalid": "Inválido."])
        try put("zh-Hans", ["oauth.loopback.continue": "请返回 Aides 继续。"])
        try put("zh-Hant", ["oauth.loopback.continue": "請返回 Aides 繼續。"])
        let copy = BrowserCallbackCopy(catalog: InterfaceLanguageCatalog(root: installed))
        #expect(copy.text(.accepted, acceptLanguage: "zh-TW, zh-CN;q=0.7") == "請返回 Aides 繼續。")
        #expect(copy.text(.accepted, acceptLanguage: "zh-HK;q=0, zh-SG") == "请返回 Aides 继续。")
        #expect(copy.text(.connected, acceptLanguage: "en;q=0.2, pt-PT") == "Ligado.")
        #expect(copy.text(.invalid, acceptLanguage: "pt") == "Inválido.")
        #expect(copy.text(.retry, acceptLanguage: "pt") == BrowserCallbackCopy.Result.retry.fallback)
        for header: String? in [nil, "pt;code=DO_NOT_ECHO", "../pt", "pt?state=SECRET", String(repeating: "pt", count: 300)] {
            for result in BrowserCallbackCopy.Result.allCases {
                #expect(copy.text(result, acceptLanguage: header) == result.fallback)
            }
        }
        let alias = root.appending(path: "Alias.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: contents.deletingLastPathComponent())
        #expect(BrowserCallbackCopy.resources(for: alias.appending(path: "Contents/Helpers/AidesServer")) == nil)
    }
}
