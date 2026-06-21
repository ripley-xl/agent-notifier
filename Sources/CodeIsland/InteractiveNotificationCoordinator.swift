import Foundation
import CryptoKit
import UserNotifications
import AgentNotifierCore

protocol AgentNotificationCentering: AnyObject {
    var delegate: UNUserNotificationCenterDelegate? { get set }

    func setAgentNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func requestAgentAuthorization(
        options: UNAuthorizationOptions,
        completionHandler: @escaping (Bool, Error?) -> Void
    )
    func addAgentNotificationRequest(_ request: UNNotificationRequest)
    func removeAgentDeliveredNotifications(withIdentifiers identifiers: [String])
    func removeAgentPendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: AgentNotificationCentering {
    func setAgentNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        setNotificationCategories(categories)
    }

    func requestAgentAuthorization(
        options: UNAuthorizationOptions,
        completionHandler: @escaping (Bool, Error?) -> Void
    ) {
        requestAuthorization(options: options, completionHandler: completionHandler)
    }

    func addAgentNotificationRequest(_ request: UNNotificationRequest) {
        add(request)
    }

    func removeAgentDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removeAgentPendingNotificationRequests(withIdentifiers identifiers: [String]) {
        removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

struct InteractiveNotificationMessage: Equatable {
    let identifier: String
    let categoryIdentifier: String
    let threadIdentifier: String
    let title: String
    let body: String
    let userInfo: [String: String]

    static func permission(event: HookEvent, session: SessionSnapshot?) -> InteractiveNotificationMessage {
        let sessionId = event.sessionId ?? "default"
        let tool = trimmed(event.toolName)
            ?? trimmed(session?.currentTool)
            ?? L10n.shared["notification_tool_fallback"]
        let host = trimmed(session?.remoteHostName)
        let detail = trimmed(event.toolDescription) ?? trimmed(session?.toolDescription)
        let body = compactBody([
            host.map { "\(L10n.shared["notification_remote_label"]): \($0)" },
            "\(L10n.shared["notification_tool_label"]): \(tool)",
            detail,
        ])
        return InteractiveNotificationMessage(
            identifier: identifier(kind: "permission", sessionId: sessionId),
            categoryIdentifier: InteractiveNotificationCoordinator.permissionCategory,
            threadIdentifier: sessionId,
            title: titleWithHost(L10n.shared["notification_approval_title"], host: host),
            body: body,
            userInfo: [
                "kind": "permission",
                "sessionId": sessionId,
            ]
        )
    }

    static func question(request: QuestionRequest, session: SessionSnapshot?) -> InteractiveNotificationMessage {
        let sessionId = request.event.sessionId ?? "default"
        let host = trimmed(session?.remoteHostName)
        let payload = request.currentQuestionPayload
        let question = payload.isSecret
            ? L10n.shared["notification_secret_question"]
            : (trimmed(payload.question) ?? L10n.shared["notification_question_fallback"])
        let body = compactBody([
            host.map { "\(L10n.shared["notification_remote_label"]): \($0)" },
            questionProgress(for: request),
            question,
        ])
        return InteractiveNotificationMessage(
            identifier: identifier(kind: "question", sessionId: sessionId),
            categoryIdentifier: payload.isSecret
                ? InteractiveNotificationCoordinator.secretQuestionCategory
                : InteractiveNotificationCoordinator.questionCategory,
            threadIdentifier: sessionId,
            title: titleWithHost(L10n.shared["notification_question_title"], host: host),
            body: body,
            userInfo: [
                "kind": "question",
                "sessionId": sessionId,
            ]
        )
    }

    private static func titleWithHost(_ title: String, host: String?) -> String {
        guard let host else { return title }
        return "\(title) · \(host)"
    }

    private static func compactBody(_ parts: [String?]) -> String {
        let joined = parts
            .compactMap { trimmed($0) }
            .joined(separator: "\n")
        return truncate(joined.isEmpty ? L10n.shared["notification_open_review"] : joined, limit: 220)
    }

    static func identifier(kind: String, sessionId: String) -> String {
        let safe = String(sessionId.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." {
                return ch
            }
            return "-"
        })
        let scoped = safe.count <= 96
            ? safe
            : "\(String(safe.prefix(79)))-\(stableIdentifierHash(sessionId).prefix(16))"
        return "agent-notifier.\(kind).\(scoped)"
    }

    private static func stableIdentifierHash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func questionProgress(for request: QuestionRequest) -> String? {
        guard let askState = request.askUserQuestionState, askState.items.count > 1 else {
            return nil
        }
        let index = askState.items.firstIndex { askState.answers[$0.answerKey] == nil } ?? 0
        return "\(index + 1)/\(askState.items.count)"
    }

    private static func trimmed(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func truncate(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        let end = value.index(value.startIndex, offsetBy: max(0, limit - 1))
        return String(value[..<end]) + "…"
    }
}

final class InteractiveNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    static let shared = InteractiveNotificationCoordinator()

    static let permissionCategory = "agent-notifier.permission"
    static let questionCategory = "agent-notifier.question"
    static let secretQuestionCategory = "agent-notifier.question.secret"

    private static let allowAction = "agent-notifier.permission.allow"
    private static let allowAlwaysAction = "agent-notifier.permission.allowAlways"
    private static let denyAction = "agent-notifier.permission.deny"
    private static let replyAction = "agent-notifier.question.reply"
    private static let skipQuestionAction = "agent-notifier.question.skip"

    private weak var appState: AppState?
    private let center: AgentNotificationCentering
    private var authorizationRequested = false

    init(center: AgentNotificationCentering = UNUserNotificationCenter.current()) {
        self.center = center
        super.init()
    }

