import Foundation
import IOKit
import Darwin

/// Only these coarse descriptions cross the pairing boundary. Never use them as identity.
package struct DeviceDescription: Codable, Equatable, Sendable {
    package enum Family: String, Codable, Sendable {
        case mac = "Mac", book = "MacBook", studio = "Mac Studio"
        case mini = "Mac mini", iMac = "iMac", pro = "Mac Pro"
    }
    package enum Platform: String, Codable, Sendable { case macOS }

    package let family: Family?
    package let platform: Platform?

    package init(family: Family?, platform: Platform? = .macOS) {
        self.family = family
        self.platform = platform
    }

    private enum CodingKeys: CodingKey { case family, platform }
    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        family = try? values.decode(Family.self, forKey: .family)
        platform = try? values.decode(Platform.self, forKey: .platform)
    }

    package static let current = DeviceDescription(family: detectFamily())

    private static func detectFamily() -> Family {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if product != 0 {
            defer { IOObjectRelease(product) }
            if let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, nil, 0)?
                .takeRetainedValue() as? Data {
                let family = normalize(String(decoding: data.prefix(128), as: UTF8.self))
                if family != .mac { return family }
            }
        }
        var bytes = [UInt8](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return .mac }
        return normalize(String(decoding: bytes.prefix(size), as: UTF8.self))
    }

    package static func normalize(_ product: String) -> Family {
        if product.hasPrefix("MacBook") { return .book }
        if product.hasPrefix("Mac Studio") { return .studio }
        if product.hasPrefix("Mac mini") || product.hasPrefix("Macmini") { return .mini }
        if product.hasPrefix("iMac") { return .iMac }
        if product.hasPrefix("Mac Pro") || product.hasPrefix("MacPro") { return .pro }
        return .mac
    }
}
