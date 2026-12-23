import AidesCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesDesktop

struct PhotosFixture {
    let workspace = UUID(), device = UUID(), origin = UUID(), area = UUID()
    let installation = UUID(), binding = UUID(), generation = UUID()
    let album = PhotosAlbum(identifier: "private.album", title: "Summer", canAdd: true, canRemove: true)
    let second = PhotosAlbum(identifier: "private.other", title: "Winter", canAdd: true, canRemove: false)
    let asset = PhotosAsset(identifier: "private.photo", modified: Date(), date: Date(), width: 9, height: 5)

    func call(_ operation: String, _ input: [String: ComponentJSON], resource: String = "",
              origin: UUID? = nil, generation: UUID? = nil, project: UUID? = nil, approved: Bool = true) -> AppleInvocation {
        let mutation = AppleRoute.resolve(profile: "apple.photos", operation: operation)?.requiresApproval == true
        return .init(workspace: workspace, origin: origin ?? self.origin, host: nil, approver: approved && mutation ? device : nil,
                     target: device, area: area, project: project, component: "photos", installation: installation,
                     binding: binding, generation: generation ?? self.generation, resource: resource,
                     profile: "apple.photos", operation: operation, input: .object(input), mutation: mutation,
                     authorization: operation == "selectSource")
    }

    func select(_ actions: [String]) -> AppleSourceRequest {
        let call = call("selectSource", ["actions": .array(actions.map(ComponentJSON.string))])
        return .init(invocation: call, actions: actions, expires: Date().addingTimeInterval(60), validate: {})
    }

    func still() throws -> Data {
        let ctx = try #require(CGContext(data: nil, width: 9, height: 5, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 1, green: 0.2, blue: 0.5, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 9, height: 5))
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let info: [CFString: Any] = [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45.2,
                                                                     kCGImagePropertyGPSLatitudeRef: "N"],
                                     kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Private Artist"]]
        CGImageDestinationAddImage(writer, try #require(ctx.makeImage()), info as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        return data as Data
    }
}

struct ApplePhotosContractTests {
    let fixture = PhotosFixture()

    @Test func routesAndStrictInputs() throws {
        #expect(Set(PhotosGrant.operations) == Set(AppleRoute.all.filter { $0.profile == "apple.photos" }.map(\.operation)))
        _ = try PhotosOperation(fixture.call("pick", ["source": .string("photos")]))
        #expect(throws: AppleFailure.unauthorized) {
            try PhotosOperation(fixture.call("pick", ["source": .string("file")], approved: false))
        }
        #expect(throws: AppleFailure.invalid) { try PhotosOperation(fixture.call("pick", ["source": .string("album")])) }
        #expect(throws: AppleFailure.invalid) {
            try PhotosOperation(fixture.call("createalbum", ["name": .string("valid"), "destination": .string("x")]))
        }
        for name in [".jpg", "../a.jpg", "a.key", "a\u{202e}.jpg"] {
            #expect(throws: AppleFailure.invalid) {
                try PhotosOperation(fixture.call("export", ["name": .string(name), "version": .string(UUID().uuidString),
                                                             "id": .string(UUID().uuidString)]))
            }
        }
    }

    @Test func boundedUTCDays() throws {
        let leap = try PhotosPage("2024-01-01", "2024-12-31", offset: 20)
        #expect(leap.end.timeIntervalSince(leap.start) == 366 * 86400)
        #expect(throws: AppleFailure.invalid) { try PhotosPage("2024-01-01", "2025-01-01", offset: 0) }
        #expect(throws: AppleFailure.invalid) { try PhotosPage("2023-02-29", "2023-03-01", offset: 0) }
        #expect(throws: AppleFailure.invalid) { try PhotosPage("2023-02-22", "2023-03-01", offset: -1) }
    }

    @Test func albumPermissionAndTicketIsolation() throws {
        for invalid in [["addtoalbum"], ["get"], ["import"], ["export", "import"], ["pick", "pick"]] {
            #expect(throws: AppleFailure.invalid) { try PhotosGrant.validate(fixture.select(invalid)) }
        }
        #expect(throws: AppleFailure.unauthorized) {
            try PhotosGrant(fixture.select(["list", "addtoalbum"]), album: fixture.album, destination: fixture.album,
                            folder: nil, vision: false)
        }
        let grant = try PhotosGrant(fixture.select(["list", "get"]), album: fixture.album, destination: nil, folder: nil, vision: true)
        let ticket = PhotosTicket(grant: grant.grant, origin: fixture.origin, project: nil, source: .album, asset: fixture.asset, image: nil)
        let ref = PhotosSelection(id: ticket.id, version: ticket.version)
        let resource = grant.grant.resource.uuidString
        let call = fixture.call("get", [:], resource: resource)
        try ticket.resolve(ref, grant: grant, call: call)
        #expect(throws: AppleFailure.conflict) { try ticket.resolve(ref, grant: grant, call: call, now: ticket.expires) }
        for wrong in [fixture.call("get", [:], resource: resource, origin: UUID()),
                      fixture.call("get", [:], resource: resource, generation: UUID()),
                      fixture.call("get", [:], resource: resource, project: UUID()),
                      fixture.call("export", [:], resource: resource)] {
            #expect(throws: AppleFailure.conflict) { try ticket.resolve(ref, grant: grant, call: wrong) }
        }
        let data = try JSONEncoder().encode(ticket.output(status: "unknown", vision: true))
        #expect(!String(decoding: data, as: UTF8.self).contains("private"))
    }

    @Test func approvalDoesNotExtendSelectionOrBypassRevocation() async throws {
        let grant = try PhotosGrant(fixture.select(["pick", "import"]), album: nil, destination: nil, folder: nil, vision: false)
        let ticket = PhotosTicket(grant: grant.grant, origin: fixture.origin, project: nil, source: .photos, asset: nil, image: nil)
        let call = fixture.call("import", [:], resource: grant.grant.resource.uuidString)
        let short = Date().addingTimeInterval(45)
        for expiry in [Date.distantFuture, short] {
            let request = ticket.limiting(.init(invocation: call, expires: expiry) { throw AppleFailure.revoked })
            #expect(request.expires == min(ticket.expires, expiry))
            #expect(request.invocation == call)
            await #expect(throws: AppleFailure.revoked) { try await request.check() }
        }
    }

    @Test func pixelOnlyPreviewAndKeynoteHandoff() throws {
        let raw = try fixture.still()
        let jpeg = try PhotosImage(raw)
        let preview = try #require(jpeg.project(.preview)["preview"]?.stringValue)
        let bytes = try #require(Data(base64Encoded: preview))
        func props(_ data: Data) throws -> [CFString: Any] {
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        }
        #expect(try props(raw)[kCGImagePropertyGPSDictionary] != nil)
        for clean in [jpeg.jpeg, bytes] {
            #expect(try props(clean)[kCGImagePropertyGPSDictionary] == nil)
            #expect(clean.range(of: Data("Private Artist".utf8)) == nil)
            #expect(try !IWorkFormat.png(clean, suffix: "jpg").isEmpty)
        }
        #expect(throws: AppleFailure.tooLarge) { try PhotosImage.checkSize(width: 12000, height: 9000) }
        #expect(throws: AppleFailure.tooLarge) { try PhotosImage(Data(repeating: 1, count: PhotosImage.maxBytes + 1)) }
        #expect(throws: AppleFailure.invalid) { try PhotosImage(Data("not a photo".utf8)) }
    }
}
