import Foundation
import SwiftUI

/// Keep only complete, independent paragraphs across streaming revisions.
/// Links can be defined later, lists continue across empty lines and math has
/// document-wide limits. Never split those constructs into independent parses.
struct ChatMarkdownSnapshot {
    let source: String
    let document: ChatMarkdownDocument
    let prefixBytes: Int
    let prefixSections: Int

    /// A still-growing stream can paint its last complete frame. Never make
    /// an older, possibly unfinished fence selectable as a completed reply.
    func canRender(for next: String, streaming: Bool) -> Bool {
        streaming ? next.utf8.starts(with: source.utf8) : next.utf8.elementsEqual(source.utf8)
    }

    @concurrent
    static func parse(_ source: String, streaming: Bool, previous: Self?) async -> Self? {
        if streaming { return parseShort(source, previous: previous) }
        guard let document = await ChatMarkdownDocument.parse(source) else { return nil }
        return Self(source: source, document: document, prefixBytes: 0, prefixSections: 0)
    }

    /// The short streaming path must render synchronously on the first frame.
    /// Longer streams call this same parser from the concurrent method above.
    static func parseShort(_ source: String, previous: Self?) -> Self? {
        guard !Task.isCancelled else { return nil }
        let offset = independentPrefix(source)
        if offset > 0, let index = source.utf8.index(source.utf8.startIndex, offsetBy: offset).samePosition(in: source) {
            let base: ChatMarkdownDocument
            let reuse = previous.flatMap { old -> Self? in
                guard old.prefixBytes > 0, old.prefixBytes <= offset,
                      source.utf8.starts(with: old.source.utf8.prefix(old.prefixBytes)) else { return nil }
                return old
            }
            if let reuse {
                var document = reuse.document
                document.sections.removeSubrange(reuse.prefixSections...)
                if offset > reuse.prefixBytes {
                    let start = source.utf8.index(source.utf8.startIndex, offsetBy: reuse.prefixBytes)
                    guard let boundary = start.samePosition(in: source) else { return nil }
                    document.sections += ChatMarkdownDocument(String(source[boundary..<index])).sections
                }
                base = document
            } else {
                base = ChatMarkdownDocument(String(source[..<index]))
            }
            guard !Task.isCancelled else { return nil }
            var document = base
            document.sections += ChatMarkdownDocument(String(source[index...])).sections
            return Self(source: source, document: document, prefixBytes: offset, prefixSections: base.sections.count)
        }
        return Self(source: source, document: ChatMarkdownDocument(source), prefixBytes: 0, prefixSections: 0)
    }

    private static func independentPrefix(_ text: String) -> Int {
        var boundary = 0
        var lineStart = true
        var afterBlank = false
        // Stop at the first ambiguous block. Its entire suffix is reparsed
        // together, even when an incomplete delimiter spans many chunks.
        for (index, byte) in text.utf8.enumerated() {
            if lineStart, byte != 10 {
                if afterBlank { boundary = index }
                if [9, 32, 42, 43, 45, 62, 95, 124].contains(byte) || (48...57).contains(byte) { break }
            }
            if [13, 36, 60, 91, 92, 96, 126].contains(byte) { break }
            afterBlank = byte == 10 && lineStart
            lineStart = byte == 10
        }
        return boundary
    }
}

struct ChatLongMarkdown<BodyView: View>: View {
    let source: String
    let streaming: Bool
    let render: (ChatMarkdownDocument) -> BodyView
    @Environment(\.desktopTypography) private var typography
    @Environment(\.displayScale) private var scale
    @Environment(\.locale) private var locale
    @ViewState private var result: ChatMarkdownSnapshot?
    @ViewState private var height: Measurement?
    @ViewState private var visible = false
    @ViewState private var width: CGFloat = 0

    private struct Measurement: Equatable {
        let width, scale, body, code: CGFloat
        let locale: String
        let version: Int
        let height: CGFloat
    }

    private struct Request: Equatable {
        let source: String
        let streaming: Bool
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.streaming == rhs.streaming && lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }
    }

    var body: some View {
        let request = Request(source: source, streaming: streaming)
        let version = source.hashValue
        let sameSize = height?.version == version && height?.width == width && height?.scale == scale
            && height?.body == typography.contentSize && height?.code == typography.codeSize
            && height?.locale == locale.identifier
        Group {
            if let result, result.canRender(for: source, streaming: streaming) {
                render(result.document)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured in
                        guard measured.height > 0, measured.height.isFinite else { return }
                        height = Measurement(width: measured.width, scale: scale, body: typography.contentSize,
                                             code: typography.codeSize, locale: locale.identifier,
                                             version: result.source.hashValue, height: measured.height)
                    }
            } else {
                Color.clear.frame(height: sameSize ? height?.height : 280)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onScrollVisibilityChange(threshold: 0.001) { visible = $0 }
        .task(id: visible ? request : nil) {
            guard visible else { result = nil; return }
            let next = await ChatMarkdownSnapshot.parse(source, streaming: streaming, previous: result)
            if !Task.isCancelled { result = next }
        }
    }
}
