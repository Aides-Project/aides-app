import AppKit
import SwiftUI

/// Every label (including placeholders and auxiliary lines) goes through
/// these two fonts, independent of the enclosing SwiftUI button or heading.
struct DesktopPickerStyle: Equatable {
    let palette: DesktopPalette
    let typography: DesktopTypography
    let rtl: Bool
    var componentSettings = false
    // Page source menus can wrap full details, but the trigger is a single
    // line. Keep both ends of the name when the account suffix matters.
    var compactSource = false

    var font: NSFont { .systemFont(ofSize: typography.uiSize, weight: .regular) }
    var detailFont: NSFont {
        .systemFont(ofSize: typography.pointSize(for: componentSettings && typography.uiSize >= 16 ? .caption : .callout),
                    weight: .regular)
    }
    var glyph: CGFloat { typography.uiSize + 3 }
    var triggerHeight: CGFloat { max(30, ceil(typography.uiSize * 1.5) + 12) }

    func rowHeight(_ item: DesktopPickerItem) -> CGFloat {
        triggerHeight + 3 + (item.detail == nil ? 0 : ceil(detailFont.pointSize * 1.5))
    }

    func height(_ item: DesktopPickerItem, width: CGFloat, trigger: Bool) -> CGFloat {
        let minimum = trigger ? triggerHeight : rowHeight(item)
        guard componentSettings, !(trigger && compactSource) else { return minimum }
        let text = SettingsText(item, style: self, width: width, trigger: trigger)
        return max(minimum, text.height + 12)
    }

    private func iconInset(_ item: DesktopPickerItem, trigger: Bool) -> CGFloat {
        let unavailable = componentSettings && !trigger && item.disabled
        return unavailable || item.swatch != nil || item.systemImage != nil ? glyph + 8 : 0
    }

    func idealWidth(_ item: DesktopPickerItem, trigger: Bool) -> CGFloat {
        let icon = iconInset(item, trigger: trigger)
        let text = (item.title as NSString).size(withAttributes: [.font: font]).width
        let secondary = trigger ? 0 : ((item.detail ?? "") as NSString).size(withAttributes: [.font: detailFont]).width
        return ceil(20 + icon + max(text, secondary) + 12 + glyph)
    }

    /// Measures in window/screen coordinates (positive Y points up). Prefer
    /// the window, but allow a tiny sheet to use the surrounding screen.
    static func panelFrame(anchor: CGRect, window: CGRect, screen: CGRect, desired: CGSize, rtl: Bool) -> CGRect {
        let safe = screen.insetBy(dx: 10, dy: 10)
        let inside = window.intersection(safe).insetBy(dx: 8, dy: 8)
        let region = !inside.isEmpty && max(anchor.minY - inside.minY, inside.maxY - anchor.maxY) >= 80
            && inside.width >= 184 ? inside : safe
        let below = anchor.minY - region.minY - 6
        let above = region.maxY - anchor.maxY - 6
        let flip = below < desired.height && above > below
        let height = max(1, min(desired.height, flip ? above : below))
        let width = min(desired.width, region.width)
        let x = min(region.maxX - width, max(region.minX, rtl ? anchor.minX : anchor.maxX - width))
        return CGRect(x: x, y: flip ? anchor.maxY + 6 : anchor.minY - height - 6, width: width, height: height)
    }

