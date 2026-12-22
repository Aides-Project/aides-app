import Foundation

enum TextFormat {
    static func run(_ job: FormatJob) throws -> FormatResult {
        switch job.action {
        case "inspect":
            guard job.hasSource, job.files.count == 1, job.params.objectValue?.isEmpty == true,
                  job.files[0].count <= 960 << 10, let text = String(data: job.files[0], encoding: .utf8),
                  !text.contains("\0") else { throw FormatFailure.invalid }
            return FormatResult(.object(["text":.string(text)]))
        case "transform":
            guard job.files.isEmpty, job.extensionName == "txt", job.params.objectValue?.count == 1,
                  let text = job.params["text"]?.stringValue, !text.isEmpty, !text.contains("\0")
            else { throw FormatFailure.invalid }
            return FormatResult(.object([:]), bytes: Data(text.utf8))
        default: throw FormatFailure.unavailable
        }
    }
}
