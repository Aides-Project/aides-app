enum PDFFormat {
    static func run(_ job: FormatJob) throws -> FormatResult {
        throw FormatFailure.unavailable
    }
}
