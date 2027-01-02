import AidesCore
import Foundation

/// The caller cannot supply a target, volume or history range. Only the
/// independent selection made when binding the connector can do so.
enum SystemSamplingHost {
    static func matches(_ execution: CJ?) -> Bool {
        execution?["adapter"] == .string("host") && execution?["capability"] == .string("system")
            && execution?["action"] == .string("sample") && execution?["version"]?.intValue == 1
    }

    static func selection(_ settings: CJ, state: ServerState, cloud: Bool = false,
                          target: UUID? = nil) throws -> SystemSelection {
        guard let resources = settings["resources"]?.arrayValue, resources.count == 1,
              let raw = resources.first?.stringValue, let selected = SystemSelection(raw),
              !cloud || selected.cloud, target == nil || target == selected.device,
              state.app.devices.contains(where:{ $0.id == selected.device }),
              let targetProfile = state.devices?.uniqueProfile(selected.device),
              targetProfile.samplingID == selected.grant else { throw ComponentAdapterError.denied }
        guard targetProfile.online else { throw ComponentAdapterError.unavailable }
        return selected
    }

    private static let sampler = SystemSampler()
    private static let history = SystemTrends()

    #if DEBUG
    @TaskLocal static var testSample: SystemSample?
    #endif

    private static func localSample(for selected: SystemSelection) async -> SystemSample {
        #if DEBUG
        if let testSample { return testSample }
        #endif
        return await sampler.read(grant:selected.grant)
    }

    static func execute(_ request: HostRequest) async throws -> CJ {
        guard matches(request.execution), request.profile == nil, request.input == .object([:]),
              request.operation["resources"] == .array([.string("startup")]),
              request.operation["effects"] == .array([.string("read")]),
              ["view","widget","agent"].contains(request.caller),
              request.caller != "agent" || request.localModel == true || request.binding.eligible,
              let target = request.target, let generation = request.binding.generation
        else { throw ComponentAdapterError.denied }
        try await request.check()
        let state = await request.store.snapshot()
        let selected = try selection(request.settings, state:state,
                                     cloud:request.caller == "agent" && request.localModel != true, target:target)
        guard request.selector == selected.selector, let workspace = state.workspaceID,
              let build = state.installed?[request.binding.component]?.generation else {
            throw ComponentAdapterError.denied
        }
        let local = state.devices?.host == target
        let subscription = try WidgetSnapshotKey(request.binding, reader: request.device,
                                                  resource: selected.selector, state: state)
        // A widget is a subscriber. Only a foreground component view can
        // publish a sample to it. Never send a probe to a paired Mac here.
        if request.caller == "widget" {
            let latest = await request.store.snapshot()
            try await request.check()
            guard try WidgetSnapshotKey(request.binding, reader: request.device,
                                        resource: selected.selector, state: latest) == subscription,
                  try selection(request.settings, state: latest, target: target) == selected
            else { throw ComponentAdapterError.denied }
            guard case .system(let frame) = latest.context.widgetSnapshots[subscription],
                  frame.valid(at: .now) else { return .object(["items": .array([])]) }
            return .object(["items": .array([row(frame, local: local)])])
        }
        try await request.check()
        let sample: SystemSample
        if local {
            sample = await localSample(for:selected)
        } else {
            sample = try await SystemSampleRelay.shared.sample(request, selected:selected)
        }
        try await request.check()
        let latest = await request.store.snapshot()
        guard latest.workspaceID == workspace, latest.devices?.host == state.devices?.host,
              latest.app.devices.contains(where: { $0.id == request.device }),
              try selection(request.settings, state:latest, target:target) == selected
        else { throw ComponentAdapterError.denied }
        guard sample.valid(at:.now) else { throw ComponentAdapterError.unavailable }
        let key = SystemTrends.Scope(workspace:workspace, area:request.binding.area,
            epoch:state.componentEpoch(request.binding), installation:request.binding.component,
            build:build, generation:generation, caller:request.device, device:target, grant:selected.grant, local:local)
        if request.caller == "view" {
            try await request.store.update { current in
                guard try WidgetSnapshotKey(request.binding, reader: request.device,
                                             resource: selected.selector, state: current) == subscription,
                      try selection(request.settings, state: current, target: target) == selected
                else { throw ComponentAdapterError.denied }
                current.publishWidget(.system(sample), for: subscription)
            }
            try await request.check()
        }
        let frames = request.caller == "view" ? await history.push(sample, for:key) : [sample]
        return .object(["items":.array(frames.map { row($0, local:local) })])
    }

    private static func row(_ sample: SystemSample, local: Bool) -> CJ {
        var fields: [String:CJ] = [
            "timestamp":.string(sample.timestamp.ISO8601Format()), "device":.string(local ? "host" : "paired"),
            "cpuStatus":.string(sample.cpuStatus.rawValue), "pressure":.string(sample.pressure.rawValue)
        ]
        fields["cpuPercent"] = sample.cpuPercent.map(CJ.int)
        fields["windowMs"] = sample.windowMs.map(CJ.int)
        fields["memoryUsedBytes"] = sample.memoryUsedBytes.map(CJ.int)
        fields["memoryTotalBytes"] = sample.memoryTotalBytes.map(CJ.int)
        fields["volumeUsedBytes"] = sample.volumeUsedBytes.map(CJ.int)
        fields["volumeAvailableBytes"] = sample.volumeAvailableBytes.map(CJ.int)
        return .object(fields)
    }
}

/// Bounded, in-memory, opportunity-driven expiry. No background collection.
private actor SystemTrends {
    struct Scope: Hashable {
        let workspace, area: UUID
        let epoch: UUID?
        let installation: String
        let build, generation, caller, device, grant: UUID
        let local: Bool
    }

    private var rows = [Scope:[SystemSample]]()

    func push(_ frame: SystemSample, for key: Scope) -> [SystemSample] {
        let cutoff = Date.now.addingTimeInterval(-120)
        rows = rows.filter { ($0.value.first?.timestamp ?? .distantPast) > cutoff }
        if rows.count >= 64, rows[key] == nil, let oldest = rows.min(by:{
            ($0.value.first?.timestamp ?? .distantPast) < ($1.value.first?.timestamp ?? .distantPast)
        }) { rows[oldest.key] = nil }
        var frames = rows[key, default:[]].filter { $0.timestamp > cutoff && $0.timestamp != frame.timestamp }
        frames.append(frame)
        frames.sort { $0.timestamp > $1.timestamp }
        let bounded = Array(frames.prefix(12))
        rows[key] = bounded
        return bounded
    }
}
