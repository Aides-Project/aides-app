#if DEBUG
import Darwin
import Foundation
import Testing

/// Process.waitUntilExit() can strand a Swift test worker in a nested run loop
/// after the TLS peer exits. Let Foundation reap the child and bound both waits.
func stopLoopbackServer(_ server: Process) {
    let exited = DispatchSemaphore(value: 0)
    server.terminationHandler = { _ in exited.signal() }
    guard server.isRunning else { return }
    server.terminate()
    guard exited.wait(timeout: .now() + 1) == .timedOut, server.isRunning else { return }

    // Only escalate for a still-live child. WNOWAIT leaves reaping to Process.
    let pid = server.processIdentifier
    var status = siginfo_t()
    if pid > 0, waitid(P_PID, id_t(pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0,
       status.si_pid == 0, server.isRunning {
        kill(pid, SIGKILL)
    }
    if exited.wait(timeout: .now() + 2) == .timedOut, server.isRunning {
        Issue.record("Loopback fixture did not exit within 3 seconds (pid \(pid))")
    }
}

struct LoopbackServerShutdownTests {
    @Test func ignoresTermination() throws {
        let server = Process(), ready = Pipe()
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", "-c", """
            import signal, time
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            print('ready', flush=True)
            time.sleep(15)
            """]
        server.standardOutput = ready
        try server.run()
        defer { stopLoopbackServer(server) } // Also exercises cleanup of an exited peer.
        try #require(!ready.fileHandleForReading.availableData.isEmpty)
        stopLoopbackServer(server)
        try #require(!server.isRunning)
        #expect(server.terminationReason == .uncaughtSignal)
        #expect(server.terminationStatus == SIGKILL)
    }
}
#endif
