import Foundation

/// A reminder that should exist: one Calendar event, on the day it is due, at
/// 09:00 wherever the Mac is.
struct PlannedReminder: Identifiable, Equatable, Sendable {
    /// `reminder.<row id>.<fire day as yyyy-MM-dd>`: the same from run to run,
    /// and new when the event's day moves.
    let id: String
    let kind: CalendarEventKind
    let symbol: String
    let fireDay: FolyncLedgerDay
    /// Names the symbol and the event, never an amount.
    let title: String
    /// Empty when there is nothing more to say. Never an amount.
    let body: String

    /// Year, month, day and 09:00, with no time zone and no calendar, so a
    /// trigger built from it fires at 09:00 local time, wherever the Mac is.
    var fireComponents: DateComponents {
        DateComponents(year: fireDay.year, month: fireDay.month, day: fireDay.day,
                       hour: ReminderPlanner.hour, minute: 0)
    }
}

/// Turns the Calendar's upcoming rows into the reminders that should exist.
///
/// - An ex-dividend date: the day before. A payment: on the day, whatever
///   day of the week. Earnings: the day before. "The day before" is the last
///   weekday (Monday to Friday) before the event's day, so a date on a Monday,
///   a Saturday or a Sunday reminds on the Friday before. The weekend is
///   Saturday and Sunday by the fixed UTC Gregorian calendar, whatever the
///   Mac's locale; public holidays are not considered. There is no fallback:
///   when that weekday has passed (today is the weekend and the event is on
///   Monday), the event gets no reminder.
/// - Only a date marked "Estimated" is skipped (an earnings range carries that
///   pill); a date with no pill, "Upcoming" or "Declared" counts.
/// - A reminder is kept when it falls from today to `daysAhead` days ahead,
///   both included. One due today is kept even after 09:00: whether its time
///   has passed is for whoever schedules it.
/// - Soonest first, at most `limit`.
enum ReminderPlanner {
    static let hour = 9
    static let daysAhead = 45
    static let limit = 48

    /// `locale` writes an ex-dividend reminder's pay day, as the Calendar's
    /// list writes a day ("11 Dec"), and the event's weekday in a title.
    static func plan(rows: [CalendarRow], settings: StockbarReminderSettings,
                     today: FolyncLedgerDay, locale: Locale = .current) -> [PlannedReminder] {
        guard settings.anyOn else { return [] }
        let last = CalendarFigures.adding(days: daysAhead, to: today)
        var seen = Set<String>()
        var planned: [(reminder: PlannedReminder, row: CalendarRow)] = []
        for row in rows where !row.isEstimated && row.day >= today {
            guard isOn(row.kind, in: settings) else { continue }
            let fireDay = fireDay(for: row)
            guard fireDay >= today, fireDay <= last else { continue }
            let id = "reminder.\(row.id).\(fireDay.string)"
            guard seen.insert(id).inserted else { continue }
            let reminder = PlannedReminder(id: id, kind: row.kind, symbol: row.symbol, fireDay: fireDay,
                                           title: title(for: row, locale: locale),
                                           body: body(for: row, locale: locale))
            planned.append((reminder, row))
        }
        planned.sort { lhs, rhs in
            if lhs.reminder.fireDay != rhs.reminder.fireDay { return lhs.reminder.fireDay < rhs.reminder.fireDay }
            return CalendarRow.soonestFirst(lhs.row, rhs.row)
        }
        return planned.prefix(limit).map(\.reminder)
    }

    static func isOn(_ kind: CalendarEventKind, in settings: StockbarReminderSettings) -> Bool {
        switch kind {
        case .exDividend: settings.exDividend
        case .payment: settings.payment
        case .earnings: settings.earnings
        }
    }

    /// The day the reminder arrives.
    static func fireDay(for row: CalendarRow) -> FolyncLedgerDay {
        switch row.kind {
        case .exDividend, .earnings: lastWeekday(before: row.day)
        case .payment: row.day
        }
    }

    /// The last day before `day` that is Monday to Friday, by the fixed UTC
    /// Gregorian calendar.
    static func lastWeekday(before day: FolyncLedgerDay) -> FolyncLedgerDay {
        var candidate = CalendarFigures.adding(days: -1, to: day)
        // 5 and 6 are Saturday and Sunday.
        while CalendarFigures.weekdayIndex(candidate) >= 5 {
            candidate = CalendarFigures.adding(days: -1, to: candidate)
        }
        return candidate
    }

    // MARK: Words

    static func title(for row: CalendarRow, locale: Locale = .current) -> String {
        switch row.kind {
        case .exDividend: "\(row.symbol) goes ex-dividend \(whenAfterReminder(row, locale: locale))"
        case .payment: "\(row.symbol) pays a dividend today"
        case .earnings: "\(row.symbol) reports earnings \(whenAfterReminder(row, locale: locale))"
        }
    }

    /// "tomorrow" when the event is the day after the reminder, otherwise
    /// "on" and the event's weekday in `locale` ("on Monday").
    private static func whenAfterReminder(_ row: CalendarRow, locale: Locale) -> String {
        fireDay(for: row).next == row.day ? "tomorrow" : "on \(weekday(row.day, locale: locale))"
    }

    static func body(for row: CalendarRow, locale: Locale = .current) -> String {
        guard row.kind == .exDividend, let pay = row.payDay else { return "" }
        return "The dividend is paid on \(dayMonth(pay, locale: locale))."
    }

    /// "11 Dec": the format `IncomeText.dayMonth` gives the Calendar's list,
    /// written here so the planner needs no UI code or main actor.
    static func dayMonth(_ day: FolyncLedgerDay, locale: Locale = .current) -> String {
        day.formattingDate.formatted(Date.FormatStyle(locale: locale, calendar: IncomeFigures.utcCalendar,
                                                      timeZone: IncomeFigures.utcCalendar.timeZone)
            .day().month(.abbreviated))
    }

    /// "Monday": the day of the week written out in full, with the same
    /// calendar and time zone as `dayMonth`.
    static func weekday(_ day: FolyncLedgerDay, locale: Locale = .current) -> String {
        day.formattingDate.formatted(Date.FormatStyle(locale: locale, calendar: IncomeFigures.utcCalendar,
                                                      timeZone: IncomeFigures.utcCalendar.timeZone)
            .weekday(.wide))
    }
}
