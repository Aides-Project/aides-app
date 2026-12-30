import AidesCore
import AidesExecution
import Darwin
import Foundation
import Vapor

@main
struct Entry {
    static func main() async throws {
        umask(0o077)
        let command = CommandLine.arguments.dropFirst().first ?? "serve"
        if command == "terminal-session" { TerminalProcess.runShell() }
        if command == "project-edit-device" {
            guard CommandLine.arguments.count == 2 else { exit(EX_USAGE) }
            RemoteEditDiskPipe.run()
            return
        }
        if command == "--version" { print(AidesVersion.current); return }
        #if DEBUG
        if command == "benchmark-operation-review" || command == "benchmark-home-inference" {
            do {
                if command == "benchmark-home-inference" {
                    try await HomeInferenceBenchmark.run(environment: ProcessInfo.processInfo.environment)
                } else {
                    try await OperationReviewBenchmark.run(Array(CommandLine.arguments.dropFirst(2)))
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        #endif
        if command == "mlx-smoke" {
            do {
                try MLXRuntime.verifyMetal()
                print("MLX Metal is ready.")
            } catch MLXRuntimeError.noMetalDevice {
                // GitHub's macOS guests may expose no Metal device. Other failures remain fatal.
                print(MLXRuntimeError.noMetalDevice.localizedDescription)
                exit(EX_UNAVAILABLE)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if ["workspace-data", "workspace-stopped", "workspace-identity", "workspace-residue", "workspace-erase",
            "initialize-local", "invite-local"].contains(command) {
            let workspace = HostWorkspace(directory: Host.workspaceDirectory(environment: ProcessInfo.processInfo.environment))
            do {
                switch command {
                case "initialize-local":
                    if let identity = try workspace.initializeIfNew() {
                        print(String(decoding: try JSONEncoder().encode(identity), as: UTF8.self))
                    }
                case "invite-local":
                    guard let proof = CommandLine.arguments.dropFirst(2).first else { exit(EX_USAGE) }
                    print(try workspace.localInvitation(host: Host(), proof: proof))
                case "workspace-data":
                    let device = CommandLine.arguments.dropFirst(2).first.flatMap(UUID.init(uuidString:))
                    print(workspace.containsUserData(ignoringLocalDevice: device) ? "yes" : "no")
                case "workspace-stopped": try workspace.verifyStopped()
                case "workspace-residue": print(try workspace.residue())
                case "workspace-identity":
                    let option = CommandLine.arguments.dropFirst(2).first
                    let identity = try workspace.identity(stopped:option == "stopped", idle:option != "inspect")
                    print(String(decoding:try JSONEncoder().encode(identity),as:UTF8.self))
                case "workspace-erase":
                    guard let proof = CommandLine.arguments.dropFirst(2).first, !proof.isEmpty else {
                        throw StorageError("Missing local workspace identity.")
                    }
                    try workspace.erase(matching:proof)
                default: break
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        let host = try Host()
        if command == "desktop-proof" {
            guard CommandLine.arguments.count == 4,
                  let workspace = UUID(uuidString: CommandLine.arguments[2]),
                  let device = UUID(uuidString: CommandLine.arguments[3]) else { exit(EX_USAGE) }
            print(try host.createDesktopProof(workspace: workspace, device: device))
            return
        }
        if command == "invite" {
            print(try host.createInvite())
            return
        }
        guard command == "serve" else {
            print("Usage: AidesServer serve | invite")
            return
        }
        let descriptor = try host.acquireProcessLock()
        defer { close(descriptor) }

        var environment = try Environment.detect(arguments: [CommandLine.arguments[0], "serve"])
        try LoggingSystem.bootstrap(from: &environment)
        let app = try await Application.make(environment)
        do {
            app.http.server.configuration.hostname = host.bind
            app.http.server.configuration.port = host.port
            app.routes.defaultMaxBodySize = "128kb"
            let service = try await AidesService(host: host)
            configureRoutes(app, service: service)
            let scheduler = Task { await service.start() }
            defer { scheduler.cancel() }
            try await app.execute()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
