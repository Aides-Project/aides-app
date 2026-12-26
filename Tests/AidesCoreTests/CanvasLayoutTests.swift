import AidesCore
import Foundation
import Testing

struct CanvasLayoutTests {
    private func work(_ html: String? = nil, css: String? = nil, svg: String? = nil) -> CanvasWork {
        CanvasWork(title: "Plans", purpose: "Preview", summary: "Options", interaction: "Switch tabs", controls: [
            .init(id: "tab", kind: .tabs, label: "Tabs", options: ["Home", "About"]),
            .init(id: "more", kind: .toggle, label: "More"),
            .init(id: "reset", kind: .button, label: "Reset")
        ], initialState: .object(["tab": .string("Home"), "total": .number(10), "more": .bool(false)]),
        script: "if(event) state[event.id] = event.value; return {state};", html: html, css: css, svg: svg)
    }

    private let validators = CanvasValidators(layout: CanvasValidators.validateLayout)

    @Test func conditionalGridAndBoundControlsUseStateOnly() throws {
        let page = work("""
        <main><h1>设计 &amp; Prototypes</h1><input data-control="tab"/>
        <section class="cards" data-when="tab=Home"><p>Budget</p><output data-key="total"/></section>
        <p data-when="tab=About">Sample</p><button data-control='reset'/></main>
        """, css: ".cards{display:grid;gap:12px;padding:8px;background-color:#eef4fa;color:#223344;border-radius:10px}")
        try page.validate(validators: validators)
        try page.validate(validators: .standard)
        let layout = try CanvasLayout(page)
        #expect(layout.nodes.count == 2)
        guard case let .group(nodes) = layout.nodes[0].content,
              case let .text(title, heading) = nodes[0].content,
              case let .control(tabs) = nodes[1].content,
              case let .control(toggle) = layout.nodes[1].content else {
            Issue.record("Expected a page and the unplaced toggle")
            return
        }
        #expect(title == "设计 & Prototypes" && heading == 1)
        #expect(tabs.kind == .tabs && toggle.id == "more")
        #expect(nodes[2].style.grid && nodes[2].style.gap == 12)
        #expect(nodes[2].style.background == 0xeef4fa)
        #expect(nodes[2].visible(in: page.initialState))
        #expect(!nodes[3].visible(in: page.initialState))
        let state = ComponentJSON.object(["tab": .string("About"), "more": .bool(false)])
        #expect(!nodes[2].visible(in: state))
        #expect(nodes[3].visible(in: state))
        #expect(try CanvasLayout(work()).nodes.count == 3)
    }

    @Test func boundedVectorPrimitives() throws {
        let page = work(svg: """
        <svg viewBox='0 0 320 180'>
        <rect width='320' height='180' fill='#eeeeee'/>
        <circle cx='80' cy='70' r='40' fill='#2277aa'/>
        <line x1='0' x2='120' y1='120' y2='140'/>
        <polygon points='10,20 20,30 10,40' fill='#55aa33'/>
        <polyline points='10,20 20,30 10,40' stroke-width='2'/>
        <text x='20' y='80'>Demo</text>
        </svg>
        """)
        try page.validate(validators: validators)
        try page.validate(validators: .standard)
        let layout = try CanvasLayout(page)
        #expect(layout.vector?.marks.count == 6)
        #expect(layout.vector?.size.width == 320)
    }

    @Test func rejectsActiveContentAndConfusedBindings() {
        for bad in [
            "<!DOCTYPE p [<!ENTITY a SYSTEM 'file:///invalid'>]><p>&a;</p>", "<?xml version='1.0'?><p>X</p>",
            "<iframe src='https://example.invalid'/>", "<img src='file:///invalid'/>", "<script>run()</script>",
            "<input data-control='tab' onclick='go'/>", "<a href='javascript:run()'>Click</a>",
            "<p class='unknown'>X</p>", "<p class='ok' class='ok'>X</p>", "<p>&#65;</p>", "<p>&broken;</p>",
            "<input data-control='total'/>", "<input data-control='tab'/><input data-control='tab'/>",
            "<button data-control='tab'/>", "<input type='password'/>", "<output data-key='missing'/>",
            "<p data-when='more=1'>X</p>", "<p data-when='stranger=Home'>X</p>", "<p>Broken</h2>", "<p>Missing",
            "<div>Mixed<p>X</p></div>", "<div><p>X</p>Extra</div>", "<p>X</p>trailing", "<p>\u{0}X</p>",
            String(repeating: "<div>", count: 8) + "<p>X</p>" + String(repeating: "</div>", count: 8),
            String(repeating: "<p>X</p>", count: 257), "<p>" + String(repeating: "x", count: 4097) + "</p>"
        ] {
            #expect(throws: CanvasValidationError.self) { try work(bad, css: ".ok{display:grid}").validate(validators: validators) }
        }
    }

    @Test func rejectsUnsafeCSSAndSVG() {
        for bad in [
            ".x{color:url(https://invalid)}", "@import 'https://invalid';", ".x{background-color:#222222;position:fixed}",
            ".x{color:#eee}", ".x{padding:999px}", ".x{display:flex}", ".x{gap:0px;gap:8px}",
            ".x{display:block}.x{display:grid}", ".x{color:#fff000} trailing", ".x{background-image:url(file:///invalid)}",
            ".x{padding:1px}*{color:#aaaaaa}", ".x{padding:1px};", ".x{gap:1px"
        ] {
            #expect(throws: CanvasValidationError.self) { try work("<p class='x'>X</p>", css: bad).validate(validators: validators) }
        }
        for bad in [
            "<foreignObject/>", "<use href='file:///invalid'/>", "<image href='http://localhost'/>",
            "<text x='0' y='20' onload='test'>a</text>", "<rect width='3' height='2' fill='url(#t)'/>",
            "<circle cx='0' cy='0' r='NaN'/>", "<rect width='1e9999' height='1'/>", "<polyline points='1 1 1'/>",
            "<line x1='1' y1='0' x2='0' y2='1' stroke='javascript:invalid'/>",
            "<polygon points='" + String(repeating: "0,0 ", count: 2049) + "'/>"
        ] {
            let svg = "<svg viewBox='0 0 320 180'>\(bad)</svg>"
            #expect(throws: CanvasValidationError.self) { try work(svg: svg).validate(validators: validators) }
        }
        #expect(throws: CanvasValidationError.self) {
            try work(svg: "<svg viewBox='0 0 0 0'><circle cx='0' cy='0' r='10'/></svg>").validate(validators: validators)
        }
    }
}
