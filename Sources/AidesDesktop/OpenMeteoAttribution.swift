import AidesCore
import SwiftUI

/// Host links live outside ComponentRenderer's deny-all OpenURLAction. Neither
/// a page, its translations nor an HTTP response can supply a destination.
struct OpenMeteoAttribution: View {
    static let source = URL(string: "https://open-meteo.com/")!
    static let license = URL(string: "https://creativecommons.org/licenses/by/4.0/")!
    let sourceLabel: String
    let controls: [ComponentJSON]

    init?(client: ComponentClient, binding: ComponentJSON, page: ComponentPage, data: [String: ComponentJSON]) {
        let kind = binding.text("kind")
        guard (kind == "view" && binding.text("entry") == "weather") ||
                (kind == "widget" && binding.text("entry") == "current"),
              client.areaEnabled, binding.flag("enabled"), binding.items("projects").isEmpty,
              binding["widgetLayout"]?.flag("hidden") != true, client.bindings.contains(binding),
              !client.pagePresentation(binding).needsReview,
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package.canJoinArea, client.isMember(package), OfficialInstallRequest.installed(package)?.id == "weather",
              let entry = package["manifest"]?.items(kind + "s").first(where: { $0.fieldID == binding.text("entry") }),
              entry.strings("requires") == ["connector:forecast"],
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.text("entry") == "forecast", connector["apple"] == nil, connector["connection"] == nil,
              connector.strings("operations").contains("forecast"),
              let definition = package["connectors"]?["forecast"], WeatherSetup.usesOpenMeteo(definition),
              let operation = definition.items("operations").first, operation.fieldID == "forecast",
              operation.strings("availability").contains(kind),
              Set(operation.strings("effects")) == ["read", "outbound"],
              operation["execution"]?["map"]?["temp"] == .string("current.temperature_2m"),
              page.sources.count == 1, let source = page.sources.first, source.fieldID == "forecast",
              source.text("operation") == "forecast", source["input"] == .object([:]),
              page.content.items("actions").isEmpty, Self.showsReading(page.controls),
              data.count == 1, let reading = data["forecast"],
              reading["status"] == .number(200), reading["provider"] == nil,
              ["live", "cached", "stale"].contains(reading.text("cacheState")),
              ["°C", "°F"].contains(reading.text("unit")),
              case let .number(temp) = reading["temp"], temp.isFinite
        else { return nil }

        let language: AppLanguage = page.copy.languages.first == "zh-Hans" ? .simplifiedChinese : .english
        sourceLabel = L10n.lookup("Adapted from Open-Meteo", language: language)
        // Leave the component's plain-text fallback intact on older hosts and
        // in offline previews. Only replace this exact top-level credit.
        controls = page.controls.filter {
            $0 != .object(["type": .string("text"), "text": .string("@l10n:weather.credit")])
        }
    }

    private static func showsReading(_ nodes: [ComponentJSON]) -> Bool {
        nodes.contains { node in
            guard node["visibleWhen"] == nil else { return false }
            switch node.text("type") {
            case "row", "stack", "group": return showsReading(node.items("children"))
            case "stat": return node.text("source") == "forecast" && node.strings("fields") == ["temp"]
            default: return false
            }
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { links }
            VStack(alignment: .leading, spacing: 6) { links }
        }
        .desktopUIFont(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var links: some View {
        Link(destination: Self.source) { Text(verbatim: sourceLabel) }.desktopLink()
        Link("CC BY 4.0", destination: Self.license).desktopLink()
    }
}
