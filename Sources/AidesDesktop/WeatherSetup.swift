import AidesCore
import SwiftUI

enum WeatherSetup {
    static var requirements: String {
        L10n.text("Choose a Mac with a WeatherKit-enabled build of Aides. Enter coordinates on that Mac. Forecasts send them to Apple without requesting Location Services. Aides never switches providers automatically.")
    }

    static var candidate: String {
        L10n.text("The selected Mac supports WeatherKit. Apple checks access when you request a forecast.")
    }

    static var separateSource: String {
        L10n.text("To use Open-Meteo, add its location separately in Area settings.")
    }

    static func message(_ issue: AppleFailure) -> String? {
        switch issue {
        case .unavailable, .unsupported:
            L10n.text("Apple Weather is unavailable on the selected Mac. Check the signed build, service availability and connection.")
        case .unauthorized:
            L10n.text("The selected Mac cannot access Apple Weather. Check WeatherKit access for this build and refresh devices in five minutes.")
        case .busy:
            L10n.text("Apple Weather is busy or the local request limit was reached. Try again later.")
        default:
            nil
        }
    }

    static func usesOpenMeteo(_ connector: ComponentJSON) -> Bool {
        let operations = connector.items("operations")
        guard operations.count == 1, let execution = operations.first?["execution"] else { return false }
        return execution.text("adapter") == "http" && execution.text("method") == "GET" &&
            execution.text("url") == "https://api.open-meteo.com/v1/forecast"
    }

    static var openMeteo: String {
        L10n.text("The workspace host sends this location and temperature unit to Open-Meteo. The free service is for noncommercial use only. Aides limits requests to 60 per minute and 360 per hour. Shared service limits may apply sooner.")
    }
}

struct OpenMeteoTerms: View {
    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: WeatherSetup.openMeteo)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(DesktopSecondary())
                SettingsActions {
                    Link(L10n.text("Open-Meteo terms"), destination: URL(string: "https://open-meteo.com/en/terms")!).desktopLink()
                    Link("CC BY 4.0", destination: OpenMeteoAttribution.license).desktopLink()
                }
            }
        }
        .desktopUIFont(.callout)
    }
}
