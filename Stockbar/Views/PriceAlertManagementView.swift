//
//  PriceAlertManagementView.swift
//  Stockbar
//
//  User interface for managing price alerts
//

import SwiftUI

struct PriceAlertManagementView: View {
    private let alertService = PriceAlertService.shared
    let dataModel: DataModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingAddAlert = false
    @State private var reminders = RemindersCardModel.live()

    var body: some View {
        VStack(alignment: .leading, spacing: StockbarLayout.sectionSpacing) {
            StockbarPageHeader(
                "Alerts",
                subtitle: "A notification when a price crosses a level or moves by a percentage, and reminders of dividend and earnings dates."
            ) {
                Button { showingAddAlert = true } label: {
                    Label("Add Alert", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(alertableSymbols.isEmpty)
                .help(alertableSymbols.isEmpty ? "Add a holding first" : "Create a price alert")
            }

            if alertService.notificationsDenied || reminders.notificationsDenied {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "bell.slash.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Notifications are turned off for Stockbar")
                            .font(.headline)
                        Text("Alerts and reminders are still worked out, but macOS will not show them. Allow notifications to be told about them.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Open Notification Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                .stockbarCard()
                .accessibilityElement(children: .contain)
            }

            if shownAlerts.isEmpty {
                ContentUnavailableView {
                    Label("No alerts yet", systemImage: "bell.badge")
                } description: {
                    Text(alertableSymbols.isEmpty
                         ? "Add a holding, then create an alert for it."
                         : "Create an alert to be notified when a price reaches your target.")
                } actions: {
                    if !alertableSymbols.isEmpty {
                        Button("Add Alert") { showingAddAlert = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .stockbarEmptyState(minHeight: 260)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(shownAlerts.enumerated()), id: \.element.id) { index, alert in
                        PriceAlertRow(alert: alert, dataModel: dataModel)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        if index < shownAlerts.count - 1 {
                            Divider().padding(.leading, 54).padding(.trailing, 12)
                        }
                    }
                }
                .stockbarCard(padding: 6)
                .animation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion),
                           value: shownAlerts.map(\.id))
            }

            RemindersCard(model: reminders, datesFromYahoo: !dataModel.isFolyncEnabled)

            Label("Alerts and reminders are delivered as macOS notifications. Each alert triggers at most once every 15 minutes.",
                  systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .stockbarPage()
        .task {
            reminders.refresh()
            await alertService.refreshNotificationPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // The user may have just changed the setting. Re-reading never asks.
            reminders.refresh()
            Task { await alertService.refreshNotificationPermission() }
        }
        .sheet(isPresented: $showingAddAlert) {
            AddPriceAlertView(
                dataModel: dataModel,
                isPresented: $showingAddAlert
            )
        }
    }

    /// The alerts to list. The acceptance fixture's alerts are listed only
    /// for made-up symbols or ones the copy's portfolio holds.
    private var shownAlerts: [PriceAlert] {
        guard alertService.isShowingFixture else { return alertService.alerts }
        let held = Set(dataModel.realTimeTrades.map(\.trade.name))
        return alertService.alerts.filter { StockbarAcceptanceAlertsFixture.isShowable($0.symbol, held: held) }
    }

    private var alertableSymbols: [String] {
        dataModel.realTimeTrades
            .map(\.trade.name)
            .filter { !$0.isEmpty && !SymbolMetadata.isBenchmarkSymbol($0) }
    }
}

struct PriceAlertRow: View {
    let alert: PriceAlert
    let dataModel: DataModel
    private let alertService = PriceAlertService.shared
    @State private var isHovered = false
    @State private var confirmingDelete = false
    @State private var isEditing = false

    private var currency: String {
        if let symbol = alert.symbol {
            // A symbol no longer held has no known currency: show the bare number.
            return dataModel.realTimeTrades.first(where: { $0.trade.name == symbol })?.realTimeInfo.currency ?? ""
        } else {
            // Portfolio milestone - use preferred currency
            return dataModel.preferredCurrency
        }
    }

    private var currentPriceText: String? {
        guard let symbol = alert.symbol,
              let trade = dataModel.realTimeTrades.first(where: { $0.trade.name == symbol }) else { return nil }
        let price = trade.realTimeInfo.getCurrentDisplayPrice()
        guard price.isFinite, price > 0 else { return nil }
        return "Now \(HoldingsCurrencyFormatter.amount(price, currency: currency))"
    }

    private var conditionIcon: String {
        switch alert.condition {
        case .above: "arrow.up.right"
        case .below: "arrow.down.right"
        case .percentChange: "percent"
        }
    }

    /// Each inline control's width, so the controls line up from row to row
    /// even where one is missing.
    private static let controlWidth: CGFloat = 26

    var body: some View {
        HStack(spacing: 12) {
            // The condition in a tinted ring; grey while paused.
            Image(systemName: conditionIcon)
                .font(.system(size: 13, weight: .bold))
                .frame(width: 30, height: 30)
                .overlay(Circle().strokeBorder(lineWidth: 1.5))
                .foregroundStyle(alert.isEnabled ? Color.accentColor : Color.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(alert.symbol ?? "Portfolio")
                        .fontWeight(.semibold)
                    if !alert.isEnabled {
                        Text("Paused")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .stockbarPill()
                    }
                }
                Text(PriceAlertRowText.sentence(for: alert, currency: currency))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 2) {
                if let currentPriceText {
                    Text(currentPriceText)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if let lastTriggered = alert.lastTriggered {
                    Text(PriceAlertRowText.triggered(lastTriggered, notificationsDenied: alertService.notificationsDenied))
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 2) {
                Button {
                    alertService.toggleAlert(id: alert.id)
                } label: {
                    Image(systemName: alert.isEnabled ? "pause.fill" : "play.fill")
                        .frame(width: Self.controlWidth, height: Self.controlWidth)
                        .contentShape(Rectangle())
                }
                .help(alert.isEnabled ? "Pause alert" : "Resume alert")
                .accessibilityLabel(alert.isEnabled ? "Pause alert for \(alert.symbol ?? "portfolio")" : "Resume alert for \(alert.symbol ?? "portfolio")")

                if alert.symbol != nil {
                    Button {
                        isEditing = true
                    } label: {
                        Image(systemName: "pencil")
                            .frame(width: Self.controlWidth, height: Self.controlWidth)
                            .contentShape(Rectangle())
                    }
                    .help("Edit alert")
                    .accessibilityLabel("Edit alert for \(alert.symbol ?? "portfolio")")
                } else {
                    Color.clear.frame(width: Self.controlWidth, height: Self.controlWidth)
                        .accessibilityHidden(true)
                }

                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                        .frame(width: Self.controlWidth, height: Self.controlWidth)
                        .contentShape(Rectangle())
                }
                .help("Delete alert")
                .accessibilityLabel("Delete alert for \(alert.symbol ?? "portfolio")")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .stockbarRow(isHovered: isHovered, cornerRadius: 8)
        .onHover { hovering in
            withAnimation(StockbarMotion.quick) { isHovered = hovering }
        }
        .contextMenu {
            Button(alert.isEnabled ? "Pause Alert" : "Resume Alert") { alertService.toggleAlert(id: alert.id) }
            if alert.symbol != nil {
                Button("Edit Alert…") { isEditing = true }
            }
            Button("Delete Alert", role: .destructive) { confirmingDelete = true }
        }
        .sheet(isPresented: $isEditing) {
            AddPriceAlertView(dataModel: dataModel, isPresented: $isEditing, editing: alert)
        }
        .confirmationDialog(
            "Delete the alert for \(alert.symbol ?? "portfolio")?",
            isPresented: $confirmingDelete
        ) {
            Button("Delete", role: .destructive) { alertService.removeAlert(id: alert.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(PriceAlertRowText.sentence(for: alert, currency: currency)). This cannot be undone.")
        }
    }
}

/// The words an alert row builds.
enum PriceAlertRowText {
    /// "Price rises above $150.00".
    static func sentence(for alert: PriceAlert, currency: String) -> String {
        "\(alert.condition.description) \(alert.formattedThreshold(currency: currency))"
    }

    /// "Triggered 3 days ago", or "Condition met …" when macOS will not show
    /// Stockbar's notifications, so nothing was delivered.
    static func triggered(_ date: Date, notificationsDenied: Bool, now: Date = Date(),
                          locale: Locale = .current) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        formatter.locale = locale
        let when = formatter.localizedString(for: date, relativeTo: now)
        return "\(notificationsDenied ? "Condition met" : "Triggered") \(when)"
    }
}

struct AddPriceAlertView: View {
    let dataModel: DataModel
    @Binding var isPresented: Bool
    /// The alert being changed, or nil when adding a new one. Editing keeps
    /// the symbol: an alert for another symbol is a different alert.
    var editing: PriceAlert?
    private let alertService = PriceAlertService.shared

    @State private var selectedSymbol: String = ""
    @State private var selectedCondition: AlertCondition = .above
    @State private var thresholdValue: String = ""
    @State private var errorMessage: String?
    /// Set after warning that the condition is already met; a second Add creates it.
    @State private var confirmedAlreadyMet = false

    private var availableSymbols: [String] {
        dataModel.realTimeTrades
            .map { $0.trade.name }
            .filter { !$0.isEmpty && !SymbolMetadata.isBenchmarkSymbol($0) }
            .sorted()
    }

    private var currentPriceText: String? {
        guard let trade = dataModel.realTimeTrades.first(where: { $0.trade.name == selectedSymbol }) else { return nil }
        let price = trade.realTimeInfo.getCurrentDisplayPrice()
        guard price.isFinite, price > 0 else { return nil }
        return HoldingsCurrencyFormatter.amount(price, currency: trade.realTimeInfo.currency ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if let editing {
                        LabeledContent("Symbol", value: editing.symbol ?? "")
                    } else {
                        Picker("Symbol", selection: $selectedSymbol) {
                            if selectedSymbol.isEmpty {
                                Text("Select…").tag("")
                            }
                            ForEach(availableSymbols, id: \.self) { symbol in
                                Text(symbol).tag(symbol)
                            }
                        }
                    }
                    if let currentPriceText {
                        LabeledContent("Current price", value: currentPriceText)
                            .monospacedDigit()
                    }
                    Picker("Condition", selection: $selectedCondition) {
                        ForEach(AlertCondition.allCases, id: \.self) { condition in
                            Text(condition.description).tag(condition)
                        }
                    }
                    LabeledContent("Threshold") {
                        HStack(spacing: 6) {
                            TextField("Threshold", text: $thresholdValue, prompt: Text(thresholdPlaceholder))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 120)
                                .onSubmit(addAlert)
                            Text(thresholdUnit)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(editing == nil ? "New Price Alert" : "Edit Price Alert")
                } footer: {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: thresholdValue) { _, _ in errorMessage = nil; confirmedAlreadyMet = false }
            .onChange(of: selectedCondition) { _, _ in errorMessage = nil; confirmedAlreadyMet = false }
            .onChange(of: selectedSymbol) { _, _ in errorMessage = nil; confirmedAlreadyMet = false }

            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(editing == nil ? "Add Alert" : "Save") {
                    addAlert()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedSymbol.isEmpty || thresholdValue.isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420)
        .onAppear {
            if let editing {
                selectedSymbol = editing.symbol ?? ""
                selectedCondition = editing.condition
                thresholdValue = abs(editing.threshold)
                    .formatted(.number.precision(.fractionLength(0...6)).grouping(.never))
                // Filling the fields in is not the user changing them.
                errorMessage = nil
            } else if !availableSymbols.isEmpty && selectedSymbol.isEmpty {
                selectedSymbol = availableSymbols[0]
            }
        }
    }

    private var thresholdPlaceholder: String {
        switch selectedCondition {
        case .above, .below:
            return "e.g., 150.00"
        case .percentChange:
            return "e.g., 5.0"
        }
    }

    private var thresholdUnit: String {
        let currency = dataModel.realTimeTrades.first(where: { $0.trade.name == selectedSymbol })?.realTimeInfo.currency ?? ""
        switch selectedCondition {
        case .above, .below:
            return currency
        case .percentChange:
            return "%"
        }
    }

    private func addAlert() {
        guard !selectedSymbol.isEmpty else { return }
        // Accept the user's locale decimal separator as well as a plain ".".
        guard let threshold = MenuPopoverFormatter.parseUnits(thresholdValue) else {
            errorMessage = "Enter a number greater than zero."
            return
        }

        if selectedCondition == .percentChange && threshold > 100 {
            errorMessage = "Enter a percentage between 0 and 100."
            return
        }

        if alertService.alerts.contains(where: {
            $0.id != editing?.id
                && $0.symbol == selectedSymbol && $0.condition == selectedCondition && abs($0.threshold - threshold) < 1e-9
        }) {
            errorMessage = "An identical alert already exists for \(selectedSymbol)."
            return
        }

        // Above/below alerts fire when the price crosses the threshold, so one
        // already on the far side would stay silent until the price comes back.
        let currentPrice = dataModel.realTimeTrades.first(where: { $0.trade.name == selectedSymbol })?
            .realTimeInfo.getCurrentDisplayPrice()
        if let currentPrice, currentPrice.isFinite, currentPrice > 0 {
            if selectedCondition == .above && currentPrice >= threshold {
                errorMessage = "The price is already above this level, so the alert only fires after it dips and rises through it again. Press \(editing == nil ? "Add" : "Save") again to keep it anyway."
                guard confirmedAlreadyMet else { confirmedAlreadyMet = true; return }
            } else if selectedCondition == .below && currentPrice <= threshold {
                errorMessage = "The price is already below this level, so the alert only fires after it recovers and falls through it again. Press \(editing == nil ? "Add" : "Save") again to keep it anyway."
                guard confirmedAlreadyMet else { confirmedAlreadyMet = true; return }
            }
        }

        if let editing {
            alertService.updateAlert(
                id: editing.id,
                condition: selectedCondition,
                threshold: threshold,
                initialPrice: currentPrice
            )
            isPresented = false
            return
        }

        let alert = PriceAlert(
            symbol: selectedSymbol,
            condition: selectedCondition,
            threshold: threshold,
            isEnabled: true
        )

        alertService.addAlert(alert, initialPrice: currentPrice)
        isPresented = false
    }
}
