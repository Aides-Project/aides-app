import AppKit
import SwiftUI

/// Resolve the limit from the presenting window once. A second approval can
/// be presented from inside another sheet (the actual parent in this case).
enum ReviewPanel {
    static func size(available: CGSize, preferred: CGSize) -> CGSize {
        CGSize(width: min(available.width, preferred.width), height: min(available.height, preferred.height))
    }
}

extension View {
    @MainActor func reviewSheetSize(width: CGFloat = 640, height: CGFloat = 570,
                                    presenter: WorkspacePresentation? = nil) -> some View {
        managementSheetSize(ReviewPanel.size(available: ManagementLayout.preferred(presenter?.window ?? NSApp?.keyWindow),
                                            preferred: CGSize(width: width, height: height)))
    }
}

/// Untrusted content must wrap, remain literal and have a separate host label.
struct ReviewField: View {
    let title: String
    let value: String
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                label.frame(width: typography.uiSize * 8, alignment: .leading)
                content.frame(minWidth: typography.uiSize * 14, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                label
                content
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: some View {
        Text(verbatim: title).desktopUIFont(.callout, weight: .medium).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var content: some View {
        Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Close is a local navigation action only in Activity, dashboard and file
/// locations. The other gateways already interpret cancellation as a denial.
enum ReviewCancelEffect {
    case deny, leavePending

    var notice: LocalizedText {
        switch self {
        case .deny: "Cancelling declines this request."
        case .leavePending: "Closing this review leaves the request pending in Activity."
        }
    }
}

/// Synchronous gate before starting a task. The caller still verifies request
/// identity, lifetime and permissions on dispatch and when accepting a result.
struct ReviewSubmission {
    private(set) var submitted = false

    mutating func begin() -> Bool {
        guard !submitted else { return false }
        submitted = true
        return true
    }
}
