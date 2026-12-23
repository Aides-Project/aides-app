import AppKit
import Foundation
import Testing
@testable import AidesDesktop

struct WeatherAttributionTests {
    @Test func neitherRedirectsNorPageContentsCanBecomeTheOfficialMark() throws {
        let url = WeatherFixture.credit.dark
        func accepts(_ url: URL, _ actual: URL, _ status: Int = 200, _ mime: String = "image/png",
                     _ count: Int = 100, mark: Bool = true) throws -> Bool {
            let response = try #require(HTTPURLResponse(url: actual, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type":mime, "Content-Length":String(count)]))
            return WeatherAttributionAccess.accepts(response, for: url, mark: mark)
        }
        #expect(try accepts(url,url))
        #expect(try !accepts(url,WeatherFixture.credit.light))
        #expect(try !accepts(url,url,302))
        #expect(try !accepts(url,url,302,mark:false))
        #expect(try !accepts(url,url,200,"text/html"))
        #expect(try !accepts(url,url,200,"image/png",524289))
        let cdn = try #require(URL(string:"https://a.mzstatic.com/example/mark.png"))
        #expect(try accepts(cdn,cdn))
        #expect(try !accepts(cdn,cdn,mark:false))
        for value in ["https://apple.com:/a","https://apple.com:443/a","https://a..apple.com/a","https://a.apple.com.bad.test/a"] {
            let unsafe = try #require(URL(string:value))
            #expect(try !accepts(unsafe,unsafe))
        }
    }

    @Test func boundedBitmapOnly() throws {
        // In-memory solid pixels only. No artwork or WeatherKit access.
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try #require(pixels.representation(using: .png, properties: [:]))
        let decoded = try WeatherAttributionAccess.decode(data)
        #expect(decoded.width == 12 && decoded.height == 2)
        for data in [Data(), Data("html".utf8), Data(repeating:0,count:524289)] {
            #expect(throws: WeatherDisplay.Failure.attribution) { try WeatherAttributionAccess.decode(data) }
        }
    }

    @Test func anUnqualifiedProcessCannotStartAnAttributionRequest() async throws {
        try #require(!ApplePrivacy.permits(profile: WeatherSession.profile))
        await #expect(throws: WeatherDisplay.Failure.attribution) {
            try await WeatherAttributionAccess.load(WeatherFixture.credit.light)
        }
        await #expect(throws: WeatherDisplay.Failure.attribution) {
            try await WeatherAttributionAccess.checkLink(WeatherFixture.alert.details)
        }
    }
}
