import AppKit
import Foundation
import SwiftUI

/// This transport is solely for the WeatherKit URLs from a verified host read.
/// It must never inherit workspace authorization, cookies, caches or redirects.
enum WeatherAttributionAccess {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let limit = 512 * 1024

    static func accepts(_ response: URLResponse, for url: URL, mark: Bool) -> Bool {
        guard AppleWeatherForecast.validURL(url, mark: mark), let http = response as? HTTPURLResponse,
              http.url == url, http.statusCode == 200 else { return false }
        if !mark { return true }
        return http.expectedContentLength <= limit && http.mimeType?.hasPrefix("image/") == true
    }

    private static func request(_ url: URL, mark: Bool) async throws -> Data {
        let failure = WeatherDisplay.Failure.attribution
        guard ApplePrivacy.permits(profile: WeatherSession.profile), AppleWeatherForecast.validURL(url, mark: mark)
        else { throw failure }
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard accepts(response, for: url, mark: mark) else { throw failure }
        // Check the exact user-selected destination before handing it to
        // macOS. Never read a legal or alert page into component data.
        guard mark else { return Data() }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw failure }
            data.append(byte)
        }
        return data
    }

    static func checkLink(_ url: URL) async throws {
        _ = try await request(url, mark: false)
    }

    static func load(_ url: URL) async throws -> CGImage {
        let data = try await request(url, mark: true)
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> CGImage {
        guard !data.isEmpty, data.count <= limit,
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...4096).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...1024).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw WeatherDisplay.Failure.attribution }
        return image
    }
}

/// A link always belongs to a single visible, unexpired projection. A removed
/// view cancels an in-flight validation before the system browser can open.
struct WeatherReference: View {
    let title: String
    let url: URL
    let report: WeatherDisplay
    @Environment(\.openURL) private var open
    @ViewState private var checking = false
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { checking = true } label: {
                Text(verbatim: title).fixedSize(horizontal: false, vertical: true)
            }
            .desktopLink().disabled(checking)
            .accessibilityAddTraits(.isLink)
            .accessibilityRemoveTraits(.isButton)
            if failed {
                Text(L10n.text("Could not open the Apple Weather link. Check the connection and try again."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
        .task(id: checking) {
            guard checking, report.current(at: .now) else { return }
            failed = false
            do {
                try await WeatherAttributionAccess.checkLink(url)
                guard !Task.isCancelled, report.current(at: .now) else { return }
                open(url) { accepted in failed = !accepted }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            checking = false
        }
    }
}
