import Foundation
import Testing
@testable import AidesServer

struct EcoE03ProjectionTests {
    let target = "p:{33f8a242-7c33-4bb2-90c5-8425a68cc5bf}{40}"
    func parse(_ content: String) throws -> OneNotePage {
        try OneNotePage(Data("<!DOCTYPE html><html><head><title>T</title></head><body><div>\(content)</div></body></html>".utf8))
    }

    @Test func selectOnlyPlainParagraphs() throws {
        let page = try parse("""
          <p id="\(target)">A &amp; B<br />会议</p>
          <p><a href="https://invalid.example">label</a></p>
          <table><tr><td><p id="\(target.replacingOccurrences(of:"40}",with:"41}"))">cell</p></td></tr></table>
          <object data="https://invalid.example">file</object><img src="https://invalid.example" />
          """)
        #expect(page.mediaCount == 2)
        #expect(page.blocks.map(\.text) == ["A & B\n会议","label","cell"])
        #expect(try page.replacing("0",previous:"A & B\n会议") == target)
        #expect(throws: (any Error).self) { try page.replacing("0",previous:"earlier") }
        #expect(throws: (any Error).self) { try page.replacing("1",previous:"label") }
        #expect(throws: (any Error).self) { try page.replacing("2",previous:"cell") }
    }

    @Test func hostileOrAmbiguousContentFailsClosed() throws {
        for content in ["<p onclick='x'>unsafe</p>","<script>x</script>","<iframe/>","<!ENTITY x 'text'>",
                        "<p id='x'/><p id='x'/>","<p>broken","<p>a&#x202E;b</p>"] {
            #expect(throws: (any Error).self) { try parse(content) }
        }
    }

    @Test func verifySingleChangeAndPreserveSiblings() throws {
        let before = try parse("<p>One</p><img/><p>Two</p>")
        #expect(try before.verifies(parse("<p>One</p><img/><p>New</p><p>Two</p>"),ordinal:nil,text:"New"))
        #expect(try before.verifies(parse("<p>One</p><img/><p>New</p>"),ordinal:"1",text:"New"))
        #expect(try !before.verifies(parse("<p>One</p><p>New</p>"),ordinal:"1",text:"New"))
        #expect(try !before.verifies(parse("<p>One</p><img/><p>New</p><p>Two</p><p>New</p>"),ordinal:nil,text:"New"))
    }
}
