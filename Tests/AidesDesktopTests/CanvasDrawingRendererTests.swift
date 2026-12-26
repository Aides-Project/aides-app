import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct CanvasDrawingRendererTests {
    private func sample() throws -> ComponentJSON {
        let json = #"""
        {"width":320,"height":160,"duration":4,"background":"#ffffff","nodes":[
          {"shape":"text","text":"波形 · N = 3","size":13,"x":12,"y":20},
          {"shape":"path","points":[[0,50],[160,100],[320,50]],"stroke":"#2244cc","lineWidth":2,"hit":"trace"},
          {"shape":"group","x":40,"y":20,"scale":2,"children":[
            {"shape":"circle","r":7,"fill":"#ff0000","hit":"select","frames":[{"t":0,"x":0,"y":20},{"t":1,"x":120,"y":20}]}
          ]},
          {"shape":"rect","width":9,"height":9,"x":276,"y":56,"fill":"#22ff11"}
        ]}
        """#
        return try JSONDecoder().decode(ComponentJSON.self, from: Data(json.utf8))
    }

    @Test func animatedHitTargetsFollowNestedTransformsAndCamera() throws {
        let renderer = try CanvasDrawingRenderer(sample())
        let size = CGSize(width: 640, height: 320)
        func hit(_ x: CGFloat, _ y: CGFloat, _ viewport: CanvasDrawingRenderer.Viewport = .init()) -> String? {
            renderer.hit(at: CGPoint(x: x, y: y), bounds: size, viewport: viewport)
        }
        #expect(hit(80, 120) == "select")
        #expect(hit(320, 120) == nil)
        #expect(hit(320, 120, .init(fraction: 0.5)) == "select")
        #expect(hit(560, 120, .init(fraction: 1)) == nil) // Inert top layer occludes target.
        #expect(hit(320, 200) == "trace")
        #expect(hit(-1, 120) == nil)
        let viewport = CanvasDrawingRenderer.Viewport(fraction: 0.5)
            .moved(zoom: 2, translation: CGSize(width: 0.25, height: 0))
        #expect(hit(480, 80, viewport) == "select")
        #expect(hit(320, 120, viewport) == nil)
        #expect(renderer.labels == ["波形 · N = 3"])
    }

    @Test func currentPngReflectsPlaybackPauseZoomSeekAndRestart() async throws {
        let controller = CanvasDrawingController()
        let drawing = try sample()
        controller.load(drawing)
        let first = try await controller.png()
        let bitmap = try #require(NSBitmapImageRep(data: first))
        #expect(bitmap.pixelsWide == 320 && bitmap.pixelsHigh == 160)
        let red = try #require(bitmap.colorAt(x: 40, y: 60))
        #expect(red.redComponent > 0.9 && red.greenComponent < 0.1)
        controller.advance(seconds: 2)
        let middle = try await controller.png()
        #expect(controller.viewport.fraction == 0.5)
        #expect(middle != first)
        controller.toggle()
        controller.advance(seconds: 1)
        #expect(try await controller.png() == middle)
        controller.move(zoom: 2)
        let zoomed = try await controller.png()
        #expect(zoomed != middle)
        controller.load(drawing) // Expansion mounts a new surface.
        #expect(try await controller.png() == zoomed)
        controller.seek(1)
        #expect(try await controller.png() != zoomed)
        controller.reset()
        #expect(try await controller.png() == first)
        controller.toggle()
        controller.advance(seconds: 4.5)
        #expect(controller.viewport.fraction == 0.125)
        controller.stop()
        await #expect(throws: (any Error).self) { try await controller.png() }
        controller.load(drawing)
        #expect(try await controller.png() == first)
        controller.load(.object(["nodes": .array([])]))
        await #expect(throws: (any Error).self) { try await controller.png() }
    }

    @Test func narrowNativeViewFitsWithAccessibleFonts() throws {
        let controller = CanvasDrawingController()
        let drawing = try sample()
        controller.load(drawing)
        for locale in ["en", "zh-Hans"] {
            let view = CanvasDrawingView(drawing: drawing, paused: true, controller: controller, send: { _, _ in })
                .environment(\.desktopTypography, DesktopTypography(ui: 20))
                .environment(\.locale, Locale(identifier: locale))
                .frame(width: 230)
            let image = try #require(ImageRenderer(content: view).cgImage)
            #expect(image.width == 230 && image.height >= 115)
        }
    }
}
