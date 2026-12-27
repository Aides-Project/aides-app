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
    @ViewState private var otherImages: [ChatGalleryLocator]?
    @FocusState private var focused: Bool

    var body: some View {
        let count = otherImages.map { 1 + $0.count }
            ?? ChatGallerySequence.items(from: context.block, in: context.message).count
        VStack(alignment: .leading, spacing: 6) {
            if let page = selectedPage {
                ChatGallerySlide(context: page)
                    .id(page.scope)
            } else {
                context.fallback
            }
            if count > 1 {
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
                .frame(maxWidth: .infinity)
            }
            if context.message.role == .user, ChatGallerySequence.isImage(context.block) {
                Button {
                    index = 0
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
            guard count > 1 else { return .ignored }
            move(key.key == .leftArrow ? -1 : 1, count: count)
            return .handled
        }
        .accessibilityElement(children: .contain)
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
            ChatArtifactSaveButton(context: context, format: image.format, sha256: image.digest)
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
            let download = try await context.artifact(for: .display)
            let edge = zoom != nil ? 8192 : (context.isExpanded ? 2048 : 1280)
            let result = try await ChatGalleryImage.decode(download.data, format: download.format, edge: edge)
            try Task.checkCancellation()
            guard context.isCurrent, result.digest == download.sha256,
                  image == nil || image?.digest == result.digest else { throw CancellationError() }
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
