import AidesCore
import SwiftUI

/// A live display, not selectable transcript text. Reading a progress value
/// does not establish a page number, a chapter, a review or permission to edit.
struct ChatReadingCard: View {
    let card: ComponentChatCard
    let expanded: Bool
    let verify: @MainActor () async -> Bool
    @Environment(\.openChatCard) private var open
    @ViewState private var disclosed = false
    @ViewState private var validating = false

    private var singleLink: Bool { card.rows.count == 1 && card.readingPin(at: 0) != nil }
    private var component: String {
        card.reading?.labels.componentCopy.message("component.name") ?? card.component
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    heading.fixedSize()
                    Spacer(minLength: 0)
                    link.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    link
                }
            }
            if expanded || disclosed {
                if card.rows.isEmpty {
                    Text(ccText("No books in progress.", "暂无在读书目。"))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                }
                ForEach(card.rows.indices, id: \.self) { index in
                    Divider()
                    entry(index)
                }
            }
        }
        .textSelection(.disabled)
        .accessibilityIdentifier("chat-reading-widget")
    }

    @ViewBuilder private var heading: some View {
        if expanded {
            title
        } else {
            Button(action: toggle) { title }
                .buttonStyle(.desktopFlat)
                .disabled(validating)
                .accessibilityValue(disclosed ? ccText("Expanded", "已展开") : ccText("Collapsed", "已折叠"))
                .accessibilityIdentifier("chat-reading-toggle")
        }
    }

    private func toggle() {
        if disclosed { disclosed = false; return }
        guard !validating else { return }
        validating = true
        Task {
            defer { validating = false }
            if await verify() { disclosed = true }
        }
    }

    private var title: some View {
        HStack(spacing: 10) {
            Image(systemName: "book").desktopUIFont(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: component).desktopUIFont(.headline, weight: .medium)
                Text(ccText("Now reading", "在读书目")).desktopUIFont(.caption).foregroundStyle(.secondary)
            }
            if validating {
                ProgressView().controlSize(.small)
            } else if !expanded {
                Image(systemName: disclosed ? "chevron.down" : "chevron.right")
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var link: some View {
        if let open, card.page != nil {
            Button(singleLink ? ccText("Continue reading", "继续阅读") : ccText("Open ", "打开") + component) {
                open(ChatCardOpen(card, index: singleLink ? 0 : nil))
            }
            .desktopLink().accessibilityIdentifier("chat-reading-open")
        }
    }

    private func entry(_ index: Int) -> some View {
        let row = card.rows[index]
        let title = row["items.title"]?.stringValue ?? ""
        let progress = row["items.progress"]?.intValue ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).desktopContentFont().fontWeight(.medium)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: ccText("Progress", "阅读进度") + " " + String(progress) + "%")
                .desktopContentFont().monospacedDigit()
            if let labels = card.reading?.labels {
                let date = PageColumn(path: "items.updated", labels: labels).display(row["items.updated"])
                Text(verbatim: [row["items.language"]?.stringValue ?? "", date]
                    .filter { !$0.isEmpty }.joined(separator: "  "))
                    .desktopUIFont(.caption).foregroundStyle(.secondary)
            }
            if card.rows.count > 1, let open, card.readingPin(at: index) != nil {
                Button(ccText("Continue reading", "继续阅读")) { open(ChatCardOpen(card, index: index)) }
                    .desktopLink().accessibilityLabel(ccText("Continue reading ", "继续阅读") + title)
            }
        }.accessibilityElement(children: .contain)
    }
}
