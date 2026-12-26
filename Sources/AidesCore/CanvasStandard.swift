extension CanvasValidators {
    /// Use the same bounded grammar at creation, execution and display.
    public static var standard: CanvasValidators {
        .init(layout: validateLayout, drawing: validateDrawing, scene: validateScene)
    }
}

extension CanvasManifest {
    // Keep these in step with the bundled renderer and Vendor/quickjs/VERSION.
    static let quickJSVersion = "2026-06-04"
    static let threeVersion: String? = "0.180.0"
}
