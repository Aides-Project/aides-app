import AidesCore
import Foundation
import SwiftUI

extension ComponentClient {
    /// A result shape is never authority to start a file transfer. Check the
    /// actual operation of this page's enabled connector in the live catalog.
    func nativeFileAction(_ action:ComponentJSON, page:ComponentJSON) -> String? {
        guard let execution = nativeDocumentExecution(action, page:page),
              execution.text("capability") == "file" else { return nil }
        return execution.text("action")
    }

    func nativeDocumentExecution(_ action:ComponentJSON, page:ComponentJSON) -> ComponentJSON? {
        guard let execution = nativeHostOperation(action,page:page)?["execution"],
              ["file","format"].contains(execution.text("capability")) else { return nil }
        return execution
    }

    func nativeHostOperation(_ action:ComponentJSON, page:ComponentJSON) -> ComponentJSON? {
        guard page.text("kind") == "view", page.flag("enabled"), bindings.contains(page),
              !pagePresentation(page).needsReview,
              let connector = bindings.first(where:{ $0["id"] == page["connector"] }),
              connector.strings("operations").contains(action.text("operation")),
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              let op = package["connectors"]?[connector.text("entry")]?.items("operations")
                .first(where:{ $0.fieldID == action.text("operation") }),
              let execution = op["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1 else { return nil }
        return op
    }
}

struct ComponentFilePreview: Identifiable {
    enum Content {
        case text(String)
        case table([[String]])
        case changes(String,[ComponentJSON])
        case thumbnail(CGImage,Int,Int)
        case transfer(ComponentJSON)
    }

    let id = UUID()
    let name:String
    let source:String
    let size:Int
    let content:Content
    let epoch:UUID
    let serviceBitmap:ServiceBitmapPreview?

    static let transferLimit = 4 << 20
    static let textLimit = 128 << 10

    init(_ value:ComponentJSON, action:String, epoch:UUID, serviceBitmap:ServiceBitmapPreview? = nil) throws {
        self.epoch = epoch
        self.serviceBitmap = serviceBitmap
        let invalid = ServerError.invalidResponse
        guard let size = value["size"]?.intValue, size >= 0, size <= 1 << 30,
              let name = value["name"]?.stringValue, !name.isEmpty, name.utf8.count <= 1024,
              !name.contains("/"), Self.safe(name) else { throw invalid }
        self.name = name
        self.size = size
        switch value.text("kind") {
        case "external": source = L10n.text("Original file")
        case "managed": source = L10n.text("Managed copy")
        case "staged": source = L10n.text("Temporary copy")
        default: throw invalid
        }
        if action == "read" {
            guard value["preview"] == nil, size <= Self.transferLimit,
                  value.text("transfer").utf8.count == 64, value.text("digest").utf8.count == 64,
                  ["txt","md","csv","tsv","json","xml","log","yaml","yml","diff","patch"]
                    .contains((name as NSString).pathExtension.lowercased())
            else { throw invalid }
            content = .transfer(value)
            return
        }
        guard action == "preview", let preview = value["preview"], value["transfer"] == nil,
              try JSONEncoder().encode(preview).count <= 1 << 20 else { throw invalid }
        switch preview.text("type") {
        case "text":
            guard let text = preview["text"]?.stringValue, text.utf8.count <= Self.textLimit,
                  Self.safe(text) else { throw invalid }
            content = .text(text)
        case "table":
            guard let rows = preview["rows"]?.arrayValue, rows.count <= 100 else { throw invalid }
            content = try .table(rows.map { row in
                guard let cells = row.arrayValue, (1...24).contains(cells.count) else { throw invalid }
                return try cells.map { cell in
                    guard let text = cell.stringValue, text.utf8.count <= 4096, Self.safe(text) else { throw invalid }
                    return text
                }
            })
        case "diff":
            guard let original = preview["original"]?.stringValue, Self.safe(original), original.utf8.count <= 1024,
                  let changes = preview["changes"]?.arrayValue, changes.count <= 1024, changes.allSatisfy({
                    ["+","-"].contains($0.text("op")) && (1...512).contains($0["line"]?.intValue ?? 0) &&
                    $0["text"]?.stringValue != nil && Self.safe($0.text("text")) && $0.text("text").utf8.count <= Self.textLimit
                  }) else { throw invalid }
            content = .changes(original,changes)
        case "bitmap":
            guard let pages = preview["pages"]?.intValue, (1...500).contains(pages),
                  let page = preview["page"]?.intValue, (1...pages).contains(page) else { throw invalid }
            let image = try Self.bitmap(preview)
            content = .thumbnail(image,page,pages)
        default: throw invalid
        }
    }

