import AidesCore
import Foundation

extension FormatInvocation {
    // Private to system.ocr. A format connector cannot select this profile.
    init(ocrHandle: String, page: Int) {
        registration = .init(id: "ocr-raster", engine: .native, extensions: [], actions: ["render"], enabled: true)
        action = "render"
        handles = [ocrHandle]
        hasSource = true
        params = .object(["page": .int(page)])
        name = nil
        extensionName = nil
        discovery = false
    }
}
