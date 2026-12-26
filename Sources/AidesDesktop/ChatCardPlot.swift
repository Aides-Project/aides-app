import AidesCore

/// A sampled chart is one verified array, in receipt order. Never infer
/// coordinates from unrelated numeric columns or re-evaluate a formula.
struct ChatCardPlot {
    static let fields: Set<String> = ["preview.series", "preview.x", "preview.y", "preview.move"]

    let summary: Int?
    let data: PlotData

    static func declared(by card: ComponentChatCard, metadata: ComponentJSON) -> Bool {
        guard card.layout == "chart", fields.isSubset(of: card.fields),
              let arrays = metadata["arrays"]?.objectValue else { return false }
        return fields.allSatisfy { arrays[$0] == .string("preview") }
    }

    init?(_ card: ComponentChatCard, metadata: ComponentJSON) {
        guard Self.declared(by: card, metadata: metadata),
              card.serviceStatus == nil, card.action == nil, card.rows.count <= 48 else { return nil }

        let requiresCount = card.partial || card.fields.contains("previewCount")
        var summaryIndex: Int?
        var names = [String]()
        var samples = [[ComponentJSON]]()
        var previousX: Double?
        for (index, row) in card.rows.enumerated() {
            if Self.fields.isDisjoint(with: row.keys) {
                guard summaryIndex == nil, !row.isEmpty,
                      row.keys.allSatisfy({ metadata["arrays"]?[$0] == nil }),
                      row["status"] == nil || row["status"] == .string("ok") else { return nil }
                summaryIndex = index
                continue
            }
            guard Self.fields.isSuperset(of: row.keys),
                  let name = row["preview.series"]?.stringValue,
                  case .number(let x) = row["preview.x"], case .number(let y) = row["preview.y"],
                  !requiresCount || row["preview.move"] != nil,
                  let move = (row["preview.move"] ?? .bool(false)).boolValue else { return nil }

            if names.last != name {
                guard (names.isEmpty && (name == "f" || name == "scatter")) ||
                      (names == ["f"] && name == "g") else { return nil }
                names.append(name)
                samples.append([])
                previousX = nil
            }
            if name == "scatter" {
                guard !move else { return nil }
            } else if let previousX {
                guard x > previousX else { return nil }
            } else if move { return nil }
            previousX = x
            samples[samples.count - 1].append(.object(["x":.number(x), "y":.number(y), "move":.bool(move)]))
        }
        guard !names.isEmpty, samples.allSatisfy({ $0.count <= 47 / names.count }) else { return nil }
        // A bounded model excerpt may be partial even though the card
        // contains every preview sample. Require the count and explicit
        // move flags in that case, so a missing point cannot bridge a gap.
        if requiresCount {
            guard let summaryIndex, card.fields.contains("previewCount"),
                  card.rows[summaryIndex]["previewCount"] == .number(Double(card.rows.count - 1)) else { return nil }
        }
        let series = zip(names, samples).map { name, points in
            ComponentJSON.object(["name":.string(name == "scatter" ? "(x, y)" : name + "(x)"),
                                  "style":.string(name == "scatter" ? "scatter" : "curve"),
                                  "points":.array(points)])
        }
        // PlotData enforces finite coordinates, bounds and native plot limits.
        guard let plot = try? PlotData(.object(["series":.array(series)])) else { return nil }
        summary = summaryIndex
        data = plot
    }
}
