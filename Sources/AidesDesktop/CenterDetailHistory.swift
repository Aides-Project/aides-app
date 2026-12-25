import AidesCore
import SwiftUI

/// Release links are optional, read-only and constrained to the exact signed
/// repository. Never derive a download, package action or missing URL here.
struct CenterDetailRelease: Identifiable {
    let id: String
    let changes, language, minimum: String
    let url: URL?
    let installed, recommended: Bool

    private static func validVersion(_ version: String) -> Bool {
        guard version.utf8.count <= 50 else { return false }
        let numbers = version.split(separator: ".").compactMap { Int($0) }
        return numbers.count == 3 && numbers.allSatisfy { (0...9_007_199_254_740_991).contains($0) }
            && numbers.map(String.init).joined(separator: ".") == version
    }

    static func timeline(entry: ComponentJSON?, installation: ComponentJSON?, detail: ComponentJSON?) -> [Self] {
        guard let entry, OfficialInstallRequest.validID(entry.fieldID),
              entry.text("repository") == "Aides-Project/comp-" + entry.fieldID,
              entry["ownerID"]?.intValue == 368857922, (entry["repositoryID"]?.intValue ?? 0) > 0
        else { return [] }
        let recommended = entry.text("version")
        let current = installation?["manifest"]?.text("version") ?? ""
        let releases = Dictionary(grouping: detail?.items("history") ?? []) { $0.text("version") }
        var versions = Set(releases.keys.filter(validVersion))
        if validVersion(recommended) { versions.insert(recommended) }
        if validVersion(current) { versions.insert(current) }

        return versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { version in
            let rows = releases[version] ?? []
            // Conflicting rows have no unambiguous URL or release notes.
            let row = rows.count == 1 ? rows.first : nil
            let expected = "https://github.com/" + entry.text("repository") + "/releases/tag/v" + version
            let url = row?.text("releaseURL") == expected ? URL(string: expected) : nil
            let minimum = version == recommended ? entry.text("minAidesVersion") : row?.text("minAidesVersion") ?? ""
            let language = row?.text("language") ?? ""
            let changes = ["en", "zh"].contains(language) ? row?.text("changes").trimmed ?? "" : ""
            return Self(id: version, changes: changes, language: language,
                        minimum: validVersion(minimum) ? minimum : "", url: url,
                        installed: version == current, recommended: version == recommended)
        }
    }
}

struct CenterDetailHistory: View {
    let item: CenterItem
    let detail: ComponentJSON?
    @Environment(CenterModel.self) private var model
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        let releases = CenterDetailRelease.timeline(entry: item.entry, installation: item.installation, detail: detail)
        VStack(alignment: .leading, spacing: 16) {
            if releases.isEmpty {
                Text(ccText("No official changelog is available for this component.", "此组件暂无官方更新日志。"))
                    .desktopUIFont(.body).foregroundStyle(CenterDetailSecondary())
            }
            ForEach(releases) { release in
                if release.id != releases.first?.id { Divider() }
                notes(release)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func notes(_ release: CenterDetailRelease) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            let tags = [release.installed ? ccText("Installed", "已安装") : "",
                        release.recommended ? ccText("Recommended", "当前推荐") : ""]
                .filter { !$0.isEmpty }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: release.id).desktopUIFont(.title3, weight: .semibold, monospacedDigit: true)
                    .accessibilityAddTraits(.isHeader)
                if !tags.isEmpty {
                    Text(verbatim: tags.joined(separator: " · ")).desktopUIFont(.body, weight: .medium)
                        .foregroundStyle(palette.link)
                }
            }
            if release.changes.isEmpty {
                Text(ccText("No release notes for this version.", "此版本暂无更新说明。"))
                    .desktopUIFont(.body).foregroundStyle(CenterDetailSecondary())
            } else {
                if release.language != model.locale {
                    Text(release.language == "en" ? ccText("English original", "英文原文") : ccText("Chinese original", "中文原文"))
                        .desktopUIFont(.callout).foregroundStyle(CenterDetailSecondary())
                }
                Text(verbatim: release.changes).desktopContentFont()
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Text(verbatim: release.minimum.isEmpty ? ccText("Minimum version unknown", "最低版本要求未知") :
                ccText("Requires Aides ", "最低要求 · Aides ") + release.minimum)
                .desktopUIFont(.callout).foregroundStyle(CenterDetailSecondary())
            if let url = release.url {
                Link(ccText("View release on GitHub", "在 GitHub 查看发布说明"), destination: url)
                    .desktopLink().desktopUIFont(.body)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
