import AidesCore
import Foundation

protocol SystemReminderStore: Actor {
    func access() -> AppleAccess
    func authorize() async throws
    func lists() throws -> [SystemReminderList]
    func fetch(in list: SystemReminderList, matching input: SystemReminderInput) async throws -> [SystemReminderRecord]
    /// Re-resolve the exact list and compare the current version immediately before commit.
    /// A failure after submission must be reported as unknown, never automatically retried.
    func commit(_ change: SystemReminderChange, in list: SystemReminderList) throws -> String
    func readBack(_ nativeID: String, in list: SystemReminderList) throws -> SystemReminderRecord?
}

struct SystemReminderChange: Sendable {
    let before: SystemReminderRecord?
    let after: SystemReminderRecord?
    let operation: String

    init(input: SystemReminderInput, before: SystemReminderRecord?) throws {
        operation = input.call.operation
        self.before = before
        switch operation {
        case "create" where before == nil:
            after = .init(nativeID: "", values: try input.editing(nil))
        case "delete" where before != nil:
            after = nil
        case "update", "complete", "reopen":
            guard var item = before else { throw AppleFailure.conflict }
            if operation == "update" {
                item.values = try input.editing(before)
            } else {
                item.completed = operation == "complete"
            }
            after = item
        default: throw AppleFailure.invalid
        }
    }

    func verify(_ item: SystemReminderRecord?, nativeID: String) throws {
        if let before, before.nativeID != nativeID { throw AppleFailure.unknown }
        guard let after else {
            guard item == nil else { throw AppleFailure.unknown }
            return
        }
        guard let item, item.nativeID == nativeID, item.completed == after.completed,
              item.complex == after.complex, item.values == after.values else { throw AppleFailure.unknown }
    }
}

@MainActor
protocol SystemReminderPicker: AnyObject {
    func choose(_ options: [String]) async throws -> Int
    func cancel()
}

@MainActor
final class AppleRemindersAdapter: AppleServiceAdapter {
    let profile = "apple.reminders"
    private let store: any SystemReminderStore
    private let picker: any SystemReminderPicker
    private let operations = ["list", "get", "create", "update", "complete", "reopen", "delete"]

    init(store: any SystemReminderStore, picker: any SystemReminderPicker) {
        self.store = store
        self.picker = picker
    }

    func disconnect() { picker.cancel() }

    func status() async -> AppleServiceStatus {
        let access = await store.access()
        return .init(profile: profile, access: access, operations: access == .unavailable ? [] : operations)
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, !call.mutation, call.operation == "selectSource",
              !request.actions.isEmpty, request.actions.allSatisfy(operations.contains) else { throw AppleFailure.invalid }
        try await request.check()
        if await store.access() == .notDetermined {
            try await store.authorize()
            try await request.check()
        }
        guard await store.access() == .authorized else { throw AppleFailure.unauthorized }
        let lists = try await store.lists().filter(\.writable)
        guard !lists.isEmpty else { throw AppleFailure.unavailable }
        try await request.check()
        let index = try await picker.choose(lists.map { $0.label(call) })
        try await request.check()
        guard lists.indices.contains(index) else { throw AppleFailure.cancelled }
        let selected = lists[index]
        guard await store.access() == .authorized, try await store.lists().contains(selected) else {
            throw AppleFailure.revoked
        }
        return .init(resourceID: selected.resource(call), label: selected.label(call))
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        try await Self.perform(request, store: store)
    }

    // Keep sorting and projection of a large list off the native UI executor.
    @concurrent private static func perform(_ request: AppleServiceRequest, store: any SystemReminderStore) async throws -> ComponentJSON {
        let call = request.invocation
        let input = try SystemReminderInput(call)
        try await request.check()
        guard await store.access() == .authorized else { throw AppleFailure.unauthorized }
        let matches = try await store.lists().filter { $0.resource(call) == call.resource }
        guard matches.count == 1, let list = matches.first, list.writable else { throw AppleFailure.revoked }
        // No copies in the local dataset, automatic rules or notification center.
        var output: [String: ComponentJSON] = ["source": .string(call.profile), "notificationOwner": .string("system")]
        var before: SystemReminderRecord?
        if call.operation != "create" {
            try await request.check()
            let records = try await store.fetch(in: list, matching: input)
            try await request.check()
            guard await store.access() == .authorized, try await store.lists().contains(list) else {
                throw AppleFailure.revoked
            }
            if call.operation == "list" {
                let status = input.status
                let page = try records.filter { item in
                    try Task.checkCancellation()
                    return (status == "all" || item.completed == (status == "done")) &&
                        (input.search.isEmpty || item.values.title.localizedCaseInsensitiveContains(input.search))
                }.sorted {
                    let lhs = $0.values.due, rhs = $1.values.due
                    return (lhs.date.isEmpty ? 1 : 0, lhs.date, lhs.time, $0.nativeID) <
                           (rhs.date.isEmpty ? 1 : 0, rhs.date, rhs.time, $1.nativeID)
                }.dropFirst(input.offset)
                output["items"] = .array(try page.prefix(input.limit).map { try $0.projection(call, in: list) })
                if page.count > input.limit {
                    guard input.offset + input.limit <= 1_000_000 else { throw AppleFailure.tooLarge }
                    output["next"] = .number(Double(input.offset + input.limit))
                }
                return .object(output)
            }
            let selected = try records.filter { item in
                try Task.checkCancellation()
                return list.handle(call, item.nativeID) == input.id
            }
            guard selected.count == 1, let item = selected.first else { throw AppleFailure.conflict }
            if call.operation == "get" {
                let row = try item.projection(call, in: list)
                output["items"] = .array([row])
                return .object(output)
            }
            try input.verify(item, in: list)
            before = item
        }
        let change = try SystemReminderChange(input: input, before: before)
        try await request.check()
        let nativeID = try await store.commit(change, in: list)
        do {
            try await request.check()
            guard !nativeID.isEmpty else { throw AppleFailure.unknown }
            let item = try await store.readBack(nativeID, in: list)
            try change.verify(item, nativeID: nativeID)
            try await request.check()
            guard await store.access() == .authorized, try await store.lists().contains(list) else {
                throw AppleFailure.revoked
            }
            if let item {
                output["items"] = .array([try item.projection(call, in: list)])
            } else {
                output["id"] = .string(input.id)
                output["deleted"] = .bool(true)
            }
            return .object(output)
        } catch {
            // A submitted write without a trustworthy read-back has unknown outcome.
            throw AppleFailure.unknown
        }
    }
}
