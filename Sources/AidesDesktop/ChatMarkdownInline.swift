import AppKit
import SwiftUI

/// Every Markdown cell, heading and paragraph uses the same selection surface.
/// A transient stream only paints text; it never installs selection actions.
struct ChatMarkdownInline: View {
    let source: AttributedString
    let streaming: Bool
    let size: CGFloat
    let weight: NSFont.Weight
    let lineHeight: CGFloat
    var secondary = false
    var numeric = false
    var alignment: NSTextAlignment = .left

    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography

    var body: some View {
        let color = secondary ? palette.secondary.color : palette.text.color
        Group {
            if streaming {
                let font = NSFont.systemFont(ofSize: size, weight: weight)
                let leading = ChatReadingMetrics.extraLineSpacing(font: font, target: lineHeight)
                transientText
                    .font(Font(font))
                    .foregroundStyle(color)
                    .lineSpacing(leading)
                    .padding(.vertical, leading / 2)
                    .multilineTextAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
            } else if ChatMathText.containsMath(source) {
                ChatMathText(source: source, headingSize: size, bold: weight == .semibold, streaming: false,
                             weight: weight, lineHeight: lineHeight, foreground: color,
                             numeric: numeric, alignment: alignment)
            } else {
                SelectionText(rich: source, headingSize: size, weight: weight, lineHeight: lineHeight,
                              foreground: color, numeric: numeric, alignment: alignment)
            }
        }
        .tint(palette.link)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var transientText: Text {
        let codeSize = ChatReadingMetrics(typography).inlineCodeSize
        var text = source
        for run in source.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                text[run.range].font = .system(size: codeSize, design: .monospaced)
                text[run.range].backgroundColor = palette.shade.color
            } else if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                text[run.range].font = .system(size: size, weight: .semibold)
            }
        }
        return Text(text)
    }
}
