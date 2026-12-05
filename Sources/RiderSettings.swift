import AuthenticationServices
import SwiftUI
import AudioToolbox

struct RiderReportTarget: Identifiable {
    let kind: String
    let id: String

    init(_ kind: String, _ id: String) {
        self.kind = kind
        self.id = id
    }

    init(_ kind: String, _ id: UUID) { self.init(kind, id.uuidString.lowercased()) }
}

struct RiderReportSheet: View {
    private enum Reason: String, CaseIterable, Identifiable {
        case abuse, spam, sexual, violence, other
        var id: String { rawValue }
        var title: String {
            switch self {
            case .abuse: "Оскорбления или травля"
            case .spam: "Спам или мошенничество"
            case .sexual: "Сексуальный контент"
            case .violence: "Угрозы или насилие"
            case .other: "Другое"
            }
        }
    }

    let target: RiderReportTarget
    @Environment(\.dismiss) private var dismiss
    @State private var reason: Reason = .abuse
    @State private var detail = ""
    @State private var sending = false
    @State private var sent = false
    @State private var error = false

    var body: some View {
        NavigationStack {
            if sent {
                ContentUnavailableView("Жалоба отправлена", systemImage: "checkmark.circle",
                                       description: Text("Команда Rider проверит жалобу."))
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            } else {
                Form {
                    Picker("Причина", selection: $reason) {
                        ForEach(Reason.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    TextField("Подробности (необязательно)", text: $detail, axis: .vertical)
                        .lineLimit(2...4)
                        .onChange(of: detail) { _, value in
                            if value.count > 500 { detail = String(value.prefix(500)) }
                        }
                    if error { Text("Не удалось отправить жалобу. Попробуй ещё раз.").foregroundStyle(.secondary) }
                    Button("Отправить жалобу") { Task { await send() } }.disabled(sending)
                }
                .navigationTitle("Пожаловаться")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @MainActor private func send() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        do {
            let body = try JSONEncoder().encode(["kind": target.kind, "subject": target.id,
                                                 "reason": reason.rawValue, "detail": detail])
            let reply: [String: Bool] = try await RiderCommunity.decode("safety/reports", method: "POST", body: body)
            sent = reply["reported"] == true
            error = !sent
        } catch { self.error = true }
    }
}

struct RiderSafetyMenu: View {
    static let blocksChanged = Notification.Name("RiderBlocksChanged")
    let target: RiderReportTarget
    var rider: String? = nil
    var onBlock: () -> Void = {}
    @State private var reporting = false
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        Menu {
            Button("Пожаловаться", systemImage: "flag") { reporting = true }
            if rider != nil {
                Button("Заблокировать райдера", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                    confirming = true
                }
            }
        } label: {
            RiderCompactAction(icon: "ellipsis")
        }
        .accessibilityLabel("Пожаловаться или открыть действия")
        .sheet(isPresented: $reporting) { RiderReportSheet(target: target) }
        .confirmationDialog("Заблокировать райдера?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Заблокировать", role: .destructive) { Task { await block() } }
        } message: {
            Text("Вы перестанете видеть друг друга в Rider и обмениваться сообщениями. Блокировку можно снять в настройках.")
        }
        .alert("Не удалось заблокировать райдера", isPresented: $failed) { Button("Готово", role: .cancel) {} }
    }

    @MainActor private func block() async {
        guard let rider else { return }
        do {
            let result: [String: Bool] = try await RiderCommunity.decode("safety/blocks/" + rider, method: "PUT")
            if result["blocked"] == true {
                NotificationCenter.default.post(name: Self.blocksChanged, object: nil)
                onBlock()
            }
            else { failed = true }
        } catch { failed = true }
    }
}

struct RiderBlockedAccounts: View {
    private struct Blocked: Decodable, Identifiable {
        let id: String
        let name: String
        let username: String?
    }

    @State private var people: [Blocked] = []
    @State private var loading = true
    @State private var failed = false
    @State private var updating: String?

    var body: some View {
        List {
            if loading { ProgressView() }
            else if people.isEmpty && !failed { Text("Заблокированных райдеров пока нет.").foregroundStyle(.secondary) }
            ForEach(people) { person in
                HStack {
                    VStack(alignment: .leading) {
                        Text(person.name).fontWeight(.semibold)
                        if let handle = person.username { Text("@" + handle).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Button("Разблокировать") { Task { await unblock(person) } }.disabled(updating != nil)
                }
            }
            if failed { Button("Повторить загрузку") { Task { await load() } } }
        }
        .navigationTitle("Заблокированные")
        .task { await load() }
        .refreshable { await load() }
    }

    @MainActor private func load() async {
        defer { loading = false }
        do { people = try await RiderCommunity.decode("safety/blocks"); failed = false }
        catch { failed = true }
    }

    @MainActor private func unblock(_ person: Blocked) async {
        updating = person.id
        defer { updating = nil }
        do {
            let result: [String: Bool] = try await RiderCommunity.decode("safety/blocks/" + person.id, method: "DELETE")
            if result["blocked"] == false {
                people.removeAll { $0.id == person.id }
                NotificationCenter.default.post(name: RiderSafetyMenu.blocksChanged, object: nil)
            }
            else { failed = true }
        } catch { failed = true }
    }
}

enum RiderAppearance: String, CaseIterable {
    case lagoon, system, light, dark
    var title: String {
        switch self { case .lagoon: return "Лагуна"; case .system: return "Как на iPhone"; case .light: return "Светлая"; case .dark: return "Тёмная" }
    }
}
struct RiderAppearanceSettings: View {
    @AppStorage("rider.appearance") private var theme = RiderAppearance.lagoon
    @AppStorage("rider.textSize") private var size = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    private var chatStyle = RiderChatStyle()

    var body: some View {
        Form {
            Section("Тема приложения") {
                ForEach(RiderAppearance.allCases, id: \.self) { option in
                    Button { theme = option } label: {
                        HStack {
                            Circle().fill(swatch(option)).frame(width: 22, height: 22).overlay { Circle().stroke(.secondary.opacity(0.4)) }
                            Text(option.title).foregroundStyle(.primary)
                            Spacer()
                            if theme == option { Image(systemName: "checkmark.circle.fill").foregroundStyle(RiderTheme.accent) }
                        }
                    }.accessibilityAddTraits(theme == option ? .isSelected : [])
                }
            }
            Section {
                wallpapers
            } header: {
                Text("Фон чата")
            } footer: {
                Text("Выбор сохраняется отдельно для каждой темы.")
            }
            Picker("Размер текста", selection: $size) {
                Text("Как на iPhone").tag(0)
                Text("Компактный").tag(1)
                Text("Обычный").tag(2)
                Text("Крупный").tag(3)
                Text("Очень крупный").tag(4)
            }
            Section("Предпросмотр") {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Каталка в Межводном", systemImage: "water.waves").font(.headline)
                    Text("Ветер 8 м/с · 2 часа на воде").font(.body)
                }.padding(.vertical, 6)
                .listRowBackground(theme == .lagoon ? RiderTheme.surface : Color(uiColor: .secondarySystemGroupedBackground))
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme == .lagoon ? RiderTheme.canvas : Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Оформление").navigationBarTitleDisplayMode(.inline)
    }
    private var wallpapers: some View {
        let selection = chatStyle.selection
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top),
                                          count: typeSize.isAccessibilitySize ? 1 : 3), spacing: 12) {
            ForEach(chatStyle.options) { wallpaper in
                let selected = selection.wrappedValue == wallpaper
                Button {
                    selection.wrappedValue = wallpaper
                } label: {
                    VStack(spacing: 6) {
                        RiderChatBackdrop(wallpaper: wallpaper, dark: chatStyle.isDark)
                            .frame(height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(selected ? RiderTheme.accent : .primary.opacity(0.10),
                                                  lineWidth: selected ? 2 : 1)
                            }
                            .overlay(alignment: .topTrailing) {
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.white, RiderTheme.action)
                                        .padding(5)
                                        .accessibilityHidden(true)
                                }
                            }
                        Text(wallpaper.title)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(.vertical, 4)
    }

    private func swatch(_ theme: RiderAppearance) -> Color {
        switch theme { case .lagoon: return .teal; case .system: return .gray; case .light: return .white; case .dark: return .black }
    }
}
enum RiderAlertKind: String, CaseIterable {
    case message, sos, reply, comment, mention, follow, reaction, repost, sound, vibrate, preview
    var title: String {
        switch self {
        case .message: return "Сообщения"
        case .sos: return "Сигналы SOS рядом"
        case .reply: return "Ответы на ваши комментарии"
        case .comment: return "Комментарии под постами"
        case .mention: return "Упоминания в публикациях"
        case .follow: return "Новые подписчики"
        case .reaction: return "Шаки"
        case .repost: return "Репосты"
        case .sound: return "Звук"
        case .vibrate: return "Вибрация в приложении"
        case .preview: return "Показывать имя в уведомлении"
        }
    }
    var enabled: Bool { UserDefaults.standard.object(forKey: "rider.alert." + rawValue) as? Bool ?? true }
    static var values: [String:Bool] { Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue,$0.enabled) }) }
}
private struct RiderAlertRow: View {
    let kind: RiderAlertKind
    @AppStorage private var value: Bool
    init(_ kind: RiderAlertKind) {
        self.kind = kind
        _value = AppStorage(wrappedValue: true, "rider.alert." + kind.rawValue)
    }
    var body: some View { Toggle(kind.title, isOn: $value) }
}
struct RiderAlertSettings: View {
    @ObservedObject private var sos = RiderSOSService.shared
    @State private var demoMessage: String?
    var body: some View {
        Form {
            Section("Оповещения") {
                ForEach([RiderAlertKind.message, .sos, .reply, .comment, .mention, .follow, .reaction, .repost], id: \.self) { RiderAlertRow($0) }
            }
            Section("Звук и предпросмотр") {
                ForEach([RiderAlertKind.sound, .vibrate, .preview], id: \.self) { RiderAlertRow($0) }
            }
            Section {
                if RiderCommunity.usesLANTrust {
                    Button("Повторить демо сообщений и SOS") {
                        Task {
                            do {
                                let data: [String:Bool] = try await RiderCommunity.decode("people/demo", method: "POST", body: JSONEncoder().encode(["restart":true]))
                                demoMessage = data["enabled"] == true ? "Проверка начнётся через 20 секунд. Вернись в Rider." : "Этот профиль не участвует в домашнем тесте."
                            } catch { demoMessage = "Сервер не ответил." }
                        }
                    }
                    if let demoMessage { Text(demoMessage).font(.footnote) }
                    Text("В домашней сборке социальные оповещения появляются, пока Rider открыт. Для фоновых push требуется сборка с Apple Push Notifications.")
                } else {
                    Button("Разрешить уведомления iPhone") { Task { await sos.refreshAuthorization(prompt: true) } }
                    Button("Настройки уведомлений iPhone") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            } footer: {
                Text("Переключатель SOS управляет входящими сигналами рядом. Отклики на твой собственный сигнал остаются доступны.")
            }
        }.navigationTitle("Уведомления и звуки").navigationBarTitleDisplayMode(.inline)
    }
}

struct RiderSocialAlerts: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.riderPostSpotNavigation) private var spotNavigation
    @EnvironmentObject private var social: RiderSocialStore
    @State private var latest: Int?
    @State private var banner: Alert?
    @State private var showDrill = false
    @State private var drillAccepted = false
    @State private var opened: String?
    @State private var showDestination = false
    @State private var revision = 0
    @AppStorage("rider.alert.sos") private var receiveSOS = true
    private struct Alert: Decodable, Identifiable { let id: Int; let kind: String; let created: Double; let name: String }
    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let banner, let kind = RiderAlertKind(rawValue: banner.kind), kind.enabled {
                Button {
                    opened = kind == .message ? "message" : "activity"
                    self.banner = nil
                    showDestination = true
                } label: {
                        let title = kind == .mention ? "Тебя отметили в публикации" : kind.title
                        Label(RiderAlertKind.preview.enabled ? title + " · " + banner.name : title,
                          systemImage: kind == .message ? "bubble.left.fill" : "bell.fill")
                        .font(.subheadline.weight(.semibold)).padding(12).background(.regularMaterial, in: Capsule())
                }.padding(8)
            }
        }.sheet(isPresented: $showDestination) {
            NavigationStack {
                Group { if opened == "message" { RiderInboxView() } else { RiderNotificationsView() } }
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showDestination = false } } }
            }
            .environment(\.riderPostSpotNavigation, spotNavigation.map { navigation in
                RiderPostSpotNavigation(catalogue: navigation.catalogue) { spot in
                    showDestination = false
                    navigation.open(spot)
                }
            })
        }
        .sheet(isPresented: $showDrill) {
            VStack(spacing: 18) {
                Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 48)).foregroundStyle(.orange)
                Text("Учебный SOS").font(.largeTitle.bold())
                Text(drillAccepted ? "Отклик принят в демо." : "Получен учебный сигнал SOS. Можно проверить окно оповещения и отклик.")
                    .multilineTextAlignment(.center)
                if !drillAccepted {
                    Button("Отозваться") { drillAccepted = true }.buttonStyle(.borderedProminent)
                }
                Button(drillAccepted ? "Готово" : "Пропустить") { showDrill = false }
                Text("Тест на этом iPhone. Экстренный сигнал никому не отправляется.").font(.caption).foregroundStyle(.secondary)
            }.padding(24).presentationDetents([.medium])
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            revision = RiderAlertKind.allCases.reduce(0) { $0 * 2 + ($1.enabled ? 1 : 0) }
        }
        .onReceive(NotificationCenter.default.publisher(for: RiderSOSService.drillNotification)) { _ in
            drillAccepted = false
            showDrill = true
            if RiderAlertKind.sound.enabled { AudioServicesPlaySystemSound(1007) }
            if RiderAlertKind.vibrate.enabled { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("rider.social.open"))) { note in
            opened = note.object as? String; showDestination = true
        }
        .task(id: "\(phase == .active)-\(revision)") {
            guard phase == .active, RiderCommunity.endpoint != nil else { return }
            let prefs = RiderAlertKind.values
            var synced = false
            while !Task.isCancelled {
                await social.refreshUnread()
                if !synced {
                    let saved: [String:Bool]? = try? await RiderCommunity.decode("people/preferences", method: "PUT", body: JSONEncoder().encode(prefs))
                    synced = saved?["saved"] == true
                }
                if RiderCommunity.usesLANTrust {
                    let tick: [String:Bool]? = try? await RiderCommunity.decode("people/demo", method: "POST", body: Data("{}".utf8))
                    if tick?["drill"] == true, RiderAlertKind.sos.enabled, !Task.isCancelled {
                        drillAccepted = false; showDrill = true
                        if RiderAlertKind.sound.enabled { AudioServicesPlaySystemSound(1007) }
                        if RiderAlertKind.vibrate.enabled { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
                    }
                }
                if (RiderSOSService.shared.foregroundMode || !RiderSOSService.shared.hasPushRegistration),
                   let events: [Alert] = try? await RiderCommunity.decode("people/alerts") {
                    if Task.isCancelled { return }
                    if let previous = latest, let event = events.first(where: { $0.id > previous && prefs[$0.kind] == true }) {
                        banner = event
                        if RiderAlertKind.sound.enabled { AudioServicesPlaySystemSound(1007) }
                        if RiderAlertKind.vibrate.enabled { UINotificationFeedbackGenerator().notificationOccurred(.success) }
                    }
                    latest = max(latest ?? 0, events.first?.id ?? 0)
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .task(id: banner?.id) {
            guard banner != nil else { return }
            do { try await Task.sleep(for: .seconds(4)); banner = nil } catch {}
        }
        .onChange(of: receiveSOS) { _, on in Task { await RiderSOSService.shared.updateReceiving(on) } }
    }
}


private struct RiderAccountAvailability: Decodable {
    let methods: [String: Bool]
    let linked: [String]
    let informationPublished: Bool?

    var canRecover: Bool {
        linked.contains { methods[$0] == true }
    }
}

struct RiderInformationLinks: View {
    @State private var published = false

    var body: some View {
        Group {
            if published, let endpoint = RiderCommunity.endpoint {
                Link(destination: endpoint.appendingPathComponent("privacy")) {
                    Label("Политика конфиденциальности", systemImage: "hand.raised.square")
                }
                Link(destination: endpoint.appendingPathComponent("support")) {
                    Label("Поддержка Rider", systemImage: "questionmark.circle")
                }
            }
        }
        .task {
            if !RiderCommunity.usesLANTrust,
               let account: RiderAccountAvailability = try? await RiderCommunity.decode("account") {
                published = account.informationPublished == true
            }
        }
    }
}

struct RiderAccountAccessSettings: View {
    @ObservedObject var recorder: SessionRecorder
    @State private var notice: String?
    @State private var account: RiderAccountAvailability?
    @State private var showEmailForm = false

    var body: some View {
        Form {
            if account?.methods["apple"] == true || linked(.apple) {
                Section {
                    methodHeader(.apple)
                    if account?.methods["apple"] == true && !linked(.apple) {
                        RiderAppleLogin(intent: "link", onDone: refresh)
                    }
                }
            }
            Section {
                methodHeader(.telegram)
                if account?.methods["telegram"] == true && !linked(.telegram) {
                    RiderTelegramLogin(intent: "link", onDone: refresh)
                }
            }
            Section {
                methodHeader(.email)
                if account?.methods["email"] == true && !linked(.email) {
                    if showEmailForm {
                        RiderEmailCodeView(intent: "link", onDone: refresh)
                    } else {
                        Button("Привязать почту") { showEmailForm = true }
                    }
                }
            }
            Section {
                RiderAccountExitButton(recorder: recorder, action: .signOut)
                RiderDeleteAccountButton(recorder: recorder)
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                    Button("Повторить") { Task { await load() } }
                }
            }
        }
        .task { await load() }
        .navigationTitle("Способы входа")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func linked(_ method: RiderLoginMethod) -> Bool {
        account?.linked.contains(method.rawValue) == true
    }

    private func methodHeader(_ method: RiderLoginMethod) -> some View {
        let active = linked(method)
        let connected = method == .email ? "Привязана" : "Привязан"
        let disconnected = method == .email ? "Не привязана" : "Не привязан"
        return HStack(spacing: 12) {
            RiderLoginIcon(method: method, size: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(method.title).font(.headline)
                if let account {
                    Text(active ? connected : disconnected).font(.subheadline).foregroundStyle(.secondary)
                    if account.methods[method.rawValue] != true {
                        Text("Вход временно недоступен").font(.caption).foregroundStyle(.secondary)
                    }
                } else if notice == nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Проверяем привязку")
                }
            }
            Spacer()
            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(RiderTheme.accent).accessibilityHidden(true) }
        }
        .padding(.vertical, 4)
    }

    private func refresh(_: RiderCommunity.Registration) {
        Task { await load() }
    }

    @MainActor private func load() async {
        notice = nil
        do { account = try await RiderCommunity.decode("account") }
        catch { if !Task.isCancelled { notice = "Не удалось загрузить способы входа." } }
    }
}

