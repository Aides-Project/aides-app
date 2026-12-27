import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum PlotExport {
    // Quote all text labels and disable spreadsheet formula evaluation.
    // Numbers are finite, round-trippable and independent of the UI locale.
    static func csv(_ data: PlotData) -> Data {
        func cell(_ text: String) -> String {
            let escaped = text.replacingOccurrences(of:"\"",with:"\"\"")
            let unsafe = text.trimmingCharacters(in:.whitespacesAndNewlines).first.map { "=+-@＝＋－＠".contains($0) } ?? false
            return "\"" + (unsafe ? "'" : "") + escaped + "\""
        }
        var result = "series,style,x,y,move\r\n"
        for item in data.series {
            let name = cell(item.name)
            for point in item.points {
                result += "\(name),\(item.style.rawValue),\(point.x),\(point.y),\(point.move)\r\n"
            }
        }
        for marker in data.intersections {
            result += ",intersection,\(marker.x),\(marker.y),false\r\n"
        }
        return Data(result.utf8)
    }

    @MainActor static func png(_ graphic: PlotGraphic, title: String) -> Data? {
        let image = VStack(alignment:.leading,spacing:16) {
            Text(verbatim:String(title.prefix(256)))
                .font(graphic.typography.uiFont(.title2,weight:.semibold))
                .foregroundStyle(graphic.palette.text.color).lineLimit(2)
            graphic
        }
        .padding(30).frame(width:960).background(graphic.palette.surface.color)
        let renderer = ImageRenderer(content:image)
        renderer.scale = 2
        guard let bitmap = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage:bitmap).representation(using:.png,properties:[:])
    }

    static func write(_ data: Data, to destination: URL) throws {
        guard destination.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        try LocalExportDestination(destination).publish(data, expiresAt: nil)
    }
}
