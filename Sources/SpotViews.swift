import CoreLocation
import Charts
import ImageIO
import MapKit
import PhotosUI
import SafariServices
import SwiftUI
import UIKit

struct SpotsView: View {
    @ObservedObject var recorder: SessionRecorder
    let resetRequest: Int
    let goToRecording: () -> Void
    @State private var adding = false
    @State private var pendingDelete: RiderSpot?
    @State private var favoriteForecasts: FavoriteForecasts?
    @State private var forecastRefresh = 0
    @State private var query = ""
    @State private var catalogue = SpotCatalogueNavigation()
    @State private var handledResetRequest = 0

    private struct FavoriteForecasts {
        let target: [RiderSpot]
        let values: [(RiderSpot, SpotForecast)]
    }

    private struct ForecastRequest: Hashable {
        let spots: [RiderSpot]
        let revision: Int
    }

    private var favorites: [RiderSpot] { recorder.spots.filter { recorder.favoriteSpots.contains($0.id) } }

    var body: some View {
        let request = ForecastRequest(spots: favorites, revision: forecastRefresh)
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpotCataloguePane(navigation: $catalogue) {
            List {
                if catalogue.page != .countries {
                    catalogueRows
                } else {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Спот, регион или страна", text: $query)
                            .autocorrectionDisabled()
                        if !query.isEmpty {
                            Button("Очистить поиск", systemImage: "xmark.circle.fill") { query = "" }
                                .labelStyle(.iconOnly).buttonStyle(.borderless)
                        }
                    }
                    if search.isEmpty {
                        browse(request: request)
                    } else {
                        let matches = recorder.spots.filter { $0.matchesSearch(search) }
                        Section("Найденные споты") {
                            if matches.isEmpty { Text("Споты не найдены").foregroundStyle(.secondary) }
                            ForEach(matches) { spot in spotRow(spot, showArea: true) }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .refreshable { await MainActor.run { forecastRefresh += 1 } }
        .task(id: resetRequest) {
            guard handledResetRequest != resetRequest else { return }
            // Let TabView complete a possible pop before replacing the catalogue's local list.
            do { try await Task.sleep(for: .milliseconds(350)) }
            catch { return }
            guard !Task.isCancelled else { return }
            handledResetRequest = resetRequest
            query = ""
            catalogue.reset()
        }
        .task(id: request) {
            guard !request.spots.isEmpty else { favoriteForecasts = nil; return }
            let forecasts = await SpotForecast.fetchAvailable(for: request.spots)
            guard !Task.isCancelled else { return }
            if forecasts.isEmpty, favoriteForecasts?.target == request.spots,
               favoriteForecasts?.values.isEmpty == false { return }
            favoriteForecasts = FavoriteForecasts(target: request.spots, values: forecasts)
        }
        .sheet(isPresented: $adding) { SpotEditor(original: nil, save: recorder.saveSpot) }
        .alert("Удалить личный спот?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { spot in
            Button("Удалить", role: .destructive) { recorder.deletePersonalSpot(spot) }
            Button("Отмена", role: .cancel) {}
        } message: { spot in Text(spot.name + ". Записанные сессии сохранятся.") }
    }

    @ViewBuilder private func browse(request: ForecastRequest) -> some View {
        TimelineView(.everyMinute) { context in
            let day = SpotForecast.RankingDay.forEveningSwitch(at: context.date)
            NavigationLink {
                BestSpotsToday(recorder: recorder, goToRecording: goToRecording)
            } label: { Label(day.title, systemImage: "wind") }
        }
        Section("Избранные споты") {
            if favorites.isEmpty { Text("Нажмите звезду в карточке спота").foregroundStyle(.secondary) }
            let forecasts = favoriteForecasts.flatMap { $0.target == request.spots ? $0.values : nil }
            ForEach(favorites) { spot in spotRow(spot, showsWindWindow: true, forecasts: forecasts) }
        }
        catalogueRows
    }

    private var catalogueRows: some View {
        SpotGroups(spots: recorder.spots, page: catalogue.page, add: { adding = true },
                   go: { catalogue.move(to: $0) }) { spot in spotRow(spot) }
    }

    private func spotRow(_ spot: RiderSpot, showArea: Bool = false, showsWindWindow: Bool = false,
                         forecasts: [(RiderSpot, SpotForecast)]? = nil) -> some View {
        NavigationLink(value: RiderSpotDestination(spot: spot)) {
            VStack(alignment: .leading, spacing: 3) {
                Text(spot.name)
                if showArea && !spot.areaLabel.isEmpty {
                    Text(spot.areaLabel).font(.caption).foregroundStyle(.secondary)
                }
                if showsWindWindow {
                    FavoriteWindSummary(spot: spot, forecasts: forecasts)
                        .padding(.leading, 12)
                }
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            if spot.region == nil {
                Button("Удалить", role: .destructive) { pendingDelete = spot }
            }
            Button { recorder.toggleFavorite(spot) } label: {
                Label(recorder.favoriteSpots.contains(spot.id) ? "Открепить" : "В избранное", systemImage: "star")
            }.tint(RiderTheme.action)
        }
    }
}

private struct FavoriteWindSummary: View {
    let spot: RiderSpot
    let forecasts: [(RiderSpot, SpotForecast)]?

    var body: some View {
        Group {
            if let forecasts {
                if let forecast = forecasts.first(where: { $0.0.id == spot.id })?.1 {
                    TimelineView(.everyMinute) { context in
                        if let window = forecast.nextWindWindow(for: spot, after: context.date) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(timeLabel(window, relativeTo: context.date), systemImage: "wind")
                                    .foregroundStyle(RiderTheme.accent)
                                    .fontWeight(.semibold)
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 6) { windValues(window.weather) }
                                    VStack(alignment: .leading, spacing: 4) { windValues(window.weather) }
                                }
                                if window.weather.thunder {
                                    Label("В прогнозе гроза", systemImage: "cloud.bolt.rain")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text("Сегодня и завтра нет ветрового окна").foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Прогноз недоступен").foregroundStyle(.secondary)
                }
            } else {
                Text("Загружаем прогноз").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    @ViewBuilder private func windValues(_ weather: SpotForecast.WindowSummary) -> some View {
        ForecastWindPill(text: "Ветер " + metric(weather.meanWind, unit: "м/с"), level: weather.windLevel)
        if let gust = weather.maxGust, let level = weather.gustLevel {
            ForecastWindPill(text: "Порывы до " + metric(gust, unit: "м/с"), level: level)
        }
    }

    private func timeLabel(_ window: SpotForecast.FavoriteWindow, relativeTo now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = window.timezone
        formatter.dateFormat = "HH:mm"
        let start = formatter.string(from: window.start)
        let end = formatter.string(from: window.end)
        return "\(window.dayTitle(relativeTo: now)), \(start)–\(end)"
    }
}

private struct ForecastWindPill: View {
    let text: String
    let level: SpotForecast.WindLevel

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(level == .calm ? Color.secondary : Color.black)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(fill, in: Capsule())
    }

    private var fill: Color {
        switch level {
        case .calm: return RiderTheme.canvas
        case .light: return Color(red: 0.80, green: 0.95, blue: 0.82)
        case .medium: return Color(red: 0.69, green: 0.91, blue: 0.36)
        case .strong: return Color(red: 1.0, green: 0.61, blue: 0.59)
        }
    }
}

private enum SpotCataloguePage: Hashable {
    case countries
    case regions(country: String)
    case spots(country: String, region: String)
    case locality(country: String, region: String, name: String)

    var parent: Self? {
        switch self {
        case .countries: return nil
        case .regions: return .countries
        case let .spots(country, _): return .regions(country: country)
        case let .locality(country, region, _): return .spots(country: country, region: region)
        }
    }

    var title: String {
        switch self {
        case .countries: return "Страны"
        case let .regions(country): return RiderSpot.countryName(country)
        case let .spots(_, region): return region
        case let .locality(_, _, name): return name
        }
    }
}

private struct SpotCatalogueNavigation {
    private(set) var page = SpotCataloguePage.countries
    private(set) var forward = true

    mutating func reset() {
        guard page != .countries else { return }
        forward = false
        page = .countries
    }

    mutating func move(to target: SpotCataloguePage) {
        guard target == page.parent || target.parent == page else { return }
        forward = target.parent == page
        page = target
    }
}

private struct SpotCataloguePane<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var navigation: SpotCatalogueNavigation
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if let previous = navigation.page.parent {
                HStack(spacing: 8) {
                    Button { navigation.move(to: previous) } label: {
                        Image(systemName: "chevron.left").font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(RiderTheme.accent)
                    .accessibilityLabel("Назад, " + previous.title)
                    Text(navigation.page.title)
                        .font(.headline).lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 10)
            }
            ZStack {
                content()
                    .id(navigation.page)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .move(edge: navigation.forward ? .trailing : .leading),
                        removal: .move(edge: navigation.forward ? .leading : .trailing)
                    ))
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: navigation.page)
        }
        .background(RiderTheme.canvas)
    }
}

private struct SpotNextRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 10)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(RiderTheme.accent)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SpotCountryRows: View {
    let countries: [RiderSpotCatalogue.Country]
    let go: (SpotCataloguePage) -> Void

    var body: some View {
        ForEach(countries) { country in
            SpotNextRow(title: country.name) { go(.regions(country: country.id)) }
        }
    }
}

private struct SpotGroups<Row: View>: View {
    let spots: [RiderSpot]
    let page: SpotCataloguePage
    var add: (() -> Void)? = nil
    let go: (SpotCataloguePage) -> Void
    @ViewBuilder let row: (RiderSpot) -> Row

    var body: some View {
        let catalogue = RiderSpotCatalogue(spots)
        switch page {
        case .countries:
            if add != nil || !catalogue.personal.isEmpty {
                Section("Мои споты") {
                    if let add { Button(action: add) { Label("Добавить спот", systemImage: "plus") } }
                    ForEach(catalogue.personal) { row($0) }
                }
            }
            countrySection("Споты СНГ", countries: catalogue.regionalCountries)
            countrySection("Зарубежные споты", countries: catalogue.internationalCountries)
        case let .regions(country):
            if let item = catalogue.countries.first(where: { $0.id == country }) {
                ForEach(item.regions) { region in
                    SpotNextRow(title: region.id) { go(.spots(country: country, region: region.id)) }
                }
            }
        case let .spots(country, region):
            places(in: spotsInRegion(country: country, region: region, catalogue: catalogue),
                   country: country, region: region)
        case let .locality(country, region, name):
            ForEach(spotsInRegion(country: country, region: region, catalogue: catalogue).filter { $0.locality == name }) {
                row($0)
            }
        }
    }

    @ViewBuilder private func countrySection(_ title: String, countries: [RiderSpotCatalogue.Country]) -> some View {
        if !countries.isEmpty {
            Section(title) {
                SpotCountryRows(countries: countries, go: go)
            }.listRowBackground(RiderTheme.surface)
        }
    }

    private func spotsInRegion(country: String, region: String, catalogue: RiderSpotCatalogue) -> [RiderSpot] {
        catalogue.countries.first { $0.id == country }?.regions.first { $0.id == region }?.spots ?? []
    }

    @ViewBuilder private func places(in spots: [RiderSpot], country: String, region: String) -> some View {
        let areas = Dictionary(grouping: spots.filter { $0.locality != nil }, by: { $0.locality ?? "" })
        ForEach(spots.filter { $0.locality == nil }) { row($0) }
        ForEach(areas.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { area in
            let entries = areas[area] ?? []
            if entries.count == 1, let only = entries.first, only.name.caseInsensitiveCompare(area) == .orderedSame {
                row(only)
            } else {
                SpotNextRow(title: area) { go(.locality(country: country, region: region, name: area)) }
            }
        }
    }
}

struct RiderSpotSelection: View {
    let spots: [RiderSpot]
    var title = "Выбрать спот"
    var selectedID: UUID? = nil
    var resetTitle: String? = nil
    var reset: (() -> Void)? = nil
    var otherNames: [String] = []
    var defaultName = ""
    var allowsNewName = false
    var chooseName: ((String) -> Void)? = nil
    let choose: (RiderSpot) -> Void
    @State private var search = ""
    @State private var manual: String?
    @State private var catalogue = SpotCatalogueNavigation()

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        SpotCataloguePane(navigation: $catalogue) {
            if catalogue.page == .countries {
                selectionList.searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                                         prompt: "Спот, регион или страна")
            } else {
                selectionList
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var catalogueRows: some View {
        SpotGroups(spots: spots, page: catalogue.page, go: { catalogue.move(to: $0) }) { spot in spotRow(spot) }
    }

    private var selectionList: some View {
        List {
            if catalogue.page != .countries {
                catalogueRows
            } else if query.isEmpty {
                if let resetTitle, let reset { Button(resetTitle, action: reset) }
                catalogueRows
                if let chooseName, !otherNames.isEmpty {
                    Section("Другие споты") {
                        ForEach(otherNames, id: \.self) { name in Button(name) { chooseName(name) } }
                    }
                }
                if let chooseName, allowsNewName {
                    Section {
                        TextField("Название спота", text: Binding(get: { manual ?? defaultName }, set: { manual = $0 }))
                        Button("Указать вручную") { chooseName(manual ?? defaultName) }
                            .disabled((manual ?? defaultName).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } else {
                let matches = spots.filter { $0.matchesSearch(query) }
                let nameMatches = otherNames.filter { $0.localizedStandardContains(query) }
                Section("Результаты поиска") {
                    ForEach(matches) { spot in spotRow(spot, showArea: true) }
                    if let chooseName {
                        ForEach(nameMatches, id: \.self) { name in Button(name) { chooseName(name) } }
                    }
                    if matches.isEmpty && nameMatches.isEmpty {
                        Text("Споты не найдены").foregroundStyle(.secondary)
                    }
                    if let chooseName, allowsNewName && !matches.contains(where: { $0.matchesName(query) }) {
                        Button("Указать «\(query)» вручную") { chooseName(query) }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func spotRow(_ spot: RiderSpot, showArea: Bool = false) -> some View {
        Button { choose(spot) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(spot.name)
                    if showArea && !spot.areaLabel.isEmpty {
                        Text(spot.areaLabel).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if spot.id == selectedID {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(spot.id == selectedID ? .isSelected : [])
    }
}

struct RiderSpotFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    let spots: [RiderSpot]
    @Binding var selection: UUID?

    var body: some View {
        NavigationStack {
            RiderSpotSelection(spots: spots, selectedID: selection, resetTitle: "Все споты",
                               reset: { selection = nil; dismiss() }) { spot in
                selection = spot.id
                dismiss()
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
        .tint(RiderTheme.accent)
    }
}

struct SpotChoice: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var setup: SessionSetup
    let spots: [RiderSpot]
    var recent: [String] = []

    var body: some View {
        NavigationStack {
            RiderSpotSelection(spots: spots, selectedID: setup.spotID,
                               resetTitle: setup.spot.isEmpty ? nil : "Без спота",
                               reset: { setup.setSpotName(""); dismiss() },
                               otherNames: recent.filter { name in !spots.contains { $0.matchesName(name) } },
                               defaultName: setup.spot, allowsNewName: true, chooseName: saveName) { spot in
                setup.selectSpot(spot)
                dismiss()
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
        .tint(RiderTheme.accent)
    }

    private func saveName(_ name: String) {
        let cleaned = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        if let saved = spots.first(where: { $0.matchesName(cleaned) }) {
            setup.selectSpot(saved)
        } else { setup.setSpotName(cleaned) }
        dismiss()
    }
}

struct SpotEditor: View {
    @Environment(\.dismiss) private var dismiss
    let original: RiderSpot?
    let save: (RiderSpot) -> Bool
    @State private var name: String
    @State private var latitude: String
    @State private var longitude: String
    @State private var notes: String
    @State private var windyLink: String
    @State private var waterBearing: Int?
    @State private var duplicate = false
    @State private var showingMap = false

    init(original: RiderSpot?, suggested: CLLocationCoordinate2D? = nil, save: @escaping (RiderSpot) -> Bool) {
        self.original = original
        self.save = save
        _name = State(initialValue: original?.name ?? "")
        _latitude = State(initialValue: original.map { String($0.latitude) } ?? suggested.map { String($0.latitude) } ?? "")
        _longitude = State(initialValue: original.map { String($0.longitude) } ?? suggested.map { String($0.longitude) } ?? "")
        _notes = State(initialValue: original?.notes ?? "")
        _windyLink = State(initialValue: original?.windyLink?.absoluteString ?? "")
        _waterBearing = State(initialValue: original?.waterBearing)
    }

    private var candidate: RiderSpot? {
        guard var candidate = RiderSpot(id: original?.id ?? UUID(), name: name, latitude: latitude,
                                        longitude: longitude, notes: notes, windyLink: windyLink) else { return nil }
        if let original, candidate.latitude == original.latitude, candidate.longitude == original.longitude {
            candidate.mapLink = original.mapLink
        }
        candidate.accessPoints = original?.accessPoints
        candidate.region = original?.region
        candidate.countryCode = original?.countryCode
        candidate.internationalName = original?.internationalName
        candidate.locality = original?.locality
        candidate.areaOnly = original?.areaOnly
        candidate.source = original?.source
        candidate.waterBearing = waterBearing
        return candidate
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $name)
                    TextField("Широта, например 55.7558", text: $latitude).keyboardType(.numbersAndPunctuation)
                    TextField("Долгота, например 37.6173", text: $longitude).keyboardType(.numbersAndPunctuation)
                    if candidate != nil { Button("Проверить в Яндекс Картах") { showingMap = true } }
                } footer: {
                    Text("Широта от −90 до 90, долгота от −180 до 180. Можно использовать точку или запятую.")
                }
                Section("О споте") {
                    TextField("Заход, покрытие, парковка", text: $notes, axis: .vertical).lineLimit(2...5)
                    TextField("Ссылка на спот в Windy.app", text: $windyLink).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !windyLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, candidate?.windyLink == nil {
                        Text("Нужна HTTPS-ссылка с windy.app.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("Сторона открытой воды", selection: $waterBearing) {
                        Text("Не указано").tag(Int?.none)
                        ForEach(0..<8, id: \.self) { i in
                            Text(SpotForecast.compass(Double(i * 45))).tag(Optional(i * 45))
                        }
                    }
                } footer: {
                    Text("Представьте, что стоите на точке старта. Выберите, в какую сторону от вас открытая вода. По этому ориентиру Rider покажет направление ветра относительно берега.")
                }
                if duplicate { Text("Спот с таким названием уже есть.").foregroundStyle(.red) }
            }
            .navigationTitle(original == nil ? "Добавить спот" : "Изменить спот")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard let candidate else { return }
                        if save(candidate) { dismiss() } else { duplicate = true }
                    }
                    .disabled(candidate == nil || (!windyLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && candidate?.windyLink == nil))
                }
            }
            .sheet(isPresented: $showingMap) {
                if let url = candidate?.yandexURL { SpotBrowser(url: url).ignoresSafeArea() }
            }
        }
        .tint(RiderTheme.accent)
    }
}

private struct SpotBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct SpotDetailView: View {
    @ObservedObject var recorder: SessionRecorder
    let original: RiderSpot
    let goToRecording: () -> Void
    @State private var editing = false

    private var savedSpot: RiderSpot? { recorder.spots.first { $0.id == original.id } }
    private var spot: RiderSpot { savedSpot ?? original }
    private var sessions: [SessionSummary] {
        guard let savedSpot else { return [] }
        return recorder.history.filter { savedSpot.matches($0.setup) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                titleCard
                SpotRecords(recorder: recorder, sessions: sessions)
                if !sessions.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Прыжки по направлению ветра", systemImage: "wind").font(.headline)
                        RiderWindDirectionResults(rides: RiderPublicRide.summaries(in: sessions))
                    }.lagoonCard()
                }
                SpotWeather(spot: spot, editShore: savedSpot == nil ? nil : { editing = true })
                if savedSpot != nil {
                    SpotGallery(spotID: spot.id, relatedIDs: (spot.accessPoints ?? []).map(\.id).filter { $0 != spot.id })
                }
                if let points = spot.accessPoints {
                    DisclosureGroup("Точки на споте") {
                        ForEach(points) { point in
                            VStack(alignment: .leading, spacing: 4) {
                                if let route = RiderSpot(name: point.name, latitude: String(point.latitude), longitude: String(point.longitude))?.routeWebURL {
                                    Link(point.name, destination: route)
                                }
                                if let notes = point.notes, !notes.isEmpty { Text(notes).font(.footnote) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                    }.lagoonCard()
                }
                if let notes = spot.notes, !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("О споте").font(.headline)
                        Text(notes).textSelection(.enabled)
                    }.lagoonCard()
                }
                if savedSpot != nil { sessionActivity }
            }.padding(20)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .toolbar(.visible, for: .navigationBar)
        .navigationTitle("Спот")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if savedSpot != nil {
                    Button { recorder.toggleFavorite(spot) } label: {
                        Image(systemName: recorder.favoriteSpots.contains(spot.id) ? "star.fill" : "star")
                    }.accessibilityLabel(recorder.favoriteSpots.contains(spot.id) ? "Убрать из избранного" : "В избранное")
                    Button("Изменить") { editing = true }
                }
            }
        }
        .sheet(isPresented: $editing) { SpotEditor(original: spot, save: recorder.saveSpot) }
    }

    private var titleCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(spot.name).font(.largeTitle.bold())
            if !spot.areaLabel.isEmpty { Text(spot.areaLabel).foregroundStyle(.secondary) }
            if spot.countryCode != nil {
                Text("Точка на карте приблизительная. Перед выездом уточни место старта и местные правила.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if spot.areaOnly == true { Text("Ориентир района. Точка старта пока не уточнена.").font(.footnote) }
            if let source = spot.source {
                Link(spot.countryCode == nil ? "Источник координат" : "О споте и регионе", destination: source).font(.footnote)
            }
            SpotRouteButton(spot: spot, fullWidth: true)
                .buttonStyle(.borderedProminent).tint(RiderTheme.action)
            if savedSpot != nil {
                Button {
                    recorder.chooseSpot(spot)
                    goToRecording()
                } label: {
                    Text("Выбрать для записи").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).tint(RiderTheme.accent).disabled(recorder.live != nil)
            }
        }.lagoonCard()
    }

    private var sessionActivity: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Мои сессии").font(.headline)
            if sessions.isEmpty {
                Text("Записей на этом споте пока нет.").foregroundStyle(.secondary)
            } else {
                LabeledContent("Всего", value: sessions.count.formatted())
                DisclosureGroup("Активность за последние 12 месяцев") {
                    SpotMonthChart(sessions: sessions).padding(.top, 10)
                }
                DisclosureGroup("Все сессии на споте") {
                    ForEach(sessions) { session in
                        NavigationLink {
                            SessionDetail(recorder: recorder, originalSession: session)
                        } label: {
                            Text(session.startedAt, format: .dateTime.day().month(.wide).year().hour().minute())
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 7)
                        }
                    }
                }
            }
        }.lagoonCard()
    }
}

private struct SpotRecords: View {
    @ObservedObject var recorder: SessionRecorder
    let sessions: [SessionSummary]

    private struct Record: Identifiable {
        let title: String
        let unit: String
        let approximate: Bool
        let best: (SessionSummary, Double)?
        var id: String { title }
    }

    private var records: [Record] {
        let rides = sessions.filter { $0.status == .finished && $0.setup?.sport.isRiding == true }
        let jumps = rides.flatMap { session in
            (session.jumpAnalysis?.candidates ?? []).compactMap { candidate -> (SessionSummary, LiveJumpEstimate)? in
                guard let estimate = session.liveEstimate(for: candidate),
                      estimate.isPhoneToss != true, estimate.isHandLift != true else { return nil }
                return (session, estimate)
            }
        }
        func bestJump(_ measure: (LiveJumpEstimate) -> Double?) -> (SessionSummary, Double)? {
            jumps.compactMap { pair in measure(pair.1).map { (pair.0, $0) } }.max { $0.1 < $1.1 }
        }
        let speeds = rides.compactMap { session in session.maxSpeedMetersPerSecond.map { (session, $0 * 3.6) } }
        return [
            Record(title: "Лучший прыжок", unit: "м", approximate: true, best: bestJump { $0.heightMeters }),
            Record(title: "Зависание", unit: "с", approximate: true, best: bestJump { $0.reportedAirtime }),
            Record(title: "Дистанция прыжка", unit: "м", approximate: true, best: bestJump { $0.distanceMeters }),
            Record(title: "Топ скорость", unit: "км/ч", approximate: false, best: speeds.max { $0.1 < $1.1 })
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Твои рекорды на споте").font(.headline)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                ForEach(records) { record in
                    if let (session, value) = record.best {
                        NavigationLink {
                            SessionDetail(recorder: recorder, originalSession: session)
                        } label: { tile(record, value: value) }.buttonStyle(.plain)
                    } else { tile(record, value: nil) }
                }
            }
        }.lagoonCard()
    }

    private func tile(_ record: Record, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text((record.approximate && value != nil ? "≈ " : "") + metric(value, unit: record.unit))
                .font(.title2.bold()).foregroundStyle(RiderTheme.accent).lineLimit(1).minimumScaleFactor(0.6)
            Text(record.title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .padding(10)
        .background(RiderTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct SpotMonthChart: View {
    let sessions: [SessionSummary]

    var body: some View {
        let calendar = Calendar.current
        let current = calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
        let months = (-11...0).compactMap { calendar.date(byAdding: .month, value: $0, to: current) }
        let counts = Dictionary(grouping: sessions.compactMap { calendar.dateInterval(of: .month, for: $0.startedAt)?.start }, by: { $0 })
        Chart(months, id: \.self) { month in
            BarMark(x: .value("Месяц", month, unit: .month), y: .value("Сессии", counts[month]?.count ?? 0))
                .foregroundStyle(RiderTheme.accent)
        }.frame(height: 150)
    }
}

private struct SpotRouteButton: View {
    @Environment(\.openURL) private var openURL
    let spot: RiderSpot
    var fullWidth = false
    @State private var routeUnavailable = false

    var body: some View {
        let title = fullWidth ? "Маршрут к споту" : "Построить маршрут"
        return Button(action: openRoute) {
            HStack(spacing: 8) {
                Image(systemName: "location.fill").accessibilityHidden(true)
                Text(spot.areaOnly == true ? "Показать район на карте" : title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(fullWidth ? .headline : .subheadline.weight(.semibold))
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: fullWidth ? 42 : 36)
            .fixedSize(horizontal: false, vertical: true)
        }
        .alert("Маршрут не открылся", isPresented: $routeUnavailable) {
            Button("ОК", role: .cancel) {}
        }
    }

    private func openRoute() {
        if spot.areaOnly == true, let url = spot.yandexURL {
            openURL(url) { opened in routeUnavailable = !opened }
        } else if let app = spot.routeAppURL, let web = spot.routeWebURL {
            openURL(app) { opened in
                if !opened { openURL(web) { routeUnavailable = !$0 } }
            }
        } else {
            routeUnavailable = true
        }
    }
}

private struct BestSpotsToday: View {
    @ObservedObject var recorder: SessionRecorder
    let goToRecording: () -> Void
    @AppStorage("rider.bestSpotRadius") private var radiusKilometers = 0.0
    @State private var radiusOrigin: CLLocation?
    @State private var editingRadius = false
    @State private var radiusDraft = ""
    @AppStorage("rider.bestSpotCountry") private var country = ""
    @AppStorage("rider.bestSpotRegion") private var region = ""
    @State private var choosingArea = false
    @State private var acceptsLocationSuggestion = true
    @State private var revision = 0
    @State private var completed: SearchResult?
    @State private var expandedWindows: Set<SpotForecast.Window> = []
    @State private var travelTimes: [RiderSpot: TravelTime] = [:]
    @State private var lastTravelOrigin: Date?

    private enum TravelTime {
        case estimated(String, provider: String)
        case unavailable
    }

    private struct TravelBatch: Hashable {
        let timestamp: Date?
        let spots: [RiderSpot]
        let revision: Int
    }

    private enum SearchArea: Equatable {
        case region(country: String, name: String)
        case radius(SpotForecast.SearchRadius, latitude: Double, longitude: Double)
    }

    private struct Search: Equatable {
        let area: SearchArea?
        let revision: Int
        let day: SpotForecast.RankingDay
        let dayStart: Date
    }

    private struct SearchResult {
        let search: Search
        let rankings: [SpotForecast.Ranking]
        let checked: Int
        let total: Int
        let timezone: TimeZone?
    }

    private var radius: SpotForecast.SearchRadius? {
        SpotForecast.SearchRadius(kilometers: radiusKilometers)
    }

    private var searchArea: SearchArea? {
        if let radius {
            guard recorder.locationAuthorized, let fix = radiusOrigin else { return nil }
            return .radius(radius, latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
        }
        return regions.contains(region) ? .region(country: activeCountry, name: region) : nil
    }

    private var countries: [String] {
        Set(recorder.spots.filter { $0.region != nil }.compactMap(\.catalogueCountry))
            .sorted { RiderSpot.countryName($0) < RiderSpot.countryName($1) }
    }
    private var activeCountry: String {
        if countries.contains(country) { return country }
        return countries.contains("RU") ? "RU" : countries.first ?? ""
    }
    private var regions: [String] {
        Set(recorder.spots.filter { $0.catalogueCountry == activeCountry }.compactMap(\.region)).sorted()
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            rankingList(now: context.date)
        }
        .sheet(isPresented: $choosingArea) {
            RiderForecastAreaSheet(catalogue: RiderSpotCatalogue(recorder.spots),
                                   selectedCountry: activeCountry, selectedRegion: region) { code, name in
                country = code
                region = name
            }
        }
    }

    private func rankingList(now: Date) -> some View {
        var calendar = Calendar.current
        if radius == nil, let completed, completed.search.area == searchArea, let timezone = completed.timezone {
            calendar.timeZone = timezone
        }
        let day = SpotForecast.RankingDay.forEveningSwitch(at: now, calendar: calendar)
        let search = Search(area: searchArea, revision: revision, day: day, dayStart: calendar.startOfDay(for: now))
        let result = completed.flatMap { $0.search == search ? $0 : nil }
        let origin = routeOrigin(at: now)
        let windows = day.visibleWindows(at: now, calendar: calendar)
        let visibleResults = (result?.rankings ?? []).filter { windows.contains($0.window) }
        let batch = TravelBatch(timestamp: origin?.timestamp, spots: routeTargets(for: visibleResults), revision: revision)
        return List {
            if let radius {
                LabeledContent("Радиус по прямой", value: radiusLabel(radius))
            } else {
                Button {
                    acceptsLocationSuggestion = false
                    choosingArea = true
                } label: {
                    LabeledContent("Страна и регион") {
                        VStack(alignment: .trailing, spacing: 3) {
                            if !activeCountry.isEmpty { Text(RiderSpot.countryName(activeCountry)) }
                            Text(regions.contains(region) ? region : "Выбрать регион")
                                .font(.footnote).foregroundStyle(RiderTheme.accent)
                        }.multilineTextAlignment(.trailing)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if search.area == nil {
                if radius != nil { locationRow(forRadius: true) }
                else if recorder.locating { ProgressView("Определяем регион") }
                else {
                    Button("Определить регион по GPS") {
                        acceptsLocationSuggestion = true
                        country = ""
                        region = ""
                        recorder.locateSpot()
                    }
                }
            } else if let result {
                if result.total == 0 {
                    Text(radius == nil ? "В этом регионе пока нет спотов." : "В этом радиусе нет спотов. Увеличьте радиус поиска.")
                } else if visibleResults.contains(where: { !$0.spots.isEmpty }) {
                    if origin == nil && !batch.spots.isEmpty {
                        locationRow()
                    }
                    ForEach(visibleResults) { ranking in
                        Section {
                            if let best = ranking.spots.first {
                                rankedLink(best, in: ranking.window, origin: origin)
                                if ranking.spots.count > 1 {
                                    DisclosureGroup("Другие споты в данном временном промежутке", isExpanded: expansion(for: ranking.window)) {
                                        ForEach(ranking.spots.dropFirst()) { item in
                                            rankedLink(item, in: ranking.window, origin: origin)
                                        }
                                    }
                                }
                            } else {
                                Text("Прогноз недоступен").foregroundStyle(.secondary)
                            }
                        } header: {
                            Text(ranking.window.title)
                                .font(.title2.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(RiderTheme.accent)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 6)
                        }
                    }
                } else {
                    Text(result.checked == 0 ? "Прогнозы не загрузились." : "Нет данных о ветре для выбранного времени.")
                }
                if result.total > 0 {
                    Text("Прогноз получен для \(result.checked) из \(result.total) спотов").font(.footnote)
                }
            } else {
                ProgressView("Сравниваем прогнозы")
            }
        }
        .scrollContentBackground(.hidden)
        .background(RiderTheme.canvas.ignoresSafeArea())
        .toolbar(.visible, for: .navigationBar)
        .navigationTitle(day.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    refreshForecast()
                } label: {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 36, minHeight: 44)
                }
                .accessibilityLabel("Обновить прогнозы и маршруты")
                Button {
                    radiusDraft = radius?.kilometers.formatted(.number.grouping(.never)) ?? ""
                    editingRadius = true
                } label: {
                    Label(radius.map(radiusLabel) ?? "Радиус", systemImage: "scope")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Радиус поиска")
                .accessibilityValue(radius.map(radiusLabel) ?? "Выключен")
            }
        }
        .sheet(isPresented: $editingRadius) { radiusEditor }
        .onAppear {
            if radiusOrigin == nil, let fix = recorder.usableFix { radiusOrigin = fix }
            if recorder.usableFix == nil && !recorder.locating &&
                (radius != nil || region.isEmpty || recorder.locationAuthorized) {
                recorder.locateSpot()
            }
        }
        .onChange(of: recorder.previewFix?.timestamp) {
            if radiusOrigin == nil, let fix = recorder.usableFix { radiusOrigin = fix }
        }
        .onChange(of: recorder.locationAuthorized) {
            if !recorder.locationAuthorized { radiusOrigin = nil }
        }
        .task(id: batch) {
            if let origin { await loadTravelTimes(origin: origin, spots: batch.spots) }
        }
        .task(id: recorder.previewFix?.timestamp) {
            guard radius == nil, acceptsLocationSuggestion, !choosingArea,
                  !regions.contains(region), let fix = recorder.usableFix else { return }
            let chosenCountry = country
            let chosenRegion = region
            let mark = try? await CLGeocoder().reverseGeocodeLocation(fix, preferredLocale: Locale(identifier: "ru_RU")).first
            guard !Task.isCancelled, acceptsLocationSuggestion, !choosingArea,
                  chosenCountry == country, chosenRegion == region else { return }
            if chosenCountry.isEmpty, let code = mark?.isoCountryCode, countries.contains(code) { country = code }
            let names = [mark?.administrativeArea, mark?.locality].compactMap { $0?.lowercased() }
            if mark?.isoCountryCode == activeCountry,
               let match = regions.first(where: { r in names.contains { $0.contains(r.lowercased()) } }) {
                region = match
            } else if let nearby = nearbySpot(fix, within: 80000, country: country.isEmpty ? nil : country) {
                country = nearby.catalogueCountry ?? activeCountry
                region = nearby.region ?? ""
            }
        }
        .task(id: search) { await compare(search, relativeTo: now) }
    }

    private func refreshForecast() {
        if radius != nil, let fix = recorder.usableFix { radiusOrigin = fix }
        travelTimes.removeAll()
        lastTravelOrigin = nil
        revision += 1
        if (recorder.locationAuthorized || radius != nil) && !recorder.locating { recorder.locateSpot() }
    }

    private func radiusLabel(_ radius: SpotForecast.SearchRadius) -> String {
        radius.kilometers.formatted() + " км"
    }

    private var radiusEditor: some View {
        let draft = SpotForecast.SearchRadius(text: radiusDraft)
        return NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Например, 200", text: $radiusDraft)
                            .keyboardType(.decimalPad)
                            .accessibilityLabel("Радиус в километрах")
                        Text("км").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Расстояние по прямой от вашей геопозиции. В поиск входят споты из соседних регионов.")
                }
                if radius != nil {
                    Button("Искать по региону") {
                        radiusKilometers = 0
                        editingRadius = false
                        if region.isEmpty && !recorder.locating { recorder.locateSpot() }
                    }
                }
            }
            .navigationTitle("Радиус поиска")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { editingRadius = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Применить") {
                        guard let draft else { return }
                        radiusOrigin = recorder.usableFix
                        radiusKilometers = draft.kilometers
                        editingRadius = false
                        if radiusOrigin == nil && !recorder.locating { recorder.locateSpot() }
                    }
                    .disabled(draft == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func rankedLink(_ item: SpotForecast.RankedSpot, in window: SpotForecast.Window, origin: CLLocation?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                SpotDetailView(recorder: recorder, original: item.spot, goToRecording: goToRecording)
            } label: {
                let weather = item.weather
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.spot.name).font(.headline)
                    ForecastWindPill(text: weather.windLevel.description, level: weather.windLevel)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { windMetrics(weather) }
                        VStack(alignment: .leading, spacing: 6) { windMetrics(weather) }
                    }
                    if let temperature = weather.meanTemperature {
                        Text("Средняя температура " + metric(temperature, unit: "°C", digits: 0))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if weather.hours < window.forecastHours.count {
                        Text("Прогноз за \(weather.hours) из \(window.forecastHours.count) ч")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if weather.thunder { Label("В прогнозе гроза", systemImage: "cloud.bolt.rain").font(.caption) }
                    if item.spot.areaOnly == true { Text("Ориентир района").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            travelRow(for: item.spot, origin: origin)
        }
        .padding(.vertical, 4)
    }

    private func travelRow(for spot: RiderSpot, origin: CLLocation?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            travelText(for: spot, origin: origin)
            SpotRouteButton(spot: spot)
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .tint(RiderTheme.accent)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RiderTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(RiderTheme.accent.opacity(0.38))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func travelText(for spot: RiderSpot, origin: CLLocation?) -> some View {
        if spot.areaOnly == true {
            Text("Точка старта уточняется")
        } else if let origin {
            switch lastTravelOrigin == origin.timestamp ? travelTimes[spot] : nil {
            case .estimated(let label, let provider):
                VStack(alignment: .leading, spacing: 2) {
                    Text("До спота: около \(label)")
                    Text(provider).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            case .unavailable:
                Text("Время в пути недоступно")
            case nil:
                Text("Считаем дорогу…")
            }
        } else {
            Text("Нужна геопозиция")
        }
    }

    @ViewBuilder private func locationRow(forRadius: Bool = false) -> some View {
        if recorder.locating {
            ProgressView(forRadius ? "Определяем центр поиска" : "Уточняем геопозицию для расчёта дороги")
        } else if recorder.authorization == .denied || recorder.authorization == .restricted {
            Text(forRadius ? "Для поиска по радиусу разрешите Rider доступ к геопозиции в настройках iPhone."
                           : "Для расчёта дороги разрешите Rider доступ к геопозиции в настройках iPhone.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Button(forRadius ? "Определить геопозицию для поиска" : "Определить геопозицию для расчёта дороги",
                   action: recorder.locateSpot)
        }
    }

    private func routeOrigin(at now: Date) -> CLLocation? {
        guard recorder.locationAuthorized, let fix = recorder.previewFix,
              abs(fix.timestamp.timeIntervalSince(now)) <= 5 * 60 else { return nil }
        return fix
    }

    private func expansion(for window: SpotForecast.Window) -> Binding<Bool> {
        Binding(get: { expandedWindows.contains(window) }, set: { expanded in
            if expanded { expandedWindows.insert(window) }
            else { expandedWindows.remove(window) }
        })
    }

    private func routeTargets(for rankings: [SpotForecast.Ranking]) -> [RiderSpot] {
        var seen: Set<UUID> = []
        return rankings.flatMap { ranking in
            ranking.spots.prefix(expandedWindows.contains(ranking.window) ? ranking.spots.count : 1)
        }.map(\.spot).filter { $0.areaOnly != true && seen.insert($0.id).inserted }
    }

    @MainActor private func loadTravelTimes(origin: CLLocation, spots: [RiderSpot]) async {
        if lastTravelOrigin != origin.timestamp {
            travelTimes = [:]
            lastTravelOrigin = origin.timestamp
        }
        let pending = spots.filter { travelTimes[$0] == nil }
        guard !pending.isEmpty, !Task.isCancelled else { return }

        if RiderCommunity.endpoint != nil {
            let matrix = try? await RiderCommunity.routeDurations(latitude: origin.coordinate.latitude,
                                                                  longitude: origin.coordinate.longitude, to: pending)
            guard !Task.isCancelled, lastTravelOrigin == origin.timestamp else { return }
            if let matrix {
                for (spot, seconds) in zip(pending, matrix) {
                    if let label = seconds.flatMap(SpotRoadTravel.durationLabel) {
                        travelTimes[spot] = .estimated(label, provider: "Яндекс Карты")
                    }
                }
            }
        }

        let source = MKMapItem(placemark: MKPlacemark(coordinate: origin.coordinate))
        for spot in pending {
            guard !Task.isCancelled else { return }
            if travelTimes[spot] != nil { continue }
            let destination = CLLocationCoordinate2D(latitude: spot.latitude, longitude: spot.longitude)
            let request = MKDirections.Request()
            request.source = source
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination))
            request.transportType = .automobile
            let directions = MKDirections(request: request)
            let time = await withTaskCancellationHandler {
                try? await directions.calculateETA().expectedTravelTime
            } onCancel: {
                directions.cancel()
            }
            guard !Task.isCancelled, lastTravelOrigin == origin.timestamp else { return }
            travelTimes[spot] = time.flatMap(SpotRoadTravel.durationLabel)
                .map { .estimated($0, provider: "Apple Maps") } ?? .unavailable
        }
    }

    @ViewBuilder private func windMetrics(_ weather: SpotForecast.WindowSummary) -> some View {
        windMetric("Скорость ветра", speed: weather.meanWind, level: weather.windLevel)
        windMetric("Порывы до", speed: weather.maxGust, level: weather.gustLevel ?? .calm)
    }

    private func windMetric(_ label: String, speed: Double?, level: SpotForecast.WindLevel) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            ForecastWindPill(text: metric(speed, unit: "м/с"), level: level).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func nearbySpot(_ fix: CLLocation, within radius: Double, country: String?) -> RiderSpot? {
        recorder.spots.compactMap { spot -> (RiderSpot, Double)? in
            guard spot.region != nil, country == nil || spot.catalogueCountry == country else { return nil }
            let meters = fix.distance(from: CLLocation(latitude: spot.latitude, longitude: spot.longitude))
            return meters <= radius ? (spot, meters) : nil
        }.min(by: { $0.1 < $1.1 })?.0
    }

    @MainActor private func compare(_ search: Search, relativeTo now: Date) async {
        guard let area = search.area else { return }
        let candidates: [RiderSpot]
        switch area {
        case .region(let country, let region):
            candidates = recorder.spots.filter { spot in
                if let name = spot.region { return name == region && spot.catalogueCountry == country }
                return nearbySpot(CLLocation(latitude: spot.latitude, longitude: spot.longitude),
                                  within: 30000, country: nil).map {
                    $0.region == region && $0.catalogueCountry == country
                } ?? false
            }
        case .radius(let radius, let latitude, let longitude):
            let origin = CLLocation(latitude: latitude, longitude: longitude)
            candidates = recorder.spots.filter { spot in
                let location = CLLocation(latitude: spot.latitude, longitude: spot.longitude)
                return radius.contains(distanceMeters: origin.distance(from: location))
            }
        }
        let forecasts = await SpotForecast.fetchAvailable(for: candidates, refresh: search.revision > 0)
        guard !Task.isCancelled else { return }
        completed = SearchResult(search: search,
                                 rankings: SpotForecast.rankings(for: search.day, relativeTo: now, forecasts: forecasts),
                                 checked: forecasts.count, total: candidates.count,
                                 timezone: forecasts.first.flatMap { TimeZone(identifier: $0.1.timezone) })
    }
}

private extension SpotForecast {
    static func fetchAvailable(for spots: [RiderSpot], refresh: Bool = false) async -> [(RiderSpot, SpotForecast)] {
        var forecasts: [(RiderSpot, SpotForecast)] = []
        for offset in stride(from: 0, to: spots.count, by: 4) {
            if Task.isCancelled { break }
            let batch = spots[offset..<min(offset + 4, spots.count)]
            await withTaskGroup(of: (RiderSpot, SpotForecast?).self) { group in
                for spot in batch { group.addTask { (spot, try? await fetch(for: spot, refresh: refresh)) } }
                for await (spot, forecast) in group {
                    if let forecast { forecasts.append((spot, forecast)) }
                }
            }
        }
        return forecasts
    }

    static func fetch(for spot: RiderSpot, refresh: Bool = false) async throws -> SpotForecast {
        guard let url = requestURL(for: spot) else { throw URLError(.badURL) }
        let policy: URLRequest.CachePolicy = refresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: policy, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

private struct RiderForecastAreaSheet: View {
    @Environment(\.dismiss) private var dismiss
    let catalogue: RiderSpotCatalogue
    let selectedCountry: String
    let selectedRegion: String
    let choose: (String, String) -> Void
    @State private var search = ""
    @State private var navigation = SpotCatalogueNavigation()

    private var matchingCountries: [RiderSpotCatalogue.Country] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalogue.countries.filter { country in
            query.isEmpty || country.name.localizedStandardContains(query)
                || country.regions.contains { $0.id.localizedStandardContains(query) }
        }
    }

    var body: some View {
        NavigationStack {
            SpotCataloguePane(navigation: $navigation) {
                if case let .regions(code) = navigation.page {
                    List {
                        if let country = catalogue.countries.first(where: { $0.id == code }) {
                            regionRows(in: country)
                        }
                    }
                } else {
                    countryList
                        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                                    prompt: "Страна или регион")
                }
            }
            .navigationTitle("Страна и регион")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }.tint(RiderTheme.accent)
    }

    private var countryList: some View {
        let codes = Set(matchingCountries.map(\.id))
        let regional = catalogue.regionalCountries.filter { codes.contains($0.id) }
        let others = catalogue.internationalCountries.filter { codes.contains($0.id) }
        return List {
            if search.isEmpty && !selectedRegion.isEmpty {
                Button("Сбросить выбор") { choose("", ""); dismiss() }
            }
            if codes.isEmpty {
                Text("Страны и регионы не найдены").foregroundStyle(.secondary)
            }
            if !regional.isEmpty {
                Section("Споты СНГ") { SpotCountryRows(countries: regional) { navigation.move(to: $0) } }
            }
            if !others.isEmpty {
                Section("Зарубежные споты") { SpotCountryRows(countries: others) { navigation.move(to: $0) } }
            }
        }
    }

    private func regionRows(in country: RiderSpotCatalogue.Country) -> some View {
        ForEach(country.regions) { region in
            let selected = selectedCountry == country.id && selectedRegion == region.id
            Button {
                choose(country.id, region.id)
                dismiss()
            } label: {
                HStack {
                    Text(region.id)
                    Spacer()
                    if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                }.contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct SpotWeather: View {
    let spot: RiderSpot
    let editShore: (() -> Void)?
    @State private var forecast: SpotForecast?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Прогноз ветра").font(.headline)
            if spot.waterBearing == nil, let editShore {
                Button("Указать направление к воде", action: editShore).font(.caption)
            }
            if let forecast {
                let hours = forecast.hours(near: Date())
                if hours.isEmpty {
                    Text("На ближайшее время прогноза нет.").foregroundStyle(.secondary)
                } else {
                    let clock = localClock(timezone: forecast.timezone)
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(Array(hours.prefix(24))) { hour in
                                VStack(spacing: 6) {
                                    Text(clock.string(from: hour.time)).font(.caption.weight(.medium))
                                    let wind = hour.speed * SessionWind.metersPerSecondPerKnot
                                    ForecastWindPill(text: "Ветер " + metric(wind, unit: "м/с"), level: .average(wind))
                                    if let knots = hour.gust {
                                        let gust = knots * SessionWind.metersPerSecondPerKnot
                                        ForecastWindPill(text: "Порывы " + metric(gust, unit: "м/с"), level: .gust(gust))
                                    } else {
                                        Text("Порывы —").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Label(hour.condition.name, systemImage: hour.condition.icon).font(.caption2)
                                    Text(SpotForecast.compass(hour.direction) + " " + SpotForecast.windArrow(hour.direction) + " · " + metric(hour.temperature, unit: "°C", digits: 0))
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if hour.speed > 0, let shore = SpotForecast.shoreWind(from: hour.direction, waterBearing: spot.waterBearing) {
                                        Text(shore).font(.caption2.weight(.semibold)).foregroundStyle(RiderTheme.accent)
                                    }
                                }.padding(9)
                                    .frame(minWidth: 86)
                                    .background(RiderTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }.scrollIndicators(.hidden)
                }
            } else if failed {
                Text("Прогноз не загрузился.").foregroundStyle(.secondary)
                Button("Повторить") { retry += 1 }
            } else {
                ProgressView("Загружаем прогноз")
            }
            if let link = spot.windyLink { Link("Windy.app", destination: link).font(.caption) }
        }.lagoonCard()
        .task(id: "\(spot.latitude),\(spot.longitude),\(retry)") { await load() }
    }

    private func localClock(timezone: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.timeZone = TimeZone(identifier: timezone) ?? TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "dd.MM HH:mm"
        return formatter
    }

    @MainActor private func load() async {
        forecast = nil
        failed = false
        do {
            let decoded = try await SpotForecast.fetch(for: spot)
            try Task.checkCancellation()
            forecast = decoded
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

private struct SpotGallery: View {
    let spotID: UUID
    let relatedIDs: [UUID]
    @State private var chosen: [PhotosPickerItem] = []
    @State private var items: [URL] = []
    @State private var photoError = false
    @State private var importing = false
    @State private var zoom: URL?
    @State private var removingPicture = false
    private let cap = 6

    private var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("SpotPhotos", isDirectory: true)
            .appendingPathComponent(spotID.uuidString, isDirectory: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Фотографии").font(.headline)
            if !items.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(items, id: \.self) { file in
                            if let image = UIImage(contentsOfFile: file.path) {
                                Button { zoom = file } label: {
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: 178, height: 112).clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain).accessibilityLabel("Открыть фотографию спота")
                            }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            if items.count < cap {
                PhotosPicker(selection: $chosen, maxSelectionCount: max(1, cap - items.count), matching: .images) {
                    Label("Добавить фото", systemImage: "photo")
                }.disabled(importing)
            }
            if importing { ProgressView("Сохраняем фото") }
            if photoError { Text("Не удалось сохранить или убрать фото.").foregroundStyle(.secondary).font(.footnote) }
        }
        .lagoonCard()
        .onAppear(perform: reload)
        .onChange(of: chosen) { _, picks in
            guard !picks.isEmpty else { return }
            importing = true
            Task { await importPhotos(picks) }
        }
        .sheet(isPresented: Binding(get: { zoom != nil }, set: { if !$0 { zoom = nil } })) {
            NavigationStack {
                if let zoom, let image = UIImage(contentsOfFile: zoom.path) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(RiderTheme.canvas.ignoresSafeArea())
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(role: .destructive) { removingPicture = true } label: {
                                    Image(systemName: "trash").accessibilityLabel("Убрать фото со спота")
                                }
                            }
                            ToolbarItem(placement: .confirmationAction) { Button("Готово") { self.zoom = nil } }
                        }
                        .confirmationDialog("Убрать фото со спота?", isPresented: $removingPicture) {
                            Button("Убрать фото", role: .destructive) { remove(zoom) }
                        }
                }
            }
        }
    }

    private func reload() {
        let folders = [directory] + relatedIDs.map { directory.deletingLastPathComponent().appendingPathComponent($0.uuidString, isDirectory: true) }
        items = folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.pathExtension == "jpg" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func remove(_ picture: URL) {
        photoError = false
        do {
            try FileManager.default.removeItem(at: picture)
            zoom = nil
            reload()
        } catch {
            photoError = true
            zoom = nil
        }
    }

    @MainActor private func importPhotos(_ picks: [PhotosPickerItem]) async {
        defer {
            reload()
            chosen = []
            importing = false
        }
        photoError = false
        for pick in picks.prefix(max(0, cap - items.count)) {
            do {
                guard let data = try await pick.loadTransferable(type: Data.self), data.count <= 35_000_000,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                          kCGImageSourceThumbnailMaxPixelSize: 1400
                      ] as CFDictionary),
                      let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.83) else {
                    photoError = true
                    continue
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let prefix = Int(Date().timeIntervalSince1970 * 1000)
                let file = directory.appendingPathComponent("\(prefix)-\(UUID()).jpg")
                try jpeg.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { photoError = true }
        }
    }
}
