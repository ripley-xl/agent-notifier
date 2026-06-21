import XCTest
import UserNotifications
@testable import AgentNotifier
import AgentNotifierCore

@MainActor
final class InteractiveNotificationCoordinatorTests: XCTestCase {
    private var previousLanguage: String?

    override func setUp() {
        super.setUp()
        previousLanguage = L10n.shared.language
        L10n.shared.language = "en"
    }

    override func tearDown() {
        if let previousLanguage {
            L10n.shared.language = previousLanguage
        }
        previousLanguage = nil
        super.tearDown()
    }

    func testPermissionNotificationMessageIsCompactAndHostAware() throws {
        let event = try makePermissionRequestEvent(
            sessionId: "remote:host-a:s1",
            description: String(repeating: "approve deployment ", count: 30),
            command: "deploy --prod"
        )
        var session = SessionSnapshot()
        session.remoteHostName = "anydev"

        let message = InteractiveNotificationMessage.permission(event: event, session: session)

        XCTAssertEqual(message.categoryIdentifier, InteractiveNotificationCoordinator.permissionCategory)
        XCTAssertEqual(message.userInfo["kind"], "permission")
        XCTAssertEqual(message.userInfo["sessionId"], "remote:host-a:s1")
        XCTAssertEqual(message.title, "Agent needs approval · anydev")
        XCTAssertTrue(message.body.contains("Remote: anydev"))
        XCTAssertTrue(message.body.contains("Tool: Bash"))
        XCTAssertLessThanOrEqual(message.body.count, 220)
    }

    func testNotificationIdentifierKeepsShortSessionReadable() {
        XCTAssertEqual(
            InteractiveNotificationMessage.identifier(kind: "question", sessionId: "remote:host-a:shared-session"),
            "agent-notifier.question.remote-host-a-shared-session"
        )
    }

