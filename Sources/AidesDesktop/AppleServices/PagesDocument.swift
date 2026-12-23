import AidesCore
import CryptoKit
import Foundation

/// Localized template names are neither unique nor stable. Bind the choice to
/// the index, current identifier and name, and to one grant generation.
struct PagesTemplates {
    let ae: AutomationSession
    let generation: UUID

    private func entry(_ index: Int) throws -> (id: String, name: String) {
        let ref = AEObject.application.child(.template, .index(index))
        let id = try ae.get(.id, of: ref).text()
        let name = try ae.get(.name, of: ref).text()
        guard !id.isEmpty, !name.isEmpty, name.utf8.count <= 512, id.utf8.count <= 4096,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw AppleFailure.invalid }
        let digest = SHA256.hash(data: Data("\(generation)|\(index)|\(id)\0\(name)".utf8))
        return ("\(index)." + Data(digest).base64EncodedString(), name)
    }

    func list(offset: Int) throws -> ComponentJSON {
        let total = try ae.count(.template)
        guard total <= 100_000, offset <= total else { throw AppleFailure.conflict }
        let end = min(offset + 20, total)
        let items: [ComponentJSON] = try (offset..<end).map {
            let item = try entry($0 + 1)
            return .object(["id": .string(item.id), "name": .string(item.name)])
        }
        var result: [String: ComponentJSON] = ["items": .array(items)]
        if end < total { result["next"] = .number(Double(end)) }
        return .object(result)
    }

    func make(_ token: String?) throws -> AEObject {
        guard let token else { return try ae.make(.document) }
        guard let index = Int(token.prefix { $0 != "." }), (1...100_000).contains(index),
              index <= (try ae.count(.template)), try entry(index).id == token else { throw AppleFailure.conflict }
        let ref = AEObject.application.child(.template, .index(index))
        let doc = try ae.make(.document, properties: [.documentTemplate: .reference(ref)])
        // Confirm the applied template before accepting any output.
        let applied = try ae.get(.id, of: doc.property(.documentTemplate)).text()
        guard try applied == ae.get(.id, of: ref).text(), try entry(index).id == token else { throw AppleFailure.conflict }
        return doc
    }
}

struct PagesDocument {
    typealias Part = PagesPlan.Part
    let ae: AutomationSession
    let doc: AEObject
    let hasBody: Bool

    init(_ ae: AutomationSession, _ doc: AEObject) throws {
        self.ae = ae
        self.doc = doc
        self.hasBody = try ae.get(.documentBody, of: doc).bool()
    }

    func child(_ kind: AEKind, index: Int, of parent: AEObject? = nil) throws -> AEObject {
        let scope = parent ?? doc
        guard index > 0, index <= (try ae.count(kind, of: scope)) else { throw AppleFailure.conflict }
        return scope.child(kind, .index(index))
    }

    func textObject(_ part: Part, _ index: Int) throws -> AEObject {
        switch part {
        case .item: return try child(.textItem, index: index).property(.objectText)
        case .shape: return try child(.shape, index: index).property(.objectText)
        case .placeholder: return try child(.placeholder, index: index)
        case .body where hasBody: return doc.property(.bodyText)
        case .paragraph where hasBody: return try child(.paragraph, index: index, of: doc.property(.bodyText))
        case .page where hasBody: return try child(.page, index: index).property(.bodyText)
        case .section where hasBody: return try child(.section, index: index).property(.bodyText)
        default: throw AppleFailure.unsupported
        }
    }

    func summary() throws -> [String: ComponentJSON] {
        var result = [String: ComponentJSON]()
        for (field, kind) in [("pages", AEKind.page), ("sections", .section), ("tables", .table), ("images", .image)] {
            result[field] = try .number(Double(ae.count(kind, of: doc)))
        }
        guard result["pages"]?.intValue ?? 0 > 0 else { throw AppleFailure.conflict }
        return result
    }

    func inspect(_ part: Part, index: Int, offset: Int, version: String) throws -> ComponentJSON {
        var fields = try summary()
        fields["version"] = .string(version)
        fields["hasBody"] = .bool(hasBody)
        let paragraphs = try hasBody ? ae.count(.paragraph, of: doc.property(.bodyText)) : 0
        fields["paragraphs"] = .number(Double(paragraphs))
        for (field, kind) in [("textItems", AEKind.textItem), ("shapes", .shape), ("placeholders", .placeholder)] {
            fields[field] = try .number(Double(ae.count(kind, of: doc)))
        }
        if part != .summary {
            let object = try textObject(part, index)
            if part == .placeholder {
                let tag = try ae.get(.tag, of: object)
                if !tag.isMissing {
                    let label = try tag.text()
                    guard label.utf8.count <= 1024 else { throw AppleFailure.tooLarge }
                    fields["tag"] = .string(label)
                }
            }
            let text = try ae.read(object).text()
            guard let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex) else {
                throw AppleFailure.conflict
            }
            let content = text[start...].prefix(4096)
            guard content.utf8.count <= 65536 else { throw AppleFailure.tooLarge }
            fields["text"] = .string(String(content))
            if content.endIndex < text.endIndex { fields["next"] = .number(Double(offset + content.count)) }
        }
        return .object(fields)
    }

    func validateUnchanged() throws {
        guard let id = doc.id, try ae.get(.id, of: doc).text() == id,
              try !ae.get(.modified, of: doc).bool(), try !ae.get(.protectedDocument, of: doc).bool()
        else { throw AppleFailure.conflict }
    }
}
