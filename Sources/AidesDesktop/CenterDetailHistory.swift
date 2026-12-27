import AidesCore
import SwiftUI

/// Release links are optional, read-only and constrained to the exact signed
/// repository. Never derive a download, package action or missing URL here.
struct CenterDetailRelease: Identifiable {
    let id: String
    let changes, language, minimum: String
    let url: URL?
    let installed, latest: Bool

    private static func validVersion(_ version: String) -> Bool {
        guard version.utf8.count <= 50 else { return false }
        let numbers = version.split(separator: ".").compactMap { Int($0) }
        return numbers.count == 3 && numbers.allSatisfy { (0...9_007_199_254_740_991).contains($0) }
            && numbers.map(String.init).joined(separator: ".") == version
    }

    // The App Server verifies the v2 signature, schema and revision chain.
    // The presentation feed supplies notes only. An expired or cached index
    // is still readable, but cannot answer what is current.
    private static func isCurrent(_ entry: ComponentJSON, in catalog: ComponentJSON?, now: Date) -> Bool {
        guard let catalog, catalog["schemaVersion"]?.intValue == 1,
              catalog["registryVersion"]?.intValue == 2, catalog["cached"] == .bool(false),
              (catalog["catalogRevision"]?.intValue ?? 0) > 0,
              let issued = try? Date(catalog.text("issuedAt"), strategy: .iso8601),
              let expiry = try? Date(catalog.text("expiresAt"), strategy: .iso8601),
              issued.timeIntervalSince(now) <= 300, now < expiry, expiry > issued,
              expiry.timeIntervalSince(issued) <= 14 * 86_400,
              entry.text("digest").wholeMatch(of: /[a-f0-9]{64}/) != nil else { return false }
        return catalog.items("entries").filter {
            $0.fieldID == entry.fieldID || $0["repositoryID"] == entry["repositoryID"]
        } == [entry]
    }

    static func timeline(entry: ComponentJSON?, installation: ComponentJSON?, detail: ComponentJSON?,
                         liveCatalog: ComponentJSON? = nil, now: Date = .now) -> [Self] {
        guard let entry, OfficialInstallRequest.validID(entry.fieldID),
              entry.text("repository") == "Aides-Project/comp-" + entry.fieldID,
              entry["ownerID"]?.intValue == 368857922, (entry["repositoryID"]?.intValue ?? 0) > 0
        else { return [] }
        let offered = entry.text("version")
        let currentOffer = isCurrent(entry, in: liveCatalog, now: now)
        let current = installation?["manifest"]?.text("version") ?? ""
        let releases = Dictionary(grouping: detail?.items("history") ?? []) { $0.text("version") }
        var versions = Set(releases.keys.filter(validVersion))
        if validVersion(offered) { versions.insert(offered) }
        if validVersion(current) { versions.insert(current) }

        return versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { version in
            let rows = releases[version] ?? []
            // Conflicting rows have no unambiguous URL or release notes.
            let row = rows.count == 1 ? rows.first : nil
            let expected = "https://github.com/" + entry.text("repository") + "/releases/tag/v" + version
            let url = row?.text("releaseURL") == expected ? URL(string: expected) : nil
            let minimum = version == offered ? entry.text("minAidesVersion") : row?.text("minAidesVersion") ?? ""
            let language = row?.text("language") ?? ""
            let changes = ["en", "zh"].contains(language) ? row?.text("changes").trimmed ?? "" : ""
            return Self(id: version, changes: changes, language: language,
                        minimum: validVersion(minimum) ? minimum : "", url: url,
                        installed: version == current, latest: currentOffer && version == offered)
        }
    }
}

struct CenterDetailHistory: View {
    let item: CenterItem
    let detail: ComponentJSON?
    @Environment(CenterModel.self) private var model

    static func releases(for item: CenterItem, detail: ComponentJSON?, in model: CenterModel) -> [CenterDetailRelease] {
        // Binding tracks the host, client epoch, workspace revision and
        // expiry even if loading the optional release notes failed.
        let liveCatalog = model.catalog.flatMap { catalog in
            model.connected && ["installed", "installable", "available", "incompatible", "repair"].contains(item.status)
                && model.media.isBound(to: model.client, catalog: catalog, locale: model.locale) ? catalog : nil
        }
        return CenterDetailRelease.timeline(entry: item.entry, installation: item.installation,
                                            detail: detail, liveCatalog: liveCatalog)
    }

    var body: some View {
        let releases = Self.releases(for: item, detail: detail, in: model)
        VStack(alignment: .leading, spacing: 16) {
            if releases.isEmpty {
                Text(ccText("No official changelog is available for this component.", "此组件暂无官方更新日志。"))
                    .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
            }
            ForEach(releases) { release in
                if release.id != releases.first?.id { Divider() }
                notes(release)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var upgradeNotice: String? {
        // New installs already show compatibility blockers in the header.
        if item.installation != nil && item.status == "incompatible" {
            return ccText("This update is incompatible with your current Aides setup.",
                          "当前 Aides 环境与此更新不兼容。")
        }
        guard item.needsUpdate else { return nil }
        if let changes = CenterUpdateImpact.changes(package: item.installation, entry: item.entry) {
            if !changes.isEmpty {
                return ccText("Review changes to permissions or destinations before updating.",
                              "更新前请核对权限或外发目标的变化。")
            }
            if !item.requiresUpdateReview { return nil }
        }
        return ccText("Review operations and destinations before updating.", "更新前请核对操作和外发目标。")
    }

    private func notes(_ release: CenterDetailRelease) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            CenterReleaseHeading(release: release)
            if release.id == item.entry?.text("version"), let notice = upgradeNotice {
                Text(verbatim: notice).desktopUIFont(.body).foregroundStyle(DesktopWarning())
            }
            if release.changes.isEmpty {
                Text(ccText("No release notes for this version.", "此版本暂无更新说明。"))
                    .desktopUIFont(.body).foregroundStyle(DesktopSecondary())
            } else {
                if release.language != model.locale {
                    Text(release.language == "en" ? ccText("English original", "英文原文") : ccText("Chinese original", "中文原文"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                Text(verbatim: release.changes).desktopContentFont()
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text(verbatim: release.minimum.isEmpty ? ccText("Minimum version unknown", "最低版本要求未知") :
                ccText("Requires Aides ", "最低要求为 Aides ") + release.minimum)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if let url = release.url {
                Link(ccText("View release on GitHub", "在 GitHub 查看发布说明"), destination: url)
                    .desktopLink().desktopUIFont(.callout)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CenterReleaseHeading: View {
    let release: CenterDetailRelease
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { version; badges }.fixedSize()
            VStack(alignment: .leading, spacing: 5) { version; badges }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("component-release-" + release.id)
    }

    private var version: some View {
        Text(verbatim: release.id).desktopUIFont(.title3, weight: .semibold, monospacedDigit: true)
    }

    @ViewBuilder private var badges: some View {
        if release.latest || release.installed {
            HStack(spacing: 6) {
                if release.latest {
                    Text(ccText("Latest", "最新"))
                        .foregroundStyle(palette.link)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(palette.selection.background, in: Capsule())
                }
                if release.installed {
                    Text(ccText("Installed", "已安装")).foregroundStyle(DesktopSecondary())
                }
            }
            .desktopUIFont(.caption, weight: .medium)
        }
    }
}