    func testNotificationIdentifierUsesHashSuffixForLongSessionIDs() {
        let commonPrefix = "remote:host-a:" + String(repeating: "shared-provider-session-", count: 8)
        let first = InteractiveNotificationMessage.identifier(kind: "question", sessionId: commonPrefix + "one")
        let second = InteractiveNotificationMessage.identifier(kind: "question", sessionId: commonPrefix + "two")
        let prefix = "agent-notifier.question."

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasPrefix(prefix))
        XCTAssertTrue(second.hasPrefix(prefix))
        XCTAssertEqual(first.dropFirst(prefix.count).count, 96)
        XCTAssertEqual(second.dropFirst(prefix.count).count, 96)
        XCTAssertTrue(first.dropFirst(prefix.count).contains("-"))
        XCTAssertTrue(second.dropFirst(prefix.count).contains("-"))
    }

    func testPermissionNotificationQueuedFromRemoteEventShowsHostInTitle() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let event = try makePermissionRequestEvent(
            sessionId: "s1",
            description: "approve deploy",
            command: "deploy --prod",
            remoteHostID: "host-a",
            remoteHostName: "anydev"
        )
        let response = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handlePermissionRequest(event, continuation: continuation)
            }
        }
        await Task.yield()

        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(center.addedRequests[0].content.title, "Agent needs approval · anydev")
        XCTAssertTrue(center.addedRequests[0].content.body.contains("Remote: anydev"))

        appState.denyPermission()
        _ = await response.value
    }

    func testQuestionNotificationQueuedFromRemoteEventShowsHostInTitle() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let event = try makeAskUserQuestionEvent(
            sessionId: "s1",
            question: "Continue?",
            remoteHostID: "host-a",
            remoteHostName: "anydev"
        )
        let response = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(event, continuation: continuation)
            }
        }
        await Task.yield()

        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(center.addedRequests[0].content.title, "Agent asks a question · anydev")
        XCTAssertTrue(center.addedRequests[0].content.body.contains("Remote: anydev"))
        XCTAssertTrue(center.addedRequests[0].content.body.contains("Continue?"))

        appState.skipQuestion()
        _ = await response.value
    }

    func testSecretQuestionNotificationDoesNotExposeInlineReply() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let event = try makeAskUserQuestionEvent(
            sessionId: "secret-question",
            questions: [
                ("API key?", ["paste"]),
            ],
            isSecret: true,
            remoteHostID: "host-a",
            remoteHostName: "anydev"
        )
        let response = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(event, continuation: continuation)
            }
        }
        await Task.yield()

        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(center.addedRequests[0].content.categoryIdentifier, InteractiveNotificationCoordinator.secretQuestionCategory)
        XCTAssertEqual(center.addedRequests[0].content.title, "Agent asks a question · anydev")
        XCTAssertTrue(center.addedRequests[0].content.body.contains("Secret question"))
        XCTAssertFalse(center.addedRequests[0].content.body.contains("API key?"))

        let secretCategory = try XCTUnwrap(center.categories.first {
            $0.identifier == InteractiveNotificationCoordinator.secretQuestionCategory
        })
        XCTAssertFalse(secretCategory.actions.contains { $0 is UNTextInputNotificationAction })
        XCTAssertEqual(secretCategory.actions.map(\.identifier), ["agent-notifier.question.skip"])

        XCTAssertFalse(appState.handleInteractiveNotificationAction(
            kind: "question",
            action: "reply",
            sessionId: event.sessionId ?? "",
            text: "sk-live-secret"
        ))
        XCTAssertEqual(appState.questionQueue.count, 1)

        appState.skipQuestion()
        let skipped = await response.value
        XCTAssertEqual(try extractPermissionBehavior(from: skipped), "deny")
    }

    func testPermissionNotificationActionTargetsMatchingSession() async throws {
        let appState = AppState()
        let eventA = try makePermissionRequestEvent(sessionId: "session-a", description: "approve A", command: "echo A")
        let eventB = try makePermissionRequestEvent(sessionId: "session-b", description: "approve B", command: "echo B")

        let responseA = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handlePermissionRequest(eventA, continuation: continuation)
            }
        }
        await Task.yield()
        let responseB = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handlePermissionRequest(eventB, continuation: continuation)
            }
        }
        await Task.yield()

        XCTAssertEqual(appState.permissionQueue.map { $0.event.sessionId }, ["session-a", "session-b"])

        XCTAssertTrue(appState.handleInteractiveNotificationAction(
            kind: "permission",
            action: "deny",
            sessionId: "session-b"
        ))

        let denied = await responseB.value
        XCTAssertEqual(try extractPermissionBehavior(from: denied), "deny")
        XCTAssertEqual(appState.permissionQueue.map { $0.event.sessionId }, ["session-a"])

        appState.approvePermission()
        let allowed = await responseA.value
        XCTAssertEqual(try extractPermissionBehavior(from: allowed), "allow")
    }

    func testQuestionNotificationReplyTargetsMatchingSession() async throws {
        let appState = AppState()
        let eventA = try makeAskUserQuestionEvent(sessionId: "question-a", question: "Continue A?")
        let eventB = try makeAskUserQuestionEvent(sessionId: "question-b", question: "Continue B?")

        let responseA = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(eventA, continuation: continuation)
            }
        }
        await Task.yield()
        let responseB = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(eventB, continuation: continuation)
            }
        }
        await Task.yield()

        XCTAssertEqual(appState.questionQueue.map { $0.event.sessionId }, ["question-a", "question-b"])

        XCTAssertTrue(appState.handleInteractiveNotificationAction(
            kind: "question",
            action: "reply",
            sessionId: "question-b",
            text: "继续"
        ))

        let answered = await responseB.value
        XCTAssertEqual(try extractAnswer(from: answered, question: "Continue B?"), "继续")
        XCTAssertEqual(appState.questionQueue.map { $0.event.sessionId }, ["question-a"])

        appState.skipQuestion()
        let skipped = await responseA.value
        XCTAssertEqual(try extractPermissionBehavior(from: skipped), "deny")
    }

    func testRemoteQuestionNotificationsAreHostScopedWhenProviderSessionIDsMatch() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let eventA = try makeAskUserQuestionEvent(
            sessionId: "shared-session",
            question: "Continue host A?",
            remoteHostID: "host-a",
            remoteHostName: "anydev"
        )
        let eventB = try makeAskUserQuestionEvent(
            sessionId: "shared-session",
            question: "Continue host B?",
            remoteHostID: "host-b",
            remoteHostName: "cvm"
        )

        let responseA = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(eventA, continuation: continuation)
            }
        }
        await Task.yield()
        let responseB = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(eventB, continuation: continuation)
            }
        }
        await Task.yield()

        let sessionA = try XCTUnwrap(eventA.sessionId)
        let sessionB = try XCTUnwrap(eventB.sessionId)
        XCTAssertEqual(sessionA, "remote:host-a:shared-session")
        XCTAssertEqual(sessionB, "remote:host-b:shared-session")
        XCTAssertNotEqual(sessionA, sessionB)
        XCTAssertEqual(center.addedRequests.map(\.identifier), [
            InteractiveNotificationMessage.identifier(kind: "question", sessionId: sessionA),
            InteractiveNotificationMessage.identifier(kind: "question", sessionId: sessionB),
        ])
        XCTAssertEqual(center.addedRequests.map(\.content.title), [
            "Agent asks a question · anydev",
            "Agent asks a question · cvm",
        ])

        XCTAssertTrue(appState.handleInteractiveNotificationAction(
            kind: "question",
            action: "reply",
            sessionId: sessionB,
            text: "继续 B"
        ))

        let answeredB = await responseB.value
        XCTAssertEqual(try extractAnswer(from: answeredB, question: "Continue host B?"), "继续 B")
        XCTAssertEqual(appState.questionQueue.map { $0.event.sessionId }, [sessionA])

        appState.skipQuestion()
        let skippedA = await responseA.value
        XCTAssertEqual(try extractPermissionBehavior(from: skippedA), "deny")
    }

    func testRemoteHostDisconnectClearsThatHostsSystemNotifications() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let permissionA = try makePermissionRequestEvent(
            sessionId: "shared-session",
            description: "approve host A",
            command: "echo A",
            remoteHostID: "host-a",
            remoteHostName: "anydev"
        )
        let questionB = try makeAskUserQuestionEvent(
            sessionId: "shared-session",
            question: "Continue host B?",
            remoteHostID: "host-b",
            remoteHostName: "cvm"
        )

        let permissionResponse = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handlePermissionRequest(permissionA, continuation: continuation)
            }
        }
        await Task.yield()
        let questionResponse = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(questionB, continuation: continuation)
            }
        }
        await Task.yield()

        let permissionSession = try XCTUnwrap(permissionA.sessionId)
        let questionSession = try XCTUnwrap(questionB.sessionId)
        let permissionIdentifier = InteractiveNotificationMessage.identifier(
            kind: "permission",
            sessionId: permissionSession
        )
        let questionIdentifier = InteractiveNotificationMessage.identifier(
            kind: "question",
            sessionId: questionSession
        )
        XCTAssertEqual(center.addedRequests.map(\.identifier), [
            permissionIdentifier,
            questionIdentifier,
        ])

        appState.removeRemoteSessions(hostId: "host-a")

        let deniedPermission = await permissionResponse.value
        XCTAssertEqual(try extractPermissionBehavior(from: deniedPermission), "deny")
        XCTAssertEqual(center.removedPendingIdentifiers, [permissionIdentifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [permissionIdentifier])
        XCTAssertEqual(appState.questionQueue.map { $0.event.sessionId }, [questionSession])
        XCTAssertNotNil(appState.sessions[questionSession])

        appState.removeRemoteSessions(hostId: "host-b")
        let deniedQuestion = await questionResponse.value
        XCTAssertEqual(try extractPermissionBehavior(from: deniedQuestion), "deny")
        XCTAssertEqual(center.removedPendingIdentifiers, [permissionIdentifier, questionIdentifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [permissionIdentifier, questionIdentifier])
    }

    func testMultiQuestionNotificationReplyRefreshesToNextQuestion() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let event = try makeAskUserQuestionEvent(
            sessionId: "multi-question",
            questions: [
                ("Work mode?", ["Direct", "Plan first"]),
                ("Output style?", ["Brief", "Balanced"]),
            ]
        )

        let response = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handleAskUserQuestion(event, continuation: continuation)
            }
        }
        await Task.yield()

        let identifier = InteractiveNotificationMessage.identifier(
            kind: "question",
            sessionId: "multi-question"
        )
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertTrue(center.addedRequests[0].content.body.contains("1/2"))
        XCTAssertTrue(center.addedRequests[0].content.body.contains("Work mode?"))

        XCTAssertTrue(appState.handleInteractiveNotificationAction(
            kind: "question",
            action: "reply",
            sessionId: "multi-question",
            text: "Direct"
        ))

        XCTAssertEqual(appState.questionQueue.count, 1)
        XCTAssertEqual(center.removedPendingIdentifiers, [identifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [identifier])
        XCTAssertEqual(center.addedRequests.count, 2)
        XCTAssertTrue(center.addedRequests[1].content.body.contains("2/2"))
        XCTAssertTrue(center.addedRequests[1].content.body.contains("Output style?"))
        XCTAssertFalse(center.addedRequests[1].content.body.contains("Work mode?"))

        XCTAssertTrue(appState.handleInteractiveNotificationAction(
            kind: "question",
            action: "reply",
            sessionId: "multi-question",
            text: "Balanced"
        ))

        let answered = await response.value
        XCTAssertEqual(try extractAnswer(from: answered, question: "Work mode?"), "Direct")
        XCTAssertEqual(try extractAnswer(from: answered, question: "Output style?"), "Balanced")
        XCTAssertEqual(appState.questionQueue.count, 0)
        XCTAssertEqual(center.removedPendingIdentifiers, [identifier, identifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [identifier, identifier])
    }

    func testQuestionNotificationMessageUsesFirstUnansweredQuestion() throws {
        let event = try makeAskUserQuestionEvent(
            sessionId: "question-progress",
            questions: [
                ("First?", ["A"]),
                ("Second?", ["B"]),
            ]
        )
        let payloads = [
            QuestionPayload(question: "First?", options: ["A"]),
            QuestionPayload(question: "Second?", options: ["B"]),
        ]
        let items = payloads.enumerated().map { index, payload in
            AskUserQuestionItem(
                payload: payload,
                answerKey: payload.question,
                multiSelect: false
            )
        }
        let request = QuestionRequest(
            event: event,
            question: payloads[0],
            resolution: .codexAppServer { _ in },
            askUserQuestionState: AskUserQuestionState(
                items: items,
                answers: ["First?": "A"]
            )
        )

        let message = InteractiveNotificationMessage.question(request: request, session: nil)

        XCTAssertTrue(message.body.contains("2/2"))
        XCTAssertTrue(message.body.contains("Second?"))
        XCTAssertFalse(message.body.contains("First?"))
    }

    func testResolvedPermissionRemovesSystemNotification() async throws {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let event = try makePermissionRequestEvent(
            sessionId: "remote:host-a:s1",
            description: "approve deployment",
            command: "deploy --prod"
        )
        let response = Task<Data, Never> {
            await withCheckedContinuation { continuation in
                appState.handlePermissionRequest(event, continuation: continuation)
            }
        }
        await Task.yield()

        let identifier = InteractiveNotificationMessage.identifier(
            kind: "permission",
            sessionId: "remote:host-a:s1"
        )
        XCTAssertEqual(center.addedRequests.map(\.identifier), [identifier])

        appState.approvePermission()
        _ = await response.value

        XCTAssertEqual(center.removedPendingIdentifiers, [identifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [identifier])
    }

    func testCodexAppServerQuestionSchedulesAndClearsSystemNotification() {
        let appState = AppState()
        let center = FakeNotificationCenter()
        let coordinator = InteractiveNotificationCoordinator(center: center)
        coordinator.configure(appState: appState)

        let message = makeCodexRequestUserInput(threadId: "codex-thread", question: "Which plan?")
        appState.handleCodexAppServerMessage(message)

        let identifier = InteractiveNotificationMessage.identifier(
            kind: "question",
            sessionId: "codexapp:codex-thread"
        )
        XCTAssertEqual(center.addedRequests.map(\.identifier), [identifier])
        XCTAssertEqual(center.addedRequests.first?.content.categoryIdentifier, InteractiveNotificationCoordinator.questionCategory)
        XCTAssertEqual(center.addedRequests.first?.content.userInfo["sessionId"] as? String, "codexapp:codex-thread")

        let resolved = CodexAppServerClient.parseMessage(Data(
            #"{"jsonrpc":"2.0","method":"serverRequest/resolved","params":{"threadId":"codex-thread","requestId":"req-1"}}"#.utf8
        ))!
        appState.handleCodexAppServerMessage(resolved)

        XCTAssertEqual(center.removedPendingIdentifiers, [identifier])
        XCTAssertEqual(center.removedDeliveredIdentifiers, [identifier])
    }

    private func makePermissionRequestEvent(
        sessionId: String,
        description: String,
        command: String,
        remoteHostID: String? = nil,
        remoteHostName: String? = nil
    ) throws -> HookEvent {
        var raw: [String: Any] = [
            "hook_event_name": "PermissionRequest",
            "session_id": sessionId,
            "tool_name": "Bash",
            "tool_input": [
                "description": description,
                "command": command,
            ],
        ]
        if let remoteHostID {
            raw["_remote_host_id"] = remoteHostID
        }
        if let remoteHostName {
            raw["_remote_host_name"] = remoteHostName
        }
        return try makeEvent(raw)
    }

    private func makeAskUserQuestionEvent(
        sessionId: String,
        question: String,
        remoteHostID: String? = nil,
        remoteHostName: String? = nil
    ) throws -> HookEvent {
        try makeAskUserQuestionEvent(
            sessionId: sessionId,
            questions: [(question, ["继续", "停止"])],
            remoteHostID: remoteHostID,
            remoteHostName: remoteHostName
        )
    }

    private func makeAskUserQuestionEvent(
        sessionId: String,
        questions: [(String, [String])],
        isSecret: Bool = false,
        remoteHostID: String? = nil,
        remoteHostName: String? = nil
    ) throws -> HookEvent {
        var raw: [String: Any] = [
            "hook_event_name": "PermissionRequest",
            "session_id": sessionId,
            "tool_name": "AskUserQuestion",
            "tool_input": [
                "questions": questions.map { question, options in
                    [
                        "question": question,
                        "isSecret": isSecret,
                        "options": options.map { ["label": $0] },
                    ]
                },
            ],
        ]
        if let remoteHostID {
            raw["_remote_host_id"] = remoteHostID
        }
        if let remoteHostName {
            raw["_remote_host_name"] = remoteHostName
        }
        return try makeEvent(raw)
    }

    private func makeEvent(_ raw: [String: Any]) throws -> HookEvent {
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try XCTUnwrap(HookEvent(from: data))
    }

    private func makeCodexRequestUserInput(threadId: String, question: String) -> CodexJSONRPCMessage {
        let raw: [String: Any] = [
            "jsonrpc": "2.0",
            "id": "req-1",
            "method": "item/tool/requestUserInput",
            "params": [
                "threadId": threadId,
                "turnId": "turn-1",
                "itemId": "item-1",
                "questions": [
                    [
                        "id": "q1",
                        "question": question,
                        "options": [
                            ["label": "继续", "description": ""],
                        ],
                    ],
                ],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: raw)
        return CodexAppServerClient.parseMessage(data)!
    }

    private func extractPermissionBehavior(from data: Data) throws -> String? {
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let output = try XCTUnwrap(raw["hookSpecificOutput"] as? [String: Any])
        let decision = try XCTUnwrap(output["decision"] as? [String: Any])
        return decision["behavior"] as? String
    }

    private func extractAnswer(from data: Data, question: String) throws -> String? {
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let output = try XCTUnwrap(raw["hookSpecificOutput"] as? [String: Any])
        let decision = try XCTUnwrap(output["decision"] as? [String: Any])
        let updatedInput = try XCTUnwrap(decision["updatedInput"] as? [String: Any])
        let answers = try XCTUnwrap(updatedInput["answers"] as? [String: String])
        return answers[question]
    }
}

private final class FakeNotificationCenter: AgentNotificationCentering {
    weak var delegate: UNUserNotificationCenterDelegate?
    var categories: Set<UNNotificationCategory> = []
    var authorizationRequests: [UNAuthorizationOptions] = []
    var addedRequests: [UNNotificationRequest] = []
    var removedDeliveredIdentifiers: [String] = []
    var removedPendingIdentifiers: [String] = []

    func setAgentNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        self.categories = categories
    }

    func requestAgentAuthorization(
        options: UNAuthorizationOptions,
        completionHandler: @escaping (Bool, Error?) -> Void
    ) {
        authorizationRequests.append(options)
        completionHandler(true, nil)
    }

    func addAgentNotificationRequest(_ request: UNNotificationRequest) {
        addedRequests.append(request)
    }

    func removeAgentDeliveredNotifications(withIdentifiers identifiers: [String]) {
        removedDeliveredIdentifiers.append(contentsOf: identifiers)
    }

    func removeAgentPendingNotificationRequests(withIdentifiers identifiers: [String]) {
        removedPendingIdentifiers.append(contentsOf: identifiers)
    }
}
