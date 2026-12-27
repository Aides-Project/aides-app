import AidesCore
import SwiftUI

struct ChatDraftThumbnail: View {
    let attachment: ChatFileAttachment
    @ViewState private var thumbnail: CGImage?

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo")
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(.rect(cornerRadius: 5))
        .overlay(alignment: .bottomTrailing) {
            if attachment.keepSnapshot == true {
                Image(systemName: "pin.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.primary, .background)
                    .desktopUIFont(.body)
            }
        }
        .privacySensitive()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(attachment.keepSnapshot == true
                            ? L10n.text("Image will be kept in this chat")
                            : L10n.text("Image for this message only"))
        .task(id: attachment.id) {
            thumbnail = nil
            guard let bytes = attachment.image else { return }
            let result = try? await ChatGalleryImage.decode(bytes, format: .jpeg, edge: 96)
            if !Task.isCancelled { thumbnail = result?.bitmap }
        }
        .onDisappear { thumbnail = nil }
    }
}

struct ChatGalleryBlock: View {
    let context: ChatBlockContext
    @ViewState private var index = 0
    @ViewState private var detail = false
    @ViewState private var otherImages: [ChatGalleryLocator]?
    @FocusState private var focused: Bool

    var body: some View {
        let count = otherImages.map { 1 + $0.count }
            ?? ChatGallerySequence.items(from: context.block, in: context.message).count
        let group = otherImages == nil && count > 1
        let compact = group && !detail && !context.isExpanded
        VStack(alignment: .leading, spacing: 6) {
            if compact {
                thumbnails(count: count)
            } else if let page = selectedPage {
                ChatGalleryPane(owner: page) { content in
                    ChatGallerySlide(context: content)
                }
                .id(page.scope)
            } else {
                context.fallback
            }
            if count > 1 {
                SettingsActions {
                    if group && !context.isExpanded {
                        Button {
                            detail.toggle()
                            focused = true
                        } label: {
                            Label(detail ? ccText("Show thumbnails", "显示缩略图") : ccText("View image", "查看图片"),
                                  systemImage: detail ? "rectangle.grid.1x2" : "magnifyingglass")
                        }
                        .buttonStyle(.desktopFlat)
                        .accessibilityIdentifier("chat-gallery-detail")
                    }
                    paging(count: count)
                }
            }
            if context.message.role == .user, ChatGallerySequence.isImage(context.block) {
                Button {
                    index = 0
                    detail = false
                    otherImages = otherImages == nil ? context.recentImages() : nil
                    focused = true
                } label: {
                    Label(otherImages == nil ? L10n.text("Browse recent images kept in this chat")
                          : L10n.text("Back to this attachment"), systemImage: "photo.on.rectangle")
                }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("chat-gallery-retained")
                if otherImages?.isEmpty == true {
                    Text(L10n.text("No other kept images in this chat.")).foregroundStyle(.secondary)
                }
            }
        }
        .desktopUIFont(.callout)
        .privacySensitive()
        .focusable()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            guard count > 1, key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
            move(key.key == .leftArrow ? -1 : 1, count: count)
            return .handled
        }
        .onKeyPress(.return) {
            guard focused, group, !context.isExpanded else { return .ignored }
            detail.toggle()
            return .handled
        }
        .onKeyPress(.escape) {
            guard detail, !context.isExpanded else { return .ignored }
            detail = false
            return .handled
        }
        .accessibilityElement(children: .contain)
    }

    /// Fetch only this window of the current message. Browsing earlier
    /// retained messages always resolves a single page on explicit request.
    private func thumbnails(count: Int) -> some View {
        let start = min(index / 3 * 3, max(0, count - 3))
        return HStack(alignment: .top, spacing: 10) {
            ForEach(start..<min(count, start + 3), id: \.self) { position in
                if let page = context.galleryPage(position) {
                    ChatGalleryPane(owner: page) { content in
                        ChatGalleryThumbnail(context: content, selected: position == index) {
                            index = position
                            focused = true
                        }
                    }
                    .id(page.scope)
                    .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
        }
    }

    private func paging(count: Int) -> some View {
        HStack(spacing: 8) {
            Button { move(-1, count: count) } label: {
                Label(L10n.text("Previous image"), systemImage: "chevron.left")
            }
            .disabled(index == 0)
            .accessibilityIdentifier("chat-gallery-previous")
            Text(verbatim: "\(index + 1) / \(count)")
                .monospacedDigit()
                .accessibilityLabel(L10n.text("Image \(index + 1) of \(count)"))
            Button { move(1, count: count) } label: {
                Label(L10n.text("Next image"), systemImage: "chevron.right")
            }
            .disabled(index + 1 >= count)
            .accessibilityIdentifier("chat-gallery-next")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.desktopFlat)
    }

    private var selectedPage: ChatBlockContext? {
        if let otherImages, index > 0 {
            guard otherImages.indices.contains(index - 1) else { return nil }
            return context.retainedPage(otherImages[index - 1])
        }
        return context.galleryPage(index)
    }

    private func move(_ delta: Int, count: Int) {
        index = min(count - 1, max(0, index + delta))
        focused = true
    }
}

/// Expiry drops only this image, including its zoom and save controls.
/// A thumbnail never passes its pixels to another renderer or to the draft.
private struct ChatGalleryPane<Content: View>: View {
    let owner: ChatBlockContext
    let content: (ChatBlockContext) -> Content
    @ViewState private var lifetime = ChatBlockLifetime()

    var body: some View {
        Group {
            if let page = owner.galleryContent(lifetime: lifetime) {
                content(page)
            } else {
                Text(L10n.text("Image unavailable"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
            }
        }
        .task(id: lifetime.expiresAt) { await lifetime.waitForExpiry() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            lifetime.checkClock()
        }
        .onDisappear { lifetime.invalidate() }
    }
}

private struct ChatGalleryCover: View {
    let context: ChatBlockContext
    @Environment(\.chatReportDraft) private var draft

    var body: some View {
        if let draft, context.canChooseReportCover, let ref = context.block.artifact {
            let selected = draft.selection(for: context)?.cover == ref
            Button {
                guard context.canChooseReportCover else { return }
                if selected {
                    draft.clearCover(context: context)
                } else {
                    draft.selectCover(context: context, reference: ref, expiresAt: context.lifetime.expiresAt)
                }
            } label: {
                Text(selected ? ccText("Remove preview cover", "移除预览封面") :
                         ccText("Use as preview cover", "用作预览封面"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.desktopFlat)
            .help(ccText("Only changes the unsaved report preview.", "仅更改尚未保存的周报预览。"))
            .accessibilityIdentifier("chat-gallery-cover")
        }
    }
}

private struct ChatGalleryThumbnail: View {
    let context: ChatBlockContext
    let selected: Bool
    let choose: () -> Void
    @Environment(\.desktopPalette) private var palette
    @Environment(\.chatReportDraft) private var draft
    @ViewState private var image: ChatGalleryImage?
    @ViewState private var hovered = false
    @ViewState private var failed = false
    @ViewState private var request = 0

    var body: some View {
        let cover = draft?.selection(for: context)?.cover == context.block.artifact
        VStack(spacing: 4) {
            Button {
                if failed { request += 1 }
                choose()
            } label: {
                VStack(spacing: 6) {
                    ZStack {
                        Color.clear.aspectRatio(1, contentMode: .fit)
                        if let image, context.isCurrent {
                            Image(decorative: image.bitmap, scale: 1)
                                .resizable().scaledToFit()
                        } else if failed {
                            Image(systemName: "arrow.clockwise")
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .frame(maxWidth: 128, maxHeight: 128)
                    Text(verbatim: failed ? L10n.text("Retry") : context.block.fallback)
                        .lineLimit(2).truncationMode(.middle)
                }
                .padding(10)
                .frame(minWidth: 0, maxWidth: .infinity)
                .foregroundStyle(selected ? palette.link : palette.text.color)
                .background(selected ? palette.selection.background :
                                (hovered ? palette.hover.background : palette.surface.color),
                            in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? palette.focus : palette.edge.color,
                                                                    lineWidth: selected ? 2 : 1)
                }
                .overlay(alignment: .topTrailing) {
                    if cover {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(palette.link, palette.surface.color)
                            .padding(6)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(context.block.fallback)
            .accessibilityIdentifier("chat-gallery-thumbnail")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(cover ? ccText("Preview cover", "预览封面") : "")
            if selected, image != nil { ChatGalleryCover(context: context) }
        }
        .task(id: request) {
            failed = false
            do {
                image = try await ChatGalleryImage.load(context, edge: 256)
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { image = nil }
    }
}

private struct ChatGallerySlide: View {
    @Environment(\.desktopPalette) private var palette
    let context: ChatBlockContext
    @ViewState private var image: ChatGalleryImage?
    @ViewState private var zoom: CGFloat?
    @ViewState private var failed = false
    @ViewState private var request = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                if let image, context.isCurrent {
                    let scale = ChatGalleryScale(pixels: image.pixels, viewport: proxy.size, displayScale: displayScale)
                    surface(image, scale: scale)
                } else if failed {
                    VStack(spacing: 8) {
                        Text(L10n.text("Image unavailable")).foregroundStyle(.secondary)
                        Button(L10n.text("Retry")) { request += 1 }.buttonStyle(.desktopFlat)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: context.isExpanded ? 460 : 220)
            .background(palette.shade.color, in: .rect(cornerRadius: 10))
            .clipShape(.rect(cornerRadius: 10))
            HStack(spacing: 6) {
                Text(verbatim: context.block.fallback)
                    .lineLimit(2)
                    .help(context.block.fallback)
                Spacer(minLength: 0)
                if let image, context.isCurrent {
                    Text(verbatim: "\(Int(image.pixels.width)) × \(Int(image.pixels.height))")
                        .desktopUIFont(.caption).monospacedDigit()
                        .foregroundStyle(.secondary).fixedSize()
                }
            }
            if let image, context.isCurrent {
                controls(image)
            }
        }
        .task(id: request) { await load() }
        .onDisappear { image = nil }
    }

    @ViewState private var viewport: CGSize = .zero

    private func surface(_ image: ChatGalleryImage, scale: ChatGalleryScale) -> some View {
        let size = scale.size(at: zoom)
        let picture = Image(decorative: image.bitmap, scale: displayScale)
            .resizable().frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
        return ZStack {
            if image.hasAlpha { ChatTransparencyGrid() }
            if size.width > scale.viewport.width || size.height > scale.viewport.height {
                ScrollView([.horizontal, .vertical]) {
                    picture.frame(minWidth: scale.viewport.width, minHeight: scale.viewport.height)
                }
                .defaultScrollAnchor(.center)
            } else {
                picture
            }
        }
        .frame(width: scale.viewport.width, height: scale.viewport.height)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { setZoom(zoom == nil ? 1 : nil) }
        .onChange(of: scale.viewport, initial: true) { _, size in viewport = size }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: context.block.fallback))
        .accessibilityValue(Text(verbatim: "\(Int(((zoom ?? scale.fit) * 100).rounded()))%"))
        .accessibilityAdjustableAction { direction in
            setZoom(scale.step(zoom, by: direction == .increment ? 2 : 0.5))
        }
    }

    private func controls(_ image: ChatGalleryImage) -> some View {
        let scale = ChatGalleryScale(pixels: image.pixels, viewport: viewport, displayScale: displayScale)
        return SettingsActions {
            zoomControls(scale)
            ChatGalleryCover(context: context)
            ChatArtifactSaveButton(context: context, format: image.format, sha256: image.digest,
                                   unavailable: { context.lifetime.invalidate() })
        }
    }

    private func zoomControls(_ scale: ChatGalleryScale) -> some View {
        HStack(spacing: 4) {
            Button { setZoom(scale.step(zoom, by: 0.5)) } label: {
                Label(L10n.text("Zoom out"), systemImage: "minus.magnifyingglass")
            }
            .help(L10n.text("Zoom out")).disabled((zoom ?? scale.fit) <= scale.fit)
            Button { setZoom(scale.step(zoom, by: 2)) } label: {
                Label(L10n.text("Zoom in"), systemImage: "plus.magnifyingglass")
            }
            .help(L10n.text("Zoom in")).disabled((zoom ?? scale.fit) >= 8)
            .accessibilityIdentifier("chat-gallery-zoom-in")
            Button { setZoom(1) } label: {
                Label(L10n.text("Actual image size"), systemImage: "1.magnifyingglass")
            }
            .help(L10n.text("Actual image size"))
            .accessibilityIdentifier("chat-gallery-actual")
            Button { setZoom(nil) } label: {
                Label(L10n.text("Fit image"), systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .help(L10n.text("Fit image")).disabled(zoom == nil)
            .accessibilityIdentifier("chat-gallery-fit")
            Text(verbatim: "\(Int(((zoom ?? scale.fit) * 100).rounded()))%")
                .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
        }
        .labelStyle(.iconOnly)
    }

    private func setZoom(_ value: CGFloat?) {
        let needsDetail = zoom == nil && value != nil && image?.isFullSize == false
        zoom = value
        if needsDetail { request += 1 }
    }

    private func load() async {
        guard context.isCurrent else { return }
        failed = false
        do {
            let edge = zoom != nil ? 8192 : (context.isExpanded ? 2048 : 1280)
            let result = try await ChatGalleryImage.load(context, edge: edge)
            guard image == nil || image?.digest == result.digest else { throw CancellationError() }
            image = result
        } catch {
            if !Task.isCancelled { image = nil; failed = true }
        }
    }
}

private struct ChatTransparencyGrid: View {
    var body: some View {
        Canvas { graphics, size in
            var checks = Path()
            let edge = max(10, max(size.width, size.height) / 160)
            for y in 0..<Int(ceil(size.height / edge)) {
                for x in stride(from: y % 2, to: Int(ceil(size.width / edge)), by: 2) {
                    checks.addRect(CGRect(x: CGFloat(x) * edge, y: CGFloat(y) * edge, width: edge, height: edge))
                }
            }
            graphics.fill(checks, with: .color(.secondary.opacity(0.14)))
        }
        .accessibilityHidden(true)
    }
}
