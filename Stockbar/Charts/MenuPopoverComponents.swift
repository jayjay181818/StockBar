import SwiftUI

enum MenuChartTimeRange: String {
    case day = "1D"
    case week = "1W"
    case month = "1M"
    /// The longer ranges are offered by the Overview only. Folync's history
    /// route and Stockbar's stored portfolio values both serve them.
    case threeMonths = "3M"
    case year = "1Y"
    case all = "All"

    /// The ranges the menu-bar popovers and per-symbol charts offer.
    static let menuRanges: [MenuChartTimeRange] = [.day, .week, .month]

    var description: String {
        switch self {
        case .day: return "1 Day"
        case .week: return "1 Week"
        case .month: return "1 Month"
        case .threeMonths: return "3 Months"
        case .year: return "1 Year"
        case .all: return "All Time"
        }
    }

    var timeInterval: TimeInterval {
        switch self {
        case .day: return 24 * 60 * 60
        case .week: return 7 * 24 * 60 * 60
        case .month: return 30 * 24 * 60 * 60
        case .threeMonths: return 90 * 24 * 60 * 60
        case .year: return 365 * 24 * 60 * 60
        // Ten years, as `ChartTimeRange.all` reads stored history.
        case .all: return 3650 * 24 * 60 * 60
        }
    }

    var chartTimeRange: ChartTimeRange {
        switch self {
        case .day: return .day
        case .week: return .week
        case .month: return .month
        case .threeMonths: return .threeMonths
        case .year: return .year
        case .all: return .all
        }
    }

    func startDate(from endDate: Date = Date()) -> Date {
        endDate.addingTimeInterval(-timeInterval)
    }
}

struct MenuChartDataPoint: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let price: Double
    let symbol: String

    init(id: UUID = UUID(), date: Date, price: Double, symbol: String) {
        self.id = id
        self.date = date
        self.price = price
        self.symbol = symbol
    }
}

/// Hourly bars are valid in the 24-hour view. Allow half an hour of drift,
/// but never interpolate across a missing session. Longer periods use coarser bars.
enum MenuChartContinuity {
    static let maximumDayGap: TimeInterval = 90 * 60

    static func runs<Element>(_ values: [Element], range: MenuChartTimeRange,
                              time: (Element) -> TimeInterval) -> [ArraySlice<Element>] {
        guard !values.isEmpty else { return [] }
        guard range == .day else { return [values[...]] }
        var start = 0
        var result: [ArraySlice<Element>] = []
        for index in values.indices.dropFirst() where time(values[index]) - time(values[index - 1]) > maximumDayGap {
            result.append(values[start..<index])
            start = index
        }
        result.append(values[start...])
        return result
    }

    static func nearest(_ points: [MenuChartDataPoint], to date: Date, range: MenuChartTimeRange) -> MenuChartDataPoint? {
        guard let index = ChartSeriesProcessing.nearestIndex(in: points.map(\.date), to: date) else { return nil }
        let point = points[index]
        let neighbor = date > point.date ? index + 1 : index - 1
        if range == .day, points.indices.contains(neighbor),
           abs(points[neighbor].date.timeIntervalSince(point.date)) > maximumDayGap,
           abs(date.timeIntervalSince(point.date)) > 5 * 60 { return nil }
        return point
    }
}

enum MenuChartDataBuilder {
    static let defaultMaxPoints = 1000
    private static let dayBucketSize: TimeInterval = 120

    static func prepareValuePoints(
        storedPoints: [ChartDataPoint],
        currentValue: Double,
        symbol: String,
        range: MenuChartTimeRange,
        now: Date = Date(),
        maxPoints: Int = defaultMaxPoints
    ) -> [MenuChartDataPoint] {
        prepareMenuPoints(
            storedPoints: storedPoints.map {
                MenuChartDataPoint(date: $0.date, price: $0.value, symbol: symbol)
            },
            endpoint: MenuChartDataPoint(date: now, price: currentValue, symbol: symbol),
            range: range,
            maxPoints: maxPoints
        )
    }

