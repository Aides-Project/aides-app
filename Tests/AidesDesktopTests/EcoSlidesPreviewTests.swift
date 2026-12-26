import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcoSlidesPreviewTests {
    private let area = UUID()
    private let installation = UUID().uuidString
    private let accountID = UUID().uuidString
    private let service = ComponentJSON.string("googleslides")
    private let origin = ComponentJSON.string("https://slides.googleapis.com")
    private let name = ComponentJSON.string("thumbnail")
    private var action: ComponentJSON { .object(["id":name,"operation":name]) }

    private var account: ComponentJSON {
        .object(["id":.string(accountID),"installation":.string(installation),"entry":service,
                 "method":.string("oauth"),"origin":origin,"declaration":service,
                 "scopes":.array([.string("file")]),"serviceOperations":.array([name])])
    }
    private var binding: ComponentJSON {
        .object(["id":.string("connector"),"kind":.string("connector"),"area":.string(area.uuidString),
                 "entry":service,"connection":.string(accountID),"installation":.string(installation),
                 "resources":.array([.string("AbC_123")]),"operations":.array([name]),
                 "version":.number(1),"enabled":.bool(true)])
    }
    private var operation: ComponentJSON {
        .object(["id":name,"execution":.object(["adapter":.string("host"),"version":.number(1),
            "capability":.string("service"),"action":.string("read"),"profile":.object(["id":service])]),
            "availability":.array([.string("view")]),"resources":.array([.string("service")]),
            "connection":service,"output":.object(["properties":.object(["preview":.object(["type":.string("object")])])])])
    }
    private var image: ComponentJSON {
        .object(["name":.string("slide.png"),"mediaType":.string("image/png"),"kind":.string("staged"),
                 "size":.number(128),"preview":.object(["width":.number(1),"height":.number(1),
                 "page":.number(1),"pages":.number(1),"type":.string("bitmap"),"rgbx":.string("AQID/w==")])])
    }

    private func setup(_ connector: ComponentJSON, _ user: ComponentJSON, _ op: ComponentJSON,
                       entry: String = "slides") async -> (ComponentClient,ComponentJSON) {
        let view = ComponentJSON.object(["id":.string("view"),"kind":.string("view"),"entry":.string(entry),
            "area":.string(area.uuidString),"installation":.string(installation),"connector":.string("connector"),
            "connectorVersion":.number(1),"version":.number(1),"enabled":.bool(true)])
        let definition = ComponentJSON.object(["connections":.array([.object(["id":service,"origin":origin])]),
            "operations":.array([op]),"resources":.array([.object(["id":.string("service"),"type":.string("directory")])])])
        let package = ComponentJSON.object(["id":.string(installation),"manifest":.object(["id":.string("presentations")]),
            "connectors":.object(["googleslides":definition])])
        let catalog = ComponentJSON.object(["revision":.number(1),"installations":.array([package]),
            "connections":.array([user]),"bindings":.array([view,connector])])
        let client = ComponentClient(area:area) { _ in catalog }
        await client.refresh()
        return (client,view)
    }

    @Test func onlyTheCurrentOriginCanConsumeOneProjectedBitmap() async throws {
        let (client,page) = await setup(binding,account,operation)
        #expect(client.isDrivePreview(action,page:page))
        #expect(client.storageRead(action,page:page))
        #expect(!client.storageRead(action.updating("id",.string("automatic")),page:page))
        let epoch = client.epoch
        var output = image
        let item = try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:epoch)
        guard case .thumbnail(let bitmap,1,1) = item.content else { Issue.record(); return }
        #expect(bitmap.width == 1 && bitmap.height == 1)
        #expect(output == .null)
        #expect(client.permitsOpenBitmap(item,page:page))
        for bad in [image.updating("mediaType",.string("image/jpeg")), image.updating("name",.string("other.png")),
                    image.updating("handle",.string("hidden")), image.updating("contentUrl",.string("hidden")),
                    image.updating("preview",image["preview"]?.updating("text",.string("private")))] {
            var forged = bad
            #expect(throws:ServerError.self) {
                try client.consumeFilePreview(&forged,action:action,page:page,submittedEpoch:epoch)
            }
        }
        client.invalidate()
        #expect(!client.permitsOpenBitmap(item,page:page))
        var late = image
        #expect(throws:CancellationError.self) {
            try client.consumeFilePreview(&late,action:action,page:page,submittedEpoch:epoch)
        }
    }

    @Test func requiresHumanOAuthSinglePickedFileAndLiveDisplayGrant() async {
        let cases = [(binding,account.updating("id",.string(UUID().uuidString)),operation),
                     (binding,account.updating("origin",.string("https://www.googleapis.com")),operation),
                     (binding,account.updating("declaration",.string("googleslidesagent")),operation),
                     (binding,account.updating("scopes",.array([.string("read")])),operation),
                     (binding,account.updating("serviceOperations",.array([])),operation),
                     (binding.updating("resources",.array([.string("root")])),account,operation),
                     (binding.updating("resources",.array([.string("A"),.string("B")])),account,operation),
                     (binding.updating("dataPurposes",.array([])),account,operation),
                     (binding.updating("resourcePurposes",.object(["abc_123":.array([.string("display")])])),account,operation),
                     (binding.updating("version",.number(2)),account,operation),
                     (binding,account,operation.updating("availability",.array([.string("agent"),.string("view")])))]
        for (connector,user,op) in cases {
            let (client,page) = await setup(connector,user,op)
            #expect(!client.storageRead(action,page:page))
            var output = image
            #expect(throws:ServerError.self) {
                try client.consumeFilePreview(&output,action:action,page:page,submittedEpoch:client.epoch)
            }
        }
        let (client,page) = await setup(binding,account,operation,entry:"editor")
        #expect(!client.storageRead(action,page:page))
    }
}
