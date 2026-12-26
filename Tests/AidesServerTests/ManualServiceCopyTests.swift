import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ManualServiceCopyTests {
    private struct Case {
        let component, profile, operation, slot: String
        init(_ component: String, _ profile: String, _ operation: String, _ slot: String) {
            self.component = component
            self.profile = profile
            self.operation = operation
            self.slot = slot
        }

        func resolve(_ grant: DataPurposeGrant, widget: Bool = false, owner: String? = nil, entry: String? = nil,
                     selector: String? = "selected", payload: [String:CJ] = [:],
                     descriptor: [String:CJ] = [:], execution: [String:CJ] = [:]) throws -> DataPurposeGrant {
            let connector = ComponentBinding(area: UUID(), component: UUID().uuidString,
                                             kind: .connector, entry: entry ?? profile)
            let page = ComponentBinding(area: connector.area, component: connector.component,
                                        kind: widget ? .widget : .view, entry: "page")
            let host: [String:CJ] = ["adapter": .string("host"), "version": .int(1), "capability": .string("service"),
                                     "action": .string("create"), "profile": .object(["id": .string(profile)])]
            let op: [String:CJ] = ["id": .string(operation), "connection": .string(profile),
                "availability": .array([.string("view")]), "resources": .array([.string(slot)]),
                "effects": .array([.string("create"), .string("outbound")]),
                "execution": .object(host.merging(execution) { _, new in new })]
            let request: [String:CJ] = ["operation": .string(operation), "source": .string("save"), "readOnly": .bool(false)]
            let definition = CJ.object(["actions": .array([.object(["id": .string("save"), "operation": .string(operation)])])])
            return try ManualServiceCopy.pageGrant(grant, operation: .object(op.merging(descriptor) { _, new in new }),
                binding: connector, page: page, component: owner ?? component, definition: definition,
                payload: .object(request.merging(payload) { _, new in new }), selector: selector)
        }
    }

    private let copies = [
        Case("dropbox", "dropbox", "download", "folder"), Case("photos", "immich", "download", "album"),
        Case("canva", "canva", "export", "service"), Case("documents", "googledocs", "export", "service"),
        Case("spreadsheets", "googlesheets", "export", "service"),
        Case("presentations", "googleslides", "export", "service")
    ]

    private func grant(platform: Set<DataPurpose>? = nil, user: Set<DataPurpose>? = nil,
                       root: Set<DataPurpose>? = nil, expiry: Date = .distantFuture) -> DataPurposeGrant {
        let all = Set(DataPurpose.allCases)
        return DataPurposeGrant(source: "pin", expiresAt: expiry, platform: platform ?? all, user: user ?? all,
                                resource: root ?? all, selection: all, sensitivity: all)
    }

    @Test func explicitManualCopiesRequireBothPurposesAtEveryLayer() throws {
        let live = grant()
        #expect(ManualServiceCopy.permitted(live))
        for route in copies {
            let copy = try route.resolve(live)
            #expect(copy.allowed == [.display, .storage])
            #expect(copy.sources == live.sources && copy.expiresAt == live.expiresAt)
            for insufficient in [grant(platform: [.display]), grant(user: [.display]), grant(root: [.display]),
                                 grant(user: [.storage]), grant(expiry: .distantPast)] {
                #expect(!ManualServiceCopy.permitted(insufficient))
                #expect(throws: ComponentAdapterError.denied) { try route.resolve(insufficient) }
            }
        }
    }

    @Test func rejectsSubstitutionsAndNonHumanRequests() {
        let live = grant()
        for route in copies {
            #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, widget: true) }
            #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, owner: "other") }
            #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, entry: "other") }
            #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, selector: nil) }
            let badPayloads: [[String:CJ]] = [
                ["operation": .string("list")], ["source": .string("notGranted")], ["readOnly": .bool(true)],
                ["chatGesture": .object([:])], ["selectionSource": .object([:])], ["selectionGrant": .string("other")]
            ]
            for payload in badPayloads {
                #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, payload: payload) }
            }
            let badDescriptors: [[String:CJ]] = [
                ["connection": .string("other")], ["resources": .array([.string("other")])],
                ["availability": .array([.string("view"), .string("agent")])], ["effects": .array([.string("read")])]
            ]
            for descriptor in badDescriptors {
                #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, descriptor: descriptor) }
            }
            #expect(throws: ComponentAdapterError.denied) { try route.resolve(live, execution: ["action": .string("read")]) }
        }
    }

    @Test func unrelatedPagesAndComparisonsNeverInheritFileStorage() throws {
        let live = grant()
        let ordinary = [Case("dropbox", "dropbox", "preview", "folder"), Case("photos", "immich", "upload", "album"),
                        Case("canva", "canva", "create", "service"), Case("other", "other", "download", "service"),
                        Case("documents", "googledocs", "list", "service"), Case("time-tracker", "toggl", "compare", "project"),
                        Case("company-research", "sec", "compare", ""), Case("economics", "worldbank", "compare", "")]
        for route in ordinary {
            for widget in [true, false] {
                let result = try route.resolve(live, widget: widget)
                #expect(!result.allowed.contains(.storage))
                #expect(result.allowed.contains(.display))
            }
        }
    }
}
