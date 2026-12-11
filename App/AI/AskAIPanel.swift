import AppKit
import EpubKit
import ReaderUI
import SwiftUI

/// Conversation surface in the shared reading workspace.
struct AskAIPanel: View {
    @Environment(AppModel.self) private var model
    @FocusState private var composerFocused: Bool
    @State private var bottomID = UUID()
    @State private var showingHistory = false
    @State private var showingPromptEditor = false
    @State private var editingPromptID: UUID?
    @State private var promptTitle = ""
    @State private var promptText = ""
    @State private var promptEditorError: String?

    private let quickPrompts: [(title: String, text: String)] = [
        ("ELI5", "Explain this in plain language in a few short sentences. Define only essential jargon."),
        ("Summary", "Summarize the main point of this passage or section in a few sentences."),
        ("Key ideas", "What are the key ideas here? Give me a short bullet list."),
        ("Critique", "What assumptions does the author make here, and what are the strongest objections?")
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            messageList
            if let error = model.chat.errorMessage, !error.isEmpty {
                errorBanner(error)
            }
            composer
        }
        .background(model.settings.theme.surface)
        .task(id: model.isShowingAskAI ? model.aiAuth.userID : nil) {
            if model.isShowingAskAI { await model.chat.refreshVisualAccess() }
        }
        .onChange(of: model.chat.shouldFocusComposer) { _, should in
            if should {
                composerFocused = true
                model.chat.shouldFocusComposer = false
            }
        }
        .onChange(of: model.chat.messages.count) { _, _ in
            bottomID = UUID()
        }
        .onAppear {
            if model.isShowingAskAI, model.chat.shouldFocusComposer {
                composerFocused = true
                model.chat.shouldFocusComposer = false
            }
        }
        .sheet(isPresented: $showingPromptEditor) {
            promptEditor
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ask AI")
                        .font(.system(size: 24, weight: .regular, design: .serif))
                        .foregroundStyle(model.settings.theme.uiForeground)
                    Text(model.chat.messages.isEmpty ? "A fresh thread" : "\(model.chat.messages.count) messages")
                        .font(.caption)
                        .foregroundStyle(model.settings.theme.muted)
                }

                Spacer(minLength: 8)

