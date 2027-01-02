import AidesCore
import Foundation

/// A derived display value from a successful foreground read in this Area.
/// No raw reply, task ID, approval, link, query history or provider rows
/// survive. Both the view and the widget must independently allow display.
@MainActor
struct NativeWidgetReport {
    enum Aggregate {
        case overdue(StripeTileReport)
        case week(XeroTileWeek)
        case trend(SentryTileTrend)
        case analytics(AnalyticsTileReport)
        case stock(Date, matches: Int, partial: Bool)

        var fetched: Date {
            switch self {
            case .overdue(let v): v.fetched
            case .week(let v): v.fetched
            case .trend(let v): v.fetched
            case .analytics(let v): v.fetched
            case .stock(let date, _, _): date
            }
        }
    }

    let id = UUID()
    let host: ComponentUpdateHost
    let view: ComponentJSON
    let grant: Grant
    let deadline: Date
    let value: Aggregate

    enum Grant: Equatable {
        case xero(XeroTileAccess)
        case stripe(StripeTileAccess)
        case analytics(AnalyticsTileAccess)
        case sentry(SentryTileFocus)
        case shop(ShopTileAccess)

        var lease: ServiceWidgetLease {
            switch self {
            case .xero(let g): g.lease
            case .stripe(let g): g.lease
            case .analytics(let g): g.lease
            case .sentry(let g): g.lease
            case .shop(let g): g.lease
            }
        }

        @MainActor
        func validate(_ page: ComponentPage) throws {
            guard page.content["presentationVersion"] == .number(4) else { throw ComponentPage.Invalid.unsupported }
            switch self {
            case .xero: try XeroTileWeek.validate(page)
            case .stripe: try StripeTileReport.validate(page)
            case .analytics(let g): try g.validate(page)
            case .sentry: try SentryTileTrend.validate(page)
            case .shop(let g): try g.filter.validate(page)
            }
        }
    }

    static func authority(_ client: ComponentClient, host: ComponentUpdateHost, view: ComponentJSON,
                          widget: ComponentJSON) -> Grant? {
        let name = view.text("entry")
        guard let workspace = host.workspace, client.catalog?["workspaceID"] == .string(workspace.uuidString),
              client.project == nil, client.chatProject == nil,
              view.text("kind") == "view", view.items("projects").isEmpty, client.pages("view").contains(view),
              view["connector"] == widget["connector"], view["installation"] == widget["installation"],
              view["area"] == widget["area"], client.widgetValues.access(widget.fieldID) != nil,
              ExternalReportWidget.destination(widget, target: name, client: client) == view.fieldID else { return nil }
        let device = host.device, connection = host.connection
        switch name {
        case "xero":
            return XeroTileAccess(client, widget: widget, device: device, connection: connection,
                                  online: true, active: true, visible: true).map(Grant.xero)
        case "stripe":
            return StripeTileAccess(client, widget: widget, device: device, connection: connection,
                                    online: true, active: true, visible: true).map(Grant.stripe)
        case "ga4", "searchconsole":
            return AnalyticsTileAccess(client, widget: widget, device: device, connection: connection,
                                       online: true, active: true, visible: true).map(Grant.analytics)
        case "sentry":
            return SentryTileFocus(client, widget: widget, device: device, connection: connection,
                                   online: true, active: true, visible: true).map(Grant.sentry)
        case "shopify":
            return ShopTileAccess(client, widget: widget, device: device, connection: connection,
                                  online: true, active: true, visible: true).map(Grant.shop)
        default: return nil
        }
    }

    init?(host: ComponentUpdateHost, view: ComponentJSON, grant: Grant, input: ComponentJSON,
          data: ComponentJSON, until: Date, now: Date = .now) {
        let sample: Aggregate
        guard let resource = input["resource"]?.stringValue else { return nil }
        switch grant {
        case .xero(let g):
            guard g.tenant == resource, let week = XeroTileWeek(data) else { return nil }
            sample = .week(week)
        case .stripe(let g):
            // The typed report independently checks the full rolling 30 UTC days.
            guard g.resource == resource, input.text("currency").isEmpty,
                  let report = StripeTileReport(data) else { return nil }
            sample = .overdue(report)
        case .analytics(let g):
            var expected = ComponentJSON.object(["resource": .string(g.resource), "days": .number(Double(g.days))])
            if g.source == "ga4" {
                expected = expected.updating("traffic", .string("organic")).updating("page", .number(1))
            }
            guard input == expected, resource.utf8.elementsEqual(g.resource.utf8),
                  let report = AnalyticsTileReport(data, source: g.source, resource: g.resource, days: g.days)
            else { return nil }
            sample = .analytics(report)
        case .sentry(let g):
            guard g.access.resource == resource, let trend = SentryTileTrend(data, resource: resource) else { return nil }
            switch trend.outcome {
            case .counts, .partial, .empty: sample = .trend(trend)
            default: return nil
            }
        case .shop(let g):
            guard resource == g.filter.shop, input["page"]?.intValue == 1,
                  input.text("location") == g.filter.location, input["threshold"]?.intValue == g.filter.threshold,
                  let stock = ShopTileStock(data, filter: g.filter) else { return nil }
            sample = .stock(stock.asOf, matches: stock.variants.count,
                            partial: stock.hasMore || stock.untracked > 0 || stock.unknown > 0)
        }
        let expiry = min(until, grant.lease.deadline(started: sample.fetched))
        guard sample.fetched <= now, now < expiry else { return nil }
        self.host = host
        self.view = view
        self.grant = grant
        deadline = expiry
        value = sample
    }

    func current(_ client: ComponentClient, widget: ComponentJSON, host: ComponentUpdateHost?, now: Date = .now) -> Bool {
        host == self.host && now >= value.fetched && now < deadline &&
        Self.authority(client, host: self.host, view: view, widget: widget) == grant
    }
}

extension ComponentClient {
    /// Called only by a native renderer after its own checks, never from
    /// transport, review history, a combined report or an automatic refresh.
    func publishReport(view: ComponentJSON, input: ComponentJSON, data: ComponentJSON, until: Date) {
        guard let host = mediaHost?(), !Task.isCancelled else { return }
        for widget in pages("widget") where widget["connector"] == view["connector"] {
            guard let grant = NativeWidgetReport.authority(self, host: host, view: view, widget: widget),
                  let value = NativeWidgetReport(host: host, view: view, grant: grant, input: input,
                                                 data: data, until: until) else { continue }
            widgetValues.publish(value, for: widget.fieldID)
        }
    }
}
