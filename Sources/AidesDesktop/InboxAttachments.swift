import AidesCore
import SwiftUI

/// Only a human inbox operation can consume a received attachment. Match the
/// live host declaration as well as the page input, including the save target.
enum InboxAttachmentAction: String, CaseIterable {
    case list = "attachments", preview = "attachmentpreview", save = "attachmentsave"

    func accepts(_ operation: ComponentJSON, profile: String) -> Bool {
        guard ["fastmail","outlook","gmail","icloud","imap"].contains(profile),
              operation.fieldID == rawValue, operation.text("connection") == profile,
              operation.strings("availability") == ["view"],
              let execution = operation["execution"], execution.text("adapter") == "host",
              execution["version"] == .number(1), execution.text("capability") == "service",
              execution.text("action") == (self == .save ? "create" : "read"),
              execution["profile"] == .object(["id":.string(profile)]) else { return false }
        switch self {
        case .list: return true
        case .preview: return operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
        case .save: return operation.strings("resources") == ["attachments"]
        }
    }

    func matches(_ action: ComponentJSON) -> Bool {
        var expected: [String:ComponentJSON] = ["id":.string("$row.id"),"version":.string("$row.version")]
        if self != .list { expected["attachment"] = .string("$state.incoming") }
        if self == .preview { expected["page"] = .string("$state.attachmentPage") }
        if self == .save {
            expected["resource"] = .string("attachments")
            expected["directory"] = .string("$data.filelist.directory")
        }
        return action.fieldID == rawValue && action.text("operation") == rawValue && action["input"] == .object(expected)
    }

    static func hasOutput(_ connector: ComponentJSON?) -> Bool {
        guard let grant = connector?["fileSelections"]?["output"] else { return false }
        return grant.text("resource") == "attachments" && grant.strings("actions") == ["create"]
    }
}

/// Keep opaque service references out of declarative state, results, record
/// offers and drafts. $state.incoming carries only a fresh, panel-local ID.
struct InboxAttachments {
    struct Choice: Identifiable {
        let id = UUID().uuidString
        fileprivate let token: String
        let name, digest: String
        let size: Int
    }
    let choices: [Choice]
    let row: ComponentJSON
    let binding: ComponentJSON
    let epoch: UUID
    let expiry: ContinuousClock.Instant

    init(output:ComponentJSON, row:ComponentJSON, binding:ComponentJSON, epoch:UUID,
         now:ContinuousClock.Instant = .now) throws {
        guard !row.fieldID.isEmpty, !row.text("version").isEmpty,
              let items = output["items"]?.arrayValue, items.count <= 100,
              output.text("status") == (items.isEmpty ? "empty" : "ok") else { throw ServerError.invalidResponse }
        var seen = Set<String>()
        choices = try items.map { item in
            let name = item.text("name"), token = item.text("attachment"), digest = item.text("digest")
            guard (1...8192).contains(token.utf8.count), seen.insert(token).inserted,
                  (1...255).contains(name.utf8.count), ComponentContentText.safe(name,multiline:false),
                  !name.contains("/"), !name.contains("\\"), ![".",".."].contains(name),
                  let size = item["size"]?.intValue, (0...1 << 30).contains(size),
                  digest.wholeMatch(of:/[0-9a-f]{64}/) != nil else { throw ServerError.invalidResponse }
            return Choice(token:token,name:name,digest:digest,size:size)
        }
        self.row = row
        self.binding = binding
        self.epoch = epoch
        expiry = now + .seconds(600)
    }

    func selected(_ fields:ComponentJSON, row:ComponentJSON, now:ContinuousClock.Instant = .now) -> Choice? {
        guard row == self.row, now < expiry else { return nil }
        return choices.first { $0.id == fields.text("incoming") }
    }

    func request(_ input:ComponentJSON, for action:InboxAttachmentAction, fields:ComponentJSON,
                 row:ComponentJSON, binding:ComponentJSON, epoch:UUID) throws -> ComponentJSON {
        guard epoch == self.epoch, binding == self.binding, let choice = selected(fields,row:row),
              input["attachment"] == fields["incoming"], input["id"] == row["id"], input["version"] == row["version"],
              (action == .preview && (input["page"]?.intValue ?? 0) >= 1) ||
                (action == .save && input.text("directory").utf8.count == 64 && input.text("resource") == "attachments")
        else { throw ComponentPage.Invalid.missingValue }
        return input.updating("attachment",.string(choice.token))
    }
}

extension InboxAttachments.Choice {
    func preview(_ output:ComponentJSON, epoch:UUID) throws -> ComponentFilePreview {
        guard output.text("kind") == "staged", output.text("name").utf8.elementsEqual(name.utf8),
              output["size"]?.intValue == size, output["handle"] == nil,
              (1...512).contains(output.text("mediaType").utf8.count),
              ComponentContentText.safe(output.text("mediaType"),multiline:false) else { throw ServerError.invalidResponse }
        return try ComponentFilePreview(output,action:"preview",epoch:epoch)
    }

    /// Do not promote a transport-level success to a verified save.
    func receipt(_ output:ComponentJSON) throws -> ComponentJSON {
        let rows = output.items("items")
        guard !output.text("receipt").isEmpty, rows.count == 1, let item = rows.first, item["index"] == .number(0),
              item.text("name").utf8.elementsEqual(name.utf8), !item.text("status").isEmpty,
              item["digest"] == nil || item.text("digest") == digest else { throw ServerError.invalidResponse }
        let status = item.text("status")
        let safe = ["ok","unknown","pending","failed","denied","conflict"].contains(status) ? status : "unknown"
        let result = ComponentJSON.object(["name":.string(name),"status":.string(safe)]).updating("digest",item["digest"])
        return .object(["items":.array([result]),"partial":.bool(safe != "ok")])
    }
}

struct InboxAttachmentPicker: View {
    let title: String
    let choices: [InboxAttachments.Choice]
    @Binding var state: ComponentJSON

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(title).desktopUIFont(.headline)
            Picker(title,selection:Binding(get:{ state.text("incoming") },set:{ id in
                guard id.isEmpty || choices.contains(where:{ $0.id == id }) else { return }
                state = state.updating("incoming",.string(id)).updating("attachmentPage",.number(1))
            })) {
                Text(L10n.text("None")).tag("")
                ForEach(choices.indices,id:\.self) { index in
                    let entry = choices[index]
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.name).fixedSize(horizontal: false, vertical: true)
                        if choices.contains(where: { $0.id != entry.id && $0.name == entry.name }) {
                            ServiceFacts(["\(entry.size) B", "SHA-256 " + entry.digest.prefix(10)])
                        } else {
                            Text(verbatim: "\(entry.size) B").desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        }
                    }.tag(entry.id)
                }
            }.pickerStyle(.radioGroup).labelsHidden()
                .accessibilityLabel(title).accessibilityIdentifier("inbox-attachment-picker")
            if let selection = choices.first(where:{ $0.id == state.text("incoming") }) {
                DisclosureGroup(ccText("Verify attachment checksum", "核对附件校验值")) {
                    Text(verbatim: "SHA-256 " + selection.digest).desktopUIFont(.caption)
                        .foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
            }
        }
    }
}
