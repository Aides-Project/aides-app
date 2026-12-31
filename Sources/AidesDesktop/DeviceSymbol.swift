import AidesCore
import AppKit

/// Only a known local identity can use this Mac's hardware. A paired Mac keeps
/// its reported family across renames, role changes and offline transitions.
@MainActor
enum DeviceSymbol {
    static let generic = "desktopcomputer"
    static let current = name(for: DeviceDescription.current.family)

    static func name(for family: DeviceDescription.Family?) -> String {
        resolve(family) { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }
    }

    static func resolve(_ family: DeviceDescription.Family?, available: (String) -> Bool) -> String {
        let preferred: String
        switch family {
        case .studio: preferred = "macstudio"
        case .mini: preferred = "macmini"
        case .pro: preferred = "macpro.gen3"
        case .book: preferred = "macbook"
        case .iMac, .mac, nil: return generic
        }
        if available(preferred) { return preferred }
        if family == .book, available("laptopcomputer") { return "laptopcomputer" }
        return generic
    }
}

extension Workspace {
    private var localDeviceSymbol: String {
        #if DEBUG
        if isPreview, let previewDeviceDescription {
            return DeviceSymbol.name(for: previewDeviceDescription.family)
        }
        #endif
        return DeviceSymbol.current
    }

    func deviceSymbol(_ id: UUID?) -> String {
        guard let id else { return DeviceSymbol.generic }
        if id == deviceID { return localDeviceSymbol }
        return DeviceSymbol.name(for: files.board.uniqueProfile(id)?.description?.family)
    }

    var serverDeviceSymbol: String {
        if let host = files.board.host { return deviceSymbol(host) }
        return isLocalMode ? localDeviceSymbol : DeviceSymbol.generic
    }
}
