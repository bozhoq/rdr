import Charts
import SwiftUI

private enum RideDimension: String, CaseIterable {
    case kit = "Комплект", spot = "Спот", wind = "Ветер", kite = "Кайт", board = "Доска", month = "Месяц"

    var filterTitle: String {
        switch self {
        case .spot: return "Споты"
        case .kit: return "Кайт-комплекты"
        case .wind: return "Сила ветра"
        case .kite: return "Кайты"
        case .board: return "Доски"
        case .month: return "Месяцы"
        }
    }

    var allTitle: String {
        switch self {
        case .spot: return "Все споты"
        case .kit: return "Все комплекты"
        case .wind: return "Любая сила ветра"
        case .kite: return "Все кайты"
        case .board: return "Все доски"
        case .month: return "Все месяцы"
        }
    }

    func key(_ ride: RiderPublicRide) -> String? {
        func clean(_ text: String?) -> String? {
            guard let text, !text.isEmpty else { return nil }
            return text
        }
        switch self {
        case .spot: return clean(ride.spot)
        case .kite: return clean(ride.kite)
        case .board: return clean(ride.board)
        case .kit:
            guard let kite = clean(ride.kite), let board = clean(ride.board) else { return nil }
            return kite + " / " + board
        case .wind:
            return ride.windMS.flatMap(RideWindBand.init)?.title
        case .month:
            let c = Calendar.current.dateComponents([.year, .month], from: ride.date)
            return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
        }
    }
}

private enum RideMeasure: String, CaseIterable {
    case hours = "Часы на воде", count = "Каталки", jumps = "Прыжки", mean = "Средняя высота", best = "Топ высота", hang = "Топ зависание", distance = "Топ дистанция"

    var unit: String {
        switch self {
        case .hours: return "ч"
        case .mean, .best, .distance: return "м"
        case .hang: return "с"
        case .count, .jumps: return ""
        }
    }

    func value(in rides: [RiderPublicRide]) -> Double? {
        switch self {
        case .hours: return rides.reduce(0) { $0 + $1.seconds } / 3600
        case .count: return Double(rides.count)
        case .jumps: return Double(rides.reduce(0) { $0 + $1.jumps })
        case .mean: return RiderJumpHeightSummary(rides)?.average
        case .best: return rides.compactMap(\.height).filter { $0.isFinite && $0 > 0 }.max()
        case .hang: return rides.compactMap(\.airtime).max()
        case .distance: return rides.compactMap(\.distance).max()
        }
    }

    func display(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + (unit.isEmpty ? "" : " " + unit)
    }
}


private struct RideWindBand: Hashable, Comparable {
    let low: Int

    init?(_ wind: Double) {
        guard wind.isFinite, (0...150).contains(wind) else { return nil }
        low = Int(wind) / 2 * 2
    }

    var title: String { "\(low)–\(low + 2) м/с" }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.low < rhs.low }
}

private struct RideFilter: Equatable {
    var period = Period.all
    var values: [RideDimension: String] = [:]

    enum Period: String, CaseIterable, Identifiable {
        case all = "Всё время", month = "30 дней", quarter = "90 дней", year = "12 месяцев"
        var id: Self { self }
        var days: Int? {
            switch self { case .all: return nil; case .month: return 30; case .quarter: return 90; case .year: return 365 }
        }
    }

    var count: Int { values.count + (period == .all ? 0 : 1) }

    func withDefaultSpot(_ spot: String?) -> Self {
        guard values[.spot] == nil, let spot else { return self }
        var result = self
        result.values[.spot] = spot
        return result
    }

    func apply(to rides: [RiderPublicRide], excluding axis: RideDimension? = nil, at date: Date = Date()) -> [RiderPublicRide] {
        let cutoff = period.days.flatMap { Calendar.current.date(byAdding: .day, value: -$0, to: date) }
        return rides.filter { ride in
            (cutoff.map { ride.date >= $0 } ?? true) &&
                values.allSatisfy { $0.key == axis || $0.key.key(ride) == $0.value }
        }
    }
}

struct RiderPersonalAnalytics: View {
    @ObservedObject var recorder: SessionRecorder
    var profileUsername: String = ""
    @AppStorage("rider.username") private var localUsername = ""
    @AppStorage("rider.analytics.showExample") private var showingExample = true
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 128
    @State private var allRides: [RiderPublicRide] = []

    private var offersExample: Bool {
        guard let account = Bundle.main.object(forInfoDictionaryKey: "RiderAnalyticsExampleUsername") as? String,
              !account.isEmpty else { return false }
        return [profileUsername, localUsername].contains {
            RiderSearch.query($0).caseInsensitiveCompare(account) == .orderedSame
        }
    }

    private var usingExample: Bool { offersExample && showingExample }

