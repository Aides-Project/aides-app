import AidesCore
import AppKit
import PDFKit
import QuickLookUI

/// Only navigation in the current document is supported. In particular a
/// PDF action cannot open a URL, launch an app, print, or follow another file.
private final class DevicePreviewPDF: PDFView {
    override func perform(_ action: PDFAction) {
        if action is PDFActionGoTo { super.perform(action) }
    }
}

private final class DocumentPanel: NSPanel {
    let request = UUID()
    override func cancelOperation(_ sender: Any?) { close() }
}

@MainActor
final class DevicePreviewPanel: NSObject, NSWindowDelegate, PDFViewDelegate {
    // NSWorkspace's default link handler is outside a preview grant.
    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}

    var display: (NSPanel) -> Bool = { panel in
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        return panel.isVisible
    }

    private(set) var window: NSPanel?
    private var resource: UUID?
    private var interrupted = false
    private var copy: DevicePreviewCopy?
    private var cleanupFailed = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(revoked(_:)),
                                               name: AppleFileRoots.didRevoke, object: nil)
    }

    @objc private func revoked(_ event: Notification) {
        if let resource, event.object as? UUID == resource { dismiss() }
    }

    func dismiss() {
        guard resource != nil else { return }
        interrupted = true
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        (window.contentView as? QLPreviewView)?.close()
        (window.contentView as? PDFView)?.document = nil
        window.contentView = nil
        window.delegate = nil
        self.window = nil
        cleanup()
    }

    private func cleanup() {
        if let copy {
            do { try copy.remove() } catch { cleanupFailed = true }
            self.copy = nil
        }
    }

    @concurrent private static func snapshot(_ source: DevicePresentationFile) async throws -> DevicePreviewCopy {
        try Task.checkCancellation()
        return try DevicePreviewCopy(source)
    }

    /// Retain the live request and its heartbeat throughout display. Never
    /// retain a bookmark URL beyond the invocation or treat a retention
    /// inventory as permission. Allow room for the approval HTTP response.
    func show(_ source: DevicePresentationFile, name: String, grant: UUID, expires: Date,
              check: @MainActor () async throws -> Void) async throws {
        guard resource == nil else { throw AppleFailure.busy }
        resource = grant
        interrupted = false
        cleanupFailed = false
        defer {
            window?.close()
            cleanup()
            resource = nil
        }
        if source.format != .pdf { copy = try await Self.snapshot(source) }
        try await check()
        guard !interrupted else { throw AppleFailure.revoked }
        try Task.checkCancellation()
        guard expires.timeIntervalSinceNow > 5 else { throw AppleFailure.timeout }
        let frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        let panel = DocumentPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.hidesOnDeactivate = false
        panel.title = name
        panel.subtitle = ccText("Quick Look on this Mac closes within 20 seconds", "本机快速查看将在 20 秒内关闭")
        panel.delegate = self
        window = panel
        if let copy {
            guard let view = QLPreviewView(frame: frame, style: .normal) else { throw AppleFailure.unavailable }
            view.autostarts = false
            view.shouldCloseWithWindow = false
            panel.contentView = view
            view.previewItem = copy.url as NSURL
        } else {
            guard let document = PDFDocument(data: source.data), !document.isLocked else { throw AppleFailure.invalid }
            let view = DevicePreviewPDF(frame: frame)
            view.delegate = self
            view.document = document
            view.autoScales = true
            panel.contentView = view
        }
        guard display(panel) else { throw AppleFailure.unavailable }
        // Even a blocked authorization check must not keep a window visible.
        // Tie deadlines and cancellation to this instance, never a later preview.
        let id = panel.request
        let deadline = Task { [weak self] in
            try await Task.sleep(for: .seconds(max(0, min(20, expires.timeIntervalSinceNow - 5))))
            if let window = self?.window as? DocumentPanel, window.request == id { window.close() }
        }
        defer { deadline.cancel() }
        do {
            try await withTaskCancellationHandler {
                var next = ContinuousClock.now
                while window != nil {
                    if ContinuousClock.now >= next {
                        try await check()
                        next = .now.advanced(by: .seconds(1))
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard !interrupted, !cleanupFailed else { throw AppleFailure.partial }
            } onCancel: {
                Task { @MainActor [weak self] in
                    if let window = self?.window as? DocumentPanel, window.request == id { self?.dismiss() }
                }
            }
        } catch {
            // A window was shown. Losing access cannot undo disclosure.
            throw AppleFailure.partial
        }
    }
}