    static func preparePricePoints(
        storedPoints: [MenuChartDataPoint],
        currentPrice: Double,
        symbol: String,
        range: MenuChartTimeRange,
        now: Date = Date(),
        maxPoints: Int = defaultMaxPoints
    ) -> [MenuChartDataPoint] {
        prepareMenuPoints(
            storedPoints: storedPoints,
            endpoint: MenuChartDataPoint(date: now, price: currentPrice, symbol: symbol),
            range: range,
            maxPoints: maxPoints
        )
    }

    private static func prepareMenuPoints(
        storedPoints: [MenuChartDataPoint],
        endpoint: MenuChartDataPoint,
        range: MenuChartTimeRange,
        maxPoints: Int
    ) -> [MenuChartDataPoint] {
        let now = endpoint.date
        let startDate = range.startDate(from: now)
        var points = storedPoints
            .filter { $0.date >= startDate && $0.date <= now && $0.price.isFinite && $0.price > 0 }
            .sorted { $0.date < $1.date }

        if range == .day {
            points = latestPointPerBucket(points, bucketSize: dayBucketSize)
        }

        appendCurrentEndpoint(endpoint, to: &points, range: range, startDate: startDate)

        guard points.count >= 2 else {
            return []
        }

        return downsample(points, maxPoints: maxPoints)
    }

    private static func appendCurrentEndpoint(
        _ endpoint: MenuChartDataPoint,
        to points: inout [MenuChartDataPoint],
        range: MenuChartTimeRange,
        startDate: Date
    ) {
        guard endpoint.price.isFinite, endpoint.price > 0 else {
            return
        }

        let now = endpoint.date
        let symbol = endpoint.symbol
        if points.isEmpty {
            points = [
                MenuChartDataPoint(date: startDate, price: endpoint.price, symbol: symbol),
                endpoint
            ]
            return
        }

        if let last = points.last {
            if range == .day,
               bucketIndex(for: last.date, bucketSize: dayBucketSize) == bucketIndex(for: now, bucketSize: dayBucketSize) {
                points[points.count - 1] = endpoint
            } else if abs(last.date.timeIntervalSince(now)) < 1 {
                points[points.count - 1] = endpoint
            } else {
                points.append(endpoint)
            }
        }

        if points.count == 1 {
            points.insert(
                MenuChartDataPoint(date: startDate, price: points[0].price, symbol: symbol),
                at: 0
            )
        }
    }

    private static func latestPointPerBucket(
        _ points: [MenuChartDataPoint],
        bucketSize: TimeInterval
    ) -> [MenuChartDataPoint] {
        guard bucketSize > 0, !points.isEmpty else {
            return points
        }

        var latestByBucket: [Int: MenuChartDataPoint] = [:]
        for point in points {
            let bucket = bucketIndex(for: point.date, bucketSize: bucketSize)
            if let existing = latestByBucket[bucket], existing.date > point.date {
                continue
            }
            latestByBucket[bucket] = point
        }

        return latestByBucket
            .keys
            .sorted()
            .compactMap { latestByBucket[$0] }
    }

    static func downsample(
        _ points: [MenuChartDataPoint],
        maxPoints: Int
    ) -> [MenuChartDataPoint] {
        guard maxPoints > 1, points.count > maxPoints else {
            return points
        }

        // Each bucket keeps its lowest and highest point, so a spike or dip is
        // never thinned away; picking every nth point lost them.
        let lastIndex = points.count - 1
        guard maxPoints >= 4 else { return [points[0], points[lastIndex]] }
        let bucketCount = max(1, (maxPoints - 2) / 2)
        let interior = lastIndex - 1
        let bucketSize = max(1, Int((Double(interior) / Double(bucketCount)).rounded(.up)))

        var sampled: [MenuChartDataPoint] = [points[0]]
        sampled.reserveCapacity(maxPoints)
        var start = 1
        while start < lastIndex {
            let end = min(start + bucketSize, lastIndex)
            var low = start
            var high = start
            for index in start..<end {
                if points[index].price < points[low].price { low = index }
                if points[index].price > points[high].price { high = index }
            }
            sampled.append(points[min(low, high)])
            if low != high { sampled.append(points[max(low, high)]) }
            start = end
        }
        sampled.append(points[lastIndex])
        return sampled
    }

