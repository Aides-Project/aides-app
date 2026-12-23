import AidesCore
import Foundation
import Synchronization
import Testing
@testable import AidesDesktop

@MainActor
final class FakePhotos: PhotosChooser, PhotosLibrary {
    let sample = PhotosFixture()
    let files = FileDeviceSample()
    let roots: AppleFileRoots
    nonisolated let state = Mutex(PhotosAccess(albums: .notDetermined, adding: .notDetermined))
    nonisolated var access: PhotosAccess { state.withLock { $0 } }
    var prompts = [Bool]()
    var cloud = false
    var visionAllowed = false
    var failure: AppleFailure?
    var changed = false
    var revokeAfterRead = false
    var commits = [String]()
    var albumReads = 0
    var source: URL { files.root.appending(path: "Source.jpg") }
    var adapter: ApplePhotosAdapter { ApplePhotosAdapter(roots: roots, library: self, chooser: self) }

    init() {
        roots = AppleFileRoots(vault: files.vault()) { _ in throw AppleFailure.invalid }
        roots.start(workspace: sample.workspace, device: sample.device, protected: { [] })
    }

    func authorize(albums: Bool) async {
        prompts.append(albums)
        state.withLock { $0 = .init(albums: albums ? .authorized : .denied, adding: .authorized) }
    }
    func albums() async throws -> [PhotosAlbum] { albumReads += 1; return [sample.album, sample.second] }
    func check(_ album: PhotosAlbum, asset: PhotosAsset?) async throws {
        guard access.albums == .authorized, [sample.album, sample.second].contains(album) else { throw AppleFailure.revoked }
        if let asset, asset != sample.asset || changed { throw AppleFailure.conflict }
    }
    func page(_ page: PhotosPage, in album: PhotosAlbum) async throws -> (items: [PhotosAsset], more: Bool) {
        try await check(album, asset: nil)
        guard album == sample.album else { throw AppleFailure.unauthorized }
        return ([sample.asset], false)
    }
    func image(_ asset: PhotosAsset, in album: PhotosAlbum) async throws -> PhotosImage? {
        try await check(album, asset: asset)
        if revokeAfterRead { state.withLock { $0 = .init(albums: .denied, adding: .denied) } }
        return cloud ? nil : try PhotosImage(sample.still())
    }
    func commit(_ change: PhotosChange, request: AppleServiceRequest) async throws -> String {
        try await request.check()
        if let failure { throw failure }
        switch change {
        case .save(let image):
            #expect(image.jpeg.range(of: Data("Private Artist".utf8)) == nil)
            #expect(access.adding == .authorized)
        case .createAlbum(let name): #expect(name == "New")
        case .membership(let source, let asset, let target):
            try await check(source, asset: asset)
            #expect(source == sample.album)
            #expect(target == (request.invocation.operation == "addtoalbum" ? sample.second : nil))
        }
        commits.append(request.invocation.operation)
        return request.invocation.operation == "import" ? "submitted" : "verified"
    }
    func album(_ choices: [PhotosAlbum], destination: Bool, expires: Date) async throws -> PhotosAlbum {
        destination ? sample.second : sample.album
    }
    func vision(expires: Date) async throws -> Bool { visionAllowed }
    func file(folder: Bool, expires: Date) async throws -> URL { folder ? files.root : source }
    func photo(_ request: AppleServiceRequest) async throws -> PhotosImage {
        if let failure { throw failure }
        return try PhotosImage(sample.still())
    }
    func cancel() {}

    func request(_ operation: String, _ resource: String, _ fields: [String: ComponentJSON],
                 check: @escaping @Sendable () async throws -> Void = {}) -> AppleServiceRequest {
        .init(invocation: sample.call(operation, fields, resource: resource),
              expires: Date().addingTimeInterval(30), validate: check)
    }
    func pick(_ resource: String, file: Bool = false) -> AppleServiceRequest {
        request("pick", resource, ["source": .string(file ? "file" : "photos")])
    }
    func list(_ resource: String) -> AppleServiceRequest {
        request("list", resource, ["from": .string("2026-01-01"), "to": .string("2026-12-31"), "offset": .number(0)])
    }
    func ref(_ value: ComponentJSON, _ fields: [String: ComponentJSON] = [:]) throws -> [String: ComponentJSON] {
        var result = fields
        guard let id = value["id"], let version = value["version"] else { throw AppleFailure.invalid }
        result["id"] = id
        result["version"] = version
        return result
    }
}