struct RiderAccountExitButton: View {
    enum Action: Equatable {
        case switchAccount, signOut

        var title: String { self == .switchAccount ? "Сменить аккаунт" : "Выйти из аккаунта" }
        var icon: String { self == .switchAccount ? "person.2" : "rectangle.portrait.and.arrow.right" }
        var role: ButtonRole? { self == .signOut ? .destructive : nil }
    }

    @ObservedObject var recorder: SessionRecorder
    let action: Action
    @State private var confirming = false
    @State private var working = false
    @State private var notice: String?
    @MainActor private static var changingSession = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button(role: action.role) { confirming = true } label: {
                Label(action.title, systemImage: action.icon)
                    .foregroundStyle(action == .signOut ? RiderTheme.danger : RiderTheme.accent)
            }
            .disabled(working)
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
        }
        .confirmationDialog(action.title + "?", isPresented: $confirming, titleVisibility: .visible) {
            Button(action == .signOut ? "Выйти" : "Сменить", role: action.role, action: leave)
        } message: {
            Text(action == .signOut ? "Для повторного входа используй привязанный способ входа."
                                     : "Этот аккаунт сохранится на iPhone для быстрого входа.")
        }
    }

    @MainActor private func leave() {
        guard !working, !Self.changingSession else { return }
        guard recorder.live == nil, recorder.analyzingSessionID == nil else {
            notice = "Сначала заверши и сохрани каталку."
            return
        }
        working = true
        Self.changingSession = true
        notice = nil
        Task {
            defer { working = false; Self.changingSession = false }
            do {
                let account: RiderAccountAvailability = try await RiderCommunity.decode("account")
                guard account.canRecover else {
                    notice = "Перед выходом привяжи Apple, Telegram или почту, чтобы сохранить доступ к профилю."
                    return
                }
                let current: RiderCommunity.Registration = try await RiderCommunity.decode("registration")
                guard let id = current.profileID, !current.required, current.verified == true else {
                    notice = "Не удалось подтвердить текущий аккаунт. Попробуй ещё раз."
                    return
                }
                guard recorder.live == nil, recorder.analyzingSessionID == nil else {
                    notice = "Сначала заверши и сохрани каталку."
                    return
                }
                let path = RiderCommunity.usesLANTrust ? "sos/receiver" : "sos/device"
                let _: [String: Bool]? = try? await RiderCommunity.decode(path, method: "DELETE")
                if action == .switchAccount { try RiderLocalAccount.remember(current, id: id) }
                else { try RiderLocalAccount.forget(id) }
                try RiderCommunity.clearDeviceCredential()
                RiderSOSService.shared.resetAccount()
                RiderLocalAccount.identify(id)
                RiderLocalAccount.markSignedOut()
            } catch {
                notice = "Не удалось выйти. Проверь подключение к Rider и повтори."
            }
        }
    }
}