    private static func bucketIndex(for date: Date, bucketSize: TimeInterval) -> Int {
        Int(floor(date.timeIntervalSince1970 / bucketSize))
    }
}

/// Aligns a comparison series with the primary one so both start at 0% on the same instant.
enum MenuChartSeriesAlignment {
    /// Percent change of `series` relative to its value at the start of `window`.
    ///
    /// Points outside the window are dropped. The baseline is the last price at or before the
    /// window start (a benchmark that began earlier is rebased to where it stood when the primary
    /// series began); a series that only starts inside the window is rebased to its first point.
    /// Expects `series` in ascending date order.
    static func percentSeries(
        _ series: [MenuChartDataPoint],
        window: ClosedRange<Date>
    ) -> [(time: TimeInterval, value: Double)] {
        let inside = series.filter { window.contains($0.date) && $0.price.isFinite }
        let before = series.last { $0.date <= window.lowerBound && $0.price.isFinite }
        guard let baselinePoint = before ?? inside.first else { return [] }
        let baseline = baselinePoint.price
        guard baseline != 0 else { return [] }

        var result: [(time: TimeInterval, value: Double)] = []
        if let before, inside.first.map({ $0.date > window.lowerBound }) ?? true {
            result.append((window.lowerBound.timeIntervalSince1970, (before.price / baseline) - 1.0))
        }
        result.append(contentsOf: inside.map { ($0.date.timeIntervalSince1970, ($0.price / baseline) - 1.0) })
        return result
    }
}

enum MenuPopoverFormatter {
    static func currency(_ value: Double?, currency: String, includeSign: Bool = false) -> String {
        HoldingsCurrencyFormatter.compactAmount(value, currency: currency, includeSign: includeSign)
    }

    static func currencyExact(_ value: Double?, currency: String, includeSign: Bool = false) -> String {
        guard let value, value.isFinite else { return "-" }
        return includeSign
            ? HoldingsCurrencyFormatter.signedAmount(value, currency: currency)
            : HoldingsCurrencyFormatter.amount(value, currency: currency)
    }

    /// Signed percentage in the user's locale; `value` is already in percent (1.5 means 1.5%).
    static func percent(_ value: Double?, locale: Locale = .current) -> String {
        guard let value, value.isFinite else { return "" }
        return (value / 100).formatted(
            .percent.precision(.fractionLength(2)).sign(strategy: .always()).locale(locale)
        )
    }

    /// Displays fractional share quantities without rounding them away.
    static func units(_ value: Double, locale: Locale = .current) -> String {
        guard value.isFinite else { return "-" }
        return unitsFormatter(locale: locale, usesGrouping: true).string(from: NSNumber(value: value)) ?? "-"
    }

    /// Editable representation: locale decimal separator, no grouping.
    static func editableUnits(_ value: Double, locale: Locale = .current) -> String {
        guard value.isFinite else { return "" }
        return unitsFormatter(locale: locale, usesGrouping: false).string(from: NSNumber(value: value)) ?? ""
    }

    /// Parses user-entered units in the given locale, also accepting a plain
    /// `.` decimal. Returns nil for empty, nonfinite or non-positive input.
    static func parseUnits(_ text: String, locale: Locale = .current) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = unitsFormatter(locale: locale, usesGrouping: true)
        formatter.isLenient = true
        let parsed = formatter.number(from: trimmed)?.doubleValue ?? Double(trimmed)
        guard let parsed, parsed.isFinite, parsed > 0 else { return nil }
        return parsed
    }

    private static func unitsFormatter(locale: Locale, usesGrouping: Bool) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = usesGrouping
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        return formatter
    }

    /// Hover label for a chart point, in the user's locale.
    static func date(_ date: Date, range: MenuChartTimeRange) -> String {
        switch range {
        case .day: date.formatted(date: .omitted, time: .shortened)
        case .week, .month: date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        case .threeMonths, .year, .all: date.formatted(.dateTime.day().month(.abbreviated).year())
        }
    }

    /// "Updated 14:05" for today, otherwise with the date, in the user's locale.
    static func updatedText(from timestamps: [Int?], now: Date = Date()) -> String {
        guard let date = StockbarRelativeTime.latest(timestamps) else { return "Not updated yet" }
        if Calendar.current.isDate(date, inSameDayAs: now) {
            return "Updated \(date.formatted(date: .omitted, time: .shortened))"
        }
        return "Updated \(date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))"
    }
}