    func draw(_ item: DesktopPickerItem, in bounds: CGRect, trigger: Bool, selected: Bool,
              enabled: Bool, hovered: Bool, pressed: Bool, focused: Bool) {
        let interactive = enabled && (trigger || !item.disabled)
        let active = interactive && (hovered || pressed || focused)
        let fill: DesktopPalette.RGB
        if selected {
            fill = active ? palette.selection.fill : palette.selection.fill.mix(palette.surface, 0.22)
        } else if interactive && pressed {
            fill = palette.selection.fill
        } else if active {
            fill = palette.hover.fill
        } else {
            fill = trigger ? palette.shade : palette.surface
        }
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor(fill.color).setFill()
        shape.fill()
        if interactive && focused {
            NSColor(palette.focus).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        let accent = NSColor(palette.link)
        let secondary = NSColor(palette.secondary.color)
        let ink = interactive ? (trigger || selected || active ? accent : NSColor(palette.text.color)) : secondary
        let inset = iconInset(item, trigger: trigger)
        let leading = rtl ? bounds.maxX - 10 - glyph : bounds.minX + 10
        let trailing = rtl ? bounds.minX + 10 : bounds.maxX - 10 - glyph
        let icon = CGRect(x: leading, y: bounds.midY - glyph / 2, width: glyph, height: glyph)
        if componentSettings && !trigger && item.disabled {
            symbol("minus.circle", color: secondary, in: icon)
        } else if let swatch = item.swatch {
            NSColor(swatch).setFill()
            NSBezierPath(ovalIn: icon.insetBy(dx: 1, dy: 1)).fill()
        } else if let name = item.systemImage {
            symbol(name, color: ink, in: icon)
        }
        let x = rtl ? trailing + glyph + 12 : leading + inset
        if componentSettings && !(trigger && compactSource) {
            let title = trigger ? ink : NSColor(palette.text.color)
            SettingsText(item, style: self, width: bounds.width, trigger: trigger,
                         ink: item.disabled ? secondary : title).draw(x: x, center: bounds.midY)
        } else {
            let width = max(0, bounds.width - 20 - inset - glyph - 12)
            let detail = trigger ? nil : item.detail
            let center = detail == nil ? bounds.midY : bounds.midY + ceil(detailFont.pointSize * 0.7)
            label(item.title, font: font, ink: ink, x: x, center: center, width: width)
            if let detail {
                label(detail, font: detailFont, ink: secondary, x: x,
                      center: bounds.midY - ceil(font.pointSize * 0.7), width: width)
            }
        }
        let mark = CGRect(x: trailing, y: bounds.midY - glyph / 2, width: glyph, height: glyph)
        if trigger {
            symbol(selected ? "chevron.up" : "chevron.down", color: ink, in: mark.insetBy(dx: 2, dy: 2))
        } else if selected {
            symbol("checkmark", color: ink, in: mark)
        }
    }

    private func symbol(_ name: String, color: NSColor, in rect: CGRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .regular)
            .applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        let scale = rect.width / max(1, image.size.width, image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                               width: size.width, height: size.height))
    }

    private func label(_ title: String, font: NSFont, ink: NSColor, x: CGFloat, center: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = compactSource ? .byTruncatingMiddle : .byTruncatingTail
        paragraph.alignment = rtl ? .right : .left
        let text = NSAttributedString(string: title, attributes: [
            .font: font, .foregroundColor: ink, .paragraphStyle: paragraph
        ])
        let height = ceil(text.size().height)
        text.draw(in: CGRect(x: x, y: floor(center - height / 2), width: width, height: height))
    }

    /// Measure and draw using the same paragraph layout. A trailing identifier
    /// can be the only visible difference between two otherwise identical names.
    private struct SettingsText {
        private let value: NSAttributedString
        private let width: CGFloat
        let height: CGFloat

        init(_ item: DesktopPickerItem, style: DesktopPickerStyle, width: CGFloat,
             trigger: Bool, ink: NSColor = .labelColor) {
            self.width = max(1, width - 20 - style.iconInset(item, trigger: trigger) - style.glyph - 12)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = style.rtl ? .right : .left
            let label = NSMutableAttributedString(string: item.title, attributes: [
                .font: style.font, .foregroundColor: ink, .paragraphStyle: paragraph
            ])
            if !trigger, let detail = item.detail, !detail.isEmpty {
                label.append(NSAttributedString(string: "\n", attributes: [.font: style.font, .paragraphStyle: paragraph]))
                let caption = NSMutableParagraphStyle()
                caption.alignment = paragraph.alignment
                caption.paragraphSpacingBefore = 4
                label.append(NSAttributedString(string: detail, attributes: [
                    .font: style.detailFont, .foregroundColor: NSColor(style.palette.secondary.color),
                    .paragraphStyle: caption
                ]))
            }
            value = label
            height = ceil(label.boundingRect(with: CGSize(width: self.width, height: .greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }

        func draw(x: CGFloat, center: CGFloat) {
            value.draw(with: CGRect(x: x, y: floor(center - height / 2), width: width, height: height),
                       options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }
}
