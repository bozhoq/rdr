import AVFoundation
import AudioToolbox
import CoreLocation
import MapKit
import SwiftUI
import UIKit
import UserNotifications

struct RiderSOSFix: Codable {
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let capturedAt: TimeInterval

    init?(_ fix: CLLocation?) {
        guard let fix, CLLocationCoordinate2DIsValid(fix.coordinate),
              (0...65).contains(fix.horizontalAccuracy),
              (-5...45).contains(-fix.timestamp.timeIntervalSinceNow) else { return nil }
        latitude = fix.coordinate.latitude
        longitude = fix.coordinate.longitude
        accuracy = fix.horizontalAccuracy
        capturedAt = fix.timestamp.timeIntervalSince1970
    }
}

final class RiderSOSAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let actions = [
            UNNotificationAction(identifier: "RIDER_SOS_ACCEPT", title: "Отозваться", options: [.foreground]),
            UNNotificationAction(identifier: "RIDER_SOS_SKIP", title: "Пропустить", options: [])
        ]
        center.setNotificationCategories([UNNotificationCategory(identifier: "RIDER_SOS", actions: actions,
                                                                  intentIdentifiers: [])])
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in RiderSOSService.shared.register(token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in RiderSOSService.shared.registrationFailed() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard !UserDefaults.standard.bool(forKey: "rider.accountNeedsSignIn") else { return [] }
        let info = notification.request.content.userInfo
        if let kind = info["riderSocial"] as? String {
            guard RiderAlertKind(rawValue: kind)?.enabled == true else { return [] }
            return RiderAlertKind.sound.enabled ? [.banner, .sound] : [.banner]
        }
        if info["riderSOS"] != nil && RiderAlertKind.sos.enabled {
            await MainActor.run { RiderSOSService.shared.playAlarm() }
            return [.banner]
        }
        guard info["riderSOSReply"] != nil else { return [] }
        return RiderAlertKind.sound.enabled ? [.banner, .sound] : [.banner]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard !UserDefaults.standard.bool(forKey: "rider.accountNeedsSignIn") else { return }
        let info = response.notification.request.content.userInfo
        if let kind = info["riderSocial"] as? String {
            await MainActor.run { NotificationCenter.default.post(name: Notification.Name("rider.social.open"), object: kind) }
            return
        }
        if let id = (info["riderSOSReply"] as? String).flatMap(UUID.init(uuidString:)) {
            await MainActor.run { RiderSOSService.shared.openReceipt(id) }
            return
        }
        guard let id = (info["riderSOS"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        await RiderSOSService.shared.handleNotification(id, action: response.actionIdentifier)
    }
}

@MainActor final class RiderSOSService: ObservableObject {
    static let shared = RiderSOSService()

    struct Responder: Decodable, Identifiable {
        let id: String
        let name: String
        let decidedAt: TimeInterval
    }

    struct Receipt: Decodable {
        let id: UUID
        let recipients: Int
        let acceptedByAPNs: Int
        let inApp: Int?
        let seenInApp: Int?
        let openedInApp: Int?
        let pending: Int
        let location: RiderSOSFix?
        let responders: [Responder]?
        let createdAt: TimeInterval?
        let closed: Bool?

        var active: Bool {
            closed != true && (createdAt.map { Date().timeIntervalSince1970 - $0 < 900 } ?? true)
        }

        var status: String {
            if closed == true { return "Сигнал завершён" }
            if !active { return "Время оповещения истекло" }
            if recipients == 0 { return "Сигнал принят. Нет доступных райдеров поблизости." }
            if let responders, !responders.isEmpty { return "Откликнулись: \(responders.count)" }
            if let openedInApp, openedInApp > 0 { return "Открыли сигнал: \(openedInApp)" }
            if let seenInApp, seenInApp > 0 { return "Rider получил сигнал на \(seenInApp) устройствах" }
            if let inApp, inApp > 0 { return "Сигнал принят сервером · ждём получения в Rider" }
            if pending > 0 { return "Сигнал принят сервером · адресатов \(recipients)" }
            if acceptedByAPNs > 0 { return "Apple приняла \(acceptedByAPNs) из \(recipients) уведомлений" }
            return "Сервер принял сигнал. Получение райдерами пока не подтверждено."
        }
    }

    enum Decision: String, Codable { case accept, skip }

    struct Alert: Decodable, Identifiable {
        let id: UUID
        let createdAt: TimeInterval
        let name: String
        let equipment: String?
        let latitude: Double
        let longitude: Double
        let accuracy: Double
        let decision: Decision?
    }

    struct Inbox: Identifiable {
        let id = UUID()
        let selected: UUID?
    }

    enum OutgoingPhase {
        case locating, sending, closing
    }

    struct ReplyNotice {
        let incident: UUID
        let text: String
    }

    private struct Receiver: Codable {
        let token: String?
        let location: RiderSOSFix
    }
    private struct ReceiverStatus: Decodable { let enabled: Bool }
    private struct DecisionBody: Codable { let action: Decision; let name: String }
    private struct DecisionResult: Decodable { let action: Decision }
    private struct Incident: Encodable {
        let id: UUID
        let name: String
        let equipment: String?
        let location: RiderSOSFix
    }

    @Published private(set) var available = false
    @Published private(set) var foregroundMode = false
    @Published private(set) var receiverStatus: String?
    @Published private(set) var receiverConfirmedAt: Date?
    @Published var inbox: Inbox?
    @Published var showingOutgoing = false
    @Published private(set) var outgoingReceipt: Receipt?
    @Published private(set) var outgoingFix: RiderSOSFix?
    @Published private(set) var outgoingPhase: OutgoingPhase?
    @Published private(set) var outgoingMessage: String?
    @Published private(set) var outgoingConnectionLost = false
    @Published private(set) var replyNotice: ReplyNotice?
    private var outgoingID: UUID?
    private var pendingOutgoingID = UUID()
    private var mayRetryOutgoing = false
    private var pendingDeadline: TimeInterval?
    private var outgoingTask: Task<Void, Never>?
    private var replyNoticeTask: Task<Void, Never>?
    private var token: String?
    private var latestFix: RiderSOSFix?
    private var lastUpdate = Date.distantPast
    private var receiverTask: Task<Void, Never>?
    private var requestingPermission = false
    private var announcedForeground: Set<UUID> = []
    private var soundedForeground: Set<UUID> = []
    private var alarm: AVAudioPlayer?
    private var alarmTask: Task<Void, Never>?
    private var previousAudio: (category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                                options: AVAudioSession.CategoryOptions)?
    private let registeredKey = "rider.sos.registered"

    var hasPushRegistration: Bool { token != nil }

    func open(_ selected: UUID? = nil) {
        inbox = Inbox(selected: selected)
    }

    var hasOutgoing: Bool { outgoingReceipt?.active ?? (outgoingID != nil && !mayRetryOutgoing) }

    func openReceipt(_ id: UUID) {
        if outgoingID != id {
            guard outgoingID == nil, !hasOutgoing, outgoingPhase == nil else {
                showingOutgoing = true
                return
            }
            outgoingID = id
            outgoingReceipt = nil
            outgoingFix = nil
            outgoingMessage = nil
        }
        showingOutgoing = true
    }

    func startOutgoing(name: String, equipment: String?, recorder: SessionRecorder) {
        restoreOutgoingTracking()
        showingOutgoing = true
        let retrying = outgoingID == pendingOutgoingID && outgoingReceipt == nil && mayRetryOutgoing
        guard outgoingPhase == nil, !hasOutgoing || retrying else { return }
        outgoingReceipt = nil
        outgoingMessage = nil
        outgoingConnectionLost = false
        outgoingFix = RiderSOSFix(recorder.usableFix)
        guard RiderCommunity.endpoint != nil else {
            outgoingMessage = "Подключи сервер Rider, чтобы отправить SOS."
            return
        }
        let id = pendingOutgoingID
        outgoingPhase = outgoingFix == nil ? .locating : .sending
        outgoingTask = Task {
            defer {
                if !Task.isCancelled {
                    outgoingPhase = nil
                    outgoingTask = nil
                }
            }

            if outgoingFix == nil, recorder.locationAuthorized {
                recorder.refreshSOSFix()
                for _ in 0..<20 {
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    outgoingFix = RiderSOSFix(recorder.usableFix)
                    if outgoingFix != nil { break }
                }
            }

            guard let fix = outgoingFix, dateIsFresh(fix), !Task.isCancelled else {
                if !Task.isCancelled { outgoingMessage = "Для SOS нужна свежая точная GPS-позиция." }
                return
            }
            outgoingID = id
            mayRetryOutgoing = false
            let expiration = Date().timeIntervalSince1970 + 900
            pendingDeadline = expiration
            if let key = outgoingStorageKey {
                let saved: [String: Any] = ["id": id.uuidString, "expiration": expiration, "pending": true]
                UserDefaults.standard.set(saved, forKey: key)
            }
            outgoingPhase = .sending
            let sent: Receipt?
            do {
                sent = try await send(id: id, name: name, equipment: equipment, location: fix)
            } catch {
                if Task.isCancelled { return }
                sent = try? await receipt(id)
            }
            guard !Task.isCancelled else { return }
            if let sent {
                acceptOutgoing(sent, notify: true)
            } else {
                outgoingConnectionLost = true
                outgoingMessage = "Сервер ещё не подтвердил SOS. Rider проверяет, был ли принят сигнал."
            }
        }
    }

    func closeOutgoing() {
        guard outgoingPhase == nil, outgoingReceipt?.active == true, let id = outgoingID else { return }
        outgoingPhase = .closing
        outgoingTask = Task {
            defer {
                if !Task.isCancelled {
                    outgoingPhase = nil
                    outgoingTask = nil
                }
            }
            do {
                let closed = try await close(id)
                guard !Task.isCancelled else { return }
                acceptOutgoing(closed, notify: false)
                dismissReplyNotice()
            } catch {
                if !Task.isCancelled {
                    outgoingConnectionLost = true
                    outgoingMessage = "Сервер не подтвердил завершение SOS. Rider проверяет статус."
                }
            }
        }
    }

    func pollOutgoing() async {
        restoreOutgoingTracking()
        guard outgoingPhase == nil, let id = outgoingID else { return }
        if let current = outgoingReceipt, !current.active {
            acceptOutgoing(current, notify: false)
            return
        }
        do {
            let updated = try await receipt(id)
            guard !Task.isCancelled, outgoingID == id, outgoingPhase == nil else { return }
            acceptOutgoing(updated, notify: outgoingReceipt != nil)
        } catch RiderCommunity.Rejection.notFound {
            guard !Task.isCancelled, outgoingID == id, outgoingPhase == nil else { return }
            outgoingConnectionLost = false
            if id == pendingOutgoingID && outgoingReceipt == nil {
                mayRetryOutgoing = true
                outgoingMessage = "Сервер пока не видит SOS. Можешь повторить отправку тем же ползунком."
            } else {
                outgoingID = nil
                outgoingReceipt = nil
                if let key = outgoingStorageKey { UserDefaults.standard.removeObject(forKey: key) }
                outgoingMessage = "Сигнал SOS недоступен."
            }
        } catch {
            guard !Task.isCancelled, outgoingID == id, outgoingPhase == nil else { return }
            outgoingConnectionLost = true
            outgoingMessage = "Связь с сервером потеряна. Статус будет обновлён после восстановления связи."
        }
    }

    func dismissReplyNotice() {
        replyNoticeTask?.cancel()
        replyNoticeTask = nil
        replyNotice = nil
    }

    private var outgoingStorageKey: String? {
        guard let account = UserDefaults.standard.string(forKey: "rider.accountID"), !account.isEmpty else { return nil }
        return "rider.sos.outgoing." + account
    }

    private func restoreOutgoingTracking() {
        let now = Date().timeIntervalSince1970
        if outgoingPhase == nil, outgoingID == pendingOutgoingID, let pendingDeadline, pendingDeadline <= now {
            outgoingID = nil
            pendingOutgoingID = UUID()
            self.pendingDeadline = nil
            mayRetryOutgoing = false
            outgoingConnectionLost = false
            outgoingMessage = "Истёк срок проверки SOS. Отправь новый сигнал, если помощь всё ещё нужна."
            if let key = outgoingStorageKey { UserDefaults.standard.removeObject(forKey: key) }
        }
        guard outgoingID == nil, outgoingPhase == nil, let key = outgoingStorageKey,
              let saved = UserDefaults.standard.dictionary(forKey: key),
              let expiration = saved["expiration"] as? TimeInterval, expiration > now,
              let id = (saved["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        outgoingID = id
        if saved["pending"] as? Bool == true {
            pendingOutgoingID = id
            pendingDeadline = expiration
        }
    }

    private func acceptOutgoing(_ updated: Receipt, notify: Bool) {
        let knownResponders = Set(outgoingReceipt?.responders?.map(\.id) ?? [])
        if updated.id == pendingOutgoingID { pendingOutgoingID = UUID() }
        pendingDeadline = nil
        mayRetryOutgoing = false
        outgoingConnectionLost = false
        outgoingID = updated.active ? updated.id : nil
        outgoingReceipt = updated
        outgoingFix = updated.location
        outgoingMessage = nil
        if let key = outgoingStorageKey {
            if updated.active, let created = updated.createdAt {
                UserDefaults.standard.set(["id": updated.id.uuidString, "expiration": created + 900], forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        guard notify, updated.active, foregroundMode || token == nil else { return }
        let newResponders = (updated.responders ?? []).filter { !knownResponders.contains($0.id) }
        guard let first = newResponders.first else { return }
        let names = newResponders.map(\.name).joined(separator: ", ")
        let message = newResponders.count == 1 ? "\(first.name) откликнулся на SOS" : "На SOS откликнулись \(names)"
        dismissReplyNotice()
        replyNotice = ReplyNotice(incident: updated.id, text: message)
        UIAccessibility.post(notification: .announcement, argument: message)
        if RiderAlertKind.vibrate.enabled { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        replyNoticeTask = Task {
            do { try await Task.sleep(for: .seconds(7)) } catch { return }
            dismissReplyNotice()
        }
    }

    func handleNotification(_ id: UUID, action: String) async {
        switch action {
        case "RIDER_SOS_ACCEPT":
            do {
                let decision = try await decide(.accept, for: id)
                if decision == .accept { open(id) }
            } catch { open(id) }
        case "RIDER_SOS_SKIP":
            do { _ = try await decide(.skip, for: id) }
            catch { receiverStatus = "Не удалось сохранить пропуск. Сигнал остаётся в списке." }
        case UNNotificationDefaultActionIdentifier: open(id)
        default: break
        }
    }

    func refreshAuthorization(prompt: Bool = false) async {
        guard RiderCommunity.endpoint != nil, !requestingPermission else { return }
        requestingPermission = true
        defer { requestingPermission = false }
        if RiderCommunity.usesLANTrust {
            foregroundMode = true
        } else if let status: [String: Bool] = try? await RiderCommunity.decode("sos/status") {
            let requested = status["foreground"] == true
            if foregroundMode != requested {
                foregroundMode = requested
                lastUpdate = .distantPast
                receiverConfirmedAt = nil
            }
        }
        if foregroundMode {
            available = true
            if receiverConfirmedAt == nil {
                receiverStatus = "Тестовый приём SOS работает, пока Rider открыт."
            }
            uploadLocationIfNeeded()
            return
        }
        let center = UNUserNotificationCenter.current()
        var status = await center.notificationSettings().authorizationStatus
        if status == .notDetermined && prompt {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        available = status == .authorized || status == .provisional || status == .ephemeral
        guard available else {
            receiverConfirmedAt = nil
            receiverStatus = status == .denied ? "Для SOS разреши уведомления Rider в настройках iPhone." : nil
            token = nil
            receiverTask?.cancel()
            await receiverTask?.value
            if UserDefaults.standard.bool(forKey: registeredKey) {
                do {
                    let _: ReceiverStatus = try await RiderCommunity.decode("sos/device", method: "DELETE")
                    UserDefaults.standard.removeObject(forKey: registeredKey)
                } catch { /* Try again the next time the app becomes active. */ }
            }
            return
        }
        UIApplication.shared.registerForRemoteNotifications()
        uploadLocationIfNeeded()
    }

    func register(_ token: String) {
        guard available else { return }
        if self.token != token { lastUpdate = .distantPast }
        self.token = token
        uploadLocationIfNeeded()
        Task {
            do {
                let body = try JSONEncoder().encode(["token": token])
                let _: ReceiverStatus = try await RiderCommunity.decode("sos/device", method: "PUT", body: body)
                if available { UserDefaults.standard.set(true, forKey: registeredKey) }
            } catch {
                if available { receiverStatus = "Не удалось зарегистрировать уведомления SOS." }
            }
        }
    }

    func registrationFailed() {
        guard available, !foregroundMode else { return }
        receiverStatus = "Для push SOS нужна сборка Rider с разрешением Apple Push Notifications."
    }

    func observeLocation(_ fix: CLLocation) {
        latestFix = RiderSOSFix(fix)
        uploadLocationIfNeeded()
    }

    func updateReceiving(_ enabled: Bool) async {
        if enabled { lastUpdate = .distantPast; await refreshAuthorization(prompt: true); return }
        receiverTask?.cancel()
        await receiverTask?.value
        guard !RiderAlertKind.sos.enabled else { return }
        if RiderCommunity.endpoint != nil {
            let _: ReceiverStatus? = try? await RiderCommunity.decode("sos/receiver", method: "DELETE")
        }
        receiverConfirmedAt = nil
        receiverStatus = "Входящие SOS рядом выключены."
    }

    private func uploadLocationIfNeeded() {
        let lan = foregroundMode
        guard RiderAlertKind.sos.enabled, available, RiderCommunity.endpoint != nil, lan || token != nil, let latestFix,
              dateIsFresh(latestFix), receiverTask == nil,
              Date().timeIntervalSince(lastUpdate) >= (lan ? 14 : 50) else { return }
        lastUpdate = Date()
        receiverTask = Task {
            defer { receiverTask = nil }
            do {
                let body = try JSONEncoder().encode(Receiver(token: token, location: latestFix))
                let result: ReceiverStatus = try await RiderCommunity.decode(lan ? "sos/foreground" : "sos/receiver",
                                                                              method: "PUT", body: body)
                if available && !Task.isCancelled {
                    receiverConfirmedAt = result.enabled ? Date(timeIntervalSince1970: latestFix.capturedAt) : nil
                    receiverStatus = result.enabled
                        ? (lan ? "SOS рядом принимается, пока Rider открыт." : "Геопозиция обновлена. Принимаешь SOS рядом.")
                        : "Входящие SOS рядом выключены."
                    if !result.enabled { lastUpdate = .distantPast }
                }
            } catch {
                if available && !Task.isCancelled {
                    receiverConfirmedAt = nil
                    receiverStatus = "Не удалось обновить позицию для SOS."
                    lastUpdate = Date().addingTimeInterval(-35)
                }
            }
        }
    }

    private func dateIsFresh(_ fix: RiderSOSFix) -> Bool {
        (-5...45).contains(Date().timeIntervalSince1970 - fix.capturedAt)
    }

    func send(id: UUID, name: String, equipment: String?, location: RiderSOSFix) async throws -> Receipt {
        let payload = Incident(id: id, name: String(name.prefix(50)), equipment: equipment.map { String($0.prefix(320)) },
                               location: location)
        return try await RiderCommunity.decode("sos", method: "POST", body: JSONEncoder().encode(payload))
    }

    static let drillNotification = Notification.Name("rider.sos.drill")

    func allowsDrill() async -> Bool {
        guard RiderCommunity.usesLANTrust else { return false }
        let result: [String: Bool]? = try? await RiderCommunity.decode("people/demo/status")
        return result?["enabled"] == true
    }

    func requestDrill() async throws {
        let result: [String: Bool] = try await RiderCommunity.decode("people/demo/sos", method: "POST", body: Data("{}".utf8))
        guard result["drill"] == true else { throw URLError(.badServerResponse) }
    }

    func close(_ id: UUID) async throws -> Receipt {
        try await RiderCommunity.decode("sos/\(id.uuidString.lowercased())/close", method: "PUT")
    }

    func receipt(_ id: UUID) async throws -> Receipt {
        try await RiderCommunity.decode("sos/\(id.uuidString.lowercased())/receipt")
    }

    func decide(_ action: Decision, for id: UUID) async throws -> Decision {
        let name = UserDefaults.standard.string(forKey: "rider.profileName") ?? "Райдер"
        let payload = DecisionBody(action: action, name: String(name.prefix(50)))
        let result: DecisionResult = try await RiderCommunity.decode("sos/\(id.uuidString.lowercased())/decision",
                                                                    method: "PUT", body: JSONEncoder().encode(payload))
        return result.action
    }

    func resetAccount() {
        receiverTask?.cancel()
        foregroundMode = false
        announcedForeground.removeAll()
        soundedForeground.removeAll()
        receiverStatus = nil
        receiverConfirmedAt = nil
        lastUpdate = .distantPast
        latestFix = nil
        token = nil
        inbox = nil
        outgoingTask?.cancel()
        outgoingTask = nil
        outgoingID = nil
        pendingOutgoingID = UUID()
        pendingDeadline = nil
        mayRetryOutgoing = false
        outgoingConnectionLost = false
        outgoingReceipt = nil
        outgoingFix = nil
        outgoingPhase = nil
        outgoingMessage = nil
        showingOutgoing = false
        dismissReplyNotice()
        stopAlarm()
    }

    func pollForeground() async {
        guard foregroundMode, RiderAlertKind.sos.enabled else { return }
        uploadLocationIfNeeded()
        await receiverTask?.value
        guard !Task.isCancelled, let items = try? await alerts(), !Task.isCancelled, RiderAlertKind.sos.enabled else { return }
        let ids = items.map(\.id)
        announcedForeground.formIntersection(ids)
        soundedForeground.formIntersection(ids)
        let pending = items.filter { $0.decision == nil }
        let newSignals = pending.filter { !soundedForeground.contains($0.id) }
        if !newSignals.isEmpty {
            soundedForeground.formUnion(newSignals.map(\.id))
            playAlarm()
        }
        guard inbox == nil, !showingOutgoing,
              let incoming = pending.first(where: { !announcedForeground.contains($0.id) }) else { return }
        announcedForeground.insert(incoming.id)
        open(incoming.id)
    }

    func playAlarm() {
        if RiderAlertKind.sound.enabled {
            stopAlarm()
            do {
                let session = AVAudioSession.sharedInstance()
                if session.category == .ambient || session.category == .soloAmbient {
                    let settings = (session.category, session.mode, session.categoryOptions)
                    try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
                    previousAudio = settings
                }
                try session.setActive(true)
                let player = try AVAudioPlayer(data: Self.alarmAudio)
                alarm = player
                guard player.play() else { throw CocoaError(.featureUnsupported) }
                alarmTask = Task {
                    do { try await Task.sleep(for: .seconds(player.duration + 0.15)) } catch { return }
                    stopAlarm()
                }
            } catch {
                stopAlarm()
                AudioServicesPlaySystemSound(1007)
            }
        }
        if RiderAlertKind.vibrate.enabled { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    }

    private func stopAlarm() {
        alarmTask?.cancel()
        alarmTask = nil
        alarm?.stop()
        alarm = nil
        if let previousAudio {
            self.previousAudio = nil
            let session = AVAudioSession.sharedInstance()
            if session.category == .playback && session.categoryOptions == .mixWithOthers {
                try? session.setCategory(previousAudio.category, mode: previousAudio.mode, options: previousAudio.options)
            }
        }
    }

    private static let alarmAudio: Data = {
        let sampleRate = 22_050
        let notes: [(start: Double, length: Double, frequency: Double)] = [
            (0, 0.43, 587.33), (0.19, 0.48, 783.99),
            (0.73, 0.41, 587.33), (0.92, 0.58, 880)
        ]
        let count = Int(Double(sampleRate) * 1.5)
        var wave = Data("RIFF".utf8)
        func word(_ value: UInt16) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        func integer(_ value: UInt32) {
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        integer(UInt32(36 + count * 2))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        integer(16)
        word(1)
        word(1)
        integer(UInt32(sampleRate))
        integer(UInt32(sampleRate * 2))
        word(2)
        word(16)
        wave.append(contentsOf: "data".utf8)
        integer(UInt32(count * 2))
        for index in 0..<count {
            let time = Double(index) / Double(sampleRate)
            let amplitude = notes.reduce(0.0) { sum, note in
                let elapsed = time - note.start
                guard elapsed >= 0, elapsed < note.length else { return sum }
                let attack = min(1, elapsed / 0.038)
                let decay = 1 - elapsed / note.length
                let phase = 2 * Double.pi * note.frequency * elapsed
                return sum + attack * decay * decay * (sin(phase) + 0.12 * sin(2 * phase))
            }
            word(UInt16(bitPattern: Int16(amplitude * 11_000)))
        }
        return wave
    }()

    func alerts() async throws -> [Alert] {
        try await RiderCommunity.decode("sos/inbox")
    }

    func markOpened(_ id: UUID) async throws {
        let _: [String: Bool] = try await RiderCommunity.decode("sos/\(id.uuidString.lowercased())/opened",
                                                               method: "PUT")
    }
}

struct RiderSOSStatusButton: View {
    @ObservedObject private var service = RiderSOSService.shared
    @ObservedObject var recorder: SessionRecorder
    @AppStorage("rider.alert.sos") private var receiveSOS = true
    @State private var showing = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let isLive = receiveSOS && service.available && recorder.usableFix != nil &&
                service.receiverConfirmedAt.map { context.date.timeIntervalSince($0) < 90 } == true
            Button { showing = true } label: {
                Image(systemName: "sos.circle.fill")
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundStyle(isLive ? RiderTheme.danger : Color.secondary)
                    .frame(width: 44, height: 44)
                    .overlay(alignment: .bottomTrailing) {
                        Circle()
                            .fill(isLive ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                            .padding(2)
                            .background(RiderTheme.canvas, in: Circle())
                            .offset(x: -4, y: -4)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("SOS рядом")
            .accessibilityValue(isLive ? "Приём активен" : "Приём не активен")
        }
        .sheet(isPresented: $showing) { RiderSOSSettingsPanel(recorder: recorder) }
    }
}

private struct RiderSOSSettingsPanel: View {
    @ObservedObject private var service = RiderSOSService.shared
    @ObservedObject var recorder: SessionRecorder
    @AppStorage("rider.alert.sos") private var receiveSOS = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var allowsDrill = false
    @State private var sendingDrill = false
    @State private var drillError = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Приём сигналов") {
                    Toggle("Получать SOS от других", isOn: $receiveSOS)
                    if receiveSOS {
                        if RiderCommunity.endpoint == nil {
                            Text("Подключи сервер Rider.").foregroundStyle(.secondary)
                        } else {
                            if !recorder.locationAuthorized || recorder.usableFix == nil {
                                Button(recorder.locationAuthorized ? "Обновить геопозицию" : "Разрешить геопозицию") {
                                    if recorder.authorization == .denied || recorder.authorization == .restricted {
                                        openSettings()
                                    } else if recorder.locationAuthorized {
                                        recorder.refreshSOSFix()
                                    } else {
                                        recorder.locateSpot()
                                    }
                                }
                            }
                            if !service.foregroundMode && !service.available {
                                Button("Разрешить уведомления") {
                                    Task {
                                        await service.refreshAuthorization(prompt: true)
                                        if !service.available { openSettings() }
                                    }
                                }
                            }
                            Text(status).foregroundStyle(.secondary)
                        }
                    }
                }

                DisclosureGroup("Инструкция") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Во время каталки проведи ползунок SOS, чтобы отправить координаты райдерам рядом.")
                        Text("Приём сигналов в радиусе 1,5 км работает с точной геопозицией. Если получишь сигнал, открой карту и нажми «Отозваться», чтобы сообщить автору.")
                        if service.foregroundMode {
                            Text("В тестовом режиме для приёма сигналов держи Rider открытым и экран разблокированным.")
                        }
                        Text("При непосредственной опасности обратись в экстренные службы. SOS в Rider оповещает других райдеров.")
                    }.font(.subheadline)
                }
                if allowsDrill {
                    Button("Отправить учебный SOS себе") { Task { await sendDrill() } }
                        .disabled(sendingDrill)
                    if drillError { Text("Учебный сигнал не отправился.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("SOS рядом")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { allowsDrill = await service.allowsDrill() }
        .onChange(of: receiveSOS) { _, on in
            if on { recorder.refreshSOSFix() }
        }
    }

    @MainActor private func sendDrill() async {
        sendingDrill = true
        drillError = false
        defer { sendingDrill = false }
        do {
            try await service.requestDrill()
            NotificationCenter.default.post(name: RiderSOSService.drillNotification, object: nil)
            dismiss()
        } catch {
            drillError = true
        }
    }

    private var status: String {
        if !recorder.locationAuthorized { return "Для приёма нужна точная геопозиция." }
        if recorder.usableFix == nil { return "Ждём точные координаты GPS." }
        return service.receiverStatus ?? "Проверяем готовность приёма."
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

struct RiderSOSControl: View {
    @AppStorage("rider.profileName") private var name = "Райдер"
    @ObservedObject private var service = RiderSOSService.shared
    @ObservedObject var recorder: SessionRecorder
    let session: SessionSummary

    @GestureState private var offset: CGFloat = 0
    @GestureState private var dragging = false
    @State private var started: Date?
    @State private var feedback: String?

    private var equipment: String? {
        guard let setup = session.setup else { return nil }
        let labels: [String?] = [recorder.gearPresets.first { $0.matches(setup) }?.name, setup.kiteTitle, setup.boardTitle]
        let items = labels.compactMap { $0 }.filter { !$0.isEmpty }
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 5) {
            if service.hasOutgoing || service.outgoingPhase != nil {
                Button { service.showingOutgoing = true } label: {
                    Label(service.outgoingReceipt?.active == true ? "Сигнал SOS активен" : "Открыть радар SOS",
                          systemImage: "dot.radiowaves.left.and.right")
                        .font(.subheadline.bold())
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(RiderTheme.danger, in: Capsule())
                        .foregroundStyle(.white)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                slider
                if let feedback {
                    Text(feedback).multilineTextAlignment(.center).font(.caption2.weight(.semibold))
                }
            }
        }
    }

    private var slider: some View {
        GeometryReader { area in
            let travel = max(1, area.size.width - 58)
            ZStack(alignment: .leading) {
                Capsule().fill(Color(red: 0.63, green: 0.12, blue: 0.15))
                Capsule().strokeBorder(Color.white.opacity(0.55))
                Text("SOS · веди ползунок медленно")
                    .font(.caption.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity)
                    .padding(.leading, 52).padding(.trailing, 8)
                Circle().fill(.white).frame(width: 44, height: 44)
                    .overlay { Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 14, weight: .bold)).foregroundStyle(.red) }
                    .contentShape(Circle())
                    .offset(x: min(travel, max(0, offset)))
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($offset) { value, state, _ in state = value.translation.width }
                        .updating($dragging) { _, active, _ in active = true }
                        .onChanged { value in if started == nil { started = value.time } }
                        .onEnded { value in
                            defer { started = nil }
                            guard value.translation.width >= travel * 0.95 else { return }
                            if let started, value.time.timeIntervalSince(started) >= 2 {
                                send()
                            } else {
                                feedback = "Проведи ползунок за 2 секунды или дольше."
                            }
                        })
                    .padding(.leading, 7)
            }
        }
        .frame(height: 50)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Сигнал SOS")
        .accessibilityHint("Чтобы отправить, медленно проведи ползунок до конца")
        .accessibilityAction(named: Text("Отправить SOS"), send)
        .onChange(of: dragging) { _, active in
            if !active {
                Task { @MainActor in
                    await Task.yield()
                    if !dragging { started = nil }
                }
            }
        }
    }

    private func send() {
        feedback = nil
        service.startOutgoing(name: name, equipment: equipment, recorder: recorder)
    }
}

struct RiderSOSOutgoing: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var service = RiderSOSService.shared
    @State private var confirmClose = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    status
                    RiderRadarMap(fix: service.outgoingFix,
                                  transmitting: service.outgoingPhase == .sending || service.outgoingReceipt?.active == true)
                    if let receipt = service.outgoingReceipt {
                        RiderSOSResponseSummary(receipt: receipt)
                    }
                    if let message = service.outgoingMessage {
                        Text(message).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if service.outgoingReceipt?.active == true {
                        Button("Завершить SOS", role: .destructive) { confirmClose = true }
                            .buttonStyle(.bordered).disabled(service.outgoingPhase != nil)
                        if !service.foregroundMode && !service.available {
                            Button("Разрешить уведомления об откликах") {
                                Task { await service.refreshAuthorization(prompt: true) }
                            }
                            .font(.subheadline)
                        }
                    }
                }
                .padding(16)
            }
            .background(RiderTheme.canvas.ignoresSafeArea())
            .navigationTitle("Радар SOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(service.hasOutgoing || service.outgoingPhase != nil ? "Свернуть" : "Закрыть") { dismiss() }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { RiderSOSReplyBanner() }
            .confirmationDialog("Завершить активный сигнал SOS?", isPresented: $confirmClose, titleVisibility: .visible) {
                Button("Завершить SOS", role: .destructive) { service.closeOutgoing() }
            }
        }
    }

    private var status: some View {
        let active = service.outgoingReceipt?.active == true
        let status: (title: String, icon: String)
        switch (service.outgoingPhase, active) {
        case (.locating, _): status = ("Определяем геопозицию", "location.fill")
        case (.sending, _): status = ("Отправляем SOS", "antenna.radiowaves.left.and.right")
        case (.closing, _): status = ("Завершаем SOS", "clock")
        case (nil, true):
            status = (service.outgoingConnectionLost ? "Последний статус: SOS активен" : "Сигнал SOS активен", "sos.circle.fill")
        case (nil, false):
            let title = service.outgoingReceipt?.status ??
                (service.outgoingMessage == nil ? "Загружаем сигнал SOS" : "Сигнал SOS не подтверждён")
            status = (title, "dot.radiowaves.left.and.right")
        }
        return Label(status.title, systemImage: status.icon)
            .font(.title2.bold())
            .foregroundStyle(active ? RiderTheme.danger : Color.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .lagoonCard()
            .accessibilityAddTraits(.isHeader)
    }
}

struct RiderSOSReplyBanner: View {
    @ObservedObject private var service = RiderSOSService.shared

    var body: some View {
        if let notice = service.replyNotice {
            Button {
                service.openReceipt(notice.incident)
                service.dismissReplyNotice()
            } label: {
                Label(notice.text, systemImage: "person.fill.checkmark")
                    .font(.subheadline.bold())
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(RiderTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                    .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(RiderTheme.accent.opacity(0.65)) }
                    .shadow(color: .black.opacity(0.18), radius: 9, y: 4)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }
    }
}

private struct RiderRadarMap: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fix: RiderSOSFix?
    let transmitting: Bool
    private let color = Color(red: 1, green: 0.36, blue: 0.31)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                ZStack {
                    Color(red: 0.12, green: 0.06, blue: 0.08)
                    if let fix {
                        let center = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
                        let region = MKCoordinateRegion(center: center, latitudinalMeters: 3900, longitudinalMeters: 3900)
                        Map(initialPosition: .region(region), interactionModes: []) {
                            MapCircle(center: center, radius: 1500)
                                .foregroundStyle(color.opacity(0.16))
                                .stroke(color.opacity(0.9), lineWidth: 1.5)
                        }
                        .id("\(fix.latitude),\(fix.longitude)")
                        .environment(\.colorScheme, .dark)
                    }
                    reticle
                    if transmitting && !reduceMotion {
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                            let time = context.date.timeIntervalSinceReferenceDate / 3.5
                            ZStack {
                                ForEach(0..<3) { index in
                                    let phase = (time + Double(index) / 3).truncatingRemainder(dividingBy: 1)
                                    Circle().strokeBorder(color.opacity((1 - phase) * 0.85), lineWidth: 2)
                                        .frame(width: min(proxy.size.width, proxy.size.height) * phase * 0.77)
                                }
                            }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .accessibilityLabel(fix == nil ? "Схема зоны SOS, координаты ожидаются" : "Карта зоны оповещения 1,5 километра")
            }
            .aspectRatio(1, contentMode: .fit)
            HStack(spacing: 6) {
                Label("Радиус 1,5 км", systemImage: "scope")
                Spacer()
                if let fix {
                    Text(String(format: "%.4f, %.4f", fix.latitude, fix.longitude))
                } else {
                    Text("Схема")
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var reticle: some View {
        ZStack {
            Circle().strokeBorder(color.opacity(0.34), style: StrokeStyle(lineWidth: 1, dash: [4, 6]))
                .padding(45)
            Circle().strokeBorder(color.opacity(0.25), lineWidth: 1).padding(93)
            Circle().fill(color).frame(width: 14, height: 14)
                .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                .shadow(color: color, radius: transmitting ? 14 : 5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct RiderSOSResponseSummary: View {
    let receipt: RiderSOSService.Receipt

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(receipt.status, systemImage: receipt.active ? "dot.radiowaves.left.and.right" : "clock")
                .font(.subheadline.weight(.semibold))
            if let responders = receipt.responders, !responders.isEmpty {
                Text("Райдеры откликнулись").font(.headline)
                ForEach(responders) { responder in
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(responder.name).font(.subheadline.bold())
                            Text("Сообщил, что идёт на помощь").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "person.fill.checkmark").foregroundStyle(RiderTheme.accent)
                    }
                }
            } else if receipt.active && receipt.recipients > 0 {
                Text("Пока ждём откликов").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .lagoonCard()
    }
}

struct RiderSOSInbox: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let selected: UUID?
    @State private var alerts: [RiderSOSService.Alert] = []
    @State private var opened: Set<UUID> = []
    @State private var error: String?
    @State private var loaded = false
    @State private var deciding = Set<UUID>()

    var body: some View {
        NavigationStack {
            List {
                if alerts.contains(where: { $0.decision == nil }) {
                    alarmHeader
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                        .listRowBackground(Color.clear)
                }
                if let error { Text(error).foregroundStyle(.secondary) }
                else if !loaded { ProgressView("Проверяем сигналы…") }
                else if alerts.isEmpty {
                    ContentUnavailableView("Активных сигналов нет", systemImage: "dot.radiowaves.left.and.right")
                }
                ForEach(alerts) { alert in
                    Section {
                        Text(alert.name).font(.headline)
                            .task(id: alert.id) {
                                guard opened.insert(alert.id).inserted else { return }
                                do { try await RiderSOSService.shared.markOpened(alert.id) }
                                catch { opened.remove(alert.id) }
                            }
                        if let equipment = alert.equipment { LabeledContent("Комплект", value: equipment) }
                        if alert.decision == .accept {
                            Label("Ты откликнулся на SOS", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(RiderTheme.accent)
                        } else {
                            HStack {
                                Button("Отозваться") { Task { await decide(.accept, alert: alert) } }
                                    .buttonStyle(.borderedProminent).tint(RiderTheme.action)
                                Button("Пропустить") { Task { await decide(.skip, alert: alert) } }
                                    .buttonStyle(.bordered)
                            }
                            .disabled(deciding.contains(alert.id))
                            Text("Отклик сообщит автору SOS, что ты идёшь на помощь.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        LabeledContent("Время", value: Date(timeIntervalSince1970: alert.createdAt).formatted(.dateTime.hour().minute()))
                        Text(String(format: "%.5f, %.5f", alert.latitude, alert.longitude))
                            .font(.subheadline.monospacedDigit()).textSelection(.enabled)
                        Button {
                            if let spot = RiderSpot(name: "SOS", latitude: String(alert.latitude), longitude: String(alert.longitude)),
                               let web = spot.routeWebURL {
                                if let app = spot.routeAppURL { openURL(app) { opened in if !opened { openURL(web) } } }
                                else { openURL(web) }
                            }
                        } label: { Label("Маршрут в Яндекс Картах", systemImage: "location.fill") }
                    } header: {
                        Text("Сигнал SOS")
                    } footer: {
                        Text("Точка зафиксирована в момент сигнала. Маршрут Яндекс Карт проходит по суше.")
                    }
                }
            }
            .navigationTitle("SOS рядом")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Закрыть") { dismiss() } } }
            .task {
                repeat {
                    await load()
                    guard RiderSOSService.shared.foregroundMode else { return }
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                } while !Task.isCancelled
            }
            .refreshable { await load() }
        }
    }

    private var alarmHeader: some View {
        HStack(spacing: 14) {
            Image(systemName: "sos.circle.fill")
                .font(.system(size: 44, weight: .semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("SOS ALARM").font(.caption.weight(.black).monospaced()).tracking(2)
                    .foregroundStyle(Color(red: 1, green: 0.71, blue: 0.64))
                Text("Сигнал бедствия рядом").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [Color(red: 0.50, green: 0.10, blue: 0.15),
                                             Color(red: 0.20, green: 0.07, blue: 0.15)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 20))
    }

    @MainActor private func decide(_ decision: RiderSOSService.Decision, alert: RiderSOSService.Alert) async {
        guard deciding.insert(alert.id).inserted else { return }
        defer { deciding.remove(alert.id) }
        do {
            let saved = try await RiderSOSService.shared.decide(decision, for: alert.id)
            if saved == .skip { alerts.removeAll { $0.id == alert.id } }
            await load()
        } catch {
            self.error = "Сервер не подтвердил действие. Попробуй ещё раз."
        }
    }

    @MainActor private func load() async {
        do {
            let items = try await RiderSOSService.shared.alerts()
            alerts = items.filter { $0.id == selected } + items.filter { $0.id != selected }
            error = nil
        } catch {
            self.error = "Не удалось получить сигналы SOS с сервера."
        }
        loaded = true
    }
}
