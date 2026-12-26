import AidesCore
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


@MainActor
private final class CalendarPanel: CalendarSourcePicker {
    private let picker = SourceListPanel()

    func choose(_ options: [String], writeOnly: Bool, expires: Date) async throws -> Int {
        let list = SourceList(title: L10n.lookup("Choose a calendar"), explanation: writeOnly
            ? L10n.lookup("macOS chooses the calendar. Aides can add events but cannot read them back.")
            : L10n.lookup("Only this account and calendar will be available for the selected actions."),
            options: options, confirm: L10n.lookup("Use this calendar"), locked: writeOnly)
        return try await picker.present(list, expires: expires)
    }

    func cancel() { picker.cancel() }
}
