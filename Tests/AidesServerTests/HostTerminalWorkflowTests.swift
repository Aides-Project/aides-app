import Foundation
import Testing
@testable import AidesServer

extension HostTerminalTests {
    @Test func longMultilingualLinesStayByteExactAcrossKernelWrites() async throws {
        try await isolated { terminal, root in
            let rows = (1...700).map { n in
                "作業\(n) 记录\(n*37) Café 🐚 مرحبا\(n%5) 🎒 Проверка\(n%9)\n"
            }.joined()
            try Data(rows.utf8).write(to: root.appending(path: "rows.txt"))
            let frame = try await terminal.start(command: "/bin/cat rows.txt")
            let (received, code) = try await collect(terminal, frame)
            let equal = received.utf8.elementsEqual(rows.utf8)
            #expect(received.utf8.count == rows.utf8.count)
            #expect(equal && code == 0)
        }
    }

    @Test func carriageReturnAndEndOfInputInLineMode() async throws {
        try await isolated { terminal, _ in
            let job = try await terminal.start(command: #"""
                stty -echo; printf ready
                IFS= read -r value || exit 21
                printf 'line=%s' "$value"
                if IFS= read -r another; then exit 22; fi
                printf done
                """#)
            _ = try await collect(terminal, job, until: "ready")
            let line = try await terminal.write(id: job.id, input: "two words\r")
            _ = try await collect(terminal, line, until: "line=two words")
            let eof = try await terminal.write(id: job.id, input: "\u{4}")
            let (text, code) = try await collect(terminal, eof)
            #expect(text == "done" && code == 0)
        }
    }

    @Test func rawModeReceivesFunctionAndControlKeysAsBytes() async throws {
        try await isolated { terminal, _ in
            let job = try await terminal.start(command: """
                stty raw -echo; printf ready
                /bin/dd bs=1 count=10 2>/dev/null | /usr/bin/od -An -tx1
                """)
            _ = try await collect(terminal, job, until: "ready")
            let keys = "\u{1b}[A\u{1b}OP\t\r\u{3}\u{4}"
            let frame = try await terminal.write(id: job.id, input: keys)
            let (text, code) = try await collect(terminal, frame)
            let bytes = text.split(whereSeparator: \.isWhitespace).compactMap { UInt8($0, radix: 16) }
            #expect(bytes == Array(keys.utf8))
            #expect(code == 0)
        }
    }

    @Test func buildFixAndRunInOnePersistentShell() async throws {
        try await isolated(timeout: .seconds(30)) { terminal, root in
            let folder = root.appending(path: "Build folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let source = #"""
            #ifndef REV
            #error synthetic_missing_revision
            #endif
            #include <stdio.h>
            int main(int argc, char **argv) {
                if (argc != 3) return 3;
                printf("build=%d [%s] [%s]\n", REV, argv[1], argv[2]);
                return 0;
            }
            """#
            try Data(source.utf8).write(to: folder.appending(path: "main.c"))
            let first = try await terminal.start(command:
                "stty -echo; export PS1=''; printf ready; exec /bin/zsh -f +m +o zle +o promptsp -i")
            _ = try await collect(terminal, first, until: "ready")
            let compile = try await terminal.write(id: first.id, input: """
                cd 'Build folder' && flags='-std=c11' && /usr/bin/cc "$flags" main.c -o sample || printf failed_build

                """)
            let (error, _) = try await collect(terminal, compile, until: "failed_build")
            #expect(error.contains("synthetic_missing_revision"))
            let retry = try await terminal.write(id: first.id, input: """
                /usr/bin/cc "$flags" -DREV=2 main.c -o sample && ./sample 'alpha beta' '$HOME;*'; exit $?

                """)
            let (text, code) = try await collect(terminal, retry)
            #expect(text.contains("build=2 [alpha beta] [$HOME;*]"))
            #expect(code == 0)
        }
    }

    @Test func shellCanWaitForABackgroundJob() async throws {
        try await isolated { terminal, _ in
            let frame = try await terminal.start(command: """
                (sleep 0.8; printf finished; exit 12) & job=$!
                printf started
                wait "$job"; exit $?
                """)
            _ = try await collect(terminal, frame, until: "started")
            let completed = try await terminal.read(id: frame.id, waitSeconds: 5)
            let (text, code) = try await collect(terminal, completed)
            #expect(text == "finished" && code == 12)
        }
    }
}

extension HostTerminalTests {
    @Test func explicitDirectoryIsLiteralAndSeparateFromHome() async throws {
        try await isolated { terminal, root in
            let folder = root.appending(path: "测试 $HOME; 'quoted' *")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let job = try await terminal.start(command: #"printf '%s\n%s\n' "$HOME" "$PWD"; stty size"#,
                                               directory: folder.path, columns: 132, rows: 48)
            let (text, code) = try await collect(terminal, job)
            #expect(text == root.path + "\n" + folder.path + "\n48 132\n")
            #expect(code == 0)
            for invalid in ["", "relative", root.path + "\0ignored"] {
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.start(command: "exit 0", directory: invalid, columns: 80, rows: 24)
                }
            }
            let absent = root.appending(path: "absent").path
            await #expect(throws: TerminalAccessError.notStarted) {
                try await terminal.start(command: "printf unexpected", directory: absent, columns: 80, rows: 24)
            }
        }
    }

    @Test func resizeKeepsSessionAndLeavesOutputForReader() async throws {
        try await isolated { terminal, _ in
            let job = try await terminal.start(command: """
                stty -echo; stty size; IFS= read -r line; stty size
                """, directory: nil, columns: 80, rows: 24)
            _ = try await collect(terminal, job, until: "24 80\n")
            for bad in [0, -1, 1001, Int.max] {
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.resize(id: job.id, columns: bad, rows: 10)
                }
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.start(command: "exit 0", directory: nil, columns: 80, rows: bad)
                }
            }
            try await terminal.resize(id: job.id, columns: 122, rows: 43)
            let response = try await terminal.write(id: job.id, input: "\n")
            let (resized, status) = try await collect(terminal, response)
            #expect(resized == "43 122\n")
            #expect(status == 0)
            await #expect(throws: TerminalAccessError.missing) {
                try await terminal.resize(id: job.id, columns: 100, rows: 32)
            }
            await terminal.close()
            await #expect(throws: TerminalAccessError.closed) {
                try await terminal.resize(id: job.id, columns: 100, rows: 32)
            }
        }
    }

    @Test func changingSizeNotifiesForegroundProgramDuringLongRead() async throws {
        try await isolated { terminal, _ in
            let job = try await terminal.start(command: """
                exec /usr/bin/python3 -I -B -S -c 'import os, signal, sys
                def resized(*args):
                    print(*os.get_terminal_size(), flush=True)
                    sys.exit(0)
                signal.signal(signal.SIGWINCH, resized)
                print("ready", flush=True)
                signal.pause()'
                """)
            _ = try await collect(terminal, job, until: "ready\n")
            let reader = Task { try await terminal.read(id: job.id, waitSeconds: 5) }
            try await Task.sleep(for: .milliseconds(100))
            let page = try await terminal.scrollback(id: job.id, offset: nil)
            #expect(page.text == "ready\n")
            let start = ContinuousClock.now
            try await terminal.resize(id: job.id, columns: 119, rows: 47)
            let frame = try await reader.value
            #expect(start.duration(to: .now) < .seconds(2))
            let (report, status) = try await collect(terminal, frame)
            #expect(report == "119 47\n" && status == 0)
        }
    }
}
