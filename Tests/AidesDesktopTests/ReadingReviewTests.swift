import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ReadingReviewTests {
    @Test func onlyRecognizedSyntaxInfluencesTheLocalExtension() throws {
        let expected = ["swift", "py", "js", "ts", "sh", "sql", "json", "html", "css", "yaml", "diff", "mmd", "txt"]
        #expect(ChatCodeSyntax.allCases.map { $0.exportChoice.suffix } == expected)
        for raw in ["../app", "AppleScript", "app", "command", "shell;exit", "unknown"] {
            #expect(ChatCodeSyntax(raw).exportChoice.filename == "Code.txt")
        }
        for suffix in expected + ["png", "csv", "aidescanvas"] {
            let choice = ReadingExport(basename: "Sample", suffix: suffix, scope: "Fixture")
            let destination = FileManager.default.temporaryDirectory.appending(path: choice.filename)
            #expect(choice.accepts(destination))
            #expect(!choice.accepts(destination.appendingPathExtension("app")))
            let remote = try #require(URL(string: "https://example.invalid/" + choice.filename))
            #expect(!choice.accepts(remote))
        }
    }

    @Test func liveSourceMustMatchReferenceKeyKindAndVersion() {
        let location = SourceLocation(UUID(), version: 2)
        let source = ContextCitation(id:"R1",kind:.reference,location:location,label:"Report")
        let changed = ContextCitation(id:"R1",kind:.reference,location:.init(location.id,version:3),label:"Report")
        let alias = ContextCitation(id:"R2",kind:.reference,location:location,label:"Report")
        let memory = ContextCitation(id:"R1",kind:.memory,location:location,label:"Report")
        #expect(ChatCitation.matches(source,expected:source))
        #expect(ChatCitation.matches(source,expected:nil))
        #expect(!ChatCitation.matches(changed,expected:source))
        #expect(!ChatCitation.matches(alias,expected:source))
        #expect(!ChatCitation.matches(memory,expected:source))
        #expect(!ChatCitation.matches(memory,expected:nil))
    }

    @Test func componentNavigationCannotAdoptAReplacementSource() {
        let task = UUID(), locator = UUID(), page = UUID(), installation = UUID(), binding = UUID()
        func make(_ installed: UUID, _ connector: UUID, _ destination: UUID, _ expires: Date? = nil) -> ComponentChatCard {
            .init(id: locator, task: task, installation: installed, binding: connector, page: destination,
                  component:"Fixture",operation:"read",source:"Example",layout:"list",fields:["name"],
                  rows:[["name":.string("Synthetic")]],partial:false,createdAt:.distantPast,expires:expires,action:nil)
        }
        let original = make(installation,binding,page)
        let request = ChatCardOpen(original,index:0)
        #expect(request.matches(original))
        #expect(!request.matches(make(UUID(),binding,page)))
        #expect(!request.matches(make(installation,UUID(),page)))
        #expect(!request.matches(make(installation,binding,UUID())))
        #expect(!request.matches(make(installation,binding,page,.distantPast)))
        #expect(!ChatCardOpen(original,index:1).matches(original))
        #expect(!ChatCardOpen().matches(original))
    }

    @Test func plotExportRequiresAnExplicitLiveConnectorAndEnabledArea() async {
        let area = UUID()
        let page: ComponentJSON = .object([
            "id":.string("panel"), "area":.string(area.uuidString), "entry":.string("chart"),
            "kind":.string("view"), "enabled":.bool(true), "installation":.string("sample"),
            "connector":.string("read"), "connectorVersion":.number(3)
        ])
        let binding: ComponentJSON = .object([
            "id":.string("read"), "area":.string(area.uuidString), "kind":.string("connector"),
            "installation":.string("sample"), "enabled":.bool(true), "version":.number(3),
            "selectionRestricted":.bool(false)
        ])
        for fault in ["none", "restricted", "legacy", "stale", "disabled", "unavailable"] {
            let row = switch fault {
            case "restricted": binding.updating("selectionRestricted", .bool(true))
            case "legacy": binding.updating("selectionRestricted", nil)
            case "stale": binding.updating("version", .number(4))
            default: binding
            }
            let client = ComponentClient(area:area) { _ in
                .object(["revision":.number(1), "areaEnabled":.bool(fault != "disabled"),
                         "installations":.array([.object(["id":.string("sample")])]),
                         "unavailablePages":.array(fault == "unavailable" ? [.string("panel")] : []),
                         "bindings":.array([row,page])])
            }
            await client.refresh()
            #expect(PlotExportLease.permits(page,in:client) == (fault == "none"))
            if fault == "disabled" { #expect(client.chatViews().isEmpty) }
            client.invalidate()
            #expect(!PlotExportLease.permits(page,in:client))
        }
    }

    @Test func bookmarkResetsScrollOnlyWhenChangingPageOrSheet() {
        let bookmark = DocumentBookmark()
        bookmark.zoom = 2
        bookmark.offset = CGPoint(x:31, y:80)
        bookmark.page = 0
        #expect(bookmark.offset.x == 31)
        bookmark.page = 2
        #expect(bookmark.offset == .zero && bookmark.zoom == 2)
        bookmark.offset.y = 110
        bookmark.sheet = "Summary"
        #expect(bookmark.offset == .zero && bookmark.page == 2)
        #expect(DocumentBookmark().page == 0)
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_EVIDENCE"] != nil))
    func nativeReadersAtWindowBreakpoints() throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_EVIDENCE"])
        let directory = URL(fileURLWithPath:path)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let suite = "aides.readers." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let locale = DesktopLocalization(preferences:preferences)
        try DesktopLocalization.$shared.withValue(locale) {
            let cases = [(1160,780,13,13,16),(820,522,13,10,11),(570,420,13,13,16),(571,420,13,13,16),
                         (550,400,20,26,28),(650,480,20,26,28),(320,300,20,26,28)]
            for (w,h,ui,code,content) in cases {
                for dark in [true,false] {
                    let chinese = dark != (w == 820 || w == 571)
                    locale.language = chinese ? .simplifiedChinese : .english
                    let message = chinese ? "工作区季报 · 供审阅" : "Quarterly report · for review"
                    let heading = chinese ? "报告" : "Report"
                    let metadata: ComponentJSON = .object([
                        "name":.string(heading + " 2026 Q4.txt"), "size":.number(Double(message.utf8.count)),
                        "kind":.string("external"),
                        "preview":.object(["type":.string("text"),"text":.string(message)])
                    ])
                    let preview = try ComponentFilePreview(metadata,action:"preview",epoch:UUID())
                    let width = CGFloat(w), height = CGFloat(h)
                    let view = ComponentFilePreviewSheet(item:preview, host:"Studio · " + L10n.text("Workspace host"),
                                                         active:true,server:nil)
                        .frame(width:width,height:height)
                        .background(Color(nsColor:.windowBackgroundColor))
                        .environment(\.desktopTypography, DesktopTypography(ui:ui,code:code,content:content))
                        .environment(\.colorScheme,dark ? .dark : .light)
                    let host = NSHostingView(rootView:view)
                    let window = NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),
                                          styleMask:.borderless,backing:.buffered,defer:false)
                    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = host
                    host.layoutSubtreeIfNeeded()
                    #expect(host.bounds.size == CGSize(width:width,height:height))
                    let image = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                    host.cacheDisplay(in:host.bounds,to:image)
                    let bytes = try #require(image.representation(using:.png,properties:[:]))
                    let filename = "\(w)x\(h)-\(chinese ? "zh" : "en")-\(dark ? "dark" : "light")-\(ui)-\(code)-\(content).png"
                    try bytes.write(to:directory.appending(path:filename))
                }
            }
        }
    }
    #endif
}
