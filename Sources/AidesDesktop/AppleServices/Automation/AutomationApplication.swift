import AidesCore
import AppKit
import Security

/// Fixed host identities. A display name, component manifest, or application URL
/// received over the wire can never nominate the target.
enum AutomationTarget: String, CaseIterable, Sendable {
    case pages, numbers, keynote, notes, shortcuts

    var profile: String { "apple." + rawValue }

    var identifiers: [String] {
        switch self {
        case .pages: ["com.apple.Pages", "com.apple.iWork.Pages"]
        case .numbers: ["com.apple.Numbers", "com.apple.iWork.Numbers"]
        case .keynote: ["com.apple.Keynote", "com.apple.iWork.Keynote"]
        case .notes: ["com.apple.Notes"]
        case .shortcuts: ["com.apple.shortcuts"]
        }
    }

    var nativeExtension: String? {
        switch self {
        case .pages: "pages"
        case .numbers: "numbers"
        case .keynote: "key"
        case .notes, .shortcuts: nil
        }
    }

    func requirement(for identifier: String) throws -> SecRequirement {
        guard identifiers.contains(identifier) else { throw AppleFailure.unsupported }
        // Older iWork and Creator Studio use different IDs, including for store builds.
        let trusted = nativeExtension == nil ? "anchor apple" : """
            (anchor apple or (anchor apple generic and
            (certificate leaf[field.1.2.840.113635.100.6.1.9] exists or
             (certificate 1[field.1.2.840.113635.100.6.2.6] exists and
              certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
              certificate leaf[subject.OU] = "JCRTNEU7GK"))))
            """
        return try AutomationApplication.requirement("identifier \"\(identifier)\" and \(trusted)")
    }
}

/// Inspect public dictionaries without evaluating XInclude, application code,
/// AppleScript, or arbitrary external entities. Only host constants are emitted.
struct AutomationDictionary: Sendable {
    let codes: Set<String>
    private let commands: [String: String]
    private let writable: Set<String>

    init(_ data: Data, target: AutomationTarget) throws {
        guard !data.isEmpty, data.count <= 2_097_152 else { throw AppleFailure.unsupported }
        let parser = XMLParser(data: data)
        let terms = Terms()
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = terms
        guard parser.parse(), !terms.invalid else { throw AppleFailure.unsupported }
        codes = terms.codes
        commands = terms.commands
        writable = terms.writable
        guard target == .shortcuts || terms.standard else { throw AppleFailure.unsupported }
        let baseline: Set<String>
        switch target {
        case .pages: baseline = ["ID  ", "pTxt", "pDbo", "tmpl"]
        case .keynote: baseline = ["ID  ", "KnSd", "Knth", "KnMs"]
        case .numbers: baseline = ["ID  ", "NmSh", "NmTb", "NmCl", "NMCv"]
        case .notes: baseline = ["acct", "cfol", "note", "ID  ", "pwpr", "shrd", "asmo", "atts"]
        case .shortcuts: baseline = ["srct", "ID  "]
        }
        guard baseline.isSubset(of: codes) else { throw AppleFailure.unsupported }
    }

    func supports(_ operation: String, for target: AutomationTarget) -> Bool {
        switch (target, operation) {
        case (.pages, "export"): return commands["export"] == "Pgstexpo" && codes.contains("Ppdf")
        case (.pages, "replace"): return codes.contains("cpla")
        case (.pages, "page"): return codes.contains("cPag")
        case (.pages, "section"): return codes.contains("cSec")
        case (.pages, "style"): return codes.isSuperset(of: ["font", "ptsz"])
        case (.pages, "paragraph"): return codes.contains("cpar")
        case (.numbers, _): return supportsNumbers(operation)
        case (.keynote, _): return supportsKeynote(operation)
        case (.notes, "open"): return commands["show"] == "noteshow"
        case (.notes, "create"), (.notes, "append"), (.notes, "update"): return codes.contains("body")
        case (_, "image"): return codes.contains("imag")
        case (_, "table"): return codes.contains("NmTb")
        default: return true // still requires a matching closed AppleRoute
        }
    }