struct RiderDeleteAccountButton: View {
    @ObservedObject var recorder: SessionRecorder
    @AppStorage("rider.accountID") private var accountID = ""
    @State private var confirming = false
    @State private var working = false
    @State private var notice: String?

    var body: some View {
        Button(role: .destructive) { confirming = true } label: {
            Label("Удалить аккаунт", systemImage: "person.crop.circle.badge.minus")
        }
        .disabled(working)
        .confirmationDialog("Удалить аккаунт Rider?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Удалить навсегда", role: .destructive) { Task { await deleteAccount() } }
        } message: {
            Text("Профиль, публикации, сообщения, статистика и каталки этого аккаунта на этом iPhone будут удалены. Отменить удаление нельзя.")
        }
        if working { ProgressView("Удаляем аккаунт") }
        if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
    }

    @MainActor private func deleteAccount() async {
        guard !working, !accountID.isEmpty else { return }
        guard recorder.live == nil, recorder.analyzingSessionID == nil else {
            notice = "Сначала заверши и сохрани каталку."
            return
        }
        let id = accountID
        working = true
        notice = nil
        defer { working = false }
        do {
            let result: [String: Bool] = try await RiderCommunity.decode("account", method: "DELETE",
                body: JSONEncoder().encode(["profileID": id]))
            guard result["deleted"] == true else { throw URLError(.badServerResponse) }
            try RiderLocalAccount.erase(id)
        } catch {
            notice = "Не удалось завершить удаление. Проверь подключение и попробуй ещё раз."
        }
    }
}

