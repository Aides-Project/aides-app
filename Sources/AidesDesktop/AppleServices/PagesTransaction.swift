import AidesCore
import Foundation

/// Only temporary files supplied by the host reach this layer. The adapter
/// publishes a separate copy after this synchronous transaction succeeds.
struct PagesTransaction: Sendable {
    let plan: PagesPlan
    let generation: UUID
    let version: String
    let document: URL?
    let image: URL?
    let output: URL?

    struct Result: Sendable {
        let value: ComponentJSON
        let export: PagesExport?
        init(_ value: ComponentJSON, export: PagesExport? = nil) {
            self.value = value
            self.export = export
        }
    }

    func perform(_ ae: AutomationSession) throws -> Result {
        guard ae.target == .pages, ae.operation == plan.operation else { throw AppleFailure.unauthorized }
        let object: AEObject
        switch plan.action {
        case .templates: throw AppleFailure.invalid
        case .create(let template, _):
            object = try PagesTemplates(ae: ae, generation: generation).make(template)
        default:
            guard let document, !version.isEmpty else { throw AppleFailure.unauthorized }
            if let expected = plan.version, version != expected { throw AppleFailure.conflict }
            object = try ae.open(document)
        }
        let current = try PagesDocument(ae, object)
        if plan.requiresSource { try current.validateUnchanged() }
        switch plan.action {
        case .inspect(let part, let index, let offset):
            let projection = try current.inspect(part, index: index, offset: offset, version: version)
            try current.validateUnchanged()
            try ae.confirm(projection["version"]?.stringValue == version)
            try ae.finishCopy(object)
            return Result(projection)
        case .open:
            var receipt = try current.summary()
            try current.validateUnchanged()
            try ae.confirm(try ae.get(.file, of: object).url().standardizedFileURL.path == document?.path)
            receipt["status"] = .string("opened")
            return Result(.object(receipt))
        default: break
        }
        guard let output else { throw AppleFailure.unauthorized }
        if case let .export(format) = plan.action {
            let summary = try current.summary()
            guard let pages = summary["pages"]?.intValue else { throw AppleFailure.conflict }
            let text = try current.representative()
            try current.validateUnchanged()
            try ae.export(object, to: output, as: format)
            try current.validateUnchanged()
            try ae.confirm(try current.representative() == text && current.summary() == summary)
            try ae.finishCopy(object)
            return Result(.object(summary), export: PagesExport(format: format, pages: pages, text: text))
        }

        let verify = try current.apply(plan.action, image: image)
        let beforeSave = try current.summary()
        try ae.save(object, to: output)
        let reopened = try PagesDocument(ae, ae.reopen(object, at: output))
        let summary = try reopened.summary()
        guard reopened.hasBody == current.hasBody, summary == beforeSave, try verify(reopened) else {
            throw AppleFailure.conflict
        }
        try reopened.validateUnchanged()
        try ae.confirm(try ae.get(.file, of: reopened.doc).url().standardizedFileURL.path == output.path)
        try ae.finishCopy(reopened.doc)
        return Result(.object(summary))
    }
}
