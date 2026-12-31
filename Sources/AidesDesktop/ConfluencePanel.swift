import AidesCore
import SwiftUI

/// The page controls explicit reads. This native panel owns all local
/// writing and the one-use result, including the final approval handoff.
struct ConfluencePanel: View {
    let access: ConfluenceAccess
    let selection: ConfluenceSelection?
    let language: AppLanguage
    @Binding var book: ConfluenceNotebook
    let perform: (ConfluenceRequest) -> Void
    let dismiss: () -> Void
    @ViewState private var selected = ""
    @ViewState private var composing = false

    private var draft: ConfluenceDraft { book.draft }
    private var mode: String { book.mode }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Label("Confluence",systemImage:"doc.on.doc").desktopUIFont(.headline)
            NativePanelFact(L10n.text("Account", id: "component.forms.account", language: language), access.label)
            if selection?.result.text("site").isEmpty != false {
                NativePanelFact(L10n.text("Root page", language: language), ConfluenceAccess.root(access.resource) ?? access.resource)
            }
            DisclosureGroup(L10n.text("Source details", language: language)) {
                NativePanelFact(L10n.text("Account ID", language: language), access.accountID)
                NativePanelFact(L10n.text("Resource", language: language), access.resource)
            }.textSelection(.enabled)
            if let selection {
                metadata(selection)
                if let deadline = selection.deadline, let item = selection.rows.first {
                    preview(selection,item)
                        .task(id:selection.input.text("_selection")) {
                            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
                            if !Task.isCancelled { dismiss() }
                        }
                } else {
                    navigation(selection)
                }
            }
            if selection?.deadline == nil {
                DisclosureGroup(L10n.text("Local writing and remote changes", language: language),isExpanded:$composing) {
                    editor.padding(.top,8)
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .preference(key: SettingsDraftKey.self, value: book.hasEdits)
        .onChange(of:selection?.input.text("_selection")) { selected = "" }
    }

    /// Show the instant the host checked the source, including local offset
    /// so the repeated hour at the end of daylight saving stays unambiguous.
    nonisolated static func checkedAt(_ raw: String, language: AppLanguage, zone: TimeZone = .autoupdatingCurrent) -> String {
        guard !raw.isEmpty else { return "" }
        let fractional = raw.contains(".")
        guard let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds:fractional).parse(raw) else { return "—" }
        let locale = language.resolved.locale
        let style = Date.FormatStyle(date:.abbreviated,time:.standard,locale:locale,timeZone:zone)
            .timeZone(.iso8601(.long))
        return date.formatted(fractional ? style.secondFraction(.fractional(3)) : style)
    }

    @ViewBuilder private func metadata(_ response: ConfluenceSelection) -> some View {
        let result = response.result
        if !result.text("site").isEmpty {
            NativePanelFact(L10n.text("Site", id: "component.forms.site", language: language), result.text("site"))
            NativePanelFact(L10n.text("Space", id: "component.confluence.space", language: language), result.text("space"))
            NativePanelFact(L10n.text("Root page", language: language), result.text("root"))
        }
        let notice = switch result.text("status") {
        case "empty": L10n.text("No matches", id: "component.confluence.noMatches", language: language)
        case "partial": L10n.text("Partial results. Narrow your search if there are no more pages.", language: language)
        case "offline": L10n.text("Offline. Reconnect and read again.", language: language)
        case "rateLimited":
            if let seconds = result["retryAfter"]?.intValue {
                L10n.plural("component.confluence.retryAfter", count: seconds, language: language)
            } else {
                L10n.text("Rate limited. Retry after \(result["retryAfter"]?.printable ?? "—") seconds.",
                    id: "component.confluence.retryAfterUnavailable", language: language)
            }
        default: ""
        }
        let checked = Self.checkedAt(result.text("asOf"),language:language)
        if !notice.isEmpty { Text(verbatim: notice).desktopUIFont(.callout) }
        NativePanelFact(L10n.text("Checked", id: "component.confluence.checkedAt", language: language), checked)
        if ConfluenceAccess.writes.contains(response.operation) {
            if response.verified {
                Label(response.operation == "save" ? L10n.text("Draft verified. Unpublished.", language: language) :
                    L10n.text("Published version verified", language: language),systemImage:"checkmark.circle")
            } else {
                Text(L10n.text("Readback mismatch. Check Confluence before another review.", language: language))
                    .foregroundStyle(DesktopWarning())
            }
        }
    }