@MainActor
struct ApplePhotosAdapterTests {
    @Test func pickIsEphemeralAndSeparateFromVisionAndPhotoKit() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        fake.state.withLock { $0 = .init(albums: .denied, adding: .denied) }
        #expect(await adapter.status().operations == ["pick", "get", "export"])
        let grant = try await adapter.selectSource(fake.sample.select(["pick", "get"]))
        let resource = grant.resourceID
        let item = try await adapter.execute(fake.pick(resource))
        #expect(item["vision"] == .bool(false))
        let get = fake.request("get", resource, try fake.ref(item, ["mode": .string("preview")]))
        let preview = try await adapter.execute(get)
        #expect(preview["preview"]?.stringValue?.isEmpty == false)
        let classify = fake.request("get", resource, try fake.ref(item, ["mode": .string("classify")]))
        await #expect(throws: AppleFailure.unauthorized) { try await adapter.execute(classify) }
        fake.failure = .cancelled
        await #expect(throws: AppleFailure.cancelled) { try await adapter.execute(fake.pick(resource)) }
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(get) }
        fake.failure = .offline
        await #expect(throws: AppleFailure.offline) { try await adapter.execute(fake.pick(resource)) }
        fake.failure = nil
        let next = try await adapter.execute(fake.pick(resource))
        let nextGet = fake.request("get", resource, try fake.ref(next, ["mode": .string("preview")]))
        adapter.disconnect()
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(nextGet) }
        #expect(fake.prompts.isEmpty && fake.albumReads == 0)
    }

    @Test func onlyAddDoesNotReadLibraryOrClaimSync() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        let grant = try await adapter.selectSource(fake.sample.select(["pick", "import"]))
        #expect(fake.prompts == [false])
        let item = try await adapter.execute(fake.pick(grant.resourceID))
        let save = fake.request("import", grant.resourceID, try fake.ref(item))
        #expect(try await adapter.execute(save) == .object(["status": .string("submitted")]))
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(save) }
        #expect(fake.commits == ["import"] && fake.albumReads == 0)
        await #expect(throws: AppleFailure.unauthorized) {
            try await adapter.selectSource(fake.sample.select(["list"]))
        }
        #expect(fake.prompts == [false])
    }

    @Test func albumRespectsPlaceholdersRevisionsAndRevocation() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        fake.visionAllowed = true
        let resource = try await adapter.selectSource(fake.sample.select(["list", "get"])).resourceID
        let output = try await adapter.execute(fake.list(resource))
        let item = try #require(output["items"]?.arrayValue?.first)
        #expect(item["status"] == .string("unknown") && item["vision"] == .bool(true))
        #expect(!String(decoding: try JSONEncoder().encode(output), as: UTF8.self).contains("private."))
        #expect(fake.prompts == [true])
        let get = fake.request("get", resource, try fake.ref(item, ["mode": .string("preview")]))
        fake.cloud = true
        let pending = try await adapter.execute(get)
        #expect(pending["status"] == .string("cloudOnly") && pending["preview"] == nil)
        fake.cloud = false
        fake.changed = true
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(get) }
        fake.changed = false
        fake.revokeAfterRead = true
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(get) }
        #expect(await adapter.status().operations == ["pick", "get", "export"])
        fake.state.withLock { $0 = .init(albums: .authorized, adding: .authorized) }
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(get) }
    }

    @Test func aReauthorizedLibraryCannotRestoreARevokedSelection() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        let resource = try await adapter.selectSource(fake.sample.select(["list", "get"])).resourceID
        let page = try await adapter.execute(fake.list(resource))
        let item = try #require(page["items"]?.arrayValue?.first)
        let get = fake.request("get", resource, try fake.ref(item, ["mode": .string("preview")]))
        fake.revokeAfterRead = true
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(get) }
        // Access may return before the next capability probe.
        fake.revokeAfterRead = false
        fake.state.withLock { $0 = .init(albums: .authorized, adding: .authorized) }
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(get) }
        let fresh = try await adapter.execute(fake.list(resource))
        let newItem = try #require(fresh["items"]?.arrayValue?.first)
        #expect(newItem["id"] != item["id"])
    }

    @Test func uncertainAlbumWritesCannotBeReissuedWithANewRequestID() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        let resource = try await adapter.selectSource(fake.sample.select(["pick", "import", "list", "removefromalbum"])).resourceID
        let selected = try await adapter.execute(fake.pick(resource))
        let page = try await adapter.execute(fake.list(resource))
        let albumItem = try #require(page["items"]?.arrayValue?.first)
        for (op, item) in [("import", selected), ("removefromalbum", albumItem)] {
            let fields = try fake.ref(item)
            fake.failure = .unknown
            await #expect(throws: AppleFailure.unknown) { try await adapter.execute(fake.request(op, resource, fields)) }
            fake.failure = nil
            await #expect(throws: AppleFailure.conflict) { try await adapter.execute(fake.request(op, resource, fields)) }
        }
        #expect(fake.commits.isEmpty)
    }

    @Test func albumOperationsUseSeparateDestinationAndConsumeHandle() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        let grant = try await adapter.selectSource(fake.sample.select(["list", "addtoalbum", "removefromalbum", "createalbum"]))
        let resource = grant.resourceID
        #expect(grant.label.contains(fake.sample.album.title) && grant.label.contains(fake.sample.second.title))
        #expect(!grant.label.contains(fake.sample.album.identifier))
        let create = fake.request("createalbum", resource, ["name": .string("New")])
        #expect(try await adapter.execute(create)["status"] == .string("verified"))
        for name in ["addtoalbum", "removefromalbum"] {
            let result = try await adapter.execute(fake.list(resource))
            let item = try #require(result["items"]?.arrayValue?.first)
            let change = fake.request(name, resource, try fake.ref(item))
            #expect(try await adapter.execute(change)["status"] == .string("verified"))
            await #expect(throws: AppleFailure.conflict) { try await adapter.execute(change) }
        }
        fake.failure = .unknown
        await #expect(throws: AppleFailure.unknown) { try await adapter.execute(create) }
        #expect(fake.commits == ["createalbum", "addtoalbum", "removefromalbum"])
    }

    @Test func selectedFileExportAndIndependentKeynoteGrant() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        let files = fake.files
        try files.setup()
        defer { files.cleanup() }
        let raw = try fake.sample.still()
        try raw.write(to: fake.source)
        let other = files.root.appending(path: "Other.jpg")
        try IWorkSample.image().write(to: other)
        let resource = try await adapter.selectSource(fake.sample.select(["pick", "export"])).resourceID
        let selected = try await adapter.execute(fake.pick(resource, file: true))
        #expect(selected["source"] == .string("file"))
        let name = "One.jpg"
        let args = try fake.ref(selected, ["name": .string(name)])
        let save = fake.request("export", resource, args)
        #expect(try await adapter.execute(save)["status"] == .string("verified"))
        let copy = files.root.appending(path: name)
        let bytes = try Data(contentsOf: copy)
        #expect(bytes == (try PhotosImage(raw).jpeg))
        #expect(try Data(contentsOf: fake.source) == raw)
        #expect(try Data(contentsOf: other) != bytes)
        await #expect(throws: AppleFailure.conflict) { try await adapter.execute(save) }
        let vault = files.vault()
        let grant = try await vault.load(save.invocation, as: PhotosGrant.self)
        try await vault.discard(grant.grant, device: grant.device)
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(save) }
        #expect(try Data(contentsOf: copy) == bytes)

        let deck = files.root.appending(path: "Silent.key")
        try IWorkArchive.store(SyntheticKeynote.members().map { ($0.key, $0.value) }).write(to: deck)
        let access = try IWorkAccess(vault: vault, protected: { [] })
        let source = AppleSourceRequest(invocation: files.work("selectSource", profile: "apple.keynote"),
                                        actions: ["inspect", "image"], expires: Date().addingTimeInterval(60), validate: {})
        let keynote = try await IWorkBookmark.create(.init(document: deck, image: copy, folder: files.root),
                                                      request: source, target: .keynote, access: access)
        #expect(keynote.image?.name == name)
        #expect(keynote.grant.resource != grant.grant.resource)
        #expect(!keynote.permits(save.invocation))
        try Data(contentsOf: other).write(to: copy)
        #expect(throws: AppleFailure.self) { try keynote.open(source: true, image: true, output: true, protected: []) }
    }

    @Test func revokeExportBeforeWritingAndProtectSource() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        try fake.files.setup()
        defer { fake.files.cleanup() }
        let resource = try await adapter.selectSource(fake.sample.select(["pick", "export"])).resourceID
        let item = try await adapter.execute(fake.pick(resource))
        let args = try fake.ref(item, ["name": .string("Revoked.jpg")])
        let attempts = Mutex(0)
        let save = fake.request("export", resource, args) {
            let count = attempts.withLock { $0 += 1; return $0 }
            if count >= 5 { throw AppleFailure.revoked }
        }
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(save) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fake.files.root.path).isEmpty)
        fake.roots.stop()
        await #expect(throws: AppleFailure.revoked) { try await adapter.execute(fake.pick(resource)) }
    }
}

