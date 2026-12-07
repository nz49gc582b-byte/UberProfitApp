import Foundation
import UserNotifications

/// Dispara notificações locais imediatas (Banner no topo da tela do iPhone) com som, resumo completo
/// e ação rápida "✅ Aceitei essa Corrida" para salvar nos Ganhos do Turno sem precisar abrir o app.
@MainActor
public final class NotificationAlertManager: NSObject, ObservableObject, @preconcurrency UNUserNotificationCenterDelegate {
    @Published public private(set) var isAuthorized: Bool = false

    public var onAcceptRideFromNotification: (() -> Void)?
    /// Toque em "Sim, aceitei" na pergunta de corrida encaixada: registra EXATAMENTE a corrida daquela notificação.
    public var onConfirmMaybeAcceptedRide: ((RideOfferPayload) -> Void)?

    private let offerCategoryIdentifier = "UBER_PROFIT_OFFER_CATEGORY"
    private let acceptActionIdentifier = "ACCEPT_RIDE_ACTION"
    private let confirmCategoryIdentifier = "UBER_PROFIT_CONFIRM_CATEGORY"
    private let confirmYesActionIdentifier = "CONFIRM_RIDE_YES_ACTION"
    private let confirmNoActionIdentifier = "CONFIRM_RIDE_NO_ACTION"

    public override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerNotificationCategories()
        requestAuthorizationIfNeeded()
    }

    private func registerNotificationCategories() {
        let acceptAction = UNNotificationAction(
            identifier: acceptActionIdentifier,
            title: "✅ Aceitei essa Corrida (Salvar nos Ganhos)",
            options: []
        )
        let category = UNNotificationCategory(
            identifier: offerCategoryIdentifier,
            actions: [acceptAction],
            intentIdentifiers: [],
            options: []
        )
        let yesAction = UNNotificationAction(identifier: confirmYesActionIdentifier, title: "✅ Sim, aceitei", options: [])
        let noAction = UNNotificationAction(identifier: confirmNoActionIdentifier, title: "Não aceitei", options: [])
        let confirmCategory = UNNotificationCategory(
            identifier: confirmCategoryIdentifier,
            actions: [yesAction, noAction],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category, confirmCategory])
    }

    /// Pergunta silenciosa (sem som): "Você aceitou esta corrida?" — usada quando a extensão não teve certeza (corrida encaixada).
    public func sendMaybeAcceptedPrompt(analysis: RideAnalysis) {
        let content = UNMutableNotificationContent()
        let fareStr = String(format: "R$ %.2f", analysis.offer.fareBRL).replacingOccurrences(of: ".", with: ",")
        let distStr = String(format: "%.1f km", analysis.offer.totalDistanceKm).replacingOccurrences(of: ".", with: ",")
        content.title = "❓ Você aceitou essa corrida? (\(analysis.offer.appSource))"
        content.body = "Tarifa \(fareStr) • \(distStr) • \(analysis.offer.totalMinutes) min — toque em \"Sim, aceitei\" para salvar nos Ganhos."
        content.categoryIdentifier = confirmCategoryIdentifier
        if let data = try? JSONEncoder().encode(analysis.offer),
           let json = String(data: data, encoding: .utf8) {
            content.userInfo = ["offerJSON": json]
        }
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .active
        }
        let request = UNNotificationRequest(
            identifier: "UBER_PROFIT_MAYBE_ACCEPTED",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    public func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            Task { @MainActor in
                self?.isAuthorized = granted
            }
        }
    }

    public func sendRideBanner(analysis: RideAnalysis, displayMode: PrimaryMetricDisplay = .gross) {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()

        let content = UNMutableNotificationContent()
        let shownKm = (displayMode == .net) ? analysis.netPerKm : analysis.grossPerKm
        let shownHour = (displayMode == .net) ? analysis.netPerHour : analysis.grossPerHour

        let kmStr = String(format: "R$ %.2f/km", shownKm).replacingOccurrences(of: ".", with: ",")
        let hourStr = String(format: "R$ %.0f/h", shownHour)
        let netStr = String(format: "R$ %.2f", analysis.netProfitBRL).replacingOccurrences(of: ".", with: ",")
        let fareStr = String(format: "R$ %.2f", analysis.offer.fareBRL).replacingOccurrences(of: ".", with: ",")
        let distStr = String(format: "%.1f km", analysis.offer.totalDistanceKm).replacingOccurrences(of: ".", with: ",")
        let fuelStr = String(format: "-R$ %.2f", analysis.fuelCostBRL).replacingOccurrences(of: ".", with: ",")

        content.title = "\(analysis.verdict.emoji) \(analysis.verdict.rawValue) (\(analysis.offer.appSource)) • \(kmStr) • \(hourStr)"
        content.subtitle = "Lucro Livre: \(netStr) (Gasolina: \(fuelStr))"
        content.body = "Tarifa: \(fareStr)  •  Total: \(distStr) (\(analysis.offer.totalMinutes) min)"
        content.categoryIdentifier = offerCategoryIdentifier
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let request = UNNotificationRequest(
            identifier: "UBER_PROFIT_OFFER_\(Int(analysis.offer.timestamp * 1000))",
            content: content,
            trigger: nil
        )

        center.add(request, withCompletionHandler: nil)
    }

    public func sendRideAcceptedBanner(analysis: RideAnalysis) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        let netStr = String(format: "R$ %.2f", analysis.netProfitBRL).replacingOccurrences(of: ".", with: ",")
        let fareStr = String(format: "R$ %.2f", analysis.offer.fareBRL).replacingOccurrences(of: ".", with: ",")
        let distStr = String(format: "%.1f km", analysis.offer.totalDistanceKm).replacingOccurrences(of: ".", with: ",")

        content.title = "✅ Corrida Salva nos Ganhos! (\(analysis.offer.appSource))"
        content.subtitle = "Lucro Livre: +\(netStr)"
        content.body = "Tarifa: \(fareStr) • \(distStr) • \(analysis.offer.totalMinutes) min"
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let request = UNNotificationRequest(
            identifier: "UBER_PROFIT_ACCEPTED_\(Int(Date().timeIntervalSince1970 * 1000))",
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == acceptActionIdentifier {
            onAcceptRideFromNotification?()
        } else if response.actionIdentifier == confirmYesActionIdentifier,
                  let json = response.notification.request.content.userInfo["offerJSON"] as? String,
                  let data = json.data(using: .utf8),
                  let offer = try? JSONDecoder().decode(RideOfferPayload.self, from: data) {
            onConfirmMaybeAcceptedRide?(offer)
        }
        completionHandler()
    }
}
