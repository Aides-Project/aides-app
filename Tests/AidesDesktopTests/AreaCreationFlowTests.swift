import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaCreationFlowTests {
    @Test func emptyCategoryOffersOnlyAUsefulWayOut() {
        #expect(!AreaIconCatalog.hasMatch(in: .work, search: " 理财 "))
        #expect(AreaIconCatalog.hasMatch(in: .all, search: " 理财 "))
        #expect(AreaIconCatalog.hasMatch(in: .all, search: "Wallet"))
        #expect(!AreaIconCatalog.hasMatch(in: .all, search: "???"))
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func onlyCreationStartsWithTheNameEditorOpen() async throws {
        _ = NSApplication.shared
        let suite = "aides.tests.creation." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        try await DesktopLocalization.$shared.withValue(DesktopLocalization(preferences: preferences)) {
            @MainActor func editableFields(_ view: NSView) -> [NSTextField] {
                if let field = view as? NSTextField, field.isEditable { return [field] }
                return view.subviews.flatMap { editableFields($0) }
            }
            for (name, creating) in [("", true), ("", false), ("现有领域", true), ("Existing", false)] {
                let fields = AreaDetailsFields(name: .constant(name), icon: .constant(.folder), tint: .constant(.blue),
                                               submitting: false, submitName: {}, creating: creating)
                    .frame(width: 410, height: 490).defaultAppStorage(preferences)
                let host = NSHostingView(rootView: fields)
                let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.alphaValue = 0
                panel.ignoresMouseEvents = true
                panel.contentView = host
                panel.orderBack(nil)
                defer { panel.close() }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
                // The icon search is always present. Only a fresh name can add an editor.
                let inputs = editableFields(host)
                if creating && name.isEmpty {
                    try #require(inputs.count == 2)
                    let nameField = try #require(inputs.max { left, right in
                        left.convert(left.bounds, to: nil).midY < right.convert(right.bounds, to: nil).midY
                    })
                    #expect(nameField.currentEditor() != nil)
                } else {
                    #expect(inputs.count == 1)
                }
            }
        }
    }
    #endif
}
