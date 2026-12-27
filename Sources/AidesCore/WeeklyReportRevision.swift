import Foundation

/// A proposal identifies existing host artifacts. It never contains document
/// bytes, a target path, an account, a device identity or an authority token.
package struct WeeklyReportRevisionRequest: Codable, Equatable, Sendable {
    package let report: ArtifactAccess
    package let cover: ArtifactRef?
    package let canvas: ArtifactRef?
    package let plan: WeeklyCanvasPlan?
    package let expectedDigest: String

    package init(report: ArtifactAccess, cover: ArtifactRef?, canvas: ArtifactRef?,
                 plan: WeeklyCanvasPlan?, expectedDigest: String) {
        self.report = report
        self.cover = cover
        self.canvas = canvas
        self.plan = plan
        self.expectedDigest = expectedDigest
    }

    package var valid: Bool {
        report.purpose == .export && report.reference.revision == 1 &&
        (cover != nil || canvas != nil) && (canvas == nil) == (plan == nil) &&
        [cover, canvas].compactMap { $0 }.allSatisfy { $0.revision == 1 && $0.id != report.reference.id } &&
        cover != canvas && expectedDigest.utf8.count == 64 &&
        expectedDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package func access(_ reference: ArtifactRef, for purpose: ArtifactPurpose) -> ArtifactAccess {
        .init(workspaceID: report.workspaceID, areaID: report.areaID, chatID: report.chatID,
              messageID: report.messageID, reference: reference, purpose: purpose)
    }
}

package enum WeeklyReportRevision {
    package static func forecast(_ plan: WeeklyCanvasPlan, chinese: Bool) -> String {
        chinese
            ? "下周预计阅读 \(plan.total) 分钟。工作日每天 \(plan.weekday) 分钟，周六 \(plan.saturday) 分钟，周日 \(plan.sunday) 分钟。"
            : "Next week’s reading goal is \(plan.total) minutes. Plan for \(plan.weekday) minutes each weekday, \(plan.saturday) on Saturday and \(plan.sunday) on Sunday."
    }

    /// Keep the original report intact below the optional cover and forecast.
    /// There is no external URL or path to resolve when reading the saved file.
    package static func markdown(original: Data, coverJPEG: Data?, plan: WeeklyCanvasPlan?) -> Data? {
        guard coverJPEG != nil || plan != nil, original.count <= 256 << 10,
              ArtifactFormat.markdown.accepts(original),
              let newline = original.firstIndex(of: 10) else { return nil }
        let heading = original[..<newline]
        let chinese = heading.elementsEqual("# 阅读周报".utf8)
        guard chinese || heading.elementsEqual("# Weekly reading report".utf8) else { return nil }
        var result = Data(heading)
        if let coverJPEG {
            guard ChatImageSnapshot.isValid(coverJPEG), ArtifactFormat.jpeg.accepts(coverJPEG) else { return nil }
            let title = chinese ? "封面" : "Cover"
            result.append(contentsOf: "\n\n![\(title)](data:image/jpeg;base64,".utf8)
            result.append(coverJPEG.base64EncodedData())
            result.append(41)
        }
        if let plan { result.append(contentsOf: ("\n\n" + forecast(plan, chinese: chinese)).utf8) }
        result.append(original[newline...])
        return ArtifactFormat.markdown.accepts(result) ? result : nil
    }
}