struct MenuPopoverStatBox: View {
    let label: String
    let value: String
    var subValue: String?
    var valueColor: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .stockbarRollingDigits()

            if let subValue, !subValue.isEmpty {
                Text(subValue)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueColor == .primary ? Color.secondary : valueColor.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .menuPopoverTile()
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// Rounded tile used for the popover statistics grid.
    func menuPopoverTile() -> some View {
        frame(maxWidth: .infinity, minHeight: 50, alignment: .topLeading)
            .padding(10)
            .stockbarSurface(.inset, cornerRadius: 10)
    }
}

struct MenuPopoverFooter: View {
    let updatedText: String
    let onRefresh: () -> Void
    var onOpenApp: (() -> Void)?
    let onPreferences: () -> Void
    let onQuit: () -> Void
    @State private var refreshCount = 0
    @Environment(\.stockbarPopoverText) private var textStyle

    var body: some View {
        HStack(spacing: 2) {
            Button {
                refreshCount += 1
                onRefresh()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                        .accessibilityHidden(true)
                        .symbolEffect(.rotate, value: refreshCount)
                    Text(updatedText)
                        .lineLimit(1)
                }
            }
            .buttonStyle(MenuPopoverFooterButtonStyle())
            .help("Refresh now")
            .accessibilityLabel("\(updatedText). Refresh now")

            Spacer(minLength: 8)

            if let onOpenApp {
                iconButton("macwindow", help: "Open Stockbar", action: onOpenApp)
            }
            iconButton("gearshape", help: "Settings", action: onPreferences)
            iconButton("power", help: "Quit Stockbar", action: onQuit)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(textStyle.secondary)
    }

    private func iconButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 16, height: 16)
        }
        .buttonStyle(MenuPopoverFooterButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Borderless footer button that highlights on hover and press.
private struct MenuPopoverFooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.stockbarPopoverText) private var textStyle

        var body: some View {
            configuration.label
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .foregroundStyle(isHovered ? .primary : textStyle.secondary)
                .stockbarRow(isHovered: isHovered || configuration.isPressed, cornerRadius: 6)
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(StockbarMotion.quick) { isHovered = hovering }
                }
        }
    }
}

struct MenuPopoverTimeRangePicker: View {
    @Binding var selectedRange: MenuChartTimeRange
    /// The portfolio's shortest period runs from the previous close; a stock's
    /// runs over the last 24 hours, so it is not called "Today".
    var dayLabel = "Today"
    let onSelect: (MenuChartTimeRange) -> Void

