import AidesCore
import SwiftUI

struct CenterDetailOverview: View {
    let item: CenterItem
    let width: CGFloat
    let detail: ComponentJSON?
    let reserve: Bool
    @Environment(CenterMedia.self) private var media
    @Environment(CenterModel.self) private var model
    @Environment(\.colorScheme) private var scheme

    private var entries: [String] {
        let kinds = item.entry?.items("entries").map { $0.text("kind") }
            ?? item.installation.map { ComponentSettingsEntry.list(in: $0).map(\.kind) } ?? []
        return [("connector", ccText("Connector", "连接器")), ("skill", ccText("Skill", "技能")),
                ("view", ccText("Page", "功能页面")), ("widget", ccText("Widget", "仪表盘小组件"))]
            .compactMap { kinds.contains($0.0) ? $0.1 : nil }
    }

    private var workspaceStatus: String {
        guard model.connected, model.client.catalog != nil else {
            return ccText("Reconnect to check the workspace.", "重新连接后查看工作区状态。")
        }
        guard let package = item.installation else { return ccText("Not installed", "尚未安装") }
        let version = package["manifest"]?.text("version") ?? ""
        let membership: String
        if !model.client.supportsMembership || package["memberAreas"]?.arrayValue == nil {
            membership = ccText("Area membership unknown", "领域成员状态未知")
        } else if package.strings("memberAreas").isEmpty {
            membership = ccText("Not in an Area", "未加入领域")
        } else if item.memberNames.isEmpty {
            membership = ccText("Added to an Area", "已加入领域")
        } else {
            membership = ccText("Added to ", "已加入") + item.memberNames.joined(separator: ccText(", ", "、"))
        }
        var status = [ccText("Installed ", "已安装 ") + version]
        if package.flag("invalid") { status.append(ccText("Needs repair", "需要修复")) }
        if package.flag("incompatible") { status.append(ccText("Incompatible", "不兼容")) }
        if item.needsUpdate { status.append(ccText("Update available", "有可用更新")) }
        return (status + [membership]).joined(separator: " · ")
    }

    private var source: String {
        if item.entry != nil { return ccText("Aides Project · Signed catalog", "Aides Project · 官方签名目录") }
        if item.installation?.isOfficial == true {
            return ccText("Official installation · No matching catalog entry", "官方安装 · 当前目录无匹配条目")
        }
        return item.installation?.text("source") == "github" ? ccText("Community · GitHub", "社区 · GitHub")
                                                            : ccText("Local installation", "本地安装")
    }

    private var requirement: String {
        let minimum = item.entry?["minAidesVersion"] ?? item.installation?["manifest"]?["minAidesVersion"]
        guard let version = minimum?.stringValue, !version.isEmpty else {
            return ccText("Minimum version unknown", "最低版本要求未知")
        }
        return ccText("Requires Aides \(version) or later", "需要 Aides \(version) 或更高版本")
    }

