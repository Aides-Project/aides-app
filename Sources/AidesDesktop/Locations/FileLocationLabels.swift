import AidesCore
import Foundation

extension FileLocationStatus {
    var locationNotice: String {
        switch self {
        case .available: L10n.text("Available")
        case .offline: L10n.text("Reconnect the selected Mac and open Aides.")
        case .paused: L10n.text("This connection is paused. Resume it in Accounts.")
        case .expired: L10n.text("Access expired. Check the connection and select the location again.")
        case .unavailable: L10n.text("Location unavailable. Check the connection and refresh.")
        case .locked: L10n.text("Unlock the selected Mac to continue.")
        case .denied: L10n.text("Access changed. Review this location in Area Settings.")
        case .partial: L10n.text("Some results are incomplete.")
        case .conflict: L10n.text("The file or folder changed. Check both versions before trying again.")
        case .waiting: L10n.text("Waiting for review")
        case .unknown: L10n.text("Delivery is unconfirmed. Check the destination before retrying.")
        case .empty: L10n.text("No accessible locations. Review the connections in Area Settings.")
        case .failed: L10n.text("Couldn’t complete the file request. Check the selection and try again.")
        }
    }
}

enum LocationText {
    // NSWorkspace reports dispatch, not the state of the document window.
    static func presentationReceipt(_ action: FileLocationAction) -> String? {
        switch action {
        case .reveal: L10n.text("Asked Finder on the selected Mac to show the item.")
        case .open: L10n.text("Requested that the selected Mac open the file.")
        case .grapher: L10n.text("Asked Grapher on the selected Mac to open the file.")
        case .preview: L10n.text("Preview closed on the selected Mac.")
        default: nil
        }
    }

    static var downloadHelp: String {
        L10n.text("Check the selected Mac’s connection, free space and iCloud Drive sign-in. Download large packages in Finder, then refresh.")
    }

    static func issue(_ item: FileLocationItem) -> String? {
        switch item.issue {
        case "signIn","iCloudUnavailable": return L10n.text("Sign in to iCloud and enable iCloud Drive on the selected Mac.")
        case "noSpace": return L10n.text("Free up space on the selected Mac.")
        case "permission": return L10n.text("Check access on the selected Mac and select the source again.")
        case "offline": return L10n.text("Check internet access on the selected Mac.")
        case "retry","download": return downloadHelp
        case "refresh": return L10n.text("Refresh to check the latest revision.")
        default: break
        }
        switch item.status {
        case "cloudOnly","downloading": return downloadHelp
        case "conflict": return FileLocationStatus.conflict.locationNotice
        case "error","unknown": return L10n.text("Check this item in Finder, then refresh.")
        default: return nil
        }
    }

    static func state(_ value: String?) -> String? {
        switch value {
        case nil: nil
        case "local": L10n.text("On the selected Mac")
        case "cloudOnly": L10n.text("Cloud only")
        case "downloading": L10n.text("Downloading")
        case "pendingUpload": L10n.text("Waiting to upload")
        case "synced": L10n.text("Synced to iCloud")
        case "conflict": L10n.text("Version conflict")
        case "error": L10n.text("Sync error")
        default: L10n.text("Sync status unknown")
        }
    }

    static func metadata(_ item: FileLocationItem) -> String {
        let kind = switch item.kind {
        case "package": L10n.text("File package")
        case "folder": L10n.text("Folder")
        case "version": L10n.text("Version")
        default: L10n.text("File")
        }
        let size = item.size.map { Int64($0).formatted(.byteCount(style:.file).locale(L10n.locale)) }
        let description = size.map { kind + " (" + $0 + ")" } ?? kind
        return [description, state(item.status)].compactMap { $0 }.joined(separator:"\n")
    }
}
