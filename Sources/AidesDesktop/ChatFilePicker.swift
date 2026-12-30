import AidesCore
import AppKit
import Foundation
import SwiftUI
import Vision

@MainActor
enum ChatFilePicker {
    static func select(keeping existing: [ChatFileAttachment], supportsImages: Bool, contentSize: CGFloat, draftCost: Int,
                       contextLength: Int? = nil, in parent: NSWindow?,
                       current: @MainActor () -> Bool = { true }) async throws -> [ChatFileAttachment]? {
        guard existing.count < ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }

        guard current(), let parent, parent.isVisible else { return nil }
        let panel = NSOpenPanel()
        panel.canCreateDirectories = false
        panel.title = L10n.text("Attach images or files")
        panel.prompt = L10n.text("Attach")
        panel.message = L10n.text("Text files up to 32 KiB are added to your draft in full. For larger text files up to 4 MiB, preview by line number or search. Choose PDF pages, image regions or media times. Folders share immediate names only.")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        let history = ChatAttachmentHistory(supportsImages: supportsImages)
        if ChatPresentationMode.enabled {
            let accessory = NSHostingView(rootView: AttachmentHistoryAccessory(history: history)
                .desktopWindowStyle(accessory: true))
            accessory.setFrameSize(accessory.fittingSize)
            panel.accessoryView = accessory
            panel.isAccessoryViewDisclosed = true
        }

