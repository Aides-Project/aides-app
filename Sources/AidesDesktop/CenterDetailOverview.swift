import AidesCore
import SwiftUI

extension CenterUsageGuide {
    init(item: CenterItem, usage: String) {
        // A different installed generation must not describe the catalog offer.
        // Keep status, local IDs and technical source labels out of the summary.
        let summary: String
        if let localized = item.copy?.text("summary").trimmed, !localized.isEmpty {
            summary = localized
        } else if let package = item.installation, !package.flag("invalid"),
                  item.entry == nil || (package["digest"] != nil && package["digest"] == item.entry?["digest"]) {
            summary = package.componentCopy.message("component.description")
                ?? package["manifest"]?["description"]?.stringValue ?? item.entry?.text("description") ?? ""
        } else {
            summary = item.entry?.text("description") ?? ""
        }
        self.init(summary: summary, usage: usage)
    }
}

struct CenterDetailOverview: View {
    let item: CenterItem
    let width: CGFloat
    let detail: ComponentJSON?
    let reserve: Bool
    @Environment(CenterMedia.self) private var media
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopTypography) private var type
    @ViewState private var service: (ServiceRequest, String?)?

    private struct ServiceRequest: Equatable {
        let scope: CenterManagementScope
        let locale: String
        let epoch: UUID
    }

    private var serviceRequest: ServiceRequest? {
        guard let package = item.installation, model.connected, package.canJoinArea,
              let scope = CenterManagementScope(package, host: ComponentUpdateHost.current(model.workspace),
                                                client: model.client) else { return nil }
        return ServiceRequest(scope: scope, locale: model.locale, epoch: model.client.epoch)
    }

    private var entries: [String] {
        let kinds = item.entry?.items("entries").map { $0.text("kind") }
            ?? item.installation.map { ComponentSettingsEntry.list(in: $0).map(\.kind) } ?? []
        return [("connector", L10n.text("Connector")), ("skill", L10n.text("Skill")),
                ("view", L10n.text("Page", id: "centerDetailOverview.page")), ("widget", L10n.text("Widget", id: "centerDetailOverview.widget"))]
            .compactMap { kinds.contains($0.0) ? $0.1 : nil }
    }

    private var source: String {
        if item.entry != nil { return L10n.text("Official signed catalog") }
        if item.installation?.isOfficial == true {
            return L10n.text("Official installation without a matching catalog entry")
        }
        return item.installation?.text("source") == "github" ? L10n.text("GitHub community")
                                                            : L10n.text("Local installation")
    }

    private var requirement: String {
        let minimum = item.entry?["minAidesVersion"] ?? item.installation?["manifest"]?["minAidesVersion"]
        guard let version = minimum?.stringValue, !version.isEmpty else {
            return L10n.text("Minimum version unknown")
        }
        return L10n.text("Requires Aides \(version) or later")
    }

    var body: some View {
        let key = serviceRequest
        let question = detail?.text("question").trimmed ?? ""
        let guide = CenterUsageGuide(item: item, usage: detail?.text("usage") ?? "")
        VStack(alignment: .leading, spacing: 20) {
            if reserve {
                CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: guide.summary.isEmpty ? L10n.text("No description available.") : guide.summary)
                    .desktopContentFont().fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).accessibilityIdentifier("component-detail-summary")
                if let package = item.installation, !package.canJoinArea || package.flag("upgradeClient") {
                    if package.componentSummary != guide.summary {
                        limitation(package.componentSummary)
                    }
                } else if let key, let service, key == service.0, let limit = service.1, limit != guide.summary {
                    limitation(limit)
                }
                if item.entry == nil, item.installation != nil {
                    Text(verbatim: source)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: type.contentSize * 38, alignment: .leading)
            if let detail, !question.isEmpty {
                if !reserve && media.hasArt(for: model.artworkEntry(for: item), kind: "banner") {
                    CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: true)
                }
                CenterDetailExample(item: item, width: width, question: question, detail: detail, bannerOnly: false)
            }
            if !guide.sections.isEmpty {
                DisclosureGroup {
                    // One selectable text range lets readers copy across sections.
                    Text(verbatim: guide.sections.joined(separator: "\n\n"))
                        .desktopContentFont().lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: type.contentSize * 38, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(.top, 10)
                } label: {
                    Text(L10n.text("Usage guide")).desktopUIFont(.body, weight: .semibold)
                }
                .accessibilityIdentifier("component-detail-guide")
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 0) {
                    if !entries.isEmpty {
                        CenterDetailFact(label: L10n.text("Includes"),
                                         value: entries.joined(separator: L10n.text(", ", id: "list.separator")), width: width)
                        Divider()
                    }
                    if item.entry != nil {
                        CenterDetailFact(label: L10n.text("Source"), value: source, width: width)
                        Divider()
                    }
                    CenterDetailFact(label: L10n.text("Compatibility"), value: requirement, width: width)
                }
            } label: {
                Text(L10n.text("Component information")).desktopUIFont(.body, weight: .semibold)
            }
            .accessibilityIdentifier("component-detail-info")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: key) {
            service = nil
            guard let key else { return }
            let services = await ComponentCapabilityServices.load(
                item: key.scope.package, client: model.client, workspace: model.workspace
            )
            guard !Task.isCancelled, key == serviceRequest else { return }
            service = (key, services.serviceLimit)
        }
    }

    private func limitation(_ reason: String) -> some View {
        Text(verbatim: reason).desktopUIFont(.body).foregroundStyle(DesktopWarning())
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .accessibilityIdentifier("component-detail-limitation")
    }
}

/// This is a static, curated example. Never invoke the component to populate it.
struct CenterDetailSample: Equatable {
    let label, value, symbol: String

    /// Drafts only. The example describes the catalog version, which may
    /// differ from the installation on this workspace.
    static func canDraft(_ item: CenterItem) -> Bool {
        guard let package = item.installation, package.canJoinArea,
              !package.strings("memberAreas").isEmpty, let digest = package["digest"]?.stringValue,
              !digest.isEmpty, digest == item.entry?.text("digest") else { return false }
        return true
    }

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
    @Environment(\.desktopPalette) private var palette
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
                if model.canDraft, CenterDetailSample.canDraft(item) {
                    Button(L10n.text("Add example to chat draft")) { model.sendToDraft(question) }
                        .desktopUIFont(.body).desktopLink()
                        .padding(.horizontal, 19).padding(.top, overlay ? 14 : 0).padding(.bottom, 10)
                        .accessibilityIdentifier("component-detail-draft")
                }
                exampleResult(result)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.sidebar.color)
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
            DisclosureGroup {
                Text(verbatim: result).desktopContentFont().fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: type.contentSize * 38, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(.top, 8)
            } label: {
                Text(L10n.text("Example result")).desktopUIFont(.body, weight: .medium)
            }
            .padding(14).accessibilityIdentifier("component-detail-example-result")
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").desktopUIFont(.title3).accessibilityHidden(true)
                Text(days.isEmpty ? L10n.text("Try asking")
                                  : L10n.text("Sample forecast"))
            }.desktopUIFont(.callout, weight: .medium).foregroundStyle(DesktopSecondary())
            Text(verbatim: "“\(question)”").desktopUIFont(.title3, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dayCard(_ day: CenterDetailSample) -> some View {
        HStack(spacing: 10) {
            Image(systemName: day.symbol).desktopUIFont(.title2)
                .frame(width: type.pointSize(for: .title2) * 1.35)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: day.label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(verbatim: day.value).desktopUIFont(.body, weight: .semibold, monospacedDigit: true)
            }
        }
        .padding(13).frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
        .background(palette.surface.color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}
