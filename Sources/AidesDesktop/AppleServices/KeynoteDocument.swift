import AidesCore
import CryptoKit
import Foundation

/// Operates exclusively within an AutomationSession's native worker block.
struct KeynoteDocument {
    let ae: AutomationSession
    let doc: AEObject
    let count: Int

    init(_ ae: AutomationSession, _ doc: AEObject) throws {
        guard ae.target == .keynote, try !ae.get(.autoPlay, of: doc).bool() else { throw AppleFailure.unauthorized }
        let total = try ae.count(.slide, of: doc)
        guard (1...512).contains(total) else { throw AppleFailure.unsupported }
        self.ae = ae
        self.doc = doc
        count = total
    }

    func slide(_ index: Int) throws -> AEObject {
        guard (1...count).contains(index) else { throw AppleFailure.conflict }
        return doc.child(.slide, .index(index))
    }

    private static func themeID(_ ae: AutomationSession, _ theme: AEObject, _ generation: UUID) throws -> String {
        let identifier = try ae.get(.id, of: theme).text()
        guard !identifier.isEmpty, identifier.utf8.count <= 4096 else { throw AppleFailure.invalid }
        return Data(SHA256.hash(data: Data((generation.uuidString + identifier).utf8))).base64EncodedString()
    }

    static func themes(_ ae: AutomationSession, generation: UUID, offset: Int) throws -> ComponentJSON {
        let total = try ae.count(.theme)
        guard total <= 4096, offset <= total else { throw AppleFailure.conflict }
        let end = min(offset + 20, total)
        let items: [ComponentJSON] = try (offset..<end).map { i in
            let item = AEObject.application.child(.theme, .index(i + 1))
            let name = try ae.get(.name, of: item).text()
            guard name.utf8.count <= 256 else { throw AppleFailure.tooLarge }
            return try .object(["name": .string(name), "id": .string(themeID(ae, item, generation))])
        }
        var response: [String: ComponentJSON] = ["items": .array(items)]
        if end < total { response["next"] = .number(Double(end)) }
        return .object(response)
    }

    static func create(_ ae: AutomationSession, theme: String, generation: UUID) throws -> AEObject {
        if theme.isEmpty { return try ae.make(.document) }
        let total = try ae.count(.theme)
        guard (1...4096).contains(total) else { throw AppleFailure.conflict }
        for i in 1...total {
            let option = AEObject.application.child(.theme, .index(i))
            if try themeID(ae, option, generation) == theme {
                let ref = try AEObject.application.child(.theme, .id(ae.get(.id, of: option).text()))
                guard try themeID(ae, ref, generation) == theme else { throw AppleFailure.conflict }
                let result = try ae.make(.document, properties: [.documentTheme: .reference(ref)])
                guard try themeID(ae, result.property(.documentTheme), generation) == theme else { throw AppleFailure.unknown }
                return result
            }
        }
        throw AppleFailure.conflict
    }

    func layouts() throws -> [String] {
        let total = try ae.count(.layout, of: doc)
        guard (1...256).contains(total) else { throw AppleFailure.unsupported }
        return try (1...total).map {
            let name = try ae.get(.name, of: doc.child(.layout, .index($0))).text()
            guard !name.isEmpty, name.utf8.count <= 256 else { throw AppleFailure.unsupported }
            return name
        }
    }

    func layout(_ name: String) throws -> AEObject {
        let items = try layouts()
        let matches = items.indices.filter { items[$0] == name }
        guard matches.count == 1, let match = matches.first else { throw AppleFailure.conflict }
        return doc.child(.layout, .index(match + 1))
    }

    func text(_ slide: AEObject, title: Bool) throws -> String {
        guard try ae.get(title ? .titleShowing : .bodyShowing, of: slide).bool() else { return "" }
        return try ae.get(.objectText, of: slide.property(title ? .defaultTitleItem : .defaultBodyItem)).text()
    }

    func inspect(_ index: Int, notes: Bool, version: String) throws -> ComponentJSON {
        let item = try slide(index)
        var values: [String: ComponentJSON] = try [
            "theme": .string(ae.get(.name, of: doc.property(.documentTheme)).text()),
            "layouts": .array(layouts().map(ComponentJSON.string)),
            "version": .string(version), "slides": .number(Double(count)), "slide": .number(Double(index)),
            "width": .number(ae.get(.width, of: doc).double()), "height": .number(ae.get(.height, of: doc).double()),
            "layout": .string(ae.get(.name, of: item.property(.baseLayout)).text()),
            "skipped": .bool(ae.get(.skipped, of: item).bool()),
            "title": .string(text(item, title: true)), "body": .string(text(item, title: false)),
            "images": .number(Double(ae.count(.image, of: item))),
            "tables": .number(Double(ae.count(.table, of: item))),
            "charts": .number(Double(ae.count(.chart, of: item)))
        ]
        if notes { values["notes"] = try .string(ae.get(.presenterNotes, of: item).text()) }
        let result = ComponentJSON.object(values)
        try ae.confirm(try ae.count(.slide, of: doc) == count)
        try ae.finishCopy(doc)
        guard try JSONEncoder().encode(result).count < 1 << 20 else { throw AppleFailure.tooLarge }
        return result
    }

    func present(_ index: Int) throws -> ComponentJSON {
        let item = try slide(index)
        guard try !ae.get(.skipped, of: item).bool() else { throw AppleFailure.unauthorized }
        try ae.present(doc, from: item)
        return try showReceipt(expected: index, stop: false)
    }

    static func control(_ ae: AutomationSession, _ action: AEShow) throws -> ComponentJSON {
        let deck = try KeynoteDocument(ae, ae.presentation())
        try ae.control(action, document: deck.doc)
        return try deck.showReceipt(expected: nil, stop: action == .stop)
    }

    private func showReceipt(expected: Int?, stop: Bool) throws -> ComponentJSON {
        let playing = try ae.get(.playing, of: .application).bool()
        if !playing {
            try ae.confirm(expected == nil && ae.presenting == nil)
            return .object(["status": .string("stopped")])
        }
        let index = try ae.get(.slideNumber, of: doc.property(.currentSlide)).int()
        let item = try slide(index)
        let visible = try !ae.get(.skipped, of: item).bool()
        try ae.confirm(!stop && ae.presenting == doc && visible && (expected == nil || expected == index))
        return .object(["status": .string("playing"), "slide": .number(Double(index))])
    }
}
