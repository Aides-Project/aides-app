import AidesCore
import CryptoKit
import Foundation
import Security
import SwiftUI

/// Seal the manually selected point to this device and grant. A shared
/// workspace stores only the opaque handle. A new binding generation needs
/// another explicit choice, even for the same point on the same device.
enum AppleWeatherLocation {
    private static func scope(_ call: AppleInvocation) -> Data {
        let ids = [call.workspace, call.area, call.target, call.installation, call.binding, call.generation]
        return Data((ids.map(\.uuidString) + [call.profile, call.component]).joined(separator: "/").utf8)
    }

    static func seal(_ place: AppleWeatherPlace, for call: AppleInvocation, key: SymmetricKey) throws -> String {
        let bytes = try JSONEncoder().encode(place)
        guard let box = try AES.GCM.seal(bytes, using: key, authenticating: scope(call)).combined else {
            throw AppleFailure.unavailable
        }
        return "wk1." + box.base64EncodedString()
    }

    static func open(_ call: AppleInvocation, key: SymmetricKey) throws -> AppleWeatherPlace {
        guard call.resource.hasPrefix("wk1."), call.resource.utf8.count <= 1024,
              let bytes = Data(base64Encoded: String(call.resource.dropFirst(4))),
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let plain = try? AES.GCM.open(box, using: key, authenticating: scope(call)),
              let place = try? JSONDecoder().decode(AppleWeatherPlace.self, from: plain),
              let checked = AppleWeatherPlace(latitude: place.latitude, longitude: place.longitude,
                                               zone: place.zone.identifier, fahrenheit: place.fahrenheit)
        else { throw AppleFailure.revoked }
        return checked
    }
}

/// A non-synchronizing, device-only key. Reads never create or replace a
/// missing key. Access errors must not generate a new key over a prior one.
actor AppleWeatherKey {
    static let shared = AppleWeatherKey()

    func load(create: Bool) throws -> SymmetricKey {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: "org.typogalaxy.aides.apple.weather",
            kSecAttrAccount as String: "place-v1",
            kSecAttrSynchronizable as String: false
        ]
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw AppleFailure.revoked }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            guard create else { throw AppleFailure.revoked }
            let key = SymmetricKey(size: .bits256)
            var insert = identity
            insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            switch SecItemAdd(insert as CFDictionary, nil) {
            case errSecSuccess: return key
            case errSecDuplicateItem: return try load(create: false)
            default: throw AppleFailure.unavailable
            }
        case errSecInteractionNotAllowed: throw AppleFailure.locked
        default: throw AppleFailure.unavailable
        }
    }
}

/// A non-modal, cancellable panel on the actual execution Mac. No reverse
/// geocoder, location manager, Weather app state or network request is needed.
@MainActor
final class AppleWeatherPicker: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var selection: CheckedContinuation<AppleWeatherPlace, Error>?
    private var requestID: UUID?

    func select() async throws -> AppleWeatherPlace {
        guard selection == nil else { throw AppleFailure.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                selection = continuation
                requestID = id
                let view = WeatherLocationForm { [weak self] place in
                    guard self?.requestID == id else { return }
                    self?.finish(place)
                }
                let panel = NSPanel(contentViewController: NSHostingController(rootView: view))
                self.panel = panel
                panel.styleMask = [.titled, .closable, .resizable]
                panel.isReleasedWhenClosed = false
                panel.title = L10n.text("Apple Weather location")
                panel.delegate = self
                panel.center()
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate()
            }
        } onCancel: {
            Task { @MainActor in
                if self.requestID == id { self.cancel() }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        finish(nil, closing: true)
    }

    func cancel() { finish(nil) }

    private func finish(_ location: AppleWeatherPlace?, closing: Bool = false) {
        guard let continuation = selection else { return }
        selection = nil
        requestID = nil
        panel?.delegate = nil
        if !closing { panel?.close() }
        panel = nil
        if let location { continuation.resume(returning: location) }
        else { continuation.resume(throwing: AppleFailure.cancelled) }
    }
}

private struct WeatherLocationForm: View {
    let finish: (AppleWeatherPlace?) -> Void
    @ViewState private var latitude = ""
    @ViewState private var longitude = ""
    @ViewState private var zone = ""
    @ViewState private var fahrenheit = false
    private static let zones = Dictionary(grouping: TimeZone.knownTimeZoneIdentifiers) {
        String($0.prefix(while: { $0 != "/" }))
    }

    private var coordinates: (Double, Double)? {
        guard let lat = Double(latitude.trimmingCharacters(in: .whitespaces)),
              let lon = Double(longitude.trimmingCharacters(in: .whitespaces)),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return (lat, lon)
    }

    private var place: AppleWeatherPlace? {
        guard let (lat, lon) = coordinates else { return nil }
        return AppleWeatherPlace(latitude: lat, longitude: lon, zone: zone, fahrenheit: fahrenheit)
    }

    var body: some View {
        SourceForm(height: 440) {
            Text(L10n.text("Forecasts send only this location to Apple Weather. Choose the time zone at this location."))
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                TextField("−90 … 90", text: $latitude)
                    .desktopInput(label: L10n.text("Weather latitude"))
                TextField("−180 … 180", text: $longitude)
                    .desktopInput(label: L10n.text("Weather longitude"))
            }
            if !latitude.isEmpty && !longitude.isEmpty && coordinates == nil {
                Text(L10n.text("Enter latitude from −90 to 90 and longitude from −180 to 180."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            SettingsField(L10n.text("Forecast time zone")) {
                Menu(zone.isEmpty ? L10n.text("Choose a time zone") : zone) {
                    ForEach(Self.zones.keys.sorted(), id: \.self) { region in
                        Menu(region) {
                            ForEach(Self.zones[region] ?? [], id: \.self) { identifier in
                                Button(identifier) { zone = identifier }
                            }
                        }
                    }
                }
                .desktopSelectionControl()
            }
            if !zone.isEmpty {
                Text(verbatim: zone).fixedSize(horizontal: false, vertical: true)
                    .desktopUIFont(.callout).textSelection(.enabled)
            }
            Picker(L10n.text("Temperature unit"), selection: $fahrenheit) {
                Text("°C").tag(false)
                Text("°F").tag(true)
            }
            .pickerStyle(.segmented)
            .desktopSelectionControl()
        } actions: {
            Button(L10n.text("Cancel")) { finish(nil) }.keyboardShortcut(.cancelAction)
            Button(L10n.text("Use this location")) { if let place { finish(place) } }
                .keyboardShortcut(.defaultAction)
                .disabled(place == nil)
        }
    }
}