    var body: some View {
        let rides = usingExample ? Self.exampleRides : allRides
        ScrollView {
            VStack(spacing: 14) {
                if offersExample {
                    Picker("Данные статистики", selection: $showingExample) {
                        Text("Мои каталки").tag(false)
                        Text("Пример").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                if rides.isEmpty {
                    ContentUnavailableView("Нет каталок", systemImage: "chart.bar",
                                           description: Text("Статистика появится после завершённой каталки."))
                } else {
                    RiderStatisticsFeed(rides: rides, includesPersonalCards: true) { card, pin in
                        overview(card, rides: rides, pin: pin)
                    }
                }
            }
            .padding(14)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .tint(RiderTheme.accent)
        .navigationTitle("Личная статистика")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(recorder.$history) { allRides = RiderPublicRide.summaries(in: $0) }
    }

    private static let exampleRides = RiderStatisticsExample.rides()

    @ViewBuilder private func overview(_ card: RiderStatisticsCard, rides: [RiderPublicRide], pin: RiderAnalyticsPin) -> some View {
        let finished = Dictionary(recorder.history.filter { $0.status == .finished }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        switch card {
        case .water:
            AnalyticsCard(title: "Время на воде", icon: .timeOnWater,
                          help: "Время записи и высота замеренных прыжков за выбранный период.",
                          rides: rides, axes: [], pin: pin) { sample in
                let sessions = sample.compactMap { finished[$0.id] }
                let seconds = sample.reduce(0) { $0 + $1.seconds }
                let jumps = sample.reduce(0) { $0 + $1.jumps }
                let typical = medianHeight(in: sample, sessions: sessions)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 9)], spacing: 9) {
                    tile("Каталки", value: sample.count.formatted(), icon: "calendar")
                    tile("Время записи", value: durationText(seconds), icon: "clock")
                    tile("Прыжки с замером", value: jumps.formatted(), icon: "arrow.up.right")
                    tile("Медиана высоты", value: metric(typical, unit: "м"), icon: "chart.bar.xaxis")
                }
            }
        case .records:
            AnalyticsCard(title: "Личные рекорды", icon: .system("trophy"),
                          help: "Нажми на запись, чтобы открыть каталку, где получился этот результат.",
                          rides: rides, axes: [.spot, .kit], pin: pin) { sample in
                let sessions = sample.compactMap { finished[$0.id] }
                if sample.contains(where: { $0.height != nil || $0.airtime != nil || $0.distance != nil }) {
                    record("Высота", icon: "arrow.up", unit: "м", field: \.height, in: sample, sessions: sessions)
                    record("Зависание", icon: "stopwatch", unit: "с", field: \.airtime, in: sample, sessions: sessions)
                    record("Дистанция прыжка", icon: "ruler", unit: "м", field: \.distance, in: sample, sessions: sessions)
                } else {
                    Text("Рекорды появятся после первого замеренного прыжка.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        case .pace:
            AnalyticsCard(title: "Маршрут и темп", icon: .system("point.topleft.down.to.point.bottomright.curvepath"),
                          help: "Дистанция учитывает каталки с GPS-маршрутом. Темп рассчитан по времени записи.",
                          rides: rides, axes: [.spot], pin: pin) { sample in
                pace(sample, sessions: sample.compactMap { finished[$0.id] })
            }
        default:
            EmptyView()
        }
    }

    private func medianHeight(in rides: [RiderPublicRide], sessions: [SessionSummary]) -> Double? {
        let heights = usingExample
            ? rides.flatMap { ride in ride.height.map { RiderStatisticsExample.heights(peak: $0, count: ride.jumps) } ?? [] }
            : sessions.flatMap { RiderPublicRide.measuredJumps(in: $0).compactMap(\.heightMeters) }
        return rideMedian(heights)
    }

    @ViewBuilder private func pace(_ rides: [RiderPublicRide], sessions: [SessionSummary]) -> some View {
        let seconds = rides.reduce(0) { $0 + $1.seconds }
        let jumps = rides.reduce(0) { $0 + $1.jumps }
        let distances = usingExample ? rides.enumerated().compactMap { index, ride in
            guard index % 8 != 2 else { return nil }
            return ride.seconds * (2.1 + Double((index * 3) % 19) * 0.14)
        } : sessions.compactMap { session -> Double? in
            let value = session.gpsMetrics.flatMap { $0.accepted >= 2 ? $0.distanceMeters : nil }
                ?? (session.gpsMetrics == nil && session.locationCount >= 2 ? session.distanceMeters : nil)
            return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        LabeledContent("Путь по GPS", value: metric(distances.isEmpty ? nil : distances.reduce(0, +) / 1_000, unit: "км"))
        if !distances.isEmpty {
            Text("Маршрут записан в \(distances.count) из \(rides.count) каталок.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Divider()
        LabeledContent("Прыжков за час записи",
                       value: (Double(jumps) * 3600 / seconds).formatted(.number.precision(.fractionLength(0...1))))
        LabeledContent("Средняя длительность", value: durationText(seconds / Double(rides.count)))
    }

    private func tile(_ label: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: icon).foregroundStyle(RiderTheme.accent).accessibilityHidden(true)
            Text(value).font(.title3.weight(.bold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
        .padding(10)
        .background(RiderTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func record(_ title: String, icon: String, unit: String, field: KeyPath<RiderPublicRide, Double?>,
                                     in rides: [RiderPublicRide], sessions: [SessionSummary]) -> some View {
        let results = rides.compactMap { ride in ride[keyPath: field].map { (ride, $0) } }
        if let (ride, result) = results.max(by: { $0.1 < $1.1 }) {
            if let session = sessions.first(where: { $0.id == ride.id }) {
                NavigationLink {
                    SessionDetail(recorder: recorder, originalSession: session)
                } label: {
                    recordRow(title, icon: icon, unit: unit, ride: ride, result: result, opensSession: true)
                }
                .buttonStyle(.plain)
            } else if usingExample {
                recordRow(title, icon: icon, unit: unit, ride: ride, result: result, opensSession: false)
            }
        }
    }

    private func recordRow(_ title: String, icon: String, unit: String, ride: RiderPublicRide,
                           result: Double, opensSession: Bool) -> some View {
        HStack {
            Image(systemName: icon).foregroundStyle(RiderTheme.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text([ride.spot, ride.date.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(metric(result, unit: unit)).font(.subheadline.weight(.bold)).monospacedDigit()
            if opensSession { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary) }
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }

}

private func rideMedian(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

private struct RiderMonthlyHeight: View {
    let rides: [RiderPublicRide]

    private struct Month: Identifiable {
        let id: Date
        let height: Double
    }

    var body: some View {
        let calendar = Calendar.current
        let byMonth = Dictionary(grouping: rides) { calendar.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
        let points = byMonth.compactMap { month, sample in
            RiderJumpHeightSummary(sample).map { Month(id: month, height: $0.average) }
        }.sorted { $0.id < $1.id }
        let recent = Array(points.suffix(12))
        if recent.isEmpty {
            Text("Пока нет замеров высоты за этот период.").font(.subheadline).foregroundStyle(.secondary)
        } else {
            Chart(recent) { month in
                BarMark(x: .value("Месяц", month.id, unit: .month), y: .value("Средняя высота", month.height))
                    .foregroundStyle(RiderTheme.accent.gradient)
                    .cornerRadius(4)
                    .accessibilityLabel(month.id.formatted(.dateTime.month(.wide).year()))
                    .accessibilityValue(metric(month.height, unit: "м"))
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.month(.abbreviated))
                }
            }
            .chartYAxisLabel("м")
            .frame(height: 154)
        }
    }
}

struct RiderAnalytics: View {
    let title: String
    let rides: [RiderPublicRide]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if rides.isEmpty {
                    ContentUnavailableView("Нет каталок", systemImage: "chart.bar",
                        description: Text("Закончи каталку, чтобы здесь появилась статистика."))
                } else {
                    RiderStatisticsFeed(rides: rides, includesPersonalCards: false) { _, pin in
                        AnalyticsCard(title: "Время на воде", icon: .timeOnWater,
                                      help: "Время записи и прыжки с замером за выбранный период.",
                                      rides: rides, axes: [], pin: pin) { sample in
                            summary(sample)
                        }
                    }
                }
            }.padding(12)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    private func summary(_ sample: [RiderPublicRide]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(sample.count.formatted()) каталок · \(durationText(sample.reduce(0) { $0 + $1.seconds })) на воде")
                .font(.subheadline).monospacedDigit()
            Text("\(sample.reduce(0) { $0 + $1.jumps }.formatted()) прыжков с замером высоты")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private enum RiderStatisticsCard: String, CaseIterable {
    case windHeight, kitTime, kitSpotTime, water, records, pace, monthlyHeight, spotTime, spotWind, comparison

    var personalOnly: Bool { self == .records || self == .pace }
}

private struct RiderAnalyticsPin {
    let position: Int?
    let toggle: () -> Void
}

private struct RiderStatisticsFeed<Overview: View>: View {
    let rides: [RiderPublicRide]
    let includesPersonalCards: Bool
    @ViewBuilder let overview: (RiderStatisticsCard, RiderAnalyticsPin) -> Overview

    @AppStorage("rider.accountID") private var accountID = ""
    @AppStorage("rider.analytics.pinnedCards") private var savedPins = Data()
    @State private var spotOrder = RiderKitSpotOrder.mostTime

    private var accountPins: [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: savedPins)) ?? [:]
    }

    var body: some View {
        let available = RiderStatisticsCard.allCases.filter { includesPersonalCards || !$0.personalOnly }
        let pinned = accountPins[accountID, default: []].compactMap(RiderStatisticsCard.init(rawValue:))
            .filter(available.contains)
        let ordered = pinned + available.filter { !pinned.contains($0) }

        VStack(spacing: 0) {
            if !pinned.isEmpty {
                Text("Закреплённое").font(.subheadline.weight(.semibold))
                    .foregroundStyle(RiderTheme.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RiderTheme.accent.opacity(0.10),
                                in: UnevenRoundedRectangle(topLeadingRadius: 16, topTrailingRadius: 16))
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(ordered, id: \.self) { item in
                let position = pinned.firstIndex(of: item).map { $0 + 1 }
                let isLastPinned = position == pinned.count
                card(item, pin: RiderAnalyticsPin(position: position, toggle: { togglePin(item) }))
                    .padding(.horizontal, position == nil ? 0 : 8)
                    .padding(.bottom, position == nil ? 0 : 8)
                    .background {
                        if position != nil {
                            UnevenRoundedRectangle(bottomLeadingRadius: isLastPinned ? 16 : 0,
                                                   bottomTrailingRadius: isLastPinned ? 16 : 0)
                                .fill(RiderTheme.accent.opacity(0.10))
                        }
                    }
                    .padding(.bottom, (position == nil || isLastPinned) && item != ordered.last ? 12 : 0)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: pinned)
    }

    private func togglePin(_ item: RiderStatisticsCard) {
        var saved = accountPins
        var order = saved[accountID, default: []]
        if let index = order.firstIndex(of: item.rawValue) {
            order.remove(at: index)
        } else {
            order.append(item.rawValue)
        }
        saved[accountID] = order
        if let data = try? JSONEncoder().encode(saved) { savedPins = data }
    }

    @ViewBuilder private func card(_ item: RiderStatisticsCard, pin: RiderAnalyticsPin) -> some View {
        switch item {
        case .windHeight:
            AnalyticsCard(title: "Высота при разном ветре", icon: .rocket("wind"),
                          help: "Средняя по всем замеренным прыжкам. Диапазон показывает, как менялась средняя высота от каталки к каталке.",
                          rides: rides, axes: [.spot, .kit], pin: pin) { RideWindComparison(rides: $0) }
        case .kitTime:
            AnalyticsCard(title: "Накат на комплектах", icon: .kiteAndBoard,
                          help: "Сумма времени записи по каждому комплекту за выбранный период.",
                          rides: rides, axes: [.wind], pin: pin) {
                RideBars(rides: $0, by: .kit, measure: .hours, shares: true)
            }
        case .kitSpotTime:
            AnalyticsCard(title: "Накат на комплектах по спотам", icon: .kiteAndSpot,
                          help: "Порядок спотов определяется суммарным временем на всех комплектах на каждом споте.",
                          rides: rides, axes: [.spot], pin: pin, spotOrder: $spotOrder) {
                KitSpotTimeRows(rides: $0, order: spotOrder)
            }
        case .water, .records, .pace:
            overview(item, pin)
        case .monthlyHeight:
            AnalyticsCard(title: "Средняя высота по месяцам", icon: .rocket("calendar"),
                          help: "Последние 12 месяцев с замерами в выбранном периоде.",
                          rides: rides, axes: [.spot, .kit], pin: pin) { RiderMonthlyHeight(rides: $0) }
        case .spotTime:
            AnalyticsCard(title: "Накат по спотам", icon: .spotTime,
                          help: "Сумма времени записи на каждом споте за выбранный период.",
                          rides: rides, axes: [.wind], pin: pin) { RideBars(rides: $0, by: .spot, measure: .hours, shares: true) }
        case .comparison:
            AnalyticsCard(title: "Своё сравнение", icon: .system("slider.horizontal.3"),
                          help: "Выбери, что сравнивать и по какому показателю. Число под полоской показывает размер выборки.",
                          rides: rides, axes: [.spot, .kit, .kite, .board, .wind], pin: pin, collapsible: true) {
                RideComparisonControls(rides: $0, defaultAxis: .board, defaultMeasure: .mean)
            }
        case .spotWind:
            let observations = rides.filter { RideDimension.spot.key($0) != nil && SpotForecast.windSector($0.windDirection) != nil }
            let defaultSpot = observations.max { $0.startedAt < $1.startedAt }.flatMap(RideDimension.spot.key)
            AnalyticsCard(title: "Направление ветра на споте", icon: .spotWind,
                          help: "Доля каталок с каждым направлением при выбранной силе ветра. Название показывает, откуда дул ветер, стрелка — куда. Данные взяты из записанных каталок.",
                          rides: observations, axes: [.spot, .wind], pin: pin, showsPeriod: false, defaultSpot: defaultSpot,
                          emptyMessage: observations.isEmpty ? "Пока нет каталок с указанными спотом и направлением ветра." : nil) {
                RiderSpotWindFrequency(rides: $0)
            }
        }
    }
}

private struct KitSpotTimeRows: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let rides: [RiderPublicRide]
    let order: RiderKitSpotOrder
    @State private var expanded = false

    var body: some View {
        let results = RiderKitSpotUsage.summarize(rides, order: order)
        if results.isEmpty {
            Text("Нужны каталки с указанными комплектом и спотом.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            if !textSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    Text("Комплект").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Спот и время").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            ForEach(expanded ? results : Array(results.prefix(6))) { row in
                let layout = textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                layout {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.id.kite).font(.subheadline.weight(.semibold))
                        Text(row.id.board).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.id.spot).font(.caption).foregroundStyle(.secondary)
                        Text(durationText(row.seconds)).font(.subheadline.weight(.bold)).monospacedDigit()
                        Text("\(row.count.formatted()) каталок").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(RiderTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .combine)
            }
            if results.count > 6 {
                Button(expanded ? "Свернуть" : "Показать все · \(results.count)") { expanded.toggle() }
                    .font(.subheadline)
            }
        }
    }
}

private enum RiderAnalyticsIcon {
    case system(String)
    case rocket(String)
    case kiteAndBoard, kiteAndSpot, timeOnWater, spotTime, spotWind

    @ViewBuilder var image: some View {
        if case let .system(name) = self {
            Image(systemName: name).foregroundStyle(RiderTheme.accent).accessibilityHidden(true)
        } else {
            HStack(spacing: 3) {
                switch self {
                case let .rocket(symbol):
                    RiderJumpRecordIcon()
                    plus
                    glyph(symbol)
                case .kiteAndBoard:
                    equipment(.kite)
                    plus
                    equipment(.board)
                case .kiteAndSpot:
                    equipment(.kite)
                    plus
                    spot
                case .timeOnWater:
                    glyph("clock")
                    plus
                    glyph("water.waves")
                case .spotTime:
                    spot
                    plus
                    glyph("clock")
                case .spotWind:
                    spot
                    plus
                    glyph("wind")
                    plus
                    glyph("arrow.up.right")
                case .system:
                    EmptyView()
                }
            }
            .foregroundStyle(RiderTheme.accent)
            .accessibilityHidden(true)
        }
    }

    private var plus: some View { Image(systemName: "plus").font(.system(size: 9, weight: .bold)) }

    private var spot: some View {
        Image(uiImage: RiderSpotIcon.image).renderingMode(.template)
            .resizable().scaledToFit().frame(width: 20, height: 20)
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name).font(.subheadline.weight(.semibold))
    }

    private func equipment(_ kind: EquipmentGlyph.Kind) -> some View {
        EquipmentGlyph(kind: kind).rendered().frame(width: 17, height: 19)
    }
}

private struct AnalyticsCard<Content: View>: View {
    let title: String
    let icon: RiderAnalyticsIcon
    let help: String
    let rides: [RiderPublicRide]
    let axes: [RideDimension]
    let pin: RiderAnalyticsPin
    var spotOrder: Binding<RiderKitSpotOrder>? = nil
    var showsPeriod = true
    var defaultSpot: String? = nil
    var collapsible = false
    var emptyMessage: String? = nil
    @ViewBuilder let content: ([RiderPublicRide]) -> Content
    @State private var filter = RideFilter()
    @State private var showingFilters = false
    @State private var showingHelp = false
    @State private var expanded = false

    private var changedOrder: Bool { spotOrder?.wrappedValue == .leastTime }

    var body: some View {
        let sample = filter.withDefaultSpot(defaultSpot).apply(to: rides)
        let count = filter.count + (changedOrder ? 1 : 0)
        let summary = filterSummary
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 7) {
                Label { Text(title) } icon: { icon.image }
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                filterButton(count)
                pinButton
            }
            if !summary.isEmpty {
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            if collapsible {
                DisclosureGroup("Параметры сравнения", isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 10) { cardContent(sample) }
                        .padding(.top, 8)
                }
                .font(.subheadline)
            } else {
                cardContent(sample)
            }
        }
        .lagoonCard()
        .onChange(of: pin.position != nil, initial: true) { _, pinned in
            if collapsible && pinned { expanded = true }
        }
        .sheet(isPresented: $showingFilters) {
            RiderAnalyticsFilters(heading: title, rides: rides, axes: axes, spotOrder: spotOrder,
                                 showsPeriod: showsPeriod, defaultSpot: defaultSpot, filter: $filter)
        }
    }

    private func filterButton(_ count: Int) -> some View {
        Button { showingFilters = true } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.subheadline.weight(.semibold))
                .frame(width: 44, height: 44)
                .foregroundStyle(RiderTheme.accent)
                .background(RiderTheme.accent.opacity(count > 0 ? 0.22 : 0.10),
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Фильтры, " + title)
        .accessibilityValue(count > 0 ? "Выбрано: " + count.formatted() : "По умолчанию")
    }

    private var pinButton: some View {
        let position = pin.position
        return Button(action: pin.toggle) {
            Image(systemName: position == nil ? "pin" : "pin.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(position == nil ? Color.secondary : .white)
                .frame(width: 44, height: 44)
                .background(position == nil ? RiderTheme.accent.opacity(0.08) : RiderTheme.action,
                            in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottomTrailing) {
                    if let position {
                        Text(position.formatted())
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(RiderTheme.action)
                            .padding(.horizontal, 3).frame(minWidth: 15, minHeight: 15)
                            .background(.white, in: Capsule())
                            .padding(3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((position == nil ? "Закрепить, " : "Открепить, ") + title)
        .accessibilityValue(position.map { "Номер " + $0.formatted() } ?? "")
        .accessibilityAddTraits(position == nil ? [] : .isSelected)
    }

    @ViewBuilder private func cardContent(_ sample: [RiderPublicRide]) -> some View {
        if sample.isEmpty {
            Text(emptyMessage ?? "По этим фильтрам нет каталок.").font(.subheadline).foregroundStyle(.secondary)
        } else {
            content(sample)
        }
        DisclosureGroup("Как читать", isExpanded: $showingHelp) {
            Text(help).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
        }
        .font(.caption)
    }

    private var filterSummary: String {
        let selected = filter.withDefaultSpot(defaultSpot)
        let period = selected.period == .all ? [] : [selected.period.rawValue]
        let order = changedOrder ? [RiderKitSpotOrder.leastTime.rawValue] : []
        return (period + axes.compactMap { selected.values[$0] } + order).joined(separator: " · ")
    }
}

private struct RiderAnalyticsFilters: View {
    @Environment(\.dismiss) private var dismiss
    let heading: String
    let rides: [RiderPublicRide]
    let axes: [RideDimension]
    let spotOrder: Binding<RiderKitSpotOrder>?
    let showsPeriod: Bool
    let defaultSpot: String?
    @Binding var filter: RideFilter
    @State private var path: [Field] = []
    private static let catalogue = StarterSpots.load()

    private enum Field: Hashable {
        case period, dimension(RideDimension), order
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section(heading) {
                    if showsPeriod {
                        NavigationLink(value: Field.period) {
                            LabeledContent("Время", value: filter.period.rawValue)
                        }
                    }
                    ForEach(axes, id: \.self) { axis in
                        NavigationLink(value: Field.dimension(axis)) {
                            let selected = filter.withDefaultSpot(defaultSpot).values[axis]
                            LabeledContent(axis.filterTitle, value: selected ?? axis.allTitle)
                        }
                    }
                    if let spotOrder, filter.values[.spot] == nil {
                        NavigationLink(value: Field.order) {
                            LabeledContent("Порядок спотов", value: spotOrder.wrappedValue.rawValue)
                        }
                    }
                }
                if filter.count > 0 || spotOrder?.wrappedValue == .leastTime {
                    Section {
                        Button("Сбросить фильтры", role: .destructive) {
                            filter = RideFilter()
                            spotOrder?.wrappedValue = .mostTime
                        }
                    }
                }
            }
            .navigationTitle("Фильтры")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .navigationDestination(for: Field.self) { field in
                switch field {
                case .period: periodChoices
                case let .dimension(axis): axisChoices(axis)
                case .order: if let spotOrder { orderChoices(spotOrder) }
                }
            }
        }
        .tint(RiderTheme.accent)
    }

    private var periodChoices: some View {
        List {
            ForEach(RideFilter.Period.allCases) { period in
                choice(period.rawValue, selected: period == filter.period) {
                    filter.period = period
                    back()
                }
            }
        }.navigationTitle("Время").navigationBarTitleDisplayMode(.inline)
    }

    private func orderChoices(_ order: Binding<RiderKitSpotOrder>) -> some View {
        List {
            Section {
                ForEach(RiderKitSpotOrder.allCases) { item in
                    choice(item.rawValue, selected: item == order.wrappedValue) {
                        order.wrappedValue = item
                        back()
                    }
                }
            } footer: {
                Text("Время всех комплектов на каждом споте за выбранный период.")
            }
        }.navigationTitle("Порядок спотов").navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func axisChoices(_ axis: RideDimension) -> some View {
        let selected = filter.withDefaultSpot(defaultSpot)
        let options = axis == .spot && defaultSpot != nil ? rides : selected.apply(to: rides, excluding: axis)
        let values = Set(options.compactMap { axis.key($0) }).union(selected.values[axis].map { [$0] } ?? [])
        if axis == .spot {
            spotChoices(values)
        } else {
            List {
                choice(axis.allTitle, selected: filter.values[axis] == nil) { set(nil, on: axis) }
                if values.isEmpty { Text("Для этих фильтров нет вариантов.").foregroundStyle(.secondary) }
                ForEach(values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { value in
                    choice(value, selected: filter.values[axis] == value) { set(value, on: axis) }
                }
            }.navigationTitle(axis.filterTitle).navigationBarTitleDisplayMode(.inline)
        }
    }

    private func spotChoices(_ values: Set<String>) -> some View {
        let spots = Self.catalogue.filter { values.contains($0.name) }
        let remaining = values.subtracting(spots.map(\.name))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let selected = filter.withDefaultSpot(defaultSpot).values[.spot]
        return RiderSpotSelection(spots: spots, title: "Споты",
                                  selectedID: spots.first { $0.name == selected }?.id,
                                  resetTitle: defaultSpot == nil ? RideDimension.spot.allTitle : nil,
                                  reset: { set(nil, on: .spot) },
                                  otherNames: remaining, chooseName: { set($0, on: .spot) }) {
            set($0.name, on: .spot)
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func set(_ value: String?, on axis: RideDimension) {
        filter.values[axis] = axis == .spot && value == defaultSpot ? nil : value
        back()
    }

    private func back() {
        if !path.isEmpty { path.removeLast() }
    }
}

private struct RiderSpotWindFrequency: View {
    let rides: [RiderPublicRide]
    private static let directions = ["Север", "Северо-восток", "Восток", "Юго-восток",
                                     "Юг", "Юго-запад", "Запад", "Северо-запад"]

    var body: some View {
        let frequencies = RiderWindFrequency.summarize(rides)
        let total = frequencies.reduce(0) { $0 + $1.count }
        VStack(spacing: 9) {
            ForEach(frequencies) { row in
                let share = Double(row.count) / Double(total)
                HStack(spacing: 8) {
                    Text(SpotForecast.windArrow(Double(row.id * 45)))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(RiderTheme.accent)
                        .frame(width: 36, height: 36)
                        .background(RiderTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    Text(Self.directions[row.id]).font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(share.formatted(.percent.precision(.fractionLength(0))))
                            .font(.subheadline.weight(.semibold))
                        Text("\(row.count) из \(total)").font(.caption).foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                }
                .padding(6)
                .background(RiderTheme.accent.opacity(row.count == frequencies.first?.count ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct RiderWindDirectionResults: View {
    let rides: [RiderPublicRide]
    private static let directions = (0..<8).map { SpotForecast.compass(Double($0 * 45)) }

    private var byDirection: [String: [RiderPublicRide]] {
        Dictionary(grouping: rides.filter { SpotForecast.compass($0.windDirection) != "—" },
                   by: { SpotForecast.compass($0.windDirection) })
    }

    var body: some View {
        let groups = byDirection
        let directions = Self.directions.filter { groups[$0] != nil }
        if directions.isEmpty {
            Text("Пока нет каталок с указанным направлением ветра.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            ForEach(directions, id: \.self) { direction in
                let sample = groups[direction] ?? []
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(direction, systemImage: "wind").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(sample.count) каталок · \(Int(RideMeasure.jumps.value(in: sample) ?? 0)) прыжков")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) { heights(sample) }
                        VStack(alignment: .leading, spacing: 4) { heights(sample) }
                    }
                    .font(.footnote).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                if direction != directions.last { Divider() }
            }
            let count = groups.values.reduce(0) { $0 + $1.count }
            if count < rides.count {
                Text("Направление известно для \(count) из \(rides.count) каталок.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func heights(_ rides: [RiderPublicRide]) -> some View {
        Text("Лучший \(height(.best, in: rides))")
        Text("Средняя высота \(height(.mean, in: rides))").foregroundStyle(.secondary)
    }

    private func height(_ measure: RideMeasure, in rides: [RiderPublicRide]) -> String {
        measure.value(in: rides).map { measure.display($0) } ?? "—"
    }
}

private struct RideWindComparison: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let rides: [RiderPublicRide]

    private struct Band: Identifiable {
        let id: RideWindBand
        let height: RiderJumpHeightSummary?
        let best: Double?
        let count: Int
    }

    private var bands: [Band] {
        let pairs = rides.compactMap { ride in ride.windMS.flatMap(RideWindBand.init).map { ($0, ride) } }
        return Dictionary(grouping: pairs, by: { $0.0 }).compactMap { band, group in
            let sample = group.map { $0.1 }
            let summary = RiderJumpHeightSummary(sample)
            let best = RideMeasure.best.value(in: sample)
            guard summary != nil || best != nil else { return nil }
            return Band(id: band, height: summary, best: best, count: sample.count)
        }.sorted { $0.id < $1.id }
    }

    var body: some View {
        let rows = bands
        if rows.isEmpty {
            Text("Нет каталок с замерами ветра и высоты прыжков.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            if !textSize.isAccessibilitySize {
                HStack(spacing: 12) {
                    Text("Ветер")
                    Spacer(minLength: 8)
                    Text("Высота прыжков")
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                bandRow(row)
            }
        }
    }

    private func bandRow(_ row: Band) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    windLabel(row).fixedSize()
                    Spacer(minLength: 8)
                    heightLabel(row).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    windLabel(row)
                    heightLabel(row)
                }
            }
            if let height = row.height {
                if let range = height.rideAverageBounds {
                    Text("По каталкам от \(meters(range.lowerBound)) до \(meters(range.upperBound)) м")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("\(height.rideCount.formatted()) каталок · \(height.jumpCount.formatted()) прыжков")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("Средняя высота недоступна · \(row.count.formatted()) каталок")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RiderTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func windLabel(_ row: Band) -> some View {
        Text(row.id.title).font(.subheadline.weight(.semibold)).monospacedDigit()
    }

    private func heightLabel(_ row: Band) -> some View {
        let average = row.height.map { RideMeasure.mean.display($0.average) + " в среднем" }
        let maximum = row.best.map { RideMeasure.best.display($0) + " максимум" }
        return Text(average ?? maximum ?? "—").font(.subheadline.weight(.bold)).monospacedDigit()
    }

    private func meters(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }
}

private struct RideComparisonControls: View {
    let rides: [RiderPublicRide]
    @State private var axis: RideDimension
    @State private var measure: RideMeasure

    init(rides: [RiderPublicRide], defaultAxis: RideDimension, defaultMeasure: RideMeasure) {
        self.rides = rides
        _axis = State(initialValue: defaultAxis)
        _measure = State(initialValue: defaultMeasure)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Сравнить по", selection: $axis) {
                ForEach(RideDimension.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Показатель", selection: $measure) {
                ForEach(RideMeasure.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }.pickerStyle(.menu).tint(RiderTheme.accent)
        RideBars(rides: rides, by: axis, measure: measure)
    }
}

private struct RideBars: View {
    let rides: [RiderPublicRide]
    let by: RideDimension
    let measure: RideMeasure
    var shares = false
    @State private var expanded = false

    private struct Row: Identifiable {
        let id: String
        let value: Double
        let sample: Int
    }

    var body: some View {
        let paired = rides.compactMap { ride in by.key(ride).map { ($0, ride) } }
        let rows = Dictionary(grouping: paired, by: { $0.0 }).compactMap { key, pairs -> Row? in
            let contributing = pairs.map { $0.1 }.filter { measure.value(in: [$0]) != nil }
            guard let value = measure.value(in: contributing), value.isFinite, value >= 0, !contributing.isEmpty else { return nil }
            return Row(id: key, value: value, sample: contributing.count)
        }.sorted { a, b in
            if by == .month { return a.id > b.id }
            if by == .wind { return a.id.localizedStandardCompare(b.id) == .orderedAscending }
            return a.value == b.value ? a.id.localizedStandardCompare(b.id) == .orderedAscending : a.value > b.value
        }
        let largest = rows.map(\.value).max() ?? 0
        let total = rows.reduce(0) { $0 + $1.value }
        let coverage = rows.reduce(0) { $0 + $1.sample }
        if rows.isEmpty {
            Text("Для этого сравнения пока нет данных.").font(.subheadline).foregroundStyle(.secondary)
        } else {
            ForEach(expanded ? rows : Array(rows.prefix(5))) { row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(label(row.id)).font(.subheadline)
                        Spacer(minLength: 8)
                        Text(measure.display(row.value)).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    GeometryReader { box in
                        Capsule().fill(.secondary.opacity(0.14)).overlay(alignment: .leading) {
                            Capsule().fill(RiderTheme.accent).frame(width: box.size.width * CGFloat(largest > 0 ? row.value / largest : 0))
                        }
                    }.frame(height: 5).accessibilityHidden(true)
                    if shares && total > 0 {
                        Text((row.value / total).formatted(.percent.precision(.fractionLength(0))) + " от учтённых · \(row.sample) каталок")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("\(row.sample) каталок").font(.caption2).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
            }
            if rows.count > 5 {
                Button(expanded ? "Свернуть" : "Показать все · \(rows.count)") { expanded.toggle() }.font(.caption)
            }
            if coverage < rides.count {
                Text("Учтено \(coverage) из \(rides.count) каталок. У остальных нет нужных данных.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func label(_ key: String) -> String {
        guard by == .month else { return key }
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2,
              let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)) else { return key }
        return date.formatted(.dateTime.month(.wide).year().locale(Locale(identifier: "ru_RU")))
    }
}
