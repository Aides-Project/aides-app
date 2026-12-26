import Foundation

/// New v4 controls are negotiated separately from adapters. A plot payload
/// contains samples only. Neither a renderer nor a peer evaluates expressions.
package enum PlotPresentation {
    package static let controls: Set<String> = ["plot", "formula", "slider"]
    package static var invalid: StorageError { StorageError("Unsupported chart or formula.") }

    package static func nodes(_ page: ComponentJSON) -> [ComponentJSON] {
        var result = [ComponentJSON]()
        func collect(_ nodes: [ComponentJSON]) {
            for node in nodes {
                if controls.contains(node["type"]?.stringValue ?? "") { result.append(node) }
                if let children = node["children"]?.arrayValue { collect(children) }
            }
        }
        collect(page["layout"]?.arrayValue ?? [])
        return result
    }

    package static func validate(_ page: ComponentJSON) throws {
        let controls = nodes(page)
        guard !controls.isEmpty else { return }
        guard page["presentationVersion"]?.intValue == NativePresentation.interactiveVersion,
              controls.filter({ $0["type"] == .string("plot") }).count <= 4 else { throw invalid }
        let common: Set<String> = ["type", "title", "accessibility", "visibleWhen"]
        for node in controls {
            guard let fields = node.objectValue, node["title"] != nil else { throw invalid }
            if node["type"] == .string("slider") {
                guard Set(fields.keys).isSubset(of: common.union(["id", "range"])),
                      let id = node["id"]?.stringValue, let slider = PlotSlider(node),
                      slider.index(page["state"]?[id], declaration:true) != nil else { throw invalid }
            } else {
                let key = node["action"] == nil ? "source" : "action"
                guard Set(fields.keys).isSubset(of: common.union([key, "fields"])),
                      let id = node[key]?.stringValue, node["fields"]?.arrayValue?.count == 1,
                      page[key == "action" ? "actions" : "dataSources"]?.arrayValue?.contains(where: {
                          $0["id"] == .string(id)
                      }) == true else { throw invalid }
            }
        }
    }

    /// An operation may have optional output fields, e.g. a formula without
    /// a graph. Only validate data supplied for the matching operation.
    package static func validateOutput(_ output: ComponentJSON, page: ComponentJSON,
                                       operation: String, read: Bool) throws {
        let key = read ? "source" : "action"
        let refs = page[read ? "dataSources" : "actions"]?.arrayValue ?? []
        for node in nodes(page) {
            guard let id = node[key], refs.contains(where: {
                $0["id"] == id && $0["operation"] == .string(operation)
            }), let field = node["fields"]?.arrayValue?.first?.stringValue,
                  let value = output[field] else { continue }
            if node["type"] == .string("plot") { _ = try PlotData(value) }
            else { _ = try DisplayFormula(value) }
        }
    }

    static func validLabel(_ value: String, maxBytes: Int = 80) -> Bool {
        value.utf8.count <= maxBytes &&
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !value.unicodeScalars.contains {
            $0.properties.isBidiControl || $0.properties.generalCategory == .control ||
            $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
        }
    }

    static func number(_ value: ComponentJSON?) -> Double? {
        guard case let .number(x) = value, x.isFinite, abs(x) <= 1e12 else { return nil }
        return x
    }
}

package struct PlotSlider: Sendable {
    package let lower, upper, step: Double
    package let steps: Int

    package init?(_ node: ComponentJSON) {
        guard let a = node["range"]?.arrayValue, a.count == 3,
              let lo = PlotPresentation.number(a[0]), let hi = PlotPresentation.number(a[1]),
              let delta = PlotPresentation.number(a[2]), hi - lo >= 1e-9, delta >= 1e-9 else { return nil }
        let ticks = (hi - lo) / delta
        guard (1...10_000).contains(ticks.rounded()), abs(ticks.rounded() - ticks) <= 1e-7,
              lo + delta > lo, hi - delta < hi else { return nil }
        lower = lo
        upper = hi
        step = delta
        steps = Int(ticks.rounded())
    }

    package func index(_ value: ComponentJSON?, declaration: Bool = false) -> Int? {
        guard let n = PlotPresentation.number(value), (lower...upper).contains(n) else { return nil }
        let i = (n - lower) / step
        let index = Int(i.rounded())
        guard abs(i.rounded() - i) <= 1e-7 || (!declaration && rawValue(index) == n) else { return nil }
        return index
    }

    package func rawValue(_ index: Int) -> Double {
        if index <= 0 { return lower }
        if index >= steps { return upper }
        // Preserve the exact zero of symmetric decimal ranges such as
        // [-2,2,0.1]. An FMA here would pass a tiny nonzero value to the app.
        return lower + step * Double(index)
    }

    package func value(_ index: Int) -> ComponentJSON { .number(rawValue(index)) }
}

package struct PlotData: Equatable, Sendable {
    package enum Style: String, Sendable { case line, curve, scatter }

    package struct Point: Equatable, Sendable {
        package let x, y: Double
        package let move: Bool

        init(_ json: ComponentJSON, marker: Bool) throws {
            guard let dict = json.objectValue,
                  Set(dict.keys).isSubset(of: marker ? ["x","y"] : ["x","y","move"]),
                  let x = PlotPresentation.number(json["x"]), let y = PlotPresentation.number(json["y"]),
                  let move = (json["move"] ?? .bool(false)).boolValue else { throw PlotPresentation.invalid }
            self.x = x
            self.y = y
            self.move = move
        }
    }

    package struct Series: Equatable, Sendable {
        package let name: String
        package let style: Style
        package let points: [Point]
    }

    package let series: [Series]
    package let intersections: [Point]
    package let xRange, yRange: ClosedRange<Double>?
    package let xLabel, yLabel: String

    package init(_ graph: ComponentJSON) throws {
        let invalid = PlotPresentation.invalid
        func label(_ raw: ComponentJSON?) throws -> String {
            guard let value = raw?.stringValue, PlotPresentation.validLabel(value) else { throw invalid }
            return value
        }
        func range(_ raw: ComponentJSON?) throws -> ClosedRange<Double>? {
            guard let raw else { return nil }
            guard let values = raw.arrayValue, values.count == 2,
                  let lo = PlotPresentation.number(values[0]), let hi = PlotPresentation.number(values[1]),
                  hi - lo >= 1e-9 else { throw invalid }
            return lo...hi
        }
        guard let object = graph.objectValue,
              Set(object.keys).isSubset(of: ["series","intersections","xRange","yRange","xLabel","yLabel"]),
              let data = graph["series"]?.arrayValue, (1...8).contains(data.count),
              let markers = (graph["intersections"] ?? .array([])).arrayValue, markers.count <= 128 else { throw invalid }
        var names = Set<String>(), budget = 4096
        series = try data.map { item in
            let name = try label(item["name"])
            guard names.insert(name).inserted, item.objectValue?.count == 3,
                  let style = Style(rawValue: item["style"]?.stringValue ?? ""),
                  let values = item["points"]?.arrayValue, !values.isEmpty, values.count <= budget else { throw invalid }
            budget -= values.count
            return try Series(name: name, style: style, points: values.map { try Point($0, marker: false) })
        }
        intersections = try markers.map { try Point($0, marker: true) }
        xRange = try range(graph["xRange"])
        yRange = try range(graph["yRange"])
        xLabel = try label(graph["xLabel"] ?? .string("x"))
        yLabel = try label(graph["yLabel"] ?? .string("y"))
    }
}
