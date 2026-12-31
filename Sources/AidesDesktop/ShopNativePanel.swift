import AidesCore
import SwiftUI

/// Rendering and changing a filter are local. Only the buttons submit reads.
struct ShopNativePanel: View {
    let access: ShopNativeAccess
    let selection: ShopNativeSelection?
    let fields: ComponentJSON
    let language: AppLanguage
    let perform: (ShopNativeRead) -> Void

    @ViewState private var days = "60"
    @ViewState private var proposedLimit: String?
    @ViewState private var selected = ""

    private var widget: Bool {
        fields.text("resource") == access.shop && ShopNativeRead.validID(fields.text("location"))
    }

    private var limit: String { proposedLimit ?? (widget ? fields.text("threshold") : "5") }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:access.shop).desktopUIFont(.headline)
            Text(verbatim:access.accountLabel).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .help(access.accountID)
            ViewThatFits(in:.horizontal) {
                HStack { catalog }.fixedSize()
                VStack(alignment:.leading) { catalog }
            }
            if access.allowed.contains("orders") {
                DisclosureGroup(L10n.lookup("shop.recentOrders", language: language)) {
                    VStack(alignment:.leading) {
                        Text(L10n.lookup("shop.daysHint", language: language))
                        TextField(L10n.lookup("shop.days", language: language),text:$days)
                            .desktopInput().accessibilityIdentifier("shop-days")
                        if let read = ShopNativeRead.first("orders",shop:access.shop,days:days) {
                            send(read,L10n.lookup("shop.readOrders", language: language))
                        } else { Text(L10n.lookup("shop.invalidDays", language: language)) }
                    }
                }
            } else {
                Text(L10n.lookup("shop.orderAccess", language: language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if widget && selection == nil && access.allowed.contains("low") {
                Text(verbatim: L10n.text("Widget location #\(fields.text("location"))", id: "shop.widgetLocation", language: language))
                threshold(fields.text("location"))
            }
            if let selection {
                Divider()
                summary(selection)
                if selection.ready {
                    pagination(selection)
                    if selection.read.name == "low" { threshold(selection.read.input.text("location")) }
                    if selection.read.name != "orders" && !selection.rows.isEmpty { navigate(selection) }
                } else {
                    send(selection.read,L10n.lookup("shop.retryPage", language: language))
                }
            }
        }
        .onChange(of:selection?.result) { selected = "" }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
    }

    @ViewBuilder private var catalog: some View {
        ForEach(["products","inventory","locations"],id:\.self) { key in
            if access.allowed.contains(key), let read = ShopNativeRead.first(key,shop:access.shop) {
                send(read,title(key))
            }
        }
    }

    private func title(_ key: String) -> String {
        switch key {
        case "products": L10n.lookup("shop.products", language: language)
        case "variants": L10n.lookup("shop.variants", language: language)
        case "inventory": L10n.lookup("shop.inventory", language: language)
        case "locations": L10n.lookup("shop.locations", language: language)
        case "levels": L10n.lookup("shop.stockByLocation", language: language)
        case "low": L10n.lookup("shop.lowStock", language: language)
        default: L10n.lookup("shop.orders", language: language)
        }
    }

    private func send(_ read: ShopNativeRead, _ text: String) -> some View {
        Button(text) { selected = ""; perform(read) }
            .accessibilityIdentifier("shop-" + read.name + "-" + String(read.page))
    }

    @ViewBuilder private func threshold(_ location: String) -> some View {
        Text(L10n.lookup("shop.unitsBelow", language: language))
        TextField(L10n.lookup("shop.threshold", language: language),text:Binding(get:{ limit },set:{ proposedLimit = $0 }))
            .desktopInput().accessibilityIdentifier("shop-threshold")
        if let read = ShopNativeRead.low(shop:access.shop,location:location,threshold:limit) {
            send(read,L10n.lookup("shop.checkLowStock", language: language))
        } else {
            Text(L10n.lookup("shop.invalidThreshold", language: language))
        }
    }

    // Format numeric quantities only. Product, item and location IDs stay opaque.
    private func quantity(_ value: ComponentJSON?, fallback: String = "—") -> String {
        value?.intValue?.formatted(.number.locale(L10n.locale)) ?? value?.printable ?? fallback
    }

    private func utc(_ value: String) -> String {
        guard let date = try? Date(value,strategy:.iso8601) else { return value }
        var style = Date.FormatStyle.dateTime.year().month().day().hour().minute().second()
        style.locale = L10n.locale
        style.timeZone = .gmt
        return date.formatted(style)
    }

    @ViewBuilder private func summary(_ selection: ShopNativeSelection) -> some View {
        let result = selection.result, input = selection.read.input, key = selection.read.name
        Text(verbatim:title(key)).desktopUIFont(.headline)
        if key == "orders" {
            if result["from"] != nil, result["to"] != nil {
                let intervalStart = utc(result.text("from")), intervalEnd = utc(result.text("to"))
                Text(verbatim: L10n.text("\(intervalStart) – \(intervalEnd) UTC", id: "shop.utcRange", language: language))
            }
            if selection.rows.contains(where:{ $0["payment"] == nil }) {
                Text(L10n.lookup("shop.unknownPayment", language: language))
            }
        } else {
            if key == "variants" {
                Text(verbatim: L10n.text("Product #\(input.text("product"))", id: "shop.productNumber", language: language))
            }
            if key == "levels" {
                Text(verbatim: L10n.text("Inventory item #\(input.text("item"))", id: "shop.itemNumber", language: language))
                if result["tracked"] == .bool(false) { Text(L10n.lookup("shop.notTracked", language: language)) }
            }
            if key == "low" {
                NativeReportLine {
                    if let warehouse = result["warehouse"]?.stringValue { Text(verbatim: warehouse) }
                    Text(verbatim: L10n.text("Location #\(input.text("location"))", id: "shop.locationNumber", language: language))
                    let threshold = quantity(input["threshold"])
                    Text(verbatim: L10n.text("Available < \(threshold)", id: "shop.unitsBelowValue", language: language))
                }
            }
            if !result.text("asOf").isEmpty {
                Text(verbatim: L10n.text("Checked at \(utc(result.text("asOf"))) UTC", id: "shop.checkedAt", language: language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if selection.ready {
            if result.text("status") == "partial" || selection.read.page == 10 {
                Text(L10n.lookup("shop.partialCoverage", language: language))
                    .foregroundStyle(DesktopWarning())
            }
            if key != "orders" {
                let checked = L10n.text("Checked \(quantity(result["checked"]))", id: "shop.checkedCount", language: language)
                let unknown = L10n.text("Unknown \(quantity(result["unknown"]))", id: "shop.unknownCount", language: language)
                let untracked = L10n.text("Untracked \(quantity(result["untracked"]))", id: "shop.untrackedCount", language: language)
                NativeReportLine {
                    if result["checked"] != nil { Text(verbatim:checked) }
                    if result["unknown"] != nil { Text(verbatim:unknown) }
                    if result["untracked"] != nil { Text(verbatim:untracked) }
                }.desktopUIFont(.callout)
            }
            if selection.rows.isEmpty && result.text("status") != "partial" {
                Text(L10n.lookup("shop.noMatches", language: language))
            }
        } else if result.text("status") == "rateLimited" {
            if let wait = result["retryAfter"]?.intValue {
                Text(L10n.plural("shop.rateLimit.wait", count: wait, language: language))
            } else {
                Text(L10n.lookup("shop.rateLimit.later", language: language))
            }
        } else {
            Text(L10n.lookup("shop.offline", language: language))
        }
    }

    private func pagination(_ selection: ShopNativeSelection) -> some View {
        NativeReportLine {
            let page = selection.read.page
            if let read = selection.turn(to:page-1) { send(read,L10n.lookup("shop.page.previous", language: language)) }
            let pageNumber = page.formatted(.number.locale(L10n.locale))
            Text(verbatim: L10n.text("Page \(pageNumber)", id: "shop.page.number", language: language))
            if let read = selection.turn(to:page+1) { send(read,L10n.lookup("shop.page.next", language: language)) }
            send(selection.read,L10n.lookup("shop.refresh", language: language))
        }
    }

    @ViewBuilder private func navigate(_ selection: ShopNativeSelection) -> some View {
        let key = selection.read.name
        DesktopPicker(title(key == "low" ? "variants" : key), selection: $selected, options: [
            DesktopOption("", L10n.lookup("shop.choose", language: language))
        ] + NativeReportLabel.options(selection.rows))
        .accessibilityIdentifier("shop-select-" + key)
        if let row = selection.rows.first(where:{ $0.fieldID == selected }) {
            if ["variants","inventory","low"].contains(key) {
                Text(verbatim: L10n.text("Inventory item #\(row.text("item"))", id: "shop.itemNumber", language: language))
                if !row.flag("tracked") { Text(L10n.lookup("shop.notTracked", language: language)) }
            }
            if key == "levels" {
                let unknown = L10n.lookup("shop.unknown", language: language)
                let available = quantity(row["available"], fallback: unknown)
                let onHand = quantity(row["onHand"], fallback: unknown)
                NativeReportLine {
                    Text(verbatim: L10n.text("Available \(available)", id: "shop.available", language: language))
                    Text(verbatim: L10n.text("On hand \(onHand)", id: "shop.onHand", language: language))
                }
            }
            if row["active"] == .bool(false) {
                Text(L10n.lookup("shop.inactive", language: language))
            } else if let read = selection.open(row), access.allowed.contains(read.name) {
                if read.name == "low" { threshold(row.fieldID) }
                else { send(read,read.name == "variants" ? L10n.lookup("shop.variants.show", language: language) :
                              L10n.lookup("shop.stockByLocation.show", language: language)) }
            } else {
                Text(L10n.lookup("shop.enableRead", language: language))
            }
        }
    }
}
