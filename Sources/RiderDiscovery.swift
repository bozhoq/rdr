import SwiftUI
import CoreLocation

struct RiderDirectory: Decodable {
    var people: [RiderPerson]
    var nearby: [RiderPerson]
    var following: [RiderPerson]? = nil
    var followers: [RiderPerson]? = nil
}
private struct DirectoryInput: Encodable {
    var query = ""
    var lat: Double?
    var lon: Double?
    var mentions: Bool? = nil
}
private func directory(_ input: DirectoryInput) async throws -> RiderDirectory {
    try await RiderCommunity.decode("people/search", method: "POST", body: JSONEncoder().encode(input))
}

enum RiderSearch {
    static func query(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.drop(while: { $0 == "@" }).prefix(100))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func matches(_ rider: RiderPerson, query: String) -> Bool {
        query.isEmpty || rider.name.localizedStandardContains(query) ||
            rider.username?.localizedStandardContains(query) == true
    }
}

struct RiderGlobalSearchSection<Row: View>: View {
    let query: String
    let excluding: Set<String>
    @ViewBuilder let row: (RiderPerson) -> Row
    @State private var response: (query: String, people: [RiderPerson])?
    @State private var failedQuery: String?

    var body: some View {
        if !query.isEmpty {
            Section("Глобальный поиск") {
                if response?.query == query, let response {
                    let people = response.people.filter { !excluding.contains($0.id) }
                    if people.isEmpty {
                        Text("Других совпадений нет").foregroundStyle(.secondary)
                    } else {
                        Text("Возможно, вы искали:").font(.subheadline).foregroundStyle(.secondary)
                        ForEach(people) { row($0) }
                    }
                } else if failedQuery == query {
                    Button("Повторить поиск") { Task { await load(query) } }
                } else {
                    ProgressView().task(id: query) { await load(query) }
                }
            }
        }
    }

    @MainActor private func load(_ query: String) async {
        failedQuery = nil
        do {
            try await Task.sleep(for: .milliseconds(250))
            let result = try await directory(DirectoryInput(query: query))
            try Task.checkCancellation()
            response = (query, result.people)
        } catch {
            if !Task.isCancelled { failedQuery = query }
        }
    }
}

struct RiderMentionSuggestions: View {
    @Binding private var text: String
    let limit: Int
    @State private var result: (query: String, page: RiderDirectory)?
    @State private var failedQuery: String?

    private struct SuggestionGroup: Identifiable {
        let title: String
        let people: [RiderPerson]
        var id: String { title }
    }

    private static let pattern = #"(?<![A-Za-z0-9_.+@])@[A-Za-z0-9_]{1,24}\z"#
    private static func token(in text: String) -> Range<String.Index>? {
        text.range(of: pattern, options: .regularExpression)
    }

    @ViewBuilder static func forText(_ text: Binding<String>, editing: Bool, limit: Int) -> some View {
        if editing && token(in: text.wrappedValue) != nil {
            RiderMentionSuggestions(text: text, limit: limit)
        }
    }

