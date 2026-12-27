import AidesCore
import Foundation

extension ProjectEditDirective {
    /// Called only after the ordinary user-message exclusions. Do not infer
    /// parent creation from a filename, a missing directory, or a model plan.
    static func requestedDirectory(_ text: String) -> Self? {
        let pattern = #"^\s*(?:(?:please\s+)?(?:create|make|add)\s+(?:(?:a|the)\s+)?(?:new\s+)?(?:directory|folder)\s+|(?:请)?(?:帮我)?(?:新建|创建)(?:一个)?(?:目录|文件夹)\s*)([\p{L}\p{N}_./-]+?)\s*[.。!！]?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text),
              let path = try? ProjectRelativePath(String(text[range])),
              ProjectEditRiskPolicy.target(path.value) != .blocked else { return nil }
        var directive = Self()
        directive.directoryPath = path.value
        directive.changes = [.init(kind: .create, name: path.value)]
        directive.requiresReview = true
        return directive
    }
}
