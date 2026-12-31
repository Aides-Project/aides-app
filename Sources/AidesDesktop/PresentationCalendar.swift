import AidesCore
import SwiftUI

/// Drag inside this calendar only. The original day remains visible until the host commits.
struct PresentationCalendar: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.locale) private var locale
    @Environment(\.componentMessages) private var messages
    let rows: [ComponentJSON]
    let writable: Bool
    let canCreate: Bool
    let saved: Bool
    let create: (ComponentJSON) -> Void
    let move: (ComponentJSON) -> Void
    var preview = false
    @ViewState private var start = Date()
    @ViewState private var weekSpace = UUID()
    @ViewState private var revision = UUID()
    @ViewState private var dayFrames: [Date: CGRect] = [:]
    @GestureState private var targetDay: Date?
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
        .coordinateSpace(name: weekSpace)
        .onChange(of: start) { revision = UUID() }
        .onChange(of: writable) { revision = UUID() }
        .onAppear {
            // Keep dated fixtures reproducible without changing real calendar navigation.
            if preview, let date = rows.first.flatMap({ CivilDate.parse($0.text("date")) }) {
                start = date
            }
        }
        .onChange(of:rows) {
            revision = UUID()
            if let item = draft?.original, !rows.contains(item) { draft = nil }
        }
        .onChange(of:saved) {
            if saved && pending { draft = nil; pending = false }
        }
    }

    private var controls: some View {
        HStack(spacing:6) {
            Button { offset(-7) } label: { Label((messages?.message("ui.previous_week") ?? L10n.text("Previous week")),systemImage:"chevron.backward") }
                .labelStyle(.iconOnly).help((messages?.message("ui.previous_week") ?? L10n.text("Previous week")))
            Button((messages?.message("ui.today") ?? L10n.text("Today"))) { start = Date() }
            Button { offset(7) } label: { Label((messages?.message("ui.next_week") ?? L10n.text("Next week")),systemImage:"chevron.forward") }
                .labelStyle(.iconOnly).help((messages?.message("ui.next_week") ?? L10n.text("Next week")))
        }.buttonStyle(.desktopFlat).fixedSize()
    }

    private var actions: some View {
        SettingsActions {
            DatePicker((messages?.message("ui.start_date") ?? L10n.text("Start date")),selection:$start,displayedComponents:.date).labelsHidden().desktopSelectionControl()
            if canCreate {
                Button { edit(start) } label: { Label((messages?.message("ui.new_event") ?? L10n.text("New event")),systemImage:"plus") }
                    .buttonStyle(.desktopFlat)
            }
        }
    }

    private func offset(_ count: Int) {
        start = CivilDate.calendar.date(byAdding:.day,value:count,to:start) ?? start
    }

    private func edit(_ date: Date, item: ComponentJSON? = nil) {
        pending = false
        draft = CalendarDraft(day:date,original:item)
    }

    static func newEventLabel(_ action: String, day: Date, locale: Locale) -> String {
        let date = day.formatted(.dateTime.year().month().day().weekday().locale(locale))
        return action + "\n" + date
    }

    private func dayRow(_ day: Date) -> some View {
        let key = CivilDate.key(day)
        let today = CivilDate.calendar.isDateInToday(day)
        let add = messages?.message("ui.new_event") ?? L10n.text("New event")
        return HStack(alignment:.top,spacing:10) {
            let date = Text(day,format:.dateTime.weekday().month().day())
                .fontWeight(today ? .semibold : .regular)
                .foregroundStyle(today ? palette.link : palette.secondary.color)
                .frame(width:115,alignment:.leading)
            if canCreate {
                Button { edit(day) } label: { date }.buttonStyle(.plain)
                    .accessibilityHint(add).help(add)
            } else { date }
            VStack(alignment:.leading,spacing:6) {
                ForEach(rows.indices,id:\.self) { index in
                    let item = rows[index]
                    if item.text("date") == key {
                        let label = VStack(alignment:.leading, spacing:3) {
                            Text(verbatim:item.text("title")).fixedSize(horizontal:false,vertical:true)
                            if !item.text("time").isEmpty { eventTime(item) }
                        }
                        .accessibilityElement(children:.combine)
                        .padding(.vertical,4).padding(.horizontal,8)
                        .background(palette.selection.background,in:RoundedRectangle(cornerRadius:6))
                        if writable {
                            Button { edit(day,item:item) } label: { label }.buttonStyle(.plain)
                                .help((messages?.message("ui.move_event") ?? L10n.text("Move event")))
                                .highPriorityGesture(reschedule(item, at: revision))
                                .id("\(revision)-\(index)")
                        } else { label }
                    }
                }
            }
            Spacer(minLength:0)
            if canCreate {
                Button { edit(day) } label: { Label(add, systemImage: "plus") }
                    .buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly).help(add)
                    .accessibilityLabel(Text(verbatim: Self.newEventLabel(add, day: day, locale: locale)))
            }
        }
        .padding(.horizontal,8).padding(.vertical,5)
        .frame(minHeight:40).background(today ? palette.bubble.background : .clear,in:RoundedRectangle(cornerRadius:8))
        .contentShape(Rectangle())
        .overlay {
            if day == targetDay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.focus, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGRect.self) { [weekSpace] proxy in
            proxy.frame(in: .named(weekSpace))
        } action: {
            dayFrames[day] = $0
        }
        .onDisappear { dayFrames[day] = nil }
    }

    private func eventTime(_ item: ComponentJSON) -> some View {
        SettingsActions {
            Text(verbatim: item.text("time")).monospacedDigit()
            if !item.text("timeZone").isEmpty {
                Text(verbatim: item.text("timeZone")).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.desktopUIFont(.callout)
    }

    private func target(at location: CGPoint) -> Date? {
        days.first { dayFrames[$0]?.contains(location) == true }
    }

    private func reschedule(_ item: ComponentJSON, at original: UUID) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(weekSpace))
            .updating($targetDay) { value, targetDay, _ in
                targetDay = target(at: value.location)
            }
            .onEnded { value in
                guard writable, original == revision, rows.contains(item),
                      let destination = target(at: value.location),
                      item.text("date") != CivilDate.key(destination) else { return }
                revision = UUID()
                move(CalendarDraft(day: destination, original: item).record)
            }
    }

    private func editor(_ binding: Binding<CalendarDraft>) -> some View {
        let current = binding.wrappedValue
        let adding = current.original == nil
        return VStack(alignment:.leading,spacing:10) {
            if adding {
                TextField((messages?.message("ui.event_title") ?? L10n.text("Event title")),text:binding.title).desktopInput()
            } else { Text(current.title).desktopUIFont(.headline) }
            let timed = current.original?.text("time").isEmpty == false
            let label = timed ? (messages?.message("ui.start_date") ?? L10n.text("Start date"))
                : (messages?.message("ui.all_day_date") ?? L10n.text("All-day date"))
            DatePicker(label,selection:binding.day,displayedComponents:.date).desktopSelectionControl()
            if timed, let item = current.original {
                eventTime(item)
            }
            SettingsActions {
                Button((messages?.message("ui.cancel") ?? L10n.text("Cancel"))) { draft = nil; pending = false }.buttonStyle(.desktopFlat)
                    .keyboardShortcut(.cancelAction)
                Button(adding ? (messages?.message("ui.create_event") ?? L10n.text("Create event")) : (messages?.message("ui.move_event") ?? L10n.text("Move event"))) {
                    pending = true
                    if adding { create(current.record) }
                    else { move(current.record) }
                }.buttonStyle(.desktopFlatProminent)
                .disabled(current.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                    current.title.count > 160 || current.original?["date"] == current.record["date"])
            }
        }
        .padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .background(palette.shade.color,in:RoundedRectangle(cornerRadius:10))
    }
}
