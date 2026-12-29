import AppKit
import EpubKit
import FluidAudio
import ReaderUI
import SwiftUI

/// The reading surface: page content, chrome over the page, and the notes inspector.
struct ReaderScreen: View {
    let book: ReaderDocument
    let reader: ReaderController

    @Environment(AppModel.self) private var model
    @State private var isShowingTypography = false
    @State private var isShowingReadAloud = false
    @State private var narration = ReadAloudController()
    @State private var speechChapter: ReaderNarrationChapter?
    @State private var lastLocalResume: ListeningResume?
    @State private var listeningChapter = 0
    @State private var listeningChapterTitle = ""
    @AppStorage("listening.follow") private var followSpokenText = true
    @AppStorage("listening.voice") private var listeningVoice = "af_heart"
    @AppStorage("listening.rate") private var listeningRate = 1.0
    @State private var listeningTitles: [String] = []
    @State private var requestedSource = ListeningSource.visible
    @State private var narrationCover: NSImage?
    @State private var editingAnnotation: Annotation?
    @State private var noteEditorRequestID: UUID?
    @State private var activeHighlight: ActiveHighlight?
    @State private var activeReminder: ActiveReminder?
    @State private var reminderDraft: ReminderCaptureDraft?
    @State private var reminderDraftTitle = ""
    @State private var reminderDraftError: String?
    @State private var capturedReminder: ResearchReminder?
    @State private var capturedReminderBookID: String?
    @State private var reminderTitle = ""
    @State private var isEditingReminder = false
    @State private var isAddingPageReminder = false
    @State private var pageReminderLocator: Locator?
    @State private var pageReminderChapter: String?
    /// True when the note editor should focus its text field on opening.
    @State private var noteEditorAutofocus = false
    /// True when the inspector was opened only to host the sidebar editor.
    @State private var inspectorOpenedForEditor = false
    @State private var isDrawingExpanded = false
    @State private var windowWidth: CGFloat = 0
    @AppStorage("reader.workspaceWidth") private var preferredWorkspaceWidth: Double = 340
    @AppStorage("reader.expandedWorkspaceWidth") private var preferredExpandedWorkspaceWidth: Double = 0
    @State private var isResizeHandleHovered = false
    @State private var dragStartWidth: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        readerWithNotes
            .alert("Edit reminder", isPresented: $isEditingReminder) {
                TextField("Topic to research", text: $reminderTitle)
                Button("Save") { saveCapturedReminderTitle() }
                Button("Cancel", role: .cancel) { }
            }
            .alert("Add reminder for this page", isPresented: $isAddingPageReminder) {
                TextField("What would you like to research?", text: $reminderTitle)
                Button("Add reminder") {
                    guard let locator = pageReminderLocator else { return }
                    captureReminder(title: reminderTitle, source: .page, locator: locator,
                                    quote: locator.text ?? "", chapter: pageReminderChapter)
                }
                .disabled(reminderTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Save a topic and return to this page when you’re ready.")
            }
            .onChange(of: model.isShowingAskAI) { _, _ in
                // Backup if a caller toggled visibility without pinning first.
                reader.pinRestoreCurrentPositionOnce()
            }
            .onChange(of: reader.selection) { _, selection in
                if selection != nil { activeHighlight = nil; activeReminder = nil }
            }
            .onChange(of: reader.page) { _, _ in dismissPassagePopovers() }
            .onChange(of: reader.spineIndex) { _, _ in dismissPassagePopovers() }
            .onChange(of: model.record?.reminders) { _, reminders in
                if let activeReminder, reminders?.contains(where: { $0.id == activeReminder.id && !$0.isCompleted }) != true {
                    self.activeReminder = nil
                }
            }
            .task(id: "\(capturedReminder?.id.uuidString ?? "")-\(isEditingReminder)") {
                guard let id = capturedReminder?.id, !isEditingReminder else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                if capturedReminder?.id == id { capturedReminder = nil }
            }
            .onChange(of: model.isShowingAnnotations) { _, showing in
                if !showing { noteEditorRequestID = nil }
                reader.pinRestoreCurrentPositionOnce()
                if !showing, model.workspace == .closed, model.settings.noteEditorPlacement == .sidebar {
                    editingAnnotation = nil
                    model.aiNoteTarget = nil
                    inspectorOpenedForEditor = false
                    isDrawingExpanded = false
                    reader.pinRestore(to: nil)
                }
            }
            .onChange(of: windowWidth) { _, _ in reader.pinRestoreCurrentPositionOnce() }
            .onDisappear {
                noteEditorRequestID = nil
                reader.onReminderActivated = nil
                reader.onReferenceNavigationWillBegin = nil
                narration.stop()
                narration.onPassageChanged = nil
                narration.onProgress = nil
                narration.onCheckpoint = nil
                narration.onFinished = nil
                narration.loadNextChapter = nil
                if model.narration === narration { model.narration = nil }
                reader.cancelReadingMarkerPlacement()
                model.isNoteEditorOpen = false
                model.aiNoteTarget = nil
            }
            .background {
                WindowWidthReader { windowWidth = $0 }
            }
    }

    private var readerWithNotes: some View {
        readerWithPlayback
            .sheet(item: sheetAnnotation) { annotation in
                // Re-read from the model so color/status updates while the sheet is open.
                NoteSheet(
                    annotation: model.annotation(with: annotation.id) ?? annotation,
                    autofocus: noteEditorAutofocus,
                    isDark: model.settings.theme.isDark,
                    onSave: { note, reconcile, completion in
                        model.updateNote(note, for: annotation.id, reconcileSketches: reconcile, completion: completion)
                    },
                    onChangeColor: { model.changeColor($0, for: annotation.id) },
                    onDelete: { deleteAnnotation(annotation.id) },
                    onAskAI: { askAIAbout(annotation) },
                    onTogglePlacement: { toggleNoteEditorPlacement() }
                )
            }
            .onChange(of: model.settings.noteEditorPlacement) { _, placement in
                handlePlacementChange(placement)
            }
            .onChange(of: model.reminderNoteToOpen, initial: true) { _, id in
                guard let id else { return }
                model.reminderNoteToOpen = nil
                guard let annotation = model.annotation(with: id) else { return }
                showNoteEditor(annotation, autofocus: false)
            }
    }

