import AidesCore
import Foundation

/// Graph requires an HTML document for creation and a JSON *array* for patches.
/// Neither a package nor a caller can supply HTML, a URL or a patch document.
enum OneNoteWire {
    static let base = "https://graph.microsoft.com/v1.0/me/onenote"

    static func valid(_ id: String) -> Bool {
        id != "directory" && id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_!-]{0,255}/) != nil
    }

    static func paragraph(_ value: String) -> Bool {
        value.wholeMatch(of: /p:\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}\{[0-9]{1,20}\}/) != nil
    }

    static func safe(_ value: String, limit: Int, lines: Bool = false) -> Bool {
        value.utf8.count <= limit && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.unicodeScalars.allSatisfy {
            (lines && $0.value == 10) ||
            (!CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) &&
             !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value))
        }
    }

    static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\n", with: "<br />")
    }

    static func plan(_ command: ServiceCommand, path: [String], action: String) throws -> ServicePlan {
        guard path.count == 3, valid(path[1]) else { throw ComponentAdapterError.denied }
        switch command {
        case .oneNoteCreate(let title, let text):
            guard path.first == "sections", path.last == "pages", action == "create",
                  safe(title,limit:256), safe(text,limit:8192,lines:true) else { throw ComponentAdapterError.invalid }
            let html = "<!DOCTYPE html><html><head><title>\(escaped(title))</title></head><body><p>\(escaped(text))</p></body></html>"
            return ServicePlan(method:"POST",headers:["content-type":"text/html; charset=utf-8"],
                               body:Data(html.utf8),mutating:true)
        case .oneNotePatch(let target, let text):
            guard path.first == "pages", path.last == "content", action == "update",
                  target == "body" || paragraph(target),
                  safe(text,limit:8192,lines:true) else { throw ComponentAdapterError.invalid }
            let patch = ["target":target,"action":target == "body" ? "append" : "replace",
                         "content":"<p>\(escaped(text))</p>"]
            return ServicePlan(method:"PATCH",headers:["content-type":"application/json"],
                               body:try JSONEncoder().encode([patch]),mutating:true)
        default: throw ComponentAdapterError.denied
        }
    }
}
