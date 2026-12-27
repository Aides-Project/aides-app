import AidesCore
import SwiftUI

/// Mounted for one receipt. All picker and filter changes are local until a
/// button is pressed. A newly accepted read resets these unsubmitted values.
struct HubSpotNativePanel: View {
    let access: HubSpotNativeAccess
    let selection: HubSpotNativeSelection?
    let chinese: Bool
    let perform: (HubSpotNativeRead) -> Void

    @ViewState private var picked = ""
    @ViewState private var owner = ""
    @ViewState private var start = ""
    @ViewState private var end = ""

    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:label("Portal ","门户 ") + access.portal).desktopUIFont(.headline)
            Text(verbatim:access.accountLabel)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            ViewThatFits(in:.horizontal) {
                HStack { roots }.fixedSize()
                VStack(alignment:.leading) { roots }
            }
            if !access.allowed.contains("pipelines") {
                note("Enable Pipelines in Area Settings to browse deals.","请在领域设置中允许读取销售管道，再查看商机。")
            }
            if let selection {
                Divider()
                status(selection)
                let name = selection.read.name
                switch name {
                case "pipelines":
                    if !selection.rows.isEmpty { picker(selection,label("Pipeline","销售管道")) }
                    if let read = selection.stages(picked) {
                        if access.allowed.contains("stages") { send(read,label("Choose stage","选择阶段")) }
                        filters(selection,pipeline:picked,stage:"")
                    }
                case "stages":
                    if !selection.rows.isEmpty { picker(selection,label("Stage","阶段")) }
                    filters(selection,pipeline:selection.read.input.text("pipeline"),stage:picked)
                case "deals","followup":
                    if !selection.rows.isEmpty {
                        picker(selection,label("Deal","商机"))
                        if !picked.isEmpty { details(selection,deal:picked) }
                    }
                case "activities","contacts","tasks":
                    details(selection,deal:selection.read.input.text("deal"))
                default: EmptyView()
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
    }

    @ViewBuilder private var roots: some View {
        if let read = HubSpotNativeRead.root("pipelines",portal:access.portal) {
            send(read,label("Load pipelines","读取销售管道"))
        }
        if let read = HubSpotNativeRead.root("due",portal:access.portal) {
            send(read,label("Refresh due count","刷新到期任务数"))
        }
    }

    private func note(_ en: String, _ zh: String) -> some View {
        Text(verbatim:label(en,zh)).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
    }

    @ViewBuilder private func send(_ read: HubSpotNativeRead, _ title: String) -> some View {
        if access.allowed.contains(read.name) {
            Button(title) { perform(read) }
                .accessibilityIdentifier("hubspot-" + read.name + "-" + String(read.page))
        }
    }

    private func picker(_ selection: HubSpotNativeSelection, _ title: String) -> some View {
        DesktopPicker(title, selection: $picked, options: [
            DesktopOption("", selection.read.name == "stages" ? label("All stages","全部阶段") : label("Choose…","请选择…"))
        ] + NativeReportLabel.options(selection.rows))
        .accessibilityIdentifier("hubspot-select-" + selection.read.name)
    }

    private func field(_ title: String, text: Binding<String>, key: String) -> some View {
        TextField(title,text:text).desktopInput()
            .accessibilityLabel(title).accessibilityIdentifier("hubspot-" + key)
    }

    @ViewBuilder private func filters(_ selection: HubSpotNativeSelection, pipeline: String, stage: String) -> some View {
        let validOwner = owner.isEmpty || HubSpotNativeAccess.record(owner)
        if !access.allowed.isDisjoint(with:["deals","followup"]) {
            field(label("Owner ID (optional)","负责人 ID（选填）"),text:$owner,key:"owner")
            if !validOwner { note("Enter a numeric owner ID.","请输入数字形式的负责人 ID。") }
            if access.allowed.contains("deals") {
                note("Expected close date (optional, YYYY-MM-DD in UTC)","预计成交日（选填，按 UTC 填写 YYYY-MM-DD）")
                HStack {
                    field(label("From","开始"),text:$start,key:"start")
                    field(label("Through","结束"),text:$end,key:"end")
                }
                if let read = selection.search("deals",pipeline:pipeline,stage:stage,owner:owner,start:start,end:end) {
                    send(read,label("Show deals","查看商机"))
                } else if validOwner {
                    note("Use two valid dates up to 366 days apart inclusive, or clear both.",
                         "请填写有效的起止日期，含首尾最多 366 天，或将两项都留空。")
                }
            }
            if let read = selection.search("followup",pipeline:pipeline,stage:stage,owner:owner),
               access.allowed.contains("followup") {
                send(read,label("Review follow-up this week","查看本周跟进建议"))
                note("Uses the selected stage and owner, Monday to Sunday UTC. No tasks or messages are sent.",
                     "按所选阶段和负责人查看 UTC 本周一至周日的建议。不会创建任务或发信。")
            }
        } else {
            note("Enable Deals or Follow-up in Area Settings.","请在领域设置中启用商机查询或跟进建议。")
        }
    }

    @ViewBuilder private func details(_ selection: HubSpotNativeSelection, deal: String) -> some View {
        Text(verbatim:label("Deal ","商机 ") + deal).desktopUIFont(.headline)
        ViewThatFits(in:.horizontal) {
            HStack { detailButtons(selection,deal:deal) }.fixedSize()
            VStack(alignment:.leading) { detailButtons(selection,deal:deal) }
        }
        if !access.allowed.isSuperset(of:["contacts","activities","tasks"]) {
            note("Some related records are disabled. Check the account and Area Settings.",
                 "部分关联记录未启用，请检查账号权限和领域设置。")
        }
    }

    @ViewBuilder private func detailButtons(_ selection: HubSpotNativeSelection, deal: String) -> some View {
        if let read = selection.detail("contacts",deal:deal) { send(read,label("Contacts","联系人")) }
        if let read = selection.detail("activities",deal:deal) { send(read,label("Recent activity","最近活动")) }
        if let read = selection.detail("tasks",deal:deal) { send(read,label("Open tasks","待跟进任务")) }
    }

    @ViewBuilder private func status(_ selection: HubSpotNativeSelection) -> some View {
        let read = selection.read, result = selection.result
        if read.input["pipeline"] != nil {
            let parts = [label("Pipeline ","销售管道 ") + read.input.text("pipeline"),
                         read.input.text("stage").isEmpty ? "" : label("Stage ","阶段 ") + read.input.text("stage"),
                         read.input.text("owner").isEmpty ? "" : label("Owner ","负责人 ") + read.input.text("owner")]
            NativeReportLine {
                ForEach(parts.filter { !$0.isEmpty }, id: \.self) { part in Text(verbatim: part) }
            }.desktopUIFont(.callout)
        }
        if result["start"] != nil {
            Text(verbatim:result.text("start") + " – " + result.text("end") + " UTC").desktopUIFont(.callout)
        }
        if result.text("status") == "empty" {
            note("No matching records on this page.", "本页没有符合条件的记录。")
        }
        if result.text("status") == "unknown" || selection.rows.contains(where:{ $0.text("followup") == "unknown" }) {
            Text(label("Insufficient visibility. Missing records cannot rule out prior contact or planned follow-up.",
                       "可见范围不足，无法判断是否已联系或已安排跟进。")).foregroundStyle(DesktopWarning())
        }
        if result.text("status") == "partial" {
            Text(read.name == "due" ? label("Partial count. The total may be higher.","仅显示可核实的数量，实际总数可能更高。") :
                 label("Partial results. Only visible records are included.","结果不完整，仅包含可见记录。"))
                .foregroundStyle(DesktopWarning())
        }
        if read.input["page"] != nil {
            NativeReportLine {
                if let back = selection.turn(to:read.page-1) { send(back,label("Previous","上一页")) }
                Text(verbatim:label("Page ","第 ") + String(read.page) + label(""," 页"))
                if let next = selection.turn(to:read.page+1) { send(next,label("Next","下一页")) }
            }
        }
        if !["pipelines","due"].contains(read.name) { send(read,label("Refresh this result","刷新当前结果")) }
        note("Results clear after 60 seconds.","结果将在查询后 60 秒清除。")
    }
}
