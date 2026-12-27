import AidesCore
import SwiftUI

/// Rendering and changing a filter are local. Only the buttons submit reads.
struct ShopNativePanel: View {
    let access: ShopNativeAccess
    let selection: ShopNativeSelection?
    let fields: ComponentJSON
    let chinese: Bool
    let perform: (ShopNativeRead) -> Void

    @ViewState private var days = "60"
    @ViewState private var proposedLimit: String?
    @ViewState private var selected = ""

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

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
                DisclosureGroup(label("Recent orders","近期订单")) {
                    VStack(alignment:.leading) {
                        Text(label("Days to include (1–60, UTC)","查询天数（1–60 天，UTC）"))
                        TextField(label("Days","天数"),text:$days)
                            .desktopInput().accessibilityIdentifier("shop-days")
                        if let read = ShopNativeRead.first("orders",shop:access.shop,days:days) {
                            send(read,label("Read orders","读取订单"))
                        } else { Text(label("Enter 1 to 60 whole days.","请输入 1 到 60 的整数天数。")) }
                    }
                }
            } else {
                Text(label("Orders need separate access. Check approval and account permissions.",
                           "订单需单独授权。请核实审核状态和账号权限。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if widget && selection == nil && access.allowed.contains("low") {
                Text(verbatim:label("Widget location #","小组件地点 #") + fields.text("location"))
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
                    send(selection.read,label("Retry this page","重试本页"))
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
        case "products": label("Products","商品")
        case "variants": label("Variants","变体")
        case "inventory": label("Inventory items","库存项")
        case "locations": label("Locations","地点")
        case "levels": label("Stock by location","各地点库存")
        case "low": label("Low stock","低库存")
        default: label("Orders","订单")
        }
    }

    private func send(_ read: ShopNativeRead, _ text: String) -> some View {
        Button(text) { selected = ""; perform(read) }
            .accessibilityIdentifier("shop-" + read.name + "-" + String(read.page))
    }

    @ViewBuilder private func threshold(_ location: String) -> some View {
        Text(label("Available units below","可售件数低于"))
        TextField(label("Threshold","阈值"),text:Binding(get:{ limit },set:{ proposedLimit = $0 }))
            .desktopInput().accessibilityIdentifier("shop-threshold")
        if let read = ShopNativeRead.low(shop:access.shop,location:location,threshold:limit) {
            send(read,label("Check low stock here","查询此处低库存"))
        } else {
            Text(label("Enter a whole number from −999999 to 999999.","请输入 −999999 至 999999 的整数。"))
        }
    }

    private func utc(_ value: String) -> String {
        guard let date = try? Date(value,strategy:.iso8601) else { return value }
        var style = Date.FormatStyle.dateTime.year().month().day().hour().minute().second()
        style.locale = Locale(identifier:chinese ? "zh-Hans" : "en")
        style.timeZone = .gmt
        return date.formatted(style)
    }

    @ViewBuilder private func summary(_ selection: ShopNativeSelection) -> some View {
        let result = selection.result, input = selection.read.input, key = selection.read.name
        Text(verbatim:title(key)).desktopUIFont(.headline)
        if key == "orders" {
            if result["from"] != nil, result["to"] != nil {
                Text(verbatim:utc(result.text("from")) + " – " + utc(result.text("to")) + " UTC")
            }
            if selection.rows.contains(where:{ $0["payment"] == nil }) {
                Text(label("A missing payment status is unknown.","缺失的付款状态为未知。"))
            }
        } else {
            if key == "variants" { Text(verbatim:label("Product #","商品 #") + input.text("product")) }
            if key == "levels" {
                Text(verbatim:label("Inventory item #","库存项 #") + input.text("item"))
                if result["tracked"] == .bool(false) { Text(label("Not tracked","未追踪")) }
            }
            if key == "low" {
                NativeReportLine {
                    if let warehouse = result["warehouse"]?.stringValue { Text(verbatim: warehouse) }
                    Text(verbatim:label("Location #","地点 #") + input.text("location"))
                    Text(verbatim:label("Available < ","可售 < ") + (input["threshold"]?.printable ?? "—"))
                }
            }
            if !result.text("asOf").isEmpty {
                Text(verbatim:label("Checked at ","查询时间 ") + utc(result.text("asOf")) + " UTC")
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
        if selection.ready {
            if result.text("status") == "partial" || selection.read.page == 10 {
                Text(label("Partial coverage. Up to 10 pages of 25 records.","结果不完整。最多 10 页，每页最多 25 项。"))
                    .foregroundStyle(DesktopWarning())
            }
            if key != "orders" {
                let checked = label("Checked ","已查 ") + (result["checked"]?.printable ?? "—")
                let unknown = label("Unknown ","未知 ") + (result["unknown"]?.printable ?? "—")
                let untracked = label("Untracked ","未追踪 ") + (result["untracked"]?.printable ?? "—")
                NativeReportLine {
                    if result["checked"] != nil { Text(verbatim:checked) }
                    if result["unknown"] != nil { Text(verbatim:unknown) }
                    if result["untracked"] != nil { Text(verbatim:untracked) }
                }.desktopUIFont(.callout)
            }
            if selection.rows.isEmpty && result.text("status") != "partial" {
                Text(label("No matches on this page. Missing counts are unknown.","本页无匹配项。缺失数量为未知。"))
            }
        } else if result.text("status") == "rateLimited" {
            if let wait = result["retryAfter"]?.intValue {
                Text(label("Rate limited. Try again after \(wait) seconds.", "已限流，请在 \(wait) 秒后重试。"))
            } else {
                Text(label("Rate limited. Try again later.", "已限流，请稍后重试。"))
            }
        } else {
            Text(label("Offline. Reconnect before retrying.","离线。请重新连接后再试。"))
        }
    }

    private func pagination(_ selection: ShopNativeSelection) -> some View {
        NativeReportLine {
            let page = selection.read.page
            if let read = selection.turn(to:page-1) { send(read,label("Previous","上一页")) }
            Text(verbatim:label("Page ","第 ") + String(page) + label(""," 页"))
            if let read = selection.turn(to:page+1) { send(read,label("Next","下一页")) }
            send(selection.read,label("Refresh","刷新"))
        }
    }

    @ViewBuilder private func navigate(_ selection: ShopNativeSelection) -> some View {
        let key = selection.read.name
        DesktopPicker(title(key == "low" ? "variants" : key), selection: $selected, options: [
            DesktopOption("", label("Choose…","请选择…"))
        ] + NativeReportLabel.options(selection.rows))
        .accessibilityIdentifier("shop-select-" + key)
        if let row = selection.rows.first(where:{ $0.fieldID == selected }) {
            if ["variants","inventory","low"].contains(key) {
                Text(verbatim:label("Inventory item #","库存项 #") + row.text("item"))
                if !row.flag("tracked") { Text(label("Not tracked","未追踪")) }
            }
            if key == "levels" {
                let unknown = label("Unknown","未知")
                let available = label("Available ","可售 ") + (row["available"]?.printable ?? unknown)
                let onHand = label("On hand ","在手 ") + (row["onHand"]?.printable ?? unknown)
                NativeReportLine {
                    Text(verbatim: available)
                    Text(verbatim: onHand)
                }
            }
            if row["active"] == .bool(false) {
                Text(label("Inactive location or stock level","地点或库存记录已停用"))
            } else if let read = selection.open(row), access.allowed.contains(read.name) {
                if read.name == "low" { threshold(row.fieldID) }
                else { send(read,read.name == "variants" ? label("Show variants","查看变体") :
                              label("Show stock by location","查看各地点库存")) }
            } else {
                Text(label("Enable the next read for this account and area.","请在当前账号和领域中开启下一步所需的读取权限。"))
            }
        }
    }
}
