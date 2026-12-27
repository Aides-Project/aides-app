import AidesCore
import SwiftUI

struct CanvasSceneView: View {
    let scene: ComponentJSON
    let paused: Bool
    let controller: CanvasSceneController

    var body: some View {
        VStack(spacing: 6) {
            if let reason = controller.failure {
                Image(systemName: "cube.transparent").desktopUIFont(.title2)
                Text(reason.message).multilineTextAlignment(.center)
                if reason != .invalid {
                    Button(L10n.text("Retry 3D preview")) { controller.stop() }.buttonStyle(.desktopFlat)
                }
            } else {
                SceneContainer(scene: scene, paused: paused, controller: controller)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay { if !controller.ready { ProgressView().controlSize(.small) } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.text("Interactive 3D scene"))
                    .accessibilityHint(L10n.text("Drag to rotate or use the camera controls."))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { rotate; zoom }
                    VStack(spacing: 4) {
                        HStack(spacing: 8) { rotate }
                        HStack(spacing: 8) { zoom }
                    }
                }
                .buttonStyle(DesktopIconButtonStyle())
                .disabled(!controller.ready)
            }
        }
        .desktopUIFont(.callout)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var rotate: some View {
        action("arrow.left", "Rotate camera left") { controller.move(x: -0.2) }
        action("arrow.right", "Rotate camera right") { controller.move(x: 0.2) }
        action("arrow.up", "Raise camera") { controller.move(y: 0.2) }
        action("arrow.down", "Lower camera") { controller.move(y: -0.2) }
    }

    @ViewBuilder private var zoom: some View {
        action("minus.magnifyingglass", "Move camera away") { controller.move(zoom: 1.25) }
        action("plus.magnifyingglass", "Move camera closer") { controller.move(zoom: 0.8) }
        action("arrow.counterclockwise", "Reset camera and scene time") { controller.reset() }
    }

    private func action(_ symbol: String, _ label: LocalizedText, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text(label))
        .help(L10n.text(label))
    }
}

private extension SceneFailure {
    var message: String {
        switch self {
        case .invalid: L10n.text("The scene contains unsupported graphics. The summary is still available.")
        case .resources: L10n.text("The 3D renderer is missing or could not be verified.")
        case .limit: L10n.text("Close another 3D preview to view this scene.")
        case .unavailable: L10n.text("WebGL 2 is unavailable or the renderer stopped. The summary is still available.")
        }
    }
}

private struct SceneContainer: NSViewRepresentable {
    let scene: ComponentJSON
    let paused: Bool
    let controller: CanvasSceneController

    func makeCoordinator() -> CanvasSceneController { controller }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        controller.display(scene, paused: paused, in: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: CanvasSceneController) {
        coordinator.detach(nsView)
    }
}
