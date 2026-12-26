import AidesCore
import Foundation
import ImageIO

/// Public model-family marks are part of the application, independent of
/// account state. They have no remote source and never enter the disk cache.
@MainActor
final class CloudProviderLogos: ImageSource {
    static let shared = CloudProviderLogos()
    private let logos: [CloudProvider: ImageReference]

    private init() {
        let scope = UUID()
        logos = Dictionary(uniqueKeysWithValues: CloudProvider.allCases.compactMap { provider in
            let (digest, bytes, width, height) = Self.metadata(for: provider)
            guard let reference = ImageReference(
                source: "cloud-provider", scope: scope, resource: provider.rawValue, kind: "logo",
                original: digest, digest: digest, format: .png, bytes: bytes,
                width: width, height: height, scale: 1, policy: .bundleOnly
            ) else { return nil }
            return (provider, reference)
        })
    }

    func reference(for provider: CloudProvider) -> ImageReference? { logos[provider] }

    nonisolated func allows(_ reference: ImageReference) -> Bool {
        guard let provider = CloudProvider(rawValue: reference.resource) else { return false }
        return logos[provider] == reference
    }

    nonisolated func bundledImage(for reference: ImageReference) -> URL? {
        guard allows(reference) else { return nil }
        return DesktopResources.root?.appending(component: "provider-\(reference.resource.lowercased()).png")
    }

    nonisolated func decode(_ data: Data, for reference: ImageReference) -> CGImage? {
        // The pipeline has already verified the pinned byte count and SHA-256.
        guard allows(reference),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == reference.width, image.height == reference.height else { return nil }
        return image
    }

    // Keep in sync with the unmodified PNGs in Resources/ProviderLogos.
    private static func metadata(for provider: CloudProvider) -> (String, Int, Int, Int) {
        switch provider {
        case .openAI: ("4854b5a42ca4b0deb10f51b865a28e068908bcc7a5ce9438131ba7cf5e590b08", 6003, 120, 120)
        case .xAI: ("824f78929f11ab20faf9e42c9fe0fa8c6ddc234736daaec4ebd78e596703f388", 3960, 120, 115)
        case .anthropic: ("87fc201ac17d5df8491cbe23314593a3deb2e4fd171751909c72a9fb9d2b09c6", 11255, 120, 120)
        case .google: ("62bdd0bd4dba8df01bbb439afcc26935c995bef9d188be0dd6ef298599956703", 10107, 120, 120)
        case .deepSeek: ("b933bd6dafe57396db67ec8a13956f0fdcf50f034bad4f7fe97e59d350e06a11", 7613, 120, 88)
        case .qwen: ("db28a6fa5a5e6e2f6937d76688b92b0d35f5593be8f8c9f0143c195316646538", 2030, 72, 74)
        case .miniMax: ("620252f3cfbbe938940e7b70a3144fa27e30b015b2e418a4703308f10d5bad79", 9352, 108, 92)
        }
    }
}