private enum RiderLoginMethod: String {
    case telegram, email, apple

    var title: String {
        switch self { case .telegram: "Telegram"; case .email: "Почта"; case .apple: "Apple" }
    }
    var symbol: String {
        switch self { case .telegram: "paperplane.fill"; case .email: "envelope.fill"; case .apple: "apple.logo" }
    }
    var color: Color {
        switch self {
        case .telegram: Color(red: 0.11, green: 0.54, blue: 0.79)
        case .email: RiderTheme.accent
        case .apple: .black
        }
    }
}

private struct RiderLoginIcon: View {
    let method: RiderLoginMethod
    var size: CGFloat = 60

    var body: some View {
        Image(systemName: method.symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(method.color, in: Circle())
    }
}

private struct RiderAppleLogin: View {
    private struct Challenge: Decodable {
        let state: String
        let nonce: String
    }

    let intent: String
    let onDone: (RiderCommunity.Registration) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var challenge: Challenge?
    @State private var requestedAt: Date?
    @State private var working = false
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 8) {
            SignInWithAppleButton(intent == "link" ? .continue : .signIn) { request in
                request.requestedScopes = [.fullName]
                request.nonce = challenge?.nonce
                request.state = challenge?.state
                working = true
            } onCompletion: { result in
                Task { await complete(result) }
            }
            .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
            .frame(height: 46)
            .disabled(challenge == nil || working)
            .accessibilityHint(intent == "link" ? "Привязать Apple к текущему аккаунту Rider" : "")
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
            if challenge == nil, !working {
                Button("Повторить") { Task { await prepare() } }.font(.footnote)
            }
        }
        .task(id: scenePhase) {
            if scenePhase == .active && !working,
               requestedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true { await prepare() }
        }
    }

    @MainActor private func prepare() async {
        notice = nil
        do {
            let body = try JSONEncoder().encode(["provider": "apple", "intent": intent])
            challenge = try await RiderCommunity.decode("account/identity/start", method: "POST", body: body)
            requestedAt = Date()
        } catch {
            if !Task.isCancelled {
                challenge = nil
                notice = "Не удалось начать вход с Apple."
            }
        }
    }

    @MainActor private func complete(_ result: Result<ASAuthorization, Error>) async {
        defer { working = false }
        do {
            let authorization = try result.get()
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let state = challenge?.state, credential.state == state,
                  let identity = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }),
                  let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }) else {
                throw URLError(.userAuthenticationRequired)
            }
            challenge = nil
            let name = credential.fullName.map { PersonNameComponentsFormatter().string(from: $0) } ?? ""
            let body = try JSONEncoder().encode(["provider": "apple", "state": state, "identityToken": identity,
                                                 "code": code, "name": name])
            let answer: [String: String] = try await RiderCommunity.decode("account/identity/finish", method: "POST", body: body)
            guard answer["step"] == "complete" else { throw URLError(.userAuthenticationRequired) }
            onDone(try await RiderCommunity.decode("registration"))
        } catch let error as ASAuthorizationError where error.code == .canceled {
            notice = nil
        } catch RiderCommunity.Rejection.conflict {
            notice = "Этот Apple Account уже связан с другим профилем Rider."
        } catch {
            notice = "Не удалось завершить вход с Apple. Попробуй ещё раз."
        }
    }
}

