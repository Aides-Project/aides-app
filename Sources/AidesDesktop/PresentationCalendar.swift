import AidesCore
import SwiftUI

/// Never display a move optimistically. Drop identifiers expire whenever the rows change.
struct PresentationCalendar: View {
    @Environment(\.locale) private var locale
    let rows: [ComponentJSON]
    let writable: Bool
    let canCreate: Bool
    let saved: Bool
    let create: (ComponentJSON) -> Void
    let move: (ComponentJSON) -> Void
    var preview = false
    @ViewState private var start = Date()
    @ViewState private var token = UUID().uuidString
    @ViewState private var draft: CalendarDraft?
    @ViewState private var pending = false

    private var days: [Date] {
        (0..<7).compactMap { CivilDate.calendar.date(byAdding:.day,value:$0,to:start) }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            ViewThatFits(in:.horizontal) {
                HStack { controls; Spacer(); actions }
                VStack(alignment:.leading,spacing:8) { controls; actions }
            }
            if let last = days.last {
                Text(verbatim: CivilDate.range(from: start, through: last, locale: locale))
                    .desktopUIFont(.headline).padding(.vertical,5)
            }
            if let current = draft {
                editor(Binding(get:{ draft ?? current }, set:{ draft = $0 })).id(current.id)
            }
            ForEach(days,id:\.self) { day in
                Divider()
                dayRow(day)
            }
        }
        .onAppear {
            // Keep dated fixtures reproducible without changing real calendar navigation.
            if preview, let date = rows.first.flatMap({ CivilDate.parse($0.text("date")) }) {
                start = date
            }
        }
        .onChange(of:rows) {
            token = UUID().uuidString
            if let item = draft?.original, !rows.contains(item) { draft = nil }
        }
        .onChange(of:saved) {
            if saved && pending { draft = nil; pending = false }
        }
    }

    private var controls: some View {
        HStack(spacing:6) {
            Button { offset(-7) } label: { Label(L10n.text("Previous week"),systemImage:"chevron.left") }
                .labelStyle(.iconOnly).help(L10n.text("Previous week"))
            Button(L10n.text("Today")) { start = Date() }
            Button { offset(7) } label: { Label(L10n.text("Next week"),systemImage:"chevron.right") }
                .labelStyle(.iconOnly).help(L10n.text("Next week"))
        }.buttonStyle(.desktopFlat).fixedSize()
    }

    private var actions: some View {
        HStack(spacing:10) {
            DatePicker(L10n.text("Start date"),selection:$start,displayedComponents:.date).labelsHidden()
            if canCreate {
                Button { edit(start) } label: { Label(L10n.text("New event"),systemImage:"plus") }
                    .buttonStyle(.desktopFlat)
            }
        }.fixedSize()
    }

    private func offset(_ count: Int) {
        start = CivilDate.calendar.date(byAdding:.day,value:count,to:start) ?? start
    }

    private func edit(_ date: Date, item: ComponentJSON? = nil) {
        pending = false
        draft = CalendarDraft(day:date,original:item)
    }

    private func dayRow(_ day: Date) -> some View {
        let key = CivilDate.key(day)
        let today = CivilDate.calendar.isDateInToday(day)
        return HStack(alignment:.top,spacing:10) {
            let date = Text(day,format:.dateTime.weekday().month().day())
                .fontWeight(today ? .semibold : .regular)
                .foregroundStyle(today ? Color.accentColor : .secondary)
                .frame(width:115,alignment:.leading)
            if canCreate {
                Button { edit(day) } label: { date }.buttonStyle(.plain)
                    .help(L10n.text("New event"))
            } else { date }
            VStack(alignment:.leading,spacing:6) {
                ForEach(rows.indices,id:\.self) { index in
                    let item = rows[index]
                    if item.text("date") == key {
                        let label = Text(item.text("title")).padding(.vertical,4).padding(.horizontal,8)
                            .background(.tint.opacity(0.13),in:RoundedRectangle(cornerRadius:6))
                        if writable {
                            Button { edit(day,item:item) } label: { label }.buttonStyle(.plain)
                                .help(L10n.text("Move event")).draggable(token+String(index))
                        } else { label }
                    }
                }
            }
            Spacer(minLength:0)
            if canCreate {
                Button { edit(day) } label: { Label(L10n.text("New event"),systemImage:"plus") }
                    .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal,8).padding(.vertical,5)
        .frame(minHeight:40).background(.tint.opacity(today ? 0.06 : 0),in:RoundedRectangle(cornerRadius:8))
        .contentShape(Rectangle())
        .dropDestination(for:String.self) { values, _ in
            guard writable, let item = values.first, item.hasPrefix(token),
                  let index = Int(item.dropFirst(token.count)), rows.indices.contains(index),
                  rows[index].text("date") != key else { return false }
            token = UUID().uuidString
            move(rows[index].updating("date",.string(key)))
            return true
        }
    }

    private func editor(_ binding: Binding<CalendarDraft>) -> some View {
        let current = binding.wrappedValue
        let adding = current.original == nil
        return VStack(alignment:.leading,spacing:10) {
            if adding {
                TextField(L10n.text("Event title"),text:binding.title).textFieldStyle(.roundedBorder)
            } else { Text(current.title).desktopUIFont(.headline) }
            DatePicker(L10n.text("All-day date"),selection:binding.day,displayedComponents:.date)
            HStack {
                Button(L10n.text("Cancel")) { draft = nil; pending = false }.buttonStyle(.desktopFlat)
                    .keyboardShortcut(.cancelAction)
                Button(adding ? L10n.text("Create event") : L10n.text("Move event")) {
                    pending = true
                    if adding { create(current.record) }
                    else { move(current.record) }
                }.buttonStyle(.desktopFlatProminent)
                .disabled(current.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                    current.title.count > 160 || current.original?["date"] == current.record["date"])
            }
        }
        .padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:10))
    }
}
