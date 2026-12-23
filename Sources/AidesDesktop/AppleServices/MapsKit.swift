import AidesCore
import AppKit
import CoreLocation
import MapKit

typealias AppleMapCompletion = @MainActor @Sendable (Result<AppleMapReply, AppleFailure>) -> Void
typealias AppleMapCancellation = @MainActor () -> Void

@MainActor
protocol AppleMapProvider {
    var locationAccess: AppleAccess { get }
    var locationEligible: Bool { get }
    var canOpen: Bool { get }
    func preparePrompt() async throws
    func start(_ action: AppleMapAction, finish: @escaping AppleMapCompletion) -> AppleMapCancellation
}

@MainActor
struct AppleMapKit: AppleMapProvider {
    var canOpen: Bool {
        Bundle(path: "/System/Applications/Maps.app")?.bundleIdentifier == "com.apple.Maps"
    }

    var locationEligible: Bool {
        ApplePrivacy.permits(profile: MapControl.profile, operation: "locate")
    }

    var locationAccess: AppleAccess {
        guard locationEligible else { return .unavailable }
        return Self.access(CLLocationManager().authorizationStatus)
    }

    // A paired selection may arrive while another app is in front on
    // this Mac. Core Location requires an active GUI to present the prompt.
    func preparePrompt() async throws {
        guard let app = NSApp else { throw AppleFailure.headless }
        if !app.isActive { app.activate() }
        for _ in 0..<20 {
            if app.isActive { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AppleFailure.unavailable
    }

    static func access(_ status: CLAuthorizationStatus) -> AppleAccess {
        switch status {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied: .denied
        case .authorizedAlways: .authorized
        @unknown default: .unavailable
        }
    }

    func start(_ action: AppleMapAction, finish: @escaping AppleMapCompletion) -> AppleMapCancellation {
        switch action {
        case .search(let query, let addressesOnly):
            let search = MKLocalSearch(request: Self.search(query, addressesOnly: addressesOnly))
            search.start { response, error in
                if let error {
                    if (error as? MKError)?.code == .placemarkNotFound {
                        finish(.success(.places([])))
                    } else {
                        finish(.failure(Self.failure(error)))
                    }
                } else if let items = response?.mapItems {
                    let results = items.prefix(10).compactMap { Self.place($0) }
                    if results.isEmpty && !items.isEmpty { finish(.failure(.unavailable)) }
                    else { finish(.success(.places(results))) }
                } else { finish(.failure(.unavailable)) }
            }
            return { search.cancel() }
        case .route(let from, let to, let walking):
            // Consume Apple directions only for a requested preview. Never
            // register as a routing provider or initiate turn-by-turn navigation.
            let directions = MKDirections(request: Self.directions(from, to, walking: walking))
            directions.calculate { response, error in
                let result: Result<AppleMapReply, AppleFailure>
                if let error {
                    result = .failure(Self.failure(error))
                } else if let route = response?.routes.first, let points = Self.preview(route.polyline) {
                    result = .success(.route(points, meters: route.distance, seconds: route.expectedTravelTime))
                } else { result = .failure(.unavailable) }
                Task { @MainActor in finish(result) }
            }
            return { directions.cancel() }
        case .authorizeLocation, .locate:
            guard locationEligible else { finish(.failure(.unavailable)); return {} }
            let session = AppleMapLocation(authorizing: action == .authorizeLocation, finish: finish)
            session.start()
            return { session.cancel() }
        case .open(let point):
            guard canOpen else { finish(.failure(.unavailable)); return {} }
            // One pin, no directions mode, no implicit current-location origin.
            Self.item(point).openInMaps(launchOptions: nil) { opened in
                Task { @MainActor in finish(opened ? .success(.opened) : .failure(.unavailable)) }
            }
            return {} // Launch Services cannot retract an accepted handoff.
        }
    }

    static func search(_ query: String, addressesOnly: Bool) -> MKLocalSearch.Request {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = addressesOnly ? .address : [.address, .pointOfInterest]
        return request
    }

    static func directions(_ from: MapPoint, _ to: MapPoint, walking: Bool) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = item(from)
        request.destination = item(to)
        request.transportType = walking ? .walking : .automobile
        request.requestsAlternateRoutes = false
        return request
    }

    static func item(_ point: MapPoint) -> MKMapItem {
        let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
        if #available(macOS 26, *) {
            return MKMapItem(location: location, address: nil)
        }
        return MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
    }

