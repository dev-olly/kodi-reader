import EpubKit
import Foundation
import Observation

/// Owns the Ask AI conversation: references, streaming replies, and persistence.
@MainActor
@Observable
final class ChatController {
    var messages: [ChatMessage] = []
    var input: String = ""
    var pendingReferences: [ChatReference] = []
    var isStreaming = false { didSet { if oldValue && !isStreaming { onStreamStopped?() } } }
    var onStreamStopped: (() -> Void)?
    var errorMessage: String?
    private var visualAccessAccount: UUID?
    /// Set by the panel so Cmd+L can park the caret in the composer.
    var shouldFocusComposer = false

    /// Saved threads for the open book, newest first.
    private(set) var threads: [ChatThread] = []
    private(set) var activeThreadID: UUID?

    var onCreditsChanged: (() -> Void)?
    var onInsufficientCredits: (() -> Void)?
    /// Semantic request lifecycle callbacks carry no question or response content.
    var onRequestStarted: ((UUID) -> Void)?
    var onRequestCompleted: ((UUID, AnalyticsAIRequestTiming?) -> Void)?
    var onRequestFailed: ((UUID, Error, AnalyticsAIRequestTiming?) -> Void)?
    var onRequestCancelled: ((UUID, AnalyticsAIRequestTiming?) -> Void)?
    /// Called after the conversation changes so AppModel can write the book record.
    var onPersist: (([ChatThread], UUID?) -> Void)?
    /// Live book metadata for the system prompt.
    var contextProvider: () -> AIChatService.Context = {
        AIChatService.Context(bookTitle: "", author: "", chapterTitle: nil)
    }

    @ObservationIgnored let configStore: AIConfigStore
    @ObservationIgnored private let auth: AIAuthController
    @ObservationIgnored private let service: AIChatService
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var operationID: UUID?
    /// This UUID is independent of the account-linked billing operation ID.
    @ObservationIgnored private var analyticsRequestID: UUID?
    @ObservationIgnored private var analyticsClock: AnalyticsAIRequestClock?
    @ObservationIgnored private let uptime: () -> TimeInterval

    init(configStore: AIConfigStore, auth: AIAuthController, service: AIChatService = AIChatService(),
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.configStore = configStore
        self.auth = auth
        self.service = service
        self.uptime = uptime
    }

    var canSend: Bool {
        !isStreaming
            && !auth.isChangingAccount
            && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && configStore.selectedConfig != nil
    }

