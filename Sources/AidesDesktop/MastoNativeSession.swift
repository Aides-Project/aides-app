import AidesCore
import Foundation
import Observation

/// One panel per live display grant. No service output enters package state,
/// a draft, a language model or an automatic refresh.
@MainActor @Observable
final class MastoNativeSession {
    let client: ComponentClient
    let binding: ComponentJSON
    let access: MastoNativeAccess
    private let page: ComponentPage
    private let lease: ComponentServiceDraft
    private let connected: () -> Bool
    private let linksFor: (ComponentJSON, ComponentJSON, ComponentJSON) -> ComponentServiceLinks?
    private let bookmarksChanged: (String) -> Void
    private let posted: (MastoDraft) -> Bool
    private let now: () -> Date
    private var closed = false
    private var work: Task<Void,Never>?
    private(set) var busy = false
    private(set) var pending: ComponentJSON?
    private(set) var draft = emptyDraft
    private(set) var preview: MastoNativePreview?
    private(set) var links: ComponentServiceLinks?
    private(set) var result: ComponentJSON?
    private(set) var operation = ""
    private(set) var notice: String?
    private(set) var unknown = false
    private(set) var pageNumber = 1
    private(set) var filters = ["author":"","query":""]
    private var target: (id: String, author: String)?
    private var started = Date.distantPast
    static let emptyDraft = MastoDraft(body:"",visibility:"",language:"",warning:"",authorship:"")
    var rows: [ComponentJSON] { result?.items("items") ?? [] }
    var current: Bool {
        !closed && lease.current(client,binding:binding,page:page,online:connected()) &&
            MastoNativeAccess(client,binding:binding,page:page) == access
    }
    var deadline: Date { lease.deadline(in:client) }
    var locked: Bool { busy || pending != nil || !current }

    init?(client: ComponentClient, binding: ComponentJSON, page: ComponentPage, connected: @escaping () -> Bool,
          linksFor: @escaping (ComponentJSON, ComponentJSON, ComponentJSON) -> ComponentServiceLinks?,
          bookmarksChanged: @escaping (String) -> Void, posted: @escaping (MastoDraft) -> Bool,
          now: @escaping () -> Date = { .now }) {
        guard let access = MastoNativeAccess(client,binding:binding,page:page),
              let lease = ComponentServiceDraft(client,binding:binding,page:page),
              lease.current(client,binding:binding,page:page,online:connected()) else { return nil }
        self.client = client
        self.binding = binding
        self.access = access
        self.page = page
        self.lease = lease
        self.connected = connected
        self.linksFor = linksFor
        self.bookmarksChanged = bookmarksChanged
        self.posted = posted
        self.now = now
    }

    func close() {
        closed = true
        work?.cancel()
        pending = nil
        clear()
        draft = Self.emptyDraft
        filters = ["author":"","query":""]
    }

    private func clear() {
        operation = ""
        links = nil
        preview = nil
        notice = nil
        result = nil
        target = nil
    }

    func edit(_ value: MastoDraft) {
        guard !locked else { return }
        draft = value
        preview = nil
        if operation == "preview" || operation == "post" { clear() }
    }

    func expirePreview() {
        guard !locked, let preview, preview.submission(draftInput,now:now()) == nil else { return }
        clear()
        notice = "expired"
    }

    func checkedOriginal() {
        guard !locked, unknown else { return }
        unknown = false
        clear()
    }

    private var draftInput: ComponentJSON {
        .object(["resource":.string(access.resource),"body":.string(draft.body),"visibility":.string(draft.visibility),
                 "language":.string(draft.language),"warning":.string(draft.warning),"authorship":.string(draft.authorship)])
    }

    var canSave: Bool {
        !draft.body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && draft.body.utf8.count <= 16_384 &&
        draft.warning.utf8.count <= 4096 && ["public","unlisted","private","direct"].contains(draft.visibility) &&
        ["self","assisted"].contains(draft.authorship) && draft.language.wholeMatch(of:/[a-z]{2}/) != nil &&
        Locale.LanguageCode.isoLanguageCodes.contains(Locale.LanguageCode(draft.language))
    }