    var body: some View {
        Picker("Chart period", selection: Binding(
            get: { selectedRange },
            set: { range in
                selectedRange = range
                onSelect(range)
            }
        )) {
            ForEach(MenuChartTimeRange.menuRanges, id: \.self) { range in
                Text(range == .day ? dayLabel : range.description).tag(range)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
    }
}

/// Legend under a chart that compares a series with a benchmark.
struct MenuPopoverChartLegend: View {
    let primaryLabel: String
    let primaryColor: Color
    let comparisonLabel: String

    var body: some View {
        HStack(spacing: 14) {
            item(label: primaryLabel) {
                Capsule().fill(primaryColor).frame(width: 12, height: 3)
            }
            item(label: comparisonLabel) {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 1))
                    path.addLine(to: CGPoint(x: 12, y: 1))
                }
                .stroke(Color.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                .frame(width: 12, height: 2)
            }
            Spacer()
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func item<Swatch: View>(label: String, @ViewBuilder swatch: () -> Swatch) -> some View {
        HStack(spacing: 5) {
            swatch()
            Text(label)
        }
    }
}

struct MenuPopoverLineChart: View {
    let points: [MenuChartDataPoint]
    var range: MenuChartTimeRange
    var comparisonPoints: [MenuChartDataPoint] = []
    var isLoading: Bool = false
    /// Replays the draw-in animation when it changes (e.g. a new period loads).
    var revealTrigger: String = ""
    var emptyTitle = "No history yet"
    var emptyMessage = "Stockbar stores prices while it runs."
    /// A dotted level drawn across the chart, such as yesterday's close; nil for none.
    var referencePrice: Double?
    var referenceLabel = ""
    /// The line's colour; nil for `color(for:)`.
    var lineColor: Color?

    @Binding var hoveredPoint: MenuChartDataPoint?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if points.count >= 2 {
                    chartCanvas
                        .chartReveal(trigger: revealTrigger)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                // Writing the binding re-renders the popover; only do it for a new point.
                                let nearest = nearestPoint(toX: location.x, width: geometry.size.width)
                                if nearest?.id != hoveredPoint?.id { hoveredPoint = nearest }
                            case .ended:
                                if hoveredPoint != nil { hoveredPoint = nil }
                            }
                        }
                } else if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 5) {
                        Image(systemName: "chart.xyaxis.line")
                            .accessibilityHidden(true)
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                        Text(emptyTitle)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(emptyMessage)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// Snaps to the observation closest in time to the pointer, so uneven
    /// sampling (gaps overnight or at weekends) doesn't skew the cursor.
    private func nearestPoint(toX x: CGFloat, width: CGFloat) -> MenuChartDataPoint? {
        guard let first = points.first?.date.timeIntervalSince1970,
              let last = points.last?.date.timeIntervalSince1970,
              width > 0 else { return nil }
        let fraction = Double(max(0, min(1, x / width)))
        let target = first + (last - first) * fraction
        return MenuChartContinuity.nearest(points, to: Date(timeIntervalSince1970: target), range: range)
    }

    private var chartCanvas: some View {
        Canvas { context, size in
            guard points.count >= 2,
                  let minDate = points.first?.date.timeIntervalSince1970,
                  let maxDate = points.last?.date.timeIntervalSince1970 else {
                return
            }

            let dateRange = maxDate - minDate
            let safeDateRange = dateRange == 0 ? 1.0 : dateRange

            // Both series are clipped to the primary series' window and rebased to the value at its start.
            let window = (points.first?.date ?? .distantPast)...(points.last?.date ?? .distantFuture)
            let primarySeries = MenuChartSeriesAlignment.percentSeries(points, window: window)
            let comparisonSeries = MenuChartSeriesAlignment.percentSeries(comparisonPoints, window: window)
            // The reference level in the same rebased units, so it shares the scale.
            let referenceValue = referencePrice.flatMap { reference -> Double? in
                guard let base = points.first?.price, base > 0, reference.isFinite, reference > 0 else { return nil }
                return reference / base - 1.0
            }
            let combinedValues = (primarySeries.map { $0.value } + comparisonSeries.map { $0.value }
                                  + (referenceValue.map { [$0] } ?? [])).filter(\.isFinite)
            let lowestValue = combinedValues.min() ?? 0
            let highestValue = combinedValues.max() ?? 0
            // A day that barely moved is drawn nearly flat: the scale never
            // covers less than half a percent, or a 0.01% wobble filled the chart.
            let minimumSpan = 0.005
            let span = highestValue - lowestValue
            let padding = max(0, (minimumSpan - span) / 2)
            let minValue = lowestValue - padding
            let range = max(span, minimumSpan)
            let bottomInset = size.height * 0.06
            let topInset = size.height * 0.1
            let usableHeight = max(size.height - topInset - bottomInset, 1)

            func normalize(_ series: [(time: TimeInterval, value: Double)]) -> [CGPoint] {
                series.map { item in
                    let normalizedX = (item.time - minDate) / safeDateRange
                    let normalizedY = (item.value - minValue) / range
                    return CGPoint(
                        x: normalizedX * size.width,
                        y: size.height - bottomInset - (normalizedY * usableHeight)
                    )
                }
            }

            let primaryPoints = normalize(primarySeries)
            let comparisonPathPoints = normalize(comparisonSeries)

            let comparisonRuns = MenuChartContinuity.runs(comparisonSeries, range: self.range, time: { $0.time })
                .map { Array(comparisonPathPoints[$0.indices]) }
            for run in comparisonRuns {
                guard let comparisonPath = smoothedPath(run) else { continue }
                context.stroke(
                    comparisonPath,
                    with: .color(Color.primary.opacity(0.3)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [3, 3])
                )
            }

            let referenceY = referenceValue.map { size.height - bottomInset - (($0 - minValue) / range) * usableHeight }
            if let referenceY {
                var referencePath = Path()
                referencePath.move(to: CGPoint(x: 0, y: referenceY))
                referencePath.addLine(to: CGPoint(x: size.width, y: referenceY))
                context.stroke(referencePath, with: .color(Color.primary.opacity(0.35)),
                               style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            }

            let primaryRuns = MenuChartContinuity.runs(primarySeries, range: self.range, time: { $0.time })
                .map { Array(primaryPoints[$0.indices]) }
            for run in primaryRuns {
                drawRun(run, context: context, height: size.height)
            }

            // The label goes on top of the lines, in a place they leave clear.
            if let referenceY, !referenceLabel.isEmpty {
                let label = context.resolve(
                    Text(referenceLabel).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                )
                let frame = Self.referenceLabelFrame(
                    labelSize: label.measure(in: size),
                    lineY: referenceY,
                    in: size,
                    avoiding: primaryRuns + comparisonRuns
                )
                context.draw(label, in: frame)
            }

            drawHoverState(context: context, primaryPoints: primaryPoints, size: size)
        }
    }

    private func drawRun(_ run: [CGPoint], context: GraphicsContext, height: CGFloat) {
        guard let first = run.first, let last = run.last else { return }
        guard run.count > 1, let path = smoothedPath(run) else {
            let dot = CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4)
            context.fill(Path(ellipseIn: dot), with: .color(chartColor))
            return
        }
        var fill = path
        fill.addLine(to: CGPoint(x: last.x, y: height))
        fill.addLine(to: CGPoint(x: first.x, y: height))
        fill.closeSubpath()
        context.fill(fill, with: .linearGradient(
            Gradient(colors: [chartColor.opacity(0.3), chartColor.opacity(0)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: height)
        ))
        context.stroke(path, with: .color(chartColor),
                       style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }

    var chartColor: Color {
        lineColor ?? Self.color(for: points)
    }

    /// Green when the series ended higher than it started, red when lower.
    static func color(for points: [MenuChartDataPoint]) -> Color {
        guard let first = points.first?.price,
              let last = points.last?.price,
              first.isFinite, last.isFinite, last != first else {
            return .accentColor
        }
        return last > first ? .green : .red
    }

    /// Catmull-Rom spline through the points: smooth without the ripples
    /// that flat-tangent curves add to dense series.
    private func smoothedPath(_ points: [CGPoint]) -> Path? {
        guard let first = points.first else { return nil }
        var path = Path()
        path.move(to: first)
        guard points.count > 2 else {
            points.dropFirst().forEach { path.addLine(to: $0) }
            return path
        }

        for index in 1..<points.count {
            let controls = Self.curveControls(points, endingAt: index)
            path.addCurve(to: points[index], control1: controls.first, control2: controls.second)
        }

        return path
    }

    /// Where the reference line's label goes: just above or below the line,
    /// at its right-hand end or else its left, in the first of those places
    /// the chart's lines leave clear. Above comes first when the line sits low
    /// in the chart, below when it sits high. When no place is clear, the one
    /// the fewest pieces of line cross. The label always stays inside the chart.
    static func referenceLabelFrame(labelSize: CGSize, lineY: CGFloat, in size: CGSize,
                                    avoiding lines: [[CGPoint]]) -> CGRect {
        let gap: CGFloat = 3
        let edge: CGFloat = 2
        let width = min(labelSize.width, max(size.width - 2 * edge, 0))
        let height = labelSize.height
        func clampedY(_ y: CGFloat) -> CGFloat { min(max(y, 0), max(size.height - height, 0)) }
        let aboveY = lineY - gap - height
        let belowY = lineY + gap
        let fits = { (y: CGFloat) in y >= 0 && y + height <= size.height }
        let preferAbove = lineY > size.height * 0.3
        var rows = preferAbove ? [aboveY, belowY] : [belowY, aboveY]
        rows = rows.filter(fits)
        if rows.isEmpty { rows = [clampedY(preferAbove ? aboveY : belowY)] }
        let columns = [size.width - edge - width, edge]
        let candidates = columns.flatMap { x in rows.map { CGRect(x: x, y: $0, width: width, height: height) } }

        // Each piece of curve lies inside the box around its ends and control
        // points; the box is widened by half the 2-point stroke and a point more.
        let pieces: [CGRect] = lines.flatMap { points -> [CGRect] in
            guard points.count >= 2 else { return [] }
            return (1..<points.count).map { index in
                let controls = curveControls(points, endingAt: index)
                let start = points[index - 1], end = points[index]
                let minX = min(start.x, controls.first.x, controls.second.x, end.x)
                let maxX = max(start.x, controls.first.x, controls.second.x, end.x)
                let minY = min(start.y, controls.first.y, controls.second.y, end.y)
                let maxY = max(start.y, controls.first.y, controls.second.y, end.y)
                return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                    .insetBy(dx: -2, dy: -2)
            }
        }
        func crossings(_ frame: CGRect) -> Int { pieces.filter { $0.intersects(frame) }.count }
        if let clear = candidates.first(where: { crossings($0) == 0 }) { return clear }
        return candidates.min { crossings($0) < crossings($1) } ?? candidates[0]
    }

    /// The control points of the curve from `points[index - 1]` to `points[index]`.
    ///
    /// The direction at each end comes from the points either side of it. Where
    /// the points are unevenly spaced in time (the night between two trading
    /// days), a far neighbour made that pull many times longer than the piece
    /// of curve it shapes, and the line doubled back on itself before the gap
    /// and after it. The pull is therefore shortened, keeping its direction,
    /// to reach no further than a third of the way across its own piece, which
    /// is what evenly spaced points give anyway. The line then always moves
    /// forward in time. Expects `points` in ascending x order.
    static func curveControls(_ points: [CGPoint], endingAt index: Int) -> (first: CGPoint, second: CGPoint) {
        let p0 = points[max(index - 2, 0)]
        let p1 = points[index - 1]
        let p2 = points[index]
        let p3 = points[min(index + 1, points.count - 1)]
        let reach = max(0, (p2.x - p1.x) / 3)

        func pull(from start: CGPoint, to end: CGPoint) -> CGVector {
            let dx = (end.x - start.x) / 6
            let dy = (end.y - start.y) / 6
            let scale = dx > reach ? reach / dx : 1
            return CGVector(dx: dx * scale, dy: dy * scale)
        }

        let leaving = pull(from: p0, to: p2)
        let arriving = pull(from: p1, to: p3)
        return (
            CGPoint(x: p1.x + leaving.dx, y: p1.y + leaving.dy),
            CGPoint(x: p2.x - arriving.dx, y: p2.y - arriving.dy)
        )
    }

    private func drawHoverState(context: GraphicsContext, primaryPoints: [CGPoint], size: CGSize) {
        guard let hoveredPoint,
              let index = points.firstIndex(where: { $0.id == hoveredPoint.id }),
              primaryPoints.indices.contains(index) else {
            return
        }

        let point = primaryPoints[index]
        var cursorPath = Path()
        cursorPath.move(to: CGPoint(x: point.x, y: 0))
        cursorPath.addLine(to: CGPoint(x: point.x, y: size.height))

        context.stroke(
            cursorPath,
            with: .color(Color.primary.opacity(0.25)),
            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
        )

        let halo = CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)
        context.fill(Path(ellipseIn: halo), with: .color(chartColor.opacity(0.2)))
        let dotRect = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
        context.fill(Path(ellipseIn: dotRect), with: .color(chartColor))
        context.stroke(Path(ellipseIn: dotRect), with: .color(.white), lineWidth: 1.5)
    }
}