    private var readerWithPlayback: some View {
        readingLayout
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isShowingReadAloud { listeningBar }
            }
            .toolbar { toolbarContent }
            .task { model.startReading() }
            .onAppear {
                reader.onHighlightActivated = handleHighlightActivated
                reader.onReminderActivated = handleReminderActivated
                configureNarration()
            }
            .onChange(of: followSpokenText) { _, follow in
                showCurrentPassage(follow: follow)
            }
            .onChange(of: narration.phase) { _, phase in
                if phase == .paused { showCurrentPassage(follow: false) }
            }
            .onChange(of: model.record?.listening?.resume) { _, incoming in
                // A paused player still holds the old audio buffer. Retire it
                // on a handoff so Resume opens the newly synced location.
                guard model.record?.id == book.bookID, narration.phase == .paused,
                      incoming != lastLocalResume else { return }
                closeNarration()
            }
            .onChange(of: narration.rate) { _, value in listeningRate = Double(value) }
            .onChange(of: narration.voice) { _, value in listeningVoice = value.rawValue }
    }

    private var listeningBar: some View {
        ReadAloudPlayerBar(
            narration: narration,
            title: model.record?.title ?? book.title,
            subtitle: listeningChapterTitle,
            cover: narrationCover,
            theme: model.settings.theme,
            followText: $followSpokenText,
            bookmarked: currentPlaceIsSaved,
            bookmarks: listeningHistory.bookmarks,
            chapters: listeningTitles,
            chapterIndex: listeningChapter,
            onBookmark: toggleListeningBookmark,
            onJump: { startNarration(from: .saved($0.cursor)) },
            onChapter: { startNarration(from: .chapter($0)) },
            onPlay: toggleNarration,
            onClose: closeNarration
        )
    }

    private var readingLayout: some View {
        HStack(spacing: 0) {
            page
                .frame(maxWidth: .infinity)
        }
        .padding(.trailing, model.workspace != .closed && !usesWorkspaceOverlay ? workspaceWidth : 0)
        .overlay(alignment: .trailing) {
            if model.workspace != .closed {
                workspacePanel
                    .frame(width: activeWorkspaceWidth)
                    .shadow(color: .black.opacity(usesWorkspaceOverlay ? 0.12 : 0), radius: 16, x: -6)
            }
        }
        // A sidebar transition must not animate the web view through a series
        // of intermediate widths and briefly expose reflowed text.
        .animation(nil, value: model.workspace)
    }

    private var usesWorkspaceOverlay: Bool {
        let readingWidth = max(400, reader.workspaceMinimumWidth + 2 * Self.navRailWidth)
        return model.isPreparingWorkspaceLayout
            || windowWidth < 900
            || windowWidth - workspaceWidth < readingWidth
            || (model.workspace == .notes && isDrawingExpanded)
    }

    private var maximumWorkspaceWidth: CGFloat {
        let width = windowWidth > 0 ? windowWidth : 1200
        // A wider panel can overlay the page while keeping a strip of the book visible.
        return max(300, min(800, width - 56))
    }

    private var workspaceWidth: CGFloat {
        min(maximumWorkspaceWidth, max(300, CGFloat(preferredWorkspaceWidth)))
    }

    private var activeWorkspaceWidth: CGFloat {
        model.workspace == .notes && isDrawingExpanded ? expandedWorkspaceWidth : workspaceWidth
    }

    private func resizeWorkspace(to width: CGFloat) {
        if model.workspace == .notes && isDrawingExpanded {
            preferredExpandedWorkspaceWidth = Double(min(maximumExpandedWorkspaceWidth, max(minimumExpandedWorkspaceWidth, width)))
        } else {
            preferredWorkspaceWidth = Double(min(maximumWorkspaceWidth, max(300, width)))
        }
    }

    private var maximumExpandedWorkspaceWidth: CGFloat {
        let width = windowWidth > 0 ? windowWidth : 1200
        return min(width, max(340, width - 56))
    }

    private var minimumExpandedWorkspaceWidth: CGFloat {
        min(340, maximumExpandedWorkspaceWidth)
    }

    private var expandedWorkspaceWidth: CGFloat {
        let width = windowWidth > 0 ? windowWidth : 1200
        let defaultWidth = min(maximumExpandedWorkspaceWidth, max(minimumExpandedWorkspaceWidth, width * 0.5))
        let preferredWidth = preferredExpandedWorkspaceWidth > 0 ? CGFloat(preferredExpandedWorkspaceWidth) : defaultWidth
        return min(maximumExpandedWorkspaceWidth, max(minimumExpandedWorkspaceWidth, preferredWidth))
    }

    private var workspacePanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("YOUR MARGIN")
                    .font(.system(size: 9, weight: .medium))
                    .tracking(1)
                Spacer()
                Text(String(format: "%02d", model.workspace == .reminders
                            ? model.reminderBooks.reduce(0) { $0 + $1.reminders.filter { !$0.isCompleted }.count }
                            : model.record?.annotations.count ?? 0))
                    .font(.system(size: 9))
            }
            .foregroundStyle(model.settings.theme.muted)
            .padding(.horizontal, 24)
            .padding(.top, 28)
            HStack(spacing: 12) {
                HStack(spacing: 24) {
                    ForEach([AppModel.Workspace.notes, .reminders, .askAI], id: \.rawValue) { tab in
                        Button { selectWorkspace(tab) } label: {
                            Text(workspaceTitle(tab))
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(model.workspace == tab ? model.settings.theme.uiForeground : model.settings.theme.muted)
                                .frame(minHeight: 36)
                                .overlay(alignment: .bottom) {
                                    if model.workspace == tab {
                                        Rectangle()
                                            .fill(model.settings.theme.uiForeground)
                                            .frame(height: 2)
                                    }
                                }
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(workspaceTitle(tab))
                        .accessibilityAddTraits(model.workspace == tab ? .isSelected : [])
                    }
                }


                Spacer(minLength: 0)

                if model.workspace == .notes && isDrawingExpanded {
                    Button { isDrawingExpanded = false } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .frame(width: 28, height: 28)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Collapse drawing workspace")
                }
                Button { closeWorkspace() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.settings.theme.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Close workspace")
                .accessibilityLabel("Close workspace")
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            Rectangle().fill(model.settings.theme.border.opacity(0.65)).frame(height: 1)
            ZStack {
                inspectorContent
                    .opacity(model.workspace == .notes ? 1 : 0)
                    .allowsHitTesting(model.workspace == .notes)
                    .accessibilityHidden(model.workspace != .notes)
                AskAIPanel()
                    .opacity(model.workspace == .askAI ? 1 : 0)
                    .allowsHitTesting(model.workspace == .askAI)
                    .accessibilityHidden(model.workspace != .askAI)
                RemindersListView()
                    .opacity(model.workspace == .reminders ? 1 : 0)
                    .allowsHitTesting(model.workspace == .reminders)
                    .accessibilityHidden(model.workspace != .reminders)
            }
        }
        .background(model.settings.theme.surface)
        .overlay(alignment: .leading) {
            Rectangle().fill(model.settings.theme.border).frame(width: 1)
        }
        .overlay(alignment: .leading) {
            SidebarResizeHandle(
                onBegin: {
                    dragStartWidth = activeWorkspaceWidth
                    reader.pinRestoreCurrentPositionOnce()
                },
                onDrag: { translation in
                    resizeWorkspace(to: (dragStartWidth ?? activeWorkspaceWidth) - translation)
                },
                onEnd: { dragStartWidth = nil }
            )
                .frame(width: 14)
                .overlay {
                    Capsule()
                        .fill(model.settings.theme.accent.opacity(isResizeHandleHovered || dragStartWidth != nil ? 0.7 : 0))
                        .frame(width: 3, height: 36)
                        .allowsHitTesting(false)
                }
                .onHover { isResizeHandleHovered = $0 }
                .help("Drag to resize the sidebar")
                .accessibilityLabel("Sidebar width")
                .accessibilityValue("\(Int(activeWorkspaceWidth)) points")
                .accessibilityHint("Drag left or right to resize the sidebar")
                .accessibilityAdjustableAction { direction in
                    reader.pinRestoreCurrentPositionOnce()
                    switch direction {
                    case .increment: resizeWorkspace(to: activeWorkspaceWidth + 20)
                    case .decrement: resizeWorkspace(to: activeWorkspaceWidth - 20)
                    @unknown default: break
                    }
                }
        }
    }

    private var chapterTitles: [String] {
        let titles = (model.record?.annotations ?? [])
            .compactMap(\.chapterTitle)
            .filter { !$0.isEmpty }
        return Array(Set(titles)).sorted()
    }

    private func workspaceTitle(_ workspace: AppModel.Workspace) -> String {
        switch workspace {
        case .notes: return "Notes"
        case .reminders: return "Reminders"
        case .askAI: return "Ask AI"
        case .closed: return ""
        }
    }

    // MARK: - Page

    private static let navRailWidth: CGFloat = 32
    /// Gap between each nav rail and the reading surface.
    private static let navContentGap: CGFloat = 0
    /// Caps the web view so two-page columns stay readable on ultra-wide displays.
    private static let maxReadingWidth: CGFloat = 2000
    private static var maxReadingClusterWidth: CGFloat {
        maxReadingWidth + 2 * navRailWidth + 2 * navContentGap
    }

    private var page: some View {
        ZStack {
            HStack(spacing: Self.navContentGap) {
                navRail(systemImage: "chevron.left") {
                    reader.previousPage()
                }

                VStack(spacing: 0) {
                    readerSurface
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .readerKeyboardShortcuts(
                            reader,
                            enabled: reminderDraft == nil && activeReminder == nil && !reader.isReminderBadgeFocused,
                            spaceAction: {
                                if isShowingReadAloud { toggleNarration() }
                                else { reader.nextPage() }
                            },
                            onSuppressChange: { model.isNoteEditorOpen = $0 }
                        )
                        .overlay(alignment: .topLeading) { selectionPopover }
                        .overlay(alignment: .bottom) { reminderConfirmation }
                        .overlay(alignment: .bottomLeading) {
                            if reader.canReturnFromReference {
                                ReferenceReturnChip(reader: reader, theme: model.settings.theme)
                                    .padding(.leading, 24)
                                    .padding(.bottom, 12)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            if reader.isPlacingReadingMarker {
                                HStack(spacing: 10) {
                                    Image(systemName: "mappin")
                                    Text("Click where you stopped reading")
                                    Button {
                                        reader.cancelReadingMarkerPlacement()
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Cancel marker placement")
                                    .help("Cancel (Esc)")
                                }
                                .font(.callout)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(.regularMaterial, in: .capsule)
                                .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
                                .padding(.bottom, 12)
                            }
                        }

                    ProgressFooter(
                        reader: reader,
                        hasReadingMarker: model.record?.readingMarker != nil,
                        onReturnToMarker: model.goToReadingMarker
                    )
                }

                navRail(systemImage: "chevron.right") {
                    reader.nextPage()
                }
            }
            .frame(maxWidth: Self.maxReadingClusterWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(model.settings.theme.uiBackground)

            if reader.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .padding(10)
                    .background(.thinMaterial, in: .rect(cornerRadius: 8))
            } else if reader.chapterLoadFailed {
                HStack(spacing: 12) {
                    Label("Couldn’t open this chapter.", systemImage: "exclamationmark.triangle")
                    Button("Try Again") { reader.retryChapter() }
                }
                .padding(12)
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: reader.isLoading)
    }

    @ViewBuilder
    private var readerSurface: some View {
        switch book {
        case .epub(let epub):
            ReaderWebView(controller: reader, book: epub)
        case .pdf(let pdf):
            ReaderPDFView(controller: reader, book: pdf)
        }
    }

    /// Dedicated side column for a page-turn control — never overlaps text.
    private func navRail(systemImage: String, action: @escaping () -> Void) -> some View {
        VStack {
            Spacer()
            PageTurnButton(systemImage: systemImage, action: action)
            Spacer()
        }
        .frame(width: Self.navRailWidth)
    }

    private struct ActiveHighlight {
        let id: UUID
        let rect: CGRect
    }

    private struct ActiveReminder {
        let id: UUID
        let rect: CGRect
    }

    /// Anchored to viewport coordinates reported by the reader runtime.
    @ViewBuilder
    private var selectionPopover: some View {
        if let draft = reminderDraft {
            HighlightPopoverLayout(anchor: draft.anchor) {
                ReminderCaptureComposer(title: $reminderDraftTitle, quotedText: draft.quotedText,
                    isEditing: draft.existingReminderID != nil, errorMessage: reminderDraftError,
                    onSave: saveReminderDraft, onCancel: cancelReminderDraft)
                    .id(draft.id)
            }
            .background {
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: cancelReminderDraft)
            }
        } else if let activeReminder, let reminder = model.reminder(with: activeReminder.id) {
            HighlightPopoverLayout(anchor: activeReminder.rect) {
                ResearchReminderPopover(reminder: reminder,
                    onEdit: { editReminder(reminder, anchor: activeReminder.rect) },
                    onComplete: { completeReminder(reminder) },
                    onShowAll: {
                        self.activeReminder = nil
                        if model.workspace != .reminders { model.showReminders() }
                    },
                    onDismiss: { self.activeReminder = nil })
            }
            .background {
                Color.clear.contentShape(Rectangle()).onTapGesture { self.activeReminder = nil }
            }
        } else if let activeHighlight,
           let annotation = model.annotation(with: activeHighlight.id) {
            HighlightPopoverLayout(anchor: activeHighlight.rect) {
                HighlightPalette(
                    onPick: { model.changeColor($0, for: annotation.id) },
                    onAddNote: {
                        self.activeHighlight = nil
                        openNoteEditor(annotation, autofocus: !annotation.hasContent)
                    },
                    onAskAI: {
                        self.activeHighlight = nil
                        model.addAnnotationToChat(annotation)
                    },
                    onCopy: { copyToPasteboard(annotation.text) },
                    onDismiss: { self.activeHighlight = nil },
                    currentColor: annotation.visibleHighlightColor,
                    hasNote: annotation.hasNote,
                    hasAttachedContent: annotation.hasContent,
                    onDelete: {
                        self.activeHighlight = nil
                        deleteAnnotation(annotation.id)
                    },
                    onAddReminder: {
                        beginReminder(title: annotation.text, locator: annotation.locator, quote: annotation.text,
                                      chapter: annotation.chapterTitle, annotationID: annotation.id,
                                      anchor: activeHighlight.rect)
                        self.activeHighlight = nil
                    }
                )
                .id(annotation.id)
            }
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        } else if let selection = reader.selection {
            HighlightPopoverLayout(anchor: selection.rect) {
                HighlightPalette(
                    onPick: { _ = model.addHighlight(color: $0, from: selection) },
                    onAddNote: {
                        addNote(from: selection)
                    },
                    onAskAI: {
                        editingAnnotation = nil
                        model.addSelectionToChat()
                    },
                    onCopy: { copyToPasteboard(selection.text) },
                    onDismiss: { reader.clearSelection() },
                    onListenFromHere: supportsReadAloud ? { startNarration(from: .selection(selection.locator)) } : nil,
                    onAddReminder: {
                        beginReminder(title: selection.text, locator: selection.locator, quote: selection.text,
                                      chapter: reader.chapterTitle, anchor: selection.rect)
                    }
                )
            }
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
    }

    private var supportsReadAloud: Bool {
        guard let epub = reader.book else { return false }
        return Self.canNarrate(epub.publication.metadata.language)
    }

    private static func canNarrate(_ language: String?) -> Bool {
        let code = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        return code == nil || code == "en" || code == "eng" || code == "english" || code == "und"
    }

    private func configureNarration() {
        guard case .epub(let epub) = book else { return }
        let names = Dictionary(epub.publication.toc.flatMap(\.flattened).map { ($0.path, $0.title) },
                               uniquingKeysWith: { first, _ in first })
        listeningTitles = epub.publication.readingOrder.enumerated().map { index, item in
            names[item.path] ?? "Chapter \(index + 1)"
        }
        model.narration = narration
        if let legacy = ListeningHistory.legacy(bookID: book.bookID, chapters: listeningTitles.count),
           model.saveListening(legacy, for: book.bookID) {
            // Keep the local copy until the library has been written successfully.
            ListeningHistory.remove(bookID: book.bookID)
        }
        narration.voice = ParadeeVoice(rawValue: listeningVoice) ?? .afHeart
        narration.rate = (0.5...2).contains(listeningRate) ? Float(listeningRate) : 1
        narration.beforePlayback = { [weak audioNotes = model.audioNotes] in
            guard let audioNotes, audioNotes.recordingID == nil else { return false }
            audioNotes.stopPlayback()
            return true
        }
        narration.onAnalyticsEvent = { [weak analytics = model.analytics] event in analytics?.record(event) }
        narration.onAnalyticsActivityChanged = { [weak analytics = model.analytics] activity, active in
            analytics?.setFeatureActivity(activity, active: active)
        }
        reader.onReferenceNavigationWillBegin = { [weak narration] in narration?.pause() }
        narrationCover = book.coverImageData.flatMap(NSImage.init(data:))
        narration.onPassageChanged = { index in
            guard index != nil else {
                reader.showNarrationPassage(nil)
                return
            }
            showCurrentPassage(follow: followSpokenText && narration.phase == .playing)
        }
        narration.onProgress = { [weak reader] fraction in reader?.updateNarrationProgress(fraction) }
        narration.onCheckpoint = { index, fraction, immediate in
            guard model.narration === narration,
                  let cursor = speechChapter?.cursor(at: index, fraction: fraction) else { return }
            let resume = nextListeningResume(cursor)
            model.saveListening(ListeningState(resume: resume), for: book.bookID, immediate: immediate)
        }
        narration.onFinished = {
            guard model.narration === narration else { return }
            let finished = nextListeningResume(nil)
            model.saveListening(ListeningState(resume: finished), for: book.bookID)
        }
        narration.loadNextChapter = {
            try await loadListeningChapter(listeningChapter + 1)
        }
    }

    private func showCurrentPassage(follow: Bool) {
        guard narration.isActive, let passages = speechChapter?.passages,
              passages.indices.contains(narration.passageIndex) else { return }
        reader.showNarrationPassage(passages[narration.passageIndex].locator, follow: follow)
    }

    private func nextListeningResume(_ cursor: ListeningCursor?) -> ListeningResume {
        let previous = model.record?.listening?.resume?.updatedAt ?? 0
        let change = ListeningResume(updatedAt: max(ListeningHistory.now, previous + 1), cursor: cursor)
        lastLocalResume = change
        return change
    }

    private var listeningHistory: ListeningHistory {
        ListeningHistory(model.record?.listening, chapters: listeningTitles)
    }

    private var currentPlaceIsSaved: Bool {
        guard let speechChapter else { return false }
        return listeningHistory.isBookmarked(in: speechChapter, index: narration.passageIndex)
    }

    private func toggleListeningBookmark() {
        guard narration.isActive, let speechChapter else { return }
        let index = narration.passageIndex
        let fraction = narration.passageProgress
        let pins = listeningHistory.toggle(in: speechChapter, index: index, fraction: fraction)
        guard !pins.isEmpty else { return }
        var change = ListeningState(bookmarks: pins)
        if narration.phase == .playing, let cursor = speechChapter.cursor(at: index, fraction: fraction) {
            change.resume = nextListeningResume(cursor)
        }
        model.saveListening(change, for: book.bookID)
    }

    private enum ListeningSource {
        case visible, selection(Locator), saved(ListeningCursor), chapter(Int)
    }

    private func startNarration(from source: ListeningSource = .visible) {
        guard model.audioNotes.recordingID == nil else { return }
        reader.pinRestoreCurrentPositionOnce()
        requestedSource = source
        let index: Int
        switch source {
        case .visible: index = reader.spineIndex
        case .selection(let locator): index = locator.spineIndex
        case .saved(let cursor): index = cursor.spineIndex
        case .chapter(let chapter): index = chapter
        }
        reader.clearSelection()
        isShowingReadAloud = true
        narration.start(chapter: { try await loadListeningChapter(index, source: source) })
        // start() first checkpoints any previous session using its own chapter.
        speechChapter = nil
    }

    private func toggleNarration() {
        switch narration.phase {
        case .playing: narration.pause()
        case .paused: narration.resume()
        case .preparing: break
        case .failed:
            if narration.hasSession { narration.retry() }
            else {
                if reader.chapterLoadFailed { reader.retryChapter() }
                startNarration(from: requestedSource)
            }
        case .idle:
            if narration.isFinished && narration.hasSession { narration.seek(to: 0) }
            else { startNarration() }
        }
    }

    private func closeNarration() {
        reader.pinRestoreCurrentPositionOnce()
        narration.stop()
        isShowingReadAloud = false
        speechChapter = nil
    }

    private func loadListeningChapter(_ start: Int, source: ListeningSource? = nil) async throws -> ReadAloudController.Chapter? {
        guard case .epub(let epub) = book, listeningTitles.indices.contains(start) else { return nil }
        var anchor: Locator?
        var saved: ListeningCursor?
        var useViewport = false
        switch source {
        case .visible: useViewport = true
        case .selection(let locator): anchor = locator
        case .saved(let cursor):
            saved = cursor
            if let position = cursor.start, cursor.offset == nil {
                anchor = Locator(spineIndex: start, start: position)
            }
        case .chapter, nil: break
        }

        for index in listeningTitles.indices.dropFirst(start) {
            try Task.checkCancellation()
            let target = index == start ? anchor : nil
            let chapter: ReaderNarrationChapter
            if index == reader.spineIndex, index == start {
                // Retrying an unreadable page in a second web view doubles the
                // wait and can silently lose the user's viewport or selection.
                guard let visible = await reader.narrationChapter(from: target, fromChapterStart: !useViewport) else {
                    throw URLError(.cannotDecodeContentData)
                }
                chapter = visible
            } else {
                chapter = try await ReaderController.narrationChapter(in: epub, chapter: index, from: target)
            }
            try Task.checkCancellation()
            guard !chapter.passages.isEmpty else { continue }
            guard Self.canNarrate(chapter.language) else { throw ReadAloudController.SourceError.unsupportedLanguage }
            let name = listeningTitles[index]
            let position = saved.flatMap { chapter.target(for: $0) }
            return ReadAloudController.Chapter(passages: chapter.passages.map(\.text), index: position?.index ?? chapter.index,
                                               fraction: position?.fraction ?? 0,
                                               title: model.record?.title ?? book.title, chapter: name) {
                listeningChapter = index
                listeningChapterTitle = name
                speechChapter = chapter
                if let resolved = listeningHistory.resolvingLegacy(in: chapter) {
                    model.saveListening(resolved, for: book.bookID)
                }
            }
        }
        return nil
    }

    private var listenMenu: some View {
        Menu {
            Button("Listen from Here") { startNarration() }
            if let place = listeningHistory.resume {
                Button("Resume · " + place.label) { startNarration(from: .saved(place.cursor)) }
                    .keyboardShortcut("l", modifiers: [.command, .option])
            }
            if !listeningHistory.bookmarks.isEmpty {
                Section("Listening Bookmarks") {
                    ForEach(listeningHistory.bookmarks) { place in
                        Button(place.label) { startNarration(from: .saved(place.cursor)) }
                    }
                }
            }
        } label: {
            Label("Listen", systemImage: "headphones")
                .foregroundStyle(isShowingReadAloud ? model.settings.theme.accent : Color.primary)
        } primaryAction: {
            if isShowingReadAloud { closeNarration() }
            else { startNarration() }
        }
        .quickHelp(isShowingReadAloud ? "Close audio player" : "Listen from here or choose a saved position")
        .disabled(!isShowingReadAloud && (reader.errorMessage != nil || model.audioNotes.recordingID != nil))
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var isSidebarPlacement: Bool {
        model.settings.noteEditorPlacement == .sidebar
    }

    /// Modal sheet is presented (as opposed to the sidebar inspector).
    private var isModalNoteEditor: Bool {
        editingAnnotation != nil && !isSidebarPlacement
    }

    private var sheetAnnotation: Binding<Annotation?> {
        Binding(
            get: { isSidebarPlacement ? nil : editingAnnotation },
            set: { newValue in
                // Hiding the sheet because we docked it must not clear the editor.
                if isSidebarPlacement, newValue == nil { return }
                editingAnnotation = newValue
                if newValue == nil, model.workspace != .askAI {
                    model.aiNoteTarget = nil
                }
            }
        )
    }

    @ViewBuilder
    private var inspectorContent: some View {
        Group {
            if isSidebarPlacement, let annotation = editingAnnotation {
                Color.clear
                    .overlay {
                        NoteEditor(
                            annotation: model.annotation(with: annotation.id) ?? annotation,
                            autofocus: noteEditorAutofocus,
                            presentation: .sidebar,
                            isDark: model.settings.theme.isDark,
                            onSave: { note, reconcile, completion in
                                model.updateNote(note, for: annotation.id, reconcileSketches: reconcile, completion: completion)
                            },
                            onChangeColor: { model.changeColor($0, for: annotation.id) },
                            onDelete: { deleteAnnotation(annotation.id) },
                            onClose: { finishEditing() },
                            onAskAI: { askAIAbout(annotation) },
                            onBack: { backToNotesList() },
                            onTogglePlacement: { toggleNoteEditorPlacement() },
                            onDrawActiveChanged: { active in
                                setDrawingExpanded(active, annotation: annotation)
                            }
                        )
                        .id(annotation.id)
                    }
            } else {
                Color.clear
                    .overlay {
                        AnnotationsInspector(
                            annotations: model.record?.annotations ?? [],
                            bookmarks: model.record?.pageBookmarks ?? [],
                            chapterTitles: chapterTitles,
                            onSelect: { reader.go(to: $0) },
                            onEdit: { annotation in
                                reader.go(to: annotation.locator)
                                openNoteEditor(annotation, autofocus: !annotation.hasContent)
                            },
                            onDelete: { deleteAnnotation($0.id) },
                            onExport: { format in
                                model.exportNotes(format)
                            }
                        )
                    }
            }
        }
        .background(model.settings.theme.surface)
        .overlay {
            if noteEditorRequestID != nil {
                ProgressView()
                    .controlSize(.small)
                    .padding(12)
                    .background(.regularMaterial, in: .rect(cornerRadius: 8))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isDrawingExpanded)
    }

    private var inspectorWidths: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        guard isDrawingExpanded else { return (280, 360, 600) }
        let width = windowWidth > 0 ? windowWidth : 1200
        let maxWidth = max(360, width - 240)
        let minWidth = min(maxWidth, max(width * 0.5, 480))
        let ideal = min(maxWidth, max(width * 0.75, minWidth))
        return (minWidth, ideal, maxWidth)
    }

    private func handleHighlightActivated(id: UUID, rect: CGRect) {
        guard model.annotation(with: id) != nil else { return }
        reader.clearSelection()
        activeHighlight = ActiveHighlight(id: id, rect: rect)
    }

    private func addNote(from selection: ReaderSelection) {
        reader.pinRestoreOnce(to: selection.locator.start)
        guard let created = model.addHighlight(color: model.nextColorForNewNote(), from: selection) else { return }
        openNoteEditor(created, autofocus: true)
    }

    private func openNoteEditor(_ annotation: Annotation, autofocus: Bool) {
        if editingAnnotation?.id == annotation.id {
            showNoteEditor(annotation, autofocus: autofocus)
            return
        }
        let requestID = UUID()
        let bookID = model.book?.bookID
        noteEditorRequestID = requestID
        // Present the panel now; keep the old editor mounted until its edits
        // are safe, rather than hiding the click behind its checkpoint.
        if isSidebarPlacement, !model.isShowingAnnotations {
            reader.pinRestoreOnce(to: annotation.locator.start)
            inspectorOpenedForEditor = true
            model.isShowingAnnotations = true
        }
        model.flushNoteEditors { succeeded in
            guard noteEditorRequestID == requestID else { return }
            noteEditorRequestID = nil
            guard succeeded, model.book?.bookID == bookID,
                  let current = model.annotation(with: annotation.id) else { return }
            showNoteEditor(current, autofocus: autofocus)
        }
    }

    private func showNoteEditor(_ annotation: Annotation, autofocus: Bool) {
        noteEditorRequestID = nil
        noteEditorAutofocus = autofocus
        model.aiNoteTarget = .annotation(annotation.id)
        editingAnnotation = annotation
        if isSidebarPlacement, !model.isShowingAnnotations {
            reader.pinRestoreOnce(to: annotation.locator.start)
            inspectorOpenedForEditor = true
            model.isShowingAnnotations = true
        }
    }

    private func finishEditing() {
        noteEditorRequestID = nil
        editingAnnotation = nil
        model.aiNoteTarget = nil
        isDrawingExpanded = false
        reader.pinRestore(to: nil)
        if inspectorOpenedForEditor {
            model.isShowingAnnotations = false
            inspectorOpenedForEditor = false
        }
    }

    private func backToNotesList() {
        noteEditorRequestID = nil
        editingAnnotation = nil
        model.aiNoteTarget = nil
        inspectorOpenedForEditor = false
        isDrawingExpanded = false
        reader.pinRestore(to: nil)
        model.isShowingAnnotations = true
    }

    private func askAIAbout(_ annotation: Annotation) {
        model.addAnnotationToChat(model.annotation(with: annotation.id) ?? annotation)
        if !isSidebarPlacement {
            // The highlight remains active while the modal editor gets out of
            // the way of the shared Ask AI workspace.
            editingAnnotation = nil
        }
    }

    private func deleteAnnotation(_ id: UUID) {
        let deletingActiveTarget: Bool
        if case .annotation(id) = model.aiNoteTarget {
            deletingActiveTarget = true
        } else {
            deletingActiveTarget = false
        }
        model.deleteAnnotation(id)
        guard model.annotation(with: id) == nil else { return }
        if deletingActiveTarget {
            editingAnnotation = nil
            isDrawingExpanded = false
        }
    }

    private func selectWorkspace(_ workspace: AppModel.Workspace) {
        model.flush { succeeded in
            guard succeeded else { return }
            model.workspace = workspace
        }
        if workspace == .notes,
           editingAnnotation == nil,
           case .annotation(let id) = model.aiNoteTarget,
           let annotation = model.annotation(with: id)
        {
            noteEditorAutofocus = false
            editingAnnotation = annotation
        }
    }

    private func closeWorkspace() {
        noteEditorRequestID = nil
        model.flush { succeeded in
            guard succeeded else { return }
            model.workspace = .closed
            editingAnnotation = nil
            model.aiNoteTarget = nil
            inspectorOpenedForEditor = false
            isDrawingExpanded = false
            reader.pinRestore(to: nil)
        }
    }

    private func setDrawingExpanded(_ active: Bool, annotation: Annotation) {
        withAnimation(.easeInOut(duration: 0.22)) {
            isDrawingExpanded = active
        }
        if active, !annotation.isOrphaned {
            reader.pinRestore(to: annotation.locator.start)
            reader.go(to: annotation.locator)
        } else {
            reader.pinRestore(to: nil)
        }
    }

    private func toggleNoteEditorPlacement() {
        model.settings.noteEditorPlacement =
            isSidebarPlacement ? .sheet : .sidebar
    }

    private func handlePlacementChange(_ placement: NoteEditorPlacement) {
        guard editingAnnotation != nil else { return }
        if placement == .sidebar {
            if !model.isShowingAnnotations {
                inspectorOpenedForEditor = true
                model.isShowingAnnotations = true
            }
        } else if inspectorOpenedForEditor {
            model.isShowingAnnotations = false
            inspectorOpenedForEditor = false
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.goHome() } label: {
                Label("Home", systemImage: "house")
            }
            .quickHelp("Home")

            Button { model.toggleAskAI() } label: {
                Label("Ask AI", systemImage: "sparkles")
            }
            .quickHelp(model.isShowingAskAI ? "Hide Ask AI" : "Ask AI")
        }

        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(model.record?.title ?? book.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let chapter = reader.chapterTitle, chapter != book.title {
                    Text(chapter)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if model.settings.showReadingProgress {
                ReadingProgressToolbarButton()
            }
            UpdateButton()

            if supportsReadAloud {
                listenMenu
                if !isShowingReadAloud, let place = listeningHistory.resume {
                    Button {
                        startNarration(from: .saved(place.cursor))
                    } label: {
                        Label("Resume", systemImage: "play.circle").labelStyle(.titleAndIcon)
                    }
                    .accessibilityLabel("Resume listening")
                    .accessibilityValue(place.label)
                    .quickHelp("Resume listening · " + place.label + " (⌥⌘L)")
                    .disabled(model.audioNotes.recordingID != nil)
                }
            }

            Menu {
                Button(reader.isPlacingReadingMarker ? "Cancel Marker Placement (Esc)" : "Place Reading Marker (M)") {
                    model.toggleReadingMarkerPlacement()
                }
                .disabled(reader.isLoading)
                Button("Return to Reading Marker (⇧M)") { model.goToReadingMarker() }
                    .disabled(model.record?.readingMarker == nil)
                Divider()
                Button("Remove Reading Marker") { model.removeReadingMarker() }
                    .disabled(model.record?.readingMarker == nil)
            } label: {
                Label("Reading marker", systemImage: "mappin.and.ellipse")
                    .foregroundStyle(reader.isPlacingReadingMarker ? Color.accentColor : Color.primary)
            } primaryAction: {
                model.toggleReadingMarkerPlacement()
            }
            .disabled(reader.isLoading)
            .quickHelp(reader.isPlacingReadingMarker ? "Click the text to place your marker · Esc to cancel" : "Place reading marker (M)")

            Button {
                model.toggleBookmark()
            } label: {
                Label(
                    "Bookmark",
                    systemImage: model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark"
                )
            }
            .quickHelp("Bookmark this page")

            Button { isShowingTypography.toggle() } label: {
                Label("Appearance", systemImage: "textformat.size")
            }
            .quickHelp("Text and appearance")
            .popover(isPresented: $isShowingTypography, arrowEdge: .bottom) {
                if reader.isPDF {
                    PDFAppearancePopover(reader: reader)
                } else {
                    TypographyPopover()
                }
            }

            Button { model.isShowingContents.toggle() } label: {
                Label("Contents", systemImage: "list.bullet")
            }
            .quickHelp("Table of contents")
            .popover(
                isPresented: Binding(
                    get: { model.isShowingContents },
                    set: { model.isShowingContents = $0 }
                ),
                arrowEdge: .bottom
            ) {
                TableOfContentsView(document: book, reader: reader) {
                    model.isShowingContents = false
                }
                .frame(width: 320, height: 480)
            }

            Button { model.toggleAnnotations() } label: {
                Label("Notes", systemImage: "list.bullet.rectangle")
            }
            .quickHelp("Notes and highlights")

            Menu {
                Button("Show Reminders") { model.showReminders() }
                Button("Add reminder for this page…") { beginPageReminder() }
                    .disabled(model.currentReminderLocator == nil)
            } label: {
                Label("Reminders", systemImage: "bell")
            } primaryAction: {
                model.showReminders()
            }
            .quickHelp("Research reminders")
        }
    }

    private func beginReminder(title: String, locator: Locator, quote: String, chapter: String?,
                               annotationID: UUID? = nil, anchor: CGRect,
                               source: ResearchReminder.Source = .selection, existingReminderID: UUID? = nil) {
        reminderDraftTitle = title
        reminderDraftError = nil
        activeReminder = nil
        reminderDraft = ReminderCaptureDraft(bookID: book.bookID, source: source, locator: locator,
            quotedText: quote, chapterTitle: chapter, annotationID: annotationID,
            existingReminderID: existingReminderID, anchor: anchor)
    }

    private func saveReminderDraft() {
        guard let draft = reminderDraft else { return }
        guard model.book?.bookID == draft.bookID else {
            reminderDraftError = "This book is no longer open. Your reminder title has been kept."
            return
        }
        do {
            if let id = draft.existingReminderID {
                guard var reminder = model.reminder(with: id, bookID: draft.bookID) else {
                    reminderDraftError = "This reminder is no longer available."
                    return
                }
                reminder.title = reminderDraftTitle
                try model.updateReminder(reminder, bookID: draft.bookID)
                activeReminder = ActiveReminder(id: id, rect: draft.anchor)
            } else {
                capturedReminder = try model.createReminder(title: reminderDraftTitle, source: draft.source,
                    locator: draft.locator, quotedText: draft.quotedText, chapterTitle: draft.chapterTitle,
                    annotationID: draft.annotationID, id: draft.id)
                capturedReminderBookID = draft.bookID
            }
            reminderDraft = nil
            reminderDraftError = nil
            reader.clearSelection()
        } catch { reminderDraftError = error.localizedDescription }
    }

    private func cancelReminderDraft() {
        reminderDraft = nil
        reminderDraftError = nil
        reader.clearSelection()
    }

    private func dismissPassagePopovers() {
        activeHighlight = nil
        activeReminder = nil
        // Reflow can change the page number while the title field is focused.
        // Keep the draft's original passage until the user saves or cancels.
    }

    private func handleReminderActivated(_ id: UUID, rect: CGRect) {
        guard let reminder = model.reminder(with: id), !reminder.isCompleted else { return }
        reader.clearSelection()
        activeHighlight = nil
        reminderDraft = nil
        activeReminder = ActiveReminder(id: id, rect: rect)
    }

    private func editReminder(_ reminder: ResearchReminder, anchor: CGRect) {
        beginReminder(title: reminder.title, locator: reminder.locator, quote: reminder.quotedText,
                      chapter: reminder.chapterTitle, annotationID: reminder.annotationID, anchor: anchor,
                      source: reminder.source, existingReminderID: reminder.id)
    }

    private func completeReminder(_ reminder: ResearchReminder) {
        guard var current = model.reminder(with: reminder.id) else { return }
        current.completedAt = Date()
        do {
            try model.updateReminder(current, bookID: book.bookID)
            activeReminder = nil
        } catch { model.errorMessage = error.localizedDescription }
    }

    private func beginPageReminder() {
        guard let locator = model.currentReminderLocator else { return }
        pageReminderLocator = locator
        pageReminderChapter = reader.chapterTitle
        reminderTitle = ""
        isAddingPageReminder = true
    }

    private func captureReminder(title: String, source: ResearchReminder.Source, locator: Locator,
                                 quote: String, chapter: String?, annotationID: UUID? = nil) {
        do {
            capturedReminder = try model.createReminder(title: title, source: source, locator: locator,
                                                       quotedText: quote, chapterTitle: chapter, annotationID: annotationID)
            capturedReminderBookID = book.bookID
            reader.clearSelection()
        } catch { model.errorMessage = error.localizedDescription }
    }

    @ViewBuilder
    private var reminderConfirmation: some View {
        if let reminder = capturedReminder, let bookID = capturedReminderBookID {
            HStack(spacing: 12) {
                Label("Reminder saved", systemImage: "checkmark.circle")
                Button("Edit") {
                    reminderTitle = reminder.title
                    isEditingReminder = true
                }
                Button("Undo") {
                    do { try model.deleteReminder(reminder.id, bookID: bookID); capturedReminder = nil }
                    catch { model.errorMessage = error.localizedDescription }
                }
                Button { capturedReminder = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss reminder confirmation")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
            .padding(.bottom, 12)
        }
    }

    private func saveCapturedReminderTitle() {
        guard let capturedReminder, let bookID = capturedReminderBookID,
              var reminder = model.reminder(with: capturedReminder.id, bookID: bookID) else { return }
        reminder.title = reminderTitle
        do { try model.updateReminder(reminder, bookID: bookID); self.capturedReminder = reminder }
        catch { model.errorMessage = error.localizedDescription }
    }
}

/// Reads the host window width so inspector expansion is not tied to the reading pane.
private struct WindowWidthReader: NSViewRepresentable {
    var onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? TrackingView)?.onChange = onChange
        (nsView as? TrackingView)?.publish()
    }

    private final class TrackingView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var lastWidth: CGFloat = 0
        private var resizeToken: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let resizeToken {
                NotificationCenter.default.removeObserver(resizeToken)
                self.resizeToken = nil
            }
            if let window {
                resizeToken = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResizeNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.publish()
                }
            }
            publish()
        }

        deinit {
            if let resizeToken {
                NotificationCenter.default.removeObserver(resizeToken)
            }
        }

        func publish() {
            guard let width = window?.frame.width, abs(width - lastWidth) > 0.5 else { return }
            lastWidth = width
            DispatchQueue.main.async { [onChange] in
                onChange?(width)
            }
        }
    }
}

/// Soft circular edge control, quiet at rest and clearer on hover.
private struct PageTurnButton: View {
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary.opacity(isHovered ? 0.9 : 0.55))
                .frame(width: 28, height: 36)
                .background(
                    Circle()
                        .fill(.primary.opacity(isHovered ? 0.09 : 0.025))
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(systemImage.contains("left") ? "Previous page" : "Next page")
    }
}

