#if DEBUG
import AidesCore
import SwiftUI

enum CanvasExamples {
    static let area = Area(name: "Studio", icon: .paintbrush, sortOrder: 0)
    static let project = Project(name: "Reading room", areaID: area.id)

    static let homeChat: Chat = {
        var chat = Chat(title: "Plan a reading session", role: .task)
        chat.messages = [
            Message("Help me set up a short reading session for tonight.", role: .user),
            Message("""
            Start with **twenty minutes** and one question you want the reading to answer.

            - Read one section without taking detailed notes.
            - Write down the main idea in your own words.
            - Save one question to revisit tomorrow.
            """, role: .assistant)
        ]
        return chat
    }()

    static let projectChat: Chat = {
        var chat = Chat(title: "Organize reading notes", role: .task, projectID: project.id, areaID: area.id)
        chat.messages = [
            Message("What should go in each reading note?", role: .user),
            Message("Record the source, one useful idea, and any question you want to follow up.", role: .assistant)
        ]
        return chat
    }()

    @MainActor
    static func makeWorkspace() -> Workspace {
        let workspace = Workspace(preview: true)
        workspace.state.areas = [area]
        workspace.state.projects = [project]
        var chats = [homeChat, Chat(title: "Draft a weekly plan", role: .task), projectChat]
        for index in chats.indices {
            chats[index].modelID = workspace.state.settings.defaultModelID
        }
        workspace.state.chats = chats
        return workspace
    }
}

struct WorkspaceCanvas: View {
    var location: WorkspaceLocation = .home
    var page: WorkspacePage?
    var settings: SettingsPane?
    var search = false
    var width: CGFloat = 1_230
    var height: CGFloat = 800

    @ViewState private var workspace = CanvasExamples.makeWorkspace()
    @ViewState private var updates = DesktopUpdates()

    var body: some View {
        WorkspaceView(
            canvasWorkspace: workspace, updates: updates, location: location,
            page: page, settings: settings, search: search
        )
        .aidesCanvasFrame(width: width, height: height)
    }
}

extension View {
    func aidesCanvasFrame(width: CGFloat = 1_230, height: CGFloat = 800) -> some View {
        let typography = DesktopTypography()
        return self
            .buttonStyle(.desktopFlat)
            .desktopColors()
            .menuStyle(.borderlessButton)
            .font(typography.uiFont(.body))
            .environment(\.desktopTypography, typography)
            .environment(\.locale, L10n.locale)
            .frame(width: width, height: height)
    }
}
#endif
