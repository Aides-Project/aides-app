import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct EcosystemFilePickerTests {
    @Test func oneFilePerAccountAndNoWriteUpgrade() throws {
        typealias CJ = ComponentJSON
        for product in GoogleOfficeFile.allCases {
            let area = UUID(), installation = CJ.string(UUID().uuidString), accountID = CJ.string(UUID().uuidString)
            let account = CJ.object(["id":accountID,"installation":installation,"entry":.string(product.rawValue),
                                     "serviceOperations":.array([.string("read"),.string("write"),.string("create")])])
            let scope = EcosystemPickerScope(workspace:.string(UUID().uuidString),area:area,account:account,
                                             product:product,revision:3,epoch:UUID())
            let value = CJ.object(["area":.string(area.uuidString),"installation":installation,"connection":accountID,
                                   "entry":.string(product.rawValue),"operations":.array([.string("read")]),
                                   "resources":.array([.string("Id_1")])])
            let result = CJ.object(["editable":.bool(false),"selectedID":.string("Id_1"),"operations":.array([.string("read")])])
            var draft = BindingDraft(existing:value)
            #expect(!EcosystemFilePicker.valid(draft,account:account))
            let callback = product.callback + "?picked_file_ids=Id_1"
            #expect(throws:ServerError.self) { try EcosystemPickedFile(result,scope:scope,callback:callback + ",Id_2") }
            draft.ecosystemFile = try EcosystemPickedFile(result,scope:scope,callback:callback)
            #expect(EcosystemFilePicker.valid(draft,account:account))
            #expect(!EcosystemFilePicker.valid(draft,account:account.updating("id",.string(UUID().uuidString))))
            draft.value = value.updating("operations",.array([.string("write")]))
            #expect(!EcosystemFilePicker.valid(draft,account:account))
            draft.value = value.updating("resources",.array([.string("ID_1")]))
            #expect(!EcosystemFilePicker.valid(draft,account:account))
            draft.value = value.updating("operations",.array([.string("create")])).updating("resources",.array([]))
            #expect(EcosystemFilePicker.valid(draft,account:account) == !product.agent)
        }
    }
}
