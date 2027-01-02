import AidesCore
import Foundation
import Observation

/// Lifetime is one Area client. A placement is not a data source: all sizes
/// observe the same binding and only that binding's published dependencies.
@MainActor @Observable final class WidgetProjections {
    typealias Source = ComponentPublication.Source
    private struct Version {
        let source: Source
        let access: UUID
        let value: UUID
    }

    private var versions = [String: Version]()
    private(set) var publication: ComponentPublication?
    // Forecasts stay on the device and in the Area client of the reader.
    private(set) var reports = [String: NativeWidgetReport]()
    @ObservationIgnored private var expirations = [String: Task<Void, Never>]()

    func publish(_ report: NativeWidgetReport, for id: String) {
        let deadline = report.deadline, key = report.id
        guard deadline > .now, versions[id] != nil,
              reports[id].map({ $0.value.fetched <= report.value.fetched }) ?? true else { return }
        clearReport(id)
        reports[id] = report
        expirations[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
            catch { return }
            if self?.reports[id]?.id == key { self?.clearReport(id) }
        }
    }

    private func clearReport(_ id: String) {
        expirations.removeValue(forKey: id)?.cancel()
        reports[id] = nil
    }

    private var forecasts = [String: WeatherProjection]()
    @ObservationIgnored private var jobs = [Key: Job]()
    @ObservationIgnored private var retained = [Key: ComponentJSON]()
    @ObservationIgnored private var readers = [String: Set<UUID>]()
    @ObservationIgnored private var days = [String: Day]()
    @ObservationIgnored private var boundary: Task<Void, Never>?

    private struct Day: Equatable {
        let zone: String
        let date: Date
        let end: Date?
        init(now: Date = .now, timeZone: TimeZone = .current) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            zone = timeZone.identifier
            date = calendar.startOfDay(for: now)
            end = calendar.dateInterval(of: .day, for: now)?.end
        }
    }

    func access(_ id: String) -> UUID? { versions[id]?.access }
    func value(_ id: String) -> UUID? { versions[id]?.value }

    func publish(_ next: ComponentPublication?) {
        guard next != publication else { return }
        publication = next
        var changes = versions
        for id in versions.keys where next?.sources[id] == nil {
            discard(id)
            forecasts[id] = nil
            clearReport(id)
            changes[id] = nil
            days[id] = nil
        }
        for (id, source) in next?.sources ?? [:] {
            let prior = versions[id]
            guard prior?.source != source else { continue }
            discard(id)
            days[id] = source.calendar ? Day(timeZone: source.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current) : nil
            let sameGrant = prior?.source.access == source.access
            clearReport(id)
            if !sameGrant { forecasts[id] = nil }
            changes[id] = Version(source: source, access: sameGrant ? prior?.access ?? UUID() : UUID(), value: UUID())
        }
        versions = changes
        scheduleBoundary()
    }

    // The host uses the connector time zone when set. A system day-change
    // notification only covers local midnight, so arm one calendar boundary
    // for the earliest visible override. No version probe or refresh interval.
    private func scheduleBoundary() {
        boundary?.cancel()
        boundary = nil
        guard let next = days.compactMap({ id, day in
            readers[id] != nil && versions[id]?.source.timeZone != nil ? day.end : nil
        }).min() else { return }
        boundary = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
            self?.calendarChanged()
        }
    }

    func calendarChanged(now: Date = .now, zone: TimeZone = .current) {
        for (id, old) in versions where old.source.calendar {
            let next = Day(now: now, timeZone: old.source.timeZone.flatMap(TimeZone.init(identifier:)) ?? zone)
            guard days[id] != next else { continue }
            days[id] = next
            discard(id)
            versions[id] = Version(source: old.source, access: old.access, value: UUID())
        }
        scheduleBoundary()
    }

    func publish(_ report: WeatherProjection, from session: WeatherSession, client: ComponentClient,
                 now: Date = .now) {
        guard session.binding.text("kind") == "view", session.binding.items("projects").isEmpty,
              session.epoch == client.epoch, client.pages("view").contains(session.binding),
              report.view == session.binding, report.report.current(at: now) else { return }
        for widget in client.pages("widget") where access(widget.fieldID) != nil &&
            widget["connector"] == session.connector["id"] && widget["connectorVersion"] == session.connector["version"] &&
            widget["area"] == session.binding["area"] && widget["installation"] == session.binding["installation"] &&
            (try? client.visibleWidget(matching: widget)) != nil {
            forecasts[widget.fieldID] = report
        }
    }

    func forecast(_ session: WeatherSession, client: ComponentClient, now: Date = .now) -> WeatherProjection? {
        let widget = session.binding
        guard widget.text("kind") == "widget", access(widget.fieldID) == session.epoch,
              (try? client.visibleWidget(matching: widget)) != nil,
              let result = forecasts[widget.fieldID], result.report.current(at: now),
              client.pages("view").contains(result.view), result.view["connector"] == widget["connector"],
              result.view["connectorVersion"] == widget["connectorVersion"] else { return nil }
        return result
    }

    func observe(_ id: String, reader: UUID, visible: Bool) {
        if visible {
            readers[id, default: []].insert(reader)
            if days[id] != nil { calendarChanged() }
        }
        else if readers[id]?.remove(reader) != nil, readers[id]?.isEmpty == true {
            readers[id] = nil
            discard(id)
            scheduleBoundary()
        }
    }

    private struct Key: Hashable {
        let binding: String
        let request: Data
    }
    private struct Job {
        let attempt: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<ComponentJSON, any Error>]
    }

    private func discard(_ id: String) {
        retained = retained.filter { $0.key.binding != id }
        for (key, job) in jobs where key.binding == id {
            jobs[key] = nil
            job.task.cancel()
            for waiter in job.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }

    /// Only automatic projections participate. Never join a user action,
    /// approval, transient private report or a read from a preceding grant.
    func read(_ id: String, fields: ComponentClient.Payload, action: String,
              fetch: @escaping @MainActor () async throws -> ComponentJSON) async throws -> ComponentJSON {
        try Task.checkCancellation()
        guard let source = versions[id]?.source, source.shareable else { return try await fetch() }
        var query = fields
        query["requestID"] = nil
        query["action"] = .string(action)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let key = Key(binding: id, request: try encoder.encode(query))
        if let result = retained[key] { return result }
        let subscriber = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if jobs[key] != nil {
                    jobs[key]?.waiters[subscriber] = continuation
                    return
                }
                let attempt = UUID()
                let task = Task { @MainActor in
                    let result: Result<ComponentJSON, any Error>
                    do {
                        try Task.checkCancellation()
                        result = .success(try await fetch())
                    } catch { result = .failure(error) }
                    guard let job = jobs[key], job.attempt == attempt else { return }
                    jobs[key] = nil
                    if readers[id] != nil, versions[id]?.source == source, case .success(let value) = result,
                       (action == "page" || value["status"] == .string("ok")) {
                        retained[key] = value
                    }
                    for waiter in job.waiters.values { waiter.resume(with: result) }
                }
                jobs[key] = Job(attempt: attempt, task: task, waiters: [subscriber: continuation])
            }
        } onCancel: {
            Task { @MainActor in
                guard let waiter = self.jobs[key]?.waiters.removeValue(forKey: subscriber) else { return }
                waiter.resume(throwing: CancellationError())
                if self.jobs[key]?.waiters.isEmpty == true { self.jobs.removeValue(forKey: key)?.task.cancel() }
            }
        }
    }
}
