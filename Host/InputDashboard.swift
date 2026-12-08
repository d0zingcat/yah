import SwiftUI
import UIKit
import Combine

private enum InputDashboardPalette {
    static let background = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 21 / 255, green: 20 / 255, blue: 25 / 255, alpha: 1)
            : UIColor(red: 245 / 255, green: 245 / 255, blue: 248 / 255, alpha: 1)
    })
    static let card = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 38 / 255, green: 36 / 255, blue: 43 / 255, alpha: 1)
            : .white
    })
    static let accent = YahTheme.accent
    static let mutedAccent = YahTheme.mutedAccent
    static let accentBackground = YahTheme.accentBackground
    static let track = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 57 / 255, green: 55 / 255, blue: 62 / 255, alpha: 1)
            : UIColor(red: 233 / 255, green: 233 / 255, blue: 234 / 255, alpha: 1)
    })
    static let separator = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 71 / 255, green: 68 / 255, blue: 78 / 255, alpha: 1)
            : UIColor(red: 236 / 255, green: 236 / 255, blue: 236 / 255, alpha: 1)
    })
}

private enum InputDashboardRange: String, CaseIterable, Identifiable, Equatable {
    case day, week, month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: return L10n.text("日", "Day")
        case .week: return L10n.text("周", "Week")
        case .month: return L10n.text("月", "Month")
        }
    }
}

private func characterUnit(_ count: Int) -> String {
    L10n.text("字", count == 1 ? "character" : "characters")
}

@MainActor
private enum InputDashboardFormatters {
    private static var cachedCalendar: Calendar?
    private static var cachedCalendarTimeZoneID: String?
    private static var cachedMonthSymbols: [String] = []
    private static var cachedMonthSymbolsKey: String?
    private static var dateFormatters: [String: DateFormatter] = [:]
    private static var intervalFormatters: [String: DateIntervalFormatter] = [:]
    private static var numberFormatters: [String: NumberFormatter] = [:]

