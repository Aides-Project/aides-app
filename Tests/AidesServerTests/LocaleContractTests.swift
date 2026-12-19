import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Test func localeConformance() throws {
    let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path:"Fixtures/localization.json")
    let cases = try JSONDecoder().decode([ComponentJSON].self,from:Data(contentsOf:file))
    for c in cases {
        var manifest:[String:CJ] = ["schemaVersion":.int(1),"id":.string("demo"),"name":.string("Demo"),
            "version":.string("1.0.0"),"minAidesVersion":c["host"] ?? .string("0.7.0"),
            "views":.array([.object(["name":.string("Demo"),"id":.string("demo"),"entry":.string("views/demo.json")])])]
        if c["override"] == .bool(true) { manifest["defaultLocale"] = .string("fr") }
        var page:[String:CJ] = ["presentationVersion":c["version"] ?? .int(3),"title":.string("@l10n:demo.title"),
            "layout":.array([.object(["type":.string("text"),"text":c["text"] ?? .string("Literal")])])]
        page["state"] = c["state"]
        var files = ["component.json":try JSONEncoder().encode(manifest),"views/demo.json":try JSONEncoder().encode(page)]
        if c["en"] != .null {
            files["locales/" + (c["tag"]?.text ?? "en") + ".json"] = Data((c["en"]?.text ?? #"{"demo.title":"Demo","extra":"unused"}"#).utf8)
        }
        if let other = c["other"] { files["locales/" + (c["otherTag"]?.text ?? "fr") + ".json"] = Data(other.text.utf8) }
        let result = try? PackageContract(files:files).validate()
        #expect((result != nil) == c["valid"]?.boolValue, "\(c["name"]?.text ?? "")")
    }
}
