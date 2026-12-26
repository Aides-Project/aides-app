import AidesCore
import Foundation

/// Validate the selected bytes before review and again when constructing the
/// outbound request. Keep the reviewed bytes intact, including image metadata.
enum WordPressMediaUpload {
    static func validate(name: String, mime: String, data: Data, alt: String) throws {
        let denied = ComponentAdapterError.denied
        guard name.utf8.count <= 128, alt.utf8.count <= 2048,
              alt.rangeOfCharacter(from: .controlCharacters) == nil, !alt.contains(where: \.isNewline) else { throw denied }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty,
              parts[0].first != " ", parts[0].last != " ",
              parts[0].unicodeScalars.allSatisfy({
                  CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
                      || $0 == "_" || $0 == "-" || $0 == " "
              }) else { throw denied }
        let format: ArtifactFormat
        switch parts[1].lowercased() {
        case "png":
            guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                  data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
            else { throw denied }
            format = .png
        case "jpeg", "jpg":
            guard data.starts(with: [255, 216, 255]), data.suffix(2).elementsEqual([255, 217])
            else { throw denied }
            format = .jpeg
        default: throw denied
        }
        guard mime == format.mediaType, format.accepts(data) else { throw denied }
    }

    static func plan(name: String, mime: String, data: Data, alt: String) throws -> ServicePlan {
        try validate(name: name, mime: mime, data: data, alt: alt)
        let boundary = "Aides-" + UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n".utf8)
        body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"alt_text\"\r\n\r\n".utf8))
        body.append(Data(alt.utf8))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return ServicePlan(method: "POST", headers: ["content-type": "multipart/form-data; boundary=" + boundary],
                           body: body, mutating: true)
    }
}