    private func supportsKeynote(_ operation: String) -> Bool {
        if operation == "templates" { return codes.isSuperset(of: ["Knth", "pnam"]) }
        guard codes.isSuperset(of: ["Plng", "pwpt", "aupy"]) else { return false }
        let text = codes.isSuperset(of: ["Kbsh", "Ktsh", "sdbi", "sdti", "pDTx"])
        let editText = text && writable.isSuperset(of: ["Kbsh", "Ktsh", "pDTx"])
        let layout = codes.isSuperset(of: ["pnam", "smas"])
        let show = codes.isSuperset(of: ["Kskp", "crsl", "KSdN"])
        switch operation {
        case "open": return true
        case "inspect", "duplicate", "reorder", "savecopy":
            return layout && text && codes.isSuperset(of: ["Kndt", "ksnt", "Kskp", "imag", "NmTb", "shct", "sitw", "sith"])
        case "present": return show && commands["start"] == "KnstplaY" && codes.contains("kfro")
        case "next": return show && commands["show next"] == "KntcsteF"
        case "previous": return show && commands["show previous"] == "KntcsteB"
        case "stop": return show && commands["stop"] == "KnststoP"
        case "export":
            return text && commands["export"] == "Knstexpo" &&
                codes.isSuperset(of: ["Kskp", "ksnt", "shct", "KxRC", "Kxps", "Kxpw", "Kpwi",
                                       "Kxif", "Kifp", "Kpdf", "Kimg", "Kppt", "kfil", "exft", "expr"])
        default: break
        }
        // Every native save checks the theme of the newly reopened copy.
        guard codes.contains("Kndt") else { return false }
        switch operation {
        case "create", "addslide":
            return layout && editText && codes.contains("Kskp") && writable.isSuperset(of: ["smas", "ksnt"])
        case "text": return editText
        case "notes": return writable.contains("ksnt")
        case "layout": return layout && writable.contains("smas")
        case "image": return codes.isSuperset(of: ["imag", "file"]) && writable.isSuperset(of: ["sitw", "sith", "sipo"])
        case "table":
            return codes.isSuperset(of: ["NmTb", "NMRw", "NmCl", "ctxt"]) &&
                writable.isSuperset(of: ["NmTr", "NmTc", "NmHr", "NmHC", "NMCT", "NMCv"])
        case "chart":
            return commands["add chart"] == "KntcAddc" &&
                codes.isSuperset(of: ["shct", "sitw", "sith", "KCrn", "KCcn", "KCdt", "KCct",
                                       "KCgb", "KCgr", "vbr2", "pie2", "lin2"])
        default: return false
        }
    }

    // Check the whole operation before launching the chosen edition. For
    // example a readable formula property never authorizes a value write.
    private func supportsNumbers(_ operation: String) -> Bool {
        if operation == "templates" { return codes.isSuperset(of: ["tmpl", "pnam"]) }
        guard codes.contains("pwpt") else { return false }
        if operation == "open" { return true }
        guard codes.isSuperset(of: ["pnam", "NmTr", "NmTc", "NmHr", "NmFr", "NmHC", "NMTf"]) else { return false }
        let readCells = codes.isSuperset(of: ["NMCf", "NMfv"])
        switch operation {
        case "inspect", "savecopy": return readCells
        case "create": return readCells && codes.isSuperset(of: ["Tmpl", "tmpl"])
        case "sheet": return writable.isSuperset(of: ["pnam", "NmAS"])
        case "table": return writable.isSuperset(of: ["pnam", "NmTr", "NmTc"])
        case "cells": return readCells && writable.isSuperset(of: ["NMCv", "NMCT"]) && codes.contains("ctxt")
        case "formula": return readCells && writable.contains("NMCv")
        case "format":
            return readCells && writable.contains("NMCT") &&
                codes.isSuperset(of: ["faut", "nmbr", "fcur", "ctxt", "fper", "fdtm", "fcch", "fsci"])
        case "export":
            return readCells && commands["export"] == "Nmstexpo" &&
                codes.isSuperset(of: ["Npdf", "Nexl", "NxRC", "pfil", "exft", "expr"])
        case "sort":
            return readCells && commands["sort"] == "NmTbSORT" &&
                codes.isSuperset(of: ["NMCo", "NMsb", "NMsd", "ascn", "dscn"])
        case "rows":
            return codes.isSuperset(of: ["NMRw", "NMad"]) && commands["remove"] == "NmTbDLT " &&
                commands["add row above"] == "NMTbARab" && commands["add row below"] == "NMTbARaf"
        case "columns":
            return codes.isSuperset(of: ["NMCo", "NMad"]) && commands["remove"] == "NmTbDLT " &&
                commands["add column before"] == "NMTbACbf" && commands["add column after"] == "NMTbACaf"
        default: return false
        }
    }

