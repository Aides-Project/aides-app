import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesExecution
@testable import AidesServer

// INCLUDE MLX FIXTURE

struct OfflineComponentProbe {
    private struct Selection: Decodable {
        let package: String
        let goal: String
        let proposal: String
    }

    @Test func oneSyntheticTurn() async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in:root,probe:"OfflineComponentProbe",denyNetwork:true) { return }
        let input = try JSONDecoder().decode(Selection.self,from:Data(contentsOf:root.appending(path:"selection.json")))
        let pkg = try #require(RealComponentFixture.Package(rawValue:input.package))
        let goal = try #require(RealComponentFixture.Goal(rawValue:input.goal))
        let proposal = try #require(RealComponentFixture.Proposal(rawValue:input.proposal))
        try #require(proposal == .natural || goal == .named)
        let options = try JSONDecoder().decode(MLXExperiment.Options.self,from:Data(contentsOf:root.appending(path:"mlx.json")))
        let snapshot = try MLXExperiment(options:options,root:root)
        // No arbitrary prompt, connector, credential, reply replay or remote model.
        try await RealComponentFixture.isolated(mirrorDirectory:root.appending(path:"mirror")) { f in
            let item = try await f.install(pkg)
            var alternate: RealComponentFixture.Enabled?
            if goal == .missingSource {
                alternate = try await f.install(pkg == .tasks ? .notes : .tasks)
                try await f.manage("remove",["binding":.id(item.connector)])
            }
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
            let result = try await f.worker(item,goal:goal,model:active,library:library,proposal:proposal,alternate:alternate) { request, location, onText in
                try await MLXRuntime.shared.generate(request,local:location,onText:onText)
            }
            try JSONEncoder().encode(result).write(to:root.appending(path:"result.json"),options:.withoutOverwriting)
        }
    }
}
