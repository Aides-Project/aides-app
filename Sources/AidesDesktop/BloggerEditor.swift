import AidesCore
import Foundation

struct BloggerEditor {
    typealias J = ComponentJSON

    struct Target: Equatable {
        let blog, post: String

        init?(_ fields: J) {
            blog = fields.text("resource")
            post = fields.text("id")
            guard BloggerAccess.valid(blog), post.isEmpty || BloggerAccess.valid(post) else { return nil }
        }

        var fields: J { .object(["resource":.string(blog),"id":.string(post)]) }
    }

    struct TextDraft: Equatable {
        var title = ""
        var body = ""
        var labels = ""
        var empty: Bool { title.isEmpty && body.isEmpty && labels.isEmpty }
        var tags: [String] {
            labels.isEmpty ? [] : labels.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) }
        }
        var preview: String { [title,body,tags.joined(separator:", ")].joined(separator:"\n\n") }

        var valid: Bool {
            func safe(_ text: String, multiline: Bool = false) -> Bool {
                !text.unicodeScalars.contains {
                    !(multiline && $0.value == 10) && ($0.properties.isBidiControl ||
                        CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0))
                }
            }
            return (1...150).contains(title.utf8.count) && title.trimmingCharacters(in:.whitespaces) == title &&
                safe(title) && !title.contains(where: { "<>".contains($0) }) &&
                body.utf8.count <= 8192 && !body.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
                safe(body,multiline:true) && labels.utf8.count <= 200 && tags.count <= 20 &&
                Set(tags).count == tags.count && tags.allSatisfy {
                    (1...100).contains($0.utf8.count) && safe($0) && !$0.contains(where: { "<>".contains($0) })
                }
        }

        func matches(_ row: J) -> Bool {
            row.text("title").utf8.elementsEqual(title.utf8) && row.text("body").utf8.elementsEqual(body.utf8) &&
                row["labels"]?.stringValue?.utf8.elementsEqual(tags.joined(separator:",").utf8) == true
        }
    }

    struct Review {
        let deadline: ContinuousClock.Instant
        let version: String
        let author, domain: String
        let remote: J?
        let save: String?

        static func parse(_ response: J, for target: Target, draft: TextDraft,
                          deadline: ContinuousClock.Instant) -> Review? {
            let author = response.text("author"), domain = response.text("domain")
            let version = response.text("version"), rows = response.items("items")
            guard response.text("source") == "blogger", response.text("status") == "ok",
                  response.text("resource") == target.blog, response["items"]?.arrayValue != nil,
                  response.text("preview").utf8.elementsEqual(draft.preview.utf8),
                  ["ADMIN","AUTHOR"].contains(response.text("role")),
                  author.wholeMatch(of: /[0-9]{1,32}/) != nil, author.contains(where: { $0 != "0" }),
                  domain.utf8.count <= 253, domain.wholeMatch(of: /(?:[a-z0-9][a-z0-9-]{0,62}\.)+[a-z]{2,63}/) != nil,
                  !domain.contains("-."), version.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  let different = response["different"]?.boolValue else { return nil }
            if target.post.isEmpty {
                guard rows.isEmpty, different else { return nil }
            } else {
                guard rows.count == 1, let row = rows.first, row.fieldID == target.post,
                      row.text("state") == "DRAFT", row.text("author") == author, row.flag("editable"),
                      !row.text("updated").isEmpty, row["body"]?.stringValue != nil,
                      different != draft.matches(row) else { return nil }
            }
            return Review(deadline:deadline, version:version, author:author, domain:domain, remote:rows.first,
                          save:target.post.isEmpty ? "create" : different ? "edit" : nil)
        }
    }

    private(set) var target: Target?
    var draft = TextDraft() { didSet { invalidate() } }
    private var initialDraft = TextDraft()
    var hasEdits: Bool { draft != initialDraft || (scheduled && receipt == nil) }
    var zone = "UTC" { didSet { invalidate() } }
    var scheduled = false { didSet { invalidate() } }
    var date = Date.now.addingTimeInterval(3600) { didSet { invalidate() } }
    var confirmed = false
    private(set) var review: Review?
    private(set) var receipt: J?
    private(set) var queue: J?
    private var pending: ContinuousClock.Instant?
    private(set) var revision = UUID()
    private(set) var expired = false

    mutating func invalidate() {
        review = nil
        receipt = nil
        queue = nil
        pending = nil
        confirmed = false
        expired = false
        revision = UUID()
    }

    mutating func expire(at deadline: ContinuousClock.Instant) {
        guard review?.deadline == deadline else { return }
        invalidate()
        expired = true
    }

    mutating func start(_ selected: Target, row: J? = nil) {
        target = selected
        zone = TimeZone.knownTimeZoneIdentifiers.contains(TimeZone.current.identifier) ? TimeZone.current.identifier : "UTC"
        draft = TextDraft(title:row?.text("title") ?? "",body:row?.text("body") ?? "",labels:row?.text("labels") ?? "")
        initialDraft = draft
        scheduled = false
    }

    var timestamp: String? {
        guard zone == "UTC" || TimeZone.knownTimeZoneIdentifiers.contains(zone),
              let zone = TimeZone(identifier:zone) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return formatter.string(from:date)
    }

    var action: String? {
        guard let review else { return nil }
        return review.save ?? (scheduled ? "schedule" : "publish")
    }

    /// The clock starts before asking for compare. Delays while a paired
    /// device reviews the request can only shorten the usable window.
    mutating func claim(_ name: String, fields: J, now: ContinuousClock.Instant = .now,
                        wall: Date = .now) -> J? {
        guard let target, target == Target(fields), draft.valid else { return nil }
        var input = target.fields.updating("title",.string(draft.title))
            .updating("body",.string(draft.body)).updating("labels",.string(draft.labels))
        if name == "compare" {
            invalidate()
            pending = now + .seconds(300)
            return input
        }
        guard name == action, confirmed, let review, now < review.deadline else { return nil }
        input = input.updating("version",.string(review.version)).updating("author",.string(review.author))
            .updating("domain",.string(review.domain))
        if name == "create" { input = input.updating("id",nil) }
        if review.save == nil {
            guard let timestamp else { return nil }
            input = input.updating("zone",.string(zone)).updating("audience",.string("public"))
            if scheduled {
                guard date.timeIntervalSince(wall) >= 121 else { return nil }
                input = input.updating("when",.string(timestamp))
            }
        }
        invalidate() // consume before invocation, including refusal, transport failure or unknown outcome
        return input
    }

    mutating func compared(_ reply: J, fields: J, now: ContinuousClock.Instant = .now) {
        guard let pending, let target, target == Target(fields) else { invalidate(); return }
        invalidate()
        guard now < pending else { expired = true; return }
        review = Review.parse(reply,for:target,draft:draft,deadline:pending)
    }

    /// Verify the adapter's post-read, including its final status and date.
    /// On create, move to that exact post so the next compare is never a second insert.
    mutating func accept(_ response: J, name: String, input: J, fields: J) -> Target? {
        guard let target, target == Target(fields), target == Target(input), BloggerAccess.writes.contains(name),
              (name == "create") == target.post.isEmpty, response.text("source") == "blogger",
              response.text("status") == "ok", response.text("resource") == target.blog,
              response["domain"] == input["domain"], response["author"] == input["author"],
              response.items("items").count == 1, let row = response.items("items").first,
              BloggerAccess.valid(row.fieldID), target.post.isEmpty || target.post == row.fieldID,
              row["author"] == input["author"], draft.matches(row), !row.text("updated").isEmpty,
              row.text("state") == (name == "publish" ? "LIVE" : name == "schedule" ? "SCHEDULED" : "DRAFT"),
              let selected = Target(target.fields.updating("id",row["id"])) else { return nil }
        if name == "schedule" {
            let parser = ISO8601DateFormatter()
            guard let expected = parser.date(from:input.text("when")) else { return nil }
            let actual = parser.date(from:row.text("published"))
            parser.formatOptions.insert(.withFractionalSeconds)
            guard (actual ?? parser.date(from:row.text("published"))) == expected else { return nil }
        }
        invalidate()
        self.target = selected
        receipt = row
        initialDraft = draft
        return selected
    }
}