private struct RiderTelegramLogin: View {
    let intent: String
    let onDone: (RiderCommunity.Registration) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @SceneStorage("rider.telegram.pending") private var pending: String?
    @State private var starting = false
    @State private var notice: String?

    private struct Challenge: Decodable {
        let state: String
        let url: URL
    }

    var body: some View {
        VStack(spacing: 8) {
            if intent == "link" {
                Button("Привязать Telegram") { Task { await start() } }
                    .buttonStyle(.bordered)
                    .disabled(starting)
            } else {
                Button { Task { await start() } } label: { RiderLoginIcon(method: .telegram) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Войти через Telegram")
                    .disabled(starting)
            }
            if starting || pending != nil {
                ProgressView().controlSize(.small)
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .task(id: phase == .active ? pending : nil) {
            if phase == .active, let state = pending {
                await finish(state)
            }
        }
        .onOpenURL { url in
            guard url.scheme == "rider-telegram-login", url.host == "complete",
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = items.first(where: { $0.name == "state" })?.value,
                  state.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
                  pending == nil || pending == state else { return }
            pending = state
        }
    }

    @MainActor private func start() async {
        guard !starting else { return }
        starting = true
        pending = nil
        notice = nil
        defer { starting = false }
        do {
            let challenge: Challenge = try await RiderCommunity.decode("account/identity/start", method: "POST",
                body: JSONEncoder().encode(["provider":"telegram", "intent":intent]))
            guard challenge.url.scheme == "https", challenge.url.host == "oauth.telegram.org",
                  challenge.url.path == "/auth" else { throw URLError(.badURL) }
            pending = challenge.state
            openURL(challenge.url) { accepted in
                if !accepted {
                    Task { @MainActor in
                        if pending == challenge.state { pending = nil }
                        notice = "Не удалось открыть Telegram. Попробуй ещё раз."
                    }
                }
            }
        } catch {
            notice = "Не удалось начать вход через Telegram."
        }
    }

    @MainActor private func finish(_ state: String) async {
        do {
            let body = try JSONEncoder().encode(["provider":"telegram", "state":state])
            while !Task.isCancelled && pending == state {
                let result: [String: String] = try await RiderCommunity.decode("account/identity/finish", method: "POST", body: body)
                if result["step"] == "pending" {
                    notice = "Подтверди вход в Telegram и вернись в Rider."
                    try await Task.sleep(for: .seconds(2))
                    continue
                }
                if result["step"] == "complete" {
                    let profile: RiderCommunity.Registration = try await RiderCommunity.decode("registration")
                    guard !Task.isCancelled, pending == state else { return }
                    pending = nil
                    onDone(profile)
                    return
                }
                pending = nil
                notice = "Вход через Telegram отменён."
                return
            }
        } catch {
            guard !Task.isCancelled, pending == state else { return }
            if intent == "login",
               let profile: RiderCommunity.Registration = try? await RiderCommunity.decode("registration"),
               !profile.required, profile.verified == true, pending == state {
                pending = nil
                onDone(profile)
                return
            }
            pending = nil
            notice = "Не удалось завершить вход. Нажми на значок Telegram ещё раз."
        }
    }
}

private struct RiderEmailCodeView: View {
    let intent: String
    let onDone: (RiderCommunity.Registration) -> Void
    @State private var address = ""
    @State private var code = ""
    @State private var sent = false
    @State private var working = false
    @State private var notice: String?
    @FocusState private var codeFocused: Bool

    private var email: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Почта", text: $address)
                .keyboardType(.emailAddress).textContentType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(sent || working)
            if sent {
                TextField("Код из письма", text: $code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .focused($codeFocused)
                    .onChange(of: code) { _, value in
                        code = String(value.filter { "0123456789".contains($0) }.prefix(6))
                    }
                Button("Изменить почту") {
                    sent = false
                    code = ""
                    notice = nil
                }
                    .disabled(working)
            }
            Button(sent ? (intent == "link" ? "Привязать почту" : "Войти") : "Получить код") {
                Task { await submit() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(working || (sent ? code.count != 6 : !email.contains("@")))
            if sent {
                Button("Отправить код ещё раз") { Task { await submit(resend: true) } }
                    .disabled(working)
            }
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @MainActor private func submit(resend: Bool = false) async {
        guard !working else { return }
        working = true
        notice = nil
        defer { working = false }
        do {
            if sent && !resend {
                let result: [String: Bool] = try await RiderCommunity.decode("account/verify", method: "POST",
                    body: JSONEncoder().encode(["code": code]))
                guard result["verified"] == true else { throw URLError(.badServerResponse) }
                let profile: RiderCommunity.Registration = try await RiderCommunity.decode("registration")
                onDone(profile)
            } else {
                let _: [String: Bool] = try await RiderCommunity.decode("account/start", method: "POST",
                    body: JSONEncoder().encode(["kind":"email", "contact":email, "intent":intent]))
                sent = true
                code = ""
                codeFocused = true
                notice = "Код отправлен на почту."
            }
        } catch RiderCommunity.Rejection.forbidden {
            notice = "Код неверный или истёк. Проверь его или запроси новый."
        } catch RiderCommunity.Rejection.conflict {
            notice = "Эта почта уже привязана к другому профилю."
        } catch {
            notice = "Не удалось выполнить запрос. Проверь почту и попробуй чуть позже."
        }
    }
}

struct RiderSignInView: View {
    let onDone: (RiderCommunity.Registration) -> Void
    @State private var showEmail = false
    @State private var showProviders = false
    @State private var appleAvailable = false
    @State private var restoring: String?
    @State private var accountError: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                RDRWordmark().frame(maxWidth: .infinity)
                let accounts = RiderLocalAccount.savedAccounts
                if !accounts.isEmpty && !showProviders {
                    Text("Выбрать аккаунт").font(.title2.bold())
                    ForEach(accounts) { account in
                        Button { restore(account) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(account.name).fontWeight(.semibold)
                                    if let handle = account.username, !handle.isEmpty {
                                        Text("@" + handle).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if restoring == account.id { ProgressView() }
                            }.lagoonCard()
                        }.buttonStyle(.plain).disabled(restoring != nil)
                    }
                    Button("Войти в другой аккаунт") { showProviders = true }.disabled(restoring != nil)
                    if let accountError { Text(accountError).font(.footnote).foregroundStyle(.secondary) }
                } else {
                    Text("Войти через").font(.title2.bold())
                    HStack(alignment: .top, spacing: 18) {
                        RiderTelegramLogin(intent: "login", onDone: onDone)
                        Button { showEmail.toggle() } label: {
                            RiderLoginIcon(method: .email)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Войти через почту")
                    }
                    if appleAvailable {
                        RiderAppleLogin(intent: "login", onDone: onDone).frame(maxWidth: 300)
                    }
                    if showEmail {
                        RiderEmailCodeView(intent: "login", onDone: onDone)
                            .frame(maxWidth: 300, alignment: .leading)
                    }
                }
                RiderInformationLinks().font(.footnote)
            }
            .padding(24)
            .frame(maxWidth: 430)
            .frame(maxWidth: .infinity)
        }
        .background(RiderTheme.canvas.ignoresSafeArea())
        .scrollDismissesKeyboard(.interactively)
        .task {
            if let methods: RiderAccountAvailability = try? await RiderCommunity.decode("account") {
                appleAvailable = methods.methods["apple"] == true
            }
            guard RiderLocalAccount.savedAccounts.isEmpty else { return }
            if let profile: RiderCommunity.Registration = try? await RiderCommunity.decode("registration"),
               !Task.isCancelled, !profile.required, profile.verified == true {
                onDone(profile)
            }
        }
    }

    @MainActor private func restore(_ account: RiderLocalAccount.SavedAccount) {
        guard restoring == nil else { return }
        restoring = account.id
        accountError = nil
        Task {
            defer { restoring = nil }
            do { onDone(try await RiderCommunity.resumeSavedAccount(account.id)) }
            catch {
                accountError = "Не удалось открыть сохранённый аккаунт. Проверь сеть или используй привязанный способ входа."
            }
        }
    }
}
