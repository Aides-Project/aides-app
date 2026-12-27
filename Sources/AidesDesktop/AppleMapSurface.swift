import AidesCore
import MapKit
import SwiftUI

extension MapPoint {
    var coordinate: CLLocationCoordinate2D { .init(latitude:latitude,longitude:longitude) }
    var label: String { String(format:"%.5f, %.5f", locale:Locale(identifier:"en_US_POSIX"), latitude, longitude) }

    static func manual(_ lat: String, _ lon: String) -> MapPoint? {
        func parse(_ field: String) -> Double? {
            let text = field.trimmed
            guard text.utf8.count <= 32, text.wholeMatch(of: /[+-]?([0-9]+([.,][0-9]+)?|[.,][0-9]+)/) != nil
            else { return nil }
            return Double(text.replacingOccurrences(of:",",with:"."))
        }
        guard let latitude = parse(lat), let longitude = parse(lon) else { return nil }
        return MapPoint(latitude:latitude,longitude:longitude)
    }
}

/// Native MapKit owns all tiles, attribution, copyright notices and legal links.
/// Keep application controls outside the map. Never request user tracking.
struct AppleMapSurface: View {
    let places: [MapPlace]
    let route: MapProjection?
    var from: MapPoint?
    var to: MapPoint?
    var choose: ((MapPoint) -> Void)?
    var centerLabel: String?
    var chooseLabel: String?
    @Environment(\.desktopPalette) private var palette
    @ViewState private var camera = MapCameraPosition.rect(.world)
    @ViewState private var center: MapPoint?

    private var points: [MapPoint] {
        if case .route(let path,_,_) = route { return path }
        return []
    }

    private var extent: [MapPoint] { points + places.map(\.point) + [from,to].compactMap { $0 } }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Map(position:$camera,interactionModes:[.pan,.zoom]) {
                ForEach(places.indices,id:\.self) { index in
                    Marker(places[index].name, coordinate:places[index].point.coordinate)
                }
                if let start = from ?? points.first {
                    Marker(L10n.text("Route start"),systemImage:"flag",coordinate:start.coordinate)
                }
                if let end = to ?? points.last {
                    Marker(L10n.text("Selected destination"),systemImage:"mappin",coordinate:end.coordinate)
                }
                if !points.isEmpty {
                    MapPolyline(coordinates:points.map(\.coordinate)).stroke(.tint,lineWidth:5)
                }
            }
            .mapControls { MapZoomStepper(); MapCompass(); MapScaleView() }
            .onMapCameraChange(frequency:.onEnd) { context in
                let p = context.region.center
                center = MapPoint(latitude:p.latitude,longitude:p.longitude)
            }
            .onChange(of:extent,initial:true) {
                if extent.isEmpty { camera = .rect(.world) }
                else if let point = extent.first, extent.allSatisfy({ $0 == point }) {
                    camera = .region(.init(center:point.coordinate,latitudinalMeters:2000,longitudinalMeters:2000))
                } else { camera = .automatic }
            }
            .frame(maxWidth:.infinity).frame(height:300)
            .overlay {
                if choose != nil {
                    Image(systemName:"plus").foregroundStyle(palette.text.color)
                        .padding(3).background(palette.surface.color, in: Circle())
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
            .accessibilityIdentifier("apple-map")
            .accessibilityLabel(L10n.text("Apple Maps"))
            if let choose {
                Button {
                    if let center { choose(center) }
                } label: { Label(centerLabel ?? L10n.text("Choose map center"),systemImage:"scope") }
                .disabled(center == nil).buttonStyle(.desktopFlat)
                .accessibilityValue(center?.label ?? "")
            }
            if case .route(_,let meters,let seconds) = route {
                let distance = Measurement(value:meters,unit:UnitLength.meters)
                    .formatted(.measurement(width:.abbreviated,usage:.road))
                let duration = Duration.seconds(seconds).formatted(.units(allowed:[.hours,.minutes,.seconds],width:.abbreviated,maximumUnitCount:2))
                VStack(alignment: .leading, spacing: 3) {
                    Label(ccText("Estimated route", "预计路线"), systemImage: "clock").desktopUIFont(.body, weight: .medium)
                    Text(verbatim: distance).monospacedDigit()
                    Text(verbatim: duration).monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
            ForEach(places.indices,id:\.self) { index in
                let place = places[index]
                VStack(alignment:.leading,spacing:4) {
                    Text(verbatim:place.name).desktopUIFont(.body,weight:.medium)
                    if !place.address.isEmpty {
                        Text(verbatim:place.address).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                    Text(verbatim:place.point.label).desktopUIFont(.caption).monospacedDigit()
                    if let choose {
                        Button(chooseLabel ?? L10n.text("Choose point")) { choose(place.point) }
                            .buttonStyle(.desktopFlat)
                            .accessibilityLabel([chooseLabel ?? L10n.text("Choose point"), place.name, place.address, place.point.label]
                                .filter { !$0.isEmpty }.joined(separator: ", "))
                    }
                }.accessibilityElement(children:.contain)
            }
        }
        .textSelection(.disabled)
        .privacySensitive()
    }
}

/// Cards are projections from the authenticated operation detail route only.
/// Ignore assistant text, messages, arbitrary JSON and previous turns.
struct ChatMapCard: Equatable {
    let device: UUID
    let ttl: Int
    let projection: MapProjection

    init?(_ card: ComponentJSON, task: UUID) {
        guard card.objectValue?.count == 5, card.text("task") == task.uuidString,
              let target = UUID(uuidString:card.text("device")),
              let ttl = card["ttl"]?.intValue, (1...300).contains(ttl),
              ["search","geocode","route"].contains(card.text("operation")),
              let projection = MapProjection(operation:card.text("operation"),data:card["data"] ?? .null)
        else { return nil }
        self.device = target
        self.ttl = ttl
        self.projection = projection
    }
}

struct ChatMapSurface: View {
    let card: ChatMapCard
    let device: String

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Label(L10n.text("Apple Maps"),systemImage:"map").desktopUIFont(.headline)
            ReviewField(title: L10n.text("Execution Mac"), value: device)
            switch card.projection {
            case .places(let rows):
                AppleMapSurface(places:rows,route:nil)
                if rows.isEmpty { Text(L10n.text("No results")) }
            case .route: AppleMapSurface(places:[],route:card.projection)
            default: EmptyView()
            }
        }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("chat-apple-map")
    }
}