extension BloggerEditor {
    /// A menu selection is a user edit, so the shared refusal path can
    /// preserve these two visible IDs without retaining any service result.
    static func select(_ target: Target, form: inout ComponentActionForm) {
        form.clearSubmission()
        for key in ["resource","id"] {
            form.fields = form.fields.updating(key,target.fields[key])
            form.userEdited(.object(["type":.string("input"),"id":.string(key)]))
        }
    }

    enum Outcome { case ready, readOnly, unknown }

    mutating func receive(_ data: J, form: inout ComponentActionForm, approved: Bool) -> Outcome {
        guard let name = form.actionID, let input = form.submittedRow,
              form.fields == form.submittedFields, data.text("source") == "blogger",
              name == "blogs" || data["resource"] == form.fields["resource"] else {
            form.clearSubmission()
            invalidate()
            return .unknown
        }
        if name == "queue" {
            form.clearSubmission()
            guard ["ok","partial"].contains(data.text("status")), data["items"] == nil || data["items"] == .array([]),
                  let drafts = data["drafts"]?.intValue, drafts >= 0,
                  let scheduled = data["scheduled"]?.intValue, scheduled >= 0 else { return .unknown }
            queue = data
            return .ready
        }
        if BloggerAccess.reads.contains(name) {
            form.result = data
            return .ready
        }
        if name == "compare" {
            compared(data,fields:form.fields)
            // A ticket and an unsent draft must not become page references.
            if review == nil {
                if data.items("items").isEmpty { form.clearSubmission() }
                else { form.result = .object(["items":.array(data.items("items"))]) }
                return .readOnly
            }
            form.clearSubmission()
            return .ready
        }
        form.clearSubmission()
        guard approved, let selected = accept(data,name:name,input:input,fields:form.fields) else {
            invalidate()
            return .unknown
        }
        Self.select(selected,form:&form)
        return .ready
    }
}