    var body: some View {
        let question = detail?.text("question").trimmed ?? ""
        let usage = detail?.text("usage").trimmed ?? ""
        VStack(alignment: .leading, spacing: 20) {
            if reserve {
                CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: true)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(ccText("How to use it", "使用方式")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: usage.isEmpty ? item.summary : usage)
                    .desktopContentFont().foregroundStyle(CenterDetailSecondary())
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if !entries.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            ForEach(entries, id: \.self) { label in
                                Text(verbatim: label).desktopUIFont(.callout).padding(.horizontal, 9)
                                    .frame(minHeight: 28)
                                    .background(DesktopSurface.sidebar(in: scheme), in: RoundedRectangle(cornerRadius: 7))
                            }
                        }.fixedSize()
                        Text(verbatim: entries.joined(separator: " · ")).desktopUIFont(.callout)
                    }.padding(.top, 4)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(ccText("Component information", "组件信息")).desktopUIFont(.title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader).padding(.bottom, 8)
                CenterDetailFact(label: ccText("Source", "来源"), value: source, width: width)
                Divider()
                CenterDetailFact(label: ccText("Compatibility", "兼容性"), value: requirement, width: width)
                Divider()
                CenterDetailFact(label: ccText("This workspace", "当前工作区"), value: workspaceStatus, width: width)
            }
            // Unknown-length responses and narrow-window prompts belong after
            // the signed information, never between its heading and the tabs.
            if let detail, !question.isEmpty {
                if !reserve && media.hasArt(for: model.artworkEntry(for: item), kind: "banner") {
                    CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: true)
                }
                CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: false)
                if model.canDraft, model.connected, !question.isEmpty,
                   let package = item.installation, package.canJoinArea, !package.strings("memberAreas").isEmpty,
                   package["digest"] == item.entry?["digest"] {
                    Button(ccText("Add example to chat draft", "将示例加入聊天草稿")) { model.sendToDraft(question) }
                        .desktopLink().accessibilityIdentifier("component-detail-draft")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// This is a static, curated example. Never invoke the component to populate it.
struct CenterDetailSample: Equatable {
    let label, value, symbol: String

    static func days(in detail: ComponentJSON) -> [Self] {
        let days = detail.items("samples")
        guard days.count == 3, days.allSatisfy({
            ["cloud.sun", "sun.max", "cloud.rain"].contains($0.text("symbol"))
                && !$0.text("label").trimmed.isEmpty && !$0.text("value").trimmed.isEmpty
        }) else { return [] }
        return days.map { Self(label: $0.text("label"), value: $0.text("value"), symbol: $0.text("symbol")) }
    }
}

private struct CenterDetailExample: View {
    let item: CenterItem
    let width: CGFloat
    let question: String
    let detail: ComponentJSON?
    let bannerOnly: Bool
    @Environment(CenterModel.self) private var model
    @Environment(CenterMedia.self) private var media
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopTypography) private var type

    private var days: [CenterDetailSample] { detail.map(CenterDetailSample.days(in:)) ?? [] }
    private var banner: some View {
        CenterArt(entry: model.artworkEntry(for: item), kind: "banner", size: 0, fallback: item.symbol)
            .frame(width: width, height: width * 2 / 7).clipped().accessibilityHidden(true)
    }

    var body: some View {
        let result = detail?.text("result").trimmed ?? ""
        let overlay = media.hasArt(for: model.artworkEntry(for: item), kind: "banner") && !question.isEmpty &&
            width >= 40 * type.uiSize && !question.contains(where: \.isNewline) &&
            CGFloat(question.count + 2) * type.pointSize(for: .title3) < width * 1.1
        VStack(alignment: .leading, spacing: 0) {
            if bannerOnly {
                banner.overlay(alignment: .leading) {
                    if overlay {
                        prompt.frame(width: width * 0.42, alignment: .leading)
                            .padding(.leading, 24)
                            .environment(\.colorScheme, .light)
                    }
                }
            } else {
                if !overlay { prompt.padding(19) }
                exampleResult(result)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopSurface.sidebar(in: scheme))
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    @ViewBuilder private func exampleResult(_ result: String) -> some View {
        if !days.isEmpty {
            let layout = width < type.uiSize * 34 ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                    dayCard(day)
                }
            }.padding(12)
        } else if !result.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(ccText("Example result", "示例结果")).desktopUIFont(.callout, weight: .medium).foregroundStyle(CenterDetailSecondary())
                Text(verbatim: result).desktopContentFont().fixedSize(horizontal: false, vertical: true)
            }.padding(19)
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").desktopUIFont(.title3).accessibilityHidden(true)
                Text(days.isEmpty ? ccText("Try asking", "可以这样问")
                                  : ccText("Forecast preview · Sample data", "天气预览 · 示例数据"))
            }.desktopUIFont(.callout, weight: .medium).foregroundStyle(CenterDetailSecondary())
            Text(verbatim: "“\(question)”").desktopUIFont(.title3, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dayCard(_ day: CenterDetailSample) -> some View {
        HStack(spacing: 10) {
            Image(systemName: day.symbol).desktopUIFont(.title2)
                .frame(width: type.pointSize(for: .title2) * 1.35)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: day.label).desktopUIFont(.callout).foregroundStyle(CenterDetailSecondary())
                Text(verbatim: day.value).desktopUIFont(.body, weight: .semibold, monospacedDigit: true)
            }
        }
        .padding(13).frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
        .background(DesktopSurface.content(in: scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
