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

    var payload: ComponentClient.Payload {
        ["kind": .string("asset"), "component": .string(component), "asset": .string(kind),
         "scale": .number(Double(scale)), "sha256": .string(digest)]
    }

    @concurrent func decode(_ encoded: String) async -> CGImage? {
        guard !Task.isCancelled, encoded.utf8.count == ((bytes + 2) / 3) * 4,
              let data = Data(base64Encoded: encoded), data.count == bytes,
              LocalImport.digest(data) == digest, !Task.isCancelled else { return nil }
        return try? CenterArtwork.checkPNG(data, width: width, height: height)
    }
}

/// The frame and accessibility tree do not change as the image arrives. Couple
/// the displayed pixels to their request so reused rows never show the last icon.
struct CenterArt: View {
    let entry: ComponentJSON?
    let kind: String
    let size: CGFloat
    var fallback: String?
    @Environment(CenterMedia.self) private var media: CenterMedia?
    @Environment(\.displayScale) private var displayScale
    @ViewState private var loaded: (CenterAsset, CGImage)?

    var body: some View {
        let asset = media?.asset(for: entry, kind: kind, scale: displayScale > 1 ? 2 : 1)
        let image = loaded?.0 == asset ? loaded?.1 : nil
        Group {
            if kind == "banner" {
                Color(red: 0.960, green: 0.948, blue: 0.913)
                    .overlay(alignment: .trailing) {
                        if let image {
                            Image(decorative: image, scale: 1).resizable().scaledToFill()
                        }
                    }.clipped()
            } else {
                icon(image).frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
        .task(id: asset) {
            guard let asset, let media else { loaded = nil; return }
            guard let image = await media.image(for: asset), !Task.isCancelled else { return }
            loaded = (asset, image)
        }
    }

    @ViewBuilder private func icon(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1)
                .renderingMode(kind == "mono" ? .template : .original)
                .resizable().interpolation(.high).scaledToFit()
                .shadow(color: .black.opacity(kind == "color" ? 0.11 : 0), radius: 1, y: 1)
        } else {
            Image(systemName: ComponentSymbol.resolve(fallback ?? entry?.componentSymbol))
                .symbolRenderingMode(.monochrome)
                .font(.system(size: size * (kind == "mono" ? 0.9 : 0.68), weight: .regular))
        }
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

extension View {
    /// Only component management surfaces opt in. Routine chat subscriptions and
    /// the existing component catalog/locale refresh never initiate a media load.
    func componentArtwork(client: ComponentClient) -> some View {
        modifier(ComponentArtworkScope(client: client))
    }
}

private struct ComponentArtworkScope: ViewModifier {
    let client: ComponentClient
    @Environment(CenterMedia.self) private var inherited: CenterMedia?
    @ViewState private var local = CenterMedia()

    func body(content: Content) -> some View {
        content.environment(inherited ?? local)
            .task(id: client.epoch) {
                guard inherited == nil, !Task.isCancelled else { return }
                local.reset()
                guard let snapshot = client.catalog, client.installations.contains(where: \.isOfficial),
                      let signed = try? await client.request("index"),
                      signed["workspaceID"] == snapshot["workspaceID"], signed["revision"] == snapshot["revision"]
                else { return }
                let locale = DesktopLocalization.shared.language.resolved == .simplifiedChinese ? "zh" : "en"
                await local.load(client: client, catalog: signed, locale: locale)
            }
            .onDisappear { local.reset() }
    }
}