                HStack(spacing: 2) {
                    headerIcon(
                        "clock",
                        help: "Chat history",
                        disabled: model.chat.threads.isEmpty
                    ) {
                        showingHistory.toggle()
                    }
                    .popover(isPresented: $showingHistory, arrowEdge: .bottom) {
                        historyList
                    }

                    headerIcon(
                        "square.and.pencil",
                        help: "New chat",
                        disabled: model.chat.messages.isEmpty && model.chat.input.isEmpty
                    ) {
                        showingHistory = false
                        model.aiNoteTarget = nil
                        model.chat.newConversation()
                    }

                }
                .padding(3)
                .background(model.settings.theme.surface, in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(model.settings.theme.border.opacity(0.8), lineWidth: 1)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "sparkle.magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.settings.theme.accent)
                Text("Kodi AI")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                AIAccountMenu(auth: model.aiAuth).font(.caption)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36)
            .foregroundStyle(model.settings.theme.uiForeground)
            .background(model.settings.theme.surface, in: .rect(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(model.settings.theme.border, lineWidth: 1)
            }
            if AIFeatureFlags.paymentsEnabled && model.aiAuth.isSignedIn && model.aiCredits.enforced {
                HStack {
                    Text(model.aiCredits.balance.map { "\($0) credits" } ?? (model.aiCredits.error == nil ? "Ask AI" : "Credits unavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Buy credits") { model.aiCredits.showingPacks = true }.font(.caption)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .background {
            model.settings.theme.surface
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(model.settings.theme.border.opacity(0.8))
                        .frame(height: 1)
                }
        }
    }

    private func headerIcon(
        _ systemName: String,
        help: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? model.settings.theme.muted.opacity(0.4) : model.settings.theme.muted)
        .disabled(disabled)
        .help(help)
    }

    private var historyList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Chats in this book")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if model.chat.threads.isEmpty {
                Text("No previous chats")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            } else {
                List {
                    ForEach(model.chat.threads) { thread in
                        Button {
                            model.chat.selectThread(thread.id)
                            showingHistory = false
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(thread.title)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                if thread.id == model.chat.activeThreadID {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                model.chat.deleteThread(thread.id)
                            }
                        }
                    }
                    .onDelete { indexSet in
                        for index in indexSet {
                            model.chat.deleteThread(model.chat.threads[index].id)
                        }
                    }
                }
                .frame(minWidth: 260, minHeight: 220)
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 260, minHeight: 120)
    }

    // MARK: - Messages

    private var messageList: some View {
        Group {
            if model.chat.messages.isEmpty {
                VStack(alignment: .leading, spacing: 20) {
                    Spacer(minLength: 8)
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "quote.bubble.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(model.settings.theme.accent)
                        Text("What caught your attention?")
                            .font(.system(size: 27, weight: .regular, design: .serif))
                            .foregroundStyle(model.settings.theme.uiForeground)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Bring a passage here, or ask from where you are.")
                            .font(.system(size: 15))
                            .foregroundStyle(model.settings.theme.muted)
                            .lineSpacing(3)
                    }

                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 26)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            ForEach(model.chat.messages) { message in
                                messageBubble(message)
                                    .id(message.id)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id(bottomID)
                        }
                        .padding(20)
                    }
                    .onChange(of: model.chat.messages.last?.text) { _, _ in
                        proxy.scrollTo(bottomID, anchor: .bottom)
                    }
                    .onChange(of: bottomID) { _, id in
                        proxy.scrollTo(id, anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func messageBubble(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !message.references.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(message.references) { reference in
                        referenceChip(reference, removable: false)
                    }
                }
            }

            if message.role == .assistant {
                Label("KODI AI", systemImage: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.settings.theme.accent)
                if message.text.isEmpty, model.chat.isStreaming {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    SelectableAIAnswer(
                        markdown: message.text,
                        isStreaming: model.chat.isStreaming && message.id == model.chat.messages.last?.id
                    )
                }
            } else {
                Text(message.text)
                    .font(.system(size: 16))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: 260, alignment: .leading)
                    .padding(12)
                    .background(model.settings.theme.surface, in: .rect(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(model.settings.theme.border.opacity(0.7), lineWidth: 1)
                    }
            }
        }
        .padding(.leading, message.role == .assistant ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: message.role == .assistant ? .leading : .trailing)
        .overlay(alignment: .leading) {
            if message.role == .assistant {
                Rectangle().fill(model.settings.theme.accent.opacity(0.45)).frame(width: 2)
            }
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                model.chat.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            promptBadges

            if !model.chat.pendingReferences.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.chat.pendingReferences) { reference in
                        referenceChip(reference, removable: true)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask about this book…", text: inputBinding, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .lineLimit(1...8)
                    .focused($composerFocused)
                    .onSubmit {
                        model.chat.send()
                    }

                if model.chat.isStreaming {
                    Button {
                        model.chat.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.settings.theme.accent)
                    .help("Stop")
                } else {
                    Button {
                        model.chat.send()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(model.settings.theme.surface)
                            .frame(width: 26, height: 26)
                            .background(
                                Circle()
                                    .fill(model.chat.canSend ? model.settings.theme.accent : model.settings.theme.muted.opacity(0.35))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.chat.canSend)
                    .help("Send")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(model.settings.theme.surface, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(composerFocused ? model.settings.theme.accent : model.settings.theme.border, lineWidth: 1)
            }
        }
        .padding(14)
        .background {
            model.settings.theme.surface
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(model.settings.theme.border.opacity(0.8))
                        .frame(height: 1)
                }
        }
    }

    private var promptBadges: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if model.chat.hasVisualAccess {
                        promptBadge("Visualize", systemImage: "point.3.connected.trianglepath.dotted") {
                            if model.chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                model.chat.send(prompt: "Visualize the current passage or the last idea we discussed.", visual: true)
                            } else {
                                model.chat.send(visual: true)
                            }
                        }
                        .help("Create a diagram or animation with Claude")
                    }
                    ForEach(quickPrompts, id: \.title) { prompt in
                        promptBadge(prompt.title, systemImage: nil) {
                            model.chat.send(prompt: prompt.text)
                        }
                    }
                    ForEach(model.savedPrompts.prompts) { prompt in
                        promptBadge(prompt.title, systemImage: "bookmark.fill") {
                            model.chat.send(prompt: prompt.text)
                        }
                        .contextMenu {
                            Button("Edit saved prompt") { editPrompt(prompt) }
                            Button("Delete saved prompt", role: .destructive) {
                                model.savedPrompts.delete(prompt.id)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            promptBadge("Save", systemImage: "plus") {
                newPrompt()
            }
            .help("Save a prompt for use in any book")
        }
    }

    private func promptBadge(
        _ title: String,
        systemImage: String?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10))
                }
                Text(title.count > 24 ? String(title.prefix(24)) + "…" : title)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(model.settings.theme.uiForeground)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(model.settings.theme.surface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(model.settings.theme.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private func newPrompt() {
        editingPromptID = nil
        promptTitle = ""
        promptText = model.chat.input
        promptEditorError = nil
        showingPromptEditor = true
    }

    private func editPrompt(_ prompt: SavedPrompt) {
        editingPromptID = prompt.id
        promptTitle = prompt.title
        promptText = prompt.text
        promptEditorError = nil
        showingPromptEditor = true
    }

    private var promptEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editingPromptID == nil ? "Save prompt" : "Edit saved prompt")
                .font(.headline)
            Text("Saved prompts appear in Ask AI for every book.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Badge name", text: $promptTitle)
            TextEditor(text: $promptText)
                .font(.body)
                .frame(minHeight: 120)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(model.settings.theme.border, lineWidth: 1)
                }
            if let promptEditorError {
                Text(promptEditorError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { showingPromptEditor = false }
                Button("Save") {
                    if model.savedPrompts.save(id: editingPromptID, title: promptTitle, text: promptText) {
                        showingPromptEditor = false
                    } else {
                        promptEditorError = "Add a name and prompt, and use a unique name."
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(promptTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var inputBinding: Binding<String> {
        Binding(
            get: { model.chat.input },
            set: { model.chat.input = $0 }
        )
    }

    private func referenceChip(_ reference: ChatReference, removable: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 8) {
                if let chapter = reference.chapterTitle, !chapter.isEmpty {
                    Text(chapter)
                        .font(.caption2)
                        .foregroundStyle(model.settings.theme.muted)
                        .lineLimit(1)
                }
                Text(reference.preview)
                    .font(.system(size: 17, design: .serif))
                    .foregroundStyle(model.settings.theme.uiForeground)
                    .lineSpacing(5)
                    .lineLimit(removable ? 3 : 5)
                if reference.hasSurroundingContext {
                    Text("with nearby paragraphs")
                        .font(.caption2)
                        .foregroundStyle(model.settings.theme.muted)
                }
            }
            Spacer(minLength: 0)
            if removable {
                Button {
                    model.chat.removePendingReference(reference.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Remove reference")
            }
        }
        .padding(.leading, 12)
        .padding(.vertical, 4)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.yellow.opacity(0.65)).frame(width: 3)
        }
    }
}

/// A single AI answer with one contextual action: select text, then add that
/// selection to the note that opened Ask AI.
private struct SelectableAIAnswer: View {
    let markdown: String
    let isStreaming: Bool

    @Environment(AppModel.self) private var model
    @State private var selection: String?
    @State private var selectionRect: CGRect?
    @State private var actionSize = CGSize(width: 110, height: 28)
    @State private var clearSelectionToken = 0
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var addedConfirmation = false
    @State private var confirmationGeneration = 0

    var body: some View {
        let reply = AIVisualReply(markdown, isStreaming: isStreaming)
        VStack(alignment: .leading, spacing: 12) {
            if !reply.prose.isEmpty { selectableProse(reply.prose) }
            if let visual = reply.visual {
                AIVisualCard(visual: visual, theme: model.settings.theme)
                    .id(visual)
            } else if reply.isPreparing {
                ProgressView("Preparing visual…").controlSize(.small)
            } else if reply.isUnavailable {
                Text("The visual couldn’t be displayed.")
                    .font(.caption)
                    .foregroundStyle(model.settings.theme.muted)
            }
        }
    }

    private func selectableProse(_ prose: String) -> some View {
        SelectableAIText(
            markdown: prose,
            theme: model.settings.theme,
            clearSelectionToken: clearSelectionToken,
            onSelectionChange: { selected, rect in
                selection = selected
                if let rect { selectionRect = rect }
                saveError = nil
                if selected != nil {
                    addedConfirmation = false
                }
            }
        )
        .overlay(alignment: .topLeading) {
            GeometryReader { answerGeometry in
                if let selectionRect {
                    Group {
                        if let selection, canAddToNote {
                            VStack(alignment: .trailing, spacing: 4) {
                                Button {
                                    addToNote(selection)
                                } label: {
                                    if isSaving {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Label("Add to note", systemImage: "note.text.badge.plus")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isSaving)

                                if let saveError {
                                    Text(saveError)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(.regularMaterial, in: .rect(cornerRadius: 6))
                                }
                            }
                            .padding(4)
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                        } else if addedConfirmation {
                            Label("Added to note", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: .rect(cornerRadius: 7))
                                .padding(4)
                                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                        }
                    }
                    .fixedSize()
                    .background {
                        GeometryReader { actionGeometry in
                            Color.clear
                                .onAppear { actionSize = actionGeometry.size }
                                .onChange(of: actionGeometry.size) { _, size in actionSize = size }
                        }
                    }
                    .offset(
                        x: min(
                            max(4, selectionRect.midX - actionSize.width / 2),
                            max(4, answerGeometry.size.width - actionSize.width - 4)
                        ),
                        y: selectionRect.minY >= actionSize.height + 5
                            ? selectionRect.minY - actionSize.height - 5
                            : selectionRect.maxY + 5
                    )
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: canAddToNote)
        .animation(.easeOut(duration: 0.12), value: addedConfirmation)
    }

    private var canAddToNote: Bool {
        switch model.aiNoteTarget {
        case .annotation(let id):
            return model.annotation(with: id) != nil
        case .selection:
            return true
        case nil:
            return false
        }
    }

    private func addToNote(_ selection: String) {
        guard let target = model.aiNoteTarget else { return }
        isSaving = true
        saveError = nil
        switch target {
        case .annotation(let id):
            model.appendKodiExcerpt(selection, to: id) { result in
                finishSaving(result.map { id })
            }
        case .selection(let bookSelection, let chapterTitle):
            model.createKodiNote(
                from: selection,
                for: bookSelection,
                chapterTitle: chapterTitle,
                completion: finishSaving
            )
        }
    }

    private func finishSaving(_ result: Result<UUID, Error>) {
        isSaving = false
        switch result {
        case .success:
            self.selection = nil
            clearSelectionToken += 1
            showAddedConfirmation()
        case .failure(let error):
            saveError = error.localizedDescription
        }
    }

    private func showAddedConfirmation() {
        confirmationGeneration += 1
        let generation = confirmationGeneration
        addedConfirmation = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if generation == confirmationGeneration {
                addedConfirmation = false
            }
        }
    }
}

/// AppKit supplies the selected range that SwiftUI's Text selection API does
/// not expose. The view remains read-only and sizes itself to its answer.
private struct SelectableAIText: NSViewRepresentable {
    let markdown: String
    let theme: ReaderTheme
    let clearSelectionToken: Int
    let onSelectionChange: (String?, CGRect?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView()
        // Use TextKit 1 from the start so AppKit lays out NSTextTable blocks.
        _ = textView.layoutManager
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: textView.bounds.width,
            height: .greatestFiniteMagnitude
        )
        textView.setAccessibilityLabel("AI answer")

        context.coordinator.textView = textView
        context.coordinator.update(markdown: markdown, theme: theme)
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(markdown: markdown, theme: theme)
        if context.coordinator.lastClearSelectionToken != clearSelectionToken {
            context.coordinator.lastClearSelectionToken = clearSelectionToken
            context.coordinator.textView?.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSTextView,
        context: Context
    ) -> CGSize? {
        let width = max(1, proposal.width ?? nsView.bounds.width)
        nsView.frame.size.width = width
        nsView.textContainer?.containerSize = NSSize(
            width: width,
            height: .greatestFiniteMagnitude
        )
        guard let layoutManager = nsView.layoutManager,
              let textContainer = nsView.textContainer
        else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let height = ceil(layoutManager.usedRect(for: textContainer).height)
        nsView.frame.size.height = max(18, height)
        return CGSize(width: width, height: max(18, height))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SelectableAIText
        weak var textView: NSTextView?
        var renderedMarkdown: String?
        var renderedTheme: ReaderTheme?
        var lastClearSelectionToken: Int

        init(_ parent: SelectableAIText) {
            self.parent = parent
            lastClearSelectionToken = parent.clearSelectionToken
        }

        func update(markdown: String, theme: ReaderTheme) {
            guard renderedMarkdown != markdown || renderedTheme != theme,
                  let textView
            else { return }
            renderedMarkdown = markdown
            renderedTheme = theme
            textView.textStorage?.setAttributedString(AIAnswerMarkdown.render(markdown, theme: theme))
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            let range = textView.selectedRange()
            let selected: String?
            var selectionRect: CGRect?
            if range.length > 0 {
                let value = (textView.string as NSString).substring(with: range)
                    .replacingOccurrences(of: "\u{2028}", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                selected = value.isEmpty ? nil : value
                if selected != nil,
                   let layoutManager = textView.layoutManager,
                   let textContainer = textView.textContainer {
                    layoutManager.ensureLayout(for: textContainer)
                    let glyphs = layoutManager.glyphRange(
                        forCharacterRange: range,
                        actualCharacterRange: nil
                    )
                    if glyphs.length > 0 {
                        var lineGlyphs = NSRange()
                        layoutManager.lineFragmentUsedRect(
                            forGlyphAt: glyphs.location,
                            effectiveRange: &lineGlyphs
                        )
                        let firstLine = NSIntersectionRange(glyphs, lineGlyphs)
                        let rect = layoutManager.boundingRect(forGlyphRange: firstLine, in: textContainer)
                        let origin = textView.textContainerOrigin
                        selectionRect = rect.offsetBy(dx: origin.x, dy: origin.y)
                    }
                }
            } else {
                selected = nil
            }
            DispatchQueue.main.async { [parent] in
                parent.onSelectionChange(selected, selectionRect)
            }
        }

    }
}

/// Read-only Markdown for AI answers. Keep the output in a single native text
/// view so selection can span paragraphs, lists, tables, and diagrams.
enum AIAnswerMarkdown {
    static func render(_ markdown: String, theme: ReaderTheme) -> NSAttributedString {
        let ink = NSColor(theme.uiForeground)
        let accent = NSColor(theme.accent)
        let bodyFont = NSFont.systemFont(ofSize: 15)
        let base: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: ink]
        guard let parsed = try? AttributedString(markdown: markdown) else {
            return NSAttributedString(string: markdown, attributes: base)
        }

        let output = NSMutableAttributedString()
        var previousBlock: Int?
        var previousItem: Int?
        var tables: [Int: NSTextTable] = [:]
        var paragraph = NSMutableParagraphStyle()

        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first
            let intent = run.inlinePresentationIntent ?? []
            let isNewBlock = output.length == 0 || previousBlock != block?.identity
            var attributes = base
            var font = bodyFont
            var text = String(parsed[run.range].characters)
            var marker = ""
            let isQuote = components.contains { if case .blockQuote = $0.kind { return true }; return false }
            let table = components.first { if case .table = $0.kind { return true }; return false }
            let isTableHeader = components.contains { if case .tableHeaderRow = $0.kind { return true }; return false }

            if isNewBlock {
                if output.length > 0 {
                    output.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph, .font: bodyFont]))
                }
                paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 3
                paragraph.paragraphSpacing = 8

                if let itemIndex = components.firstIndex(where: {
                    if case .listItem = $0.kind { return true }; return false
                }), case let .listItem(number) = components[itemIndex].kind {
                    let item = components[itemIndex]
                    let depth = components.filter { if case .listItem = $0.kind { return true }; return false }.count
                    let inset = CGFloat(depth - 1) * 16 + (isQuote ? 12 : 0)
                    paragraph.firstLineHeadIndent = inset
                    paragraph.headIndent = inset + 27
                    paragraph.tabStops = [NSTextTab(textAlignment: .left, location: inset + 27)]
                    paragraph.paragraphSpacing = 3
                    if previousItem != item.identity {
                        if case .orderedList? = components.dropFirst(itemIndex + 1).first?.kind {
                            marker = "\(number).\t"
                        } else {
                            marker = "•\t"
                        }
                    } else {
                        paragraph.firstLineHeadIndent = paragraph.headIndent
                    }
                    previousItem = item.identity
                } else if isQuote {
                    paragraph.firstLineHeadIndent = 12
                    paragraph.headIndent = 12
                }

                if case let .tableCell(column)? = block?.kind,
                   let table, case let .table(columns) = table.kind {
                    let grid = tables[table.identity] ?? NSTextTable()
                    grid.numberOfColumns = columns.count
                    grid.collapsesBorders = true
                    tables[table.identity] = grid
                    let row = components.compactMap { component -> Int? in
                        if case let .tableRow(index) = component.kind { return index }
                        return nil
                    }.first ?? 0
                    let cell = NSTextTableBlock(table: grid, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
                    cell.setWidth(6, type: .absoluteValueType, for: .padding)
                    cell.setWidth(1, type: .absoluteValueType, for: .border)
                    cell.setBorderColor(ink.withAlphaComponent(0.14))
                    cell.backgroundColor = accent.withAlphaComponent(isTableHeader ? 0.12 : 0.03)
                    paragraph.textBlocks = [cell]
                    paragraph.paragraphSpacing = 0
                    if columns.indices.contains(column) {
                        switch columns[column].alignment {
                        case .left: paragraph.alignment = .left
                        case .center: paragraph.alignment = .center
                        case .right: paragraph.alignment = .right
                        @unknown default: break
                        }
                    }
                } else if case .codeBlock? = block?.kind {
                    let panel = NSTextTable()
                    panel.numberOfColumns = 1
                    let cell = NSTextTableBlock(table: panel, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
                    cell.setWidth(9, type: .absoluteValueType, for: .padding)
                    cell.setWidth(5, type: .absoluteValueType, for: .margin, edge: .maxY)
                    cell.backgroundColor = accent.withAlphaComponent(0.09)
                    paragraph.textBlocks = [cell]
                    paragraph.lineSpacing = 2
                }
            }

            switch block?.kind {
            case let .header(level):
                font = .systemFont(ofSize: level == 1 ? 20 : level == 2 ? 18 : 15, weight: .semibold)
            case .codeBlock:
                font = .monospacedSystemFont(ofSize: 13, weight: .regular)
                if text.hasSuffix("\n") { text.removeLast() }
                // Keep the entire fence in one cell, with its original line breaks.
                text = text.replacingOccurrences(of: "\n", with: "\u{2028}")
            case .thematicBreak:
                attributes[.foregroundColor] = accent.withAlphaComponent(0.60)
            default:
                if isTableHeader { font = .systemFont(ofSize: 15, weight: .semibold) }
            }

            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: 13, weight: .medium)
                attributes[.backgroundColor] = accent.withAlphaComponent(0.10)
            }
            if intent.contains(.stronglyEmphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            if intent.contains(.emphasized) || isQuote {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link ?? run.imageURL, let scheme = link.scheme?.lowercased(),
               ["https", "http", "mailto"].contains(scheme) {
                attributes[.link] = link
            }
            if intent.contains(.lineBreak) { text = "\n" }

            attributes[.font] = font
            attributes[.paragraphStyle] = paragraph
            if !marker.isEmpty {
                output.append(NSAttributedString(string: marker, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: accent,
                    .paragraphStyle: paragraph,
                ]))
            }
            output.append(NSAttributedString(string: text, attributes: attributes))
            previousBlock = block?.identity
        }
        return output
    }
}

/// The model supplies content. Kodi owns layout, interaction, and playback.
private struct AIVisual: Decodable, Hashable {
    enum Kind: String, Decodable { case relationship, sequence }

    struct Item: Decodable, Hashable {
        let label: String
        let caption: String
        let transfer: Transfer?
        let states: [String]?
    }

    struct Transfer: Decodable, Hashable {
        let from: String
        let to: String
        let label: String

        var isValid: Bool {
            AIVisual.isLabel(from, limit: 32)
                && AIVisual.isLabel(to, limit: 32)
                && AIVisual.isLabel(label, limit: 48)
                && from != to
        }
    }

    let kind: Kind
    let title: String
    let hub: String?
    let items: [Item]
    let actors: [String]?

    var sceneActors: [String]? {
        guard kind == .sequence, let actors, (2...4).contains(actors.count),
              Set(actors).count == actors.count,
              actors.allSatisfy({ Self.isLabel($0, limit: 24) }),
              items.allSatisfy({ item in
                  item.states?.count == actors.count
                  && item.states?.allSatisfy { Self.isLabel($0, limit: 32) } == true
              })
        else { return nil }
        return actors
    }

    var isValid: Bool {
        let maximumItems = kind == .relationship ? 4 : 5
        return (2...maximumItems).contains(items.count)
            && Self.isLabel(title, limit: 80)
            && (kind == .sequence || hub.map { Self.isLabel($0, limit: 48) } == true)
            && items.allSatisfy { Self.isLabel($0.label, limit: 48) && Self.isLabel($0.caption, limit: 180) }
    }

    private static func isLabel(_ text: String, limit: Int) -> Bool {
        text.count <= limit && !text.trimmingCharacters(in: .whitespaces).isEmpty
            && !text.contains(where: \.isNewline)
    }
}

private struct AIVisualReply {
    let prose: String
    let visual: AIVisual?
    let isPreparing: Bool
    let isUnavailable: Bool

    init(_ markdown: String, isStreaming: Bool) {
        // Foundation recognizes fences only at valid Markdown block boundaries.
        // Reuse its parser so an example containing a nested fence stays code.
        guard markdown.contains("kodi-visual"),
              let parsed = try? AttributedString(markdown: markdown, options: .init(appliesSourcePositionAttributes: true)),
              let block = parsed.runs.first(where: {
                  if case .codeBlock(languageHint: "kodi-visual")? = $0.presentationIntent?.components.first?.kind { return true }
                  return false
              }),
              let source = block.markdownSourcePosition,
              let range = Range(source, in: markdown)
        else {
            prose = markdown
            visual = nil
            isPreparing = false
            isUnavailable = false
            return
        }

        var reply = markdown
        reply.removeSubrange(range)
        prose = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = String(parsed[block.range].characters)
        let decoded = payload.utf8.count <= 4096 ? try? JSONDecoder().decode(AIVisual.self, from: Data(payload.utf8)) : nil
        visual = decoded.flatMap { $0.isValid ? $0 : nil }
        isPreparing = visual == nil && isStreaming
        isUnavailable = visual == nil && !isStreaming
    }
}

private struct AIVisualCard: View {
    let visual: AIVisual
    let theme: ReaderTheme

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = 0
    @State private var playing = false
    @State private var transferRun = 0
    @State private var transferProgress: CGFloat = 0
    @Namespace private var flowPath

    private var lastStep: Int { visual.items.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(visual.title)
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            if visual.kind == .relationship, let hub = visual.hub {
                relationship(hub)
            } else {
                sequence
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.accent.opacity(0.04), in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(theme.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .task(id: playing) {
            guard playing else { return }
            while step < lastStep {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !Task.isCancelled else { return }
                move(to: step + 1)
            }
            playing = false
        }
        .onDisappear { playing = false }
    }

    private func relationship(_ hub: String) -> some View {
        VStack(spacing: 0) {
            Text(hub)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.accent.opacity(0.14), in: .rect(cornerRadius: 7))

            GeometryReader { geometry in
                let count = CGFloat(visual.items.count)
                let width = geometry.size.width
                let inset = width / (2 * count)
                Path { path in
                    path.move(to: CGPoint(x: width / 2, y: 0))
                    path.addLine(to: CGPoint(x: width / 2, y: 10))
                    path.move(to: CGPoint(x: inset, y: 10))
                    path.addLine(to: CGPoint(x: width - inset, y: 10))
                    for index in visual.items.indices {
                        let x = inset * CGFloat(2 * index + 1)
                        path.move(to: CGPoint(x: x, y: 10))
                        path.addLine(to: CGPoint(x: x, y: 20))
                    }
                }
                .stroke(theme.accent.opacity(0.62), lineWidth: 1.5)
            }
            .frame(height: 20)
            .accessibilityHidden(true)

            HStack(alignment: .top, spacing: 0) {
                ForEach(visual.items.indices, id: \.self) { index in
                    let item = visual.items[index]
                    VStack(spacing: 5) {
                        Text(item.label)
                            .font(.caption.weight(.semibold))
                            .padding(6)
                            .frame(maxWidth: .infinity)
                            .background(theme.surface, in: .rect(cornerRadius: 6))
                        Text(item.caption)
                            .font(.caption)
                            .foregroundStyle(theme.muted)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 3)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .multilineTextAlignment(.center)
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Relationships to \(hub)")
    }

    private var sequence: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let actors = visual.sceneActors, let states = visual.items[step].states {
                scene(actors: actors, states: states)
                HStack(spacing: 6) {
                    ForEach(visual.items.indices, id: \.self) { index in
                        Button {
                            playing = false
                            move(to: index)
                        } label: {
                            Text("\(index + 1)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .frame(minWidth: 20)
                        }
                        .buttonStyle(.bordered)
                        .tint(index == step ? theme.accent : theme.muted)
                        .accessibilityLabel("Step \(index + 1), \(visual.items[index].label)")
                        .accessibilityAddTraits(index == step ? .isSelected : [])
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(visual.items.indices, id: \.self) { index in
                        flowStop(index)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                if visual.sceneActors != nil {
                    Text(visual.items[step].label).font(.callout.weight(.semibold))
                } else if let transfer = visual.items[step].transfer, transfer.isValid {
                    transferView(transfer)
                }
                Text(visual.items[step].caption)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(theme.surface, in: .rect(cornerRadius: 8))

            HStack(spacing: 10) {
                Button { playing = false; move(to: step - 1) } label: {
                    Label("Previous step", systemImage: "chevron.left")
                }
                .disabled(step == 0)

                Button {
                    if !playing {
                        if step == lastStep { move(to: 0) }
                        else { transferRun += 1 }
                    }
                    playing.toggle()
                } label: {
                    if playing { Label("Pause", systemImage: "pause.fill") }
                    else if step == lastStep { Label("Replay", systemImage: "arrow.counterclockwise") }
                    else { Label("Play", systemImage: "play.fill") }
                }

                Button { playing = false; move(to: step + 1) } label: {
                    Label("Next step", systemImage: "chevron.right")
                }
                .disabled(step == lastStep)

                Spacer(minLength: 0)
                Text("\(step + 1) / \(visual.items.count)")
                    .monospacedDigit()
                    .accessibilityLabel("Step \(step + 1) of \(visual.items.count)")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .foregroundStyle(theme.accent)
            .font(.caption)
        }
    }

    private func scene(actors: [String], states: [String]) -> some View {
        let transfer = visual.items[step].transfer
        let from = transfer.flatMap { actors.firstIndex(of: $0.from) }
        let to = transfer.flatMap { actors.firstIndex(of: $0.to) }
        return VStack(spacing: 8) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let height = geometry.size.height
                let positions = [
                    CGPoint(x: width * 0.25, y: height * (actors.count == 2 ? 0.5 : 0.25)),
                    CGPoint(x: width * 0.75, y: height * (actors.count == 2 ? 0.5 : 0.25)),
                    CGPoint(x: width * (actors.count == 3 ? 0.5 : 0.25), y: height * 0.75),
                    CGPoint(x: width * 0.75, y: height * 0.75),
                ]
                let links = Array(Set(visual.items.compactMap { item -> [Int]? in
                    guard let transfer = item.transfer,
                          let source = actors.firstIndex(of: transfer.from),
                          let target = actors.firstIndex(of: transfer.to), source != target
                    else { return nil }
                    return [source, target].sorted()
                })).sorted { $0.lexicographicallyPrecedes($1) }

                ZStack(alignment: .topLeading) {
                    Path { path in
                        for link in links {
                            path.move(to: positions[link[0]])
                            path.addLine(to: positions[link[1]])
                        }
                    }
                    .stroke(theme.muted.opacity(0.38), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .accessibilityHidden(true)

                    if let from, let to, from != to {
                        let begin = positions[from]
                        let end = positions[to]
                        // Keep the packet visible between the node cards.
                        let inset = min(0.36, 56 / max(1, hypot(end.x - begin.x, end.y - begin.y)))
                        let progress = inset + (1 - 2 * inset) * transferProgress
                        Path { path in
                            path.move(to: begin)
                            path.addLine(to: end)
                        }
                        .stroke(theme.accent, lineWidth: 2.5)
                        .accessibilityHidden(true)

                        Circle()
                            .fill(theme.accent)
                            .strokeBorder(theme.surface, lineWidth: 2)
                            .frame(width: 13, height: 13)
                            .position(x: begin.x + (end.x - begin.x) * progress,
                                      y: begin.y + (end.y - begin.y) * progress)
                            .accessibilityHidden(true)
                    }

                    ForEach(actors.indices, id: \.self) { index in
                        let active = index == from || index == to
                        VStack(spacing: 3) {
                            Text(actors[index])
                                .font(.caption.weight(.semibold))
                            Text(states[index])
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(active ? theme.accent : theme.muted)
                                .contentTransition(.opacity)
                        }
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(width: width * 0.37, height: 58)
                        .background(theme.surface, in: .rect(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(active ? theme.accent : theme.border, lineWidth: active ? 1.5 : 1)
                        }
                        .position(positions[index])
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(height: actors.count == 2 ? 98 : 186)

            if let transfer, from != nil, to != nil {
                Label(transfer.label, systemImage: "arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.accent)
                    .accessibilityLabel("\(transfer.label) moves from \(transfer.from) to \(transfer.to)")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(theme.surface.opacity(0.72), in: .rect(cornerRadius: 10))
        .task(id: transferRun) { await animateTransfer() }
    }

    private func flowStop(_ index: Int) -> some View {
        Button {
            playing = false
            move(to: index)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    VStack(spacing: 0) {
                        Rectangle().fill(index == 0 ? Color.clear : trackColor(completed: index <= step))
                        Rectangle().fill(index == lastStep ? Color.clear : trackColor(completed: index < step))
                    }
                    .frame(width: 2)

                    Circle()
                        .fill(theme.surface)
                        .strokeBorder(trackColor(completed: index <= step), lineWidth: 1.5)
                        .frame(width: 20, height: 20)

                    if index == step {
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 20, height: 20)
                            .matchedGeometryEffect(id: "Current step", in: flowPath)
                    }

                    Text("\(index + 1)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(index == step ? theme.surface : theme.uiForeground)
                }
                .frame(width: 24)
                .accessibilityHidden(true)

                Text(visual.items[index].label)
                    .font(.subheadline.weight(index == step ? .semibold : .regular))
                    .foregroundStyle(index == step ? theme.uiForeground : theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .background(theme.accent.opacity(index == step ? 0.10 : 0), in: .rect(cornerRadius: 6))
            }
            .frame(minHeight: 34)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Step \(index + 1), \(visual.items[index].label)")
        .accessibilityAddTraits(index == step ? .isSelected : [])
    }

    private func trackColor(completed: Bool) -> Color {
        completed ? theme.accent : theme.border
    }

    private func transferView(_ transfer: AIVisual.Transfer) -> some View {
        VStack(spacing: 4) {
            Text(transfer.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.accent)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .background(alignment: .leading) {
                            Rectangle().frame(height: 1).padding(.trailing, 6)
                        }
                        .foregroundStyle(theme.accent.opacity(0.55))

                    Circle()
                        .fill(theme.accent)
                        .frame(width: 8, height: 8)
                        .offset(x: max(0, geometry.size.width - 12) * transferProgress)
                }
            }
            .frame(height: 14)

            HStack(alignment: .top, spacing: 14) {
                Text(transfer.from).frame(maxWidth: .infinity, alignment: .leading)
                Text(transfer.to).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.caption.weight(.medium))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(transfer.label) moves from \(transfer.from) to \(transfer.to)")
        .task(id: transferRun) { await animateTransfer() }
    }

    private func animateTransfer() async {
        transferProgress = 0
        guard transferRun > 0, !Task.isCancelled else { return }
        if !reduceMotion {
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard !Task.isCancelled else { return }
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.65)) {
            transferProgress = 1
        }
    }

    private func move(to index: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) {
            step = min(lastStep, max(0, index))
        }
        transferRun += 1
    }
}
