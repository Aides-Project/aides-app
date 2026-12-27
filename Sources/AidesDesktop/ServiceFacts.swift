import SwiftUI

/// Independent, secondary facts in provider panels. Never parse or modify
/// provider text to wrap it, even when it contains punctuation.
struct ServiceFacts: View {
    private let values: [String]

    init(_ values: [String]) {
        self.values = values.filter { !$0.isEmpty }
    }

    var body: some View {
        if !values.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { fields }.fixedSize()
                VStack(alignment: .leading, spacing: 3) { fields }
            }
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var fields: some View {
        ForEach(values.indices, id: \.self) { index in
            Text(verbatim: values[index])
        }
    }
}
