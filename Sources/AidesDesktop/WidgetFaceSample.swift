import AidesCore
import Foundation

extension WidgetFaceModel {
    /// Caller identity belongs to the gallery selection, never to this data
    /// projection. A third-party package cannot claim a different visual model
    /// by copying a component name or entry ID.
    static func sample(title: String, size: WidgetGridSize, component _: String, entry _: String,
                       template: ComponentJSON?, copy: ComponentCopy, state: WidgetFaceState = .normal,
                       message: String? = nil) -> Self {
        let language = copy.controlLanguage
        func status(_ state: WidgetFaceState, _ message: String? = nil) -> Self {
            Self(title: title, size: size, state: state, message: message, language: language)
        }
        guard state == .normal else { return status(state, message) }
        let page = template ?? .object([:])
        do {
            let declaration = try WidgetPresentation.parse(page)
            let rows: [WidgetFaceRow]
            if let declaration {
                try declaration.validate(locales: copy.tables)
                rows = declaration.rows.map {
                    WidgetFaceRow(title: copy.resolve($0.title), value: copy.resolve($0.value),
                                  detail: $0.detail.map { copy.resolve($0) })
                }
            } else {
                let kind: WidgetSampleKind
                if let projected = page["legacyKind"] {
                    guard let raw = projected.stringValue, let known = WidgetSampleKind(rawValue: raw) else {
                        return status(.error)
                    }
                    kind = known
                } else {
                    kind = WidgetSampleKind.derive(page: page)
                }
                rows = kind.example(language: language)
            }
            let limit = declaration?.maxRows(for: size) ?? WidgetPresentation.rowLimit(for: size)
            return Self(title: title, size: size, rows: rows, trend: trendPoints(rows.prefix(limit)),
                        message: message, presentation: declaration, language: language)
        } catch {
            // Never substitute a plausible legacy reading for malformed samples.
            return status(.error)
        }
    }

