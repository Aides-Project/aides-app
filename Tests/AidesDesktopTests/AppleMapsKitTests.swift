import AidesCore
import CoreLocation
import MapKit
import Testing
@testable import AidesDesktop

/// Construct actual MapKit request objects only. Do not start a service,
/// open Maps, query TCC, or ask Core Location for the test runner's position.
@MainActor
struct AppleMapsKitTests {
    let f = AppleMapFixture()

    @Test func searchAndGeocodingUseSeparateResultTypes() {
        let search = AppleMapKit.search("Example", addressesOnly: false)
        #expect(search.naturalLanguageQuery == "Example")
        #expect(search.resultTypes == [.address, .pointOfInterest])
        #expect(AppleMapKit.search("Example", addressesOnly: true).resultTypes == .address)
    }

    @Test func noImplicitPositionOrDetails() throws {
        let item = AppleMapKit.item(f.start)
        item.name = "Example"
        item.phoneNumber = "555-123"
        item.url = URL(string: "https://example.invalid/")
        let result = try #require(AppleMapKit.place(item))
        let data = try AppleMapReply.places([result]).projection(for: "geocode")
        let row = try #require(data["items"]?.arrayValue?.first)
        #expect(row["point"] == f.start.json && row["name"] == .string("Example"))
        #expect(row["phoneNumber"] == nil && row["url"] == nil)
        item.name = "bad\nname"
        #expect(AppleMapKit.place(item) == nil)
        item.name = String(repeating: "示", count: 86)
        #expect(AppleMapKit.place(item) == nil)
    }

    @Test func routesHaveExplicitEndsAndModes() throws {
        for walking in [true, false] {
            let request = AppleMapKit.directions(f.start, f.end, walking: walking)
            #expect(request.source?.isCurrentLocation == false)
            #expect(request.destination?.isCurrentLocation == false)
            #expect(request.transportType == (walking ? .walking : .automobile))
            #expect(!request.requestsAlternateRoutes)
        }
    }

    @Test func lineRetainsEndpointsAndIsBounded() throws {
        let coordinates = (0..<501).map { CLLocationCoordinate2D(latitude: 1 + Double($0) / 1000, longitude: 3) }
        let line = MKPolyline(coordinates: coordinates, count: coordinates.count)
        let projected = try #require(AppleMapKit.preview(line))
        #expect(projected.count == 256)
        #expect(abs(projected[0].latitude - 1) < 0.00001)
        #expect(abs(projected[255].latitude - 1.5) < 0.00001)
        #expect(AppleMapKit.preview(MKPolyline(coordinates: coordinates, count: 1)) == nil)
    }

    @Test func noRetryOnFailureOrDenial() {
        #expect(AppleMapKit.access(.notDetermined) == .notDetermined)
        #expect(AppleMapKit.access(.restricted) == .restricted)
        #expect(AppleMapKit.access(.denied) == .denied)
        #expect(AppleMapKit.access(.authorizedAlways) == .authorized)
        #expect(AppleMapKit.failure(MKError(.directionsNotFound)) == .unavailable)
        #expect(AppleMapKit.failure(MKError(.loadingThrottled)) == .busy)
        #expect(AppleMapKit.failure(URLError(.notConnectedToInternet)) == .offline)
        #expect(AppleMapKit.failure(URLError(.timedOut)) == .timeout)
        #expect(AppleMapKit.failure(CLError(.denied)) == .unauthorized)
    }
}
