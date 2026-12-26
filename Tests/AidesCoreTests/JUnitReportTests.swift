import Foundation
import Testing
@testable import AidesCore

struct JUnitReportTests {
    private let report = """
        <?xml version="1.0" encoding="utf-8"?>
        <testsuites tests="4" failures="1" errors="1" skipped="1">
            <testsuite tests="2" failures="1" errors="0">
                <testcase name="safePass"/>
                <testcase name="fails" file="/private/secret" line="42">
                    <failure message="private"><![CDATA[unsafe stack trace]]></failure>
                </testcase>
            </testsuite>
            <testsuite tests="2" failures="0" errors="1">
                <testcase name="/private/path"><error message="private"/></testcase>
                <testcase name="notRun"><skipped/></testcase>
                <system-out>unsafe text</system-out>
            </testsuite>
        </testsuites>
        """

    @Test func countsFromCasesOnlyAndNoFreeformDisclosure() throws {
        let bytes = Data(report.utf8)
        let result = JUnitReport.read(bytes, exitCode: 1)
        #expect(result.status == .complete)
        #expect(result.passed == 1 && result.failed == 2 && result.skipped == 1)
        #expect(result.failures.map(\.id) == [2, 3])
        #expect(result.failures.first?.xmlLine == 5)
        #expect(result.failures.first?.sourceLine == 42)
        #expect(result.failures.last?.isError == true)
        let encoded = try JSONEncoder().encode(result)
        let text = String(decoding: encoded, as: UTF8.self)
        for marker in ["safePass", "fails", "notRun", "unsafe", "private", "secret"] {
            #expect(!text.contains(marker))
        }
        #expect(try JSONDecoder().decode(JUnitReport.self, from: encoded) == result)
        #expect(JUnitReport.read(bytes, exitCode: 0).status == .exitMismatch)
        #expect(JUnitReport.imported(bytes).failureLabels == [2: "fails"])
    }

    @Test func noSuccessFromExitCodeOrEmbeddedReport() {
        let success = "<testsuite><testcase name='okay'/></testsuite>"
        for text in ["", "123 passed", "log\n" + success, "<testsuite/>"] {
            #expect(JUnitReport.read(Data(text.utf8), exitCode: 0).status == .missing)
        }
        #expect(JUnitReport.read(Data(success.utf8), exitCode: 1).status == .exitMismatch)
        #expect(JUnitReport.read(Data(success.utf8), exitCode: 0).status == .complete)
    }

    @Test func inconsistentCountsOrCaseStatusSuppressAllTotals() {
        for xml in [
            report.replacingOccurrences(of: "tests=\"4\"", with: "tests=\"3\""),
            report.replacingOccurrences(of: "tests=\"2\"", with: "tests=\"3\""),
            report.replacingOccurrences(of: "errors=\"1\"", with: "errors=\"0\""),
            report.replacingOccurrences(of: "<skipped/>", with: "<skipped/><failure/>"),
            "<testsuite><testcase name='x' status='failed'/></testsuite>",
            "<testsuite><testcase name='x' result='skipped'/></testsuite>",
            "<testsuite tests='8'/>"
        ] {
            let result = JUnitReport.read(Data(xml.utf8))
            #expect(result.status == .conflicting)
            #expect(result.passed == 0 && result.failed == 0 && result.skipped == 0 && result.failures.isEmpty)
            #expect(JUnitReport.imported(Data(xml.utf8)).failureLabels.isEmpty)
        }
    }

    @Test func unsafeAndIncompleteDocumentsAreRejected() {
        let test = "<testsuite><testcase name='ok'/></testsuite>"
        for xml in [
            "<!DOCTYPE testsuite SYSTEM 'https://example.invalid/report'>" + test,
            "<!DOCTYPE testsuite [<!ENTITY e 'hi'>]>" + test,
            "<?xml version='1.0' encoding='utf-16'?>" + test,
            "<?xml-stylesheet href='https://example.invalid/report'?>" + test,
            "<testsuite><testcase name='x'><unknown/></testcase></testsuite>",
            "<testcase name='x'/>", "<testsuite><testcase/></testsuite>",
            "<testsuite><testcase name='x'>failed</testcase></testsuite>",
            "<testsuite><testcase name='x'><failure>", test + test, test + " trailing data"
        ] {
            #expect(JUnitReport.read(Data(xml.utf8)).status == .invalid)
        }
        #expect(JUnitReport.read(Data(test.utf16.map { UInt8(truncatingIfNeeded: $0) } + [0])).status == .invalid)
    }

    @Test func enforcesSizeDepthCountAndDetailLimits() {
        let deep = String(repeating: "<testsuite>", count: 17) + String(repeating: "</testsuite>", count: 17)
        let many = "<testsuite>" + String(repeating: "<testcase name='x'/>", count: 10_001) + "</testsuite>"
        for data in [Data(repeating: 0, count: (1 << 20) + 1), Data(deep.utf8), Data(many.utf8)] {
            #expect(JUnitReport.read(data).status == .limit)
        }
        let body = String(repeating: "<testcase name='x'><failure/></testcase>", count: 100)
        let parsed = JUnitReport.read(Data("<testsuite>\(body)</testsuite>".utf8))
        #expect(parsed.failed == 100 && parsed.failures.count == 64)
    }

    @Test func pickerPinsRegularFileAndDetectsReplacement() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let url = folder.appending(path: "report.xml")
        let body = report.replacingOccurrences(of: "unsafe text", with: String(repeating: "x", count: 270_000))
        try Data(body.utf8).write(to: url)
        #expect(try LocalJUnitImport.open(url).report.failed == 2)
        let pin = try ComponentFilePin.choose(url, directory: false)
        try Data(body.utf8).write(to: url, options: .atomic)
        #expect(throws: (any Error).self) { try LocalJUnitImport.read(pin) }
        let link = folder.appending(path: "alias.xml")
        try fm.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: (any Error).self) { try LocalJUnitImport.open(link) }
        let hardlink = folder.appending(path: "hard.xml")
        try fm.linkItem(at: url, to: hardlink)
        #expect(throws: (any Error).self) { try LocalJUnitImport.open(hardlink) }
        try fm.removeItem(at: hardlink)
        try Data(repeating: 0x41, count: (1 << 20) + 1).write(to: url)
        #expect(throws: (any Error).self) { try LocalJUnitImport.open(url) }
    }
}
