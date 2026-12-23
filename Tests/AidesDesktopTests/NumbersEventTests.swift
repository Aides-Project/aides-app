import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct NumbersEventTests {
    @Test func literalDatesAndTextUseTypedCellEvents() throws {
        typealias D = AutomationDescriptor
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "copy.numbers")
        try Data([0x50, 0x4b, 0x03, 0x04]).write(to: url)
        let date = Date(timeIntervalSince1970: 1_700_051_234)
        var opened = false
        var values: [D] = []
        let session = try AutomationSession(target: .numbers, operation: "cells", files: [.document(url)],
            notes: nil, terms: ["NmCl", "ctxt", "fcur"], preflight: { _ in }) { action, args in
            switch action {
            case .count: return D(int32: opened ? 1 : 0)
            case .open:
                opened = true
                return try D.aeReference(.application.child(.document, .id("test")))
            case .get:
                switch args["----"]?.forKeyword(automationCode("seld"))?.typeCodeValue {
                case automationCode("ID  "): return D(string: "test")
                case automationCode("file"): return D(fileURL: url)
                case automationCode("NMCv"): return try #require(values.last)
                default: return D(boolean: false)
                }
            case .set: values.append(try #require(args["data"])); return .null()
            default: Issue.record("Unexpected event"); return .null()
            }
        }
        try session.run { ae in
            let doc = try ae.open(url)
            let cell = doc.child(.cell, .name("B2"))
            #expect(throws: AppleFailure.invalid) { try ae.set(.value, of: cell, to: .date(.init(timeIntervalSince1970: 0.5))) }
            #expect(throws: AppleFailure.invalid) { try ae.set(.value, of: cell, to: .text(" =B1")) }
            #expect(throws: AppleFailure.unauthorized) { try ae.set(.value, of: cell, to: .formula("=B1")) }
            #expect(throws: AppleFailure.unauthorized) { try ae.set(.format, of: cell, to: .format(.currency)) }
            try ae.set(.format, of: cell, to: .format(.text))
            try ae.set(.value, of: cell, to: .text("0012"))
            try ae.set(.value, of: cell, to: .date(date))
            try ae.confirm(try ae.get(.value, of: cell).date() == date)
        }
        #expect(values.count == 3)
        #expect(values.first?.enumCodeValue == automationCode("ctxt"))
        #expect(values[1].stringValue == "0012")
        #expect(values.last?.descriptorType == typeLongDateTime)
    }
}
