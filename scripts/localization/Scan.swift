// Parse Swift source with the SwiftSyntax shipped in the selected Xcode toolchain.
// Ranges refer to the original UTF-8 bytes, including raw/multiline strings.
import Foundation
import SwiftParser
import SwiftSyntax

struct Literal: Encodable {
    let start: Int
    let end: Int
    let label: String?
    let arrayCount: Int?
    var key: String?
    var values = [String]()

    init(_ argument: LabeledExprSyntax) {
        let expr = argument.expression
        label = argument.label?.text
        arrayCount = expr.as(ArrayExprSyntax.self)?.elements.count
        start = expr.positionAfterSkippingLeadingTrivia.utf8Offset
        end = expr.endPositionBeforeTrailingTrivia.utf8Offset
        guard let string = expr.as(StringLiteralExprSyntax.self) else { return }
        if let plain = string.representedLiteralValue { key = plain; return }
        var bytes = Array(string.trimmedDescription.utf8)
        let segments = string.segments.compactMap { $0.as(ExpressionSegmentSyntax.self) }
        values = segments.map { $0.expressions.trimmedDescription }
        for (index, segment) in segments.enumerated().reversed() {
            let a = segment.positionAfterSkippingLeadingTrivia.utf8Offset - start
            let b = segment.endPositionBeforeTrailingTrivia.utf8Offset - start
            bytes.replaceSubrange(a..<b, with: "[[\(index + 1)]]".utf8)
        }
        let template = Parser.parse(source: String(decoding: bytes, as: UTF8.self))
        key = template.statements.first?.item.as(StringLiteralExprSyntax.self)?.representedLiteralValue
    }
}

struct Call: Encodable {
    let file: String
    let line: Int
    let name: String
    let start: Int
    let end: Int
    let args: [Literal]
}

final class Visitor: SyntaxVisitor {
    let file: String
    let positions: SourceLocationConverter
    var calls: [Call] = []
    init(_ file: String, _ root: SourceFileSyntax) {
        self.file = file
        positions = .init(fileName: file, tree: root)
        super.init(viewMode: .sourceAccurate)
    }
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.calledExpression.trimmedDescription
        switch name {
        case "ccText", "fileLabel", "commandText", "canvasLabel", "layoutLabel", "L10n.text", "L10n.lookup", "L10n.plural", "L10n.error",
             "Text", "Button", "Picker", "Toggle", "TextField", "SecureField", "Menu",
             "Link", "Label", "Section", "DisclosureGroup", "GroupBox", "NSMenuItem",
             "ContentUnavailableView", "ComponentSettingText", "ComponentSettingRow",
             "SettingsDetail": break
        default:
            guard let part = node.calledExpression.as(MemberAccessExprSyntax.self),
                  ["help", "accessibilityLabel", "accessibilityHint", "alert", "navigationTitle",
                   "confirmationDialog", "accessibilityValue"].contains(part.declName.baseName.text)
            else { return .visitChildren }
        }
        let spot = node.positionAfterSkippingLeadingTrivia
        let label = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        let type = name.hasPrefix("L10n.") ? name : (label ?? name)
        let args = node.arguments.map(Literal.init)
        if ["ccText", "fileLabel", "commandText", "canvasLabel", "layoutLabel"].contains(type) || type.hasPrefix("L10n.") || args.contains(where: { $0.key != nil }) {
            calls.append(Call(file: file, line: positions.location(for: spot).line, name: type,
                              start: spot.utf8Offset, end: node.endPositionBeforeTrailingTrivia.utf8Offset, args: args))
        }
        return .visitChildren
    }
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
for path in CommandLine.arguments.dropFirst() {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    if tree.hasError {
        FileHandle.standardError.write(Data("Cannot inspect invalid Swift source at \(path)\n".utf8))
        exit(1)
    }
    let visitor = Visitor(path, tree)
    visitor.walk(tree)
    print(String(decoding: try encoder.encode(visitor.calls), as: UTF8.self))
}
