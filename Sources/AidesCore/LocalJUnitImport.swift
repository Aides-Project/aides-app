import Foundation

/// Local-only. The file is chosen explicitly; neither the URL nor the imported
/// report is an attachment, a model input, or evidence for a command.
package struct LocalJUnitImport: Sendable {
    package let report: JUnitReport
    package var failureLabels: [Int: String] {
        guard let cases = report.cases else { return [:] }
        return report.failures.reduce(into: [:]) { labels, failure in
            labels[failure.id] = cases[failure.id - 1].name
        }
    }

    package static func open(_ selection: URL) throws -> Self {
        guard selection.isFileURL, selection.pathExtension.lowercased() == "xml" else {
            throw ChatAttachmentFileError.invalidPath
        }
        return try read(ComponentFilePin.choose(selection, directory: false))
    }

    static func read(_ pin: ComponentFilePin) throws -> Self {
        guard pin.size <= JUnitReport.byteLimit else { throw ChatAttachmentFileError.tooLarge }
        var data = Data()
        while data.count < pin.size {
            try Task.checkCancellation()
            data.append(try pin.chunk(data.count..<min(pin.size, data.count + (256 << 10))))
        }
        return JUnitReport.imported(data)
    }
}
