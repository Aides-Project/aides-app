import AidesCore
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ApprovalMenuTests {
    @Test func explicitApprovalIsScopedToOneDraftAndDoesNotStartAnOperation() async throws {
        let workspace = Workspace(preview: true)
        let first = Chat(title: "Synthetic", role: .task)
        let other = Chat(title: "Elsewhere", role: .task)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first)
        #expect(workspace.approvalMode(for: first) == .ask)
        await workspace.chooseApproval(.full, for: first, confirmed: true)
        #expect(workspace.approvalMode(for: first) == .full)
        #expect(workspace.approvalMode(for: other) == .ask)
        #expect(workspace.projectSelections.isEmpty)
        await workspace.chooseApproval(.delegate, for: first)
        #expect(workspace.approvalMode(for: first) == .delegate)
        await workspace.chooseApproval(.ask, for: first)
        #expect(workspace.draftApprovals.isEmpty)
    }

    @Test func openFormIsInvalidatedByAnotherClientsPolicyOrBindingChange() async throws {
        let workspace = Workspace(preview: true)
        let model = try #require(workspace.state.chatModels.first(where: { $0.kind == .mlx }))
        let binding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        let area = UUID()
        var project = Project(name: "Fixture", areaID: area)
        project.checkBinding = binding
        workspace.state.projects.append(project)
        let chat = Chat(title: "Review", role: .task, projectID: project.id, areaID: area)
        let selection = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area, binding: binding,
                                         mode: .ask, policy: nil, runCheck: true, report: nil)
        #expect(workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.delegate, for: chat)
        #expect(!workspace.canUse(selection, for: chat, model: model))
        await workspace.chooseApproval(.ask, for: chat)
        var remote = chat
        remote.approval = ApprovalSetting(.ask)
        workspace.state.chats = [remote]
        #expect(!workspace.canUse(selection, for: chat, model: model))
        workspace.state.chats = [chat]
        workspace.state.projects[0].checkBinding = nil
        #expect(!workspace.canUse(selection, for: chat, model: model))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func approvalTriggerFitsItsFullLabelWithoutExtraIcons() async throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Preview", role: .task)
        for mode in ApprovalMode.allCases {
            await workspace.chooseApproval(mode, for: chat, confirmed: true)
            for scheme in [ColorScheme.light, .dark] {
                for size in [13, 15, 20] {
                    let type = DesktopTypography(ui: size)
                    let menu = ApprovalMenu(workspace: workspace, chat: chat, model: nil)
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, scheme)
                    let image = try #require(ImageRenderer(content: menu).cgImage)
                    let label = Text(verbatim: L10n.text(mode.label)).font(type.uiFont(.body))
                    let text = try #require(ImageRenderer(content: label).cgImage)
                    #expect((11...13).contains(image.width - text.width))
                    #expect((28...36).contains(image.height))
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func modelTruncatesBeforeTheToolbarWraps() throws {
        for language in [AppLanguage.english, .simplifiedChinese] {
            for size in [13, 15, 20] {
                let type = DesktopTypography(ui: size)
                for mode in ApprovalMode.allCases {
                    let title = L10n.lookup(mode.label.key, language: language)
                    let empty = L10n.lookup("Choose model", language: language)
                    for model in [empty, String(repeating: "gpt-example-standard-", count: 6)] {
                        let toolbar = ChatComposerToolbar(minimumModelWidth: type.uiSize * 7.5) {
                            HStack(spacing: 2) {
                                Image(systemName: "plus").frame(width: 30, height: 28)
                                Image(systemName: "book.and.wrench").frame(width: 28, height: 28)
                                ChatToolbarSelector(title: title) {}.fixedSize()
                            }
                            ChatToolbarSelector(title: model) {}
                            Button {} label: { Image(systemName: "paperplane.fill") }
                                .buttonStyle(ChatSendButtonStyle())
                        }
                        .environment(\.desktopTypography, type)
                        for width in [240, 490, 712] {
                            let view = toolbar.frame(width: CGFloat(width))
                            let image = try #require(ImageRenderer(content: view).cgImage)
                            #expect(image.width == width)
                            if width > 240 {
                                #expect(image.height == 32)
                            } else if model != empty {
                                #expect(image.height == 64)
                            }
                        }
                    }
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_RENDER"] != nil))
    func chatPaperUsesPointSpacingAndFadesBehindTheReadingColumn() throws {
        for scheme in [ColorScheme.light, .dark] {
            for scale in [CGFloat(1), 2] {
                let view = ChatPaper()
                    .frame(width: 264, height: 224)
                    .environment(\.displayScale, scale)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = scale
                let pixels = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
                func sample(_ x: Int) throws -> CGFloat {
                    let color = pixels.colorAt(x: x * Int(scale), y: 112 * Int(scale))
                    return try #require(color?.usingColorSpace(.sRGB)).redComponent
                }
                let edge = try sample(12)
                let neighbor = try sample(36)
                let center = try sample(132)
                let paper = try sample(24)
                #expect(scheme == .light ? edge < paper : edge > paper)
                #expect(abs(edge - paper) > abs(neighbor - paper))
                #expect(abs(neighbor - paper) > abs(center - paper))
            }
        }
    }
}
