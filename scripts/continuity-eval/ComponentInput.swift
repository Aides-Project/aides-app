import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesExecution
@testable import AidesServer

// INCLUDE MLX FIXTURE

struct OfflineComponentInputProbe {
    private var cpu: Bool { __CPU_ONLY__ }

    @Test func evaluateInputs() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in:root,probe:"OfflineComponentInputProbe",denyNetwork:true) { return }
        let raw = try Data(contentsOf:root.appending(path:"input.json"))
        try #require(raw.count <= 32768)
        let rows = try JSONDecoder().decode([ComponentInputTrial].self,from:raw)
        try #require((1...(cpu ? 16 : 1)).contains(rows.count))
        for row in rows { try row.check(cpu:cpu) }
        let mirror = root.appending(path:"mirror")
        #if __CPU_TRACE__
        try #require(cpu)
        var output = [ComponentListTrace.Result]()
        for row in rows {
            let trace = ComponentListTrace()
            let report = try await row.cpu(mirror:mirror,trace:trace)
            output.append(trace.result(report,trial:row))
        }
        #else
        var output = [ComponentInputTrial.Report]()
        if cpu {
            for row in rows { output.append(try await row.cpu(mirror:mirror)) }
        } else {
            let options = try JSONDecoder().decode(MLXExperiment.Options.self,from:Data(contentsOf:root.appending(path:"mlx.json")))
            let snapshot = try MLXExperiment(options:options,root:root)
            let result = try await RealComponentFixture.isolated(mirrorDirectory:mirror) { f in
                let store = f.service.store
                let artifact = snapshot.artifact
                let variant = artifact.variant
                let profile = ModelProfile(id:f.model.id,name:artifact.modelName,kind:.mlx,endpoint:"",
                    model:variant.id,supportsVision:variant.acceptsImages,contextLength:snapshot.window)
                try await store.update { state in
                    state.app.models = [profile]
                    state.revise()
                }
                let library = LocalModelLibrary(directory:snapshot.catalog,store:store,artifacts:[variant.id:artifact],
                    transfer:{ _,_,_,_ in throw StorageError("Offline evaluation only.") })
                try await library.restoreProfiles()
                let active = try #require((await store.snapshot()).app.models.first { $0.id == profile.id && $0.canRun })
                return try await rows[0].run(f,model:active,library:library) { request, location, onText in
                    try await MLXRuntime.shared.generate(request,local:location,onText:onText)
                }
            }
            output.append(result)
        }
        #endif
        try JSONEncoder().encode(output).write(to:root.appending(path:"results.json"),options:.withoutOverwriting)
    }
}
