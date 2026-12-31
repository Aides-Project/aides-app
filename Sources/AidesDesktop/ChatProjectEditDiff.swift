import AidesCore
import SwiftUI

/// Read-only, used both by a verified change and a proposed operation. Opening
/// a sheet keeps the same bounded page and section as the inline viewer.
struct ChatProjectEditDiff: View {
    let workspace: Workspace
    let results: ProjectEditResults
    let file: ProjectEditFile
    let refresh: () -> Void
    @Environment(\.desktopPalette) private var palette
    @ViewState private var cursor = EditPageCursor()
    @ViewState private var page: ProjectEditPage?
    @ViewState private var loaded: Request?
    @ViewState private var failed = false
    @ViewState private var presenter = WorkspacePresentation()
    @ViewState private var wide = false
    @FocusState private var wideFocus: Bool

    private struct Request: Equatable {
        let scope: EditReadScope
        let state: Int
        let revision: Int
        let file: UUID
        let offset: Int
    }

    private var request: Request? {
        guard let scope = EditReadScope(workspace, run: results.run), scope.matches(results),
              results.files.contains(file), EditReading.offersDiff(file) else { return nil }
        return .init(scope: scope, state: workspace.state.revision, revision: results.revision,
                     file: file.id, offset: cursor.offset)
    }

    var body: some View {
        let key = request
        VStack(alignment: .leading, spacing: 6) {
            if let key {
                if loaded == key, let page {
                    VStack(alignment: .leading, spacing: 4) {
                        controls(page)
                        rows(page)
                    }
                } else if failed {
                    Button(L10n.text("Can’t verify these changes. Check again")) {
                        refresh()
                    }.desktopLink()
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Reading changes"))
                }
            }
        }
        .padding(.vertical, 5)
        .desktopUIFont(.callout)
        .foregroundStyle(palette.text.color)
        .privacySensitive()
        .task(id: key) {
            page = nil
            failed = false
            guard let key else { return }
            do {
                let client = try workspace.authenticated()
                let received = try await client.editPage(results, file: key.file, offset: key.offset)
                guard !Task.isCancelled, key == request else { return }
                try cursor.accept(received, revision: key.revision, file: key.file)
                loaded = key
                page = received
            } catch {
                guard !Task.isCancelled, key == request else { return }
                failed = true
                if case ServerError.response(let status, _) = error, [401, 403].contains(status) {
                    refresh()
                }
            }
        }
        .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
        .sheet(isPresented: $wide, onDismiss: { wideFocus = true }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: [file.name, file.destination].compactMap { $0 }.joined(separator: " → "))
                        .desktopUIFont(.headline)
                    Spacer()
                    Button(L10n.text("Close")) { wide = false }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("edit-wide-close")
                }
                if let request, loaded == request, let page {
                    pagination(page)
                    ScrollView { rows(page) }.id(cursor.start)
                } else if failed {
                    Button(L10n.text("Check again", id: "chatProjectEditActionSheet.checkAgain")) { wide = false; refresh() }
                } else {
                    ProgressView()
                }
            }
            .buttonStyle(.desktopFlat).privacySensitive()
            .padding(20)
            .reviewSheetSize(width: 980, height: 640, presenter: presenter)
            .modalBackdropDismiss { wide = false }
            .onChange(of: request == nil, initial: true) { if request == nil { wide = false } }
        }
    }

    private func controls(_ page: ProjectEditPage) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { pagination(page); Spacer(minLength: 4); openWide }
            VStack(alignment: .leading) { openWide; pagination(page) }
        }.padding(.horizontal, 12)
    }

    private var openWide: some View {
        Button {
            wide = true
        } label: {
            Label(L10n.text("Wider view"), systemImage: "arrow.up.left.and.arrow.down.right")
        }
        .desktopLink()
        .focused($wideFocus)
        .accessibilityIdentifier("edit-wide")
    }

    private func pagination(_ page: ProjectEditPage) -> some View {
        let slice = cursor.rows(page)
        let back = cursor.start > 0 || !cursor.previous.isEmpty
        let next = slice.endIndex < page.rows.count || page.next != nil
        let first = slice.first.flatMap { $0.new ?? $0.old } ?? 0
        return HStack(spacing: 8) {
            if back || next {
                Button { cursor.back() } label: {
                    Label(L10n.text("Previous section"), systemImage: "chevron.backward")
                }.labelStyle(.iconOnly).disabled(!back).accessibilityIdentifier("edit-previous")
                Text(verbatim: L10n.text("From line \(first)")).monospacedDigit()
                Button { cursor.advance(page) } label: {
                    Label(L10n.text("Next section"), systemImage: "chevron.forward")
                }.labelStyle(.iconOnly).disabled(!next).accessibilityIdentifier("edit-next")
            }
        }
        .desktopLink()
    }

    private func rows(_ page: ProjectEditPage) -> some View {
        let slice = cursor.rows(page)
        let columns = max(2, String(slice.flatMap { [$0.new, $0.old].compactMap { $0 } }.max() ?? 0).count)
        return VStack(alignment: .leading, spacing: 0) {
            if slice.isEmpty {
                Text(L10n.text("No text lines")).padding(.horizontal, 14)
            }
            ForEach(slice) { row in
                EditLineView(row: row, digits: columns)
            }
        }
        .desktopCodeFont().textSelection(.enabled)
    }
}

private struct EditLineView: View {
    let row: ProjectEditLine
    let digits: Int
    @Environment(\.desktopTypography) private var type
    @Environment(\.desktopPalette) private var palette

    private var sign: String { row.old == nil ? "+" : row.new == nil ? "−" : " " }
    private var ending: String {
        switch row.ending {
        case "LF", "more": ""
        case "": L10n.text("  No final newline")
        default: "  " + row.ending
        }
    }
    private var spoken: String {
        let label = row.continued ? L10n.text("Continued") : [
            row.old.map { L10n.text("Old line \($0)") },
            row.new.map { L10n.text("New line \($0)") }
        ].compactMap { $0 }.joined(separator: " ")
        let change = row.old == nil ? L10n.text("Added", id: "chatProjectEditDiff.added") : row.new == nil ? L10n.text("Removed", id: "chatProjectEditDiff.removed") : ""
        return [label, change, row.text, ending].joined(separator: " ")
    }

    var body: some View {
        let tint = row.old == nil ? palette.addition : row.new == nil ? palette.deletion : Color.clear
        let width = type.codeSize * 0.66 * CGFloat(digits)
        let rowHeight = ChatReadingMetrics(type).codeLineHeight
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            ForEach(0..<2, id: \.self) { index in
                let n = index == 0 ? row.old : row.new
                Text(verbatim: row.continued ? "" : n.map(String.init) ?? "")
                    .frame(width: width, alignment: .trailing).foregroundStyle(DesktopSecondary())
            }
            Text(verbatim: row.continued ? " " : sign)
                .foregroundStyle(tint).frame(width: type.codeSize * 1.2)
            Text("\(Text(verbatim: row.text))\(Text(verbatim: ending).foregroundColor(palette.secondary.color))")
                .lineSpacing(max(0, rowHeight - 1.2 * type.codeSize))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: rowHeight)
        .padding(.horizontal, 9).padding(.vertical, 2)
        .background(tint.opacity(0.085), in: .rect)
        .accessibilityElement(children: .ignore).accessibilityLabel(spoken)
    }
}
