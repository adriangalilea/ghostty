import AuthzEndpoint
import AuthzClient
import Log
import UIKit
import UserNotifications
import VigilActivity
import VigilWire

/// Vigil uses the endpoint for pairing, tether and push registration.
/// Authz handles its own questions and notifications.
@MainActor final class VigilAuthz {
    static let shared = VigilAuthz()

    let runtime = EndpointRuntime(
        .init(
            tetherApp: VigilWire.app, keyGroup: "G387QW47LV.com.adriangalilea.vigil.keys",
            sealGroup: "G387QW47LV.com.adriangalilea.vigil.notify", activityGroup: nil,
            name: "vigil on \(UIDevice.current.name)"))

    /// Starts (or, back on screen, resumes) the app's tether node: it joins
    /// the homes, and the phone model reaches the Macs' sessions through
    /// it. Asks APNs for this app's push address, where a Mac's
    /// notifications reach it.
    func start() {
        Task {
            await runtime.start()
            VigilPhone.shared.receipts.info("authz", "runtime started", ["status": "\(self.runtime.status)"])
            if let node = runtime.node {
                VigilPhone.shared.attach(node: node)
            } else {
                // Nothing reaches a Mac without the node: said, never blank.
                VigilPhone.shared.unlinked(runtime.status)
            }
        }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// The app leaves the screen and iOS suspends it: every connection is
    /// closed now (Authz for iPhone does the same). Held across the
    /// suspension, one looks open on return while the network under it is
    /// gone, and everything waits on it until QUIC's idle timeout; closed,
    /// the return dials fresh (the directories follow again, an open pane
    /// re-dials), on whatever network the phone is on by then.
    func leave() {
        Task {
            await runtime.leave()
            VigilPhone.shared.receipts.info("scene", "background; connections closed")
        }
    }

    /// This build's APNs environment (its entitlement: development), for
    /// every token it hands out.
    static let apns: PushRoute.Environment = .sandbox

    /// APNs gave this app its push address.
    func pushToken(_ token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        VigilAgents.alert(hex)
        do {
            try runtime.setPush(token: hex, environment: Self.apns, activityStart: nil)
        } catch {
            VigilPhone.shared.receipts.error("authz", "push route not set", ["err": error])
        }
    }
}

extension VigilPhone {
    /// An activity tap may run with the app in the background. Keep
    /// question text and the selected answer off the Lock Screen notice.
    func activityFailure(_ title: String, _ message: String) async {
        if UIApplication.shared.applicationState != .active {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .authorized && settings.alertSetting == .enabled {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = message
                content.interruptionLevel = .active
                do {
                    try await center.add(UNNotificationRequest(identifier: "activity-answer/" + UUID().uuidString,
                                                               content: content, trigger: nil))
                    return
                } catch {
                    receipts.error("activity", "could not show answer notice", ["err": error])
                }
            }
        }
        failure = .init(title: title, message: message)
    }
}

/// Receives Vigil's turn notifications and standalone activity actions.
final class VigilAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(TurnNotification.categories)
        AnswerIntent.answer = { device, request, action, shown in
            await VigilAuthz.shared.runtime.start()
            await VigilPhone.shared.answerFromActivity(device: device, request: request, action: action, shown: shown)
        }
        OpenPaneIntent.open = { pane, keyboard in VigilPhone.shared.openPane(pane, keyboard: keyboard) }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        Task { @MainActor in VigilAuthz.shared.pushToken(token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in VigilPhone.shared.receipts.error("authz", "apns registration failed", ["err": error]) }
    }

    /// Open, the app is the surface: the notification only joins the list.
    /// (Completion-handler forms completed on main: UIKit asserts otherwise.)
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completion: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        let answerNotice = notification.request.identifier.hasPrefix("activity-answer/")
        DispatchQueue.main.async { completion(answerNotice ? [.list, .banner] : [.list]) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping @Sendable () -> Void
    ) {
        // A turn that ended: a line under it is typed into its pane on its
        // Mac, a tap opens the pane.
        if let turn = TurnNotification.read(response) {
            Task { @MainActor in
                if let line = turn.line {
                    await VigilTurnReply.send(line, to: turn)
                } else {
                    VigilPhone.shared.openPane(turn.pane)
                }
                completion()
            }
            return
        }
        completion()
    }
}
