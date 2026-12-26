import AidesCore
import SwiftUI

struct CenterAsset: Equatable, Sendable {
    let session: UUID
    let component: String
    let kind: String
    let digest: String
    let bytes, width, height, scale: Int

    init?(_ file: ComponentJSON, kind: String, component: String, session: UUID) {
        guard let spec = CenterArtwork.artwork[kind],
              let scale = file["scale"]?.intValue, (1...2).contains(scale),
              let bytes = file["bytes"]?.intValue, (1...spec.limit).contains(bytes),
              let digest = file["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              file.text("path") == "/component-center/v1/assets/" + digest + ".png",
              file["width"]?.intValue == spec.width * scale, file["height"]?.intValue == spec.height * scale
        else { return nil }
        self.session = session
        self.kind = kind
        self.component = component
        self.digest = digest
        self.bytes = bytes
        self.scale = scale
        width = spec.width * scale
        height = spec.height * scale
    }
}

/// The source owns authorization and candidate ordering. The shared view keeps
/// the first frame, fallbacks and display-scale changes in a single fixed slot.
struct CenterArt: View {
    let entry: ComponentJSON?
    let kind: String
    let size: CGFloat
    var fallback: String?
    @Environment(CenterMedia.self) private var media: CenterMedia?
    @Environment(\.componentArtworkPending) private var pending
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let banner = kind == "banner"
        let frame = banner ? nil : CGSize(width: size, height: size)
        Group {
            if let media {
                let files = media.references(for: entry, kind: kind, scale: displayScale > 1 ? 2 : 1)
                ArtworkView(references: files, source: media, size: frame, mode: banner ? .fill : .fit,
                            alignment: banner ? .trailing : .center, template: kind == "mono",
                            retryID: media.retryID, pipeline: media.pipeline) {
                    if !banner, !files.isEmpty || (!pending && !media.loading) { symbol }
                }
            } else {
                Color.clear.frame(width: frame?.width, height: frame?.height)
                    .overlay { if !banner && !pending { symbol } }
            }
        }
        .background(banner ? Color(red: 0.960, green: 0.948, blue: 0.913) : Color.clear)
        .shadow(color: .black.opacity(kind == "color" ? 0.11 : 0), radius: 1, y: 1)
        .accessibilityHidden(true)
    }

    private var symbol: some View {
        Image(systemName: ComponentSymbol.resolve(fallback ?? entry?.componentSymbol))
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size * (kind == "mono" ? 0.9 : 0.68), weight: .regular))
    }
}

struct InstalledComponentIcon: View {
    let item: ComponentJSON?
    let size: CGFloat
    var kind = "mono"
    @Environment(CenterMedia.self) private var media: CenterMedia?

    var body: some View {
        CenterArt(entry: item.flatMap { media?.entry(for: $0) }, kind: kind, size: size, fallback: item?.componentSymbol)
    }
}

struct ComponentLabel: View {
    let item: ComponentJSON
    var title: String?

    var body: some View {
        Label {
            Text(verbatim: title ?? item.packageLabel)
        } icon: {
            InstalledComponentIcon(item: item, size: 16)
        }
    }
}