    var canPreview: Bool {
        guard canSave, !unknown, access.allowed.contains("preview"),
              draft.warning.trimmingCharacters(in:.whitespacesAndNewlines) == draft.warning,
              !draft.warning.contains(where:\.isNewline), !draft.warning.contains("@"), !draft.warning.contains("＠"),
              draft.authorship != "assisted" || draft.body.contains(/(?:^|\s)#AI(?:$|\s)/),
              let mentions = MastoNativePreview.recipients(draft.body) else { return false }
        return draft.visibility != "direct" || mentions != "none"
    }

    func requestPreview() {
        guard !locked, canPreview else { return }
        invoke("preview",input:draftInput)
    }

    func post() {
        guard !locked, canPreview, let preview else { return }
        guard let input = preview.submission(draftInput,now:now()) else { expirePreview(); return }
        let since = started
        invoke("post",input:input,since:since,author:preview.author)
    }

    func list(_ name: String, author: String, query: String, page number: Int = 1) {
        guard !locked, ["home","bookmarks"].contains(name), access.allowed.contains(name),
              author.utf8.count <= 320, query.utf8.count <= 512, (1...10).contains(number) else { return }
        if number != 1 {
            guard operation == name, result != nil, filters == ["author":author,"query":query],
                  number == pageNumber - 1 || (number == pageNumber + 1 && result?.text("next") == String(number))
            else { return }
        }
        pageNumber = number
        filters = ["author":author,"query":query]
        invoke(name,input:.object(["resource":.string(access.resource),"author":.string(author),
                                   "query":.string(query),"page":.string(String(number))]))
    }

    func detail(_ item: ComponentJSON) {
        guard !locked, ["home","bookmarks"].contains(operation), rows.contains(item) else { return }
        invoke("detail",input:.object(["resource":.string(access.resource),"id":.string(item.fieldID)]),item:item)
    }

    func changeBookmark(_ item: ComponentJSON) {
        guard !locked, !unknown, operation == "detail", rows == [item] else { return }
        let name = item.flag("bookmarked") ? "unbookmark" : "bookmark"
        invoke(name,input:.object(["resource":.string(access.resource),"id":.string(item.fieldID),
                    "author":.string(item.text("author")),"version":.string(item.text("version"))]),item:item)
    }

    private func invoke(_ name: String, input: ComponentJSON, item: ComponentJSON? = nil, since: Date? = nil, author: String? = nil) {
        guard access.allowed.contains(name), let action = page.action(name), input.text("resource") == access.resource,
              (try? ComponentPage.parameters(action,state:input,row:.null)) == input else { return }
        clear()
        started = since ?? now()
        operation = name
        if let item { target = (item.fieldID,item.text("author")) }
        if let author { target = ("",author) }
        let key = ComponentJSON.string(UUID().uuidString)
        launch(key,decision:nil) {
            try await self.client.pageRequest("invoke",binding:self.binding,fields:[
                "source":.string(name),"operation":.string(name),"input":input,
                "readOnly":.bool(false),"requestID":key])
        }
    }

    private var expired: Bool {
        operation == "post" && (now() < started || now() >= started.addingTimeInterval(300))
    }

    func decide(_ request: ComponentJSON, allow: Bool) {
        guard pending == request, !busy, current, let key = request["approval"] else { return }
        pending = nil
        let permitted = allow && !expired
        launch(key,decision:permitted) {
            try await self.client.pageRequest("approve",binding:self.binding,fields:["approval":key,"allow":.bool(permitted && !self.expired)])
        }
    }

    func pickup(_ request: ComponentJSON, interval: Duration = .seconds(2)) async {
        guard pending == request, let key = request["approval"],
              let reply = await client.pickup(request,binding:binding,visible:{
                  self.current && self.pending == request
              },interval:interval,accessLost:{ self.close() }),
              pending == request, !busy, current else { return }
        pending = nil
        launch(key,decision:true) { reply }
    }

    private func launch(_ key: ComponentJSON, decision: Bool?,
                        send: @escaping @MainActor () async throws -> ComponentJSON) {
        busy = true
        work = Task {
            defer { work = nil; busy = false }
            guard current, !Task.isCancelled else { close(); return }
            do {
                let reply = try await send()
                guard current, !Task.isCancelled else { close(); return }
                switch reply.text("status") {
                case "waiting" where decision == nil && reply["approval"] == key && !reply.text("summary").isEmpty:
                    pending = reply
                case "denied","cancelled":
                    notice = expired ? "expired" : "denied"
                    if operation == "bookmarks" { bookmarksChanged("failed") }
                case "ok":
                    guard let data = reply["data"], access.matches(data),
                          !MastoNativeAccess.writes.contains(operation) || decision == true,
                          accept(data,key:key) else { throw ServerError.invalidResponse }
                default: throw ServerError.invalidResponse
                }
            } catch {
                guard current, !Task.isCancelled else { close(); return }
                if operation == "bookmarks" { bookmarksChanged("failed") }
                if MastoNativeAccess.writes.contains(operation) {
                    let status = await client.confirmedStatus(of:key,for:binding)
                    guard current, !Task.isCancelled else { close(); return }
                    if operation != "post" { bookmarksChanged("stale") }
                    if status == "failed" || status == "denied" { notice = "failed" }
                    else {
                        notice = status == "ok" ? "check" : "unknown"
                        unknown = true
                    }
                } else if case ServerError.response(let code,_) = error, [401,403,404].contains(code) {
                    close()
                    await client.refresh(force:true)
                } else { notice = operation == "preview" ? "invalid" : "failed" }
            }
        }
    }

    private func accept(_ data: ComponentJSON, key: ComponentJSON) -> Bool {
        let status = data.text("status")
        guard let items = data["items"]?.arrayValue, let action = page.action(operation),
              !data.text("asOf").isEmpty else { return false }
        if ["offline","removed","rateLimited"].contains(status) {
            guard items.isEmpty, !MastoNativeAccess.writes.contains(operation) else { return false }
            notice = status
        } else {
            switch operation {
            case "preview":
                guard status == "ok", items.count == 1,
                      let value = MastoNativePreview(input:draftInput,row:items[0],instance:access.instance,started:started)
                else { return false }
                if value.submission(draftInput,now:now()) == nil { notice = "expired" }
                else { preview = value }
                return true
            case "post":
                guard status == "ok", items.count == 1, let row = items.first,
                      row.fieldID.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil,
                      row.text("visibility") == draft.visibility, row.text("title") == target?.author,
                      ["verified","notAuthorized","unavailable"].contains(row.text("readback")),
                      let handle = row.text("title").wholeMatch(of:/@([A-Za-z0-9_]{1,64})@(.+)/),
                      handle.2 == access.instance, row.text("link") == "https://" + access.instance + "/@" + handle.1 + "/" + row.fieldID
                else { return false }
                if !posted(draft) { notice = "cleanup" }
                draft = Self.emptyDraft
            case "home","bookmarks":
                guard ["ok","partial","empty"].contains(status), items.count <= 20,
                      status != "empty" || items.isEmpty, Set(items.map(\.fieldID)).count == items.count,
                      items.allSatisfy({ Self.valid($0,reveal:false) }) else { return false }
                if status != "ok" { notice = status }
            default:
                guard status == "ok", let target, items.count == 1, let item = items.first,
                      item.fieldID == target.id, item.text("author") == target.author,
                      Self.valid(item,reveal:operation == "detail") else { return false }
                if operation != "detail" {
                    guard item.flag("bookmarked") == (operation == "bookmark") else { return false }
                    bookmarksChanged("stale")
                    notice = operation
                }
            }
        }
        if operation == "bookmarks" { bookmarksChanged(status) }
        result = data
        if ["home","bookmarks","detail"].contains(operation) { links = linksFor(action,data,key) }
        return true
    }

    private static func valid(_ item: ComponentJSON, reveal: Bool) -> Bool {
        item.fieldID.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil && item.text("author").hasPrefix("@") &&
        item.text("version").wholeMatch(of:/[a-f0-9]{64}/) != nil && item["bookmarked"]?.boolValue != nil &&
        item["sensitive"]?.boolValue != nil && item["warning"]?.stringValue != nil &&
        ["private","direct","unlisted","public"].contains(item.text("visibility")) &&
        (reveal || item.text("body").isEmpty || (!item.flag("sensitive") && item.text("warning").isEmpty))
    }
}
