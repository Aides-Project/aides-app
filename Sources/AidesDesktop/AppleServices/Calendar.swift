import AidesCore
import AppKit
import Foundation

@MainActor
protocol CalendarSourcePicker: AnyObject {
    func choose(_ options: [String], writeOnly: Bool, expires: Date) async throws -> Int
    func cancel()
}

@MainActor
final class AppleCalendarAdapter: AppleServiceAdapter {
    let profile = "apple.calendar"
    private let provider: any EventCalendarProvider
    private let operations: CalendarOperations
    private let picker: any CalendarSourcePicker

    convenience init() { self.init(provider: CalendarEventKit(), picker: CalendarPanel()) }

    init(provider: any EventCalendarProvider, picker: any CalendarSourcePicker) {
        self.provider = provider
        self.operations = CalendarOperations(provider: provider)
        self.picker = picker
    }

    func disconnect() { picker.cancel() }

    func status() async -> AppleServiceStatus {
        let access = provider.access
        return AppleServiceStatus(profile: profile, access: access,
                                  operations: access == .unavailable ? [] : EventCalendar.operations)
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        let actions = Set(request.actions)
        guard call.profile == profile, call.authorization, call.operation == "selectSource",
              !call.mutation, call.resource.isEmpty, !actions.isEmpty, actions.count == request.actions.count,
              actions.isSubset(of: EventCalendar.operations),
              call.input == .object(["actions": .array(request.actions.map(ComponentJSON.string))]),
              actions.isDisjoint(with: ["update", "delete"]) || !actions.isDisjoint(with: ["get", "list"])
        else { throw AppleFailure.invalid }

        try await request.check()
        let addOnly = actions == ["create"]
        if provider.access == .notDetermined || (provider.access == .writeOnly && !addOnly) {
            try await provider.authorize(writeOnly: addOnly)
            try await request.check()
        }
        let access = provider.access
        let virtual = access == .writeOnly && addOnly
        guard access == .authorized || virtual else { throw AppleFailure.unauthorized }
        let writing = !actions.isDisjoint(with: ["create", "update", "delete"])
        let sources = try await virtual ? [EventCalendar.virtual] : operations.choices(write: writing)
        try await request.check()
        guard provider.access == access else { throw AppleFailure.revoked }

        func displayLabel(_ source: EventCalendar) -> String {
            if virtual { return L10n.lookup("System calendar · Add only") }
            let suffix = source.writable ? "" : " · " + L10n.lookup("Read only")
            func clean(_ value: String) -> String {
                String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                    .trimmingCharacters(in: .whitespacesAndNewlines).calendarPrefix(92)
            }
            return L10n.lookup("Calendar") + " · " + clean(source.source) + " › " + clean(source.title) + suffix
        }
        let options = sources.map(displayLabel)
        let index = try await picker.choose(options, writeOnly: virtual, expires: request.expires)
        try await request.check()
        guard provider.access == access, sources.indices.contains(index) else { throw AppleFailure.revoked }
        let source = sources[index]
        let label = options[index]
        // A duplicated or truncated name must not authorize the wrong account.
        guard options.filter({ $0 == label }).count == 1 else { throw AppleFailure.conflict }
        if !virtual {
            let refreshed = try await operations.choices(write: writing)
            guard refreshed.contains(source) else { throw AppleFailure.revoked }
            // A new account or a renamed calendar can make a previously
            // distinct label ambiguous while the picker is still open.
            guard refreshed.filter({ displayLabel($0) == label }).count == 1 else { throw AppleFailure.conflict }
            try await request.check()
        }
        guard provider.access == access else { throw AppleFailure.revoked }
        return AppleSourceSelection(resourceID: source.reference(call, actions: actions), label: label)
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        try await operations.execute(request)
    }
}

/// A paired Mac may not have a key window. Present an independent native panel
/// and suspend only this request, never AppKit's event loop.
@MainActor
private final class CalendarPanel: NSObject, CalendarSourcePicker, NSWindowDelegate {
    private var panel: NSPanel?
    private var menu: NSPopUpButton?
    private var reply: CheckedContinuation<Int, any Error>?
    private var timeout: Task<Void, Never>?
    private var requestID: UUID?

    func choose(_ options: [String], writeOnly: Bool, expires: Date) async throws -> Int {
        guard reply == nil, !options.isEmpty else { throw AppleFailure.busy }
        guard expires > .now else { throw AppleFailure.timeout }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                reply = continuation
                requestID = id
                present(options, writeOnly: writeOnly)
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
                    guard !Task.isCancelled, self?.requestID == id else { return }
                    self?.finish(.failure(AppleFailure.timeout))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.requestID == id { self?.cancel() }
            }
        }
    }

    private func present(_ options: [String], writeOnly: Bool) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 446, height: 164),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = L10n.lookup("Choose a calendar")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let message = NSTextField(wrappingLabelWithString: writeOnly
            ? L10n.lookup("macOS chooses the calendar. Aides can add events but cannot read them back.")
            : L10n.lookup("Only this account and calendar will be available for the selected actions."))
        let menu = NSPopUpButton()
        menu.setAccessibilityLabel(panel.title)
        for label in options {
            // addItems(withTitles:) coalesces duplicate titles.
            menu.menu?.addItem(NSMenuItem(title: label, action: nil, keyEquivalent: ""))
        }
        menu.selectItem(at: 0)
        menu.isEnabled = !writeOnly
        let cancel = NSButton(title: L10n.lookup("Cancel"), target: self, action: #selector(dismiss))
        cancel.keyEquivalent = "\u{1b}"
        let confirm = NSButton(title: L10n.lookup("Use this calendar"), target: self, action: #selector(accept))
        confirm.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, confirm])
        buttons.orientation = .horizontal
        let layout = NSStackView(views: [message, menu, buttons])
        layout.orientation = .vertical
        layout.alignment = .trailing
        layout.spacing = 14
        layout.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(layout)
        menu.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        message.preferredMaxLayoutWidth = 406
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            menu.widthAnchor.constraint(equalTo: layout.widthAnchor),
            message.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
        self.menu = menu
        self.panel = panel
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func accept() {
        guard let menu, menu.indexOfSelectedItem >= 0 else { return }
        finish(.success(menu.indexOfSelectedItem))
    }
    @objc private func dismiss() { cancel() }
    func windowWillClose(_ notification: Notification) { cancel() }
    func cancel() { finish(.failure(AppleFailure.cancelled)) }

    private func finish(_ result: Result<Int, any Error>) {
        guard let reply else { return }
        self.reply = nil
        requestID = nil
        timeout?.cancel()
        timeout = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        menu = nil
        reply.resume(with: result)
    }
}