    static func place(_ item: MKMapItem) -> AppleMapCandidate? {
        guard !item.isCurrentLocation else { return nil }
        let coordinate: CLLocationCoordinate2D
        let address: String
        if #available(macOS 26, *) {
            coordinate = item.location.coordinate
            address = item.address?.fullAddress ?? ""
        } else {
            coordinate = item.placemark.coordinate
            address = item.placemark.title ?? ""
        }
        let name = item.name ?? address
        guard let point = MapPoint(latitude: coordinate.latitude, longitude: coordinate.longitude),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 256, address.utf8.count <= 512,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              address.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return AppleMapCandidate(name: name, address: address, point: point)
    }

    /// A display-only overview. Sample the system polyline directly, retaining
    /// both endpoints. Do not allocate the full route or expose step details.
    nonisolated static func preview(_ line: MKPolyline) -> [MapPoint]? {
        let total = line.pointCount
        guard total >= 2, total < Int.max / 256 else { return nil }
        let count = min(256, total)
        let coordinates = line.points()
        var output = [MapPoint]()
        for index in 0..<count {
            let coordinate = coordinates[index * (total - 1) / (count - 1)].coordinate
            guard let point = MapPoint(latitude: coordinate.latitude, longitude: coordinate.longitude)
            else { return nil }
            output.append(point)
        }
        return output
    }

    nonisolated static func failure(_ error: Error) -> AppleFailure {
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost: return .offline
            case .timedOut: return .timeout
            case .cancelled: return .cancelled
            default: break
            }
        }
        if let cl = error as? CLError {
            switch cl.code {
            case .denied, .promptDeclined: return .unauthorized
            case .network: return .offline
            default: break
            }
        }
        if (error as? MKError)?.code == .loadingThrottled { return .busy }
        return .unavailable
    }
}

/// Created on the main run loop for a single explicit authorization OR a
/// single approved fix. Never read a cached location when no fix arrives.
@MainActor
private final class AppleMapLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let authorizing: Bool
    private var completion: AppleMapCompletion?

    init(authorizing: Bool, finish: @escaping AppleMapCompletion) {
        self.authorizing = authorizing
        completion = finish
        super.init()
    }

    func start() {
        manager.delegate = self
        let access = AppleMapKit.access(manager.authorizationStatus)
        if authorizing && access == .notDetermined {
            guard NSApp?.isActive == true else { return finish(.failure(.unavailable)) }
            manager.requestWhenInUseAuthorization()
        } else if access != .authorized {
            finish(.failure(.unauthorized))
        } else if authorizing {
            finish(.success(.authorized))
        } else {
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager.requestLocation()
        }
    }

    func cancel() {
        completion = nil
        manager.delegate = nil
        if !authorizing { manager.stopUpdatingLocation() }
    }

    private func finish(_ result: Result<AppleMapReply, AppleFailure>) {
        let callback = completion
        cancel()
        callback?(result)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let access = AppleMapKit.access(manager.authorizationStatus)
        if access == .notDetermined && authorizing { return }
        if access != .authorized { finish(.failure(.unauthorized)) }
        else if authorizing { finish(.success(.authorized)) }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !authorizing, AppleMapKit.access(manager.authorizationStatus) == .authorized
        else { return finish(.failure(.unauthorized)) }
        guard let location = locations.last, location.horizontalAccuracy >= 0,
              abs(location.timestamp.timeIntervalSinceNow) <= 60,
              let point = MapPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        else { return finish(.failure(.unavailable)) }
        finish(.success(.location(point)))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(.failure(AppleMapKit.failure(error)))
    }
}
