import Foundation

/// The Reminders switches on the Alerts page: whole-portfolio, each off until
/// the owner turns it on. Kept as JSON under its own versioned key, apart from
/// any Folync settings.
struct StockbarReminderSettings: Codable, Equatable, Sendable {
    /// The day before a holding goes ex-dividend.
    var exDividend = false
    /// On the day a dividend is paid.
    var payment = false
    /// The day before a holding reports earnings.
    var earnings = false

    var anyOn: Bool { exDividend || payment || earnings }

    static let key = "alerts.reminders.v1"

    init(exDividend: Bool = false, payment: Bool = false, earnings: Bool = false) {
        self.exDividend = exDividend
        self.payment = payment
        self.earnings = earnings
    }

    private enum CodingKeys: String, CodingKey {
        case exDividend
        case payment
        case earnings
    }

    /// A missing or unreadable field reads as off and the others are kept, so
    /// a switch added later does not reset these.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func flag(_ key: CodingKeys) -> Bool {
            (try? container.decodeIfPresent(Bool.self, forKey: key)) ?? false
        }
        exDividend = flag(.exDividend)
        payment = flag(.payment)
        earnings = flag(.earnings)
    }

    /// All off when nothing is saved or what is saved cannot be read.
    static func load(defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let settings = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
