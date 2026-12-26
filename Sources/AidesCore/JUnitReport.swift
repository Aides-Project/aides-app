import Foundation

/// Counts come only from the case tree of one complete XML document. A receipt
/// carries no paths, case labels, captured output, stack traces or raw XML.
public struct JUnitReport: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case complete, missing, invalid, limit, conflicting, exitMismatch
    }

    public struct Failure: Codable, Equatable, Sendable, Identifiable {
        public let id: Int         // 1-based testcase ordinal in document order
        public let xmlLine: Int
        public let sourceLine: Int?
        public let isError: Bool
    }

    public let status: Status
    public let passed: Int
    public let failed: Int
    public let skipped: Int
    public let failures: [Failure]

    static let byteLimit = 1 << 20
    static let caseLimit = 10_000
    static let failureLimit = 64

    fileprivate init(_ status: Status, passed: Int = 0, failed: Int = 0, skipped: Int = 0,
                     failures: [Failure] = []) {
        self.status = status
        self.passed = passed
        self.failed = failed
        self.skipped = skipped
        self.failures = failures
    }

    /// Pass the actual exit code only for an authorized, complete command capture.
    /// Never parse a model reply or search a transcript for embedded XML.
    public static func read(_ bytes: Data, exitCode: Int32? = nil) -> Self {
        parse(bytes, exitCode: exitCode, reader: JUnitReader())
    }

    static func imported(_ data: Data) -> LocalJUnitImport {
        let reader = JUnitReader()
        reader.keepLocalLabels = true
        let report = parse(data, exitCode: nil, reader: reader)
        return LocalJUnitImport(report: report, failureLabels: report.status == .complete ? reader.labels : [:])
    }

    private static func parse(_ bytes: Data, exitCode: Int32?, reader: JUnitReader) -> Self {
        guard bytes.count <= byteLimit else { return Self(.limit) }
        let source = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? bytes.dropFirst(3) : bytes[...]
        guard !source.contains(0), let text = String(data: source, encoding: .utf8) else { return Self(.invalid) }
        let leading = text.utf8.drop(while: { [9, 10, 13, 32].contains($0) })
        guard leading.first == 60 else { return Self(.missing) }

        // Preflight raw UTF-8 before XMLParser can resolve a DTD or change the
        // encoding. Reject even inert declarations in comments or CDATA.
        guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { return Self(.invalid) }
        if text.hasPrefix("<?xml") {
            let declaration = #"^<\?xml\s+version\s*=\s*["']1\.0["'](?:\s+encoding\s*=\s*["'](?i:utf-8)["'])?(?:\s+standalone\s*=\s*["'](?:yes|no)["'])?\s*\?>"#
            guard text.prefix(256).range(of: declaration, options: .regularExpression) != nil else {
                return Self(.invalid)
            }
        }
        let parser = XMLParser(data: Data(source))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        let success = parser.parse()
        if let issue = reader.issue { return Self(issue) }
        guard success, parser.parserError == nil, reader.finished else { return Self(.invalid) }
        let tally = reader.tally
        guard tally.tests > 0 else { return Self(.missing) }
        let failed = tally.errors + tally.failures
        let inconsistent = exitCode.map { ($0 == 0) != (failed == 0) } ?? false
        return Self(inconsistent ? .exitMismatch : .complete, passed: tally.tests - tally.skipped - failed,
                    failed: failed, skipped: tally.skipped, failures: reader.failures)
    }
}

private final class JUnitReader: NSObject, XMLParserDelegate {
    struct Tally {
        var tests = 0, failures = 0, errors = 0, skipped = 0
    }

    private struct Suite {
        let start: Tally
        let attributes: [String: String]

        func matches(_ end: Tally) -> Bool {
            let failures = end.failures - start.failures
            let errors = end.errors - start.errors
            let skips = end.skipped - start.skipped
            let tests = end.tests - start.tests
            let expected = ["tests": tests, "failures": failures, "errors": errors, "skipped": skips,
                            "passed": tests - failures - errors - skips]
            return expected.allSatisfy { key, count in
                guard let raw = attributes[key] else { return true }
                return raw.utf8.allSatisfy { (48...57).contains($0) } && Int(raw) == count
            }
        }
    }