    static func gregorianCalendar() -> Calendar {
        let tz = TimeZone.current
        if let cached = cachedCalendar, cachedCalendarTimeZoneID == tz.identifier {
            return cached
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        cachedCalendar = calendar
        cachedCalendarTimeZoneID = tz.identifier
        return calendar
    }

    static func shortMonthSymbols(locale: Locale) -> [String] {
        let key = "\(locale.identifier)|\(TimeZone.current.identifier)"
        if cachedMonthSymbolsKey == key {
            return cachedMonthSymbols
        }
        var calendar = gregorianCalendar()
        calendar.locale = locale
        let symbols = calendar.shortMonthSymbols
        cachedMonthSymbols = symbols
        cachedMonthSymbolsKey = key
        return symbols
    }

    static func dateFormatter(template: String, locale: Locale) -> DateFormatter {
        let tz = TimeZone.current
        let key = "\(template)|\(locale.identifier)|\(tz.identifier)"
        if let existing = dateFormatters[key] {
            return existing
        }
        let formatter = DateFormatter()
        formatter.calendar = gregorianCalendar()
        formatter.timeZone = tz
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        dateFormatters[key] = formatter
        return formatter
    }

    static func dateIntervalFormatter(template: String, locale: Locale) -> DateIntervalFormatter {
        let tz = TimeZone.current
        let key = "\(template)|\(locale.identifier)|\(tz.identifier)"
        if let existing = intervalFormatters[key] {
            return existing
        }
        let formatter = DateIntervalFormatter()
        formatter.calendar = gregorianCalendar()
        formatter.timeZone = tz
        formatter.locale = locale
        formatter.dateTemplate = template
        intervalFormatters[key] = formatter
        return formatter
    }

    static func formatNumber(_ value: Int, locale: Locale) -> String {
        let key = locale.identifier
        let formatter: NumberFormatter
        if let existing = numberFormatters[key] {
            formatter = existing
        } else {
            let created = NumberFormatter()
            created.numberStyle = .decimal
            created.locale = locale
            numberFormatters[key] = created
            formatter = created
        }
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

private struct HairlineSeparator: View {
    var leadingPadding: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(InputDashboardPalette.separator)
            .frame(height: 1 / max(displayScale, 1))
            .padding(.leading, leadingPadding)
    }
}

private extension View {
    func dashboardCard(padding: CGFloat? = nil, cornerRadius: CGFloat = 24) -> some View {
        self
            .padding(padding ?? 0)
            .background(InputDashboardPalette.card, in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

private struct InputDashboardBucket: Identifiable {
    let start: Int
    let end: Int
    let label: String

    var id: Int { start }
}

struct InputDashboardView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    let keyboardActivated: Bool

    @State private var snapshot = InputStatisticsSnapshot.empty
    @State private var loadError: Error?
    @State private var range: InputDashboardRange = .day
    @State private var anchorDay = InputStatisticsStore.dayKey()
    @State private var followsToday = true
    @State private var selectedBucket: Int?
    @State private var showLevel = false
    @State private var showDatePicker = false

    private var buckets: [InputDashboardBucket] {
        Self.buckets(range: range, anchorDay: anchorDay, locale: locale)
    }

    private var chartValues: [Int] {
        buckets.map { bucket in
            snapshot.days.values.reduce(0) { total, day in
                total + ((day.key >= bucket.start && day.key <= bucket.end) ? day.total : 0)
            }
        }
    }

    private var selectedIndex: Int {
        if let selectedBucket, let index = buckets.firstIndex(where: { $0.start == selectedBucket }) {
            return index
        }
        return buckets.count - 1
    }

    private var selectedValue: Int {
        chartValues.indices.contains(selectedIndex) ? chartValues[selectedIndex] : 0
    }

    private var selectedBucketData: InputStatisticsDay {
        guard buckets.indices.contains(selectedIndex) else {
            return InputStatisticsDay(key: anchorDay, typed: 0, voice: 0)
        }
        let bucket = buckets[selectedIndex]
        return snapshot.days.values.reduce(
            into: InputStatisticsDay(key: bucket.start, typed: 0, voice: 0)
        ) { result, day in
            guard day.key >= bucket.start && day.key <= bucket.end else { return }
            result = InputStatisticsDay(
                key: bucket.start,
                typed: result.typed + day.typed,
                voice: result.voice + day.voice
            )
        }
    }

    var body: some View {
        let level = InputStatisticsStore.level(for: snapshot.total)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("YaH")
                        .font(.system(.largeTitle, design: .default).weight(.bold))
                        .foregroundStyle(.primary)
                        .padding(.top, 8)

                    keyboardStatus

                    HStack {
                        Text(L10n.text("我的输入", "My typing"))
                            .font(.system(.subheadline, design: .default).weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            showLevel = true
                        } label: {
                            HStack(spacing: 5) {
                                Text(L10n.text("等级 \(level)", "Level \(level)"))
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .font(.system(.subheadline, design: .default).weight(.semibold))
                            .foregroundStyle(InputDashboardPalette.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(InputDashboardPalette.accentBackground, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                        .accessibilityLabel(L10n.text("输入等级 \(level)", "Input level \(level)"))
                    }
                    .padding(.top, -4)
                    .padding(.bottom, -14)

                    statisticsCard

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(L10n.text("写作频率", "Writing activity"))
                                .font(.system(.subheadline, design: .default).weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        InputHeatmapCard(snapshot: snapshot, onSelectDay: selectHeatmapDay)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .background(InputDashboardPalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle(L10n.text("输入统计", "Input statistics"))
            .navigationDestination(isPresented: $showLevel) {
                InputLevelView(snapshot: snapshot)
            }
            .sheet(isPresented: $showDatePicker) {
                datePicker
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .onAppear(perform: reload)
            .onChange(of: scenePhase) { phase in
                if phase == .active { reload() }
            }
            .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                reload()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                reload()
            }
            .onChange(of: range) { _ in
                selectedBucket = nil
            }
        }
    }

    private var keyboardStatus: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(keyboardActivated ? Color.green.opacity(0.12) : InputDashboardPalette.accentBackground)
                    .frame(width: 40, height: 40)
                Image(systemName: keyboardActivated ? "checkmark" : "keyboard")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(keyboardActivated ? Color.green : InputDashboardPalette.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(keyboardActivated
                     ? L10n.text("YaH 键盘已启用", "YaH Keyboard Enabled")
                     : L10n.text("尚未检测到 YaH 键盘", "YaH Keyboard Not Detected"))
                    .font(.system(.headline, design: .default).weight(.semibold))
                    .foregroundStyle(.primary)
                Text(keyboardActivated
                     ? L10n.text("可以开始记录你的输入", "YaH is ready to track your input")
                     : L10n.text("请先在系统键盘设置中启用", "Enable YaH in your keyboard settings"))
                    .font(.system(.subheadline))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .dashboardCard(padding: 18)
    }

    private var statisticsCard: some View {
        let todayCount = snapshot.day(for: InputStatisticsStore.dayKey()).total
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("累计输入", "Total Input"))
                        .font(.system(.caption))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(snapshot.total.formatted(.number.locale(locale)))
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                        Text(characterUnit(snapshot.total))
                            .font(.system(.subheadline))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(L10n.text("今日", "Today"))
                        .font(.system(.caption))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(todayCount.formatted(.number.locale(locale)))
                            .font(.system(.title3, design: .default).weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                        Text(characterUnit(todayCount))
                            .font(.system(.footnote))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Picker(L10n.text("统计范围", "Statistics Range"), selection: $range) {
                ForEach(InputDashboardRange.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .frame(height: 32)
            .padding(.top, 18)
            .accessibilityLabel(L10n.text("日、周、月统计范围", "Daily, weekly, or monthly statistics"))

            HStack {
                Button {
                    showDatePicker = true
                } label: {
                    Label(L10n.text("选择日期", "Choose Date"), systemImage: "calendar")
                        .font(.system(.caption, design: .default).weight(.medium))
                        .foregroundStyle(InputDashboardPalette.accent)
                }
                .buttonStyle(.plain)
                Spacer()
                if let loadError {
                    Text(L10n.text("统计暂不可用：\(loadError.localizedDescription)",
                                   "Statistics unavailable. \(loadError.localizedDescription)"))
                        .font(.system(.caption2))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                } else if !snapshot.sharedStorageAvailable {
                    Text(L10n.text("请开启键盘完全访问以同步统计", "Allow Full Access for YaH to sync statistics"))
                        .font(.system(.caption2))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            .padding(.top, 9)

            barChart
                .padding(.top, 8)

            HairlineSeparator()
                .padding(.top, 16)

            HStack(spacing: 8) {
                Text(bucketDescription)
                    .font(.system(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                metric(title: L10n.text("手打", "Typed"), value: selectedBucketData.typed)
                metric(title: L10n.text("语音", "Voice"), value: selectedBucketData.voice)
                metric(title: L10n.text("合计", "Total"), value: selectedValue)
            }
            .padding(.top, 13)

            Text(snapshot.sharedStorageAvailable
                 ? L10n.text("本机仅保存每日字数", "YaH stores only daily character counts on this device")
                 : L10n.text(
                    "共享不可用；键盘输入可能暂存于键盘本机。请开启完全访问后同步。本机仅保存每日字数。",
                    "YaH can store daily character counts in the keyboard. Allow Full Access to sync them with the app."
                 ))
                .font(.system(.footnote))
                .foregroundStyle(.tertiary)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .dashboardCard(padding: 18)
    }

    private var barChart: some View {
        VStack(spacing: 12) {
            HStack(alignment: .bottom, spacing: 12) {
                ForEach(Array(buckets.enumerated()), id: \.offset) { index, bucket in
                    let value = chartValues.indices.contains(index) ? chartValues[index] : 0
                    Button {
                        selectedBucket = bucket.start
                    } label: {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            if value == 0 {
                                Rectangle()
                                    .fill(index == selectedIndex ? InputDashboardPalette.accent : InputDashboardPalette.mutedAccent)
                                    .frame(height: 1)
                            } else {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(index == selectedIndex ? InputDashboardPalette.accent : InputDashboardPalette.mutedAccent)
                                    .frame(height: max(2, 80 * CGFloat(value) / CGFloat(max(chartValues.max() ?? 0, 1))))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 80)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accessibilityDescription(for: bucket, total: value))
                }
            }
            HStack(spacing: 12) {
                ForEach(buckets) { bucket in
                    Text(bucket.label)
                        .font(.system(.caption))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
    }

    private var datePicker: some View {
        let today = InputStatisticsStore.dayKey()
        let first = min(snapshot.days.keys.min() ?? today, today)
        return NavigationStack {
            DatePicker(
                L10n.text("日期", "Date"),
                selection: Binding(
                    get: { InputStatisticsStore.date(forDayKey: min(anchorDay, today)) ?? Date() },
                    set: { date in
                        anchorDay = InputStatisticsStore.dayKey(for: date)
                        followsToday = anchorDay == today
                        selectedBucket = nil
                    }
                ),
                in: (InputStatisticsStore.date(forDayKey: first) ?? Date())...(InputStatisticsStore.date(forDayKey: today) ?? Date()),
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .padding(.horizontal)
            .navigationTitle(L10n.text("选择日期", "Choose Date"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("完成", "Done")) { showDatePicker = false }
                }
            }
        }
    }

    private var bucketDescription: String {
        guard buckets.indices.contains(selectedIndex) else { return "—" }
        return Self.description(for: buckets[selectedIndex], range: range, locale: locale)
    }

    private func metric(title: String, value: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(.caption))
                .foregroundStyle(.secondary)
            Text(value.formatted(.number.locale(locale)))
                .font(.system(.headline, design: .default).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(minWidth: 38, alignment: .leading)
    }

    private func reload() {
        let today = InputStatisticsStore.dayKey()
        if anchorDay > today || (followsToday && anchorDay != today) {
            anchorDay = today
            followsToday = true
            selectedBucket = nil
        }
        loadError = nil
        InputStatisticsStore.load { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let value):
                    snapshot = value
                    loadError = nil
                case .failure(let error):
                    loadError = error
                }
            }
        }
    }

    private func selectHeatmapDay(_ dayKey: Int) {
        let today = InputStatisticsStore.dayKey()
        anchorDay = dayKey
        followsToday = dayKey == today
        if range == .day {
            selectedBucket = dayKey
        } else {
            range = .day
            // `.onChange(of: range)` clears `selectedBucket`; re-apply after it runs.
            DispatchQueue.main.async {
                selectedBucket = dayKey
            }
        }
    }

    private func valueFor(_ bucket: InputDashboardBucket, voice: Bool) -> Int {
        snapshot.days.values.reduce(0) { value, day in
            guard day.key >= bucket.start && day.key <= bucket.end else { return value }
            return value + (voice ? day.voice : day.typed)
        }
    }

    private func accessibilityDescription(for bucket: InputDashboardBucket, total: Int) -> String {
        let date = Self.description(for: bucket, range: range, locale: locale)
        let voice = valueFor(bucket, voice: true)
        let typed = valueFor(bucket, voice: false)
        return L10n.text(
            "\(date)，语音 \(voice) 字，手打 \(typed) 字，合计 \(total) 字",
            "\(date), voice \(voice) \(characterUnit(voice)), typed \(typed) \(characterUnit(typed)), total \(total) \(characterUnit(total))"
        )
    }

    private static func buckets(range: InputDashboardRange, anchorDay: Int, locale: Locale) -> [InputDashboardBucket] {
        let calendar = InputDashboardFormatters.gregorianCalendar()
        guard let date = InputStatisticsStore.date(forDayKey: anchorDay, calendar: calendar) else { return [] }

        let starts: [Date]
        switch range {
        case .day:
            starts = (-6...0).compactMap { calendar.date(byAdding: .day, value: $0, to: calendar.startOfDay(for: date)) }
        case .week:
            let current = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
            starts = (-6...0).compactMap { calendar.date(byAdding: .weekOfYear, value: $0, to: current) }
        case .month:
            let current = calendar.dateInterval(of: .month, for: date)?.start ?? calendar.startOfDay(for: date)
            starts = (-6...0).compactMap { calendar.date(byAdding: .month, value: $0, to: current) }
        }

        let monthFormatter = range == .month ? InputDashboardFormatters.dateFormatter(template: "MMM", locale: locale) : nil
        return starts.map { start in
            let startKey = InputStatisticsStore.dayKey(for: start, calendar: calendar)
            let endDate: Date
            switch range {
            case .day: endDate = start
            case .week: endDate = calendar.date(byAdding: .day, value: 6, to: start) ?? start
            case .month:
                let nextMonth = calendar.date(byAdding: .month, value: 1, to: start) ?? start
                endDate = calendar.date(byAdding: .day, value: -1, to: nextMonth) ?? start
            }
            let parts = calendar.dateComponents([.month, .day], from: start)
            let label = range == .day ? "\(parts.day ?? 0)" : range == .week
                ? "\(parts.month ?? 0).\(parts.day ?? 0)"
                : monthFormatter?.string(from: start) ?? ""
            return InputDashboardBucket(start: startKey, end: InputStatisticsStore.dayKey(for: endDate, calendar: calendar), label: label)
        }
    }

    private static func description(for bucket: InputDashboardBucket, range: InputDashboardRange, locale: Locale) -> String {
        let calendar = InputDashboardFormatters.gregorianCalendar()
        guard let start = InputStatisticsStore.date(forDayKey: bucket.start, calendar: calendar),
              let end = InputStatisticsStore.date(forDayKey: bucket.end, calendar: calendar) else { return "—" }
        switch range {
        case .day:
            return InputDashboardFormatters.dateFormatter(template: "yMMMd", locale: locale).string(from: start)
        case .week:
            return InputDashboardFormatters.dateIntervalFormatter(template: "yMMMd", locale: locale).string(from: start, to: end)
        case .month:
            return InputDashboardFormatters.dateFormatter(template: "yMMM", locale: locale).string(from: start)
        }
    }
}

private struct InputHeatmapCard: View {
    let snapshot: InputStatisticsSnapshot
    let onSelectDay: (Int) -> Void

    @Environment(\.locale) private var locale
    @State private var selectedDay: Int?
    @State private var layout: HeatmapLayout = .make(
        width: min(UIScreen.main.bounds.width, 620) - 40 - 36
    )
    @State private var cache = HeatmapCache()

    private static let targetCell: CGFloat = 16
    private static let spacing: CGFloat = 4
    private static let weekdayWidth: CGFloat = 16
    private static let monthRowHeight: CGFloat = 15

    private struct HeatmapLayout: Equatable {
        let weeks: Int
        let cell: CGFloat

        static func make(width w: CGFloat) -> HeatmapLayout {
            let raw = Int(floor((w - InputHeatmapCard.weekdayWidth + InputHeatmapCard.spacing) / (InputHeatmapCard.targetCell + InputHeatmapCard.spacing)))
            let weeks = max(8, min(53, raw))
            let rawCell = (w - InputHeatmapCard.weekdayWidth - InputHeatmapCard.spacing * CGFloat(weeks)) / CGFloat(weeks)
            let cell = floor(rawCell * 2) / 2
            return HeatmapLayout(weeks: weeks, cell: cell)
        }
    }

    @MainActor
    private final class HeatmapCache {
        private var key: (days: [Int: InputStatisticsDay], today: Int, weeks: Int, timeZoneID: String)?
        private var cachedHeatmap: InputStatisticsHeatmap?
        private var dateTextCache: [Int: String] = [:]
        private var dateTextLocaleKey: String?

        func heatmap(for snapshot: InputStatisticsSnapshot, today: Int, weeks: Int, calendar: Calendar) -> InputStatisticsHeatmap {
            let tzID = calendar.timeZone.identifier
            if let key, let cachedHeatmap,
               key.today == today, key.weeks == weeks, key.timeZoneID == tzID, key.days == snapshot.days {
                return cachedHeatmap
            }
            let computed = InputStatisticsHeatmap(days: snapshot.days, endingOn: today, weeks: weeks, calendar: calendar)
            key = (snapshot.days, today, weeks, tzID)
            cachedHeatmap = computed
            return computed
        }

        func cellDateText(for dayKey: Int, calendar: Calendar, locale: Locale) -> String {
            let cacheKey = "\(locale.identifier)|\(calendar.timeZone.identifier)"
            if dateTextLocaleKey != cacheKey {
                dateTextCache.removeAll(keepingCapacity: true)
                dateTextLocaleKey = cacheKey
            }
            if let existing = dateTextCache[dayKey] {
                return existing
            }
            let date = InputStatisticsStore.date(forDayKey: dayKey, calendar: calendar)
            let formatted = date.map { InputDashboardFormatters.dateFormatter(template: "MMMMd", locale: locale).string(from: $0) } ?? "—"
            dateTextCache[dayKey] = formatted
            return formatted
        }
    }

    private var gridHeight: CGFloat {
        Self.monthRowHeight + 6 + 7 * layout.cell + 6 * Self.spacing
    }

    private static func color(for intensity: Int) -> Color {
        switch intensity {
        case 1: return InputDashboardPalette.accent.opacity(0.28)
        case 2: return InputDashboardPalette.accent.opacity(0.5)
        case 3: return InputDashboardPalette.accent.opacity(0.75)
        case 4: return InputDashboardPalette.accent
        default: return InputDashboardPalette.track
        }
    }

    private var today: Int { InputStatisticsStore.dayKey() }

    var body: some View {
        let calendar = InputDashboardFormatters.gregorianCalendar()
        let heatmap = cache.heatmap(for: snapshot, today: today, weeks: layout.weeks, calendar: calendar)
        let weeks = InputDashboardFormatters.formatNumber(layout.weeks, locale: locale)
        let days = InputDashboardFormatters.formatNumber(heatmap.activeDays, locale: locale)
        let longest = InputDashboardFormatters.formatNumber(heatmap.longestStreak, locale: locale)
        let current = InputDashboardFormatters.formatNumber(heatmap.currentStreak, locale: locale)
        let weeksLabel = L10n.text("近 \(weeks) 周", "Last \(weeks) weeks")
        let daysLabel = L10n.text("\(days) 天有输入", heatmap.activeDays == 1 ? "\(days) active day" : "\(days) active days")
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(weeksLabel)
                    .font(.system(.caption))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(daysLabel)
                    .font(.system(.caption))
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geometry in
                VStack(alignment: .leading, spacing: 6) {
                    monthLabelsRow(heatmap: heatmap)
                    heatmapGrid(heatmap: heatmap, calendar: calendar)
                }
                .onAppear {
                    updateLayout(for: geometry.size.width)
                }
                .onChange(of: geometry.size.width) { width in
                    updateLayout(for: width)
                }
            }
            .frame(height: gridHeight)

            if let selectedDay {
                selectedDayLine(dayKey: selectedDay, calendar: calendar)
            }

            HStack {
                Text(L10n.text("最长连续 \(longest) 天 · 当前连续 \(current) 天",
                               "Streaks in days · Longest \(longest) · Current \(current)"))
                    .font(.system(.caption2))
                    .foregroundStyle(.secondary)
                Spacer()
                legendRow
            }
        }
        .dashboardCard(padding: 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("写作频率，\(weeksLabel)，\(daysLabel)", "Writing activity, \(weeksLabel), \(daysLabel)"))
        .accessibilityIdentifier("writing-heatmap")
    }

    private func updateLayout(for width: CGFloat) {
        let next = HeatmapLayout.make(width: width)
        if next != layout { layout = next }
    }

    private func monthLabelsRow(heatmap: InputStatisticsHeatmap) -> some View {
        let monthNames = InputDashboardFormatters.shortMonthSymbols(locale: locale)
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(heatmap.monthLabels, id: \.column) { label in
                Text(monthNames[label.month - 1])
                    .font(.system(.caption2))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .offset(x: Self.weekdayWidth + Self.spacing + CGFloat(label.column) * (layout.cell + Self.spacing))
            }
        }
        .frame(height: Self.monthRowHeight)
        .clipped()
    }

    private func heatmapGrid(heatmap: InputStatisticsHeatmap, calendar: Calendar) -> some View {
        HStack(alignment: .top, spacing: Self.spacing) {
            VStack(spacing: Self.spacing) {
                ForEach(0..<7, id: \.self) { row in
                    if row == 0 {
                        weekdayText(L10n.text("一", "Mo"), label: L10n.text("星期一", "Monday"))
                    } else if row == 2 {
                        weekdayText(L10n.text("三", "We"), label: L10n.text("星期三", "Wednesday"))
                    } else if row == 4 {
                        weekdayText(L10n.text("五", "Fr"), label: L10n.text("星期五", "Friday"))
                    } else {
                        Color.clear
                            .frame(width: Self.weekdayWidth, height: layout.cell)
                    }
                }
            }
            ForEach(0..<heatmap.columns.count, id: \.self) { column in
                VStack(spacing: Self.spacing) {
                    ForEach(0..<7, id: \.self) { row in
                        cellView(heatmap.columns[column][row], calendar: calendar)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func weekdayText(_ text: String, label: String) -> some View {
        Text(text)
            .font(.system(.caption2))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(width: Self.weekdayWidth, height: layout.cell)
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private func cellView(_ cell: InputStatisticsHeatmap.Cell?, calendar: Calendar) -> some View {
        if let cell {
            let isToday = cell.dayKey == today
            let isSelected = cell.dayKey == selectedDay
            let dateText = cache.cellDateText(for: cell.dayKey, calendar: calendar, locale: locale)
            let count = characterCount(cell.total)
            Button {
                selectedDay = cell.dayKey
                onSelectDay(cell.dayKey)
            } label: {
                RoundedRectangle(cornerRadius: layout.cell * 0.22)
                    .fill(Self.color(for: cell.intensity))
                    .frame(width: layout.cell, height: layout.cell)
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: layout.cell * 0.22)
                                .stroke(.primary, lineWidth: 2)
                        } else if isToday {
                            RoundedRectangle(cornerRadius: layout.cell * 0.22)
                                .stroke(.primary.opacity(0.35), lineWidth: 1)
                        }
                    }
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .accessibilityLabel(L10n.text("\(dateText)，\(count)", "\(dateText), \(count)"))
        } else {
            Color.clear
                .frame(width: layout.cell, height: layout.cell)
        }
    }

    private func selectedDayLine(dayKey: Int, calendar: Calendar) -> some View {
        let date = InputStatisticsStore.date(forDayKey: dayKey, calendar: calendar)
        let dateText = date.map { InputDashboardFormatters.dateFormatter(template: "yMMMd", locale: locale).string(from: $0) } ?? "—"
        let total = snapshot.days[dayKey]?.total ?? 0
        let detail = total > 0 ? characterCount(total) : L10n.text("无输入", "No input")
        return Text("\(dateText) · \(detail)")
            .font(.system(.caption))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func characterCount(_ total: Int) -> String {
        "\(InputDashboardFormatters.formatNumber(total, locale: locale)) \(characterUnit(total))"
    }

    private var legendRow: some View {
        HStack(spacing: 3) {
            Text(L10n.text("少", "Less"))
                .font(.system(.caption2))
                .foregroundStyle(.tertiary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.6)
                    .fill(Self.color(for: level))
                    .frame(width: 12, height: 12)
            }
            Text(L10n.text("多", "More"))
                .font(.system(.caption2))
                .foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.text("图例：少到多", "Legend, less to more"))
    }
}

struct InputLevelView: View {
    let snapshot: InputStatisticsSnapshot
    @Environment(\.locale) private var locale
    @State private var expandedRanges: Set<Int> = []

    private var level: Int { InputStatisticsStore.level(for: snapshot.total) }
    private var currentThreshold: Int { InputStatisticsStore.threshold(for: level) }
    private var nextThreshold: Int { InputStatisticsStore.threshold(for: level + 1) }
    private var progress: Double {
        guard nextThreshold > currentThreshold else { return 0 }
        return min(1, max(0, Double(snapshot.total - currentThreshold) / Double(nextThreshold - currentThreshold)))
    }
    private var maxLevel: Int { ((level - 1) / 10 + 2) * 10 }

    var body: some View {
        let progressLabel = progress.formatted(.percent.precision(.fractionLength(1)).locale(locale))
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 18) {
                    Text(L10n.text("等级 \(level)", "Level \(level)"))
                        .font(.system(.largeTitle, design: .default).weight(.bold))
                        .foregroundStyle(.primary)

                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(InputDashboardPalette.track)
                            Capsule().fill(InputDashboardPalette.accent)
                                .frame(width: geometry.size.width * progress)
                        }
                    }
                    .frame(height: 4)
                    .accessibilityLabel(L10n.text("本级进度 \(progressLabel)", "Level progress \(progressLabel)"))

                    HStack {
                        Text(L10n.text("本级进度", "Level Progress"))
                        Spacer()
                        Text(progressLabel)
                            .monospacedDigit()
                    }
                    .font(.system(.subheadline))
                    .foregroundStyle(.secondary)

                    HairlineSeparator()

                    metricRow(L10n.text("累计输入", "Total Input"), value: snapshot.total)
                    HairlineSeparator()
                    metricRow(L10n.text("距下一级", "To Next Level"), value: max(0, nextThreshold - snapshot.total))
                }
                .dashboardCard(padding: 20, cornerRadius: 26)

                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle(L10n.text("输入构成", "Input Breakdown"))
                    VStack(spacing: 0) {
                        metricRow(L10n.text("累计手打", "Typed"), value: snapshot.typed, minHeight: 54)
                        HairlineSeparator()
                        metricRow(L10n.text("累计语音", "Voice"), value: snapshot.voice, minHeight: 54)
                    }
                    .padding(.horizontal, 18)
                    .dashboardCard()
                }

                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle(L10n.text("全部等级", "All Levels"))
                    VStack(spacing: 0) {
                        ForEach(Array(stride(from: 1, through: maxLevel, by: 10)), id: \.self) { lower in
                            levelRangeRow(lower: lower, upper: lower + 9)
                            if expandedRanges.contains(lower) {
                                ForEach(lower...(lower + 9), id: \.self) { item in
                                    levelRow(item)
                                }
                            }
                            if lower + 9 < maxLevel {
                                HairlineSeparator(leadingPadding: 58)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .dashboardCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .background(InputDashboardPalette.background.ignoresSafeArea())
        .navigationTitle(L10n.text("输入等级", "Input Level"))
        .navigationBarTitleDisplayMode(.large)
        .onAppear {
            let currentRange = ((level - 1) / 10) * 10 + 1
            expandedRanges.insert(currentRange)
        }
    }

    private func metricRow(_ title: String, value: Int, minHeight: CGFloat = 34) -> some View {
        HStack {
            Text(title).foregroundStyle(.primary)
            Spacer()
            Text("\(value.formatted(.number.locale(locale))) \(characterUnit(value))")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.system(.body))
        .frame(minHeight: minHeight)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(.headline, design: .default).weight(.semibold))
            .foregroundStyle(.primary)
    }

    private func levelRangeRow(lower: Int, upper: Int) -> some View {
        let reached = min(upper, level) - lower + 1
        let capped = max(0, reached)
        let completed = snapshot.total >= InputStatisticsStore.threshold(for: upper + 1)
        let expanded = expandedRanges.contains(lower)
        let formattedLower = InputStatisticsStore.threshold(for: lower).formatted(.number.locale(locale))
        let formattedUpper = InputStatisticsStore.threshold(for: upper + 1).formatted(.number.locale(locale))
        let expansionLabel = expanded ? L10n.text("收起", "Collapse") : L10n.text("展开", "Expand")
        return Button {
            if expanded { expandedRanges.remove(lower) }
            else { expandedRanges.insert(lower) }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().stroke(completed ? InputDashboardPalette.accent : InputDashboardPalette.track, lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: completed ? 1 : CGFloat(capped) / 10)
                        .stroke(InputDashboardPalette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    if completed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(InputDashboardPalette.accent)
                    }
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("等级 \(lower)–\(upper)", "Levels \(lower)–\(upper)"))
                        .font(.system(.body, design: .default).weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(L10n.text("\(formattedLower)–\(formattedUpper) 字", "\(formattedLower)–\(formattedUpper) characters"))
                        .font(.system(.footnote))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(completed ? L10n.text("已完成", "Completed") : "\(capped)/10")
                    .font(.system(.subheadline, design: .default).weight(.medium))
                    .foregroundStyle(completed ? .secondary : InputDashboardPalette.accent)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text(
            "等级 \(lower) 到 \(upper)，\(capped) 级已达成，\(expansionLabel)",
            "Levels \(lower) to \(upper), \(capped) of 10 reached, \(expansionLabel)"
        ))
    }

    private func levelRow(_ item: Int) -> some View {
        let isCurrent = item == level
        let threshold = InputStatisticsStore.threshold(for: item)
        let reached = snapshot.total >= threshold
        let formattedThreshold = threshold.formatted(.number.locale(locale))
        return HStack(spacing: 10) {
            Image(systemName: reached ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(reached ? InputDashboardPalette.accent : Color.secondary.opacity(0.45))
                .frame(width: 26)
            Text(L10n.text("等级 \(item)", "Level \(item)"))
                .font(.system(.body, design: .default).weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? InputDashboardPalette.accent : .primary)
            if isCurrent {
                Text(L10n.text("当前", "Current"))
                    .font(.system(.caption, design: .default).weight(.semibold))
                    .foregroundStyle(InputDashboardPalette.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(InputDashboardPalette.accentBackground, in: Capsule())
            }
            Spacer(minLength: 4)
            Text(L10n.text("累计 \(formattedThreshold) 字", "\(formattedThreshold) \(characterUnit(threshold)) total"))
                .font(.system(.footnote))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.leading, 36)
        .frame(minHeight: 52)
        .overlay(alignment: .bottom) {
            HairlineSeparator(leadingPadding: 62)
        }
        .accessibilityElement(children: .combine)
    }
}
