import AidesCore
import SwiftUI

private struct CanvasLayoutSnapshotKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// ImageRenderer can't snapshot AppKit controls. Export their verified
    /// values as text, excluding any draft being typed into a number field.
    var canvasLayoutSnapshot: Bool {
        get { self[CanvasLayoutSnapshotKey.self] }
        set { self[CanvasLayoutSnapshotKey.self] = newValue }
    }
}

struct CanvasLayoutView: View {
    let work: CanvasWork
    let state: ComponentJSON
    let send: (String, ComponentJSON) -> Void

    var body: some View {
        if let layout = try? CanvasLayout(work) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(layout.nodes.indices, id: \.self) { index in
                    CanvasLayoutNode(node: layout.nodes[index], state: state, send: send)
                }
                if let vector = layout.vector {
                    CanvasVectorView(vector: vector, label: work.summary)
                }
                if layout.plain {
                    let rows = Self.outputs(work: work, state: state)
                    ForEach(rows, id: \.self) { key in
                        CanvasValueRow(label: key, value: scalarLabel(state[key]))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .desktopUIFont(.body)
        } else {
            Text(verbatim: work.summary)
        }
    }

    static func outputs(work: CanvasWork, state: ComponentJSON) -> [String] {
        // Buttons emit events but display no state. A script can use the same key for its result.
        let displayedIDs = Set(work.controls.lazy.filter { $0.kind != .button }.map(\.id))
        let keys = (state.objectValue ?? [:]).compactMap { key, value -> String? in
            guard !displayedIDs.contains(key) else { return nil }
            switch value {
            case .number, .string, .bool, .null: return key
            default: return nil
            }
        }
        return Array(keys.sorted().prefix(64))
    }
}

@MainActor private func scalarLabel(_ value: ComponentJSON?) -> String {
    switch value {
    case .number(let number): return number.formatted(.number.locale(L10n.locale).precision(.significantDigits(1...12)))
    case .string(let text):
        // Bound repeated outputs even if the script points every label at
        // the same long value. Text is literal and never re-parsed.
        if text.utf8.count <= 2048 { return text }
        return String(decoding: text.utf8.prefix(2048), as: UTF8.self) + "…"
    case .bool(let enabled): return enabled ? L10n.text("On") : L10n.text("Off", id: "canvasLayoutView.off")
    default: return "—"
    }
}

private struct CanvasValueRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).desktopUIFont(.callout).foregroundStyle(.secondary)
            Text(verbatim: value).desktopUIFont(.headline, monospacedDigit: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private func rgbColor(_ value: UInt32) -> Color {
    Color(red: Double(value >> 16) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
}

private struct CanvasLayoutNode: View {
    let node: CanvasLayout.Node
    let state: ComponentJSON
    let send: (String, ComponentJSON) -> Void
    @Environment(\.desktopTypography) private var typography
    var inherited: Color? = nil
    private var style: CanvasLayout.Style { node.style }
    private var ink: Color? {
        if let color = style.color { return rgbColor(color) }
        guard let background = style.background else { return inherited }
        // A fixed light surface must also be readable in dark mode.
        func linear(_ component: UInt32) -> Double {
            let v = Double(component & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(background >> 16) + 0.7152 * linear(background >> 8) + 0.0722 * linear(background)
        return luminance > 0.179 ? .black : .white
    }

    var body: some View {
        if node.visible(in: state) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundColor(ink)
                .padding(CGFloat(style.padding))
                .background(style.background.map(rgbColor) ?? .clear,
                            in: RoundedRectangle(cornerRadius: CGFloat(style.radius)))
        }
    }

    @ViewBuilder private var content: some View {
        switch node.content {
        case .group(let children):
            let gap = CGFloat(style.gap)
            if style.grid {
                let width = max(150, typography.uiSize * 12)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: gap, alignment: .topLeading)],
                          alignment: .leading, spacing: gap) {
                    items(children)
                }
            } else {
                VStack(alignment: .leading, spacing: gap) { items(children) }
            }
        case .text(let text, let heading):
            if heading == 0 {
                Text(verbatim: text)
            } else {
                Text(verbatim: text).desktopUIFont(heading == 1 ? .title2 : .title3, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
            }
        case .output(let key):
            Text(verbatim: scalarLabel(state[key])).desktopUIFont(.title3, weight: .semibold, monospacedDigit: true)
                .accessibilityLabel(Text(verbatim: key)).accessibilityValue(Text(verbatim: scalarLabel(state[key])))
        case .control(let control):
            CanvasNativeControl(control: control, value: state[control.id]) { send(control.id, $0) }
                .accessibilityIdentifier("canvas-control-\(control.id)")
        }
    }

    private func items(_ children: [CanvasLayout.Node]) -> some View {
        ForEach(children.indices, id: \.self) { index in
            CanvasLayoutNode(node: children[index], state: state, send: send, inherited: ink)
        }
    }
}

private struct CanvasNativeControl: View {
    let control: CanvasControl
    let value: ComponentJSON?
    let send: (ComponentJSON) -> Void
    @Environment(\.canvasLayoutSnapshot) private var snapshot
    private var title: Text { Text(verbatim: control.label) }

    var body: some View {
        if snapshot {
            if control.kind != .button { CanvasValueRow(label: control.label, value: scalarLabel(value)) }
        } else {
            switch control.kind {
            case .toggle:
                Toggle(isOn: Binding(get: { value?.boolValue == true }, set: { send(.bool($0)) })) { title }
                    .toggleStyle(.switch)
            case .button:
                Button { send(.bool(true)) } label: { title }.buttonStyle(.desktopFlat)
            case .slider:
                if case .number(let number) = value, let low = control.min, let high = control.max, high > low {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            title
                            Spacer(minLength: 6)
                            Text(verbatim: scalarLabel(value)).monospacedDigit()
                        }
                        // Never pass a model-selected tick count to AppKit.
                        // A valid range can contain a billion discrete values.
                        let fraction = (number - low) / (high - low)
                        let update: @MainActor (Double) -> Void = { position in
                            let result = CanvasLayoutInput.slider(position, low: low, high: high, step: control.step)
                            send(.number(result))
                        }
                        Slider(value: Binding(get: { fraction }, set: update), in: 0...1)
                            .accessibilityLabel(title).accessibilityValue(Text(verbatim: scalarLabel(value)))
                            .accessibilityAdjustableAction { direction in
                                let step = control.step.map { $0 / (high - low) } ?? 0.01
                                switch direction {
                                case .increment: update(fraction + step)
                                case .decrement: update(fraction - step)
                                @unknown default: break
                                }
                            }
                    }
                }
            case .number:
                if case .number(let number) = value {
                    CanvasNumberEntry(control: control, number: number, send: send)
                }
            case .select, .tabs:
                VStack(alignment: .leading, spacing: 4) {
                    title
                    if control.kind == .tabs, (control.options?.count ?? 0) <= 8 {
                        ViewThatFits(in: .horizontal) {
                            tabs.fixedSize()
                            picker
                        }
                    } else {
                        picker
                    }
                }
            }
        }
    }

    private var picker: some View {
        DesktopPicker(control.label, selection: choice, options: (control.options ?? []).map {
            DesktopOption($0, $0)
        }, showsLabel: false)
    }

    private var choice: Binding<String> {
        Binding(get: { value?.stringValue ?? "" }, set: { send(.string($0)) })
    }

    private var tabs: some View {
        Picker(selection: choice) {
            ForEach(control.options ?? [], id: \.self) { option in
                Text(verbatim: option).tag(option)
            }
        } label: { title }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(title)
    }
}