@MainActor
struct ApplePhotosRegistryTests {
    @Test func pickerRequiresAnInteractiveLeaseAndCannotReplay() async throws {
        let fake = FakePhotos(), sample = fake.sample
        fake.state.withLock { $0 = .init(albums: .denied, adding: .denied) }
        func invoke(_ registry: AppleServiceRegistry, _ call: AppleInvocation) async -> AppleResult {
            await registry.invoke(call, workspace: sample.workspace, device: sample.device,
                                  expires: Date().addingTimeInterval(20)) {}
        }
        for (session, reason) in [(AppleSession.headless, AppleFailure.headless), (.locked, .locked)] {
            let registry = AppleServiceRegistry([fake.adapter], session: { session }, permits: { _, _ in true })
            #expect(await invoke(registry, sample.select(["pick"]).invocation).failure == reason)
        }
        let registry = AppleServiceRegistry([fake.adapter], session: { .interactive }, permits: { _, _ in true })
        #expect(await invoke(registry, sample.select(["list"]).invocation).failure == .unsupported)
        let source = await invoke(registry, sample.select(["pick", "get"]).invocation)
        let resource = try #require(source.value?["resourceID"]?.stringValue)
        let pick = fake.pick(resource).invocation
        let first = await invoke(registry, pick)
        let item = try #require(first.value)
        #expect(await invoke(registry, pick).failure == .conflict)
        let args = try fake.ref(item, ["mode": .string("preview")])
        #expect(await invoke(registry, sample.call("get", args, resource: resource, origin: UUID())).failure == .conflict)
        let preview = await invoke(registry, sample.call("get", args, resource: resource))
        #expect(preview.value?["preview"]?.stringValue?.isEmpty == false)
        registry.suspend()
        #expect(await invoke(registry, sample.call("get", args, resource: resource)).failure == .conflict)
        #expect(fake.prompts.isEmpty && fake.albumReads == 0)
    }

    @Test func cloudPlaceholderIsNeverExportedOrClassified() async throws {
        let fake = FakePhotos(), adapter = fake.adapter
        try fake.files.setup()
        defer { fake.files.cleanup() }
        fake.visionAllowed = true
        let resource = try await adapter.selectSource(fake.sample.select(["list", "get", "export"])).resourceID
        let list = try await adapter.execute(fake.list(resource))
        let item = try #require(list["items"]?.arrayValue?.first)
        fake.cloud = true
        let classify = fake.request("get", resource, try fake.ref(item, ["mode": .string("classify")]))
        let response = try await adapter.execute(classify)
        #expect(response["status"] == .string("cloudOnly") && response["labels"] == nil && response["preview"] == nil)
        let export = fake.request("export", resource, try fake.ref(item, ["name": .string("Cloud.jpg")]))
        await #expect(throws: AppleFailure.offline) { try await adapter.execute(export) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fake.files.root.path).isEmpty)
        #expect(fake.commits.isEmpty)
    }
}