    var keepLocalLabels = false
    private(set) var labels: [Int: String] = [:]
    private var stack: [String] = []
    private var suites: [Suite] = []
    private var nodes = 0
    private var outcome: String?
    private var caseLine = 0
    private var caseAttributes: [String: String] = [:]
    private(set) var issue: JUnitReport.Status?
    private(set) var tally = Tally()
    private(set) var failures: [JUnitReport.Failure] = []
    private(set) var finished = false

    private func stop(_ parser: XMLParser, _ status: JUnitReport.Status = .invalid) {
        guard issue == nil else { return }
        issue = status
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        nodes += 1
        guard nodes <= 32_000, stack.count < 16, attributes.count <= 32 else { return stop(parser, .limit) }
        guard !finished, !attributes.keys.contains(where: { $0 == "xmlns" || $0.contains(":") }) else {
            return stop(parser)
        }

        let parent = stack.last
        let inSuite = parent == "testsuites" || parent == "testsuite"
        switch name {
        case "testsuite", "testsuites":
            guard parent == nil || (inSuite && name == "testsuite") else { return stop(parser) }
            guard attributes["disabled"].map({ $0 == "0" }) ?? true else { return stop(parser, .conflicting) }
            suites.append(Suite(start: tally, attributes: attributes))
        case "testcase":
            guard inSuite, let label = attributes["name"],
                  !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return stop(parser) }
            guard tally.tests < JUnitReport.caseLimit else { return stop(parser, .limit) }
            caseAttributes = attributes
            caseLine = parser.lineNumber
            outcome = nil
        case "failure", "error", "skipped":
            guard parent == "testcase" else { return stop(parser) }
            guard outcome == nil else { return stop(parser, .conflicting) }
            outcome = name
        case "properties", "system-out", "system-err":
            guard inSuite || parent == "testcase" else { return stop(parser) }
        case "property":
            guard parent == "properties" else { return stop(parser) }
        default:
            return stop(parser)
        }
        stack.append(name)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast() == name else { return stop(parser) }
        if name == "testcase" {
            guard agreesWithAttributes else { return stop(parser, .conflicting) }
            tally.tests += 1
            if outcome == "skipped" { tally.skipped += 1 }
            if outcome == "failure" || outcome == "error" {
                if outcome == "error" { tally.errors += 1 } else { tally.failures += 1 }
                if failures.count < JUnitReport.failureLimit {
                    if keepLocalLabels, let label = caseAttributes["name"], label.utf8.count <= 120,
                       label.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " _.-()".unicodeScalars.contains($0) }) {
                        labels[tally.tests] = label
                    }
                    let line = caseAttributes["line"].flatMap(Int.init).flatMap { (1...10_000_000).contains($0) ? $0 : nil }
                    failures.append(.init(id: tally.tests, xmlLine: caseLine, sourceLine: line, isError: outcome == "error"))
                }
            }
            caseAttributes = [:]
        } else if name == "testsuite" || name == "testsuites" {
            guard let suite = suites.popLast(), suite.matches(tally) else { return stop(parser, .conflicting) }
            if stack.isEmpty { finished = true }
        }
    }

    private var agreesWithAttributes: Bool {
        for key in ["failure", "error", "skipped"] where caseAttributes[key] != nil && key != outcome { return false }
        for key in ["status", "result"] {
            guard let raw = caseAttributes[key] else { continue }
            switch raw.lowercased() {
            case "run", "completed": break
            case "passed", "success": if outcome != nil { return false }
            case "failed", "failure": if outcome != "failure" { return false }
            case "error": if outcome != "error" { return false }
            case "skipped", "notrun", "disabled": if outcome != "skipped" { return false }
            default: return false
            }
        }
        return true
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !acceptsText && !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { stop(parser) }
    }

    private var acceptsText: Bool {
        guard let name = stack.last else { return false }
        return ["failure", "error", "skipped", "system-out", "system-err", "property"].contains(name)
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if !acceptsText { stop(parser) }
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        stop(parser)
    }
}
