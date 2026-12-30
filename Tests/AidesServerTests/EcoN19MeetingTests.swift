import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN19MeetingTests {
    @Test func topicWordsAreNotCredentials() throws {
        for text in ["密码", "口令", "password", "PASSCODE", "Password reset", "密码学 2027", "Passcode policy"] {
            #expect(try ZoomMeeting.safe(text,limit:text.utf8.count) == text)
        }
        for text in ["Password: abcdef", "密码：abcdef", "口令为样本", "passcode = AbC", "密码１２３４５６",
                     "Passcode A23bc", "口令 483912", "Authorization: Bearer example", "token=example",
                     "zaK=example", "?pwD=example", "US02.Zoom.com/j/123456789", "https://example.invalid",
                     "  ", "line one\nline two"] {
            #expect(throws: ComponentAdapterError.denied) { try ZoomMeeting.safe(text,limit:512) }
        }
        #expect(throws: ComponentAdapterError.denied) { try ZoomMeeting.safe("密码学",limit:8) }
    }

    @Test func rejectSkippedTimeAndAcceptBothSidesOfFold() throws {
        func date(_ text: String) throws -> Date {
            try ZoomTime.proposed(text,zone:"America/New_York",from:nil,now:.distantPast)
        }
        #expect(throws: ComponentAdapterError.invalid) { try date("2027-03-14T02:30:00-05:00") }
        #expect(throws: ComponentAdapterError.invalid) { try date("2027-02-29T08:00:00-05:00") }
        let first = try date("2027-11-07T01:30:00-04:00")
        let second = try date("2027-11-07T01:30:00-05:00")
        #expect(second.timeIntervalSince(first) == 3600)
        #expect(try ZoomTime.proposed("+30",zone:"America/New_York",from:first,now:.distantPast)
            .timeIntervalSince(first) == 1800)
    }

    @Test func identityAndProjection() throws {
        let owner = try ZoomOwner("org:user")
        #expect(throws: ComponentAdapterError.denied) {
            try owner.check(.object(["id":.string("user"),"account_id":.string("other"),"status":.string("active")]))
        }
        let item: CJ = .object(["id":.int(987654321), "host_id":.string("user"), "type":.int(3),
            "uuid":.string("abc=="), "topic":.string("Friday"), "join_url":.string("private"),
            "start_url":.string("private"), "password":.string("private")])
        let row = try ZoomMeeting(item,owner:owner).row
        #expect(row["password"] == nil && row["join_url"] == nil && row["start_url"] == nil)
        #expect(throws: ComponentAdapterError.denied) { try ZoomMeeting(item,owner:ZoomOwner("org:other")) }
        #expect(throws: ComponentAdapterError.denied) { try ZoomMeeting.safe("zoom.us/j/987654321",limit:512) }
    }
}
