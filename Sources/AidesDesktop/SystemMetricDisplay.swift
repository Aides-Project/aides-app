import AidesCore
import Foundation

/// A presentation copy only. JSON in gateway receipts, chat and the host's
/// bounded history retains the original numbers and enum values.
enum SystemMetricDisplay {
    static func values(_ raw: [String: ComponentJSON], page: ComponentPage) -> [String: ComponentJSON] {
        guard page.sources.count == 1, let source = page.sources.first?.fieldID,
              let payload = raw[source], let rows = payload["items"]?.arrayValue else { return raw }
        let locale = Locale(identifier: page.copy.languages.first ?? "en")
        let iso = ISO8601DateFormatter()
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        local.timeZone = .current
        func label(_ code: String) -> String {
            page.copy.message("ui.system." + code) ?? code.capitalized
        }
        func capacity(_ bytes: Int) -> String {
            let number = Double(bytes) / 1_000_000_000
            let amount = number > 0 && number < 0.01 ? 0.01 : number
            let text = amount.formatted(.number.precision(.fractionLength(0...2)).locale(locale))
            return (number < amount ? "<" : "") + text + " GB"
        }
        var display = raw
        let samples = rows.map { row -> ComponentJSON in
            var copy = row
            if let timestamp = iso.date(from: row.text("timestamp")) {
                copy = copy.updating("timestamp", .string(local.string(from: timestamp)))
            }
            for key in ["memoryUsedBytes", "memoryTotalBytes", "volumeUsedBytes", "volumeAvailableBytes"] {
                if let bytes = row[key]?.intValue, bytes >= 0 { copy = copy.updating(key, .string(capacity(bytes))) }
            }
            for key in ["cpuStatus", "device", "pressure"] {
                if let code = row[key]?.stringValue {
                    copy = copy.updating(key, .string(label(code)))
                }
            }
            if let ms = row["windowMs"]?.intValue { copy = copy.updating("windowMs", .string("\(ms) ms")) }
            let cpu: String
            if row.text("cpuStatus") == "ready", let percent = row["cpuPercent"]?.intValue, (0...100).contains(percent) {
                cpu = "\(percent)%"
            } else {
                cpu = label(row.text("cpuStatus") == "collecting" ? "collecting" : "unavailable")
            }
            return copy.updating("cpuPercent", .string(cpu))
        }
        display[source] = payload.updating("items", .array(samples))
        return display
    }

    /// Offline previews have no live connector binding. Inspect only the
    /// declared dependency in the already verified local import, never a
    /// component name, fixture shape or externally supplied path.
    static func preview(_ page: ComponentJSON, entry: String, files: [String: Data]) -> Bool {
        guard let bytes = files["component.json"],
              let manifest = try? ComponentJSONDocument.decode(bytes, path: "component.json"),
              let match = (manifest.items("views") + manifest.items("widgets")).first(where: { $0.text("entry") == entry }),
              let required = match.strings("requires").first(where: { $0.hasPrefix("connector:") }),
              let connector = manifest.items("connectors").first(where: { "connector:" + $0.fieldID == required }),
              let path = connector["entry"]?.stringValue, let definition = files[path],
              let spec = try? ComponentJSONDocument.decode(definition, path: path),
              let operation = SystemSelection.operation(in: spec),
              page.items("dataSources").count == 1,
              let source = page.items("dataSources").first, source.text("operation") == operation.fieldID
        else { return false }
        return true
    }
}