    private final class Terms: NSObject, XMLParserDelegate {
        var codes = Set<String>()
        var commands = [String: String]()
        var writable = Set<String>()
        var invalid = false
        var standard = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if name == "xi:include" {
                standard = ["file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef",
                            "file://localhost/System/Library/ScriptingDefinitions/CocoaStandard.sdef"]
                    .contains(attributes["href"] ?? "")
                if !standard { invalid = true }
            }
            guard let code = attributes["code"] else { return }
            if ["class", "property", "enumerator", "parameter"].contains(name) { codes.insert(code) }
            if name == "property", (attributes["access"] ?? "rw") == "rw" { writable.insert(code) }
            guard name == "command", let action = attributes["name"] else { return }
            if let other = commands[action], other != code { invalid = true }
            commands[action] = code
        }
    }
}

struct AutomationApplication: Sendable {
    let target: AutomationTarget
    let url: URL
    let identifier: String
    let version: String
    let dictionary: AutomationDictionary

    static func requirement(_ expression: String) throws -> SecRequirement {
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess,
              let result else { throw AppleFailure.unsupported }
        return result
    }

    static func shortcutExecutable() throws -> URL {
        let url = URL(fileURLWithPath: "/usr/bin/shortcuts")
        var code: SecStaticCode?
        let rule = try requirement("identifier \"com.apple.shortcuts.ShortcutsCommandLine\" and anchor apple")
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess else { throw AppleFailure.unavailable }
        return url
    }

    static func resolve(_ target: AutomationTarget, discovery: Bool) throws -> Self {
        for identifier in target.identifiers {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { continue }
            // If a registered candidate does not validate, fail closed. Do not
            // silently switch editions or bypass a damaged installation.
            return try Self(target, identifier: identifier, url: url, discovery: discovery)
        }
        throw AppleFailure.unavailable
    }

    init(_ target: AutomationTarget, identifier: String, url: URL, discovery: Bool) throws {
        let rule = try target.requirement(for: identifier)
        var code: SecStaticCode?
        // The inexpensive discovery pass grants no authority. Revalidate the
        // executable AND its sealed resources before launch, TCC or execution.
        let flags = discovery ? SecCSFlags(rawValue: kSecCSBasicValidateOnly) : []
        guard url.isFileURL, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess,
              let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == identifier,
              let version = info["CFBundleShortVersionString"] as? String,
              version.range(of: #"^[0-9]{1,4}(\.[0-9]{1,4}){0,3}$"#, options: .regularExpression) != nil,
              let definition = info["OSAScriptingDefinition"] as? String,
              definition == target.rawValue.capitalized + ".sdef" else { throw AppleFailure.unsupported }
        let file = url.appendingPathComponent("Contents/Resources/").appendingPathComponent(definition)
        guard file.resolvingSymlinksInPath() == file.standardizedFileURL,
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_097_152,
              let contents = try? Data(contentsOf: file) else { throw AppleFailure.unsupported }
        self.target = target
        self.url = url
        self.identifier = identifier
        self.version = version
        dictionary = try AutomationDictionary(contents, target: target)
        if target == .shortcuts { _ = try Self.shortcutExecutable() }
    }

    /// Match a running instance to the inspected bundle. Never let Launch
    /// Services retarget an event by application name or bundle ID at send time.
    func validate(_ app: NSRunningApplication) throws {
        let pid = app.processIdentifier
        guard pid > 0, !app.isTerminated, app.isFinishedLaunching, app.bundleIdentifier == identifier,
              app.bundleURL?.standardizedFileURL == url.standardizedFileURL else { throw AppleFailure.unavailable }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        let rule = try target.requirement(for: identifier)
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], rule) == errSecSuccess else { throw AppleFailure.unauthorized }
    }
}
