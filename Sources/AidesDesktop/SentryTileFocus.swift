import AidesCore
import Foundation
import Observation

struct SentryTileFocus: Equatable {
    let lease: ServiceWidgetLease
    let access: SentryNativeAccess

    @MainActor static func applies(_ item: ComponentJSON, client: ComponentClient) -> Bool {
        guard item.text("kind") == "widget" else { return false }
        // Even an invalid binding must not fall through to automatic reads.
        return client.installations.contains {
            $0["id"] == item["installation"] && $0["manifest"]?.fieldID == "sentry"
        } || client.bindings.contains { $0["id"] == item["connector"] && $0.text("entry") == "sentry" }
    }

    @MainActor init?(_ client: ComponentClient, widget: ComponentJSON, device: UUID?, connection: Int,
                     online: Bool, active: Bool, visible: Bool) {
        guard widget.text("kind") == "widget", let current = try? client.visibleWidget(matching:widget),
              let access = SentryNativeAccess(client,binding:current), access.allowed.contains("trend"),
              current["configuration"] == .object(["resource":.string(access.resource)]),
              let item = client.members.first(where:{ $0["id"] == current["installation"] }),
              item["manifest"]?.items("widgets").first(where:{ $0.fieldID == "sentry" })?.strings("requires") ==
                ["connector:sentry"],
              let lease = ServiceWidgetLease(client,binding:current,online:online,active:active,
                                             visible:visible,device:device,connection:connection),
              lease.kind == .service, lease.permits("trend",input:.object([
                "resource":.string(access.resource),"days":.string("7")
              ])) else { return nil }
        self.lease = lease
        self.access = access
    }

    /// The destination has its own grant and a fixed rolling seven-day form.
    /// No sample or navigation payload needs to outlive the widget.
    @MainActor func canOpen(_ client: ComponentClient, widget: ComponentJSON) -> Bool {
        guard lease.matches(client,widget:widget), let source = try? client.visibleWidget(matching:widget),
              SentryNativeAccess(client,binding:source) == access,
              let target = client.pageDestination("sentry",from:source),
              let view = client.pages("view").first(where:{ $0.fieldID == target }),
              view["configuration"] == source["configuration"], view["connectorVersion"] == source["connectorVersion"],
              let destination = SentryNativeAccess(client,binding:view), destination.allowed.contains("trend"),
              destination.connector == access.connector, destination.account == access.account,
              destination.resource == access.resource else { return false }
        return true
    }
}

@MainActor @Observable
final class SentryTileSession {
    enum State: Equatable {
        case loading, received(SentryTileTrend), failure(String)

        var limited: Bool {
            if case .received(let trend) = self, case .rateLimited = trend.outcome { return true }
            return false
        }
    }

    private var reading: UUID?
    private var grant: SentryTileFocus?
    private var state: State?
    private(set) var deadline: Date?

    func clear() {
        reading = nil
        grant = nil
        state = nil
        deadline = nil
    }

    func result(for current: SentryTileFocus?, now: Date = .now) -> State? {
        guard let current, grant == current, let deadline, deadline > now else { return nil }
        return state
    }

    func read(_ client: ComponentClient, widget: ComponentJSON, current: () -> SentryTileFocus?) async {
        if result(for:current())?.limited == true { return }
        clear()
        guard !Task.isCancelled, let expected = current(), expected.lease.matches(client,widget:widget) else { return }
        let token = UUID()
        reading = token
        grant = expected
        deadline = expected.lease.deadline(started:.now)
        state = .loading

        // Use the same gateway, cancellation and narrow template checks as
        // other service cards. Retain only a typed projection after the read.
        let request = ServiceWidgetSession()
        defer { request.clear() }
        await request.load(client,binding:widget,validate:SentryTileTrend.validate,acceptsRateLimit:{ data in
            guard let trend = SentryTileTrend(data,resource:expected.access.resource),
                  case .rateLimited = trend.outcome else { return false }
            return true
        },scope:{
            reading == token && current() == expected ? expected.lease : nil
        })
        guard reading == token else { return }
        guard !Task.isCancelled, current() == expected, request.current(expected.lease),
              result(for:expected) != nil else { clear(); return }
        if let failure = request.failure ?? request.snapshot?.failures.first {
            state = .failure(failure)
        } else if let sample = request.snapshot, sample.failures.isEmpty, sample.fields == widget["configuration"],
                  let data = sample.data["trend"], let trend = SentryTileTrend(data,resource:expected.access.resource) {
            // The host also enforces its own per-generation backoff. Expiring
            // a rate notice only enables a new manual check, never a retry.
            let lifetime: Int
            if case .rateLimited(let seconds) = trend.outcome { lifetime = seconds } else { lifetime = 300 }
            deadline = min(deadline ?? .now, Date.now.addingTimeInterval(Double(lifetime)))
            state = .received(trend)
        } else {
            state = .failure(ExternalServiceState.unavailable.message)
        }
    }
}
