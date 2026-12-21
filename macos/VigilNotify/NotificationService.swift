import Log
import UserNotifications
import VigilActivity

/// Open only a signed Vigil turn. An unknown or damaged message stays generic.
final class NotificationService: UNNotificationServiceExtension {
    private let noteLog = log.scope("note")

    override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            return contentHandler(request.content)
        }
        let push = String(request.identifier.prefix(8))
        do {
            let turn = try TurnNotification.open(content)
            noteLog.info("turn opened", ["push": push, "pane": turn.pane, "asked": turn.asked])
        } catch {
            noteLog.warn("stays generic", ["push": push, "err": error])
            return contentHandler(request.content)
        }
        contentHandler(content)
    }
}