    static func bitmap(_ preview:ComponentJSON) throws -> CGImage {
        guard let width = preview["width"]?.intValue, (1...288).contains(width),
              let height = preview["height"]?.intValue, (1...288).contains(height),
              let data = Data(base64Encoded:preview.text("rgbx")), data.count == width*height*4,
              let provider = CGDataProvider(data:data as CFData),
              let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:width*4,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:provider,
                decode:nil,shouldInterpolate:true,intent:.defaultIntent) else { throw ServerError.invalidResponse }
        return image
    }

    static func safe(_ text:String) -> Bool {
        text.unicodeScalars.allSatisfy {
            [9,10,13].contains($0.value) || (!CharacterSet.controlCharacters.contains($0) &&
                !(0x202a...0x202e).contains($0.value) && !(0x2066...0x2069).contains($0.value))
        }
    }
}

/// Keep a bounded prefix in RAM only. ServerClient validates every block
/// and the digest of the entire stream before this value may be displayed.
actor ComponentPreviewBuffer {
    private var prefix = Data()
    private var total = 0

    func consume(_ bytes:Data) throws {
        try Task.checkCancellation()
        guard bytes.count <= ComponentFilePreview.transferLimit - total else { throw ServerError.invalidResponse }
        total += bytes.count
        prefix.append(bytes.prefix(ComponentFilePreview.textLimit - prefix.count))
    }

    func finish(expected:Int) throws -> String {
        defer { prefix = Data(); total = 0 }
        try Task.checkCancellation()
        guard expected == total else { throw ServerError.invalidResponse }
        // A clipped UTF-8 code point at the end of a prefix is not invalid input.
        for trim in 0...(expected > prefix.count ? 3 : 0) {
            if let text = String(data:prefix.dropLast(trim),encoding:.utf8), ComponentFilePreview.safe(text) {
                return text
            }
        }
        throw ServerError.invalidResponse
    }
}

struct ComponentFilePreviewSheet: View {
    let item:ComponentFilePreview
    let host:String
    private let isCurrent: @MainActor () -> Bool
    private var active: Bool { isCurrent() }
    let server:ServerClient?

