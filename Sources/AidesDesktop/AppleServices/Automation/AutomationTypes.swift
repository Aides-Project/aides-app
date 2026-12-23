import AidesCore
import Foundation

/// Local Swift vocabulary. None of these types is Decodable. The AppleEvent
/// codes are host constants from the public Cocoa, iWork and Notes dictionaries.
enum AEKind: String, Sendable {
    case document = "docu", template = "tmpl", theme = "Knth", layout = "KnMs", slide = "KnSd"
    case sheet = "NmSh", table = "NmTb", row = "NMRw", column = "NMCo", cell = "NmCl", range = "NmCR"
    case paragraph = "cpar", placeholder = "cpla", page = "cPag", section = "cSec"
    case textItem = "shtx", shape = "sshp", image = "imag", chart = "shct"
    case account = "acct", folder = "cfol", note = "note", attachment = "atts"
}

enum AEField: String, Sendable {
    case name = "pnam", id = "ID  ", file = "file", modified = "imod", documentTemplate = "Tmpl"
    case bodyText = "pTxt", documentBody = "pDbo", tag = "cplt", objectText = "pDTx", font = "font", size = "ptsz"
    case width = "sitw", height = "sith", position = "sipo", description = "dscr", protectedDocument = "pwpt"
    case rowCount = "NmTr", columnCount = "NmTc", headerRowCount = "NmHr", headerColumnCount = "NmHC"
    case footerRowCount = "NmFr", filtered = "NMTf"
    case value = "NMCv", formattedValue = "NMfv", formula = "NMCf", format = "NMCT", fontName = "NMfn"
    case fontSize = "NMfs", textWrap = "wrap", address = "NMad", activeSheet = "NmAS"
    case documentTheme = "Kndt", baseLayout = "smas", bodyShowing = "Kbsh", titleShowing = "Ktsh"
    case defaultBodyItem = "sdbi", defaultTitleItem = "sdti", skipped = "Kskp", slideNumber = "KSdN"
    case presenterNotes = "ksnt", currentSlide = "crsl", playing = "Plng", autoPlay = "aupy"
    case body = "body", plaintext = "text", creationDate = "ascd", modificationDate = "asmo"
    case shared = "shrd", passwordProtected = "pwpr", container = "cntr"
}

enum AEKey: Equatable, Sendable {
    case index(Int), id(String), name(String)
}

struct AEObject: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case child(AEKind, AEKey)
        case property(AEField)
    }
    static let application = AEObject(steps: [])
    let steps: [Step]

    func child(_ kind: AEKind, _ key: AEKey) -> Self { Self(steps: steps + [.child(kind, key)]) }
    func property(_ field: AEField) -> Self { Self(steps: steps + [.property(field)]) }

    var kind: AEKind? {
        if case let .child(kind, _) = steps.last { return kind }
        return nil
    }

    var parent: Self { Self(steps: Array(steps.dropLast())) }

    var id: String? {
        if case let .child(_, .id(id)) = steps.last { return id }
        return nil
    }
}

enum AEFormat: String {
    case automatic = "faut", number = "nmbr", currency = "fcur", text = "ctxt"
    case percent = "fper", date = "fdtm", checkbox = "fcch", scientific = "fsci"
}

enum AEValue {
    case text(String), integer(Int), number(Double), boolean(Bool), reference(AEObject), image(URL)
    case format(AEFormat), formula(String), date(Date), point(Int, Int)
}

enum AEExport: Sendable {
    case pdf, word, epub, excel, csv, powerPoint, images

    func details(_ target: AutomationTarget) throws -> (code: String, suffix: String?) {
        switch (target, self) {
        case (.pages, .pdf): ("Ppdf", "pdf")
        case (.pages, .word): ("Pwrd", "docx")
        case (.pages, .epub): ("Pepu", "epub")
        case (.numbers, .pdf): ("Npdf", "pdf")
        case (.numbers, .excel): ("Nexl", "xlsx")
        case (.numbers, .csv): ("Ncsv", "csv")
        case (.keynote, .pdf): ("Kpdf", "pdf")
        case (.keynote, .powerPoint): ("Kppt", "pptx")
        case (.keynote, .images): ("Kimg", nil)
        default: throw AppleFailure.unsupported
        }
    }
}

enum AETableEdit: String {
    case rowAbove = "NMTbARab", rowBelow = "NMTbARaf"
    case columnBefore = "NMTbACbf", columnAfter = "NMTbACaf", remove = "NmTbDLT "
}

enum AEChart: String { case pie = "pie2", line = "lin2", bar = "vbr2" }
enum AEShow: String { case next, previous, stop }

enum AutomationNotes: Sendable {
    case selection
    case folder(account: String, folder: String, ancestors: [String] = [])

