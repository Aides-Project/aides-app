import Foundation

/// The account, not the filename, chooses the product and purpose. These
/// profiles never include Files, Drive Agent, or a general OAuth connector.
package enum GoogleOfficeFile: String, CaseIterable, Sendable {
    case docs = "googledocs", sheets = "googlesheets", slides = "googleslides"
    case docsAgent = "googledocsagent", sheetsAgent = "googlesheetsagent", slidesAgent = "googleslidesagent"

    package var agent: Bool { rawValue.hasSuffix("agent") }
    package var callback: String { "/oauth/" + rawValue + "-picker" }
    package var mime: String {
        switch self {
        case .docs, .docsAgent: "application/vnd.google-apps.document"
        case .sheets, .sheetsAgent: "application/vnd.google-apps.spreadsheet"
        case .slides, .slidesAgent: "application/vnd.google-apps.presentation"
        }
    }

    package static func valid(_ id: String) -> Bool {
        id.lowercased() != "root" && id.wholeMatch(of:/[A-Za-z0-9_-]{1,200}/) != nil
    }
}
