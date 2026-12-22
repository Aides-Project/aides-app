import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FormatViewProjectionTests {
    func projection(_ key: String? = "rows", caller: String = "view", fixed: Bool = true,
                    declared: Bool = true) throws -> FormatViewProjection {
        let array = CJ.object(["type": .string("array")])
        let nested = CJ.object(["type": .string("object"), "properties": .object([
            key ?? "rows":array, "version":.object(["type":.string("string")])])])
        var fields: [String: CJ] = ["version":.object(["type":.string("string")]), "result":nested, "file":nested]
        if declared { fields["items"] = array }
        let selector = CJ.string(key ?? "")
        let spec = CJ.object(["type": .string("string"), "enum": .array(fixed ? [selector] : [selector,.string("other")])])
        let params = CJ.object(["properties":.object(["itemsKey":spec])])
        let operation = CJ.object(["input":.object(["properties":.object(["params":params])]),
                                   "output":.object(["properties":.object(fields)])])
        return try FormatViewProjection(caller:caller,operation:operation,
            input:.object(["params":.object(key == nil ? [:] : ["itemsKey":selector, "structure":.bool(true)])]))
    }

    @Test func copiesOnlyDeclaredViewFieldsAndLeavesMetadataAlone() throws {
        let result = CJ.object(["rows":.array([.int(1)]), "version":.string("v"),
                                "file":.string("forged"), "result":.string("forged"), "other":.int(2)])
        let view = try projection()
        #expect(view.input == .object(["params":.object(["structure":.bool(true)])]))
        #expect(try view.output(result) == ["result":result,"items":.array([.int(1)]),"version":.string("v")])
        #expect(try projection(nil).output(result) == ["result":result,"version":.string("v")])
        #expect(try projection(nil,caller:"agent").output(result) == ["result":result])
    }

    @Test func rejectsComputedOrUnboundedSelections() throws {
        for key in ["rows.first","$state.key","file","result","",String(repeating:"a",count:65)] {
            #expect(throws:ComponentAdapterError.invalid) { try projection(key) }
        }
        #expect(throws:ComponentAdapterError.invalid) { try projection(caller:"agent") }
        #expect(throws:ComponentAdapterError.invalid) { try projection(caller:"widget") }
        #expect(throws:ComponentAdapterError.invalid) { try projection(fixed:false) }
        #expect(throws:ComponentAdapterError.invalid) { try projection(declared:false) }
        let view = try projection()
        #expect(throws:ComponentAdapterError.invalid) { try view.output(.object(["rows":.int(1)])) }
        #expect(throws:ComponentAdapterError.limit) {
            try view.output(.object(["rows":.array(Array(repeating:.int(1),count:10_001))]))
        }
    }
}
