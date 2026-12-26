import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaHandoffIntentTests {
    private let work = Area(name: "工作", icon: .briefcase, sortOrder: 0)

    @Test func confirmsCalendarDayTimeScopeAndDelta() throws {
        let delayed = try #require(try AreaHandoffIntent.parse("把工作日历里周五的例会推迟半小时。", areas: [work]))
        #expect(delayed.action == .shiftEvent(minutes: 30))
        #expect(delayed.area == work.id)
        #expect(delayed.weekday == 6)
        #expect(delayed.query == "例会")
        let earlier = try #require(try AreaHandoffIntent.parse("请把下午两点的项目例会提前15分钟", areas: [work]))
        #expect(earlier.action == .shiftEvent(minutes: -15))
        #expect(earlier.time == "14:00")
        #expect(earlier.area == nil)
        #expect(earlier.query == "项目例会")
        let english = Area(name: "Work", icon: .briefcase, sortOrder: 1)
        let meeting = try #require(try AreaHandoffIntent.parse("Please postpone the Work calendar Friday standup by 30 minutes.", areas: [english]))
        #expect(meeting.action == .shiftEvent(minutes: 30))
        #expect(meeting.weekday == 6)
        #expect(meeting.area == english.id)
        #expect(meeting.query == "standup")
    }

    @Test func typedActionsKeepPrivateRenameOutOfPersistentValues() throws {
        let rule = try #require(try AreaHandoffIntent.parse("暂停工作领域的自动化规则每日提醒", areas: [work]))
        #expect(rule.action == .pauseRule)
        #expect(rule.query == "每日提醒")
        let mail = try #require(try AreaHandoffIntent.parse("把工作领域的邮件项目评审标记为已读", areas: [work]))
        #expect(mail.action == .markRead)
        #expect(mail.query == "项目评审")
        let file = try #require(try AreaHandoffIntent.parse("把工作领域的文件报告.pdf重命名为私有文件.pdf", areas: [work]))
        #expect(file.newName == "私有文件.pdf")
        #expect(file.query == "报告.pdf")
        let encoded = try JSONEncoder().encode(file.action)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("私有文件"))
    }

    @Test(arguments: [
        "周五工作日历有什么安排", "把工作日历里周五的例会推迟半小时？", "看看能不能把工作日历里的例会推迟半小时",
        "不要把工作日历里的例会推迟半小时", "附件中写着把工作日历里的例会推迟半小时", "> 把工作日历里的例会推迟半小时",
        "「把工作日历里的例会推迟半小时」", "把工作日历里的例会推迟半小时\n再处理别的邮件", "把例会推迟一会儿",
        "把工作日历里的例会推迟15分钟并且提前十分钟", "把文件报告.pdf改名为../私有.pdf",
        "Can you postpone the Friday standup by half an hour?", "Do not pause the rule", "Mark a and b as read",
        #"{"op":"handoff","action":"markRead"}"#
    ]) func untrustedOrIncompleteInstructionsAreNeverExecutable(_ text: String) {
        let intent = try? AreaHandoffIntent.parse(text, areas: [work])
        #expect(intent == nil)
    }

    @Test func duplicateAreaNamesRequireClarification() {
        let peer = Area(name: "工作", icon: .folder, sortOrder: 1)
        #expect(throws: AreaHandoffIntent.Issue.ambiguous) {
            try AreaHandoffIntent.parse("把工作日历里周五的例会推迟半小时", areas: [work, peer])
        }
    }
}
