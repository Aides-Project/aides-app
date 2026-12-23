import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct HostNegotiationTests {
    @Test func registryReviewAndConfirmationAdvertiseLocalCapabilities() async throws {
        let client = ComponentClient(area:nil) { fields in
            #expect(fields["hostCapabilities"] == HostCapability.advertisement)
            return .object([:])
        }
        _ = try await client.request("index")
        _ = try await client.request("install", ["delivery":.string("registry"), "hostCapabilities":.null])
    }

    @Test func requiresBothSidesToUnderstandEveryHostCapability() async throws {
        let area = UUID()
        let page = ComponentJSON.object(["id":.string("page"),"version":.number(1),"enabled":.bool(true),
            "area":.string(area.uuidString),"kind":.string("view"),"entry":.string("panel"),"installation":.string("sample")])
        for (required, advertised, supported) in [
            (ComponentJSON.object(["file":.number(1)]), HostCapability.advertisement, true),
            (.object(["file":.number(1)]), .object(["format":.number(1)]), false),
            (.object(["file":.number(1)]), HostCapability.capabilities(for: "0.8.0"), true),
            (.object(["apple":.number(1)]), HostCapability.capabilities(for: "0.8.0"), false),
            (.object(["apple":.number(1)]), HostCapability.capabilities(for: "0.8.1"), true),
            (.object(["apple":.number(1), "file":.number(1)]), .object(["apple":.number(1)]), false),
            (.object(["apple":.number(2)]), .object(["apple":.number(2)]), false),
            (.object(["unknown":.number(1)]), .object(["unknown":.number(1)]), false),
            (.object(["file":.number(2)]), .object(["file":.number(2)]), false)
        ] {
            var pages = 0
            let client = ComponentClient(area:area) { fields in
                #expect(fields["hostCapabilities"] == HostCapability.advertisement)
                if fields["action"] == .string("catalog") {
                    return .object(["revision":.number(1),"bindings":.array([page]),"hostCapabilities":advertised,
                                    "installations":.array([.object(["id":.string("sample"),"hostRequirements":required])])])
                }
                pages += 1
                return .object([:])
            }
            await client.refresh()
            if supported { _ = try await client.pageRequest("page",binding:page) }
            else {
                await #expect(throws:ComponentPage.Invalid.self) {
                    try await client.pageRequest("page",binding:page)
                }
            }
            #expect(pages == (supported ? 1 : 0))
        }
    }
}