    func permits(_ object: AEObject, counting kind: AEKind?) -> Bool {
        switch self {
        case .selection:
            // Only the local picker may enumerate accounts and folders.
            guard kind == nil || kind == .account || kind == .folder else { return false }
            if case .property(let field) = object.steps.last, field == .shared || field == .container {
                return object.parent.kind == .folder && kind == nil && permits(object.parent, counting: nil)
            }
            return object.steps.allSatisfy { step in
                switch step {
                case .child(.account, _), .child(.folder, _), .property(.name), .property(.id): true
                default: false
                }
            }
        case let .folder(account, folder, ancestors):
            let accountObject = AEObject.application.child(.account, .id(account))
            let root = (ancestors + [folder]).reduce(accountObject) { $0.child(.folder, .id($1)) }
            // Only verify named ancestors, never enumerate siblings or read their notes.
            if kind == nil, case .property(let field) = object.steps.last,
               root.steps.starts(with: object.parent.steps) {
                switch object.parent.kind {
                case .account: return field == .id || field == .name
                case .folder: return [.id, .name, .shared, .container].contains(field)
                default: return false
                }
            }
            guard object.steps.starts(with: root.steps), kind == nil || kind == .note || kind == .attachment else {
                return false
            }
            let tail = object.steps.dropFirst(root.steps.count)
            // A note cannot escape the selected folder through a parent,
            // alias or nested container reference.
            guard !tail.isEmpty else { return kind == nil || kind == .note }
            switch tail.first {
            case .child(.note, .index), .child(.note, .id):
                return tail.count == 1 || (tail.count == 2 && tail.last?.isProperty == true && kind == nil)
            case .property(.id), .property(.name), .property(.shared): return tail.count == 1 && kind == nil
            default: return false
            }
        }
    }
}

private extension AEObject.Step {
    var isProperty: Bool {
        if case .property = self { true } else { false }
    }
}

enum AutomationFile: Sendable, Equatable {
    case document(URL), image(URL), output(URL)
    case verification(URL, AutomationVerification)

    var url: URL {
        switch self {
        case let .document(url), let .image(url), let .output(url), let .verification(url, _): url
        }
    }
}

/// Pin the revision of each input, but only the identity of the output
/// directory, whose contents change during a save.
struct AutomationFiles {
    private struct Pin {
        let item: AutomationFile
        let original: stat

        func matches(_ now: stat) -> Bool {
            guard now.st_dev == original.st_dev, now.st_ino == original.st_ino else { return false }
            switch item {
            case .output, .verification: return true
            case .document, .image:
                return now.st_size == original.st_size &&
                    now.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec &&
                    now.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec &&
                    now.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec &&
                    now.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
            }
        }
    }
    private let pins: [Pin]

    init(_ items: [AutomationFile], target: AutomationTarget) throws {
        guard items.count <= 32, items.isEmpty || target.nativeExtension != nil else { throw AppleFailure.invalid }
        pins = try items.map {
            let stat = try Self.inspect($0, target: target)
            return Pin(item: $0, original: stat)
        }
    }

    func require(_ item: AutomationFile, target: AutomationTarget) throws {
        guard let pin = pins.first(where: { $0.item == item }) else { throw AppleFailure.unauthorized }
        let stat = try Self.inspect(item, target: target)
        guard pin.matches(stat) else { throw AppleFailure.conflict }
    }

    /// A staged destination is not an input capability. Only its matching,
    /// host-issued validator can convert a completed save to a readable copy.
    func savedCopy(_ output: URL, target: AutomationTarget) throws -> AutomationCopy {
        let checks = pins.compactMap { pin -> AutomationVerification? in
            guard case let .verification(url, verify) = pin.item, url == output else { return nil }
            return verify
        }
        guard checks.count == 1, let check = checks.first,
              let destination = pins.first(where: { $0.item == .output(output) }) else {
            throw AppleFailure.unauthorized
        }
        var parent = stat()
        guard lstat(output.deletingLastPathComponent().path, &parent) == 0,
              destination.matches(parent) else {
            throw AppleFailure.conflict
        }
        let copy = try AutomationCopy(output, target: target)
        try check.verify(copy.bytes())
        try copy.requireUnchanged()
        return copy
    }

    private static func inspect(_ item: AutomationFile, target: AutomationTarget) throws -> stat {
        let url = item.url
        guard url.isFileURL, url.baseURL == nil, url.host == nil || url.host == "",
              !url.lastPathComponent.isEmpty, url.lastPathComponent != "/",
              url.query == nil, url.fragment == nil, url.path == url.standardizedFileURL.path,
              url.path == url.resolvingSymlinksInPath().path else { throw AppleFailure.invalid }
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let parent = url.deletingLastPathComponent()
        guard parent.path.hasPrefix(temporary.path + "/"), !url.path.utf8.contains(0) else {
            throw AppleFailure.unauthorized
        }
        let ext = url.pathExtension.lowercased()
        var meta = stat()
        switch item {
        case .output, .verification:
            guard lstat(url.path, &meta) != 0, errno == ENOENT, lstat(parent.path, &meta) == 0,
                  meta.st_mode & S_IFMT == S_IFDIR, parent.resolvingSymlinksInPath().path == parent.path else {
                throw AppleFailure.conflict
            }
        case .document, .image:
            guard lstat(url.path, &meta) == 0, meta.st_mode & S_IFMT == S_IFREG, meta.st_nlink == 1,
                  meta.st_size > 0, meta.st_size <= 256 * 1024 * 1024 else { throw AppleFailure.invalid }
            switch item {
            case .document where ext == target.nativeExtension:
                // A .key extension is also widely used for private keys. The
                // adapter must validate the format on selection. Check the
                // staged flat iWork container independently before dispatch.
                let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw AppleFailure.conflict }
                defer { Darwin.close(fd) }
                var opened = stat()
                var signature = [UInt8](repeating: 0, count: 4)
                guard fstat(fd, &opened) == 0, opened.st_dev == meta.st_dev, opened.st_ino == meta.st_ino,
                      Darwin.read(fd, &signature, 4) == 4, signature == [0x50, 0x4b, 0x03, 0x04] else {
                    throw AppleFailure.invalid
                }
            case .image where ["png", "jpg", "jpeg", "heic", "tiff"].contains(ext): break
            default: throw AppleFailure.invalid
            }
        }
        return meta
    }
}