/// Text-only progress chrome — no scrubber.
private struct ProgressFooter: View {
    let reader: ReaderController
    let hasReadingMarker: Bool
    let onReturnToMarker: () -> Void

    var body: some View {
        HStack {
            if hasReadingMarker {
                Button(action: onReturnToMarker) {
                    Label("Return to marker", systemImage: "mappin")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Return to reading marker (⇧M)")
                .disabled(reader.isLoading)
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
            Spacer(minLength: 0)
            Text(pageLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 0)
            Text(pagesRemaining)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 14)
        .overlay(alignment: .top) { Divider() }
    }

    private var pageLabel: String {
        if reader.isPDF {
            let range = reader.visiblePageRange
            return range.lowerBound == range.upperBound
                ? "\(range.lowerBound + 1) of \(max(1, reader.pageCount))"
                : "\(range.lowerBound + 1)–\(range.upperBound + 1) of \(max(1, reader.pageCount))"
        }
        let current = max(1, reader.page + 1)
        let total = max(1, reader.pageCount)
        return "\(current) of \(total)"
    }

    private var pagesRemaining: String {
        if reader.isPDF {
            let left = max(0, reader.pageCount - reader.visiblePageRange.upperBound - 1)
            switch left {
            case 0: return "Last page"
            case 1: return "1 page left"
            default: return "\(left) pages left"
            }
        }
        let left = max(0, reader.pageCount - reader.page - 1)
        switch left {
        case 0: return "Last page in chapter"
        case 1: return "1 page left in chapter"
        default: return "\(left) pages left in chapter"
        }
    }
}

private struct PDFAppearancePopover: View {
    let reader: ReaderController
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            Text("PDF appearance").font(.headline)
            HStack {
                Button("Zoom Out") { reader.zoomPDFOut() }
                Button("Fit Page") { reader.fitPDFPage() }
                Button("Zoom In") { reader.zoomPDFIn() }
            }
            Toggle("Two-page spread", isOn: $model.settings.twoPageSpread)
            Picker("Theme", selection: $model.settings.theme) {
                ForEach(ReaderTheme.allCases) { theme in
                    Text(theme.displayName).tag(theme)
                }
            }
            Text("Theme changes the reader chrome; PDF page colors are preserved.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 340)
    }
}

/// A native divider keeps mouse tracking stable while SwiftUI and the web
/// reader relayout on either side of the pointer.
private struct SidebarResizeHandle: NSViewRepresentable {
    var onBegin: () -> Void
    var onDrag: (CGFloat) -> Void
    var onEnd: () -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }

    func updateNSView(_ view: HandleView, context: Context) {
        view.onBegin = onBegin
        view.onDrag = onDrag
        view.onEnd = onEnd
    }

    final class HandleView: NSView {
        var onBegin: (() -> Void)?
        var onDrag: ((CGFloat) -> Void)?
        var onEnd: (() -> Void)?
        private var trackingArea: NSTrackingArea?
        private var isInside = false
        private var startX: CGFloat?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea {
                removeTrackingArea(trackingArea)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func cursorUpdate(with event: NSEvent) {
            NSCursor.resizeLeftRight.set()
        }

        override func mouseEntered(with event: NSEvent) {
            isInside = true
            NSCursor.resizeLeftRight.set()
        }

        override func mouseMoved(with event: NSEvent) {
            guard isInside else { return }
            NSCursor.resizeLeftRight.set()
        }

        override func mouseExited(with event: NSEvent) {
            isInside = false
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { isInside = false }
            window?.invalidateCursorRects(for: self)
        }

        override func mouseDown(with event: NSEvent) {
            startX = event.locationInWindow.x
            onBegin?()
            NSCursor.resizeLeftRight.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            onDrag?(event.locationInWindow.x - startX)
            NSCursor.resizeLeftRight.set()
        }

        override func mouseUp(with event: NSEvent) {
            if let startX { onDrag?(event.locationInWindow.x - startX) }
            startX = nil
            onEnd?()
        }
    }
}
