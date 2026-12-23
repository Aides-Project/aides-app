import AidesCore
import Foundation

/// The component schema counts characters. Enforce the framework adapter's
/// UTF-8 budget and operation shape before any text leaves this host. A reply
/// must describe the requested pair even when it goes straight to Chat.
enum AppleTranslationBoundary {
    static func checkInput(_ input: CJ, operation: String, automatic: Bool) throws {
        guard let source = input["source"]?.stringValue, let target = input["target"]?.stringValue,
              source.utf8.count <= 11, target.utf8.count <= 11,
              TranslationSpec.language(source), TranslationSpec.language(target),
              ["availability", "translate", "download"].contains(operation)
        else { throw ComponentAdapterError.invalid }
        let translating = operation == "translate"
        guard input.objectValue?.count == (translating ? 3 : 2) else { throw ComponentAdapterError.invalid }
        if translating {
            // Automatic page data sources never carry a selected passage.
            guard !automatic else { throw ComponentAdapterError.denied }
            try checkText(input["text"], limit: 12_288)
        }
    }

    static func checkResult(_ result: CJ, input: CJ, operation: String) throws {
        let translating = operation == "translate"
        guard result.objectValue?.count == (translating ? 5 : 4),
              result["engine"] == .string("apple"), result["source"] == input["source"],
              result["target"] == input["target"], let status = result["status"]?.stringValue,
              status == "installed" || (operation == "availability" && ["supported", "unsupported"].contains(status))
        else { throw ComponentAdapterError.invalid }
        if translating { try checkText(result["text"], limit: 65_536) }
    }

    private static func checkText(_ value: CJ?, limit: Int) throws {
        guard let text = value?.stringValue else { throw ComponentAdapterError.invalid }
        guard text.utf8.count <= limit else { throw ComponentAdapterError.limit }
        guard !text.utf8.contains(0), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ComponentAdapterError.invalid }
    }
}
