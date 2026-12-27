import AidesCore
import Foundation
import Observation

@MainActor
protocol ChatCanvasConnection: AnyObject {
    func start() async throws -> CanvasFrame
    func send(id: String, value: ComponentJSON) async throws -> CanvasFrame
    func stop()
}

/// Owned by a visible message, not by either of its two presentation surfaces.
/// Opening a sheet never creates a second run. The session owns the wire
/// sequence, so a dropped/coalesced value consumes no sequence numbers.
@MainActor @Observable
final class ChatCanvasPlayer {
    enum Phase { case preview, starting, running, paused, failed }
    private struct Change {
        let id: String
        let value: ComponentJSON
        let kind: CanvasControl.Kind
    }

    let document: CanvasDocument
    let initialPlan: WeeklyCanvasPlan?
    private(set) var phase = Phase.preview
    private(set) var frame: CanvasFrame
    private(set) var failure: ChatCanvasSessionError?
    private(set) var rejectedInput = false
    private(set) var generation = UUID()
    private(set) var revision = UUID()
    private var pending = [Change]()
    private var inFlight: Change?
    private let canRead: () -> Bool
    private let connect: () -> any ChatCanvasConnection
    private let release: () -> Void
    @ObservationIgnored private var connection: (any ChatCanvasConnection)?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    init(document: CanvasDocument, canRead: @escaping () -> Bool,
         connect: @escaping () -> any ChatCanvasConnection, release: @escaping () -> Void) {
        self.document = document
        initialPlan = WeeklyCanvasPlan(document: document)
        self.canRead = canRead
        self.connect = connect
        self.release = release
        frame = Self.preview(document)
    }

    private static func preview(_ document: CanvasDocument) -> CanvasFrame {
        CanvasFrame(state: document.savedState ?? document.work.initialState,
                    drawing: document.work.drawing, scene: document.work.scene)
    }

    var active: Bool { phase == .running || phase == .paused }
    var settled: Bool { phase != .starting && pending.isEmpty && inFlight == nil }

    /// Give a dragged control immediate feedback without changing the verified
    /// state used for persistence, exports, computations or future requests.
    var displayState: ComponentJSON {
        guard !settled, var values = frame.state.objectValue else { return frame.state }
        if let change = inFlight, change.kind != .button { values[change.id] = change.value }
        for change in pending where change.kind != .button { values[change.id] = change.value }
        return .object(values)
    }

    /// Only a direct user gesture may start (or restart) a work.
    func start() {
        guard canRead() else { stop(); return }
        stop()
        let client = connect()
        connection = client
        phase = .starting
        run(client, change: nil)
    }

    /// Reapply the user's unsaved choices only after they explicitly start
    /// interacting again. Even restored values go through host event checks.
    func startWeekly(restoring plan: WeeklyCanvasPlan?) {
        guard let initialPlan else { return }
        start()
        guard phase == .starting, let plan else { return }
        for control in document.work.controls {
            guard let value = plan.state[control.id], value != initialPlan.state[control.id] else { continue }
            pending.append(Change(id: control.id, value: value, kind: .slider))
        }
    }

    /// Optimistic display is local to the sliders. Only an acknowledged
    /// and independently recomputed result can update the report or export.
    var displayedGoals: WeeklyCanvasPlan? {
        guard initialPlan != nil else { return nil }
        let state = displayState
        guard let day = state["weekday"]?.intValue, let sat = state["saturday"]?.intValue,
              let sun = state["sunday"]?.intValue else { return nil }
        return WeeklyCanvasPlan(weekday: day, saturday: sat, sunday: sun)
    }

    func pause() {
        guard phase == .running else { return }
        phase = .paused
    }

    func resume() {
        guard canRead() else { stop(); return }
        guard phase == .paused else { return }
        phase = .running
        drain()
    }

    func send(id: String, value: ComponentJSON) {
        guard canRead() else { stop(); return }
        guard phase == .running else { return }
        let work = document.work
        guard let control = work.controls.first(where: { $0.id == id }),
              (try? work.validate(event: CanvasEvent(id: id, value: value, sequence: 1), after: 0)) != nil else {
            rejectedInput = true
            return
        }
        let change = Change(id: id, value: value, kind: control.kind)
        // Never collapse across another control or a click. The last slider
        // sample survives even on a slow paired connection.
        if control.kind == .slider, pending.last?.id == id {
            pending[pending.count - 1] = change
        } else if pending.count < CanvasLimits.controlCount {
            pending.append(change)
        } else {
            rejectedInput = true
            return
        }
        rejectedInput = false
        drain()
    }

    private func drain() {
        guard phase == .running, let connection, request == nil, !pending.isEmpty else { return }
        run(connection, change: pending.removeFirst())
    }

    private func run(_ client: any ChatCanvasConnection, change: Change?) {
        inFlight = change
        expiry?.cancel()
        let token = generation
        request = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard self?.canRead() == true else { throw CancellationError() }
                let result: CanvasFrame
                if let change {
                    result = try await client.send(id: change.id, value: change.value)
                } else {
                    result = try await client.start()
                }
                guard let self, generation == token else { return }
                guard canRead(), !Task.isCancelled else { stop(); return }
                if initialPlan != nil {
                    var expected = frame.state.objectValue ?? [:]
                    if let change { expected[change.id] = change.value }
                    guard let plan = WeeklyCanvasPlan(state: result.state),
                          plan.state["weekday"] == expected["weekday"],
                          plan.state["saturday"] == expected["saturday"],
                          plan.state["sunday"] == expected["sunday"] else {
                        throw ChatCanvasSessionError.unavailable
                    }
                }
                // Only the host session can supply a validated frame.
                frame = CanvasFrame(state: result.state, drawing: result.drawing ?? frame.drawing,
                                    scene: result.scene ?? frame.scene)
                revision = UUID()
                if phase == .starting { phase = .running }
                inFlight = nil
                request = nil
                armExpiry()
                drain()
            } catch {
                guard let self, generation == token else { return }
                stop()
                if canRead(), !(error is CancellationError) {
                    failure = error as? ChatCanvasSessionError
                    phase = .failed
                }
            }
        }
    }

    private func armExpiry() {
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    func stop() {
        generation = UUID()
        revision = UUID()
        request?.cancel()
        request = nil
        expiry?.cancel()
        expiry = nil
        connection?.stop()
        connection = nil
        release()
        pending = []
        inFlight = nil
        rejectedInput = false
        phase = .preview
        failure = nil
        frame = Self.preview(document)
    }
}
