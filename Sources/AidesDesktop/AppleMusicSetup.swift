import AidesCore

/// Discovery only describes the target Mac's signed build and system access.
/// The account check runs there when the user explicitly selects a source.
enum AppleMusicSetup {
    static var requirements: String {
        L10n.text("On the selected Mac, use a MusicKit-enabled build of Aides, sign in to Apple Music with an active subscription and turn on Sync Library. Choosing a source checks access. Aides reads metadata and can update playlists with approval. It does not download audio.")
    }

    static func message(_ issue: AppleFailure, selecting: Bool) -> String? {
        switch issue {
        case .unavailable where !selecting:
            L10n.text("MusicKit is unavailable on the selected Mac. Check that its signed build of Aides supports MusicKit, then refresh devices.")
        case .unavailable:
            L10n.text("Aides could not verify the Apple Music library. Check the connection, subscription and Sync Library on the selected Mac. If this continues, check that MusicKit is enabled for this build.")
        case .unauthorized:
            L10n.text("On the selected Mac, check sign-in in Music and allow Aides access to Media & Apple Music in System Settings → Privacy & Security. Then refresh devices.")
        case .revoked where selecting:
            L10n.text("Apple Music access changed or the selection expired. Check the account on the selected Mac and choose the source again.")
        default:
            nil
        }
    }
}
