import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GitPageAssetsTests {
    @Test func onlyTheAuthorizedRepositoryViewGetsHostAndFolderNames() {
        let connector = UUID(), host = UUID()
        var state = ServerState()
        state.devices = DeviceBoard()
        state.devices?.host = host
        state.devices?.profiles = [DeviceProfile(UUID(), alias: "Client", enabled: true),
                                   DeviceProfile(host, alias: "Work Mac", enabled: false)]
        state.components.directories[connector] = "/synthetic/private/Chosen"
        let git: CJ = .object(["adapter":.string("host"), "capability":.string("command"),
                               "version":.number(1), "profile":.object(["id":.string("git")]),
                               "action":.string("status")])
        func assets(_ execution: CJ, view: Bool = true) -> [String:CJ] {
            state.pageDirectoryAssets(connector: connector, operations: [
                .object(["id":.string("inspect"), "execution":execution])
            ], isView: view)
        }
        state.components.settings[connector] = .object(["operations":.array([.string("other")])])
        #expect(assets(git).isEmpty)
        state.components.settings[connector] = .object(["operations":.array([.string("inspect")])])
        #expect(assets(git) == ["$workspaceHost":.string("Work Mac"), "$directoryName":.string("Chosen")])
        #expect(assets(git,view:false).isEmpty)
        #expect(assets(.object(["adapter":.string("host"), "capability":.string("command"),
                                "version":.number(1), "profile":.object(["id":.string("other")])])).isEmpty)
        let cli: CJ = .object(["adapter":.string("cli")])
        #expect(assets(cli) == ["$directoryName":.string("Chosen")])
        state.devices?.profiles[1].enabled = true
        #expect(assets(cli) == assets(git))
        state.components.directories[connector] = nil
        #expect(assets(git).isEmpty && assets(cli).isEmpty)
    }
}
