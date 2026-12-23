import AidesCore
import AppKit
import SwiftUI

/// The destination Mac may be serving a paired device with no active Aides
/// window. Use a cancellable, non-blocking panel and require an explicit choice.
@MainActor
final class ReminderListPicker: NSObject, SystemReminderPicker, NSWindowDelegate {
    private var panel: NSPanel?
    private var completion: CheckedContinuation<Int, any Error>?

    func choose(_ options: [String]) async throws -> Int {
        guard completion == nil else { throw AppleFailure.busy }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                let content = ReminderListChoice(options: options) { [weak self] index in self?.finish(index) }
                let window = NSPanel(contentViewController: NSHostingController(rootView: content))
                window.styleMask = [.titled, .closable]
                window.isReleasedWhenClosed = false
                window.hidesOnDeactivate = false
                window.title = L10n.lookup("Choose a Reminders list")
                window.delegate = self
                window.center()
                panel = window
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func windowWillClose(_ notification: Notification) { cancel() }
    func cancel() { finish(nil) }

    private func finish(_ index: Int?) {
        guard let continuation = completion else { return }
        completion = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        if let index { continuation.resume(returning: index) }
        else { continuation.resume(throwing: AppleFailure.cancelled) }
    }
}

private struct ReminderListChoice: View {
    let options: [String]
    let finish: (Int?) -> Void
    @State private var selection = -1
    @AppStorage(DesktopTypography.uiKey) private var size = DesktopTypography.defaultUISize

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: L10n.lookup("Only this list will be connected. Reminders handles its notifications."))
                .desktopUIFont(.body).fixedSize(horizontal: false, vertical: true)
            Picker(L10n.lookup("Reminders list"), selection: $selection) {
                Text(verbatim: L10n.lookup("Choose a list…")).tag(-1)
                ForEach(options.indices, id: \.self) { index in
                    Text(verbatim: options[index]).tag(index)
                }
            }
            .desktopUIFont(.body)
            HStack {
                Spacer()
                Button(L10n.lookup("Cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(L10n.lookup("Choose")) { finish(selection) }
                    .keyboardShortcut(.defaultAction).disabled(!options.indices.contains(selection))
            }.desktopUIFont(.body)
        }
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.desktopTypography, DesktopTypography(ui: size))
    }
}