        guard await SourcePanel.present(panel, in: parent), current(), !panel.urls.isEmpty else { return nil }
        let urls = panel.urls
        guard existing.count + urls.count <= ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }
        var result = existing
        var excerpts = Set<UUID>()
        var warnings = [UUID: MaterialReview.Notice]()
        var positions = [UUID:[String]]()
        var photosOnly = Set<Int>()
        for url in urls {
            guard current(), parent.isVisible, !Task.isCancelled else { return nil }
            if try await Task.detached(priority: .userInitiated, operation: { try SelectedMaterial.needsReview(url) }).value {
                guard let selection = try await chooseRange(url, draftCost:draftCost, supportsImages:supportsImages,
                                                      contextLength:contextLength, existing:result, parent:parent, current:current),
                      current(), parent.isVisible, !Task.isCancelled else { return nil }
                switch selection {
                case .photo:
                    photosOnly.insert(result.count)
                    result.append(try await Task.detached(priority:.userInitiated) { try ChatFileSnapshot.read(url) }.value)
                case .review(let review):
                    excerpts.formUnion(review.files.map(\.id))
                    for file in review.files { warnings[file.id] = review.notice }
                    if let text = review.files.first, !review.locations.isEmpty { positions[text.id] = review.locations }
                    result += review.files
                }
            } else {
                result.append(try await Task.detached(priority: .userInitiated) { try ChatFileSnapshot.read(url) }.value)
            }
            guard result.count <= ChatFileAttachment.maximumCount else { throw ChatAttachmentError.count }
        }
        if supportsImages {
            let files = result
            result = try await Task.detached(priority: .userInitiated) {
                try ChatFileAttachment.fittingImages(files, after: existing.count)
            }.value
        }
        for index in photosOnly.sorted() {
            let item = result[index]
            guard item.image != nil, current(), !Task.isCancelled, parent.isVisible, parent.attachedSheet == nil,
                  await approveOCR(name:item.reviewTitle(in:result),text:L10n.text("Only the resized image will be sent. No text recognition."),
                                   parent:parent,contentSize:contentSize,excerpt:true,photos:[item],files:result) else { return nil }
        }
        if !excerpts.isEmpty {
            try ChatFileAttachment.validate(result)
            for file in result where excerpts.contains(file.id) {
                guard let text = file.text else { continue }
                guard current(), !Task.isCancelled, parent.isVisible, parent.attachedSheet == nil,
                      await approveOCR(name: file.reviewTitle(in:result), text: text, parent: parent, contentSize: contentSize,
                                       excerpt: true, notice:warnings[file.id], locations:positions[file.id] ?? [],
                                       photos: result.dropFirst(existing.count).filter {
                                           file.reviewGroup != nil && $0.reviewGroup == file.reviewGroup && $0.image != nil
                                       }, files:result)
                else { return nil }
            }
        }
        guard current(), parent.isVisible, !Task.isCancelled else { return nil }
        if !supportsImages {
            guard let reviewed = try await reviewedText(result, after: existing.count, current: current,
                recognize: recognize, approve: { name, text in
                    guard parent.isVisible, parent.attachedSheet == nil else { return false }
                    return await approveOCR(name: name, text: text, parent: parent, contentSize: contentSize)
                }), parent.isVisible else { return nil }
            result = reviewed
        }
        if ChatPresentationMode.enabled {
            let photos = result.dropFirst(existing.count).filter { $0.image != nil }
            var displayed: Set<UUID>?
            if history.choice == .snapshotsAndImage, photos.count > 1 {
                guard parent.attachedSheet == nil,
                      let chosen = await chooseReplyPhotos(photos, files:result, in: parent, current: current),
                      current(), parent.isVisible, !Task.isCancelled else { return nil }
                displayed = chosen
            }
            history.apply(to: &result, after: existing.count, displayed: displayed)
        }
        try ChatFileAttachment.validate(result)
        return result
    }

    /// Every newly selected image needs its own review. Cancellation discards
    /// the entire batch and never changes an earlier draft or its consent.
    static func reviewedText(_ files: [ChatFileAttachment], after count: Int, current: @MainActor () -> Bool,
                             recognize: (Data) async throws -> String,
                             approve: (String, String) async -> Bool) async throws -> [ChatFileAttachment]? {
        var result = files
        for index in files.indices.dropFirst(count) {
            guard let data = files[index].image else { continue }
            guard current(), !Task.isCancelled else { return nil }
            let text = try await recognize(data)
            guard current(), !Task.isCancelled else { return nil }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StorageError("No readable text was recognized.")
            }
            guard await approve(files[index].name, text), current(), !Task.isCancelled else { return nil }
            result[index] = ChatFileAttachment(name: files[index].name + ".ocr.txt",
                text: "Local OCR · text only, may contain recognition errors\n" + text)
        }
        return result
    }

    private static func recognize(_ data: Data) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(data: data, options: [:]).perform([request])
            return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
        }.value
    }

    private static func approveOCR(name: String, text: String, parent: NSWindow, contentSize: CGFloat,
                                   excerpt: Bool = false, notice: MaterialReview.Notice? = nil,
                                   locations: [String] = [], photos: [ChatFileAttachment] = [],
                                   files: [ChatFileAttachment] = []) async -> Bool {
        let alert = NSAlert()
        alert.messageText = excerpt ? L10n.text("Review what the model will receive") : L10n.text("Review recognized text")
        switch notice {
        case .shortened:
            alert.messageText = L10n.text("Review the shortened selection. Some lines are omitted.")
        case .noVoice:
            alert.messageText = L10n.text("Transcription unavailable. Select an installed language or add an SRT or WebVTT transcript.")
        case .noText:
            alert.messageText = L10n.text("No text was recognized. Try a smaller region or a model that can read images.")
        case nil: break
        }
        alert.informativeText = name + "\n" + (excerpt
            ? L10n.text("Check the included range and any images. Only reviewed excerpts and selected images go to the local model. Recognition may miss details.")
            : L10n.text("This text-only model will receive the text below. Recognition may miss details. The image stays on this Mac."))
        func readOnly(_ value: String, label: String, height: CGFloat) -> NSScrollView {
            let viewer = NSScrollView(frame: NSRect(x:0,y:0,width:360,height:height))
            viewer.hasVerticalScroller = true
            let view = NSTextView(frame: viewer.contentView.bounds)
            view.isEditable = false
            view.isVerticallyResizable = true
            view.textContainer?.widthTracksTextView = true
            view.setAccessibilityLabel(label)
            view.string = value
            view.font = .systemFont(ofSize:contentSize)
            viewer.documentView = view
            return viewer
        }
        let viewer = readOnly(text,label:L10n.text("Review recognized text"),height:180)
        if photos.isEmpty && locations.isEmpty { alert.accessoryView = viewer }
        else {
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            viewer.widthAnchor.constraint(equalToConstant:360).isActive = true
            viewer.heightAnchor.constraint(equalToConstant:180).isActive = true
            stack.addArrangedSubview(viewer)
            if !locations.isEmpty {
                let description = L10n.text("Local review only. Row and cell positions (x, y) are not sent.")
                let label = NSTextField(wrappingLabelWithString:description)
                label.widthAnchor.constraint(equalToConstant:360).isActive = true
                stack.addArrangedSubview(label)
                let details = readOnly(locations.joined(separator:"\n"),label:description,height:64)
                details.widthAnchor.constraint(equalToConstant:360).isActive = true
                details.heightAnchor.constraint(equalToConstant:64).isActive = true
                stack.addArrangedSubview(details)
            }
            for photo in photos {
                guard let bitmap = await replyThumbnail(photo, current: { parent.isVisible }) else { return false }
                let preview = NSImageView(image: NSImage(cgImage: bitmap, size: .zero))
                preview.imageScaling = .scaleProportionallyUpOrDown
                preview.widthAnchor.constraint(equalToConstant: 72).isActive = true
                preview.heightAnchor.constraint(equalToConstant: 72).isActive = true
                let label = NSTextField(wrappingLabelWithString: photo.reviewTitle(in:files))
                label.widthAnchor.constraint(equalToConstant: 260).isActive = true
                stack.addArrangedSubview(NSStackView(views: [preview,label]))
            }
            stack.setFrameSize(stack.fittingSize)
            alert.accessoryView = stack
        }
        return await confirm(alert, in: parent, action: photos.isEmpty ? L10n.text("Attach text") : L10n.text("Attach"))
    }

    // Snapshot bytes are normalized JPEGs. Keep their previews local to this
    // selection and use the same bounded decoder as the chat gallery.
    static func replyThumbnail(_ photo: ChatFileAttachment, current: @MainActor () -> Bool) async -> CGImage? {
        guard current(), !Task.isCancelled, let bytes = photo.image,
              let decoded = try? await ChatGalleryImage.decode(bytes, format: .jpeg, edge: 112),
              current(), !Task.isCancelled else { return nil }
        return decoded.bitmap
    }

    private static func chooseReplyPhotos(_ photos: [ChatFileAttachment], files:[ChatFileAttachment], in parent: NSWindow,
                                          current: @MainActor () -> Bool) async -> Set<UUID>? {
        let alert = NSAlert()
        alert.messageText = L10n.text("Which images should appear in the reply?")
        alert.informativeText = L10n.text("All selected images go to the local model and stay in this chat. Only checked images appear in the reply.")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        var choices: [(UUID, NSButton)] = []
        for photo in photos {
            guard let bitmap = await replyThumbnail(photo, current: current),
                  parent.isVisible, parent.attachedSheet == nil else { return nil }
            let image = NSImage(cgImage: bitmap, size: .zero)
            let preview = NSImageView(image: image)
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.widthAnchor.constraint(equalToConstant: 56).isActive = true
            preview.heightAnchor.constraint(equalToConstant: 56).isActive = true
            let title = photo.reviewTitle(in:files)
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.lineBreakMode = .byTruncatingMiddle
            button.toolTip = title
            button.widthAnchor.constraint(lessThanOrEqualToConstant: 290).isActive = true
            button.state = .on
            choices.append((photo.id, button))
            stack.addArrangedSubview(NSStackView(views: [preview, button]))
        }
        stack.setFrameSize(stack.fittingSize)
        alert.accessoryView = stack
        guard await confirm(alert, in: parent, action: L10n.text("Attach")) else { return nil }
        return Set(choices.compactMap { $0.1.state == .on ? $0.0 : nil })
    }

    private enum Selection { case photo, review(MaterialReview) }

    private static func chooseRange(_ url: URL, draftCost: Int, supportsImages: Bool,
                                    contextLength: Int?, existing: [ChatFileAttachment],
                                    parent: NSWindow, current: @MainActor () -> Bool) async throws -> Selection? {
        let kind = SelectedMaterial.kind(url)
        let range = NSTextField(), terms = NSTextField()
        let instructions: String
        switch kind {
        case .pdf:
            instructions = L10n.text("Choose a range or search terms. Enter up to 12 pages, e.g. 3,5-7. Search runs on this Mac.")
            range.placeholderString = L10n.text("PDF pages")
        case .text:
            instructions = L10n.text("Choose a range or search terms. Enter up to 200 lines, e.g. 3,5-7. Search runs on this Mac and includes nearby lines.")
            range.placeholderString = L10n.text("Line numbers")
        case .image:
            instructions = L10n.text("Choose the whole image, a region in pixels from the top left, or up to three table IDs for matching text and nearby labels. Only the first frame is read.")
            range.placeholderString = L10n.text("Left, top, width, height")
        case .subtitles:
            instructions = L10n.text("Enter a time or range, or search the subtitles on this Mac.")
            range.placeholderString = L10n.text("Time, e.g. 01:05 or 00:42-01:18")
        case .audio,.video:
            instructions = L10n.text("Enter a time or up to two minutes, or choose a sample. A point includes speech and subtitles within six seconds. Sampling can include the entire recording if it lasts two minutes or less. Transcription uses installed languages only.")
            range.placeholderString = L10n.text("Time, e.g. 01:05 or 00:42-01:18")
        }
        terms.placeholderString = kind == .image
            ? L10n.text("Table IDs (optional, text only), e.g. AB3,TB2")
            : L10n.text("Search terms")
        for field in [range, terms] {
            field.setAccessibilityLabel(field.placeholderString)
            field.widthAnchor.constraint(equalToConstant: 340).isActive = true
        }
        let title = kind == .video ? L10n.text("Include up to three sampled frames") :
            L10n.text("Also include images of these pages (up to three)")
        let photos = NSButton(checkboxWithTitle:title, target:nil, action:nil)
        photos.state = .off
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.addArrangedSubview(range)
        let sample = NSButton(checkboxWithTitle:L10n.text("Preview a sample"), target:nil, action:nil)
        let whole = NSButton(checkboxWithTitle:L10n.text("Review the entire image"), target:nil, action:nil)
        sample.state = .off
        whole.state = .off
        if kind == .audio || kind == .video { stack.addArrangedSubview(sample) }
        else { stack.addArrangedSubview(terms) }
        if kind == .image { stack.addArrangedSubview(whole) }
        if supportsImages && (kind == .pdf || kind == .video) { stack.addArrangedSubview(photos) }
        let image = NSPopUpButton()
        if supportsImages && kind == .image {
            image.addItems(withTitles:[L10n.text("Recognized text only"),L10n.text("Image and recognized text"),
                                       L10n.text("Whole image only, no recognition")])
            image.setAccessibilityLabel(L10n.text("Image content to send"))
            stack.addArrangedSubview(image)
        }
        let language = NSPopUpButton()
        if kind == .audio || kind == .video {
            language.addItems(withTitles:[L10n.text("Transcribe English"),L10n.text("Transcribe Mandarin")])
            if kind == .video { language.addItem(withTitle:L10n.text("Skip audio")) }
            language.setAccessibilityLabel(L10n.text("Audio transcription"))
            if Locale.current.language.languageCode?.identifier == "zh" { language.selectItem(at:1) }
            stack.addArrangedSubview(language)
        }
        // Let the user correct an empty search or conflicting fields in place.
        // Only a fresh preview action retries a read, with the same recipient.
        var problem: String?
        while current(), parent.isVisible, !Task.isCancelled {
            let alert = NSAlert()
            alert.messageText = url.lastPathComponent
            alert.informativeText = (problem.map { $0 + "\n" } ?? "") + instructions
            stack.setFrameSize(stack.fittingSize)
            alert.accessoryView = stack
            alert.window.initialFirstResponder = terms.stringValue.isEmpty ? range : terms
            guard await confirm(alert, in: parent, action: L10n.text("Review excerpts")),
                  current(), parent.isVisible, !Task.isCancelled else { return nil }
            alert.accessoryView = nil
            do {
                if supportsImages && kind == .image && image.indexOfSelectedItem == 2 {
                    try validatePhoto(region:range.stringValue, ids:terms.stringValue)
                    return .photo
                }
                let pixels = supportsImages && (photos.state == .on || image.indexOfSelectedItem == 1)
                let locale = language.indexOfSelectedItem == 1 ? "zh-CN" : language.indexOfSelectedItem == 0 ? "en-US" : ""
                let options = MaterialOptions(query:kind == .image ? "" : terms.stringValue,
                                              range:range.stringValue, pixels:pixels, language:locale,
                                              contextLength:contextLength, existing:existing, draftCost:draftCost,
                                              tableIDs:kind == .image ? terms.stringValue : "",
                                              wholeImage:whole.state == .on, sampleRecording:sample.state == .on)
                try options.validate(for:kind)
                guard let review = try await prepare(url, options:options, parent:parent) else { return nil }
                return .review(review)
            } catch let error as MaterialSelectionError {
                problem = L10n.lookup(error.localizedDescription)
            }
        }
        return nil
    }

    static func validatePhoto(region: String, ids: String) throws {
        // The image-only menu explicitly selects all pixels. Never let that
        // choice silently replace a crop or a text-only table selection.
        guard region.isEmpty && ids.isEmpty else {
            throw MaterialSelectionError("Clear the region and table IDs for a whole image, or choose recognized text.")
        }
    }

    private static func prepare(_ url: URL, options: MaterialOptions, parent: NSWindow) async throws -> MaterialReview? {
        let alert = NSAlert()
        alert.messageText = L10n.text("Reading selected material on this Mac…")
        alert.informativeText = url.lastPathComponent
        let progress = NSProgressIndicator()
        progress.isIndeterminate = true
        progress.frame = NSRect(x: 0, y: 0, width: 300, height: 16)
        progress.startAnimation(nil)
        alert.accessoryView = progress
        alert.addButton(withTitle: L10n.text("Cancel")).keyEquivalent = "\u{1b}"
        let (events,updates) = AsyncStream<MaterialOptions.Stage>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let display = Task { @MainActor in
            for await phase in events {
                if Task.isCancelled { return }
                alert.messageText = switch phase {
                case .image: L10n.text("Reading the selected image region…")
                case .text: L10n.text("Selecting text and checking coverage…")
                case .captions: L10n.text("Reading time-coded subtitles…")
                case .speech: L10n.text("Transcribing on this Mac…")
                case .frames: L10n.text("Checking selected video frames…")
                }
            }
        }
        let job = Task.detached(priority: .userInitiated) {
            var request = options
            request.progress = { updates.yield($0) }
            return try await SelectedMaterial.read(url, options: request)
        }
        alert.beginSheetModal(for: parent) { _ in job.cancel() }
        defer {
            updates.finish()
            display.cancel()
            progress.stopAnimation(nil)
            if alert.window.sheetParent === parent { parent.endSheet(alert.window) }
        }
        do {
            let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            guard !job.isCancelled, !Task.isCancelled, parent.isVisible else { return nil }
            return result
        } catch {
            if job.isCancelled || Task.isCancelled { return nil }
            throw error
        }
    }

    private static func confirm(_ alert: NSAlert, in parent: NSWindow, action: String) async -> Bool {
        let cancel = alert.addButton(withTitle: L10n.text("Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        alert.addButton(withTitle: action).keyEquivalent = ""
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in
                if alert.window.sheetParent === parent { parent.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        return response == .alertSecondButtonReturn && parent.isVisible && !Task.isCancelled
    }
}

/// A new instance belongs to one panel. A previous turn or another window
/// must never implicitly consent to keeping snapshots in this chat.
@MainActor @Observable
final class ChatAttachmentHistory {
    enum Choice { case names, snapshots, snapshotsAndImage }

    private let supportsImages: Bool
    var choice = Choice.names

    init(supportsImages: Bool) { self.supportsImages = supportsImages }

    var options: [DesktopOption<Choice>] {
        var values: [DesktopOption<Choice>] = [
            .init(.names, L10n.text("Keep names only after this turn")),
            .init(.snapshots, L10n.text("Keep file snapshots in this chat"))
        ]
        if supportsImages {
            values.append(.init(.snapshotsAndImage, L10n.text("Keep snapshots and show images in the reply")))
        }
        return values
    }

    func apply(to files: inout [ChatFileAttachment], after count: Int, displayed: Set<UUID>? = nil) {
        guard choice != .names, supportsImages || choice != .snapshotsAndImage else { return }
        // The panel's direct action covers exactly one image. A group
        // needs individual IDs from the completed review.
        let single = files.dropFirst(count).count(where: { $0.image != nil }) == 1
        for index in files.indices.dropFirst(count) where files[index].image != nil || files[index].text?.isEmpty == false {
            files[index].keepSnapshot = true
            if choice == .snapshotsAndImage, files[index].image != nil {
                files[index].showImageInReply = displayed?.contains(files[index].id) ?? single
            }
        }
    }
}

private struct AttachmentHistoryAccessory: View {
    @Bindable var history: ChatAttachmentHistory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(L10n.text("Attachment history"), selection: $history.choice,
                          options: history.options)
            Text(L10n.text("If kept, paired devices can reopen the images and text you send. Folders are excluded."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 350, alignment: .leading)
    }
}
