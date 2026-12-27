import AidesCore
import AppKit
import SwiftUI

extension ComponentClient {
    func nativeContentAction(_ action: ComponentJSON, page: ComponentJSON) -> Bool {
        guard let op = nativeHostOperation(action,page:page),
              op["output"]?["properties"]?["contentPreview"]?["type"] == .string("object"),
              let execution = op["execution"] else { return false }
        switch (execution.text("capability"),execution.text("action")) {
        case ("content","render"), ("service","read"): return true
        default: return false
        }
    }
}

struct ComponentContentPreview: Identifiable {
    enum Block {
        case text(String), item(String), link(ComponentDestination), image(CGImage)
    }

    let id = UUID()
    let epoch: UUID
    let source: String
    let blocked: Bool
    let blocks: [Block]

    /// Strip the reserved projection before publishing any result to the
    /// declarative page, including when the response came through approval.
    init(output: inout ComponentJSON, epoch: UUID) throws {
        let invalid = ServerError.invalidResponse
        guard let value = output["contentPreview"] else { throw invalid }
        output = output.updating("contentPreview",nil)
        guard value.objectValue?.count == 5, value["version"]?.intValue == 1,
              value["untrusted"] == .bool(true), let blocked = value["blocked"]?.boolValue,
              let source = value["source"]?.stringValue, source.utf8.count <= 512,
              !source.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              ComponentContentText.safe(source,multiline:false),
              let rows = value["blocks"]?.arrayValue, rows.count <= 512,
              try JSONEncoder().encode(value).count <= 960 << 10 else { throw invalid }
        self.source = source
        self.epoch = epoch
        self.blocked = blocked
        var images = 0
        var remaining = 400 << 10
        blocks = try rows.map { row in
            guard row.objectValue?.count == 1 else { throw invalid }
            if let raw = row["link"]?.stringValue, let target = ComponentDestination(raw) { return .link(target) }
            if let bitmap = row["image"] {
                images += 1
                remaining -= try JSONEncoder().encode(bitmap).count
                guard images <= 8, remaining >= 0, bitmap.objectValue?.count == 6,
                      bitmap["page"]?.intValue == 1, bitmap["pages"]?.intValue == 1,
                      bitmap["type"] == .string("bitmap") else { throw invalid }
                return .image(try ComponentFilePreview.bitmap(bitmap))
            }
            guard let text = (row["text"] ?? row["item"])?.stringValue, text.utf8.count <= 256 << 10,
                  ComponentContentText.safe(text) else { throw invalid }
            return row["text"] != nil ? .text(text) : .item(text)
        }
    }
}

/// Only explicit native review can create a pending destination. Consume
/// it once; a stale approval cannot launch a later click or a changed URL.
struct ContentLinkReview {
    private(set) var pending: ComponentDestination?

    mutating func select(_ target: ComponentDestination) { pending = target }
    mutating func cancel() { pending = nil }

    mutating func confirm(_ target: ComponentDestination, active: Bool, open: (URL) -> Bool) -> Bool {
        defer { pending = nil }
        guard active, pending == target else { return false }
        return open(target.url)
    }
}

struct ComponentContentSheet: View {
    let item: ComponentContentPreview
    let label: String
    let isActive: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var review = ContentLinkReview()
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if isActive() {
                ZStack(alignment:.topLeading) {
                    // Preserve the loaded reading position while reviewing a link.
                    reader
                        .opacity(review.pending == nil ? 1 : 0)
                        .disabled(review.pending != nil)
                        .accessibilityHidden(review.pending != nil)
                        .allowsHitTesting(review.pending == nil)
                    if let target = review.pending {
                        VStack(alignment:.leading,spacing:12) { confirmation(target) }
                    }
                }
            }
        }
        .padding(16).privacySensitive()
        .desktopUIFont(.body)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityIdentifier("component-content-preview")
        .modalBackdropDismiss(disabled: review.pending != nil)
        .onChange(of:isActive(),initial:true) { if !isActive() { review.cancel(); dismiss() } }
        .onDisappear { review.cancel() }
    }

    @ViewBuilder private var reader: some View {
        VStack(alignment:.leading,spacing:12) {
            ReadingHeader(title:L10n.text("External content"),symbol:"shield",
                          identifier:"component-content-preview") { dismiss() }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    Text(verbatim:item.source).desktopUIFont(.headline).textSelection(.enabled)
                    DisclosureGroup(L10n.text("Source details")) {
                        Text(verbatim:label).desktopUIFont(.callout).textSelection(.enabled)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }
                    if item.blocked {
                        Text(L10n.text("Some content was blocked for your privacy."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    if item.blocks.isEmpty { Text(L10n.text("No readable content.")).foregroundStyle(DesktopSecondary()) }
                    ForEach(item.blocks.indices,id:\.self) { index in
                        switch item.blocks[index] {
                        case .text(let text):
                            SelectionText(text,style:.content)
                        case .item(let text):
                            HStack(alignment:.firstTextBaseline) {
                                Text(verbatim:"•")
                                SelectionText(text,style:.content)
                            }.desktopContentFont()
                        case .link(let target):
                            Button {
                                guard isActive(), review.pending == nil else { return }
                                failed = false
                                review.select(target)
                            } label: {
                                HStack(alignment:.firstTextBaseline) {
                                    Image(systemName:"arrow.up.right.square")
                                    Text(verbatim:target.domain).multilineTextAlignment(.leading)
                                }
                            }.desktopLink().help(target.url.absoluteString)
                                .accessibilityHint(ccText("Review the link before opening it.", "先核对链接，再决定是否打开。"))
                                .accessibilityIdentifier("component-content-review-\(index)")
                        case .image(let image):
                            Image(decorative:image,scale:1).resizable().scaledToFit()
                                .frame(maxWidth:CGFloat(image.width),maxHeight:CGFloat(image.height))
                                .accessibilityLabel(L10n.text("Inline image"))
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            if failed { Text(L10n.text("Could not open the link.")).foregroundStyle(DesktopWarning()) }
        }
    }

    @ViewBuilder func confirmation(_ target: ComponentDestination) -> some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                Text(L10n.text("Open this link in your browser?")).desktopUIFont(.body,weight:.semibold)
                Text(verbatim:target.domain).desktopUIFont(.headline)
                Text(ccText("Your browser will receive this full URL. The site may track your visit.",
                            "浏览器将收到以下完整网址。网站可能跟踪此次访问。")).foregroundStyle(DesktopSecondary())
                Text(verbatim:target.url.absoluteString).desktopContentFont().textSelection(.enabled)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        SettingsActions {
            Button(L10n.text("Cancel")) { review.cancel() }.keyboardShortcut(.cancelAction)
            Button(L10n.text("Open in Browser")) {
                failed = !review.confirm(target,active:isActive()) { NSWorkspace.shared.open($0) }
            }.buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("component-content-confirm")
        }
    }
}