    @MainActor
    func configure(appState: AppState) {
        self.appState = appState
        registerCategories()
        center.delegate = self
        appState.onPermissionQueued = { [weak self, weak appState] request in
            guard let self, let appState else { return }
            let sessionId = request.event.sessionId ?? "default"
            let message = InteractiveNotificationMessage.permission(
                event: request.event,
                session: appState.sessions[sessionId]
            )
            self.schedule(message)
        }
        appState.onPermissionResolved = { [weak self, weak appState] request in
            guard let self else { return }
            self.clearOrRefreshPermissionNotification(for: request, appState: appState)
        }
        appState.onQuestionQueued = { [weak self, weak appState] request in
            guard let self, let appState else { return }
            let sessionId = request.event.sessionId ?? "default"
            let message = InteractiveNotificationMessage.question(
                request: request,
                session: appState.sessions[sessionId]
            )
            self.schedule(message)
        }
        appState.onQuestionUpdated = { [weak self, weak appState] request in
            guard let self else { return }
            self.clearOrRefreshQuestionNotification(for: request, appState: appState)
        }
        appState.onQuestionResolved = { [weak self, weak appState] request in
            guard let self else { return }
            self.clearOrRefreshQuestionNotification(for: request, appState: appState)
        }
    }

    private func registerCategories() {
        let allow = UNNotificationAction(
            identifier: Self.allowAction,
            title: L10n.shared["notification_action_allow"],
            options: []
        )
        let allowAlways = UNNotificationAction(
            identifier: Self.allowAlwaysAction,
            title: L10n.shared["notification_action_always_allow"],
            options: []
        )
        let deny = UNNotificationAction(
            identifier: Self.denyAction,
            title: L10n.shared["notification_action_deny"],
            options: [.destructive]
        )
        let permission = UNNotificationCategory(
            identifier: Self.permissionCategory,
            actions: [allow, allowAlways, deny],
            intentIdentifiers: [],
            options: []
        )

        let reply = UNTextInputNotificationAction(
            identifier: Self.replyAction,
            title: L10n.shared["notification_action_reply"],
            options: [],
            textInputButtonTitle: L10n.shared["notification_action_send"],
            textInputPlaceholder: L10n.shared["notification_reply_placeholder"]
        )
        let skip = UNNotificationAction(
            identifier: Self.skipQuestionAction,
            title: L10n.shared["notification_action_skip"],
            options: [.destructive]
        )
        let question = UNNotificationCategory(
            identifier: Self.questionCategory,
            actions: [reply, skip],
            intentIdentifiers: [],
            options: []
        )
        let secretQuestion = UNNotificationCategory(
            identifier: Self.secretQuestionCategory,
            actions: [skip],
            intentIdentifiers: [],
            options: []
        )
        center.setAgentNotificationCategories([permission, question, secretQuestion])
    }

    private func schedule(_ message: InteractiveNotificationMessage) {
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        content.categoryIdentifier = message.categoryIdentifier
        content.threadIdentifier = message.threadIdentifier
        content.userInfo = message.userInfo
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: message.identifier,
            content: content,
            trigger: nil
        )
        center.addAgentNotificationRequest(request)
    }

    private func requestAuthorizationIfNeeded() {
        guard !authorizationRequested else { return }
        authorizationRequested = true
        center.requestAgentAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    @MainActor
    private func clearOrRefreshPermissionNotification(for request: PermissionRequest, appState: AppState?) {
        let sessionId = request.event.sessionId ?? "default"
        removeNotification(kind: "permission", sessionId: sessionId)

        guard let next = appState?.permissionQueue.first(where: { ($0.event.sessionId ?? "default") == sessionId }) else {
            return
        }
        schedule(InteractiveNotificationMessage.permission(
            event: next.event,
            session: appState?.sessions[sessionId]
        ))
    }

    @MainActor
    private func clearOrRefreshQuestionNotification(for request: QuestionRequest, appState: AppState?) {
        let sessionId = request.event.sessionId ?? "default"
        removeNotification(kind: "question", sessionId: sessionId)

        guard let next = appState?.questionQueue.first(where: { ($0.event.sessionId ?? "default") == sessionId }) else {
            return
        }
        schedule(InteractiveNotificationMessage.question(
            request: next,
            session: appState?.sessions[sessionId]
        ))
    }

    private func removeNotification(kind: String, sessionId: String) {
        let identifier = InteractiveNotificationMessage.identifier(kind: kind, sessionId: sessionId)
        center.removeAgentPendingNotificationRequests(withIdentifiers: [identifier])
        center.removeAgentDeliveredNotifications(withIdentifiers: [identifier])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionIdentifier = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let text = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor [weak self] in
            self?.handle(actionIdentifier: actionIdentifier, userInfo: userInfo, text: text)
            completionHandler()
        }
    }

    @MainActor
    private func handle(actionIdentifier: String, userInfo: [AnyHashable: Any], text: String?) {
        guard let kind = userInfo["kind"] as? String,
              let sessionId = userInfo["sessionId"] as? String else {
            return
        }

        let action: String?
        switch actionIdentifier {
        case Self.allowAction:
            action = "allow"
        case Self.allowAlwaysAction:
            action = "allowAlways"
        case Self.denyAction:
            action = "deny"
        case Self.replyAction:
            action = "reply"
        case Self.skipQuestionAction:
            action = "skip"
        case UNNotificationDefaultActionIdentifier:
            if kind == "permission" {
                _ = appState?.bringPendingPermissionToFront(sessionId: sessionId)
            } else if kind == "question" {
                _ = appState?.bringPendingQuestionToFront(sessionId: sessionId)
            }
            return
        default:
            action = nil
        }

        guard let action else { return }
        _ = appState?.handleInteractiveNotificationAction(
            kind: kind,
            action: action,
            sessionId: sessionId,
            text: text
        )
    }
}
