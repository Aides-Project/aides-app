import Foundation
import Testing
@testable import AidesServer

struct HostTerminalOutputTests {
    @Test func splitSequencesInvalidBytesAndBidirectionalOverrides() {
        var stream = TerminalOutput()
        let raw = "A\r\nB\rC\t\u{0}🐚\u{1b}[2m中\u{1b}[0m\u{1b}]0;title\u{7}Z\u{1b}Psecret\u{1b}\\\u{202e}!"
        var text = ""
        for byte in Array(raw.utf8) + [0xff, 0xe2, 0x82] {
            stream.append([byte])
            text += stream.take().text
        }
        stream.finish()
        text += stream.take().text
        #expect(text == "A\nB\nC\t🐚中Z!��")
        #expect(!stream.hasOutput)
    }

    @Test func longSingleLineAndOverflow() {
        var stream = TerminalOutput(capacity: 16_000)
        let line = String(repeating: "🐚", count: 3_999)
        stream.append(Array(line.utf8)[...])
        stream.append(Array("lost data".utf8)[...])
        var output = ""
        for _ in 0..<3 {
            let frame = stream.take()
            #expect(frame.text.utf8.count <= 6_000)
            #expect(frame.truncated)
            output += frame.text
        }
        #expect(output == line)
        #expect(!stream.take().truncated)
        stream.append(Array("new".utf8)[...])
        #expect(stream.take().text == "new")
    }
}
