import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

@MainActor struct DeviceSymbolTests {
    @Test func eachFamilyUsesAnAvailableSystemImage() {
        let symbols: [(DeviceDescription.Family?, String)] = [
            (.mini, "macmini"), (.studio, "macstudio"), (.pro, "macpro.gen3"),
            (.iMac, "desktopcomputer"), (.book, "macbook"), (.mac, "desktopcomputer"), (nil, "desktopcomputer")
        ]
        for (family, name) in symbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil)
            #expect(DeviceSymbol.name(for: family) == name)
            #expect(DeviceSymbol.resolve(family, available: { _ in false }) == "desktopcomputer")
        }
        #expect(DeviceSymbol.resolve(.book, available: { $0 == "laptopcomputer" }) == "laptopcomputer")
    }

    @Test func identityOutranksNamesRolesAndConnectivity() throws {
        let studio = UUID(), mini = UUID(), local = UUID(), other = UUID()
        let workspace = Workspace(preview: true)
        workspace.deviceID = local
        workspace.files.board.profiles = [
            .init(studio, alias: "MacBook Pro", now: .distantPast, description: .init(family: .studio)),
            .init(mini, alias: "MacBook Pro", description: .init(family: .mini)),
            .init(local, alias: "Mac Studio", description: .init(family: .pro)),
            .init(other, alias: "Mac mini")
        ]
        #expect(workspace.deviceSymbol(studio) == "macstudio")
        #expect(workspace.deviceSymbol(mini) == "macmini")
        #expect(workspace.deviceSymbol(other) == DeviceSymbol.generic)
        #expect(workspace.deviceSymbol(nil) == DeviceSymbol.generic)
        #expect(workspace.deviceSymbol(UUID()) == DeviceSymbol.generic)
        #expect(workspace.deviceSymbol(local) == DeviceSymbol.current)
        workspace.files.board.profiles.append(.init(studio, alias: "", description: .init(family: .mini)))
        #expect(workspace.deviceSymbol(studio) == DeviceSymbol.generic)
        let unknown = try JSONDecoder().decode(DeviceDescription.self, from: Data(#"{"family":"Future Mac"}"#.utf8))
        #expect(DeviceSymbol.name(for: unknown.family) == DeviceSymbol.generic)
    }

    #if DEBUG
    @Test func remoteHostTracksOnlyTheActiveBoard() {
        let workspace = Workspace(preview: true)
        workspace.previewConnection(.init(mode: .local))
        #expect(workspace.serverDeviceSymbol == DeviceSymbol.current)
        workspace.previewConnection(.init(mode: .remote("https://studio.example.test")))
        workspace.deviceID = UUID()
        #expect(workspace.serverDeviceSymbol == DeviceSymbol.generic)
        let studio = UUID(), mini = UUID()
        workspace.files.board.host = studio
        #expect(workspace.serverDeviceSymbol == DeviceSymbol.generic)
        workspace.files.board.profiles = [
            .init(studio, alias: "mini", now: .distantPast, description: .init(family: .studio)),
            .init(mini, alias: "mini", description: .init(family: .mini))
        ]
        #expect(workspace.serverDeviceSymbol == "macstudio")
        workspace.files.board.host = mini
        #expect(workspace.serverDeviceSymbol == "macmini")
        #expect(workspace.deviceSymbol(studio) == "macstudio")
        workspace.files.stop()
        #expect(workspace.serverDeviceSymbol == DeviceSymbol.generic)
        #expect(workspace.deviceSymbol(studio) == DeviceSymbol.generic)
    }
    #endif
}
