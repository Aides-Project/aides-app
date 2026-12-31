import AidesCore
import SwiftUI

/// A hit fills a field. Only the page's normal submit button can start an
/// operation or ask for review. Split long pages locally without using a cursor.
struct MetOptions: View {
    let selection: MetSelection
    let title: String
    let department: Bool
    let language: AppLanguage
    @Binding var state: ComponentJSON
    @ViewState private var offset = 0

    private var rows: [MetChoices.Option] {
        department ? selection.choices.departments : selection.choices.hits
    }
    private var pageSize: Int { department ? 8 : 20 }
    private var start: Int { offset < rows.count ? offset : 0 }
    private var end: Int { min(rows.count, start + pageSize) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).desktopUIFont(.headline)
            Text(verbatim: department ?
                L10n.text("Choose a department, then search.", language: language) :
                L10n.text("Choose an ID, then request the object details.", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: department ? 220 : 126), alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(rows[start..<end]) { option in
                    let selected = state.text(department ? "departmentId" : "objectID") == option.id
                    let name = department ? option.name : option.id
                    Button {
                        if let updated = selection.select(option, department: department, fields: state) {
                            state = updated
                        }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: name).multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                if department { Text(verbatim: "#" + option.id).desktopUIFont(.caption) }
                            }
                        } icon: {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    .buttonStyle(.desktopFlat)
                    .accessibilityLabel(Text(verbatim: title))
                    .accessibilityValue(Text(verbatim: department ? name + " (#" + option.id + ")" : name))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier((department ? "met-department-" : "met-object-") + option.id)
                }
            }
            if rows.count > pageSize {
                HStack {
                    Button(L10n.text("Previous IDs", language: language), systemImage: "chevron.backward") {
                        offset = max(0, start - pageSize)
                    }.disabled(start == 0)
                    let format = IntegerFormatStyle<Int>(locale: language.resolved.locale)
                    let range = (start + 1).formatted(format) + "–" + end.formatted(format)
                    Text(verbatim: range + " / " + rows.count.formatted(format)).monospacedDigit()
                    Button(L10n.text("More IDs", language: language), systemImage: "chevron.forward") {
                        offset = end
                    }.disabled(end == rows.count)
                }.labelStyle(.iconOnly).buttonStyle(.desktopFlat)
            }
        }
        .privacySensitive()
        .onChange(of: rows) { offset = 0 }
    }
}

struct MetComparisonPanel: View {
    let selection: MetSelection
    let candidate: MetChoices.Work?
    let language: AppLanguage
    private var works: [MetChoices.Work] { selection.choices.works }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let candidate {
                let included = works.contains { $0.id == candidate.id }
                let full = works.count >= MetChoices.capacity
                let title = included ? L10n.text("In comparison", id: "component.met.inComparison", language: language) :
                    (full ? L10n.text("Remove a work to add another", language: language) :
                        L10n.text("Add to comparison", id: "component.met.add", language: language))
                NativePanelFact(L10n.text("Object",
                    id: "component.met.work", language: language), candidate.title.isEmpty ? "#" + candidate.id : candidate.title)
                Button { selection.include(candidate) } label: {
                    Label(title, systemImage: included ? "checkmark" : "plus.circle")
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.desktopFlat)
                .accessibilityValue("#" + candidate.id)
                .disabled(full || included)
                .accessibilityIdentifier("met-compare-" + candidate.id)
            }
            if !works.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: L10n.text("Compare works", language: language)).desktopUIFont(.headline)
                    let format = IntegerFormatStyle<Int>(locale: language.resolved.locale)
                    Text(verbatim: works.count.formatted(format) + "/" + MetChoices.capacity.formatted(format))
                        .monospacedDigit()
                }
                Text(verbatim: L10n.text("Temporary metadata from The Met. Rights are as recorded at retrieval. Check the work again before using an image.", language: language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 234), alignment: .topLeading)],
                          alignment: .leading, spacing: 12) {
                    ForEach(works) { work in card(work) }
                }
                Button(L10n.text("Clear comparison", id: "component.met.clear", language: language)) { selection.remove(nil) }
                    .buttonStyle(.desktopFlat).accessibilityIdentifier("met-compare-clear")
            }
        }
        .privacySensitive()
    }

    private func card(_ work: MetChoices.Work) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: work.title.isEmpty ? "#" + work.id : work.title)
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            if !work.title.isEmpty { NativePanelFact(L10n.text("Object ID", id: "component.met.objectID", language: language), work.id) }
            NativePanelFact(L10n.text("Accession", id: "component.met.accession", language: language), work.accession)
            Button(L10n.text("Remove from comparison", id: "component.met.remove", language: language)) { selection.remove(work.id) }
                .buttonStyle(.desktopFlat).accessibilityValue("#" + work.id)
                .accessibilityIdentifier("met-remove-" + work.id)
            field(L10n.text("Artist", id: "component.met.artist", language: language), work.artist)
            field(L10n.text("Date", id: "component.met.date", language: language), work.date)
            field(L10n.text("Medium", id: "component.met.medium", language: language), work.medium)
            field(L10n.text("Dimensions", id: "component.met.dimensions", language: language), work.size)
            field(L10n.text("Image at retrieval", language: language),
                  work.wasOpen ? L10n.text("Open access (CC0)", id: "component.met.openAccess", language: language)
                      : L10n.text("Metadata only", language: language))
            if !work.notice.isEmpty { field(L10n.text("Rights", id: "component.met.rights", language: language), work.notice) }
            DisclosureGroup(L10n.text("Source and dates", language: language)) {
                field(L10n.text("Retrieved", id: "component.met.retrieved", language: language), work.fetched)
                field(L10n.text("Revision", id: "component.met.revisionDate", language: language), work.revision)
                Text(verbatim: work.citation).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            Text(verbatim: value.isEmpty ? "—" : value).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}
