import Foundation
import Testing
@testable import AidesServer

extension HostTerminalTests {
    @Test func tailAndSequentialReaderSeeTheSameSanitizedTextIndependently() async throws {
        try await isolated { terminal, root in
            let clean = String(repeating: "🌱叶abcdef", count: 1_200)
            let source = "\u{1b}]0;hidden\u{7}\u{1b}[31m" + clean + "\u{1b}[0m"
            try Data(source.utf8).write(to: root.appending(path: "messages"))
            let first = try await terminal.start(command: "/bin/cat messages")
            var tail = try await terminal.scrollback(id: first.id, offset: nil)
            let deadline = ContinuousClock.now + .seconds(3)
            while tail.endOffset < clean.utf8.count {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
                tail = try await terminal.scrollback(id: first.id, offset: nil)
            }
            let head = try await terminal.scrollback(id: first.id, offset: 0)
            #expect(head.offset == 0 && head.firstOffset == 0)
            #expect(head.text.utf8.elementsEqual(clean.utf8.prefix(head.nextOffset)))
            #expect(tail.text.utf8.elementsEqual(clean.utf8.dropFirst(tail.offset)))
            #expect(tail.nextOffset == clean.utf8.count && tail.text.utf8.count <= 6_000)
            for bad in [-1, 2, clean.utf8.count + 1, Int.max] {
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.scrollback(id: first.id, offset: bad)
                }
            }
            let (all, code) = try await collect(terminal, first)
            #expect(all.utf8.elementsEqual(clean.utf8))
            #expect(code == 0)
            let again = try await terminal.scrollback(id: first.id, offset: head.nextOffset)
            #expect(again.text.utf8.elementsEqual(clean.utf8.dropFirst(head.nextOffset).prefix(again.text.utf8.count)))
            let other = HostTerminal(directory: root)
            await #expect(throws: TerminalAccessError.missing) {
                try await other.scrollback(id: first.id, offset: nil)
            }
            await terminal.close()
            await #expect(throws: TerminalAccessError.closed) {
                try await terminal.scrollback(id: first.id, offset: nil)
            }
        }
    }

    @Test func rotatingScrollbackDetectsGapsAfterSequentialOverflow() throws {
        var output = TerminalOutput()
        let source = Array((String(repeating: "页🌱a日b", count: 70_001) + "FINAL").utf8)
        for start in stride(from: 0, to: source.count, by: 8_191) {
            output.append(source[start..<min(source.count, start + 8_191)])
        }
        output.finish()
        let last = try output.scrollback(offset: nil)
        #expect(last.firstOffset > 0 && last.endOffset == source.count)
        #expect(last.endOffset - last.firstOffset <= 128 * 1024)
        #expect(last.text.hasSuffix("FINAL") && last.nextOffset == source.count)
        #expect(throws: TerminalAccessError.invalid) { try output.scrollback(offset: 0) }
        var current = last.firstOffset
        var pages = [UInt8]()
        while current < last.endOffset {
            let page = try output.scrollback(offset: current)
            try #require(page.offset == current && page.nextOffset > current)
            #expect(page.text.utf8.count == page.nextOffset - current)
            #expect(page.text.utf8.count <= 6_000)
            pages.append(contentsOf: page.text.utf8)
            current = page.nextOffset
        }
        let exact = source[last.firstOffset...].elementsEqual(pages)
        #expect(exact)
        let empty = try output.scrollback(offset: current)
        #expect(empty.text.isEmpty && empty.offset == current && empty.nextOffset == current)
        var first = [UInt8]()
        while output.hasOutput {
            let frame = output.take()
            #expect(frame.truncated)
            first.append(contentsOf: frame.text.utf8)
        }
        #expect(first.count < last.firstOffset)
        #expect(first.elementsEqual(source.prefix(first.count)))
    }

    @Test func realNoisyJobKeepsTheFinalErrorAfterUnattendedOutput() async throws {
        try await isolated { terminal, root in
            let log = String(repeating: "🌱叶 abc\n", count: 61_000)
            try Data(log.utf8).write(to: root.appending(path: "build.log"))
            let job = try await terminal.start(command: "/bin/cat build.log; printf 'FAIL-42' >&2; exit 42")
            let deadline = ContinuousClock.now + .seconds(5)
            var tail = try await terminal.scrollback(id: job.id, offset: nil)
            while !tail.text.hasSuffix("FAIL-42") {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(20))
                tail = try await terminal.scrollback(id: job.id, offset: nil)
            }
            #expect(tail.endOffset == log.utf8.count + 7)
            #expect(tail.firstOffset > 0 && tail.text.utf8.count <= 6_000)
            let (prefix, code) = try await collect(terminal, job)
            #expect(code == 42)
            #expect(prefix.utf8.count < tail.firstOffset)
            #expect(log.utf8.starts(with: prefix.utf8))
            let again = try await terminal.scrollback(id: job.id, offset: tail.offset)
            #expect(again.text == tail.text)
        }
    }

    #if DEBUG
    @Test func lateControllerObservationKeepsOneSessionAndItsOutput() async throws {
        try await isolated { terminal, root in
            // Keep the real, paired launcher, PTY and shell. Hide only the
            // foreground observation past the old three-second cutoff.
            let first = try await TerminalProcess.$hideForegroundGroup.withValue(true) {
                try await terminal.start(command: """
                    printf 'once\\n' >> launches
                    while [[ ! -e proceed ]]; do /bin/sleep 0.05; done
                    stty -echo
                    printf ready
                    IFS= read -r value
                    printf ' received=%s' "$value"
                    exit 23
                    """)
            }
            try #require(first.running && first.starting && first.text.isEmpty)
            await #expect(throws: TerminalAccessError.busy) {
                try await terminal.write(id: first.id, input: "premature\n")
            }
            try Data().write(to: root.appending(path: "proceed"))
            let ready = try await terminal.read(id: first.id, waitSeconds: 5)
            try #require(ready.running && !ready.starting && ready.id == first.id && ready.text == "ready")
            let reply = try await terminal.write(id: first.id, input: "teal\n")
            #expect(reply.id == first.id)
            let (tail, code) = try await collect(terminal, reply)
            #expect(tail == " received=teal" && code == 23)
            let page = try await terminal.scrollback(id: first.id, offset: 0)
            #expect(page.text == "ready received=teal")
            #expect(try Data(contentsOf: root.appending(path: "launches")) == Data("once\n".utf8))
        }
    }

    @Test func startupStillHonorsSessionExpiryAndCancellation() async throws {
        try await TerminalProcess.$hideForegroundGroup.withValue(true) {
            try await isolated(timeout: .seconds(1)) { terminal, _ in
                let frame = try await terminal.start(command: "exec /bin/sleep 15")
                #expect(!frame.running && frame.exitCode == 124 && frame.text.isEmpty)
            }
            try await isolated { terminal, _ in
                let launch = Task { try await terminal.start(command: "exec /bin/sleep 15") }
                let deadline = ContinuousClock.now + .seconds(2)
                while await terminal.retainedIDs().isEmpty {
                    try #require(ContinuousClock.now < deadline)
                    try await Task.sleep(for: .milliseconds(10))
                }
                launch.cancel()
                await #expect(throws: CancellationError.self) { try await launch.value }
                let id = try #require(await terminal.retainedIDs().first)
                let stopped = try await terminal.read(id: id)
                #expect(!stopped.running && stopped.exitCode != nil)
            }
        }
    }
    #endif
}
