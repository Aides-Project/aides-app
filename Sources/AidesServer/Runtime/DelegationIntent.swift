import AidesCore

enum DelegationIntent {
    typealias Decision = ComparisonIntent.Decision

    static func declined(_ raw: String) -> Bool { decision(raw) != .clear }

    static func decision(_ raw: String) -> Decision {
        ComparisonIntent.decision(raw, directText: { RecallPolicy.direct($0, quoteMarker: " \u{fffc} ") },
                                  extraVeto: TitleReadIntent.declinesHelpers)
    }
}
