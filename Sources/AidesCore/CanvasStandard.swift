extension CanvasValidators {
    /// Renderer integrations are opt-in. Unsupported formats remain inert.
    public static var standard: CanvasValidators { .init() }
}

extension CanvasManifest {
    // Keep these in step with the bundled renderer and Vendor/quickjs/VERSION.
    static let quickJSVersion = "2026-06-04"
    static let threeVersion: String? = nil
}
