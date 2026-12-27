import Foundation

/// Saving an immutable report is an explicit action, distinct from both
/// downloading the document and asking a model to edit a project.
package struct WeeklyReportProjectRequest: Codable, Equatable, Sendable {
    package let id: UUID
    package let report: ArtifactAccess
    package let digest: String
    package let project: UUID
    package let binding: UUID
    package let target: UUID
    package let name: String

    package init(id: UUID, report: ArtifactAccess, digest: String, project: UUID,
                 binding: UUID, target: UUID, name: String) {
        self.id = id
        self.report = report
        self.digest = digest
        self.project = project
        self.binding = binding
        self.target = target
        self.name = name
    }

    package var valid: Bool {
        report.areaID != nil && report.purpose == .saveAs && report.reference.revision > 0 &&
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
        name.lowercased().hasSuffix(".md") && (try? ProjectRelativePath(name).components.count) == 1
    }
}
