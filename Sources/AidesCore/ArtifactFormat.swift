import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Container checks shared by the producing host and the receiving client.
/// A valid container confers no permission to run, resolve or export its content.
public enum ArtifactFormat: String, Codable, Sendable, CaseIterable {
    case text, markdown, csv, json, chart, canvas, png, jpeg, pdf

    public var mediaType: String {
        switch self {
        case .text: "text/plain"
        case .markdown: "text/markdown"
        case .csv: "text/csv"
        case .json: "application/json"
        case .chart: "application/vnd.aides.chart+json"
        case .canvas: "application/vnd.aides.canvas+json"
        case .png: "image/png"
        case .jpeg: "image/jpeg"
        case .pdf: "application/pdf"
        }
    }

    public var maximumBytes: Int {
        switch self {
        case .text, .markdown, .csv, .json, .chart: 2 << 20
        case .canvas: 4 << 20
        case .png, .jpeg: 8 << 20
        case .pdf: PDFFormatSafety.maximumBytes
        }
    }

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func accepts(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maximumBytes else { return false }
        switch self {
        case .text, .markdown, .csv:
            return !data.contains(0) && String(data: data, encoding: .utf8) != nil
        case .json, .chart, .canvas:
            // Only UTF-8 object documents. Domain-specific validators still
            // have to check the meaning and provenance of the fields.
            return (try? ComponentJSONDocument.decode(data, path: "artifact")) != nil
        case .png, .jpeg:
            return validImage(data)
        case .pdf:
            guard data.starts(with: "%PDF-".utf8), let provider = CGDataProvider(data: data as CFData),
                  let pdf = CGPDFDocument(provider), !pdf.isEncrypted,
                  (1...256).contains(pdf.numberOfPages) else { return false }
            return true
        }
    }

    private func validImage(_ data: Data) -> Bool {
        let type: UTType = self == .png ? .png : .jpeg
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              (1...8_192).contains(width), (1...8_192).contains(height),
              width * height <= MessagePresentationLimits.maxDecodedPixels else { return false }
        // Decode only a thumbnail here. Never allocate a full raster on the
        // server merely to check the container's format and dimensions.
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 32] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options) != nil &&
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }
}
