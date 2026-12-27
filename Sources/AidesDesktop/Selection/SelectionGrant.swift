import AidesCore
import Foundation

/// A menu carries one immutable substring. Never fall back to the text of the
/// surrounding block, to a file handle, or to the system pasteboard.
struct SelectionExcerpt: Equatable {
    let text: String

    init?(_ source: String, range: NSRange) {
        guard range.location != NSNotFound, range.length > 0, range.length <= ChatFileAttachment.maximumFileBytes,
              range.location >= 0, range.location <= source.utf16.count - range.length,
              (source as NSString).rangeOfComposedCharacterSequences(for:range) == range,
              let indices = Range(range, in: source) else { return nil }
        let text = String(source[indices])
        guard !text.trimmed.isEmpty, text.utf8.count <= ChatFileAttachment.maximumFileBytes,
              ComponentFilePreview.safe(text) else { return nil }
        self.text = text
    }

    var attachment: ChatFileAttachment { .init(name: "selection.txt", text: text) }
    var canLookUp: Bool { (try? AppleDictionaryQuery(.object(["text":.string(text)]))) != nil }
}

enum SelectionDestination: String {
    case dictionary, translator, flashcards, notes
}

struct SelectionTarget: Equatable, Identifiable {
    let destination: SelectionDestination
    let page: ComponentJSON
    let connector: ComponentJSON
    let installation: OfficialInstallRequest
    let label: String
    let revision: Int?
    var id: String { page.fieldID }
}

extension ComponentClient {
    /// No project-to-Area widening. Resolve both ends against the same live
    /// catalog. Neither an installation name nor a component's result is a grant.
    func selectionConnector(for page: ComponentJSON) -> ComponentJSON? {
        guard supportsMembership, areaEnabled, project == nil, page.flag("enabled"),
              page.text("kind") == "view", page.items("projects").isEmpty,
              bindings.contains(page), !pagePresentation(page).needsReview,
              catalog?.strings("unavailablePages").contains(page.fieldID) == false,
              let package = installations.first(where: { $0.fieldID == page.text("installation") }),
              package.canJoinArea, isMember(package), !isPaused(package),
              let connector = bindings.first(where: { $0.fieldID == page.text("connector") }),
              connector["version"] == page["connectorVersion"],
              [page,connector].allSatisfy({ item in
                  guard let expiry = item["expires"] else { return true }
                  return Double(expiry.intValue ?? 0) > Date.now.timeIntervalSince1970
              }) else { return nil }
        if let account = connector["connection"]?.stringValue {
            guard catalog?["accountAccess"]?[account]?.text("status") == "active" else { return nil }
        }
        return connector
    }

    func selectionMayRetain(from page: ComponentJSON) -> Bool {
        guard catalog?.flag("selectionHandoffs") == true, let connector = selectionConnector(for:page),
              connector["selectionRestricted"] == .bool(false) else { return false }
        return true
    }

    func selectionAllowsCloud(from page: ComponentJSON) -> Bool {
        guard selectionMayRetain(from:page), let connector = selectionConnector(for:page),
              connector.flag("eligible"), connector["apple"] == nil || connector["apple"]?.flag("cloud") == true
        else { return false }
        return selectionAllowsDocumentExport(connector)
    }

    func selectionCanSaveNote(from page: ComponentJSON) -> Bool {
        guard selectionMayRetain(from: page), let connector = selectionConnector(for: page),
              selectionAllowsDocumentExport(connector) else { return false }
        return noteSource(for: page) == nil || ComponentNoteAction.get.enabled(self, binding: page)
    }

    private func selectionAllowsDocumentExport(_ connector: ComponentJSON) -> Bool {
        if connector["slots"] == nil, let legacy = connector["dataset"] {
            guard let set = datasets.first(where:{ $0["id"] == legacy }), !set.flag("documents") else { return false }
        }
        if let slots = connector["slots"]?.objectValue {
            for grant in slots.values {
                guard let set = datasets.first(where:{ $0.fieldID == grant.text("dataset") }),
                      !set.flag("documents") || grant.strings("permissions").contains("outbound") else { return false }
            }
        }
        return true
    }

    static func selectionDatasetName(_ dataset: ComponentJSON, namesakes: [ComponentJSON]) -> String {
        let peers = namesakes.filter { $0.fieldID != dataset.fieldID }
        guard !peers.isEmpty else { return dataset.fieldName }
        var length = 8
        while length < dataset.fieldID.count && peers.contains(where: {
            $0.fieldID.prefix(length) == dataset.fieldID.prefix(length)
        }) { length += 1 }
        return "\(dataset.fieldName) (\(dataset.fieldID.prefix(length)))"
    }

