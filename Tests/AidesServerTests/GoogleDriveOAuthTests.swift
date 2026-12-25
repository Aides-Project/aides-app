#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveOAuthTests {
    static let human = GoogleDriveReview(clientID:"123-human.apps.googleusercontent.com",standardTier:true,
        verifiedDeletion:true,publicDistribution:true,driveAPI:true,regionalAccess:true,adminAccess:true)

    static func agent(age: TimeInterval = 0, ai: Bool = true, project: Int = 456,
                      reviewed: Bool = true, region: Bool = true, admin: Bool = true,
                      enabled: Bool = true, mcp: Bool = true, deletion: Bool = true,
                      standard: Bool = true) -> GoogleDriveAgentReview {
        let pins = Dictionary(uniqueKeysWithValues:GoogleDriveAgentReview.tools.map {
            ($0, ComponentAdapterHost.digest(Data($0.utf8)))
        })
        return .init(clientID:"\(project)-agent.apps.googleusercontent.com",firstObtained:.now.addingTimeInterval(-age),
                     pins:pins,quota:GmailProjectQuota(limit:5),standardTier:standard,
                     verifiedDeletion:deletion,publicDistribution:reviewed,driveAPI:enabled,mcpAPI:mcp,
                     agentClient:ai,regionalAccess:region,adminAccess:admin)
    }

    @Test func independentAdmissions() throws {
        #expect(!OAuthProvider.installed.contains { GoogleDrivePurpose(rawValue:$0.id) != nil })
        #expect(throws:ComponentAdapterError.unavailable) { try GoogleDriveOAuth.profile(nil) }
        #expect(throws:ComponentAdapterError.unavailable) { try GoogleDriveAgentOAuth.profile(nil) }
        try GoogleDriveOAuth.$reviewed.withValue(Self.human) {
            for review in [Self.agent(age:30 * 86_400), Self.agent(age:-15), Self.agent(ai:false),
                           Self.agent(project:123), Self.agent(reviewed:false), Self.agent(region:false),
                           Self.agent(admin:false), Self.agent(enabled:false), Self.agent(mcp:false),
                           Self.agent(deletion:false), Self.agent(standard:false)] {
                #expect(throws:ComponentAdapterError.unavailable) { try GoogleDriveAgentOAuth.profile(review) }
            }
            let human = try GoogleDriveOAuth.profile(Self.human)
            let agent = try GoogleDriveAgentOAuth.profile(Self.agent())
            #expect(human.origin != agent.origin && human.callbackPath != agent.callbackPath)
            #expect(human.identityNamespace?.domain == "google" && agent.identityNamespace == human.identityNamespace)
            #expect(human.scopes == ["drive.list","drive.read","drive.export","drive.write"])
            #expect(agent.scopes == ["drive.list","drive.read","drive.local","drive.agent"])
        }
        for purpose in GoogleDrivePurpose.allCases {
            #expect(purpose.permits(purpose.required) && purpose.permits(purpose.scopes))
            for permission in purpose.required {
                #expect(!purpose.permits(purpose.scopes.subtracting([permission])))
            }
            #expect(!purpose.permits(purpose.required.union(["drive.cloud"])))
        }
        #expect(!GoogleDrivePurpose.view.permits(["drive.list","drive.export"]))
        #expect(!GoogleDrivePurpose.agent.permits(GoogleDrivePurpose.agent.required.union(["drive.write"])))
    }
}
#endif
