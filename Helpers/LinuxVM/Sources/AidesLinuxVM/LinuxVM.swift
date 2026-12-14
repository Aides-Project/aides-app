import Containerization
import ContainerizationError
import CryptoKit
import Darwin
import Foundation
import Virtualization
import os

private struct Failure: Error {}

private struct Script: ReaderStream {
    let bytes: Data
    func stream() -> AsyncStream<Data> {
        AsyncStream { stream in
            stream.yield(bytes)
            stream.finish()
        }
    }
}

private final class Output: Writer {
    private let buffer = OSAllocatedUnfairLock(initialState: Data())

    func write(_ data: Data) throws {
        buffer.withLock {
            // Stop the whole disposable VM even if its guest ignores a closed stdout.
            if $0.count + data.count > 16_384 { _exit(75) }
            $0.append(data)
        }
    }
    func close() throws {}
    var bytes: Data { buffer.withLock { $0 } }
}

@main private enum LinuxVM {
    static func main() async {
        let parent = getppid()
        guard parent > 1, CommandLine.arguments.count == 1,
              let helper = VMIdentity.helper(server: parent, guest: getpid()),
              VZVirtualMachine.isSupported else { exit(77) }
        let resources = helper.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources/LinuxVM")
        let work = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        guard work.deletingLastPathComponent().path == "/private/tmp",
              work.lastPathComponent.hasPrefix("aides-check-") else { exit(77) }
        let deadline = ContinuousClock.now + .seconds(9)
        let watch = DispatchSource.makeTimerSource()
        watch.schedule(deadline: .now(), repeating: .milliseconds(50))
        watch.setEventHandler { @Sendable in
            if parent != getppid() || ContinuousClock.now >= deadline {
                unlink(work.appending(path: "init.ext4").path)
                unlink(work.appending(path: "root.ext4").path)
                rmdir(work.path)
                _exit(76)
            }
        }
        watch.resume()
        defer { watch.cancel() }

        do {
            let input = FileHandle(fileDescriptor: 3, closeOnDealloc: true)
            var data = Data()
            while data.count <= 16_386, let part = try input.read(upToCount: 16_387 - data.count), !part.isEmpty {
                data.append(part)
            }
            guard data.count > 2, data.count <= 16_386,
                  data.count - 2 == Int(data[0]) * 256 + Int(data[1]) else { throw Failure() }
            let body = Data(data.dropFirst(2))
            guard !body.contains(0), String(data: body, encoding: .utf8) != nil else { throw Failure() }
            let frame = try await launch(body, in: work, assets: resources)
            try FileHandle.standardOutput.write(contentsOf: frame)
        } catch let error as ContainerizationError where error.code == .timeout {
            exit(76)
        } catch {
            exit(70)
        }
    }

    private static func checked(_ path: URL, _ hash: String, maximum: Int) throws -> URL {
        let size = try path.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...maximum).contains(size) else { throw Failure() }
        let bytes = try Data(contentsOf: path, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == hash else { throw Failure() }
        return path
    }

    private static func launch(_ script: Data, in work: URL, assets: URL) async throws -> Data {
        let kernel = try checked(assets.appending(path: "kernel"),
            "67bac9f416af4cdc9b151e4ba4962d6515e0ad7acc53816761cf964aa6af6ea0", maximum: 128 << 20)
        let initArchive = try checked(assets.appending(path: "init.tgz"),
            "547a10bddc535c2eca7eb974f6e80cabde331f998fc72b53ef62ad9ea49febb4", maximum: 64_409_853)
        let alpine = try checked(assets.appending(path: "alpine.tgz"),
            "6b59a28fa20117e6048ad0616b8d8c901877ef15ff4c7f18db04e4f01f43bc39", maximum: 4_138_069)
        let initial = work.appending(path: "init.ext4")
        let root = work.appending(path: "root.ext4")
        defer { unlink(initial.path); unlink(root.path) }
        try await EXT4Unpacker(capacityInBytes: 256 << 20).unpack(archive: initArchive, compression: .gzip, at: initial)
        try await EXT4Unpacker(capacityInBytes: 64 << 20).unpack(archive: alpine, compression: .gzip, at: root)
        let vmm = VZVirtualMachineManager(kernel: Kernel(path: kernel, platform: .linuxArm),
            initialFilesystem: .block(format: "ext4", source: initial.path, destination: "/", options: ["ro"]))
        let output = Output()
        var config = LinuxContainer.Configuration()
        config.cpus = 1
        config.memoryInBytes = 256 << 20
        config.interfaces = []
        config.sockets = []
        config.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: "/tmp",
            options: ["nosuid", "nodev", "noexec", "mode=1777", "size=1048576"]))
        config.unified = ["pids.max": "16"]
        config.process.environmentVariables = ["PATH=/bin:/usr/bin", "LC_ALL=C"]
        config.process.arguments = ["/bin/sh", "-eu", "-c",
            #"umask 077; /bin/cat >check.sh; test "$(/bin/busybox sha256sum check.sh)" = "$1  check.sh"; exec /bin/sh -eu check.sh"#,
            "stage", SHA256.hash(data: script).map { String(format: "%02x", $0) }.joined()]
        config.process.workingDirectory = "/tmp"
        config.process.user = .init(uid: 65534, gid: 65534)
        config.process.capabilities = .init()
        config.process.noNewPrivileges = true
        config.process.rlimits = [
            .init(kind: .openFiles, limit: 32), .init(kind: .cpuTime, limit: 3),
            .init(kind: .fileSize, limit: 1 << 20), .init(kind: .coreFileSize, limit: 0)
        ]
        config.process.stdin = Script(bytes: script)
        config.process.stdout = output
        config.process.stderr = output
        // Containerization temporarily mounts the root disk writable during
        // setup, so never hand VZ a shared image or a persistent volume.
        let vm = try LinuxContainer("aides-" + UUID().uuidString.lowercased(),
            rootfs: .block(format: "ext4", source: root.path, destination: "/", options: ["ro"]),
            vmm: vmm, vm: .init(cpus: 1, memoryInBytes: 512 << 20), configuration: config)
        try await vm.create()
        do {
            guard unlink(initial.path) == 0, unlink(root.path) == 0 else { throw Failure() }
            try await vm.start()
            let status = try await vm.wait(timeoutInSeconds: 5)
            try await vm.stop()
            guard let code = UInt8(exactly: status.exitCode) else { throw Failure() }
            return Data([0x41, 0x56, 1, code]) + output.bytes
        } catch {
            try? await vm.stop()
            throw error
        }
    }
}