    private var token: Range<String.Index>? { Self.token(in: text) }
    private var query: String? { token.map { String(text[$0].dropFirst()).lowercased() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let query, let result, result.query == query {
                let groups = [
                    SuggestionGroup(title: "Подписки", people: result.page.following ?? []),
                    SuggestionGroup(title: "Подписчики", people: result.page.followers ?? []),
                    SuggestionGroup(title: "Глобальный поиск", people: result.page.people)
                ].filter { !$0.people.isEmpty }
                if groups.isEmpty {
                    Text("Нет совпадений").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Возможно, вы искали:").font(.caption.weight(.semibold))
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(groups) { group in
                                Text(group.title).font(.caption2).foregroundStyle(.secondary)
                                ForEach(group.people) { person in candidate(person, query: query) }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 116)
                }
            } else if let query, failedQuery == query {
                Text("Подсказки недоступны").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .task(id: query) {
            guard let query else { return }
            failedQuery = nil
            do {
                try await Task.sleep(for: .milliseconds(200))
                let page = try await directory(DirectoryInput(query: query, mentions: true))
                try Task.checkCancellation()
                result = (query, page)
            } catch {
                if !Task.isCancelled { failedQuery = query }
            }
        }
    }

    private func candidate(_ person: RiderPerson, query: String) -> some View {
        Button {
            guard self.query == query, let token, let username = person.username else { return }
            var updated = text
            updated.replaceSubrange(token, with: "@" + username + " ")
            if updated.count <= limit { text = updated }
        } label: {
            HStack(spacing: 6) {
                RiderAvatar(photo: person.avatar ?? Data(), size: 21).accessibilityHidden(true)
                Text(person.handle).fontWeight(.semibold)
                Text(person.name).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .font(.caption)
            .lineLimit(1)
            .frame(minHeight: 44)
            .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct RiderPeopleEntry: View {
    @ObservedObject var recorder: SessionRecorder

    var body: some View {
        NavigationLink {
            RiderPeopleView(recorder: recorder)
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(RiderTheme.accent)
                .frame(width: 44, height: 44)
                .background(RiderTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Найти райдеров")
    }
}

private struct RiderPeopleView: View {
    @ObservedObject var recorder: SessionRecorder
    @State private var query = ""
    @State private var page: RiderDirectory?
    @State private var useArea = false
    @State private var error: String?
    @Environment(\.openURL) private var openURL
    @AppStorage("rider.accountID") private var accountID = ""
    @State private var checkingInvite = false
    @State private var inviteError: String?
    private var input: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var fix: CLLocationCoordinate2D? { useArea ? recorder.usableFix?.coordinate : nil }
    private var coarseLat: Double? { fix.map { ($0.latitude * 10).rounded()/10 } }
    private var coarseLon: Double? { fix.map { ($0.longitude * 10).rounded()/10 } }
    private var searchKey: String { "\(input)|\(coarseLat ?? 999)|\(coarseLon ?? 999)" }

    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("Повторить поиск") { Task { await load() } }
            }
            if input.isEmpty {
                Text("Публичный профиль можно найти по нику или @юзернейму.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let url = telegramInvite {
                    Section {
                        Button {
                            Task { await shareInvite(url) }
                        } label: { Label("Пригласить через Telegram", systemImage: "paperplane.fill") }
                        .disabled(checkingInvite)
                        if let inviteError { Text(inviteError).font(.footnote).foregroundStyle(.secondary) }
                    } header: { Text("Знакомые") } footer: {
                        Text("Выбери знакомого в Telegram и отправь ссылку на свой профиль Rider.")
                    }
                }
                Section {
                    if !useArea {
                        Button { useArea = true; recorder.locateSpot() } label: { Label("Найти райдеров поблизости", systemImage: "location") }
                    } else if !recorder.locationAuthorized || fix == nil {
                        Text("Нужна геопозиция iPhone. Разреши доступ к ней в настройках или обнови местоположение.")
                        Button("Обновить геопозицию") { recorder.locateSpot() }
                    } else if let page {
                        rows(page.nearby)
                        if page.nearby.isEmpty { Text("Пока нет райдеров с публикациями поблизости").foregroundStyle(.secondary) }
                    }
                } header: { Text("Рядом") } footer: {
                    Text("По геометкам публичных постов за 90 дней, примерно в 60 км от тебя. Сервер получает округлённые координаты для этого поиска.")
                }
            }
            if let page {
                Section(input.isEmpty ? "Рекомендованные райдеры" : "Глобальный поиск") {
                    rows(page.people)
                    if page.people.isEmpty { Text("Никого не найдено").foregroundStyle(.secondary) }
                }
            } else if error == nil { ProgressView() }
        }
        .navigationTitle("Найти райдеров").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Ник или @юзернейм")
        .task(id: searchKey) { await load() }
    }
    @ViewBuilder private func rows(_ people: [RiderPerson]) -> some View {
        ForEach(people) { p in
            NavigationLink { RiderPublicProfileView(id: p.id) } label: {
                RiderPostHeader(author: p.name, username: p.username, avatar: p.avatar, premium: p.premium)
            }
        }
    }
    private var telegramInvite: URL? {
        guard !RiderCommunity.usesLANTrust, let endpoint = RiderCommunity.endpoint,
              accountID.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else { return nil }
        let invite = endpoint.appendingPathComponent("riders").appendingPathComponent(accountID).appendingPathComponent("invite")
        var share = URLComponents()
        share.scheme = "https"
        share.host = "t.me"
        share.path = "/share/url"
        share.queryItems = [
            URLQueryItem(name: "url", value: invite.absoluteString),
            URLQueryItem(name: "text", value: "Найди меня в Rider 🌊")
        ]
        return share.url
    }

    @MainActor private func shareInvite(_ url: URL) async {
        checkingInvite = true
        inviteError = nil
        defer { checkingInvite = false }
        do {
            let profile = try await RiderCommunity.request("me").mine?.profile
            guard let profile, profile.publicProfile ?? true else {
                inviteError = "Включи «Публичный профиль» в настройках Райдер, чтобы поделиться ссылкой."
                return
            }
            openURL(url)
        } catch {
            inviteError = "Не удалось проверить профиль. Попробуй ещё раз."
        }
    }

    @MainActor private func load() async {
        page = nil
        error = nil
        let next = DirectoryInput(query: input, lat: coarseLat, lon: coarseLon)
        do {
            if !input.isEmpty { try await Task.sleep(for: .milliseconds(280)) }
            let response = try await directory(next)
            try Task.checkCancellation()
            page = response
        } catch { if !Task.isCancelled { self.error = "Не удалось получить список райдеров." } }
    }
}