enum CanvasLayoutInput {
    static func slider(_ fraction: Double, low: Double, high: Double, step: Double?) -> Double {
        let offset = min(1, max(0, fraction)) * (high - low)
        guard let step else { return min(high, max(low, low + offset)) }
        let count = min((offset / step).rounded(), ((high - low) / step + 1e-9).rounded(.down))
        return min(high, low + count * step)
    }

    /// Changing the interface language must not reinterpret unfinished input.
    /// The user still has to press Apply or Return to send a numeric event.
    struct NumberDraft {
        let text: String
        let locale: Locale

        init(_ text: String, locale: Locale) {
            self.text = String(decoding: text.utf8.prefix(65), as: UTF8.self)
            self.locale = locale
        }

        func value(for control: CanvasControl) -> Double? {
            CanvasLayoutInput.number(text, for: control, locale: locale)
        }

        func visible(for control: CanvasControl, in current: Locale) -> String {
            guard current != locale, value(for: control) != nil else { return text }
            let ascii = ComponentNumberFormat(locale: locale).canonical(text)
            return ComponentNumberFormat(locale: current).display(ascii)
        }
    }

    static func number(_ text: String, for control: CanvasControl, locale: Locale) -> Double? {
        guard text.utf8.count <= 64, let low = control.min, let high = control.max else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let decimal = ComponentNumberFormat(locale: locale).canonical(trimmed)
        guard decimal.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46, 69, 101].contains($0) }),
              let n = Double(decimal), n.isFinite, (low...high).contains(n) else { return nil }
        if let step = control.step {
            let count = (n - low) / step
            guard abs(count - count.rounded()) <= max(1e-9, count.ulp * 8) else { return nil }
        }
        return n
    }
}

