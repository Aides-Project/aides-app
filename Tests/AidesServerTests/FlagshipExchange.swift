#if DEBUG
import AidesCore
@testable import AidesServer
import Darwin
import Foundation
import Synchronization
import Testing

/// Only the time spent waiting for an external synthetic response is excluded.
/// Deadlines, current credentials, revalidation and read accounting stay with the host.
private final class OperatorClock: Sendable {
    private struct Time {
        var spent = Duration.zero
        var since: ContinuousClock.Instant?
        var waits = [Int]()
    }
    private let time = Mutex(Time())
    var waits: [Int] { time.withLock { $0.waits } }
    func pause() { time.withLock { $0.since = .now } }
    func resume() {
        time.withLock {
            guard let start = $0.since else { return }
            let elapsed = start.duration(to:.now)
            $0.spent += elapsed
            $0.since = nil
            let parts = elapsed.components
            $0.waits.append(Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
        }
    }
    private func now() -> ContinuousClock.Instant {
        time.withLock { ($0.since ?? .now) - $0.spent }
    }
    var clock: LookupClock {
        LookupClock(now:{ self.now() },sleep:{ until in
            while self.now() < until {
                try Task.checkCancellation()
                try await Task.sleep(for:.milliseconds(40))
            }
        })
    }
}

private struct FlagshipExchange: Sendable {
    let root: URL
    let timer = OperatorClock()
    var fm: FileManager { .default }
    enum InvalidSession: Error { case location, ownership }
    init() throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_FLAGSHIP_ROOT"],
              path.wholeMatch(of: #/\/private\/tmp\/aides-flagship-session-[a-zA-Z0-9_-]{8,64}/#) != nil
        else { throw InvalidSession.location }
        // The sole variable path component may not be a link. Check it before
        // Foundation canonicalizes /private/tmp to the alternative /tmp spelling.
        var info = stat()
        guard lstat(path,&info) == 0, info.st_uid == getuid(),
              info.st_mode == (S_IFDIR | 0o700) else { throw InvalidSession.ownership }
        root = URL(fileURLWithPath:path,isDirectory:true)
    }

    func publish(_ data: Data, in folder: URL, name: String) throws {
        let url = folder.appending(path:UUID().uuidString)
        try data.write(to:url,options:.withoutOverwriting)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        try fm.moveItem(at:url,to:folder.appending(path:name))
    }

    func receive(_ url: URL) throws -> String? {
        let fd = open(url.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd != -1 else {
            if errno == ENOENT { return nil }
            throw Flagship.Failure.invalidFiles
        }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode == S_IFREG | 0o600, info.st_uid == getuid(),
              info.st_nlink == 1, (1...16384).contains(info.st_size),
              let bytes = try file.read(upToCount:16385), bytes.count == info.st_size,
              let value = String(data:bytes,encoding:.utf8), !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        else { throw Flagship.Failure.invalidFiles }
        return value
    }

    func checkActive() throws {
        try Task.checkCancellation()
        if !fm.fileExists(atPath:root.path) || fm.fileExists(atPath:root.appending(path:"cancel").path) {
            throw Flagship.Failure.interrupted
        }
    }

    func turn(_ n: Int, _ purpose: ContextPurpose, _ frame: Flagship.Frame) async throws -> String {
        try checkActive()
        let step = root.appending(path:"step-\(n)-\(purpose.rawValue)-" + UUID().uuidString)
        try fm.createDirectory(at:step,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:step) }
        try publish(frame.roles,in:step,name:"request.json")
        timer.pause()
        defer { timer.resume() }
        let deadline = ContinuousClock.now + .seconds(300)
        while ContinuousClock.now < deadline {
            try checkActive()
            if let response = try receive(step.appending(path:"response.txt")) { return response }
            try await Task.sleep(for:.milliseconds(100))
        }
        throw Flagship.Failure.interrupted
    }
}

@Suite(.serialized, .enabled(if:RealComponentFixture.enabled && ProcessInfo.processInfo.environment["AIDES_FLAGSHIP"] == "synthetic"))
struct FlagshipHandoff {
    struct Summary: Encodable {
        let package: String
        let question: String
        let operatorWaitMs: [Int]
        let result: Flagship.Report
    }
    @Test func handoff() async throws {
        let exchange = try FlagshipExchange()
        try exchange.checkActive()
        let env = ProcessInfo.processInfo.environment
        guard let target = Flagship.Package(rawValue:env["AIDES_FLAGSHIP_PACKAGE"] ?? ""),
              let question = Flagship.Question(rawValue:env["AIDES_FLAGSHIP_QUESTION"] ?? "") else {
            throw Flagship.Failure.invalidFiles
        }
        let scope = env["AIDES_FLAGSHIP_SCOPE"] ?? "skill"
        guard ["skill","connector","other-connector"].contains(scope) else { throw Flagship.Failure.invalidFiles }
        var single: Flagship.Single?
        if env["AIDES_FLAGSHIP_SINGLE"] == "synthetic" {
            guard let raw = try exchange.receive(exchange.root.appending(path:"case.json")) else {
                throw Flagship.Failure.invalidFiles
            }
            single = try JSONDecoder().decode(Flagship.Single.self,from:Data(raw.utf8))
            try single?.check()
        }
        let result = try await Flagship.run(target,question,withSkill:scope != "connector",
                                            otherConnector:scope == "other-connector",
                                            single:single,clock:exchange.timer.clock) { step, purpose, frame in
            try await exchange.turn(step,purpose,frame)
        }
        let summary = Summary(package:target.rawValue,question:question.rawValue,
                              operatorWaitMs:exchange.timer.waits,result:result)
        try exchange.publish(JSONEncoder().encode(summary),in:exchange.root,name:"summary.json")
        #expect(!result.interrupted)
        #expect(result.steps.count == result.calls)
    }
}
#endif
