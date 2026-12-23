import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct FilePresentationReceiptTests {
    #if DEBUG
    @Test func localizedReceiptsDistinguishDispatchFromPreviewClosure() throws {
        let suite = "files.receipts." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: defaults)
        DesktopLocalization.$shared.withValue(locale) {
            let actions: [FileLocationAction] = [.reveal, .open, .grapher, .preview]
            locale.language = .english
            #expect(actions.compactMap(LocationText.presentationReceipt) == [
                "Asked Finder on the selected Mac to show the item.",
                "Requested that the selected Mac open the file.",
                "Asked Grapher on the selected Mac to open the file.",
                "Preview closed on the selected Mac."
            ])
            #expect(FileLocationStatus.locked.locationNotice == "Unlock the selected Mac to continue.")
            locale.language = .simplifiedChinese
            #expect(actions.compactMap(LocationText.presentationReceipt) == [
                "已请求所选 Mac 上的访达显示该项目。",
                "已请求所选 Mac 打开该文件。",
                "已请求所选 Mac 上的绘图器打开该文件。",
                "所选 Mac 上的预览已关闭。"
            ])
            #expect(FileLocationStatus.locked.locationNotice == "请解锁所选 Mac 后继续。")
            #expect(LocationText.presentationReceipt(.download) == nil)
        }
    }
    #endif
}
