import Foundation

struct ChatMarkdownDocument {
    @concurrent static func parse(_ text: String) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let result = Self(text)
        return Task.isCancelled ? nil : result
    }

    enum Container: Equatable {
        case quote
        case unordered
        case tasks
        case ordered(digits: Int)
    }

    struct Block {
        let components: [PresentationIntent.IntentType]
        var text = AttributedString()
        var listMarker: String?
        var checked: Bool?
        var ancestors: [Container] = []

        var kind: PresentationIntent.Kind { components.first?.kind ?? .paragraph }
        var listDepth: Int {
            components.count { if case .listItem = $0.kind { true } else { false } }
        }
        var isListItem: Bool { listDepth > 0 }
        var quoteDepth: Int {
            components.count { if case .blockQuote = $0.kind { true } else { false } }
        }
    }

    struct Row {
        let identity: Int
        let isHeader: Bool
        var cells: [Int: AttributedString] = [:]
    }

    struct Table {
        let identity: Int
        let columns: [PresentationIntent.TableColumn]
        var rows: [Row] = []
        var columnsWasAligned: Set<Int> = []
        var container = Block(components: [])
    }

    enum Section {
        case block(Block)
        case table(Table)

        var isListItem: Bool {
            if case .block(let block) = self { block.isListItem } else { false }
        }

        var isHeading: Bool {
            guard case .block(let block) = self, case .header = block.kind else { return false }
            return true
        }
    }

    var sections: [Section] = []

    init(_ source: String) {
        let math = ChatMathMarkdown(source)
        let notes = ChatMarkdownNotes(math.markdown)
        let markdown = notes.markdown
        var options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible
        )
        let hasTables = source.contains("|")
        options.appliesSourcePositionAttributes = hasTables || source.contains("[") || source.utf8.contains(13)
        let lines = hasTables ? markdown.split(omittingEmptySubsequences: false) { $0 == "\r\n" || $0 == "\n" || $0 == "\r" } : []
        guard let raw = try? AttributedString(markdown: markdown, options: options) else {
            sections = [.block(Block(components: [], text: AttributedString(source)))]
            return
        }
        let parsed = math.restore(raw)
        var blocks: [Block] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var content = AttributedString(parsed[run.range])
            content.presentationIntent = nil
            content.imageURL = nil
            // Foundation can drop the code intent from a linked code span.
            // A backtick-delimited literal must stay passive even in a link.
            if run.link != nil, let position = run.markdownSourcePosition,
               let range = Range(position, in: markdown),
               markdown[..<range.lowerBound].last == "`", markdown[range.upperBound...].first == "`" {
                content.inlinePresentationIntent = .code
            }
            let code = content.inlinePresentationIntent?.contains(.code) == true || components.contains {
                if case .codeBlock = $0.kind { true } else { false }
            }
            if let url = run.link, code || !notes.isUnchanged(url) ||
                !["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                content.link = nil
            }
            if let image = run.imageURL {
                // Never load an image during Markdown layout. An explicit
                // external link is distinct from a host-issued gallery.
                let alt = String(content.characters).replacing("\u{fffc}", with: "")
                if let host = image.host, !code, notes.isUnchanged(image), !host.isEmpty, image.user == nil, image.password == nil,
                   ["http", "https"].contains(image.scheme?.lowercased() ?? "") {
                    content = AttributedString(alt.isEmpty ? host : "\(alt) (\(host))")
                    content.link = image
                } else {
                    content = AttributedString(alt)
                }
            }
            if blocks.last?.components.first?.identity != components.first?.identity || blocks.isEmpty {
                blocks.append(Block(components: components))
            }
            if case .codeBlock = components.first?.kind,
               let position = run.markdownSourcePosition, let range = Range(position, in: markdown) {
                let normalized = String(content.characters)
                let original = Self.fencedSource(markdown[range], matching: normalized)
                content = AttributedString(original)
            }
            let eligible = !code && run.link == nil && run.imageURL == nil && run[ChatMathSpan.self] == nil
            blocks[blocks.count - 1].text.append(notes.restore(content, active: eligible))
        }

        var seenListItems: Set<Int> = []
        // A hanging indent belongs to a list, not a single line. Record
        // the widest marker once, including siblings that appear later.
        var lists: [Int: Container] = [:]
        for i in blocks.indices {
            var block = blocks[i]
            if let index = block.components.firstIndex(where: {
                if case .listItem = $0.kind { true } else { false }
            }),
               case .listItem(ordinal: let number) = block.components[index].kind,
               seenListItems.insert(block.components[index].identity).inserted {
                let list = block.components.dropFirst(index + 1).first
                block.listMarker = list?.kind == .orderedList ? "\(number)." : "•"
                // Confirm the marker in the unparsed source. Escaped brackets,
                // inline code, links and later paragraphs are not checkboxes.
                if case .paragraph = block.kind, let first = block.text.runs.first,
                   first.inlinePresentationIntent == nil, first.link == nil,
                   let position = first.markdownSourcePosition, let range = Range(position, in: markdown) {
                    let marker = String(markdown[range].prefix(4))
                    if ["[ ] ", "[x] ", "[X] "].contains(marker), block.text.characters.starts(with: marker) {
                        block.checked = marker != "[ ] "
                        block.text.removeSubrange(block.text.startIndex..<block.text.characters.index(block.text.startIndex, offsetBy: 4))
                    }
                }
                if let list {
                    if list.kind == .orderedList {
                        let digits = String(number).count
                        if case .ordered(let previous) = lists[list.identity] {
                            lists[list.identity] = .ordered(digits: max(previous, digits))
                        } else {
                            lists[list.identity] = .ordered(digits: digits)
                        }
                    } else if block.checked != nil {
                        lists[list.identity] = .tasks
                    }
                }
            }
            blocks[i] = block
        }
        var lastTableID: Int?
        for var block in blocks {
            block.ancestors = block.components.reversed().compactMap { component in
                switch component.kind {
                case .blockQuote: .quote
                case .orderedList, .unorderedList: lists[component.identity] ?? .unordered
                default: nil
                }
            }
            if var cell = tableCell(for: block) {
                if cell.row.isHeader, cell.table.identity != lastTableID, let line = block.text.runs.first?.markdownSourcePosition?.startLine,
                   lines.indices.contains(line) {
                    cell.table.columnsWasAligned = Self.explicitAlignments(lines[line])
                }
                lastTableID = cell.table.identity
                cell.table.container = Block(components: block.components, listMarker: block.listMarker,
                                             ancestors: block.ancestors)
                append(cell, text: block.text)
                continue
            }
            guard !block.text.characters.isEmpty || block.checked != nil || block.kind == .thematicBreak else { continue }
            sections.append(.block(block))
        }
        if !notes.isEmpty {
            let index = ChatMarkdownNoteIndex(sections)
            for i in sections.indices {
                guard case .block(var block) = sections[i] else { continue }
                block.text = index.linked(block.text)
                sections[i] = .block(block)
            }
        }
    }

    private static func explicitAlignments(_ line: Substring) -> Set<Int> {
        let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { $0 == ">" || $0.isWhitespace } }
        return Set(cells.indices.filter { cells[$0].hasPrefix(":") || cells[$0].hasSuffix(":") })
    }

    /// Foundation normalizes CRLF in code blocks. Restore the original
    /// line endings only if the exact fenced body agrees with the parser.
    /// Nested quote/list markers must never leak into the copied code.
    private static func fencedSource(_ raw: Substring, matching value: String) -> String {
        guard raw.first == "`" || raw.first == "~",
              let start = raw.firstIndex(where: \.isNewline),
              let end = raw.lastIndex(where: \.isNewline), start < end else { return value }
        let body = String(raw[raw.index(after: start)...end])
        return body.replacing("\r\n", with: "\n").replacing("\r", with: "\n").utf8.elementsEqual(value.utf8)
            ? body : value
    }

    private struct TableCell {
        var table: Table
        let row: Row
        let column: Int
    }

    private func tableCell(for block: Block) -> TableCell? {
        guard case .tableCell(columnIndex: let column) = block.kind,
              let table = block.components.first(where: {
                  if case .table = $0.kind { true } else { false }
              }), case .table(columns: let columns) = table.kind,
              let row = block.components.dropFirst().first else { return nil }
        return TableCell(
            table: Table(identity: table.identity, columns: columns),
            row: Row(identity: row.identity, isHeader: row.kind == .tableHeaderRow),
            column: column
        )
    }

    private mutating func append(_ cell: TableCell, text: AttributedString) {
        var table = cell.table
        if case .table(let previous) = sections.last, previous.identity == cell.table.identity {
            table = previous
            sections.removeLast()
        }
        if table.rows.last?.identity != cell.row.identity {
            table.rows.append(cell.row)
        }
        table.rows[table.rows.count - 1].cells[cell.column] = text
        sections.append(.table(table))
    }
}
