import SwiftUI

/// Words for menu bar schedules, shared by Settings and Holdings.
enum MenuBarScheduleText {
    static func summary(_ schedule: MenuBarSchedule, market: MenuBarScheduleMarket) -> String {
        switch schedule {
        case .always:
            return "Always"
        case .marketHours(let hours):
            return marketHoursSummary(hours, market: market)
        case .custom(let hours):
            return customSummary(hours)
        }
    }

    static func marketHoursSummary(_ hours: MenuBarMarketHours, market: MenuBarScheduleMarket) -> String {
        let session = hours.effectiveSession(for: market)
        let usesLondon = market == .london && session != .aroundTheClock
        let calendar: ExchangeSessionCalendar? = usesLondon ? .london : .newYork
        let place = usesLondon ? "London" : "New York"
        guard market.hasMarketHours, let calendar else { return "Always" }
        let before = max(0, hours.minutesBeforeOpen)
        let after = max(0, hours.minutesAfterClose)
        switch session {
        case .regular:
            return "Trading days, \(clock(calendar.openMinute - before))–\(clock(calendar.closeMinute + after)) \(place) time"
        case .extended:
            return "Trading days, \(clock(4 * 60 - before))–\(clock(20 * 60 + after)) \(place) time"
        case .aroundTheClock:
            return "From \(clock(20 * 60 - before)) the evening before each US trading day "
                + "until \(clock(20 * 60 + after)) on it, \(place) time"
        }
    }

    static func customSummary(_ hours: MenuBarCustomHours) -> String {
        guard !hours.weekdays.isEmpty else { return "Never" }
        let range = hours.startMinute == hours.endMinute
            ? "all day"
            : "\(clock(hours.startMinute))–\(clock(hours.endMinute))\(hours.crossesMidnight ? " the next day" : "")"
        return "\(days(hours.weekdays)), \(range)"
    }

    static func sessionTitle(_ session: MenuBarMarketHours.Session) -> String {
        switch session {
        case .regular: "Regular hours"
        case .extended: "Pre-market and after-hours"
        case .aroundTheClock: "Around the clock"
        }
    }

    static func kindTitle(_ kind: MenuBarSchedule.Kind) -> String {
        switch kind {
        case .always: "Always"
        case .marketHours: "Market hours"
        case .custom: "Custom times"
        }
    }