    @ViewBuilder private func navigation(_ response: ConfluenceSelection) -> some View {
        if ConfluenceAccess.lists.contains(response.operation) && ["ok","partial","empty"].contains(response.result.text("status")) {
            NativePanelActions {
                if let back = response.turn(response.page - 1) {
                    Button(L10n.text("Previous", id: "component.forms.previousPage", language: language)) { perform(back) }
                }
                Text(verbatim:L10n.text("Page \(response.page.formatted(.number.locale(language.resolved.locale)))",
                    id: "component.forms.page", language: language))
                if let next = response.turn(response.page + 1) {
                    Button(L10n.text("Next", id: "component.forms.nextPage", language: language)) { perform(next) }
                }
            }
        }
        if !response.rows.isEmpty {
            DesktopPicker(L10n.text("Choose page",
                id: "component.confluence.choosePage", language: language), selection: $selected, options: [
                DesktopOption("", L10n.text("Choose…", id: "component.forms.chooseOption", language: language))
            ] + response.rows.map { DesktopOption($0.fieldID, $0.text("title"), detail: $0.fieldID) })
            .accessibilityIdentifier("confluence-page")
            if let read = response.open(selected) {
                if access.allowed.contains(read.operation) {
                    Button(L10n.text("Read latest", id: "component.confluence.readLatest", language: language)) { perform(read) }
                }
                if let children = response.open(selected,children:true), access.allowed.contains("tree") {
                    Button(L10n.text("Browse children", language: language)) { perform(children) }
                }
                Button(L10n.text("Use as target", language: language)) {
                    book.target = selected
                    book.mode = read.operation == "draft" ? "publish" : "save"
                    composing = true
                }
            }
        }
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L10n.text("Local text stays in this page session. Keep a separate copy before leaving or changing roots.", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DesktopPicker(L10n.text("Change", id: "component.confluence.changeMode", language: language), selection: $book.mode, options: [
                .init("save", L10n.text("New child draft", language: language)),
                .init("publish", L10n.text("Publish a draft", language: language)),
                .init("update", L10n.text("Append to a page", language: language))
            ])
            let target = mode == "save" ? L10n.text("Parent page ID", language: language) :
                mode == "publish" ? L10n.text("Remote draft ID", language: language) : L10n.text("Page ID", language: language)
            TextField(target,text:$book.target).desktopInput().accessibilityLabel(target)
            if let review = ConfluenceRequest.preview(resource:access.resource,id:book.target,mode:mode) {
                if mode != "publish" {
                    if mode == "save" {
                        TextField(L10n.text("New title",
                            id: "component.confluence.newTitle", language: language),text:$book.draft.title).desktopInput()
                        if !draft.title.isEmpty && !ConfluenceDraft.plain(draft.title, bytes: 255) {
                            Text(L10n.text("Use one plain-text line of up to 255 bytes.", language: language))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                    }
                    let label = L10n.text("Your new paragraphs", language: language)
                    Text(label)
                    TextEditor(text:$book.draft.body).frame(height:116)
                        .desktopInput(.multiline)
                        .accessibilityLabel(label)
                    Text(verbatim: L10n.text("\(draft.body.utf8.count.formatted(.number.locale(language.resolved.locale))) / 8192 bytes (up to 200 lines)",
                        id: "component.confluence.bodyBytes", language: language))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    if !draft.body.isEmpty && !ConfluenceDraft.plain(draft.body, bytes: 8192, body: true) {
                        Text(L10n.text("Check for blank text, control characters or text over the limit.", language: language))
                            .foregroundStyle(DesktopWarning())
                    }
                } else {
                    Text(L10n.text("Only your own never-published draft can be published, exactly as reviewed.", language: language))
                }
                if access.allowed.contains(mode) && access.allowed.contains("review") {
                    Button(reviewTitle) { perform(review) }.buttonStyle(.desktopFlatProminent).disabled(!draft.ready(mode))
                        .accessibilityIdentifier("confluence-review-" + mode)
                } else {
                    Text(L10n.text("To request this change, enable review and this action for the account and area.", language: language))
                }
            }
        }
    }

    private var reviewTitle: String {
        switch mode {
        case "save": L10n.text("Review new draft", language: language)
        case "publish": L10n.text("Review publication", language: language)
        default: L10n.text("Review changes", id: "component.confluence.reviewChanges", language: language)
        }
    }

    private var submitTitle: String {
        switch mode {
        case "save": L10n.text("Save remote draft", language: language)
        case "publish": L10n.text("Publish unchanged", language: language)
        default: L10n.text("Append paragraphs", id: "component.confluence.append", language: language)
        }
    }

    @ViewBuilder private func preview(_ response: ConfluenceSelection, _ item: ComponentJSON) -> some View {
        let visibility = item.text("visibility").components(separatedBy:" · ")
        Text(reviewTitle).desktopUIFont(.headline)
        Text(verbatim: item.text("title")).desktopUIFont(.body, weight: .medium)
        NativePanelFact(L10n.text("Page ID", language: language), item.fieldID)
        NativePanelFact(L10n.text("Version", language: language), item.text("version"))
        if visibility[1] != response.result.text("space") {
            NativePanelFact(L10n.text("Space", id: "component.confluence.space", language: language), visibility[1])
        }
        NativePanelFact(L10n.text("Parent page", language: language), visibility[2].isEmpty ? L10n.text("No parent", language: language) : visibility[2])
        Text(visibility[0] == "restricted" ?
            L10n.text("Page or ancestor restrictions apply.", language: language) :
            L10n.text("Space permissions apply.", language: language))
        if mode == "save" {
            Text(L10n.text("This creates an unpublished child draft. Publication requires a separate review.", language: language))
            Text(verbatim:draft.title).desktopUIFont(.headline)
        } else {
            Text(mode == "publish" ? L10n.text("Remote draft → published page, unchanged", language: language) :
                 L10n.text("Current text, kept unchanged", language: language))
            Text(verbatim:item.text("body")).textSelection(.enabled)
            Text(L10n.text("Publishing or updating may notify watchers. Concurrent edits can still occur after review.", language: language))
                .foregroundStyle(DesktopWarning())
        }
        if mode != "publish" {
            Text(L10n.text("New paragraphs", language: language)).desktopUIFont(.headline)
            Text(verbatim:draft.body).textSelection(.enabled)
        }
        Text(L10n.text("One use within ten minutes. If interrupted, verify in Confluence before reviewing again.", language: language)).desktopUIFont(.callout)
        if response.mode == mode, item.fieldID == book.target, access.allowed.contains(mode),
           let write = response.write(draft) {
            Button(submitTitle) { perform(write) }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("confluence-" + mode)
        } else {
            Text(L10n.text("Recheck the target and content limits, then review again.", language: language))
        }
        Button(L10n.text("Back to local writing", language: language)) { dismiss() }
    }
}