    func addReference(_ reference: ChatReference) {
        let quote = reference.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return }
        if pendingReferences.contains(where: { $0.quotedText == reference.quotedText }) {
            shouldFocusComposer = true
            return
        }
        pendingReferences.append(reference)
        shouldFocusComposer = true
        errorMessage = nil
    }

    func updateReference(_ id: UUID, contextBefore: String?, contextAfter: String?) {
        if let index = pendingReferences.firstIndex(where: { $0.id == id }) {
            pendingReferences[index].contextBefore = contextBefore
            pendingReferences[index].contextAfter = contextAfter
        }
        if let messageIndex = messages.lastIndex(where: {
            $0.role == .user && $0.references.contains(where: { $0.id == id })
        }), let refIndex = messages[messageIndex].references.firstIndex(where: { $0.id == id }) {
            messages[messageIndex].references[refIndex].contextBefore = contextBefore
            messages[messageIndex].references[refIndex].contextAfter = contextAfter
            persist()
        }
    }

    func removePendingReference(_ id: UUID) {
        pendingReferences.removeAll { $0.id == id }
    }

    var hasVisualAccess: Bool {
        auth.userID != nil && visualAccessAccount == auth.userID
    }

    func refreshVisualAccess() async {
        visualAccessAccount = nil
        guard let account = auth.userID, let config = configStore.selectedConfig else { return }
        do {
            let token = try await auth.accessToken()
            let available = try await service.hasVisualAccess(config: config, accessToken: token)
            guard available, !Task.isCancelled, account == auth.userID else { return }
            visualAccessAccount = account
        } catch {
            // Optional capability. Ordinary Ask AI stays available if discovery fails.
        }
    }

    func send(prompt: String? = nil, visual: Bool = false) {
        let text = (prompt ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming, !auth.isChangingAccount else { return }
        guard auth.isSignedIn else {
            if prompt != nil { stagePrompt(text) }
            auth.showingSignIn = true
            return
        }
        guard let config = configStore.selectedConfig else {
            if prompt != nil { stagePrompt(text) }
            errorMessage = AIChatError.noModel.localizedDescription
            return
        }

        let visualRequest = hasVisualAccess && (visual || text.range(
            of: #"(?i)^\s*(?:please\s+)?(?:animate\b|visuali[sz]e\b|draw\b|illustrate\b|(?:show me|make|create|generate|give me)\s+(?:(?:a|an|the|me)\s+)*(?:diagram|illustration|animation|flowchart)\b)"#,
            options: .regularExpression
        ) != nil)

        let references = pendingReferences
        errorMessage = nil
        let history = messages
        let userMessage = ChatMessage(role: .user, text: text, references: references)
        let assistant = ChatMessage(role: .assistant, text: "")
        isStreaming = true
        let context = contextProvider()
        let operation = UUID()
        operationID = operation
        streamTask = Task { [weak self] in
            guard let self else { return }
            var requestStarted = false
            do {
                let token = try await self.auth.accessToken()
                guard self.operationID == operation, !Task.isCancelled else { return }
                if prompt == nil, self.input.trimmingCharacters(in: .whitespacesAndNewlines) == text { self.input = "" }
                self.pendingReferences.removeAll { ref in references.contains { $0.id == ref.id } }
                self.messages.append(userMessage)
                self.messages.append(assistant)
                self.persist()
                let telemetryID = UUID()
                self.analyticsRequestID = telemetryID
                self.analyticsClock = AnalyticsAIRequestClock(now: self.uptime())
                self.onRequestStarted?(telemetryID)
                requestStarted = true
                let stream = self.service.stream(
                    config: config,
                    accessToken: token,
                    requestID: operation,
                    context: context,
                    history: history,
                    userText: text,
                    references: references,
                    visual: visualRequest
                )
                for try await token in stream {
                    guard self.operationID == operation, !Task.isCancelled else { return }
                    if !token.isEmpty { self.analyticsClock?.receivedContent(at: self.uptime()) }
                    if let index = self.messages.lastIndex(where: { $0.id == assistant.id }) {
                        self.messages[index].text += token
                    }
                }
                guard self.operationID == operation, !Task.isCancelled else { return }
                self.finishAnalyticsRequest(.completed)
            } catch is CancellationError {
                if self.operationID == operation { self.finishAnalyticsRequest(.cancelled) }
            } catch AIChatError.cancelled {
                if self.operationID == operation { self.finishAnalyticsRequest(.cancelled) }
            } catch {
                guard self.operationID == operation else { return }
                if requestStarted { self.finishAnalyticsRequest(.failed(error)) }
                if case AIChatError.insufficientCredits = error { self.onInsufficientCredits?() }
                if case AIChatError.authRequired = error { self.auth.showingSignIn = true }
                self.errorMessage = error.localizedDescription
                if let index = self.messages.lastIndex(where: { $0.id == assistant.id }),
                   self.messages[index].text.isEmpty {
                    self.messages.removeAll { $0.id == assistant.id || $0.id == userMessage.id }
                    // Restore an unsent question without overwriting a newer draft.
                    if prompt != nil {
                        self.stagePrompt(text)
                    } else if self.input.isEmpty {
                        self.input = text
                    }
                    for reference in references where !self.pendingReferences.contains(where: { $0.id == reference.id }) {
                        self.pendingReferences.append(reference)
                    }
                }
            }
            guard self.operationID == operation else { return }
            self.onCreditsChanged?()
            self.isStreaming = false
            self.streamTask = nil
            self.operationID = nil
            self.persist()
        }
    }

    private func stagePrompt(_ text: String) {
        let draft = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = draft.isEmpty ? text : draft + "\n" + text
    }

    func stop() {
        finishAnalyticsRequest(.cancelled)
        if isStreaming { onCreditsChanged?() }
        operationID = nil
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
        persist()
    }

    private enum AnalyticsOutcome { case completed, failed(Error), cancelled }

    private func finishAnalyticsRequest(_ outcome: AnalyticsOutcome) {
        guard let id = analyticsRequestID else { return }
        let timing = analyticsClock?.timing(at: uptime())
        // Clear before invoking observers so re-entrant Stop or a late stream
        // callback cannot emit a second terminal outcome.
        analyticsRequestID = nil
        analyticsClock = nil
        switch outcome {
        case .completed: onRequestCompleted?(id, timing)
        case .failed(let error): onRequestFailed?(id, error, timing)
        case .cancelled: onRequestCancelled?(id, timing)
        }
    }

    func newConversation() {
        stop()
        syncActiveThread()
        guard !messages.isEmpty else {
            shouldFocusComposer = true
            return
        }
        messages = []
        input = ""
        pendingReferences = []
        errorMessage = nil
        activeThreadID = nil
        persist()
        shouldFocusComposer = true
    }

    func selectThread(_ id: UUID) {
        guard id != activeThreadID else { return }
        stop()
        syncActiveThread()
        guard let thread = threads.first(where: { $0.id == id }) else { return }
        activeThreadID = thread.id
        messages = thread.messages
        input = ""
        pendingReferences = []
        errorMessage = nil
        persist()
        shouldFocusComposer = true
    }

    func deleteThread(_ id: UUID) {
        stop()
        threads.removeAll { $0.id == id }
        if activeThreadID == id {
            if let next = threads.first {
                activeThreadID = next.id
                messages = next.messages
            } else {
                activeThreadID = nil
                messages = []
            }
        }
        input = ""
        pendingReferences = []
        persist()
    }

    /// Restore a book's threads without writing back.
    func load(threads stored: [ChatThread], activeID: UUID?) {
        finishAnalyticsRequest(.cancelled)
        operationID = nil
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
        threads = stored.sorted { $0.updatedAt > $1.updatedAt }
        if let activeID, let thread = threads.first(where: { $0.id == activeID }) {
            activeThreadID = thread.id
            messages = thread.messages
        } else if let latest = threads.first {
            activeThreadID = latest.id
            messages = latest.messages
        } else {
            activeThreadID = nil
            messages = []
        }
        input = ""
        pendingReferences = []
        errorMessage = nil
        shouldFocusComposer = false
    }

    /// Refresh synced history while keeping the composer and selected thread local.
    func mergeStoredThreads(_ stored: [ChatThread]) {
        guard !isStreaming else { return }
        threads = stored.sorted { $0.updatedAt > $1.updatedAt }
        if let activeThreadID, let thread = threads.first(where: { $0.id == activeThreadID }) {
            messages = thread.messages
        } else if activeThreadID != nil {
            activeThreadID = threads.first?.id
            messages = threads.first?.messages ?? []
        }
    }

    /// Clear in-memory state without persisting — used when closing a book.
    func detach() {
        finishAnalyticsRequest(.cancelled)
        operationID = nil
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
        messages = []
        threads = []
        activeThreadID = nil
        input = ""
        pendingReferences = []
        errorMessage = nil
        shouldFocusComposer = false
    }

    private func persist() {
        syncActiveThread()
        onPersist?(threads, activeThreadID)
    }

    private func syncActiveThread() {
        if messages.isEmpty {
            if let id = activeThreadID {
                threads.removeAll { $0.id == id }
                activeThreadID = nil
            }
            sortThreads()
            return
        }

        let title = ChatThread.title(from: messages)
        let now = Date()
        if let id = activeThreadID, let index = threads.firstIndex(where: { $0.id == id }) {
            threads[index].messages = messages
            threads[index].title = threads[index].recoveredFrom == nil ? title : "Recovered version: " + title
            threads[index].updatedAt = now
        } else {
            let thread = ChatThread(title: title, messages: messages, updatedAt: now)
            threads.insert(thread, at: 0)
            activeThreadID = thread.id
        }
        sortThreads()
    }

    private func sortThreads() {
        threads.sort { $0.updatedAt > $1.updatedAt }
    }
}
