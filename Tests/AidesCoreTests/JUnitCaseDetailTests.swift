import Foundation
import Testing
@testable import AidesCore

struct JUnitCaseDetailTests {
    private let fixture = """
    <testsuite tests="6" errors="1" failures="1" skipped="1">
      <testcase name="零分钟也计入"/>
      <testcase name="same"><skipped/></testcase>
      <testcase name="same" line="71" file="/sensitive/path"><failure>private</failure></testcase>
      <testcase name="forbidden"><error/></testcase>
      <testcase name="../folder"/>
      <testcase/>
    </testsuite>
    """

    @Test func detailMustAgreeWithReceiptAndSuppressFreeformText() throws {
        let bytes = Data(fixture.utf8)
        let summary = JUnitReport.read(bytes, exitCode: 1)
        let result = JUnitReport.captured(bytes, exitCode: 1) { $0 != "forbidden" }
        #expect(summary == result.summary)
        #expect(summary.cases == nil)
        let cases = try #require(result.details(matching: summary))
        #expect(cases.map(\.id) == [1, 2, 3, 4, 5, 6])
        #expect(cases.map(\.outcome) == [.passed, .skipped, .failed, .error, .passed, .passed])
        #expect(cases.map(\.name) == ["零分钟也计入", "same", "same", nil, nil, nil])
        #expect(cases[2].sourceLine == 71 && cases[2].xmlLine == 4)
        let encoder = JSONEncoder()
        let encoded = try encoder.encode(result)
        let decoded = try JSONDecoder().decode(JUnitReport.self, from: encoded)
        #expect(decoded == result)
        let wire = String(decoding: encoded, as: UTF8.self)
        for marker in ["forbidden", "sensitive", "private", "folder"] {
            #expect(!wire.contains(marker))
        }
        let old = try encoder.encode(summary)
        #expect(!String(decoding: old, as: UTF8.self).contains("cases"))
        #expect(try JSONDecoder().decode(JUnitReport.self, from: old) == summary)
        #expect(result.details(matching: .read(bytes, exitCode: 0)) == nil)
        let other = fixture.replacingOccurrences(of: "71", with: "72")
        #expect(result.details(matching: .read(Data(other.utf8), exitCode: 1)) == nil)
    }

    @Test func noDetailWhenEvidenceIsMissingInvalidOrContradictsExit() {
        for (xml, code, expected) in [
            (fixture, nil as Int32?, JUnitReport.Status.missing),
            (fixture, 0, .exitMismatch),
            (fixture.replacingOccurrences(of: "tests=\"6\"", with: "tests=\"4\""), 1, .conflicting),
            (fixture + "trailing junk", 1, .invalid),
            ("Tests passed", 0, .missing)
        ] {
            let result = JUnitReport.captured(Data(xml.utf8), exitCode: code) { _ in true }
            #expect(result.status == expected && result.cases == nil)
        }
    }

    @Test func noTruncationAtLegacyFailureLimitAndNoUnsafeLabels() throws {
        let body = String(repeating: "<testcase name='bad&#x202e;text'><failure/></testcase>", count: 80)
        let xml = Data("<testsuite>\(body)</testsuite>".utf8)
        let report = JUnitReport.captured(xml, exitCode: 1) { _ in true }
        let cases = try #require(report.details(matching: report.summary))
        #expect(cases.count == 80 && report.failures.count == 64)
        #expect(cases.allSatisfy { $0.name == nil && $0.outcome == .failed })
    }
}
