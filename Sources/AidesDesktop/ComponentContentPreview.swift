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
                if let target = review.pending { confirmation(target) }
                else { reader }
            }
        }
        .padding(20).frame(minWidth:320,idealWidth:520,minHeight:320,idealHeight:470)
        .desktopUIFont(.body)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityIdentifier("component-content-preview")
        .onChange(of:isActive(),initial:true) { if !isActive() { review.cancel(); dismiss() } }
        .onDisappear { review.cancel() }
    }

    @ViewBuilder private var reader: some View {
        Label(L10n.text("External content"),systemImage:"shield").desktopUIFont(.title3,weight:.semibold)
        Text(verbatim:label).desktopUIFont(.callout).foregroundStyle(.secondary).lineLimit(2)
        Divider()
        ScrollView {
            LazyVStack(alignment:.leading,spacing:10) {
                Text(verbatim:item.source).desktopUIFont(.headline).textSelection(.enabled)
                if item.blocks.isEmpty { Text(L10n.text("No readable content.")).foregroundStyle(.secondary) }
                ForEach(item.blocks.indices,id:\.self) { index in
                    switch item.blocks[index] {
                    case .text(let text):
                        Text(verbatim:text).desktopContentFont().textSelection(.enabled)
                    case .item(let text):
                        HStack(alignment:.firstTextBaseline) {
                            Text(verbatim:"•")
                            Text(verbatim:text).textSelection(.enabled)
                        }.desktopContentFont()
                    case .link(let target):
                        Button { failed = false; review.select(target) } label: {
                            HStack(alignment:.firstTextBaseline) {
                                Image(systemName:"arrow.up.right.square")
                                Text(verbatim:target.domain).multilineTextAlignment(.leading)
                            }
                        }.buttonStyle(.link).help(target.url.absoluteString)
                            .accessibilityIdentifier("component-content-review-\(index)")
                    case .image(let image):
                        Image(decorative:image,scale:1).resizable().scaledToFit()
                            .frame(maxWidth:CGFloat(image.width),maxHeight:CGFloat(image.height))
                            .accessibilityLabel(L10n.text("Inline image"))
                    }
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        if item.blocked { Text(L10n.text("Some content was blocked for your privacy.")).desktopUIFont(.callout).foregroundStyle(.secondary) }
        if failed { Text(L10n.text("Could not open the link.")).foregroundStyle(DesktopWarning()) }
        HStack {
            Spacer()
            Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder func confirmation(_ target: ComponentDestination) -> some View {
        Text(L10n.text("Open this link in your browser?")).desktopUIFont(.title3,weight:.semibold)
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                Text(verbatim:target.domain).desktopUIFont(.headline)
                Text(verbatim:target.url.absoluteString).desktopContentFont().textSelection(.enabled)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        Text(L10n.text("The site may track your visit.")).foregroundStyle(.secondary)
        HStack {
            Spacer()
            Button(L10n.text("Cancel")) { review.cancel() }.keyboardShortcut(.cancelAction)
            Button(L10n.text("Open in Browser")) {
                failed = !review.confirm(target,active:isActive()) { NSWorkspace.shared.open($0) }
            }.accessibilityIdentifier("component-content-confirm")
        }
    }
}