    init(item: ComponentFilePreview, host: String,
         active: @autoclosure @escaping @MainActor () -> Bool, server: ServerClient?) {
        self.item = item
        self.host = host
        isCurrent = active
        self.server = server
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopPalette) private var palette
    @ViewState private var receiving = false
    @ViewState private var progress = 0.0
    @ViewState private var received:String?
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if active {
                ReadingHeader(title:item.name, symbol:"doc", identifier:"component-file-preview",
                              cancelling:receiving) { dismiss() }
                SettingsDetail(item.source, value: host)
                Text(Int64(item.size).formatted(.byteCount(style:.file).locale(L10n.locale)))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                content.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            }
        }
        .padding(16).privacySensitive()
        .desktopUIFont(.body)
        .accessibilityIdentifier("component-file-preview")
        .modalBackdropDismiss()
        .onChange(of:active,initial:true) { if !active { received = nil; dismiss() } }
        .onDisappear { received = nil; receiving = false }
        .task(id:item.id) {
            do { try await Task.sleep(for:.seconds(120)); dismiss() } catch {}
        }
    }

    @ViewBuilder private var content: some View {
        switch item.content {
        case let .text(text): plain(text)
        case let .thumbnail(image,page,pages):
            VStack {
                Image(decorative:image,scale:1).resizable().scaledToFit()
                    .frame(maxWidth:288,maxHeight:288).accessibilityLabel(item.name)
                Text(L10n.text("Page \(page) of \(pages)")).desktopUIFont(.caption).monospacedDigit()
            }.frame(maxWidth:.infinity)
        case let .table(rows):
            if rows.isEmpty { Text(L10n.text("(Empty file)")) }
            ScrollView([.horizontal,.vertical]) {
                Grid(alignment:.topLeading,horizontalSpacing:1,verticalSpacing:1) {
                    ForEach(rows.indices,id:\.self) { row in
                        GridRow {
                            Text(String(row+1)).monospacedDigit().foregroundStyle(DesktopSecondary()).padding(6)
                            ForEach(rows[row].indices,id:\.self) { column in
                                SelectionText(rows[row][column],style:.content)
                                    .frame(minWidth:60,maxWidth:225,alignment:.leading).padding(6)
                                    .background(.primary.opacity(0.05))
                            }
                        }
                    }
                }
            }
        case let .changes(original,changes):
            VStack(alignment:.leading) {
                Text(L10n.text("Compared with \(original)")).desktopUIFont(.callout).lineLimit(2)
                if changes.isEmpty { Text(L10n.text("No changes")) }
                ScrollView([.horizontal,.vertical]) {
                    LazyVStack(alignment:.leading,spacing:6) {
                        ForEach(changes.indices,id:\.self) { index in
                            let change = changes[index]
                            SelectionText(change.text("op") + " " + (change["line"]?.printable ?? "") + "  " + change.text("text"),
                                style:.code,foreground:change.text("op") == "+" ? palette.addition : palette.deletion)
                        }
                    }.desktopCodeFont().textSelection(.enabled)
                }
            }
        case let .transfer(metadata):
            if failed {
                VStack(alignment:.leading,spacing:8) {
                    Text(ccText("Preview failed. Close this window and select the file again for a new transfer.",
                                "预览失败。请关闭此窗口，重新选择文件后再传输。"))
                        .foregroundStyle(DesktopWarning())
                    Button(L10n.text("Close")) { dismiss() }.buttonStyle(.desktopFlat)
                }
            }
            else if let received {
                VStack(alignment:.leading) {
                    if item.size > ComponentFilePreview.textLimit {
                        Text(L10n.text("Showing the first 128 KiB.")).desktopUIFont(.caption)
                    }
                    plain(received)
                }
            } else if receiving {
                ProgressView(value:progress).accessibilityLabel(L10n.text("Receiving file"))
                    .task { await receive(metadata) }
            } else {
                Button(L10n.text("Transfer to this Mac and preview text")) { receiving = true }
                    .buttonStyle(.desktopFlatProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func plain(_ text:String) -> some View {
        ScrollView {
            SelectionText(text.isEmpty ? L10n.text("(Empty file)") : text,style:.content)
                .frame(maxWidth:.infinity,alignment:.leading)
        }
    }

    private func receive(_ metadata:ComponentJSON) async {
        let buffer = ComponentPreviewBuffer()
        defer { receiving = false }
        do {
            guard let server, active else { throw ServerError.invalidResponse }
            try await server.streamComponentFile(metadata,limit:ComponentFilePreview.transferLimit,
                consume:{ bytes in
                    guard await isCurrent() else { throw CancellationError() }
                    try await buffer.consume(bytes)
                },
                progress:{ done,total in
                    await MainActor.run {
                        if active { progress = Double(done) / Double(max(1,total)) }
                    }
                })
            let text = try await buffer.finish(expected:item.size)
            try Task.checkCancellation()
            guard active else { return }
            received = text
        } catch { if !Task.isCancelled { failed = true } }
    }
}