private struct CanvasNumberEntry: View {
    let control: CanvasControl
    let number: Double
    let send: (ComponentJSON) -> Void
    @ViewState private var draft: CanvasLayoutInput.NumberDraft?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: control.label)
            HStack {
                TextField(text: Binding(get: {
                    draft?.visible(for: control, in: locale) ?? ComponentNumberFormat(locale: locale).display(String(number))
                }, set: {
                    draft = CanvasLayoutInput.NumberDraft($0, locale: locale)
                })) { Text(verbatim: control.label) }
                    .labelsHidden().desktopInput().monospacedDigit()
                    .accessibilityLabel(Text(verbatim: control.label))
                    .accessibilityHint(L10n.text("Press Return to apply this value."))
                    .onSubmit(commit)
                if draft != nil {
                    Button(action: commit) {
                        Label(L10n.text("Apply"), systemImage: "checkmark")
                    }.buttonStyle(.desktopFlat).disabled(parsed == nil)
                        .help(L10n.text("Press Return to apply this value."))
                }
            }
            if draft != nil, parsed == nil {
                let range = "\(scalarLabel(control.min.map(ComponentJSON.number))) – \(scalarLabel(control.max.map(ComponentJSON.number)))"
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L10n.text("Enter a number in ") + range)
                    if let step = control.step {
                        Text(verbatim: L10n.text("Step ") + scalarLabel(.number(step)))
                    }
                }
                .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
            }
        }
        .onChange(of: number) { draft = nil }
    }

    private var parsed: Double? {
        draft?.value(for: control)
    }

    private func commit() {
        guard let parsed else { return }
        draft = nil
        send(.number(parsed))
    }
}

private struct CanvasVectorView: View {
    let vector: CanvasLayout.Vector
    let label: String
    private typealias Paint = CanvasLayout.Vector.Paint

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / vector.size.width, size.height / vector.size.height)
            context.translateBy(x: (size.width - vector.size.width * scale) / 2,
                                y: (size.height - vector.size.height * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            context.clip(to: Path(CGRect(origin: .zero, size: vector.size)))
            for mark in vector.marks {
                var path = Path()
                switch mark.shape {
                case .rect(let rect): path.addRect(rect)
                case .circle(let bounds): path.addEllipse(in: bounds)
                case .polyline(let points, let closed):
                    path.addLines(points)
                    if closed { path.closeSubpath() }
                case .text(let value, let point, let font):
                    if let fill = color(mark.fill) {
                        let text = Text(verbatim: value).font(.system(size: font)).foregroundColor(fill)
                        context.draw(text, at: point, anchor: .bottomLeading)
                    }
                    continue
                }
                if let fill = color(mark.fill) { context.fill(path, with: .color(fill)) }
                if let stroke = color(mark.stroke) {
                    context.stroke(path, with: .color(stroke), lineWidth: mark.lineWidth)
                }
            }
        }
        .aspectRatio(vector.size.width / vector.size.height, contentMode: .fit)
        .frame(maxHeight: 360)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(.isImage)
    }

    private func color(_ paint: Paint) -> Color? {
        switch paint {
        case .none: nil
        case .foreground: .primary
        case .rgb(let value): rgbColor(value)
        }
    }
}
