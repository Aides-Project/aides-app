import Foundation
import Testing
@testable import AidesServer

struct GroupH03PurposeTests {
    private let restricted = ["asana", "miro", "discord", "telegram", "blogger", "mastodon", "polar",
                              "googlehealth", "stripe", "shopify", "xero", "sentry", "anilist"]

    @Test func nativeOnlyAppliesToEveryChannelAndDerivative() {
        let all = Set(DataPurpose.allCases)
        let deadline = Date.now.addingTimeInterval(60)
        let publicGrant = DataPurposeGrant(source: "public", expiresAt: deadline.addingTimeInterval(60),
            platform: all, user: all, resource: all, selection: all, sensitivity: all)
        for id in restricted {
            for profile in [id, id + "agent", "oauth.v2." + id, "oauth.v2." + id + "agent", "oauth." + id] {
                let ceiling = DataPurposePolicy.sensitivity(for: profile)
                #expect(ceiling == [.display])
                let grant = DataPurposeGrant(source: profile, expiresAt: deadline, platform: all,
                    user: all, resource: all, selection: all, sensitivity: ceiling)
                let report = DataPurposeGrant.combining([publicGrant, grant])
                #expect(report.allowed == [.display])
                #expect(report.expiresAt == deadline)
                #expect(!report.permits(.display, current: publicGrant.sources))
                #expect(!report.permits(.display, current: report.sources, now: deadline))
                #expect(report.permits(.display, current: report.sources))
                for denied in all.subtracting([.display]) {
                    #expect(!report.permits(denied, current: report.sources))
                }
            }
        }
    }

    @Test func independentProjectionsAndLegacyProviders() {
        for id in ["trello", "jira", "confluence", "feishu", "lark", "hubspot", "ga4", "searchconsole"] {
            #expect(DataPurposePolicy.sensitivity(for: id) == [.display])
            #expect(DataPurposePolicy.sensitivity(for: id + "agent") == [.display, .localModel])
        }
        for id in ["wikipedia", "wikidata", "met"] {
            #expect(DataPurposePolicy.sensitivity(for: id) == [.display, .localModel, .cloudModel, .storage])
        }
        for id in ["nextcloud", "caldav", "carddav"] {
            #expect(DataPurposePolicy.sensitivity(for: id) == [.display, .localModel, .storage, .automation])
        }
        #expect(DataPurposePolicy.sensitivity(for: "lastfm").isEmpty)
        #expect(ServiceGroupPurpose.ceiling(for: "legacy") == nil)
        #expect(ServiceGroupPurpose.ceiling(for: "metropolis") == nil)
        #expect(!DataPurposePolicy.sensitivity(for: "homeassistant").contains(.cloudModel))
    }

    @Test func routeRechecksTheCeilingAndRejectsEmptyProvenance() throws {
        let all = Set(DataPurpose.allCases)
        let grant = DataPurposeGrant(source: "approved", expiresAt: .distantFuture, platform: all,
            user: all, resource: all, selection: all, sensitivity: all)
        for profile in restricted {
            var route = ServiceRoute(profile: profile, operation: "read", action: "read",
                origin: "", endpoint: .anonymous, methods: [], scopes: [], callers: ["view"],
                inputs: ["resource"], uses: [.display])
            try route.requirePurposes(grant)
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
            let empty = try JSONDecoder().decode(DataPurposeGrant.self,
                from: Data(#"{"allowed":["display"],"sources":[],"expiresAt":9000000000}"#.utf8))
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(empty) }
            for denied in all.subtracting([.display]) {
                route.uses = [.display, denied]
                #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(grant) }
            }
        }
    }
}

extension GroupH03PurposeTests {
    @Test func checkOnlySelectedRecipientsWithoutDroppingAReviewerOrStorage() throws {
        let models: Set<DataPurpose> = [.display, .localModel, .cloudModel]
        let all = Set(DataPurpose.allCases)
        func grant(_ selected: Set<DataPurpose>) -> DataPurposeGrant {
            DataPurposeGrant(source: "articles", expiresAt: .distantFuture, platform: all, user: all,
                             resource: all, selection: selected, sensitivity: all)
        }
        var route = ServiceRoute(profile: "wikipedia", operation: "find", action: "read",
            origin: "", endpoint: .anonymous, methods: [], scopes: [], callers: ["view", "agent"],
            inputs: ["resource"], uses: models)
        let local = grant([.display, .localModel])
        let cloud = grant([.display, .cloudModel])
        let reviewed = grant(models)
        try route.requireSelectedPurposes(local, caller: "agent", localModel: true)
        try route.requireSelectedPurposes(cloud, caller: "agent", localModel: false)
        try route.requireSelectedPurposes(reviewed, caller: "agent", localModel: false)
        try route.requireSelectedPurposes(grant([.display]), caller: "view", localModel: nil)
        #expect(throws: ComponentAdapterError.denied) {
            try route.requireSelectedPurposes(local, caller: "agent", localModel: false)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try route.requireSelectedPurposes(cloud, caller: "view", localModel: nil)
        }
        route.uses.remove(.localModel)
        #expect(throws: ComponentAdapterError.denied) {
            try route.requireSelectedPurposes(reviewed, caller: "agent", localModel: false)
        }
        route.uses.insert(.storage)
        #expect(throws: ComponentAdapterError.denied) {
            try route.requireSelectedPurposes(cloud, caller: "agent", localModel: false)
        }
    }
}
