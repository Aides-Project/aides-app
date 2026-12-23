#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct FileCopyDisplayTests {
    private func sample() -> (Workspace,FileCopyReview) {
        let workspace = Workspace()
        let first = PairedDevice(name:"Studio"), second = PairedDevice(name:"MacBook")
        workspace.state.devices = [first,second]
        let area = UUID(), id = UUID()
        let left = FileLocationReference(workspace:id,area:area,page:UUID(),binding:UUID(),revision:"redacted")
        let right = FileLocationReference(workspace:id,area:area,page:UUID(),binding:UUID(),revision:"redacted")
        let source = FileLocation(reference:left,provider:.apple,name:"Files",device:second.id,root:"Research",
                                  status:.available,actions:[.read])
        let target = FileLocation(reference:right,provider:.host,name:"Files",device:first.id,root:"Read only",
                                  status:.available,actions:[.create],outputRoot:"Approved outputs")
        let review = FileCopyReview(source:source,target:target,origin:second.id,host:first.id,
                                    original:"Index.csv",destination:"Approved outputs",name:"Index-2.csv",
                                    bytes:1420,approval:"never shown")
        return (workspace,review)
    }

    @Test func nonemptyUploadNotice() {
        let key = "OneDrive uploads require a nonempty file."
        #expect(L10n.lookup(key,language:.english) == key)
        #expect(L10n.lookup(key,language:.simplifiedChinese) == "OneDrive 无法上传空文件。")
    }

    @Test func distinctDeviceAndWriteLocation() {
        let (workspace,review) = sample()
        let from = workspace.copyLabel(review.source)
        let to = workspace.copyLabel(review.target,saving:true)
        #expect(from.contains("MacBook") && from.contains("Research"))
        #expect(to.contains("Studio") && to.contains("Approved outputs"))
        #expect(!to.contains("Read only") && !to.contains("redacted"))
        #expect(FileCopyMessage.text(.unknown) != FileCopyMessage.text(.verified))
        #expect(FileCopyMessage.text(.partial) != FileCopyMessage.text(.cancelled))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FILE_COPY_EVIDENCE"] != nil))
    func bilingualReviewLayout() throws {
        let folder = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["AIDES_FILE_COPY_EVIDENCE"]))
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let suite = "aides.review." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let local = DesktopLocalization(preferences:defaults)
        let (workspace,review) = sample()
        try DesktopLocalization.$shared.withValue(local) {
            for dark in [false,true] {
                local.language = dark ? .simplifiedChinese : .english
                #expect(FileCopyMessage.text(.verified).contains(dark ? "云端同步" : "Cloud sync"))
                let width: CGFloat = dark ? 350 : 465
                let content = FileCopySummary(workspace:workspace,review:review)
                    .desktopUIFont(.body).padding(20).frame(width:width,alignment:.leading)
                    .fixedSize(horizontal:false,vertical:true)
                    .background(Color(nsColor:.windowBackgroundColor))
                    .environment(\.desktopTypography,DesktopTypography(ui:dark ? 18 : 13))
                    .environment(\.colorScheme,dark ? .dark : .light)
                let view = NSHostingView(rootView:content)
                let size = view.fittingSize
                #expect(size.width == width && size.height > 180)
                let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:.borderless,backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
                view.cacheDisplay(in:view.bounds,to:image)
                let data = try #require(image.representation(using:.png,properties:[:]))
                try data.write(to:folder.appending(path:dark ? "F05-review-zh.png" : "F05-review-en.png"))
                window.close()
            }
        }
    }
}
#endif
