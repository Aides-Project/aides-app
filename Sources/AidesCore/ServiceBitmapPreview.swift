import Foundation

/// Only these personal, manual service actions can return a thumbnail.
/// Identify the route independently of the schema so a malformed declaration
/// cannot turn an interactive preview into an automatic data source.
package enum ServiceBitmapPreview: String, Sendable {
    case slides = "googleslides"
    case immich

    package var operation: String { self == .slides ? "thumbnail" : "preview" }
    package var page: String { self == .slides ? "slides" : "immich" }
    package var component: String { self == .slides ? "presentations" : "photos" }

    package init?(_ op: ComponentJSON) {
        guard let execution = op["execution"], execution["adapter"] == .string("host"),
              execution["capability"] == .string("service"),
              let id = execution["profile"]?["id"]?.stringValue,
              let route = Self(rawValue:id), op["id"] == .string(route.operation) else { return nil }
        self = route
    }

    package func permits(_ op: ComponentJSON, connector: String, view: String, source: ComponentJSON?) -> Bool {
        Self(op) == self && connector == rawValue && view == page && source == .string(operation) &&
            op["connection"] == .string(rawValue) && op["availability"] == .array([.string("view")]) &&
            op["execution"]?["action"] == .string("read") && op["execution"]?["version"] == .number(1) &&
            op["resources"]?.arrayValue?.isEmpty == false &&
            op["output"]?["properties"]?["preview"]?["type"] == .string("object")
    }

    /// The source bytes never leave the host. Only the renderer's bounded
    /// one-page RGBX projection may enter transient approval storage.
    package func accepts(_ value: ComponentJSON) -> Bool {
        let edge = self == .slides ? 200 : 288
        let limit = self == .slides ? 524_288 : 2 << 20
        guard value.objectValue?.count == 5, value["kind"] == .string("staged"),
              value["name"] == .string(self == .slides ? "slide.png" : "photo.jpg"),
              value["mediaType"] == .string(self == .slides ? "image/png" : "image/jpeg"),
              let size = value["size"]?.intValue, (1...limit).contains(size),
              let preview = value["preview"], preview.objectValue?.count == 6,
              preview["type"] == .string("bitmap"), preview["page"] == .number(1), preview["pages"] == .number(1),
              let width = preview["width"]?.intValue, (1...edge).contains(width),
              let height = preview["height"]?.intValue, (1...edge).contains(height),
              let pixels = preview["rgbx"]?.stringValue, pixels.utf8.count == (width * height * 4 + 2) / 3 * 4
        else { return false }
        return Data(base64Encoded:pixels)?.count == width * height * 4
    }
}