    func selectionTargets(_ destination: SelectionDestination) -> [SelectionTarget] {
        pages("view").compactMap { page in
            guard let connector = selectionConnector(for: page),
                  let package = installations.first(where: { $0.fieldID == page.text("installation") }),
                  let installation = OfficialInstallRequest.installed(package), installation.id == destination.rawValue,
                  let definition = package["connectors"]?[connector.text("entry")] else { return nil }
            func operation(_ id: String) -> ComponentJSON? {
                guard connector.strings("operations").contains(id) else { return nil }
                return definition.items("operations").first { $0.fieldID == id && $0.strings("availability").contains("view") }
            }
            func apple(_ id: String) -> Bool {
                guard let source = connector["apple"], source.text("profile") == "apple." + connector.text("entry"),
                      source["revision"] == connector["version"], source.strings("actions").contains(id),
                      UUID(uuidString: source.text("device")) != nil, connector.strings("resources").contains("apple"),
                      let execution = operation(id)?["execution"] else { return false }
                return execution.text("adapter") == "host" && execution.text("capability") == "apple"
                    && execution["profile"]?["id"] == source["profile"] && execution.text("action") == "read"
            }
            var revision: Int?
            var label = pagePresentation(page).label
            switch destination {
            case .notes:
                guard catalog?.flag("selectionHandoffs") == true,
                      ComponentNoteAction.create.enabled(self, binding: page) else { return nil }
            case .dictionary:
                guard connector.text("entry") == "dictionary", page.text("entry") == "panel", apple("lookup") else { return nil }
            case .translator:
                let model = operation("translate-text")?["execution"]
                guard connector.text("entry") == "translation", page.text("entry") == "translate", usesTranslation(page),
                      (model?.text("adapter") == "host" && model?.text("capability") == "model"
                       && model?["profile"]?.text("id") == "translation" && model?.text("action") == "generate") ||
                        (apple("translate") && apple("availability")) else { return nil }
            case .flashcards:
                let datasetID: String
                if let slots = connector["slots"] {
                    guard let grant = slots["flashcards"], grant["fields"] == nil,
                          Set(grant.strings("permissions")) == ["read","manage"] else { return nil }
                    datasetID = grant.text("dataset")
                } else {
                    // The legacy direct binding also requires exact schema and ownership.
                    datasetID = connector.text("dataset")
                }
                guard connector.text("entry") == "flashcards", page.text("entry") == "flashcards",
                      let save = operation("save"), let execution = save["execution"],
                      execution.text("adapter") == "storage", execution.text("action") == "commit",
                      execution.text("slot") == "flashcards", execution.text("collection") == "flashcards",
                      Set(save.strings("effects")) == ["create","update"],
                      let schema = save["input"]?["properties"]?["records"]?["items"],
                      Set(schema.strings("required")) == SelectionCard.fields,
                      UUID(uuidString:datasetID) != nil,
                      let dataset = datasets.first(where: { $0.fieldID == datasetID }),
                      !dataset.flag("quarantined"), dataset["manager"] == page["installation"],
                      let spec = definition.items("datasets").first(where: { $0.fieldID == "flashcards" }),
                      spec["version"]?.intValue == 2, dataset["definition"] == spec, let current = dataset["revision"]?.intValue, current >= 0
                else { return nil }
                revision = current
                let namesakes = datasets.filter { $0.fieldName.localizedCaseInsensitiveCompare(dataset.fieldName) == .orderedSame }
                let name = Self.selectionDatasetName(dataset, namesakes: namesakes)
                label = label.isEmpty || label == name ? name : name + "\n" + label
            }
            return SelectionTarget(destination:destination,page:page,connector:connector,
                                   installation:installation,label:label,revision:revision)
        }
    }
}

struct SelectionCard {
    static let fields: Set<String> = ["id","question","answer","interval","nextDate"]
    let id = UUID()
    var question: String
    var answer: String
    let nextDate: String

    init(_ excerpt: SelectionExcerpt, today: Date = .now) {
        let short = excerpt.text.unicodeScalars.count <= 320
        question = short ? excerpt.text : ""
        answer = short ? "" : excerpt.text
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.calendar = Calendar(identifier:.gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        nextDate = formatter.string(from:today)
    }

    func input(revision: Int) -> ComponentJSON? {
        guard revision >= 0, !question.trimmed.isEmpty, !answer.trimmed.isEmpty,
              question.unicodeScalars.count <= 320, answer.unicodeScalars.count <= 1200,
              ComponentFilePreview.safe(question), ComponentFilePreview.safe(answer) else { return nil }
        return .object(["revision":.number(Double(revision)), "records":.array([.object([
            "id":.string(id.uuidString), "question":.string(question), "answer":.string(answer),
            "interval":.number(1), "nextDate":.string(nextDate)
        ])])])
    }
}
