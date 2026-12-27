import Foundation
import Testing
@testable import AidesCore

struct ProjectEditFolderTests {
    @Test func selectionRequiresExactScope() throws {
        let value = ProjectEditAccess(mode: .ask, recursive: true, exclusions: ["private/remarks", "notes"])
        let raw = try ComponentJSON.encoding(value)
        #expect(try ProjectEditAccess.selection(raw) == value)
        var fields = try #require(raw.objectValue)
        fields["path"] = .string("/elsewhere")
        #expect(throws: (any Error).self) { try ProjectEditAccess.selection(.object(fields)) }
        fields["path"] = nil
        fields["exclusions"] = .array([.string("private/key")])
        #expect(throws: (any Error).self) { try ProjectEditAccess.selection(.object(fields)) }
        fields["exclusions"] = raw["exclusions"]
        fields["mode"] = .string("readOnly")
        #expect(throws: (any Error).self) { try ProjectEditAccess.selection(.object(fields)) }
    }

    @Test func noImplicitDeletionOrUnscopedGrant() throws {
        let access = ProjectEditAccess(mode: .direct, recursive: false)
        func change(_ previous: UUID?, _ ticket: UUID?, _ access: ProjectEditAccess?, remove: Bool = false) throws {
            try ProjectEditFolderChange(area: UUID(), target: UUID(), previous: previous, ticket: ticket,
                                        access: access, remove: remove).validate()
        }
        try change(nil, UUID(), access)
        try change(UUID(), nil, access)
        try change(UUID(), nil, nil, remove: true)
        #expect(throws: (any Error).self) { try change(nil, nil, access) }
        #expect(throws: (any Error).self) { try change(UUID(), nil, nil) }
        #expect(throws: (any Error).self) { try change(UUID(), UUID(), nil, remove: true) }
        #expect(throws: (any Error).self) { try change(UUID(), nil, access, remove: true) }
    }
}