    /// A chart is optional and data-driven. Only a series of strictly increasing
    /// clock labels with a common unit can be plotted. Do not draw connections
    /// between the unrelated measurements of a typical summary widget.
    static func trendPoints(_ rows: ArraySlice<WidgetFaceRow>) -> [Double] {
        guard rows.count >= 2, let first = rows.first else { return [] }
        var previous = ""
        var unit: String?
        var points = [Double]()
        for row in rows {
            guard row.detail == first.detail,
                  row.title.wholeMatch(of: /(?:[01][0-9]|2[0-3]):[0-5][0-9]/) != nil, row.title > previous,
                  let match = row.value.wholeMatch(of: /([+-]?(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(?:\.[0-9]+)?)([ %A-Za-z\p{Han}]*)/),
                  let value = Double(match.1.replacingOccurrences(of: ",", with: "")), value.isFinite
            else { return [] }
            let currentUnit = String(match.2)
            if let unit, currentUnit != unit { return [] }
            previous = row.title
            unit = currentUnit
            points.append(value)
        }
        return points
    }
}

private extension WidgetSampleKind {
    /// Static examples for installed releases that predate the presentation
    /// contract. Deliberately independent of the calendar, clock and locale data.
    func example(language: AppLanguage) -> [WidgetFaceRow] {
        func row(_ title: String, _ value: String, _ detail: String? = nil) -> WidgetFaceRow {
            WidgetFaceRow(title: title, value: value, detail: detail)
        }
        switch self {
        case .events:
            return [row(L10n.text("Design review", id: "widget.sample.designReview", language: language), "10:30",
                        L10n.text("Studio B", id: "widget.sample.studioB", language: language)),
                    row(L10n.text("Lunch", id: "widget.sample.lunch", language: language), "12:00"),
                    row(L10n.text("Project sync", id: "widget.sample.projectSync", language: language), "14:30"),
                    row(L10n.text("Workshop", id: "widget.sample.workshop", language: language), "16:00")]
        case .tasks:
            return [row(L10n.text("Review draft", id: "widget.sample.reviewDraft", language: language), "09:30"),
                    row(L10n.text("Prepare slides", id: "widget.sample.prepareSlides", language: language), "14:00"),
                    row(L10n.text("Send notes", id: "widget.sample.sendNotes", language: language), "16:30")]
        case .review:
            return [row(L10n.text("Cards due", id: "widget.sample.cardsDue", language: language), "12"),
                    row(L10n.text("Vocabulary", id: "widget.sample.vocabulary", language: language), "8"),
                    row(L10n.text("History", id: "widget.sample.history", language: language), "4")]
        case .reading:
            return [row(L10n.text("The night sky", id: "widget.sample.theNightSky", language: language), "68%"),
                    row(L10n.text("Cities in bloom", id: "widget.sample.citiesInBloom", language: language), "32%")]
        case .journey:
            return [row(L10n.text("Airport express", id: "widget.sample.airportExpress", language: language), "08:40"),
                    row(L10n.text("Boarding", id: "widget.sample.boarding", language: language), "10:15")]
        case .file:
            return [row(L10n.text("Outline.pdf", id: "widget.sample.outlinePdf", language: language), "1.2 MB"),
                    row(L10n.text("Interview.txt", id: "widget.sample.interviewTxt", language: language), "24 KB")]
        case .art:
            return [row(L10n.text("Garden at dusk", id: "widget.sample.gardenAtDusk", language: language), "1895"),
                    row(L10n.text("Folding screen", id: "widget.sample.foldingScreen", language: language), "1720")]
        case .entries:
            return [row(L10n.text("Field notes", id: "widget.sample.fieldNotes", language: language), "10:30"),
                    row(L10n.text("Blue hour", id: "widget.sample.blueHour", language: language), "09:00"),
                    row(L10n.text("May workshop", id: "widget.sample.mayWorkshop", language: language), "08:10")]
        case .unread:
            return [row(L10n.text("Unread", id: "widget.sample.unread", language: language), "12", "10:30")]
        case .important:
            return [row(L10n.text("Important mail", id: "widget.sample.importantMail", language: language), "3", "10:30")]
        case .pending:
            return [row(L10n.text("Awaiting reply", id: "widget.sample.awaitingReply", language: language), "4", "10:30")]
        case .received:
            return [row(L10n.text("Received today", id: "widget.sample.receivedToday", language: language), "18", "10:30")]
        case .posts:
            return [row(L10n.text("Drafts", id: "widget.sample.drafts", language: language), "3"),
                    row(L10n.text("Scheduled", id: "widget.sample.scheduled", language: language), "2")]
        case .health:
            return [row(L10n.text("7-day sleep average", id: "widget.sample.7DaySleepAverage", language: language),
                        L10n.text("7 hr 24 min", id: "widget.sample.7Hr24Min", language: language))]
        case .net:
            return [row(L10n.text("Net balance", id: "widget.sample.netBalance", language: language), "+1,250.40 USD"),
                    row(L10n.text("Income", id: "widget.sample.income", language: language), "+1,800.00 USD"),
                    row(L10n.text("Expenses", id: "widget.sample.expenses", language: language), "−549.60 USD")]
        case .invoices:
            return [row(L10n.text("Invoices due", id: "widget.sample.invoicesDue", language: language), "3"),
                    row(L10n.text("Outstanding", id: "widget.sample.outstanding", language: language), "675.00 USD")]
        case .requests, .hitRate:
            let values = self == .requests ? ["1,200", "1,450", "1,380", "1,800"] : ["84%", "91%", "87%", "95%"]
            return zip(["00:00", "04:00", "08:00", "12:00"], values).map {
                WidgetFaceRow(title: $0.0, value: $0.1)
            }
        case .weather:
            return [row(L10n.text("Partly cloudy", id: "widget.sample.partlyCloudy", language: language), "21 °C"),
                    row(L10n.text("Chance of rain", id: "widget.sample.chanceOfRain", language: language), "15%")]
        case .nutrition:
            return [row(L10n.text("Energy", id: "widget.sample.energy", language: language), "1,240 kcal"),
                    row(L10n.text("Protein", id: "widget.sample.protein", language: language), "58 g"),
                    row(L10n.text("Fat", id: "widget.sample.fat", language: language), "36 g")]
        case .elapsed:
            return [row(L10n.text("Research", id: "widget.sample.research", language: language), "00:42:15"),
                    row(L10n.text("Writing", id: "widget.sample.writing", language: language), "01:20:00")]
        case .system:
            return [row(L10n.text("CPU", id: "widget.sample.cpu", language: language), "18%"),
                    row(L10n.text("Memory pressure", id: "widget.sample.memoryPressure", language: language),
                        L10n.text("Low", id: "widget.sample.low", language: language))]
        case .room:
            return [row(L10n.text("Study", id: "widget.sample.study", language: language), "22 °C"),
                    row(L10n.text("Living room", id: "widget.sample.livingRoom", language: language), "24 °C")]
        case .repository:
            return [row(L10n.text("Changed files", id: "widget.sample.changedFiles", language: language), "5"),
                    row(L10n.text("Branch", id: "widget.sample.branch", language: language), "main")]
        case .status:
            return [row(L10n.text("Service", id: "widget.sample.service", language: language),
                        L10n.text("Active", id: "widget.sample.active", language: language)),
                    row(L10n.text("Checked", id: "widget.sample.checked", language: language), "10:30")]
        case .issueCount:
            return [row(L10n.text("Errors", id: "widget.sample.errors", language: language), "3"),
                    row(L10n.text("Last check", id: "widget.sample.lastCheck", language: language), "10:30")]
        case .total:
            return [row(L10n.text("Total", id: "widget.sample.total", language: language), "24"),
                    row(L10n.text("Updated", id: "widget.sample.updated", language: language), "10:30")]
        }
    }
}
