/// Only host-defined preflight outcomes can replace a generic interruption.
/// Never forward an underlying path, model response, or helper error.
package enum ProjectEditPlanningIssue: String, Sendable {
    case size = "No changes submitted. Use up to 64 files, 1 MiB per version and 4 MiB for all original and edited versions combined."
    case encoding = "No changes submitted. Choose plain UTF-8 files without binary data."
    case unavailable = "Could not read the project files. Check the target device, folder access and filenames. Use UTF-8 text up to 1 MiB per file."
    case limit = "Project planning reached its limit. Review the task and send a new message."
    case proposal = "No files were written. Specify the exact file and unique text to change, or use a local model."
}

extension RunSummary {
    package var projectEditPlanningIssue: ProjectEditPlanningIssue? {
        guard projectEditReview == false, status == .waiting, let error else { return nil }
        return ProjectEditPlanningIssue(rawValue: error)
    }
}