    /// "Shown now; hides Fri 21:30" or "Hidden now; shows again Mon 07:00".
    static func status(_ evaluation: MenuBarSchedulePolicy.Evaluation, now: Date = Date()) -> String {
        let state = evaluation.isVisible ? "Shown now" : "Hidden now"
        guard let next = evaluation.nextChange else { return state }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.setLocalizedDateFormatFromTemplate(
            Calendar.current.isDate(next, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        )
        return "\(state); \(evaluation.isVisible ? "hides" : "shows again") \(formatter.string(from: next))"
    }

    /// Minutes after midnight as "HH:mm", wrapping past midnight.
    static func clock(_ minute: Int) -> String {
        let wrapped = ((minute % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", wrapped / 60, wrapped % 60)
    }

    /// Monday-first short names, with Monday to Friday and every day named.
    static func days(_ weekdays: Set<Int>) -> String {
        if weekdays == Set(1...7) { return "Every day" }
        if weekdays == Set(2...6) { return "Weekdays" }
        if weekdays == [1, 7] { return "Weekends" }
        let symbols = Calendar.current.shortWeekdaySymbols
        return mondayFirst.filter(weekdays.contains).map { symbols[$0 - 1] }.joined(separator: ", ")
    }

    static let mondayFirst = [2, 3, 4, 5, 6, 7, 1]
}

/// Edits one schedule. With `inherited` set, the first choice follows the
/// market's schedule and `schedule` is nil while it does.
struct MenuBarScheduleEditor: View {
    @Binding var schedule: MenuBarSchedule?
    let market: MenuBarScheduleMarket
    /// The market's schedule, for an override editor; nil for a market editor.
    let inherited: MenuBarSchedule?

    private enum Choice: Hashable {
        case inherit
        case kind(MenuBarSchedule.Kind)
    }

    private var choice: Binding<Choice> {
        Binding(
            get: { schedule.map { .kind($0.kind) } ?? .inherit },
            set: { newValue in
                switch newValue {
                case .inherit: schedule = nil
                case .kind(.always): schedule = .always
                case .kind(.marketHours):
                    if case .marketHours = schedule { return }
                    if case .marketHours(let hours) = inherited { schedule = .marketHours(hours); return }
                    schedule = .marketHours(MenuBarMarketHours())
                case .kind(.custom):
                    if case .custom = schedule { return }
                    if case .custom(let hours) = inherited { schedule = .custom(hours); return }
                    schedule = .custom(MenuBarCustomHours())
                }
            }
        )
    }

    private var effective: MenuBarSchedule { schedule ?? inherited ?? .always }

    var body: some View {
        Form {
            Picker("Show", selection: choice) {
                if let inherited {
                    Text("Same as \(market.title) (\(MenuBarScheduleText.summary(inherited, market: market)))")
                        .tag(Choice.inherit)
                }
                ForEach(MenuBarSchedule.Kind.allCases, id: \.self) { kind in
                    if kind != .marketHours || market.hasMarketHours {
                        Text(MenuBarScheduleText.kindTitle(kind)).tag(Choice.kind(kind))
                    }
                }
            }
            .accessibilityLabel("Show")

            if case .marketHours(let hours) = schedule {
                marketHoursControls(hours)
            } else if case .custom(let hours) = schedule {
                customControls(hours)
            }

            Section {
                Text(MenuBarScheduleText.status(
                    MenuBarSchedulePolicy.evaluate(effective, market: market, at: Date())
                ))
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func marketHoursControls(_ hours: MenuBarMarketHours) -> some View {
        let update: (MenuBarMarketHours) -> Void = { schedule = .marketHours($0) }
        Section {
            Picker("Session", selection: Binding(
                get: { hours.effectiveSession(for: market) },
                set: { var copy = hours; copy.session = $0; update(copy) }
            )) {
                ForEach(MenuBarMarketHours.Session.available(for: market), id: \.self) { session in
                    Text(MenuBarScheduleText.sessionTitle(session)).tag(session)
                }
            }
            .accessibilityLabel("Session")
            Picker("Appear before the open", selection: Binding(
                get: { hours.minutesBeforeOpen },
                set: { var copy = hours; copy.minutesBeforeOpen = $0; update(copy) }
            )) {
                ForEach(Self.offsets(including: hours.minutesBeforeOpen), id: \.self) { Text(Self.offsetTitle($0)).tag($0) }
            }
            .accessibilityLabel("Appear before the open")
            Picker("Stay after the close", selection: Binding(
                get: { hours.minutesAfterClose },
                set: { var copy = hours; copy.minutesAfterClose = $0; update(copy) }
            )) {
                ForEach(Self.offsets(including: hours.minutesAfterClose), id: \.self) { Text(Self.offsetTitle($0)).tag($0) }
            }
            .accessibilityLabel("Stay after the close")
        } footer: {
            Text(MenuBarScheduleText.marketHoursSummary(hours, market: market)
                 + ". Weekends, holidays and half days follow the exchange's calendar.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func customControls(_ hours: MenuBarCustomHours) -> some View {
        let update: (MenuBarCustomHours) -> Void = { schedule = .custom($0) }
        Section {
            LabeledContent("Days") {
                HStack(spacing: 4) {
                    ForEach(MenuBarScheduleText.mondayFirst, id: \.self) { weekday in
                        let isOn = hours.weekdays.contains(weekday)
                        Button {
                            var copy = hours
                            if isOn { copy.weekdays.remove(weekday) } else { copy.weekdays.insert(weekday) }
                            update(copy)
                        } label: {
                            Text(Calendar.current.veryShortWeekdaySymbols[weekday - 1])
                                .font(.callout.weight(isOn ? .semibold : .regular))
                                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                                .frame(width: 24, height: 24)
                                .stockbarSurface(.pill, tint: isOn ? .accentColor : nil, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help(Calendar.current.weekdaySymbols[weekday - 1])
                        .accessibilityLabel(Calendar.current.weekdaySymbols[weekday - 1])
                        .accessibilityAddTraits(isOn ? .isSelected : [])
                    }
                }
            }
            DatePicker("From", selection: timeBinding(hours.startMinute, zone: hours.timeZone) {
                var copy = hours; copy.startMinute = $0; update(copy)
            }, displayedComponents: .hourAndMinute)
            .accessibilityLabel("From")
            DatePicker("Until", selection: timeBinding(hours.endMinute, zone: hours.timeZone) {
                var copy = hours; copy.endMinute = $0; update(copy)
            }, displayedComponents: .hourAndMinute)
            .accessibilityLabel("Until")
        } footer: {
            Text("\(MenuBarScheduleText.customSummary(hours)), "
                 + "\(hours.timeZone.localizedName(for: .generic, locale: .current) ?? hours.timeZoneIdentifier).")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .environment(\.timeZone, hours.timeZone)
    }

    private func timeBinding(_ minute: Int, zone: TimeZone, set: @escaping (Int) -> Void) -> Binding<Date> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let reference = calendar.startOfDay(for: Date())
        return Binding(
            get: { calendar.date(byAdding: .minute, value: minute, to: reference) ?? reference },
            set: { date in
                let parts = calendar.dateComponents([.hour, .minute], from: date)
                set((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
            }
        )
    }

    private static let standardOffsets = [0, 15, 30, 60, 120, 240, 360]

    private static func offsets(including value: Int) -> [Int] {
        standardOffsets.contains(value) ? standardOffsets : (standardOffsets + [value]).sorted()
    }

    private static func offsetTitle(_ minutes: Int) -> String {
        switch minutes {
        case 0: "None"
        case ..<60: "\(minutes) minutes"
        case 60: "1 hour"
        default: minutes % 60 == 0 ? "\(minutes / 60) hours" : "\(minutes / 60) h \(minutes % 60) min"
        }
    }
}

/// Settings' editor for one market's schedule.
struct MenuBarMarketScheduleButton: View {
    @Bindable var dataModel: DataModel
    let market: MenuBarScheduleMarket
    @State private var isEditing = false

    var body: some View {
        Button("Edit…") { isEditing = true }
            .popover(isPresented: $isEditing, arrowEdge: .trailing) {
                MenuBarScheduleEditor(
                    schedule: Binding(
                        get: { dataModel.menuBarSchedules.marketSchedule(market) },
                        set: { dataModel.menuBarSchedules.setMarketSchedule($0 ?? .always, for: market) }
                    ),
                    market: market,
                    inherited: nil
                )
            }
            .accessibilityLabel("Edit the menu bar schedule for \(market.title)")
    }
}

/// Holdings' clock button: one holding's override of its market's schedule.
struct MenuBarHoldingScheduleButton: View {
    @Bindable var dataModel: DataModel
    let symbol: String
    var exchangeTimeZone: String = ""
    @State private var isEditing = false

    private var market: MenuBarScheduleMarket { .market(for: symbol, exchangeTimeZone: exchangeTimeZone) }
    private var override: MenuBarSchedule? { dataModel.menuBarSchedules.override(for: symbol) }

    var body: some View {
        let summary = MenuBarScheduleText.summary(
            dataModel.menuBarSchedules.schedule(for: symbol, exchangeTimeZone: exchangeTimeZone), market: market)
        Button {
            isEditing = true
        } label: {
            Image(systemName: override == nil ? "clock" : "clock.fill")
                .foregroundStyle(override == nil ? .secondary : .primary)
        }
        .buttonStyle(.borderless)
        .help("Menu bar schedule for \(symbol): \(summary)")
        .accessibilityLabel("Menu bar schedule for \(symbol)")
        .accessibilityValue(override == nil ? "Same as \(market.title), \(summary)" : summary)
        .popover(isPresented: $isEditing, arrowEdge: .bottom) {
            MenuBarScheduleEditor(
                schedule: Binding(
                    get: { dataModel.menuBarSchedules.override(for: symbol) },
                    set: { dataModel.menuBarSchedules.setOverride($0, for: symbol) }
                ),
                market: market,
                inherited: dataModel.menuBarSchedules.marketSchedule(market)
            )
        }
    }
}
