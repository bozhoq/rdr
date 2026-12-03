import Charts
import SwiftUI

private enum RideDimension: String, CaseIterable {
    case kit = "Комплект", spot = "Спот", wind = "Ветер", kite = "Кайт", board = "Доска", month = "Месяц"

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
    @State private var period = RideFilter.Period.all
    @State private var section = Dashboard.overview
    @State private var conditionsSpot: String?
    @State private var conditionsKit: String?
    @State private var gearSpot: String?
    @State private var gearWind: String?
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 128
    @State private var allRides: [RiderPublicRide] = []

    private enum Dashboard: String, CaseIterable, Identifiable {
        case overview = "Обзор", conditions = "Условия", gear = "Снаряжение"
        var id: Self { self }
    }

    private var offersExample: Bool {
        guard let account = Bundle.main.object(forInfoDictionaryKey: "RiderAnalyticsExampleUsername") as? String,
              !account.isEmpty else { return false }
        return [profileUsername, localUsername].contains {
            RiderSearch.query($0).caseInsensitiveCompare(account) == .orderedSame
        }
    }

    private var usingExample: Bool { offersExample && showingExample }

    var body: some View {
        let rides = RideFilter(period: period).apply(to: usingExample ? Self.exampleRides : allRides)
        ScrollView {
            VStack(spacing: 14) {
                if offersExample {
                    Picker("Данные статистики", selection: $showingExample) {
                        Text("Мои каталки").tag(false)
                        Text("Пример").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                periodPicker
                RiderSections(options: Dashboard.allCases, selection: $section, compact: true) { entry in
                    Text(entry.rawValue)
                }
                if rides.isEmpty {
                    ContentUnavailableView("Нет каталок за этот период", systemImage: "chart.bar",
                                           description: Text("Статистика появится после завершённой каталки."))
                } else {
                    switch section {
                    case .overview:
                        RiderStatisticsHighlights(rides: rides)
                        overview(rides)
                    case .conditions: conditions(rides)
                    case .gear: gear(rides)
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

    private var periodPicker: some View {
        HStack {
            Label("Период", systemImage: "calendar")
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 3)
            Picker("Период статистики", selection: $period) {
                ForEach(RideFilter.Period.allCases) { period in Text(period.rawValue).tag(period) }
            }.labelsHidden()
        }.lagoonCard()
    }

    @ViewBuilder private func overview(_ rides: [RiderPublicRide]) -> some View {
        let finished = Dictionary(recorder.history.filter { $0.status == .finished }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let sessions = rides.compactMap { finished[$0.id] }
        let seconds = rides.reduce(0) { $0 + $1.seconds }
        let jumps = rides.reduce(0) { $0 + $1.jumps }
        let heights = usingExample
            ? rides.flatMap { ride in ride.height.map { RiderStatisticsExample.heights(peak: $0, count: ride.jumps) } ?? [] }
            : sessions.flatMap { RiderPublicRide.measuredJumps(in: $0).compactMap(\.heightMeters) }
        let distances = usingExample ? rides.enumerated().compactMap { index, ride in
            guard index % 8 != 2 else { return nil }
            return ride.seconds * (2.1 + Double((index * 3) % 19) * 0.14)
        } : sessions.compactMap { session -> Double? in
            let value = session.gpsMetrics.flatMap { $0.accepted >= 2 ? $0.distanceMeters : nil }
                ?? (session.gpsMetrics == nil && session.locationCount >= 2 ? session.distanceMeters : nil)
            return value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        VStack(alignment: .leading, spacing: 13) {
            Label("На воде", systemImage: "water.waves").font(.headline).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth), spacing: 9)], spacing: 9) {
                tile("Каталки", value: rides.count.formatted(), icon: "calendar")
                tile("Время записи", value: durationText(seconds), icon: "clock")
                tile("Прыжки с замером", value: jumps.formatted(), icon: "arrow.up.right")
                tile("Медиана прыжков", value: metric(rideMedian(heights), unit: "м"), icon: "chart.bar.xaxis")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(15)
        .background {
            RoundedRectangle(cornerRadius: 20)
                .fill(LinearGradient(colors: [RiderTheme.accent.opacity(0.21), RiderTheme.surface],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(RiderTheme.border).allowsHitTesting(false) }

        RiderPersonalTrend(rides: rides)

        analyticsPanel("Личные рекорды", icon: "trophy") {
            if rides.contains(where: { $0.height != nil || $0.airtime != nil || $0.distance != nil }) {
                record("Высота", icon: "arrow.up", unit: "м", field: \.height, in: rides, sessions: sessions)
                record("Зависание", icon: "stopwatch", unit: "с", field: \.airtime, in: rides, sessions: sessions)
                record("Дистанция прыжка", icon: "ruler", unit: "м", field: \.distance, in: rides, sessions: sessions)
            } else {
                Text("Рекорды появятся после первого замеренного прыжка.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        analyticsPanel("Маршрут и темп", icon: "point.topleft.down.to.point.bottomright.curvepath") {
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
    }

    @ViewBuilder private func conditions(_ rides: [RiderPublicRide]) -> some View {
        let known = rides.filter { $0.windMS != nil || $0.windDirection != nil }
        let spots = options(.spot, in: known)
        if spots.isEmpty {
            analyticsPanel("Ветер на споте", icon: "wind") {
                Text("Укажи спот и ветер в каталке, чтобы сравнить результаты по условиям.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            let spot = conditionsSpot.flatMap { spots.contains($0) ? $0 : nil }
                ?? options(.spot, in: known, byFrequency: true).first
            let atSpot = known.filter { RideDimension.spot.key($0) == spot }
            let kits = options(.kit, in: atSpot)
            let kit = conditionsKit.flatMap { kits.contains($0) ? $0 : nil }
            let sample = atSpot.filter { kit == nil || RideDimension.kit.key($0) == kit }
            analyticsPanel("Условия каталки", icon: "wind") {
                RideAnalyticsSpotPicker(catalogue: recorder.spots, names: spots, selection: Binding(
                    get: { spot }, set: { conditionsSpot = $0; conditionsKit = nil }
                ))
                if !kits.isEmpty {
                    comparisonPicker("Комплект", choices: kits, selection: Binding(get: { kit }, set: { conditionsKit = $0 }),
                                     all: "Все комплекты")
                }
                Text("Каталки с ветром · \(sample.count)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            analyticsPanel("Направление и сила вместе", icon: "location.north.line") {
                RiderConditionMatches(rides: sample)
            }
            analyticsPanel("По направлениям", icon: "safari") {
                RiderWindDirectionResults(rides: sample, personal: true)
            }
            analyticsPanel("По скорости ветра", icon: "wind") { RideWindComparison(rides: sample) }
        }
    }

    @ViewBuilder private func gear(_ rides: [RiderPublicRide]) -> some View {
        let equipped = rides.filter { RideDimension.kite.key($0) != nil || RideDimension.board.key($0) != nil }
        let spots = options(.spot, in: equipped)
        let spot = gearSpot.flatMap { spots.contains($0) ? $0 : nil }
        let atSpot = equipped.filter { spot == nil || RideDimension.spot.key($0) == spot }
        let winds = options(.wind, in: atSpot)
        let wind = gearWind.flatMap { winds.contains($0) ? $0 : nil }
        let sample = atSpot.filter { wind == nil || RideDimension.wind.key($0) == wind }
        analyticsPanel("Комплекты", icon: "sailboat") {
            if !spots.isEmpty {
                RideAnalyticsSpotPicker(catalogue: recorder.spots, names: spots,
                                        selection: Binding(get: { spot }, set: { gearSpot = $0; gearWind = nil }),
                                        all: "Все споты")
            }
            if !winds.isEmpty {
                comparisonPicker("Ветер", choices: winds, selection: Binding(get: { wind }, set: { gearWind = $0 }),
                                 all: "Любой ветер")
            }
            RiderKitComparison(rides: sample)
        }
        analyticsPanel("Где больше наката", icon: "mappin.and.ellipse") {
            RideBars(rides: rides, by: .spot, measure: .hours)
        }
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

    private func options(_ axis: RideDimension, in rides: [RiderPublicRide], byFrequency: Bool = false) -> [String] {
        let counts = Dictionary(grouping: rides.compactMap { axis.key($0) }, by: { $0 }).mapValues(\.count)
        return counts.keys.sorted { a, b in
            if byFrequency && counts[a] != counts[b] { return counts[a, default: 0] > counts[b, default: 0] }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    private func comparisonPicker(_ title: String, choices: [String], selection: Binding<String?>, all: String? = nil) -> some View {
        Picker(title, selection: selection) {
            if let all { Text(all).tag(nil as String?) }
            ForEach(choices, id: \.self) { Text($0).tag(Optional($0)) }
        }.pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func analyticsPanel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        Label(title, systemImage: icon).font(.headline).accessibilityAddTraits(.isHeader)
        content()
    }.lagoonCard()
}

private func rideMedian(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

private struct RiderPersonalTrend: View {
    let rides: [RiderPublicRide]
    @State private var measure = Measure.height

    private enum Measure: String, CaseIterable, Identifiable {
        case height = "Высота", jumps = "Прыжки", hours = "Часы"
        var id: Self { self }

        func value(in rides: [RiderPublicRide]) -> Double? {
            switch self {
            case .height: return rideMedian(rides.compactMap(\.height))
            case .jumps: return RideMeasure.jumps.value(in: rides)
            case .hours: return RideMeasure.hours.value(in: rides)
            }
        }
    }

    private struct Month: Identifiable {
        let id: Date
        let value: Double
        let rides: Int
    }

    var body: some View {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: rides) { calendar.dateInterval(of: .month, for: $0.date)?.start ?? $0.date }
        let months = grouped.keys.sorted()
        let cutoff = months.last.flatMap { calendar.date(byAdding: .month, value: -11, to: $0) }
        let points = months.filter { month in cutoff.map { month >= $0 } ?? true }.compactMap { month -> Month? in
            let sample = grouped[month] ?? []
            guard let value = measure.value(in: sample) else { return nil }
            let included = measure == .height ? sample.filter { $0.height != nil }.count : sample.count
            return Month(id: month, value: value, rides: included)
        }
        analyticsPanel("Динамика по месяцам", icon: "chart.line.uptrend.xyaxis") {
            Picker("Показатель", selection: $measure) {
                ForEach(Measure.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if points.isEmpty {
                Text("За этот период пока нет замеров высоты.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                Chart(points) { point in
                    BarMark(x: .value("Месяц", point.id, unit: .month), y: .value(measure.rawValue, point.value))
                        .foregroundStyle(RiderTheme.accent.gradient)
                        .cornerRadius(4)
                        .accessibilityLabel(point.id.formatted(.dateTime.month(.wide).year()))
                        .accessibilityValue("\(point.value.formatted(.number.precision(.fractionLength(0...1)))) · каталок \(point.rides)")
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) {
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated))
                    }
                }
                .frame(height: 154)
                if measure == .height {
                    Text("Медиана лучших прыжков каждой каталки, в метрах.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct RiderConditionMatches: View {
    let rides: [RiderPublicRide]
    @State private var expanded = false

    private struct Conditions: Hashable {
        let direction: String
        let band: RideWindBand
    }

    private struct Row: Identifiable {
        let id: Conditions
        let rides: Int
        let best: Double?
        let typical: Double?
    }

    var body: some View {
        let pairs = rides.compactMap { ride -> (Conditions, RiderPublicRide)? in
            let direction = SpotForecast.compass(ride.windDirection)
            guard direction != "—", let band = ride.windMS.flatMap(RideWindBand.init) else { return nil }
            return (Conditions(direction: direction, band: band), ride)
        }
        let rows = Dictionary(grouping: pairs, by: { $0.0 }).map { key, values in
            let heights = values.compactMap { $0.1.height }
            return Row(id: key, rides: values.count, best: heights.max(),
                       typical: heights.count >= 3 ? rideMedian(heights) : nil)
        }.sorted { a, b in
            if a.typical != b.typical { return (a.typical ?? 0) > (b.typical ?? 0) }
            if a.rides != b.rides { return a.rides > b.rides }
            if a.id.band != b.id.band { return a.id.band < b.id.band }
            return a.id.direction < b.id.direction
        }
        if rows.isEmpty {
            Text("Для сравнения нужны каталки с указанными направлением и силой ветра.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            ForEach(expanded ? rows : Array(rows.prefix(4))) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(row.id.direction) · \(row.id.band.title)")
                        .font(.subheadline.weight(.bold)).foregroundStyle(RiderTheme.accent)
                    Text("Каталок \(row.rides) · рекорд \(metric(row.best, unit: "м"))")
                        .font(.caption).foregroundStyle(.secondary)
                    if let typical = row.typical {
                        Text("Типичный максимум \(metric(typical, unit: "м"))").font(.subheadline.monospacedDigit())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
                .background(RiderTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            }
            if rows.count > 4 {
                Button(expanded ? "Свернуть сочетания" : "Все сочетания · \(rows.count)") { expanded.toggle() }
                    .font(.subheadline)
            }
            Text("Типичный максимум — медиана лучших прыжков, когда есть хотя бы три каталки с замером.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct RiderKitComparison: View {
    let rides: [RiderPublicRide]
    @State private var by = RideDimension.kit
    @State private var measure = RideMeasure.hours

    var body: some View {
        if rides.isEmpty {
            Text("Добавь снаряжение к завершённой каталке, чтобы сравнить результаты.")
                .font(.subheadline).foregroundStyle(.secondary)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack { grouping; measurement }
                VStack(alignment: .leading) { grouping; measurement }
            }.pickerStyle(.menu)
            RideBars(rides: rides, by: by, measure: measure)
        }
    }

    private var grouping: some View {
        Picker("Группировка", selection: $by) {
            ForEach([RideDimension.kit, .kite, .board], id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden()
    }

    private var measurement: some View {
        Picker("Показатель", selection: $measure) {
            ForEach([RideMeasure.hours, .count, .jumps, .mean, .best, .hang, .distance], id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden()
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
                    RiderStatisticsHighlights(rides: rides)
                    overview
                    AnalyticsCard(title: "Направление ветра на споте", icon: "location.north.line",
                                  help: "Сравни результаты для каждого направления ветра на одном споте.",
                                  rides: rides, axes: [.kit, .wind]) { sample in
                        SpotWindAnalytics(rides: sample)
                    }
                    AnalyticsCard(title: "Динамика по месяцам", icon: "chart.line.uptrend.xyaxis",
                                  help: "Посмотри, меняется ли результат по месяцам. Переключись на часы или прыжки, чтобы сопоставить прогресс с накатом.",
                                  rides: rides, axes: [.spot, .kit, .wind]) { sample in
                        RideComparisonControls(rides: sample, defaultAxis: .month, defaultMeasure: .best, selectableAxis: false)
                    }
                    AnalyticsCard(title: "Накат по спотам", icon: "mappin.and.ellipse",
                                  help: "Сравни, где ты бываешь чаще. Фильтр по комплекту помогает вспомнить, какое снаряжение ты берёшь на каждый спот.",
                                  rides: rides, axes: [.kit, .wind]) { sample in
                        RideBars(rides: sample, by: .spot, measure: .count, shares: true)
                    }
                    AnalyticsCard(title: "Своё сравнение", icon: "slider.horizontal.3",
                                  help: "Сравни, например, доски по средней высоте или споты по времени на воде. Смотри на число каталок рядом с каждым результатом.",
                                  rides: rides, axes: [.spot, .kit, .kite, .board, .wind]) { sample in
                        RideComparisonControls(rides: sample, defaultAxis: .board, defaultMeasure: .mean)
                    }
                }
            }.padding(12)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Все каталки").font(.headline)
            Text("\(rides.count.formatted()) каталок · \(durationText(rides.reduce(0) { $0 + $1.seconds })) на воде")
                .font(.subheadline).monospacedDigit()
            Text("\(rides.reduce(0) { $0 + $1.jumps }.formatted()) прыжков с замером высоты")
                .font(.caption).foregroundStyle(.secondary)
        }.lagoonCard()
    }
}

private struct RiderStatisticsHighlights: View {
    let rides: [RiderPublicRide]

    var body: some View {
        AnalyticsCard(title: "Высота при разном ветре", icon: "wind",
                      help: "Средняя по всем замеренным прыжкам. Диапазон показывает, как менялась средняя высота от каталки к каталке.",
                      rides: rides, axes: [.spot, .kit, .kite, .board]) {
            RideWindComparison(rides: $0)
        }
        AnalyticsCard(title: "Накат на комплектах", icon: "sailboat",
                      help: "Общее время на каждом комплекте. Фильтры помогают сравнить накат при определённом ветре или на одном споте.",
                      rides: rides, axes: [.spot, .wind, .kite, .board]) {
            RideBars(rides: $0, by: .kit, measure: .hours, shares: true)
        }
        AnalyticsCard(title: "Накат на комплектах по спотам", icon: "mappin.and.ellipse",
                      help: "Время на воде для каждого сочетания комплекта и спота.",
                      rides: rides, axes: [.spot, .kit, .wind]) {
            KitSpotTimeRows(rides: $0)
        }
    }
}

private struct KitSpotTimeRows: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let rides: [RiderPublicRide]
    @State private var expanded = false

    private struct Pair: Hashable {
        let kite: String
        let board: String
        let spot: String
    }

    private struct Row: Identifiable {
        let id: Pair
        let seconds: Double
        let count: Int
    }

    private var rows: [Row] {
        let complete = rides.compactMap { ride -> (Pair, Double)? in
            guard RideDimension.kit.key(ride) != nil, let kite = ride.kite, let board = ride.board,
                  let spot = RideDimension.spot.key(ride), ride.seconds.isFinite, ride.seconds > 0 else { return nil }
            return (Pair(kite: kite, board: board, spot: spot), ride.seconds)
        }
        return Dictionary(grouping: complete, by: { $0.0 }).map { key, records in
            Row(id: key, seconds: records.reduce(0) { $0 + $1.1 }, count: records.count)
        }.sorted { first, second in
            if first.seconds != second.seconds { return first.seconds > second.seconds }
            let a = (first.id.kite, first.id.board, first.id.spot)
            let b = (second.id.kite, second.id.board, second.id.spot)
            return a < b
        }
    }

    var body: some View {
        let results = rows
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

private struct AnalyticsCard<Content: View>: View {
    let title: String
    let icon: String
    let help: String
    let rides: [RiderPublicRide]
    let axes: [RideDimension]
    @ViewBuilder let content: ([RiderPublicRide]) -> Content
    @State private var filter = RideFilter()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(title, systemImage: icon).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 3)
                filters
            }
            if filter.count > 0 {
                Text(([filter.period.rawValue] + axes.compactMap { filter.values[$0] }).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            content(filter.apply(to: rides))
            Text(help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.lagoonCard()
    }

    private var filters: some View {
        Menu {
            Picker("Период", selection: $filter.period) {
                ForEach(RideFilter.Period.allCases) { period in Text(period.rawValue).tag(period) }
            }
            ForEach(axes, id: \.self) { axis in
                let options = Set(filter.apply(to: rides, excluding: axis).compactMap { axis.key($0) })
                    .union(filter.values[axis].map { [$0] } ?? [])
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                if !options.isEmpty {
                    Picker(axis.rawValue, selection: Binding(get: { filter.values[axis] ?? "" }, set: {
                        filter.values[axis] = $0.isEmpty ? nil : $0
                    })) {
                        Text("Все").tag("")
                        ForEach(options, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            if filter.count > 0 { Button("Сбросить фильтры") { filter = RideFilter() } }
        } label: {
            Label(filter.count == 0 ? "Фильтры" : "Фильтры · \(filter.count)", systemImage: "line.3.horizontal.decrease")
                .font(.caption.weight(.semibold)).labelStyle(.iconOnly)
                .frame(width: 40, height: 38)
                .background(filter.count > 0 ? RiderTheme.accent.opacity(0.22) : RiderTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10))
        }
        .tint(RiderTheme.accent)
    }
}

private struct RideAnalyticsSpotPicker: View {
    let catalogue: [RiderSpot]
    let names: [String]
    @Binding var selection: String?
    var all: String? = nil
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            LabeledContent("Спот") {
                Text(selection ?? all ?? "Выбрать").foregroundStyle(RiderTheme.accent)
                    .multilineTextAlignment(.trailing)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showing) {
            let wanted = Set(names)
            let spots = catalogue.filter { wanted.contains($0.name) }
            let mapped = Set(spots.map(\.name))
            NavigationStack {
                RiderSpotSelection(spots: spots, selectedID: spots.first { $0.name == selection }?.id,
                                   resetTitle: all, reset: { selection = nil; showing = false },
                                   otherNames: names.filter { !mapped.contains($0) },
                                   chooseName: { selection = $0; showing = false }) { spot in
                    selection = spot.name
                    showing = false
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { showing = false } } }
            }.tint(RiderTheme.accent)
        }
    }
}

private struct SpotWindAnalytics: View {
    let rides: [RiderPublicRide]
    @State private var selectedSpot: String?
    private static let catalogue = StarterSpots.load()

    var body: some View {
        let spots = Set(rides.compactMap { ride in
            ride.windDirection == nil ? nil : RideDimension.spot.key(ride)
        }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if let first = spots.first {
            let spot = selectedSpot.flatMap { spots.contains($0) ? $0 : nil } ?? first
            RideAnalyticsSpotPicker(catalogue: Self.catalogue, names: spots,
                                    selection: Binding(get: { spot }, set: { selectedSpot = $0 }))
            RiderWindDirectionResults(rides: rides.filter { RideDimension.spot.key($0) == spot })
        } else {
            Text("Пока нет каталок с указанными спотом и направлением ветра.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

struct RiderWindDirectionResults: View {
    let rides: [RiderPublicRide]
    var personal = false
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
        if personal {
            let bests = rides.compactMap(\.height)
            if bests.count >= 3 {
                Text("Типичный максимум \(metric(rideMedian(bests), unit: "м"))").foregroundStyle(.secondary)
            }
        } else {
            Text("Средняя высота \(height(.mean, in: rides))").foregroundStyle(.secondary)
        }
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
                    Text("Ветер").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Высота прыжков").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                bandRow(row)
            }
        }
    }

    private func bandRow(_ row: Band) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            Text(row.id.title)
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                if let height = row.height {
                    Text(RideMeasure.mean.display(height.average) + " в среднем")
                        .font(.subheadline.weight(.bold)).monospacedDigit()
                    if let range = height.rideAverageBounds {
                        Text("По каталкам от \(meters(range.lowerBound)) до \(meters(range.upperBound)) м")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("\(height.rideCount.formatted()) каталок · \(height.jumpCount.formatted()) прыжков")
                        .font(.caption2).foregroundStyle(.secondary)
                } else if let best = row.best {
                    Text(RideMeasure.best.display(best) + " максимум").font(.subheadline.weight(.semibold))
                    Text("Средняя высота недоступна · \(row.count.formatted()) каталок")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RiderTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func meters(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }
}

private struct RideComparisonControls: View {
    let rides: [RiderPublicRide]
    var selectableAxis: Bool
    @State private var axis: RideDimension
    @State private var measure: RideMeasure

    init(rides: [RiderPublicRide], defaultAxis: RideDimension, defaultMeasure: RideMeasure, selectableAxis: Bool = true) {
        self.rides = rides
        self.selectableAxis = selectableAxis
        _axis = State(initialValue: defaultAxis)
        _measure = State(initialValue: defaultMeasure)
    }

    var body: some View {
        HStack {
            if selectableAxis {
                Picker("Группировка", selection: $axis) {
                    ForEach(RideDimension.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
            }
            Picker("Показатель", selection: $measure) {
                ForEach(RideMeasure.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden()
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
