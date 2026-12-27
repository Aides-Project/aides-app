import AidesCore
import Foundation
import Testing
import SwiftUI
import AppKit
@testable import AidesDesktop

@MainActor
struct ContactDeliveryTests {
    typealias J = ComponentJSON

    @MainActor
    final class Fixture {
        var intercept: ((J) -> J?)?
        let area = UUID(), workspace = UUID(), mac = PairedDevice(name: "Mac A")
        var target: UUID { mac.id }
        var client: ComponentClient!
        var catalog: J = .null
        var pages = [String: J]()
        var source = J.null
        var calls = [J]()
        var detail = J.null
        var online = true
        var locked = false
        var change: (() -> Void)?
        var response: J = .object(["status": .string("ok"), "data": .object([
            "status": .string("verified"), "local": .string(UUID().uuidString), "revision": .string(UUID().uuidString)
        ])])

        func setup(_ mail: String = "imap", root: String? = nil) async throws {
            let id = J.string(area.uuidString)
            var installations = [J](), bindings = [J]()
            let accountID = J.string(UUID().uuidString)
            var account = J.null
            for (name, connector, view, operation) in [
                ("contacts","contacts","contacts","get"), ("calendar","applecalendar","addevent","create"),
                ("email",mail,mail,"localdraft")
            ] {
                let apple = name != "email"
                let profile = apple ? "apple." + name : mail
                let key = J.string(UUID().uuidString), link = J.string(UUID().uuidString)
                let pageID = UUID().uuidString
                let dependency = J.object(["id":.string(view), "requires":.array([.string("connector:" + connector)])])
                var manifest = J.object(["views":.array([dependency])])
                let read = operation == "get"
                let op = J.object([
                    "id":.string(operation), "resources":.array(apple ? [.string("apple")] : []),
                    "execution":.object(["adapter":.string("host"),"capability":.string(apple ? "apple" : "service"),
                        "profile":.object(["id":.string(profile)]),"version":.number(1),"action":.string(read ? "read":"create")]),
                    "availability":.array([.string("view")]),"effects":.array(read ? [.string("read")] : [.string("create"),.string("outbound")]),
                    "input":.object(["type":.string("object"),"additionalProperties":.bool(false)]),
                    "output":.object(["type":.string("object")])
                ]).updating("connection", apple ? nil : .string(mail))
                var definition = J.object(["operations":.array([op])])
                let keys = ["from","to","cc","bcc","replyTo","subject","body","source","sourceTitle","attachments","local","revision"]
                let inputs = Dictionary(uniqueKeysWithValues: keys.map { ($0, J.string("$state." + $0)) })
                pages[pageID] = .object(["actions":.array([.object([
                    "id":.string(operation),"operation":.string(operation),"input":.object(inputs)
                ])])])
                if let root {
                    func load(_ file: String) throws -> J {
                        let url = URL(filePath: root).appending(path: "pkg-" + name + "/component/" + file + ".json")
                        return try JSONDecoder().decode(J.self, from: Data(contentsOf: url))
                    }
                    let folder = URL(filePath: root).appending(path: "pkg-" + name + "/component")
                    let unpacked = try UnpackedComponentFixture(at: folder)
                    manifest = unpacked.manifest
                    definition = try unpacked.connector(connector)
                    pages[pageID] = try load("views/" + view)
                }
                installations.append(.object([
                    "id":key, "generation":.string(UUID().uuidString), "manifest":manifest, "memberAreas":.array([id]),
                    "connectors":.object([connector:definition]), "presentations":.object(["view."+view:.number(4)]),
                    "hostRequirements":.object([apple ? "apple":"service":.number(1)])
                ]))
                let page = J.object(["id":.string(pageID),"area":id,"version":.number(1),"installation":key,
                    "kind":.string("view"),"entry":.string(view),"connector":link,"connectorVersion":.number(2),"enabled":.bool(true)])
                if read { source = page }
                let ops = J.array([.string(operation)])
                var row = J.object(["id":link,"area":id,"version":.number(2),"installation":key,
                    "kind":.string("connector"),"entry":.string(connector),"enabled":.bool(true),"operations":ops])
                if apple {
                    row = row.updating("selectionRestricted",.bool(false)).updating("resources",.array([.string("apple")])).updating("apple",.object([
                        "profile":.string(profile),"actions":ops,"revision":.number(2),"device":.string(target.uuidString),
                        "label":.string("Selected resource")
                    ]))
                } else {
                    let origin = definition.items("connections").first?.text("origin") ?? "https://imap.invalid"
                    account = .object(["id":accountID,"entry":.string(connector),"installation":key,
                        "name":.string("Example"),"declaration":.string(mail),"origin":.string(origin),
                        "method":.string(ComponentMailProfile(rawValue:mail) == nil ? "oauth":"appPassword"),
                        "scopes":.array([.string("mail.draft")])])
                    row = row.updating("connection",accountID)
                }
                bindings += [row,page]
            }
            catalog = .object(["selectionHandoffs":.bool(true),"areaEnabled":.bool(true),"memberships":.bool(true),"revision":.number(1),
                "workspaceID":.string(workspace.uuidString),"hostCapabilities":HostCapability.advertisement,
                "bindings":.array(bindings),"installations":.array(installations),"connections":.array([account])])
            detail = .object(["contact":.object(["id":.string("private-contact"),"name":.string("Private name")]),
                "revision":.string("private-version"),"field":.string("email"),"items":.array([
                    .object(["id":.string("one"),"value":.string("first@example.test")]),
                    .object(["id":.string("two"),"value":.string("second@example.test")])
                ])])
            client = ComponentClient(area:area) { [unowned self] request in
                let value = J.object(request)
                calls.append(value)
                if let result = intercept?(value) { return result }
                switch value.text("action") {
                case "catalog": return catalog
                case "page": return .object(["page":pages[value.text("binding")] ?? .null])
                case "invoke" where value.text("operation") == "get":
                    change?()
                    return .object(["status":.string("ok"),"data":detail])
                case "invoke" where value.text("operation") == "localdraft":
                    return .object(["status":.string("waiting"),"approval":request["requestID"] ?? .null,
                        "summary":.string("Local draft"),"review":.object(["operation":.string("localdraft")]),"pickup":.bool(true)])
                case "approve": return request["allow"] == .bool(false) ? .object(["status":.string("denied")]) : response
                default: Issue.record("Unexpected operation"); return .null
                }
            }
            await client.refresh(force:true)
        }

