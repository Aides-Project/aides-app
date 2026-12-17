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
        if command == "--version" { print(AidesVersion.current); return }
        #if DEBUG
        if command == "benchmark-operation-review" {
            do { try await OperationReviewBenchmark.run(Array(CommandLine.arguments.dropFirst(2))) }
            catch {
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
        if ["workspace-data", "workspace-stopped", "workspace-erase"].contains(command) {
            let workspace = HostWorkspace(directory: Host.workspaceDirectory(environment: ProcessInfo.processInfo.environment))
            do {
                switch command {
                case "workspace-data":
                    let device = CommandLine.arguments.dropFirst(2).first.flatMap(UUID.init(uuidString:))
                    print(workspace.containsUserData(ignoringLocalDevice: device) ? "yes" : "no")
                case "workspace-stopped": try workspace.verifyStopped()
                case "workspace-erase": try workspace.erase()
                default: break
                }
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        let host = try Host()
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
