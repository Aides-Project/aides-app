import AidesCore
import SwiftUI

/// A hit fills a field. Only the page's normal submit button can start an
/// operation or ask for review. Split long pages locally without using a cursor.
struct MetOptions: View {
    let selection: MetSelection
    let title: String
    let department, chinese: Bool
    @Binding var state: ComponentJSON
    @ViewState private var offset = 0

    private var rows: [MetChoices.Option] {
        department ? selection.choices.departments : selection.choices.hits
    }
    private var pageSize: Int { department ? 8 : 20 }
    private var start: Int { offset < rows.count ? offset : 0 }
    private var end: Int { min(rows.count, start + pageSize) }
    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).desktopUIFont(.headline)
            Text(verbatim: department ?
                label("Choose a department, then search.", "选择部门后再搜索。") :
                label("Choose an ID, then request the object details.", "选择编号后再查看作品详情。"))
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
                    Button(label("Previous IDs", "上组编号"), systemImage: "chevron.left") {
                        offset = max(0, start - pageSize)
                    }.disabled(start == 0)
                    Text(verbatim: "\(start + 1)–\(end) / \(rows.count)").monospacedDigit()
                    Button(label("More IDs", "下组编号"), systemImage: "chevron.right") {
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
    let chinese: Bool
    private var works: [MetChoices.Work] { selection.choices.works }
    private func label(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let candidate {
                let included = works.contains { $0.id == candidate.id }
                let full = works.count >= MetChoices.capacity
                let title = included ? label("In comparison", "已加入比较") :
                    (full ? label("Remove a work to add another", "移除一件作品后可继续添加") :
                        label("Add to comparison", "加入比较"))
                NativePanelFact(label("Object","作品"), candidate.title.isEmpty ? "#" + candidate.id : candidate.title)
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
                    Text(verbatim: label("Compare works", "作品比较")).desktopUIFont(.headline)
                    Text(verbatim: "\(works.count)/\(MetChoices.capacity)").monospacedDigit()
                }
                Text(verbatim: label("Temporary metadata from The Met. Rights are as recorded at retrieval. Check the work again before using an image.",
                    "仅在此页临时比较大都会艺术博物馆的元数据。权利状态以抓取时为准，使用图像前请重新查看原作。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 234), alignment: .topLeading)],
                          alignment: .leading, spacing: 12) {
                    ForEach(works) { work in card(work) }
                }
                Button(label("Clear comparison", "清空比较")) { selection.remove(nil) }
                    .buttonStyle(.desktopFlat).accessibilityIdentifier("met-compare-clear")
            }
        }
        .privacySensitive()
    }

    private func card(_ work: MetChoices.Work) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: work.title.isEmpty ? "#" + work.id : work.title)
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            if !work.title.isEmpty { NativePanelFact(label("Object ID","作品编号"), work.id) }
            NativePanelFact(label("Accession","藏品编号"), work.accession)
            Button(label("Remove from comparison", "从比较中移除")) { selection.remove(work.id) }
                .buttonStyle(.desktopFlat).accessibilityValue("#" + work.id)
                .accessibilityIdentifier("met-remove-" + work.id)
            field(label("Artist", "作者"), work.artist)
            field(label("Date", "年代"), work.date)
            field(label("Medium", "材质与技法"), work.medium)
            field(label("Dimensions", "尺寸"), work.size)
            field(label("Image at retrieval", "抓取时图像状态"),
                  work.wasOpen ? label("Open access (CC0)", "开放图像（CC0）") : label("Metadata only", "仅元数据"))
            if !work.notice.isEmpty { field(label("Rights", "权利说明"), work.notice) }
            DisclosureGroup(label("Source and dates", "来源与时间")) {
                field(label("Retrieved", "抓取时间"), work.fetched)
                field(label("Revision", "修订时间"), work.revision)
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