        func delivery(calendar: Bool = false) throws -> ContactDelivery {
            let address = try #require(ContactAddressSelection(details:detail,selected:detail.items("items")[1],offset:20))
            let target = try #require(client.contactDestinations(from:source).first { ($0.calendar != nil) == calendar })
            return ContactDelivery(client:client,destination:target,selection:address,online:{ [unowned self] in online },
                discover:{ [unowned self] in
                    [AppleDeviceStatus(device:self.target,capabilities:.init(os:"test",version:"0.8.1",
                        session:locked ? .locked:.interactive,services:[
                            AppleServiceStatus(profile:"apple.calendar",access:.authorized,operations:["create"])
                        ]))]
                })
        }
    }

    @Test func oneAddressAndOneApproval() async throws {
        let f = Fixture()
        try await f.setup()
        let delivery = try f.delivery()
        await delivery.confirm(subject:"Subject",body:"Body")
        let pending = try #require(delivery.waiting)
        await delivery.confirm(subject:"Again",body:"")
        let calls = f.calls.filter { $0.text("action") == "invoke" }
        #expect(calls.map { $0.text("operation") } == ["get","localdraft"])
        #expect(calls[0]["input"] == .object(["id":.string("private-contact"),"field":.string("email"),"offset":.number(20)]))
        #expect(calls[0]["binding"] == f.source["id"])
        #expect(calls[1]["binding"] == delivery.destination.view["id"])
        #expect(calls[1]["selectionSource"] == .object([
            "workspace":.string(f.workspace.uuidString), "generation":.string(delivery.destination.sourceGeneration),
            "page":.string(f.source.fieldID), "version":.number(1),
            "connector":.string(delivery.destination.sourceLink.fieldID), "connectorVersion":.number(2)
        ]))
        #expect(calls[1]["input"]?["to"] == .string("second@example.test"))
        #expect(calls[1]["input"]?["subject"] == .string("Subject"))
        #expect(calls[1]["input"]?["body"] == .string("Body"))
        #expect(!calls[1].prettyJSON.contains("private-") && !calls[1].prettyJSON.contains("first@example.test"))
        #expect(calls[1]["input"]?.objectValue?.filter { !["to","body","subject"].contains($0.key) }.values.allSatisfy { $0 == .string("") } == true)
        await delivery.decide(pending,allow:true)
        await delivery.decide(pending,allow:true)
        #expect(delivery.outcome == .saved)
        #expect(f.calls.filter { $0.text("action") == "approve" }.count == 1)
    }

    @Test func olderOrRestrictedSourceCannotTransferToDraft() async throws {
        for legacy in [true,false] {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            if legacy { f.catalog = f.catalog.updating("selectionHandoffs",nil) }
            else {
                f.catalog = f.catalog.updating("bindings",.array(f.catalog.items("bindings").map {
                    $0 == delivery.destination.sourceLink ? $0.updating("selectionRestricted",.bool(true)) : $0
                }))
            }
            await f.client.refresh(force:true)
            #expect(!delivery.current)
            await delivery.confirm(subject:"",body:"")
            #expect(!f.calls.contains { $0.text("action") == "invoke" })
        }
    }

    @Test func noStaleTransfer() async throws {
        for index in 0..<7 {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            switch index {
            case 0: f.detail = f.detail.updating("revision",.string("changed"))
            case 1: f.detail = f.detail.updating("items",.array([]))
            case 2: f.online = false
            case 3: f.change = { [unowned f] in f.catalog = f.catalog.updating("areaEnabled",.bool(false)) }
            case 4: f.change = { [unowned f] in
                f.catalog = f.catalog.updating("installations",.array(f.catalog.items("installations").map {
                    $0.updating("generation",.string(UUID().uuidString))
                }))
            }
            case 5: f.change = { [unowned f] in f.catalog = f.catalog.updating("accountAccess",.object([:])) }
            default: f.pages[delivery.destination.id] = .object(["actions":.array([])])
            }
            await delivery.confirm(subject:"",body:"")
            #expect(delivery.outcome != nil && delivery.waiting == nil)
            #expect(!f.calls.contains { $0.text("operation") == "localdraft" })
        }
    }

    @Test func previewOnlyAndLocked() async throws {
        for locked in [true,false] {
            let f = Fixture()
            try await f.setup()
            f.locked = locked
            let delivery = try f.delivery(calendar:true)
            await delivery.confirm(subject:"Meeting",body:"")
            if locked { #expect(delivery.outcome != .preview("second@example.test")) }
            else { #expect(delivery.outcome == .preview("second@example.test")) }
            #expect(f.calls.compactMap { $0["operation"]?.stringValue } == (locked ? []:["get"]))
            #expect(!f.calls.contains { $0.prettyJSON.contains("second@example.test") })
        }
    }

    @Test func remotePickupDenialAndUnknown() async throws {
        for expected in [ContactDelivery.Outcome.saved,.denied,.unknown] {
            let f = Fixture()
            try await f.setup()
            let delivery = try f.delivery()
            await delivery.confirm(subject:"",body:"")
            let pending = try #require(delivery.waiting)
            if expected == .saved { await delivery.pickup(pending,interval:.milliseconds(1)) }
            else {
                f.response = .object(["status":.string("ok")])
                await delivery.decide(pending,allow:expected == .unknown)
            }
            #expect(delivery.outcome == expected)
            await delivery.confirm(subject:"",body:"")
            #expect(f.calls.filter { $0.text("operation") == "localdraft" }.count == 1)
        }
    }

    @Test func sameAliasCannotRedirectOrBroadenAccess() async throws {
        let f = Fixture()
        try await f.setup()
        let one = try f.delivery()
        let account = try #require(f.catalog.items("connections").first)
        let other = account.updating("id", .string(UUID().uuidString))
        let connector = one.destination.link.updating("id", .string(UUID().uuidString)).updating("connection", other["id"])
        let second = one.destination.view.updating("id", .string(UUID().uuidString)).updating("connector", connector["id"])
        let rows = f.catalog.items("bindings") + [connector, second]
        let candidates = [
            second.updating("area", .string(UUID().uuidString)),
            second.updating("projects", .array([.string(UUID().uuidString)])),
            second.updating("connectorVersion", .number(30)),
            second.updating("enabled", .bool(false))
        ]
        f.catalog = f.catalog.updating("bindings", .array(rows + candidates.map { $0.updating("id", .string(UUID().uuidString)) }))
            .updating("connections", .array([account, other]))
        await f.client.refresh(force:true)
        let choices = f.client.contactDestinations(from: f.source).filter { $0.calendar == nil }
        #expect(Set(choices.map(\.id)) == [one.destination.id,second.fieldID])
        f.catalog = f.catalog.updating("connections", .array([other]))
        await one.confirm(subject:"", body:"")
        #expect(one.waiting == nil && !one.current)
        #expect(!f.calls.contains { $0.text("operation") == "localdraft" })
        #expect(f.client.contactDestinations(from: f.source).filter { $0.calendar == nil }.map(\.id) == [second.fieldID])
    }

    nonisolated static let root = ProcessInfo.processInfo.environment["AIDES_CONTACT_HANDOFF_ROOT"]
    @Test(.enabled(if: Self.root != nil))
    func packageContracts() async throws {
        let root = try #require(Self.root)
        for provider in ["imap","icloud","smtp","icloudsmtp","fastmail","gmail","outlook"] {
            let f = Fixture()
            try await f.setup(provider,root:root)
            let delivery = try f.delivery()
            await delivery.confirm(subject:"",body:"")
            #expect(delivery.waiting != nil)
            let preview = try f.delivery(calendar:true)
            await preview.confirm(subject:"Meeting",body:"")
            #expect(preview.outcome == .preview("second@example.test"))
        }
    }
}

#if DEBUG
extension ContactDeliveryTests {
    nonisolated static let images = ProcessInfo.processInfo.environment["AIDES_HANDOFF_CAPTURE"]
    @Test(.enabled(if: Self.images != nil)) func offscreenReview() async throws {
        let folder = URL(fileURLWithPath: try #require(Self.images))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "handoff-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: defaults)
        let workspace = Workspace()
        try await DesktopLocalization.$shared.withValue(locale) {
            for narrow in [false,true] {
                locale.language = narrow ? .simplifiedChinese : .english
                for calendar in [true,false] {
                    let f = Fixture()
                    try await f.setup(root: Self.root)
                    let delivery = try f.delivery(calendar: calendar)
                    workspace.state.devices = [f.mac]
                    let title = calendar ? L10n.text("Calendar invitation preview") : L10n.text("Email draft")
                    let width: CGFloat = narrow ? 390 : 540
                    let typography = DesktopTypography(ui: narrow ? 18 : 14, content: narrow ? 20 : 16)
                    let content = ContactDeliverySheet(workspace: workspace, delivery: delivery, title: title,
                        destination: calendar ? "Lab Calendar · Mac A · AB12CD34" : "Example · imap · Mac B · AB12CD34")
                        .frame(width: width, height: 520)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, typography)
                        .environment(\.desktopAccent, DesktopAccent(narrow ? .orange : .blue))
                        .environment(\.colorScheme, narrow ? .dark : .light).font(typography.uiFont(.body))
                    let view = NSHostingView(rootView: content)
                    let window = NSWindow(contentRect: NSRect(origin:.zero,size:view.fittingSize),
                                          styleMask:[.titled],backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for:.milliseconds(160))
                    view.layoutSubtreeIfNeeded()
                    #expect(abs(view.bounds.width - width) < 1)
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                    view.cacheDisplay(in:view.bounds,to:image)
                    let data = try #require(image.representation(using:.png,properties:[:]))
                    let name = (calendar ? "calendar" : "email") + (narrow ? "-zh.png" : "-en.png")
                    try data.write(to:folder.appending(path:name))
                    #expect(!f.calls.contains { $0.text("action") != "catalog" })
                }
            }
        }
    }
}
#endif
