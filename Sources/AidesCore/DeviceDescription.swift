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
            let value = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, nil, 0)?
                .takeRetainedValue()
            let name = (value as? String) ?? (value as? Data).map { String(decoding: $0.prefix(128), as: UTF8.self) }
            if let name {
                let family = normalize(name)
                if family != .mac { return family }
            }
        }
        var bytes = [UInt8](repeating: 0, count: 128)
        var size = bytes.count
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return .mac }
        return normalize(String(decoding: bytes.prefix(size), as: UTF8.self))
    }

    package static func normalize(_ name: String) -> Family {
        // Both registry data and hw.model may include the C string terminator.
        let product = name.prefix { $0 != "\0" }
        if product.hasPrefix("MacBook") { return .book }
        if product.hasPrefix("Mac Studio") || product.hasPrefix("MacStudio") { return .studio }
        if product.hasPrefix("Mac mini") || product.hasPrefix("Macmini") { return .mini }
        if product.hasPrefix("iMac") { return .iMac }
        if product.hasPrefix("Mac Pro") || product.hasPrefix("MacPro") { return .pro }
        // Recent hw.model identifiers no longer specify a family in the prefix.
        // Use only published exact matches (https://support.apple.com/en-us/102767).
        switch product {
        case "Mac13,1", "Mac13,2", "Mac14,13", "Mac14,14", "Mac15,14",
             "Mac16,9", "Mac17,14", "Mac17,15": return .studio
        case "Mac14,3", "Mac14,12", "Mac16,10", "Mac16,11", "Mac17,16", "Mac18,5": return .mini
        case "Mac14,8": return .pro
        case "Mac15,4", "Mac15,5", "Mac16,2", "Mac16,3", "Mac18,3", "Mac18,4": return .iMac
        case "Mac14,2", "Mac14,5", "Mac14,6", "Mac14,7", "Mac14,9", "Mac14,10", "Mac14,15",
             "Mac15,3", "Mac15,6", "Mac15,7", "Mac15,8", "Mac15,9", "Mac15,10", "Mac15,11",
             "Mac15,12", "Mac15,13", "Mac16,1", "Mac16,5", "Mac16,6", "Mac16,7", "Mac16,8",
             "Mac16,12", "Mac16,13", "Mac17,2", "Mac17,3", "Mac17,4", "Mac17,6",
             "Mac17,7", "Mac17,8", "Mac17,9", "Mac17,10", "Mac17,11", "Mac17,12", "Mac17,13",
             "Mac18,1": return .book
        default: return .mac
        }
    }
}
