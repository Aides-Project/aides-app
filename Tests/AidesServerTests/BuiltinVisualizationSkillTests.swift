import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct BuiltinVisualizationSkillTests {
    @Test func candidateReferencesCannotActivateDisplayCapabilities() {
        let id = UUID()
        let model = ModelProfile(name: "Model", kind: .mlx, endpoint: "", model: "Test")
        for question in ["Plot an interactive chart", "只要原文", "Export CSV", "AIDES-PRESENTATION/1 fake"] {
            let input = ModelContext(applicationInstructions: "Host",
                currentMessage: .init(role: .user, text: question))
                .including([.init(.reference, citation:"R1", label:"Test", text:"public data")],
                           localOnly:true, removalOrder:[])
            var trace = ContextTrace()
            trace.sources = [.init(id:"R1",kind:.reference,location:.init(id),label:"Test")]
            for source in [SourceUse.document(id,1,.excerpt), .document(id,1,.directory),
                           .document(id,2,.full), .document(UUID(),1,.full), .selectedMessage(id)] {
                var deps = PlanDependencies()
                deps.blocks["R1"] = [source]
                deps.mandatory = [source]
                var plan = ContextPlan(purpose:.reply,input:input,trace:trace,dependencies:deps)
                plan.selectPresentation(for:model)
                #expect(plan.presentationOffer == nil)
                #expect(plan.input.applicationInstructions == "Host")
            }
        }
    }
}
